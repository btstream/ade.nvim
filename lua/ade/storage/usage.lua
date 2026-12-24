-- Local persistent usage ledger, pricing estimation, and aggregation.
--
-- Records one JSON line per completed turn in monthly JSONL files under
-- `stdpath("state")/ade/usage/YYYY-MM.jsonl`. Pure data/storage layer with no
-- UI dependencies so lower layers and tests can call it directly.
local M = {}

local uv = vim.uv

M.DEFAULT_RETENTION_DAYS = 90

---@return string
function M.dir()
  return vim.fn.stdpath("state") .. "/ade/usage"
end

---@param ts integer
---@return string
local function month_key(ts)
  return os.date("%Y-%m", ts) --[[@as string]]
end

---@param ts integer
---@return string
local function month_path(ts)
  return M.dir() .. "/" .. month_key(ts) .. ".jsonl"
end

---@param value any
---@return number
local function nonneg(value)
  local n = tonumber(value)
  if type(n) ~= "number" or n ~= n or n < 0 then
    return 0
  end
  return n
end

---@param text string|nil
---@return string
local function lower_str(text)
  return type(text) == "string" and text:lower() or ""
end

---Find the best matching pricing entry for `model` (exact match first, then
---longest case-insensitive substring match).
---@param model string|nil
---@param pricing table<string, table>|nil
---@return table|nil
function M.match_pricing(model, pricing)
  if type(model) ~= "string" or model == "" or type(pricing) ~= "table" then
    return nil
  end
  local needle = lower_str(model)
  if type(pricing[model]) == "table" then
    return pricing[model]
  end
  if type(pricing[needle]) == "table" then
    return pricing[needle]
  end
  local best_spec, best_len = nil, 0
  for pattern, spec in pairs(pricing) do
    if type(pattern) == "string" and pattern ~= "" and type(spec) == "table" then
      local pat = lower_str(pattern)
      if pat == needle then
        return spec
      end
      if needle:find(pat, 1, true) and #pat > best_len then
        best_spec = spec
        best_len = #pat
      end
    end
  end
  return best_spec
end

---Estimate turn cost in USD from per-1M-token pricing when an agent reports
---token counts without reporting an explicit cost.
---@param model string|nil
---@param tokens { input_tokens?: number, output_tokens?: number, cached_read_tokens?: number, cached_write_tokens?: number, thought_tokens?: number, total_tokens?: number }|nil
---@param pricing table<string, table>|nil
---@return { amount: number, currency: string, estimated: boolean }|nil
function M.estimate_cost(model, tokens, pricing)
  if type(tokens) ~= "table" then
    return nil
  end
  local spec = M.match_pricing(model, pricing)
  if not spec then
    return nil
  end
  local input_rate = nonneg(spec.input)
  local output_rate = nonneg(spec.output)
  local cache_read_rate = spec.cache_read ~= nil and nonneg(spec.cache_read) or (input_rate * 0.1)
  local cache_write_rate = spec.cache_write ~= nil and nonneg(spec.cache_write) or (input_rate * 1.25)

  local input_tok = nonneg(tokens.input_tokens)
  local output_tok = nonneg(tokens.output_tokens)
  local cached_read = nonneg(tokens.cached_read_tokens)
  local cached_write = nonneg(tokens.cached_write_tokens)
  local thought_tok = nonneg(tokens.thought_tokens)
  local total_tok = nonneg(tokens.total_tokens)

  -- If only total_tokens was provided, fall back to input_rate conservatively.
  if input_tok == 0 and output_tok == 0 and cached_read == 0 and cached_write == 0 and thought_tok == 0 then
    if total_tok <= 0 then
      return nil
    end
    local amount = (total_tok / 1e6) * input_rate
    if amount <= 0 then
      return nil
    end
    return { amount = amount, currency = "USD", estimated = true }
  end

  -- OpenAI-style reports include cached_read inside input_tokens; Anthropic-style
  -- reports keep input_tokens as uncached input. Avoid double-charging cached
  -- reads when `cached_read + cached_write <= input_tok`.
  local uncached_input = input_tok
  if cached_read + cached_write > 0 and cached_read + cached_write <= input_tok then
    uncached_input = input_tok - cached_read - cached_write
  end

  local amount = (uncached_input / 1e6) * input_rate
    + ((output_tok + thought_tok) / 1e6) * output_rate
    + (cached_read / 1e6) * cache_read_rate
    + (cached_write / 1e6) * cache_write_rate
  if amount <= 0 then
    return nil
  end
  return { amount = amount, currency = "USD", estimated = true }
end

---Normalize and sanitize one usage record before persistence or aggregation.
---@param raw table
---@return table
function M.normalize(raw)
  local ts = math.floor(nonneg(raw.ts or os.time()))
  local input_tok = math.floor(nonneg(raw.input_tokens))
  local output_tok = math.floor(nonneg(raw.output_tokens))
  local cached_read = math.floor(nonneg(raw.cached_read_tokens))
  local cached_write = math.floor(nonneg(raw.cached_write_tokens))
  local thought_tok = math.floor(nonneg(raw.thought_tokens))
  local total_tok = math.floor(nonneg(raw.total_tokens))
  if total_tok == 0 then
    local sum = input_tok + output_tok + thought_tok
    if cached_read + cached_write > input_tok then
      sum = sum + cached_read + cached_write
    end
    total_tok = sum
  end
  return {
    ts = ts,
    session_id = type(raw.session_id) == "string" and raw.session_id or "",
    agent = type(raw.agent) == "string" and raw.agent ~= "" and raw.agent or "unknown",
    model = type(raw.model) == "string" and raw.model ~= "" and raw.model or "unknown",
    cwd = type(raw.cwd) == "string" and raw.cwd or "",
    turn = math.floor(nonneg(raw.turn)),
    input_tokens = input_tok,
    output_tokens = output_tok,
    cached_read_tokens = cached_read,
    cached_write_tokens = cached_write,
    thought_tokens = thought_tok,
    total_tokens = total_tok,
    context_used = math.floor(nonneg(raw.context_used)),
    context_size = math.floor(nonneg(raw.context_size)),
    cost_amount = nonneg(raw.cost_amount),
    cost_currency = type(raw.cost_currency) == "string" and raw.cost_currency ~= "" and raw.cost_currency or "USD",
    cost_estimated = raw.cost_estimated == true,
  }
end

---Remove monthly JSONL files strictly older than `retention_days`.
---@param retention_days integer|nil
---@param now_ts integer|nil
function M.prune(retention_days, now_ts)
  local days = tonumber(retention_days)
  if not days or days <= 0 then
    return
  end
  local dir = M.dir()
  local handle = uv.fs_scandir(dir)
  if not handle then
    return
  end
  local cutoff_month = month_key((now_ts or os.time()) - math.floor(days) * 86400)
  while true do
    local name, ftype = uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if ftype == "file" or ftype == nil then
      local key = name:match("^(%d%d%d%d%-%d%d)%.jsonl$")
      if key and key < cutoff_month then
        pcall(os.remove, dir .. "/" .. name)
      end
    end
  end
end

---Append one usage record to its monthly JSONL file.
---@param record table
---@param opts { retention_days?: integer }|nil
---@return boolean ok
function M.append(record, opts)
  if type(record) ~= "table" then
    return false
  end
  local norm = M.normalize(record)
  local dir = M.dir()
  vim.fn.mkdir(dir, "p")
  local ok_encode, encoded = pcall(vim.json.encode, norm)
  if not ok_encode or type(encoded) ~= "string" then
    return false
  end
  local fh = io.open(month_path(norm.ts), "ab")
  if not fh then
    return false
  end
  fh:write(encoded .. "\n")
  fh:close()
  if type(opts) == "table" and opts.retention_days and opts.retention_days > 0 then
    M.prune(opts.retention_days, norm.ts)
  end
  return true
end

---Read all usage records whose timestamp falls within `[since_ts, now_ts]`.
---@param since_ts integer|nil 0 or nil reads all stored months
---@param now_ts integer|nil defaults to `os.time()`
---@return table[]
function M.read_range(since_ts, now_ts)
  local dir = M.dir()
  local handle = uv.fs_scandir(dir)
  if not handle then
    return {}
  end
  local hi = math.floor(nonneg(now_ts or os.time()))
  local lo = since_ts and math.floor(nonneg(since_ts)) or 0
  local min_month = lo > 0 and month_key(lo) or nil
  local max_month = hi > 0 and month_key(hi) or nil

  local files = {}
  while true do
    local name, ftype = uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if ftype == "file" or ftype == nil then
      local key = name:match("^(%d%d%d%d%-%d%d)%.jsonl$")
      if key and (not min_month or key >= min_month) and (not max_month or key <= max_month) then
        files[#files + 1] = { key = key, path = dir .. "/" .. name }
      end
    end
  end
  table.sort(files, function(a, b)
    return a.key < b.key
  end)

  local out = {}
  for _, file in ipairs(files) do
    local fh = io.open(file.path, "rb")
    if fh then
      for line in fh:lines() do
        if line ~= "" then
          local ok, decoded = pcall(vim.json.decode, line)
          if ok and type(decoded) == "table" then
            local rec = M.normalize(decoded)
            if rec.ts >= lo and (hi == 0 or rec.ts <= hi) then
              out[#out + 1] = rec
            end
          end
        end
      end
      fh:close()
    end
  end
  table.sort(out, function(a, b)
    if a.ts ~= b.ts then
      return a.ts < b.ts
    end
    return a.turn < b.turn
  end)
  return out
end

---Format a token count compactly (`842`, `12.4k`, `3.18M`).
---@param n number|nil
---@return string
function M.format_tokens(n)
  local val = nonneg(n)
  if val >= 1e6 then
    return string.format("%.2fM", val / 1e6)
  elseif val >= 1e4 then
    return string.format("%.1fk", val / 1e3)
  elseif val >= 1e3 then
    return string.format("%.1fk", val / 1e3)
  end
  return tostring(math.floor(val + 0.5))
end

---Format a cost value cleanly (`$0.14`, `~$0.0042`, `0.14 EUR`).
---@param amount number|nil
---@param currency string|nil
---@param estimated boolean|nil
---@return string
function M.format_cost(amount, currency, estimated)
  local val = nonneg(amount)
  local prefix = estimated and "~" or ""
  local cur = type(currency) == "string" and currency ~= "" and currency or "USD"
  local num
  if val == 0 then
    num = "0.00"
  elseif val < 0.0001 then
    num = string.format("%.2e", val)
  elseif val < 0.01 then
    num = string.format("%.4f", val)
  elseif val < 100 then
    num = string.format("%.2f", val)
  else
    num = string.format("%.1f", val)
  end
  if cur == "USD" then
    return prefix .. "$" .. num
  end
  return prefix .. num .. " " .. cur
end

---@param map table<string, table>
---@param total_cost number
---@param total_tokens number
---@return table[]
local function rank_bucket(map, total_cost, total_tokens)
  local list = {}
  for _, entry in pairs(map) do
    local pct = 0
    if total_cost > 0 then
      pct = math.floor((entry.cost_amount / total_cost) * 100 + 0.5)
    elseif total_tokens > 0 then
      pct = math.floor((entry.total_tokens / total_tokens) * 100 + 0.5)
    end
    entry.pct = math.max(0, math.min(100, pct))
    list[#list + 1] = entry
  end
  table.sort(list, function(a, b)
    if a.cost_amount ~= b.cost_amount then
      return a.cost_amount > b.cost_amount
    end
    if a.total_tokens ~= b.total_tokens then
      return a.total_tokens > b.total_tokens
    end
    return a.key < b.key
  end)
  return list
end

---Build trend buckets matching `range` (`session`, `today`, `7d`, `30d`).
---@param records table[]
---@param range string
---@param now_ts integer
---@return { label: string, tokens: number, cost: number, is_current?: boolean }[]
local function build_trend(records, range, now_ts)
  local buckets = {}
  if range == "session" then
    local start = math.max(1, #records - 6)
    for i = start, #records do
      local rec = records[i]
      buckets[#buckets + 1] = {
        label = "T" .. tostring(rec.turn > 0 and rec.turn or i),
        tokens = rec.total_tokens,
        cost = rec.cost_amount,
        is_current = i == #records,
      }
    end
    return buckets
  end

  if range == "today" then
    local by_hour = {}
    local cur_hour = tonumber(os.date("%H", now_ts)) or 0
    local start_hour = math.max(0, cur_hour - 6)
    for h = start_hour, cur_hour do
      local key = string.format("%02dh", h)
      local bucket = { label = key, tokens = 0, cost = 0, is_current = h == cur_hour }
      by_hour[h] = bucket
      buckets[#buckets + 1] = bucket
    end
    for _, rec in ipairs(records) do
      local h = tonumber(os.date("%H", rec.ts))
      local bucket = h and by_hour[h]
      if bucket then
        bucket.tokens = bucket.tokens + rec.total_tokens
        bucket.cost = bucket.cost + rec.cost_amount
      end
    end
    return buckets
  end

  if range == "30d" then
    local week_secs = 7 * 86400
    for w = 1, 4 do
      buckets[w] = { label = "W" .. w, tokens = 0, cost = 0, is_current = w == 4 }
    end
    local start_ts = now_ts - 28 * 86400
    for _, rec in ipairs(records) do
      local idx = math.floor((rec.ts - start_ts) / week_secs) + 1
      idx = math.max(1, math.min(4, idx))
      buckets[idx].tokens = buckets[idx].tokens + rec.total_tokens
      buckets[idx].cost = buckets[idx].cost + rec.cost_amount
    end
    return buckets
  end

  -- Default: 7d daily buckets ending today.
  local by_day = {}
  local today_key = os.date("%Y-%m-%d", now_ts)
  for offset = 6, 0, -1 do
    local day_ts = now_ts - offset * 86400
    local key = os.date("%Y-%m-%d", day_ts) --[[@as string]]
    local label = key == today_key and "Today" or (
        os.date("%m-%d", day_ts) --[[@as string]]
      )
    local bucket = { label = label, tokens = 0, cost = 0, is_current = key == today_key }
    by_day[key] = bucket
    buckets[#buckets + 1] = bucket
  end
  for _, rec in ipairs(records) do
    local key = os.date("%Y-%m-%d", rec.ts)
    local bucket = by_day[key]
    if bucket then
      bucket.tokens = bucket.tokens + rec.total_tokens
      bucket.cost = bucket.cost + rec.cost_amount
    end
  end
  return buckets
end

---Aggregate a list of usage records into KPIs, breakdowns, and trend buckets.
---@param records table[]
---@param opts { range?: string, now_ts?: integer }|nil
---@return table summary
function M.summarize(records, opts)
  opts = type(opts) == "table" and opts or {}
  local range = opts.range or "7d"
  local now_ts = math.floor(nonneg(opts.now_ts or os.time()))
  local by_agent, by_model, by_project = {}, {}, {}
  local sessions, agents = {}, {}

  local totals = {
    turns = 0,
    sessions = 0,
    agents_count = 0,
    input_tokens = 0,
    output_tokens = 0,
    cached_read_tokens = 0,
    cached_write_tokens = 0,
    thought_tokens = 0,
    total_tokens = 0,
    cache_hit_pct = 0,
    cost_amount = 0,
    cost_currency = "USD",
    has_estimated = false,
  }

  local function accumulate(map, key, rec, extra)
    local entry = map[key]
    if not entry then
      entry = {
        key = key,
        turns = 0,
        input_tokens = 0,
        output_tokens = 0,
        cached_read_tokens = 0,
        total_tokens = 0,
        cost_amount = 0,
        cost_currency = rec.cost_currency,
        has_estimated = false,
      }
      if extra then
        for k, v in pairs(extra) do
          entry[k] = v
        end
      end
      map[key] = entry
    end
    entry.turns = entry.turns + 1
    entry.input_tokens = entry.input_tokens + rec.input_tokens
    entry.output_tokens = entry.output_tokens + rec.output_tokens
    entry.cached_read_tokens = entry.cached_read_tokens + rec.cached_read_tokens
    entry.total_tokens = entry.total_tokens + rec.total_tokens
    entry.cost_amount = entry.cost_amount + rec.cost_amount
    if rec.cost_estimated and rec.cost_amount > 0 then
      entry.has_estimated = true
    end
  end

  local norm_list = {}
  for _, raw in ipairs(records or {}) do
    local rec = M.normalize(raw)
    norm_list[#norm_list + 1] = rec
    totals.turns = totals.turns + 1
    totals.input_tokens = totals.input_tokens + rec.input_tokens
    totals.output_tokens = totals.output_tokens + rec.output_tokens
    totals.cached_read_tokens = totals.cached_read_tokens + rec.cached_read_tokens
    totals.cached_write_tokens = totals.cached_write_tokens + rec.cached_write_tokens
    totals.thought_tokens = totals.thought_tokens + rec.thought_tokens
    totals.total_tokens = totals.total_tokens + rec.total_tokens
    totals.cost_amount = totals.cost_amount + rec.cost_amount
    if rec.cost_currency ~= "" then
      totals.cost_currency = rec.cost_currency
    end
    if rec.cost_estimated and rec.cost_amount > 0 then
      totals.has_estimated = true
    end
    if rec.session_id ~= "" and not sessions[rec.session_id] then
      sessions[rec.session_id] = true
      totals.sessions = totals.sessions + 1
    end
    if rec.agent ~= "" and not agents[rec.agent] then
      agents[rec.agent] = true
      totals.agents_count = totals.agents_count + 1
    end
    accumulate(by_agent, rec.agent, rec)
    accumulate(by_model, rec.model, rec, { agent = rec.agent })
    local proj = rec.cwd ~= "" and rec.cwd or "(unknown)"
    accumulate(by_project, proj, rec)
  end

  local cache_denom = totals.input_tokens
  if totals.cached_read_tokens > totals.input_tokens then
    cache_denom = totals.input_tokens + totals.cached_read_tokens
  end
  if cache_denom > 0 and totals.cached_read_tokens > 0 then
    totals.cache_hit_pct = math.min(100, math.floor((totals.cached_read_tokens / cache_denom) * 100 + 0.5))
  end

  return {
    range = range,
    totals = totals,
    by_agent = rank_bucket(by_agent, totals.cost_amount, totals.total_tokens),
    by_model = rank_bucket(by_model, totals.cost_amount, totals.total_tokens),
    by_project = rank_bucket(by_project, totals.cost_amount, totals.total_tokens),
    trend = build_trend(norm_list, range, now_ts),
  }
end

---Export aggregated usage report and raw records to a JSON file.
---@param summary table
---@param records table[]
---@param target_path string|nil
---@return string|nil path
---@return string|nil err
function M.export_json(summary, records, target_path)
  local dir = M.dir()
  vim.fn.mkdir(dir, "p")
  local path = target_path or (dir .. "/export-" .. os.date("%Y%m%d-%H%M%S") .. ".json")
  local ok, encoded = pcall(vim.json.encode, {
    exported_at = os.date("!%Y-%m-%dT%H:%M:%SZ"),
    summary = summary,
    records = records or {},
  })
  if not ok or type(encoded) ~= "string" then
    return nil, "failed to encode usage export"
  end
  local fh, open_err = io.open(path, "wb")
  if not fh then
    return nil, tostring(open_err or "failed to open export file")
  end
  fh:write(encoded .. "\n")
  fh:close()
  return path, nil
end

return M
