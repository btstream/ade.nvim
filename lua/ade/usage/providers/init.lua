-- Async provider quota & stats registry with persistent disk caching,
-- stale-while-revalidate refreshes, cross-instance mtime hydration, failure
-- backoff, and in-flight request deduplication.
local antigravity = require("ade.usage.providers.antigravity")
local codex = require("ade.usage.providers.codex")
local opencode_go = require("ade.usage.providers.opencode_go")
local opencode = require("ade.usage.providers.opencode")
local storage = require("ade.storage.usage")

local M = {}

local uv = vim.uv

local ORDER = { "antigravity", "codex", "opencode_go", "opencode" }
local ADAPTERS = {
  antigravity = antigravity,
  codex = codex,
  opencode_go = opencode_go,
  opencode = opencode,
}

local DEFAULT_BINS = {
  antigravity = "agy",
  codex = "codex",
  opencode_go = "opencode",
  opencode = "opencode",
}

local cache = {}
local cache_updated_at = nil
local cache_loaded_dir = nil
local cache_mtime_key = nil
local inflight = {}

---@return string
function M.cache_path()
  return storage.dir() .. "/provider_cache.json"
end

---@param stat table|nil
---@return string|nil
local function stat_key(stat)
  if type(stat) ~= "table" or type(stat.mtime) ~= "table" then
    return nil
  end
  return tostring(stat.mtime.sec or 0) .. ":" .. tostring(stat.mtime.nsec or 0) .. ":" .. tostring(stat.size or 0)
end

---Hydrate or hot-reload the in-memory provider cache from disk when the storage
---directory changes or another Neovim instance updates `provider_cache.json`.
local function ensure_loaded()
  local dir = storage.dir()
  local path = M.cache_path()
  local key = stat_key(uv.fs_stat(path))
  if cache_loaded_dir == dir and cache_mtime_key == key then
    return
  end
  cache_loaded_dir = dir
  cache_mtime_key = key
  if not key then
    cache = {}
    cache_updated_at = nil
    return
  end
  local fh = io.open(path, "rb")
  if not fh then
    return
  end
  local raw = fh:read(524289)
  fh:close()
  if not raw or #raw > 524288 then
    return
  end
  local ok, decoded = pcall(vim.json.decode, raw)
  if ok and type(decoded) == "table" and type(decoded.entries) == "table" then
    local next_cache = {}
    local max_ts = tonumber(decoded.updated_at)
    for k, v in pairs(decoded.entries) do
      if type(k) == "string" and type(v) == "table" and v.status == "ok" then
        next_cache[k] = v
        local fts = tonumber(v.fetched_at)
        if fts and (not max_ts or fts > max_ts) then
          max_ts = fts
        end
      end
    end
    cache = next_cache
    cache_updated_at = max_ts
  end
end

---Persist successful provider snapshots and top-level `updated_at` atomically.
---@param updated_ts integer|nil
local function save_disk_cache(updated_ts)
  local dir = storage.dir()
  vim.fn.mkdir(dir, "p")
  local entries = {}
  local max_ts = tonumber(updated_ts) or cache_updated_at
  for k, v in pairs(cache) do
    if type(v) == "table" and v.status == "ok" then
      entries[k] = v
      local fts = tonumber(v.fetched_at)
      if fts and (not max_ts or fts > max_ts) then
        max_ts = fts
      end
    end
  end
  cache_updated_at = max_ts
  local ok, encoded = pcall(vim.json.encode, {
    version = 1,
    updated_at = max_ts,
    entries = entries,
  })
  if not ok or type(encoded) ~= "string" then
    return
  end
  local target = M.cache_path()
  local tmp = target .. "." .. tostring(uv.os_getpid()) .. ".tmp"
  local fh = io.open(tmp, "wb")
  if not fh then
    return
  end
  fh:write(encoded .. "\n")
  fh:close()
  if pcall(uv.fs_rename, tmp, target) then
    cache_loaded_dir = dir
    cache_mtime_key = stat_key(uv.fs_stat(target))
  end
end

---@param cfg table|nil
---@return table
local function providers_cfg(cfg)
  local u = type(cfg) == "table" and type(cfg.usage) == "table" and cfg.usage or {}
  return type(u.providers) == "table" and u.providers or {}
end

---@param cfg table|nil
---@param id string
---@return string|nil
local function agent_bin(cfg, id)
  local pcfg = providers_cfg(cfg)
  local pentry = type(pcfg[id]) == "table" and pcfg[id] or nil
  if type(pentry and pentry.bin) == "string" and pentry.bin ~= "" then
    return pentry.bin
  end
  -- `codex` runs its ACP adapter via `codex-acp`, while the official
  -- `app-server` quota endpoint lives on the `codex` CLI binary itself.
  if id == "codex" then
    return DEFAULT_BINS.codex
  end
  local lookup_id = id == "opencode_go" and "opencode" or id
  local agents = type(cfg) == "table" and type(cfg.agents) == "table" and cfg.agents or nil
  local spec = agents and type(agents[lookup_id]) == "table" and agents[lookup_id] or nil
  local cmd = spec and type(spec.cmd) == "table" and spec.cmd[1] or nil
  if type(cmd) == "string" and cmd ~= "" then
    return cmd
  end
  return DEFAULT_BINS[id]
end

---@param id string
---@param range string|nil
---@return string
local function cache_key(id, range)
  if id == "opencode" then
    local days = opencode.range_to_days(range)
    return id .. ":" .. tostring(days)
  end
  return id
end

---Format a reset timestamp as a compact human countdown (`in 4h 16m`, `in 3d 6h`,
---`reset`, or `full` when 100% remaining with no reset time).
---@param reset_at integer|nil
---@param now_ts integer|nil
---@param remaining_pct number|nil
---@return string
function M.format_countdown(reset_at, now_ts, remaining_pct)
  if not reset_at then
    if remaining_pct and remaining_pct >= 100 then
      return "full"
    end
    return "—"
  end
  local diff = math.floor(reset_at - (now_ts or os.time()))
  if diff <= 0 then
    return "reset"
  end
  local days = math.floor(diff / 86400)
  local hours = math.floor((diff % 86400) / 3600)
  local mins = math.floor((diff % 3600) / 60)
  if days > 0 then
    return string.format("in %dd %dh", days, hours)
  elseif hours > 0 then
    return string.format("in %dh %dm", hours, mins)
  end
  return string.format("in %dm", math.max(1, mins))
end

---Format how old a cached snapshot is (`just now`, `3m ago`, `2h ago`, `1d ago`).
---@param fetched_at integer|nil
---@param now_ts integer|nil
---@return string|nil
function M.format_age(fetched_at, now_ts)
  local ts = tonumber(fetched_at)
  if not ts or ts <= 0 then
    return nil
  end
  local diff = math.max(0, math.floor((now_ts or os.time()) - ts))
  if diff < 60 then
    return "just now"
  elseif diff < 3600 then
    return string.format("%dm ago", math.floor(diff / 60))
  elseif diff < 86400 then
    return string.format("%dh ago", math.floor(diff / 3600))
  end
  return string.format("%dd ago", math.floor(diff / 86400))
end

---Return the ordered list of enabled provider IDs.
---@param cfg table|nil
---@return string[]
function M.enabled_ids(cfg)
  local pcfg = providers_cfg(cfg)
  if pcfg.enabled == false then
    return {}
  end
  local out = {}
  for _, id in ipairs(ORDER) do
    local entry = pcfg[id]
    if entry == nil or (type(entry) == "table" and entry.enabled ~= false) then
      out[#out + 1] = id
    end
  end
  return out
end

---Aggregate cache metadata (top-level `updated_at`, refreshing state, label).
---@param cfg table|nil
---@param opts { range?: string, now?: fun(): integer }|nil
---@return { updated_at: integer|nil, refreshing: boolean, age_label: string|nil }
function M.meta(cfg, opts)
  opts = type(opts) == "table" and opts or {}
  ensure_loaded()
  local now_ts = (opts.now or os.time)()
  local ids = M.enabled_ids(cfg)
  local any_refreshing = false
  local latest = cache_updated_at
  for _, id in ipairs(ids) do
    local key = cache_key(id, opts.range)
    if inflight[key] then
      any_refreshing = true
    end
    local entry = cache[key]
    local fts = type(entry) == "table" and tonumber(entry.fetched_at) or nil
    if fts and (not latest or fts > latest) then
      latest = fts
    end
  end
  return {
    updated_at = latest,
    refreshing = any_refreshing,
    age_label = M.format_age(latest, now_ts),
  }
end

---Return immediate cached snapshots (hydrated from disk when available, or
---loading placeholders) without blocking.
---@param cfg table|nil
---@param opts { range?: string, now?: fun(): integer }|nil
---@return table[]
function M.snapshot(cfg, opts)
  opts = type(opts) == "table" and opts or {}
  ensure_loaded()
  local now_ts = (opts.now or os.time)()
  local ids = M.enabled_ids(cfg)
  local out = {}
  for _, id in ipairs(ids) do
    local key = cache_key(id, opts.range)
    local cached = cache[key]
    if cached then
      local copy = vim.tbl_extend("force", {}, cached)
      copy.refreshing = inflight[key] ~= nil
      copy.age_label = M.format_age(cached.fetched_at, now_ts)
      out[#out + 1] = copy
    else
      local adapter = ADAPTERS[id]
      out[#out + 1] = {
        id = id,
        name = adapter and adapter.name or id,
        kind = id == "opencode" and "stats" or "quota",
        status = "loading",
        refreshing = true,
      }
    end
  end
  return out
end

---Asynchronously refresh enabled providers whose cache is older than
---`usage.providers.cache_ttl` (default 300s / 5 min), or all providers when
---`opts.force == true`. Uses stale-while-revalidate and failure backoff so
---cached numbers render immediately and failed refreshes do not thrash within
---the TTL window.
---@param cfg table|nil
---@param opts { range?: string, force?: boolean, now?: fun(): integer, adapters?: table }|nil
---@param on_update fun(snapshots: table[])|nil
function M.refresh(cfg, opts, on_update)
  opts = type(opts) == "table" and opts or {}
  ensure_loaded()
  local ids = M.enabled_ids(cfg)
  if #ids == 0 then
    if on_update then
      on_update({})
    end
    return
  end
  local pcfg = providers_cfg(cfg)
  local ttl = tonumber(pcfg.cache_ttl) or 300
  local now = opts.now or os.time
  local now_ts = now()
  local adapters = opts.adapters or ADAPTERS

  local pending_fetches = {}
  for _, id in ipairs(ids) do
    local adapter = adapters[id]
    if adapter then
      local key = cache_key(id, opts.range)
      local cached = cache[key]
      local last_ts = type(cached) == "table" and (tonumber(cached.last_attempt_at) or tonumber(cached.fetched_at))
        or nil
      local fresh = not opts.force and last_ts ~= nil and (now_ts - last_ts) < ttl
      if not fresh then
        if inflight[key] then
          if on_update then
            inflight[key][#inflight[key] + 1] = on_update
          end
        else
          inflight[key] = on_update and { on_update } or {}
          pending_fetches[#pending_fetches + 1] = { id = id, key = key, adapter = adapter }
        end
      end
    end
  end

  if on_update then
    pcall(on_update, M.snapshot(cfg, opts))
  end

  for _, job in ipairs(pending_fetches) do
    local fetch_opts = {
      bin = agent_bin(cfg, job.id),
      range = opts.range,
      pricing = type(cfg) == "table" and type(cfg.usage) == "table" and cfg.usage.pricing or nil,
      now = now,
    }
    job.adapter.fetch(fetch_opts, function(snap)
      local finish_ts = now()
      local prev = cache[job.key]
      if type(snap) == "table" and snap.status == "ok" then
        snap.fetched_at = snap.fetched_at or finish_ts
        snap.last_attempt_at = finish_ts
        cache[job.key] = snap
        save_disk_cache(snap.fetched_at)
      elseif type(prev) == "table" and prev.status == "ok" then
        -- Preserve last known good quota on transient offline/CLI error and
        -- apply TTL backoff before retrying automatically.
        local kept = vim.tbl_extend("force", {}, prev)
        kept.stale = true
        kept.last_attempt_at = finish_ts
        kept.last_error = type(snap) == "table" and snap.error or "refresh failed"
        cache[job.key] = kept
      else
        if type(snap) == "table" then
          snap.last_attempt_at = finish_ts
        end
        cache[job.key] = snap
      end
      local waiters = inflight[job.key] or {}
      inflight[job.key] = nil
      local current = M.snapshot(cfg, opts)
      for _, cb in ipairs(waiters) do
        pcall(cb, current)
      end
    end)
  end
end

---@param opts { disk?: boolean }|nil
function M.clear_cache(opts)
  cache = {}
  cache_updated_at = nil
  cache_loaded_dir = nil
  cache_mtime_key = nil
  inflight = {}
  if type(opts) == "table" and opts.disk then
    pcall(os.remove, M.cache_path())
  end
end

return M
