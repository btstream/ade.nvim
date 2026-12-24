-- OpenCode Go (`opencode api get /api/experimental/usage/limits`) live quota adapter.
--
-- Queries the official OpenCode CLI experimental limits endpoint asynchronously
-- without touching credentials, returning normalized 5h rolling, Weekly, and
-- Monthly remaining percentages and reset timestamps.
local M = {}

M.id = "opencode_go"
M.name = "opencode-go"

---@param value any
---@return integer|nil
local function normalize_ts(value)
  local n = tonumber(value)
  if not n or n ~= n or n <= 0 then
    return nil
  end
  -- OpenCode returns millisecond Unix timestamps (`1798105725513`); accept
  -- seconds too so both shapes normalize cleanly.
  if n > 1e12 then
    return math.floor(n / 1000)
  end
  return math.floor(n)
end

---Parse stdout of `opencode api get /api/experimental/usage/limits`.
---@param raw string
---@param now_ts integer|nil
---@return table snapshot
function M.parse(raw, now_ts)
  local ts = now_ts or os.time()
  local src = "opencode api /usage/limits"
  local ok, decoded = pcall(vim.json.decode, raw or "")
  if not ok or type(decoded) ~= "table" then
    return {
      id = M.id,
      name = M.name,
      kind = "quota",
      source = src,
      status = "error",
      error = "invalid JSON from opencode api",
      fetched_at = ts,
    }
  end

  local data = type(decoded.data) == "table" and decoded.data or decoded
  local go = type(data) == "table" and type(data.go) == "table" and data.go or nil
  if not go then
    return {
      id = M.id,
      name = M.name,
      kind = "quota",
      source = src,
      status = "unavailable",
      error = "no OpenCode Go subscription quota in response",
      fetched_at = ts,
    }
  end

  local buckets = {}
  local windows = {
    { key = "rolling", id = "opencode-go-5h", win = "5h", label = "Go · 5h" },
    { key = "weekly", id = "opencode-go-weekly", win = "Weekly", label = "Go · Weekly" },
    { key = "monthly", id = "opencode-go-monthly", win = "Monthly", label = "Go · Monthly" },
  }
  for _, spec in ipairs(windows) do
    local slot = go[spec.key]
    if type(slot) == "table" and slot.percent ~= nil then
      local used = math.max(0, math.min(100, tonumber(slot.percent) or 0))
      local reset_at = normalize_ts(slot.resetsAt or slot.resets_at)
      local expired = reset_at ~= nil and reset_at <= ts
      local rem = expired and 100 or math.max(0, math.min(100, math.floor(100 - used + 0.5)))
      if slot.limited == true and not expired then
        rem = 0
      end
      buckets[#buckets + 1] = {
        id = spec.id,
        group = "OpenCode Go",
        window = spec.win,
        label = spec.label,
        remaining_pct = rem,
        used_pct = 100 - rem,
        limited = slot.limited == true,
        reset_at = reset_at,
      }
    end
  end

  local ws = type(data.workspace) == "table" and type(data.workspace.name) == "string" and data.workspace.name or nil
  local badge = (ws and ws ~= "") and ("live · " .. ws) or "live"

  return {
    id = M.id,
    name = M.name,
    kind = "quota",
    source = src,
    badge = badge,
    workspace = ws,
    status = "ok",
    fetched_at = ts,
    buckets = buckets,
  }
end

---@param opts { bin?: string, timeout_ms?: integer, now?: fun(): integer }|nil
---@param cb fun(snapshot: table)
function M.fetch(opts, cb)
  opts = type(opts) == "table" and opts or {}
  local now = opts.now or os.time
  local bin = opts.bin or "opencode"
  local src = "opencode api /usage/limits"

  if vim.fn.executable(bin) ~= 1 then
    cb({
      id = M.id,
      name = M.name,
      kind = "quota",
      source = src,
      status = "unavailable",
      error = bin .. " not found in PATH",
      fetched_at = now(),
    })
    return
  end

  vim.system(
    { bin, "api", "get", "/api/experimental/usage/limits" },
    { text = true, stdin = false, timeout = opts.timeout_ms or 8000 },
    function(res)
      vim.schedule(function()
        if res.code ~= 0 then
          local msg = vim.trim((res.stderr or "") ~= "" and res.stderr or (res.stdout or ""))
          cb({
            id = M.id,
            name = M.name,
            kind = "quota",
            source = src,
            status = "error",
            error = msg ~= "" and msg:match("([^\r\n]+)") or ("exit " .. tostring(res.code)),
            fetched_at = now(),
          })
          return
        end
        cb(M.parse(res.stdout or "", now()))
      end)
    end
  )
end

return M
