-- Codex provider quota adapter.
--
-- Primary source: official `codex app-server` JSON-RPC (`account/rateLimits/read`)
-- over a short-lived libuv stdio child process for live online 5h/Weekly limits.
-- Fallback: newest local rollout log under `~/.codex/sessions/**/rollout-*.jsonl`
-- when the CLI is unavailable or offline.
local M = {}

local uv = vim.uv

M.id = "codex"
M.name = "codex"

---@return string
function M.default_sessions_dir()
  local home = uv.os_homedir() or vim.fn.expand("~")
  return home .. "/.codex/sessions"
end

---@param mins number|nil
---@param fallback string
---@return string
local function window_label(mins, fallback)
  local m = tonumber(mins)
  if not m or m <= 0 then
    return fallback
  end
  if m == 300 then
    return "5h"
  elseif m == 10080 then
    return "Weekly"
  elseif m % 1440 == 0 then
    return tostring(math.floor(m / 1440)) .. "d"
  elseif m % 60 == 0 then
    return tostring(math.floor(m / 60)) .. "h"
  end
  return tostring(math.floor(m)) .. "m"
end

---@param rl table
---@param opts { source: string, live: boolean, now_ts: integer }
---@return table|nil
local function normalize_rate_limits(rl, opts)
  if type(rl) ~= "table" then
    return nil
  end
  local ts = opts.now_ts or os.time()
  local buckets = {}
  local all_expired = true

  local function add_window(slot, id, fallback)
    if type(slot) ~= "table" then
      return
    end
    local used_raw = slot.usedPercent ~= nil and slot.usedPercent or slot.used_percent
    if used_raw == nil then
      return
    end
    local used = math.max(0, math.min(100, tonumber(used_raw) or 0))
    local reset_at = tonumber(slot.resetsAt ~= nil and slot.resetsAt or slot.resets_at)
    local duration = slot.windowDurationMins ~= nil and slot.windowDurationMins or slot.window_minutes
    local expired = reset_at ~= nil and reset_at <= ts
    if not expired then
      all_expired = false
    end
    local rem = expired and 100 or math.max(0, math.min(100, math.floor(100 - used + 0.5)))
    local win = window_label(duration, fallback)
    buckets[#buckets + 1] = {
      id = id,
      group = "Codex",
      window = win,
      label = "Codex · " .. win,
      remaining_pct = rem,
      used_pct = 100 - rem,
      reset_at = reset_at,
      expired = expired,
    }
  end

  add_window(rl.primary, "codex-primary", "5h")
  add_window(rl.secondary, "codex-secondary", "Weekly")
  if #buckets == 0 then
    return nil
  end

  local plan = rl.planType ~= nil and rl.planType or rl.plan_type
  plan = type(plan) == "string" and plan ~= "" and plan or nil
  local badge
  if opts.live then
    badge = plan and ("live · " .. plan) or "live"
  else
    badge = all_expired and "reset" or "local log"
  end
  return {
    id = M.id,
    name = M.name,
    kind = "quota",
    source = opts.source .. (plan and not opts.live and (" (" .. plan .. ")") or ""),
    badge = badge,
    stale = not opts.live and all_expired,
    plan = plan,
    status = "ok",
    fetched_at = ts,
    buckets = buckets,
  }
end

---Parse a JSON-RPC `account/rateLimits/read` response object (or raw JSON line).
---@param response string|table
---@param now_ts integer|nil
---@return table|nil snapshot
function M.parse_rpc_response(response, now_ts)
  local decoded = response
  if type(response) == "string" then
    local ok, parsed = pcall(vim.json.decode, response)
    if not ok then
      return nil
    end
    decoded = parsed
  end
  if type(decoded) ~= "table" then
    return nil
  end
  local result = type(decoded.result) == "table" and decoded.result or decoded
  local rl = type(result.rateLimits) == "table" and result.rateLimits or nil
  if not rl and type(result.rateLimitsByLimitId) == "table" then
    rl = result.rateLimitsByLimitId.codex
    if not rl then
      for _, v in pairs(result.rateLimitsByLimitId) do
        if type(v) == "table" then
          rl = v
          break
        end
      end
    end
  end
  return normalize_rate_limits(rl, {
    source = "codex app-server",
    live = true,
    now_ts = now_ts or os.time(),
  })
end

---Extract the latest `rate_limits` payload from a list of rollout JSONL lines.
---@param lines string[]
---@param now_ts integer|nil
---@return table|nil snapshot
function M.parse_rollout_lines(lines, now_ts)
  local ts = now_ts or os.time()
  if type(lines) ~= "table" then
    return nil
  end
  for i = #lines, 1, -1 do
    local line = lines[i]
    if type(line) == "string" and line:find('"rate_limits"', 1, true) then
      local ok, decoded = pcall(vim.json.decode, line)
      local payload = ok and type(decoded) == "table" and decoded.payload or nil
      local rl = type(payload) == "table" and type(payload.rate_limits) == "table" and payload.rate_limits or nil
      local snap = normalize_rate_limits(rl, {
        source = "~/.codex/sessions",
        live = false,
        now_ts = ts,
      })
      if snap then
        return snap
      end
    end
  end
  return nil
end

---@param dir string
---@return string[]
local function list_dir_desc(dir)
  local handle = uv.fs_scandir(dir)
  if not handle then
    return {}
  end
  local names = {}
  while true do
    local name = uv.fs_scandir_next(handle)
    if not name then
      break
    end
    names[#names + 1] = name
  end
  table.sort(names, function(a, b)
    return a > b
  end)
  return names
end

---Collect up to `limit` newest `rollout-*.jsonl` file paths under `root`.
---@param root string
---@param limit integer
---@return string[]
local function newest_rollouts(root, limit)
  local found = {}
  local function walk(dir, depth)
    if #found >= limit or depth > 4 then
      return
    end
    for _, name in ipairs(list_dir_desc(dir)) do
      if #found >= limit then
        return
      end
      local path = dir .. "/" .. name
      local stat = uv.fs_stat(path)
      if stat and stat.type == "directory" then
        walk(path, depth + 1)
      elseif stat and stat.type == "file" and name:match("%.jsonl$") then
        found[#found + 1] = path
      end
    end
  end
  walk(root, 0)
  return found
end

---@param opts { sessions_dir?: string, max_files?: integer, now?: fun(): integer }
---@return table snapshot
local function fetch_local_rollout(opts)
  local now = opts.now or os.time
  local root = opts.sessions_dir or M.default_sessions_dir()
  local files = newest_rollouts(root, opts.max_files or 8)
  local ts = now()
  for _, path in ipairs(files) do
    local ok, lines = pcall(vim.fn.readfile, path)
    if ok and type(lines) == "table" then
      local snap = M.parse_rollout_lines(lines, ts)
      if snap then
        return snap
      end
    end
  end
  return {
    id = M.id,
    name = M.name,
    kind = "quota",
    source = "~/.codex/sessions",
    status = "unavailable",
    error = #files == 0 and "codex not found and no local session logs" or "no rate limit events in recent logs",
    fetched_at = ts,
  }
end

---Query live rate limits via official `codex app-server` JSON-RPC.
---@param bin string
---@param timeout_ms integer
---@param now fun(): integer
---@param cb fun(snap: table|nil)
local function fetch_live_rpc(bin, timeout_ms, now, cb)
  if vim.fn.executable(bin) ~= 1 then
    cb(nil)
    return
  end

  local stdin = uv.new_pipe(false)
  local stdout = uv.new_pipe(false)
  local stderr = uv.new_pipe(false)
  local timer = uv.new_timer()
  local settled = false
  local handle = nil
  local buf = ""

  local function finish(snap)
    if settled then
      return
    end
    settled = true
    if timer and not timer:is_closing() then
      pcall(timer.stop, timer)
      pcall(timer.close, timer)
    end
    for _, pipe in ipairs({ stdin, stdout, stderr }) do
      if pipe and not pipe:is_closing() then
        pcall(pipe.read_stop, pipe)
        pcall(pipe.close, pipe)
      end
    end
    if handle and not handle:is_closing() then
      pcall(handle.kill, handle, "sigterm")
      pcall(handle.close, handle)
    end
    vim.schedule(function()
      cb(snap)
    end)
  end

  local proc = uv.spawn(bin, {
    args = { "app-server" },
    stdio = { stdin, stdout, stderr },
  }, function()
    finish(nil)
  end)
  if not proc then
    finish(nil)
    return
  end
  handle = proc

  timer:start(timeout_ms, 0, function()
    finish(nil)
  end)

  stderr:read_start(function() end)
  stdout:read_start(function(err, chunk)
    if err or not chunk then
      finish(nil)
      return
    end
    buf = buf .. chunk
    while true do
      local nl = buf:find("\n", 1, true)
      if not nl then
        break
      end
      local line = buf:sub(1, nl - 1):gsub("\r$", "")
      buf = buf:sub(nl + 1)
      if line ~= "" and line:find('"id"', 1, true) then
        local ok, obj = pcall(vim.json.decode, line)
        if ok and type(obj) == "table" and obj.id == 2 then
          finish(M.parse_rpc_response(obj, now()))
          return
        end
      end
    end
  end)

  local payload = table.concat({
    vim.json.encode({
      jsonrpc = "2.0",
      id = 1,
      method = "initialize",
      params = { clientInfo = { name = "ade.nvim", version = "0.1.0" } },
    }),
    vim.json.encode({ jsonrpc = "2.0", method = "initialized" }),
    vim.json.encode({ jsonrpc = "2.0", id = 2, method = "account/rateLimits/read", params = vim.empty_dict() }),
    "",
  }, "\n")
  stdin:write(payload)
end

---@param opts { bin?: string, timeout_ms?: integer, sessions_dir?: string, max_files?: integer, live?: boolean, now?: fun(): integer }|nil
---@param cb fun(snapshot: table)
function M.fetch(opts, cb)
  opts = type(opts) == "table" and opts or {}
  local now = opts.now or os.time
  local bin = opts.bin or "codex"
  if opts.live == false then
    cb(fetch_local_rollout(opts))
    return
  end
  fetch_live_rpc(bin, opts.timeout_ms or 6000, now, function(snap)
    if snap then
      cb(snap)
      return
    end
    cb(fetch_local_rollout(opts))
  end)
end

return M
