-- Antigravity (`agy usage --json`) provider quota adapter.
local M = {}

M.id = "antigravity"
M.name = "antigravity"

---Parse an ISO-8601 UTC timestamp (`YYYY-MM-DDTHH:MM:SSZ`) into a Unix epoch
---in seconds, independent of the host timezone.
---@param iso string|nil
---@return integer|nil
function M.parse_iso_utc(iso)
  if type(iso) ~= "string" or iso == "" then
    return nil
  end
  local y, mo, d, h, mi, s = iso:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)")
  if not y then
    return nil
  end
  local ref = os.time()
  local utc_ref = os.time(os.date("!*t", ref) --[[@as osdate]])
  local tz_offset = os.difftime(ref, utc_ref)
  local local_ts = os.time({
    year = tonumber(y),
    month = tonumber(mo),
    day = tonumber(d),
    hour = tonumber(h),
    min = tonumber(mi),
    sec = tonumber(s),
    isdst = false,
  })
  return math.floor(local_ts + tz_offset)
end

---@param group_name string
---@return string
local function short_group(group_name)
  local lower = group_name:lower()
  if lower:find("gemini", 1, true) then
    return "Gemini"
  elseif lower:find("claude", 1, true) and lower:find("gpt", 1, true) then
    return "Claude & GPT"
  elseif lower:find("claude", 1, true) then
    return "Claude"
  end
  return group_name
end

---@param window string|nil
---@param name string|nil
---@return string
local function short_window(window, name)
  local w = type(window) == "string" and window:lower() or ""
  if w == "5h" then
    return "5h"
  elseif w == "weekly" or w == "7d" then
    return "Weekly"
  end
  local n = type(name) == "string" and name:lower() or ""
  if n:find("five hour", 1, true) or n:find("5h", 1, true) then
    return "5h"
  elseif n:find("weekly", 1, true) then
    return "Weekly"
  end
  return window or name or "Quota"
end

---Parse stdout of `agy usage --json` into a normalized provider snapshot.
---@param raw string
---@param now_ts integer|nil
---@return table snapshot
function M.parse(raw, now_ts)
  local ts = now_ts or os.time()
  local ok, decoded = pcall(vim.json.decode, raw or "")
  if not ok or type(decoded) ~= "table" then
    return {
      id = M.id,
      name = M.name,
      kind = "quota",
      source = "agy usage --json",
      status = "error",
      error = "invalid JSON from agy usage",
      fetched_at = ts,
    }
  end
  local data = type(decoded.command) == "table" and decoded.command.data or decoded.data
  local groups = type(data) == "table" and type(data.groups) == "table" and data.groups or nil
  if not groups then
    return {
      id = M.id,
      name = M.name,
      kind = "quota",
      source = "agy usage --json",
      status = "error",
      error = decoded.error or "no quota groups in agy response",
      fetched_at = ts,
    }
  end

  local buckets = {}
  for _, group in ipairs(groups) do
    if type(group) == "table" and type(group.buckets) == "table" then
      local gname = short_group(type(group.name) == "string" and group.name or "Quota")
      for _, bucket in ipairs(group.buckets) do
        if type(bucket) == "table" then
          local frac = tonumber(bucket.remaining_fraction)
          if frac ~= nil then
            local rem = math.max(0, math.min(100, math.floor(frac * 100 + 0.5)))
            local win_label = short_window(bucket.window, bucket.name)
            buckets[#buckets + 1] = {
              id = tostring(bucket.id or (gname .. "-" .. win_label)),
              group = gname,
              window = win_label,
              label = gname .. " · " .. win_label,
              remaining_pct = rem,
              used_pct = 100 - rem,
              reset_at = M.parse_iso_utc(bucket.reset_time),
            }
          end
        end
      end
    end
  end

  -- Sort so 5h precedes Weekly within each group.
  local order = { ["5h"] = 1, Weekly = 2 }
  local group_order = {}
  for i, b in ipairs(buckets) do
    if not group_order[b.group] then
      group_order[b.group] = i
    end
  end
  table.sort(buckets, function(a, b)
    if group_order[a.group] ~= group_order[b.group] then
      return group_order[a.group] < group_order[b.group]
    end
    local oa, ob = order[a.window] or 9, order[b.window] or 9
    if oa ~= ob then
      return oa < ob
    end
    return a.label < b.label
  end)

  return {
    id = M.id,
    name = M.name,
    kind = "quota",
    source = "agy usage --json",
    badge = "live",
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
  local bin = opts.bin or "agy"
  if vim.fn.executable(bin) ~= 1 then
    cb({
      id = M.id,
      name = M.name,
      kind = "quota",
      source = "agy usage --json",
      status = "unavailable",
      error = bin .. " not found in PATH",
      fetched_at = now(),
    })
    return
  end

  vim.system(
    { bin, "usage", "--json" },
    { text = true, stdin = false, timeout = opts.timeout_ms or 8000 },
    function(res)
      vim.schedule(function()
        if res.code ~= 0 then
          local msg = vim.trim((res.stderr or "") ~= "" and res.stderr or (res.stdout or ""))
          cb({
            id = M.id,
            name = M.name,
            kind = "quota",
            source = "agy usage --json",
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
