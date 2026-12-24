-- OpenCode (`opencode stats --days N --models --json`) provider stats adapter.
--
-- Parses both overall OpenCode CLI statistics and a dedicated built-in
-- `opencode-go` subscription breakdown (estimating equivalent API value via the
-- local pricing table when OpenCode reports `cost = 0` for subscription models).
local storage = require("ade.storage.usage")

local M = {}

M.id = "opencode"
M.name = "opencode"

---@param value any
---@return number
local function num(value)
  local n = tonumber(value)
  if type(n) ~= "number" or n ~= n or n < 0 then
    return 0
  end
  return n
end

---@param range string|nil
---@return integer days
---@return string label
function M.range_to_days(range)
  if range == "today" then
    return 0, "today"
  elseif range == "session" then
    return 1, "1d"
  elseif range == "30d" then
    return 30, "30d"
  end
  return 7, "7d"
end

---@param provider_id string|nil
---@return boolean
local function is_go_provider(provider_id)
  if type(provider_id) ~= "string" then
    return false
  end
  local lower = provider_id:lower()
  return lower == "opencode-go" or lower == "opencode_go"
end

---Parse stdout of `opencode stats --days N --models --json`.
---@param raw string
---@param opts { days?: integer, range_label?: string, now_ts?: integer, pricing?: table }|nil
---@return table snapshot
function M.parse(raw, opts)
  opts = type(opts) == "table" and opts or {}
  local ts = opts.now_ts or os.time()
  local label = opts.range_label or (opts.days == 0 and "today" or (tostring(opts.days or 7) .. "d"))
  local src = "opencode stats --days " .. tostring(opts.days or 7)
  local ok, decoded = pcall(vim.json.decode, raw or "")
  if not ok or type(decoded) ~= "table" then
    return {
      id = M.id,
      name = M.name,
      kind = "stats",
      source = src,
      status = "error",
      error = "invalid JSON from opencode stats",
      fetched_at = ts,
    }
  end

  local tok = type(decoded.tokens) == "table" and decoded.tokens or {}
  local cache = type(tok.cache) == "table" and tok.cache or {}
  local input_tok = math.floor(num(tok.input))
  local output_tok = math.floor(num(tok.output))
  local reasoning_tok = math.floor(num(tok.reasoning))
  local cache_read = math.floor(num(cache.read))
  local cache_write = math.floor(num(cache.write))
  local total_tokens = input_tok + output_tok + reasoning_tok + cache_read + cache_write
  local cache_denom = input_tok + cache_read
  local cache_hit_pct = cache_denom > 0 and math.min(100, math.floor((cache_read / cache_denom) * 100 + 0.5)) or 0

  local models = {}
  local go_models = {}
  local other_models = {}
  local go_totals = {
    steps = 0,
    input_tokens = 0,
    output_tokens = 0,
    reasoning_tokens = 0,
    cache_read_tokens = 0,
    cache_write_tokens = 0,
    total_tokens = 0,
    cache_hit_pct = 0,
    estimated_cost = 0,
    cost_currency = "USD",
    models = go_models,
  }

  local function sort_models(list)
    table.sort(list, function(a, b)
      local ca = a.cost > 0 and a.cost or (a.estimated_cost or 0)
      local cb = b.cost > 0 and b.cost or (b.estimated_cost or 0)
      if ca ~= cb then
        return ca > cb
      end
      return a.total_tokens > b.total_tokens
    end)
  end

  if type(decoded.models) == "table" then
    for _, item in ipairs(decoded.models) do
      if type(item) == "table" then
        local m_info = type(item.model) == "table" and item.model or {}
        local mid = type(m_info.id) == "string" and m_info.id or (type(item.model) == "string" and item.model or nil)
        if mid and mid ~= "" then
          local provider_id = type(m_info.providerID) == "string" and m_info.providerID or nil
          local mt = type(item.tokens) == "table" and item.tokens or {}
          local mc = type(mt.cache) == "table" and mt.cache or {}
          local m_in = math.floor(num(mt.input))
          local m_out = math.floor(num(mt.output))
          local m_reason = math.floor(num(mt.reasoning))
          local m_cread = math.floor(num(mc.read))
          local m_cwrite = math.floor(num(mc.write))
          local mtotal = m_in + m_out + m_reason + m_cread + m_cwrite
          local mcost = num(item.cost)
          local est_cost = 0
          if mcost == 0 and opts.pricing then
            local est = storage.estimate_cost(mid, {
              input_tokens = m_in,
              output_tokens = m_out,
              thought_tokens = m_reason,
              cached_read_tokens = m_cread,
              cached_write_tokens = m_cwrite,
              total_tokens = mtotal,
            }, opts.pricing)
            if est then
              est_cost = est.amount
            end
          end
          local entry = {
            id = mid,
            provider = provider_id,
            is_go = is_go_provider(provider_id),
            steps = math.floor(num(item.steps)),
            input_tokens = m_in,
            output_tokens = m_out,
            reasoning_tokens = m_reason,
            cache_read_tokens = m_cread,
            total_tokens = mtotal,
            cost = mcost,
            estimated_cost = est_cost,
          }
          models[#models + 1] = entry
          if entry.is_go then
            go_models[#go_models + 1] = entry
            go_totals.steps = go_totals.steps + entry.steps
            go_totals.input_tokens = go_totals.input_tokens + m_in
            go_totals.output_tokens = go_totals.output_tokens + m_out
            go_totals.reasoning_tokens = go_totals.reasoning_tokens + m_reason
            go_totals.cache_read_tokens = go_totals.cache_read_tokens + m_cread
            go_totals.cache_write_tokens = go_totals.cache_write_tokens + m_cwrite
            go_totals.total_tokens = go_totals.total_tokens + mtotal
            go_totals.estimated_cost = go_totals.estimated_cost + (mcost > 0 and mcost or est_cost)
          else
            other_models[#other_models + 1] = entry
          end
        end
      end
    end
    sort_models(models)
    sort_models(go_models)
    sort_models(other_models)
  end

  local go_denom = go_totals.input_tokens + go_totals.cache_read_tokens
  if go_denom > 0 then
    go_totals.cache_hit_pct = math.min(100, math.floor((go_totals.cache_read_tokens / go_denom) * 100 + 0.5))
  end

  return {
    id = M.id,
    name = M.name,
    kind = "stats",
    source = src,
    badge = "live · " .. label,
    status = "ok",
    fetched_at = ts,
    stats = {
      sessions = math.floor(num(decoded.sessions)),
      prompts = math.floor(num(decoded.prompts)),
      steps = math.floor(num(decoded.steps)),
      input_tokens = input_tok,
      output_tokens = output_tok,
      reasoning_tokens = reasoning_tok,
      cache_read_tokens = cache_read,
      cache_write_tokens = cache_write,
      total_tokens = total_tokens,
      cache_hit_pct = cache_hit_pct,
      cost = num(decoded.cost),
      cost_currency = "USD",
      models = models,
      other_models = other_models,
      opencode_go = #go_models > 0 and go_totals or nil,
    },
  }
end

---@param opts { bin?: string, range?: string, pricing?: table, timeout_ms?: integer, now?: fun(): integer }|nil
---@param cb fun(snapshot: table)
function M.fetch(opts, cb)
  opts = type(opts) == "table" and opts or {}
  local now = opts.now or os.time
  local bin = opts.bin or "opencode"
  local days, range_label = M.range_to_days(opts.range)
  local src = "opencode stats --days " .. tostring(days)

  if vim.fn.executable(bin) ~= 1 then
    cb({
      id = M.id,
      name = M.name,
      kind = "stats",
      source = src,
      status = "unavailable",
      error = bin .. " not found in PATH",
      fetched_at = now(),
    })
    return
  end

  vim.system(
    { bin, "stats", "--days", tostring(days), "--models", "--json" },
    { text = true, stdin = false, timeout = opts.timeout_ms or 8000 },
    function(res)
      vim.schedule(function()
        if res.code ~= 0 then
          local msg = vim.trim((res.stderr or "") ~= "" and res.stderr or (res.stdout or ""))
          cb({
            id = M.id,
            name = M.name,
            kind = "stats",
            source = src,
            status = "error",
            error = msg ~= "" and msg:match("([^\r\n]+)") or ("exit " .. tostring(res.code)),
            fetched_at = now(),
          })
          return
        end
        cb(M.parse(res.stdout or "", {
          days = days,
          range_label = range_label,
          now_ts = now(),
          pricing = opts.pricing,
        }))
      end)
    end
  )
end

return M
