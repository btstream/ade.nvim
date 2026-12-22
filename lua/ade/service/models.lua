-- Agent model and control catalog helpers (PROTOCOL.md 23).
--
-- Keeps the wire method names and payload shapes for `models.cached`,
-- `models.refresh` and `models.updated` in one place, and resolves configured
-- agents into the launch entries `models.refresh` expects.
local M = {}

M.CACHED = "models.cached"
M.REFRESH = "models.refresh"
M.UPDATED = "models.updated"

---@param command string
---@return boolean
local function default_executable(command)
  return type(command) == "string" and command ~= "" and vim.fn.executable(command) == 1
end

---Read the cached model catalog. Answers immediately, without contacting an agent.
---@param connection table
---@param cb fun(ok: boolean, value: any)
function M.cached(connection, cb)
  connection:request(M.CACHED, {}, cb)
end

---Refresh the model catalog for the given agents.
---
---`opts` may be `{ force_probe?: boolean, timeout_ms?: integer }` or a plain
---timeout number for callers that only pass the timeout.
---@param connection table
---@param agents table[]
---@param cb fun(ok: boolean, value: any)
---@param opts {force_probe?: boolean, timeout_ms?: integer}|integer|nil
function M.refresh(connection, agents, cb, opts)
  if type(opts) == "number" then
    opts = { timeout_ms = opts }
  end
  -- Accept either the prepared launch list or the effective config table.
  if type(agents) == "table" and agents[1] == nil and type(agents.agents) == "table" then
    local cfg = agents
    local cwd = (type(opts) == "table" and opts.cwd) or cfg.cwd or vim.fn.getcwd()
    local _, params = M.resolve_agents(cfg, cwd, type(opts) == "table" and opts or nil)
    agents = params
  end
  if type(agents) ~= "table" or #agents == 0 then
    if type(cb) == "function" then
      cb(true, { agents = {} })
    end
    return
  end
  local params = { agents = agents }
  if type(opts) == "table" then
    if opts.force_probe then
      params.force_probe = true
    end
    if opts.timeout_ms then
      params.timeout_ms = opts.timeout_ms
    end
  end
  connection:request(M.REFRESH, params, cb)
end

---Receive `models.updated` for one request channel.
---@param connection table
---@param channel_id string
---@param fn fun(payload: table)
function M.subscribe(connection, channel_id, fn)
  connection:subscribe(channel_id, M.UPDATED, fn)
end

---@param connection table
---@param channel_id string
function M.unsubscribe(connection, channel_id)
  connection:unsubscribe(channel_id, M.UPDATED)
end

---Resolve every configured agent's launch exactly the way the panel does.
---@param cfg table
---@param cwd string
---@param opts {executable?: fun(command: string): boolean, store?: table}|nil
---@return string[] agents sorted configured agent ids
---@return table[] params refreshable launch entries
---@return table<string, string> unavailable agent -> reason
function M.resolve_agents(cfg, cwd, opts)
  opts = opts or {}
  local Resolve = require("ade.manager.resolve")
  local transport = require("ade.service.transport")

  local ids = {}
  for id in pairs(cfg.agents or {}) do
    ids[#ids + 1] = id
  end
  table.sort(ids)

  local store = opts.store
  if not store then
    local ok, value = pcall(Resolve.new_store, cfg)
    if ok then
      store = value
    end
  end

  local params, unavailable = {}, {}
  local executable = opts.executable or default_executable
  for _, id in ipairs(ids) do
    local ok, spec, err = pcall(Resolve.resolve, cfg, id, cfg.launch_origin, store)
    if not ok then
      unavailable[id] = tostring(spec)
    elseif not spec then
      unavailable[id] = tostring(err or "not available")
    elseif not executable(spec.command) then
      unavailable[id] = "not found: " .. tostring(spec.command)
    else
      local entry = {
        agent = id,
        command = spec.command,
        args = vim.deepcopy(spec.args or {}),
        cwd = cwd,
        env = transport.child_env(spec.env),
      }
      if spec.source == "managed" and type(spec.install_id) == "string" then
        entry.launch = {
          root = Resolve.manager_root(cfg),
          agent = id,
          installId = spec.install_id,
        }
      end
      params[#params + 1] = entry
    end
  end
  return ids, params, unavailable
end

return M
