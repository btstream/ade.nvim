-- Application service for local usage monitoring (`:Ade usage`).
--
-- Captures per-turn ACP token/cost telemetry into both the active session's
-- in-memory history and the persistent monthly JSONL ledger, and drives the
-- floating Usage Monitor window via `ade.app.presenter`.
local storage = require("ade.storage.usage")
local providers = require("ade.usage.providers")

local Usage = {}
Usage.__index = Usage

local VALID_RANGES = {
  session = true,
  today = true,
  ["7d"] = true,
  ["30d"] = true,
}

local VALID_VIEWS = {
  providers = true,
  overview = true,
  models = true,
  projects = true,
  turns = true,
}

---@param value any
---@return number
local function num(value)
  local n = tonumber(value)
  if type(n) ~= "number" or n ~= n or n < 0 then
    return 0
  end
  return n
end

---@param tbl table|nil
---@param keys string[]
---@return number
local function pick_num(tbl, keys)
  if type(tbl) ~= "table" then
    return 0
  end
  for _, key in ipairs(keys) do
    if tbl[key] ~= nil then
      return num(tbl[key])
    end
  end
  return 0
end

---@param session table|nil
---@return string
local function session_model(session)
  if type(session) ~= "table" then
    return "unknown"
  end
  if type(session.model) == "string" and session.model ~= "" then
    return session.model
  end
  if type(session.config_options) == "table" then
    for _, opt in ipairs(session.config_options) do
      if type(opt) == "table" and (opt.category == "model" or opt.id == "model") then
        local val = opt.currentValue or opt.value
        if type(val) == "string" and val ~= "" then
          return val
        end
      end
    end
  end
  if type(session.models) == "table" and type(session.models.currentModelId) == "string" then
    return session.models.currentModelId
  end
  return "unknown"
end

---@param session table|nil
---@return string
local function session_agent(session)
  if type(session) ~= "table" then
    return "unknown"
  end
  if type(session.agent) == "string" and session.agent ~= "" then
    return session.agent
  end
  if type(session.profile) == "table" and type(session.profile.name) == "string" and session.profile.name ~= "" then
    return session.profile.name
  end
  return "unknown"
end

---@param range string
---@param now_ts integer
---@return integer
local function range_since(range, now_ts)
  if range == "today" then
    local t = os.date("*t", now_ts) --[[@as osdate]]
    t.hour, t.min, t.sec = 0, 0, 0
    return os.time(t)
  elseif range == "30d" then
    return now_ts - 30 * 86400
  end
  -- default: 7d
  return now_ts - 6 * 86400
end

---@param opts { state: fun(): table, config: fun(): table, notify: fun(msg: string, level?: integer), presenter: table, now?: fun(): integer, providers?: table }
---@return table
function Usage.new(opts)
  local cfg = opts.config and opts.config() or {}
  local pcfg = type(cfg.usage) == "table" and type(cfg.usage.providers) == "table" and cfg.usage.providers or {}
  return setmetatable({
    get_state = opts.state,
    config = opts.config,
    notify = opts.notify or function() end,
    presenter = opts.presenter,
    providers = opts.providers or providers,
    now = opts.now or os.time,
    handle = nil,
    range = "7d",
    active_view = pcfg.enabled == false and "overview" or "providers",
  }, Usage)
end

---@return table|nil
function Usage:current_session()
  local S = self.get_state and self.get_state() or nil
  return S and S.sess and S.sess.current or nil
end

---Record usage for a completed prompt turn.
---
---Combines ACP `result.usage` (per-turn token breakdown) with `session.usage`
---(cumulative context window and reported cost), deduplicating cumulative
---`usage_update.cost` into per-turn deltas and falling back to configured
---per-1M-token USD estimates when the agent omits cost.
---@param session table|nil
---@param turn integer|nil
---@param result table|nil
---@return table|nil record
function Usage:record_turn(session, turn, result)
  if type(session) ~= "table" then
    return nil
  end
  local cfg = self.config and self.config() or {}
  local ucfg = type(cfg.usage) == "table" and cfg.usage or {}

  local res_usage = type(result) == "table" and type(result.usage) == "table" and result.usage or nil
  local sess_usage = type(session.usage) == "table" and session.usage or nil

  local input_tok = pick_num(res_usage, { "inputTokens", "input_tokens", "promptTokens", "prompt_tokens" })
  local output_tok = pick_num(res_usage, { "outputTokens", "output_tokens", "completionTokens", "completion_tokens" })
  local cached_read = pick_num(res_usage, { "cachedReadTokens", "cached_read_tokens", "cacheReadInputTokens" })
  local cached_write = pick_num(res_usage, { "cachedWriteTokens", "cached_write_tokens", "cacheCreationInputTokens" })
  local thought_tok = pick_num(res_usage, { "thoughtTokens", "thought_tokens", "reasoningTokens" })
  local total_tok = pick_num(res_usage, { "totalTokens", "total_tokens" })

  local ctx_used = sess_usage and num(sess_usage.used) or 0
  local ctx_size = sess_usage and num(sess_usage.size) or 0
  local prev_ctx = num(session._usage_last_ctx_used)
  if total_tok == 0 and input_tok == 0 and output_tok == 0 and ctx_used > prev_ctx then
    -- Fallback for agents that only emit `usage_update.used` without
    -- `result.usage`: approximate turn tokens from the context delta.
    total_tok = ctx_used - prev_ctx
  end
  session._usage_last_ctx_used = ctx_used

  -- Resolve turn cost delta without double-counting cumulative session costs.
  local cost_amount = 0
  local cost_currency = "USD"
  local cost_estimated = false

  local reported_cost = sess_usage and type(sess_usage.cost) == "table" and sess_usage.cost or nil
  local prev_reported = num(session._usage_last_cost)
  if reported_cost and num(reported_cost.amount) > 0 then
    local cur_amt = num(reported_cost.amount)
    cost_currency = type(reported_cost.currency) == "string" and reported_cost.currency ~= "" and reported_cost.currency
      or "USD"
    if cur_amt >= prev_reported then
      cost_amount = cur_amt - prev_reported
    else
      cost_amount = cur_amt
    end
    session._usage_last_cost = cur_amt
  elseif type(result) == "table" and type(result.cost) == "table" and num(result.cost.amount) > 0 then
    cost_amount = num(result.cost.amount)
    cost_currency = type(result.cost.currency) == "string" and result.cost.currency ~= "" and result.cost.currency
      or "USD"
  end

  local model = session_model(session)
  local agent = session_agent(session)
  if cost_amount == 0 and (total_tok > 0 or input_tok > 0 or output_tok > 0) then
    local est = storage.estimate_cost(model, {
      input_tokens = input_tok,
      output_tokens = output_tok,
      cached_read_tokens = cached_read,
      cached_write_tokens = cached_write,
      thought_tokens = thought_tok,
      total_tokens = total_tok,
    }, ucfg.pricing)
    if est then
      cost_amount = est.amount
      cost_currency = est.currency
      cost_estimated = true
      -- Surface accumulated estimated cost on `session.usage` so the Toolbar
      -- can display `~$0.xx` even when the agent never sends `usage_update.cost`.
      session.usage = type(session.usage) == "table" and session.usage or {}
      local prev_est = type(session.usage.estimated_cost) == "table" and num(session.usage.estimated_cost.amount) or 0
      session.usage.estimated_cost = {
        amount = prev_est + est.amount,
        currency = est.currency,
        estimated = true,
      }
    end
  end

  -- Ignore completely empty turns with zero telemetry.
  if total_tok == 0 and input_tok == 0 and output_tok == 0 and cost_amount == 0 and ctx_used == 0 then
    return nil
  end

  local record = storage.normalize({
    ts = self.now(),
    session_id = session.id or "",
    agent = agent,
    model = model,
    cwd = session.cwd or "",
    turn = turn or session.turn or 0,
    input_tokens = input_tok,
    output_tokens = output_tok,
    cached_read_tokens = cached_read,
    cached_write_tokens = cached_write,
    thought_tokens = thought_tok,
    total_tokens = total_tok,
    context_used = ctx_used,
    context_size = ctx_size,
    cost_amount = cost_amount,
    cost_currency = cost_currency,
    cost_estimated = cost_estimated,
  })

  session.usage_history = type(session.usage_history) == "table" and session.usage_history or {}
  session.usage_history[#session.usage_history + 1] = record

  if ucfg.enabled ~= false then
    storage.append(record, { retention_days = ucfg.retention_days })
  end

  if self.handle and self.handle.is_open and self.handle.is_open() then
    self:refresh()
  end
  return record
end

---@param range string|nil
---@return table[]
function Usage:records_for(range)
  local r = VALID_RANGES[range] and range or self.range or "7d"
  local now_ts = self.now()
  if r == "session" then
    local current = self:current_session()
    if current and type(current.usage_history) == "table" and #current.usage_history > 0 then
      return vim.list_slice(current.usage_history)
    end
    if current and type(current.id) == "string" and current.id ~= "" then
      local all = storage.read_range(now_ts - 30 * 86400, now_ts)
      local matched = {}
      for _, rec in ipairs(all) do
        if rec.session_id == current.id then
          matched[#matched + 1] = rec
        end
      end
      return matched
    end
    return {}
  end
  return storage.read_range(range_since(r, now_ts), now_ts)
end

---Build the immutable view snapshot consumed by `ade.ui.usage`.
---@param range string|nil
---@param active_view string|nil
---@return table
function Usage:view(range, active_view)
  if VALID_RANGES[range] then
    self.range = range
  end
  if type(active_view) == "string" and active_view ~= "" then
    self.active_view = active_view
  end
  local cfg = self.config and self.config() or {}
  local ucfg = type(cfg.usage) == "table" and cfg.usage or {}
  local now_ts = self.now()
  local records = self:records_for(self.range)
  local summary = storage.summarize(records, { range = self.range, now_ts = now_ts })
  local current = self:current_session()
  local cur_usage = current and type(current.usage) == "table" and current.usage or nil
  local session_records = self:records_for("session")
  local provider_snaps = self.providers.snapshot(cfg, { range = self.range, now = self.now })
  local provider_meta = type(self.providers.meta) == "function"
      and self.providers.meta(cfg, { range = self.range, now = self.now })
    or nil

  return {
    range = self.range,
    view = self.active_view,
    summary = summary,
    records = records,
    session_records = session_records,
    providers = provider_snaps,
    providers_meta = provider_meta,
    now_ts = now_ts,
    current_context = cur_usage and {
      used = num(cur_usage.used),
      size = num(cur_usage.size),
      cost = cur_usage.cost or cur_usage.estimated_cost,
      estimated = cur_usage.cost == nil and cur_usage.estimated_cost ~= nil,
    } or nil,
    icons = self.presenter.icons(cfg.ui and cfg.ui.icons),
    icon_overrides = cfg.ui and cfg.ui.icon_overrides or {},
    warn_pct = ucfg.warn_pct or 70,
    critical_pct = ucfg.critical_pct or 90,
    on_range = function(next_range)
      if VALID_RANGES[next_range] then
        self.range = next_range
        self:refresh()
        self:refresh_providers(false)
      end
    end,
    on_view = function(next_view)
      if VALID_VIEWS[next_view] then
        self.active_view = next_view
        self:refresh()
        if next_view == "providers" then
          self:refresh_providers(false)
        end
      end
    end,
    on_refresh = function()
      self:refresh()
      self:refresh_providers(true)
    end,
    on_export = function()
      return self:export(self.range)
    end,
    on_close = function()
      self.handle = nil
    end,
  }
end

---@param force boolean|nil
function Usage:refresh_providers(force)
  local cfg = self.config and self.config() or {}
  self.providers.refresh(cfg, { range = self.range, force = force == true, now = self.now }, function()
    self:refresh()
  end)
end

function Usage:refresh()
  if self.handle and self.handle.is_open and self.handle.is_open() then
    self.handle.update(self:view())
  end
end

---@param range string|nil
---@return string|nil path
function Usage:export(range)
  local r = VALID_RANGES[range] and range or self.range or "7d"
  local records = self:records_for(r)
  local summary = storage.summarize(records, { range = r, now_ts = self.now() })
  local path, err = storage.export_json(summary, records)
  if not path then
    self.notify("Usage export failed: " .. tostring(err), vim.log.levels.ERROR)
    return nil
  end
  self.notify("Usage exported to " .. vim.fn.fnamemodify(path, ":~"), vim.log.levels.INFO)
  return path
end

---@param arg string|nil optional range (`session|today|7d|30d`) or view (`providers|overview|models|projects|turns`)
function Usage:open(arg)
  if VALID_RANGES[arg] then
    self.range = arg
  elseif VALID_VIEWS[arg] then
    self.active_view = arg
  end
  local snap = self:view(self.range, self.active_view)
  if self.handle and self.handle.is_open and self.handle.is_open() then
    self.handle.update(snap)
  else
    self.handle = self.presenter.open_usage(snap)
  end
  self:refresh_providers(false)
end

function Usage:dispose()
  if self.handle and self.handle.close then
    pcall(self.handle.close)
  end
  self.handle = nil
end

return Usage
