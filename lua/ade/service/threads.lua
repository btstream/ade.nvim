-- Shared threads service helpers (PROTOCOL.md section 22).
--
-- All `thread.*` RPC method names and payload normalization live here so the
-- app layer never spells the wire names itself.
local M = {}

M.CREATE = "thread.create"
M.LIST = "thread.list"
M.OPEN = "thread.open"
M.CLOSE = "thread.close"
M.SELECT_TARGET = "thread.select_target"
M.BIND_SESSION = "thread.bind_session"
M.PREPARE_TURN = "thread.prepare_turn"
M.ABORT_PREPARED = "thread.abort_prepared"
M.PROMOTE = "thread.promote"
M.RENAME = "thread.rename"
M.DELETE = "thread.delete"
M.UPDATED = "thread.updated"
M.EVENT = "thread.event"

---@param connection table
---@return boolean
function M.supported(connection)
  return type(connection) == "table"
    and type(connection.has_feature) == "function"
    and connection:has_feature("threads") == true
end

---@param value any
---@return table
local function object(value)
  if type(value) ~= "table" then
    return vim.empty_dict()
  end
  if next(value) == nil then
    return vim.empty_dict()
  end
  return value
end

---@param connection table
---@param method string
---@param params table|nil
---@param cb fun(ok: boolean, value: any)|nil
local function send(connection, method, params, cb)
  connection:request(method, object(params), cb)
end

---@param thread_id string|table
---@param extra table|nil
---@return table
local function identify(thread_id, extra)
  if type(thread_id) == "table" then
    return thread_id
  end
  local params = {}
  for key, value in pairs(extra or {}) do
    params[key] = value
  end
  params.thread_id = thread_id
  return params
end

---@param a any
---@param b any
---@return function|nil, any
local function funct(a, b)
  if type(a) == "function" then
    return a, nil
  end
  if type(b) == "function" then
    return b, a
  end
  return nil, a
end

---Normalize the Rust `bindings` field (always a JSON array on the wire) into
---a canonical `{ [agent] = binding }` map. Older/mocked callers may already
---return a map, so both shapes are accepted.
---@param bindings any
---@return table<string, table>
local function normalize_bindings(bindings)
  local out = {}
  if type(bindings) ~= "table" then
    return out
  end
  if vim.islist(bindings) then
    for _, binding in ipairs(bindings) do
      if type(binding) == "table" and type(binding.agent) == "string" and binding.agent ~= "" then
        out[binding.agent] = binding
      end
    end
  else
    for agent, binding in pairs(bindings) do
      if type(binding) == "table" then
        if binding.agent == nil then
          binding.agent = agent
        end
        out[agent] = binding
      end
    end
  end
  return out
end

---Wrap a thread callback so successful responses carry normalized bindings.
---@param cb fun(ok: boolean, value: any)|nil
---@return fun(ok: boolean, value: any)|nil
local function with_bindings(cb)
  if type(cb) ~= "function" then
    return cb
  end
  return function(ok, value)
    if ok and type(value) == "table" then
      value.bindings = normalize_bindings(value.bindings)
    end
    cb(ok, value)
  end
end

---@param connection table
---@param params table
---@param cb fun(ok: boolean, value: any)
function M.create(connection, params, cb)
  send(connection, M.CREATE, params or {}, with_bindings(cb))
end

---@param connection table
---@param params table|fun(ok: boolean, value: any)|nil
---@param cb fun(ok: boolean, value: any)|nil
function M.list(connection, params, cb)
  if type(params) == "function" then
    params, cb = nil, params
  end
  send(connection, M.LIST, params or {}, cb)
end

---@param connection table
---@param thread_id_or_params string|table
---@param opts_or_cb table|fun(ok: boolean, value: any)|nil
---@param maybe_cb fun(ok: boolean, value: any)|nil
function M.open(connection, thread_id_or_params, opts_or_cb, maybe_cb)
  local params
  local cb
  if type(thread_id_or_params) == "table" then
    params = thread_id_or_params
    cb = opts_or_cb
  else
    params = identify(thread_id_or_params, type(opts_or_cb) == "table" and opts_or_cb or nil)
    cb = maybe_cb or (type(opts_or_cb) == "function" and opts_or_cb or nil)
  end
  send(connection, M.OPEN, params, with_bindings(cb))
end

---@param connection table
---@param thread_id string|table
---@param cb fun(ok: boolean, value: any)|nil
function M.close(connection, thread_id, cb)
  send(connection, M.CLOSE, identify(thread_id), cb)
end

---@param connection table
---@param params table|string
---@param cb_or_extra table|fun(ok: boolean, value: any)|nil
---@param maybe_cb fun(ok: boolean, value: any)|nil
function M.select_target(connection, params, cb_or_extra, maybe_cb)
  local callback
  if type(params) == "string" then
    params = identify(params, type(cb_or_extra) == "table" and cb_or_extra or nil)
    callback = maybe_cb or (type(cb_or_extra) == "function" and cb_or_extra or nil)
  else
    callback = type(cb_or_extra) == "function" and cb_or_extra or maybe_cb
  end
  send(connection, M.SELECT_TARGET, params, callback)
end

---@param connection table
---@param params table|string
---@param cb_or_extra table|fun(ok: boolean, value: any)|nil
---@param maybe_cb fun(ok: boolean, value: any)|nil
function M.bind_session(connection, params, cb_or_extra, maybe_cb)
  local callback
  if type(params) == "string" then
    params = identify(params, type(cb_or_extra) == "table" and cb_or_extra or nil)
    callback = maybe_cb or (type(cb_or_extra) == "function" and cb_or_extra or nil)
  else
    callback = type(cb_or_extra) == "function" and cb_or_extra or maybe_cb
  end
  send(connection, M.BIND_SESSION, params, callback)
end

---@param connection table
---@param params table
---@param cb fun(ok: boolean, value: any)|nil
function M.prepare_turn(connection, params, cb)
  send(connection, M.PREPARE_TURN, params, cb)
end

---@param connection table
---@param params_or_thread_id table|string
---@param turn_no integer|fun(ok: boolean, value: any)|nil
---@param cb fun(ok: boolean, value: any)|nil
function M.abort_prepared(connection, params_or_thread_id, turn_no, cb)
  local params
  local callback
  if type(params_or_thread_id) == "table" then
    params, callback = params_or_thread_id, turn_no
  else
    params = identify(params_or_thread_id, { turn_no = turn_no })
    callback = cb
  end
  send(connection, M.ABORT_PREPARED, params, callback)
end

---@param connection table
---@param params table
---@param cb fun(ok: boolean, value: any)|nil
function M.promote(connection, params, cb)
  send(connection, M.PROMOTE, params, with_bindings(cb))
end

---@param connection table
---@param thread_id_or_params string|table
---@param title_or_cb string|fun(ok: boolean, value: any)|nil
---@param cb fun(ok: boolean, value: any)|nil
function M.rename(connection, thread_id_or_params, title_or_cb, cb)
  local params
  local callback
  if type(thread_id_or_params) == "table" then
    params, callback = thread_id_or_params, title_or_cb
  else
    params = identify(thread_id_or_params, { title = title_or_cb })
    callback = cb
  end
  send(connection, M.RENAME, params, callback)
end

---@param connection table
---@param thread_id_or_params string|table
---@param opts_or_cb table|fun(ok: boolean, value: any)|nil
---@param cb fun(ok: boolean, value: any)|nil
function M.delete(connection, thread_id_or_params, opts_or_cb, cb)
  local params
  local callback
  if type(thread_id_or_params) == "table" then
    params, callback = thread_id_or_params, opts_or_cb
  else
    local opts = type(opts_or_cb) == "table" and opts_or_cb or nil
    params = identify(thread_id_or_params, opts)
    callback = cb or (type(opts_or_cb) == "function" and opts_or_cb or nil)
  end
  send(connection, M.DELETE, params, callback)
end

---@param connection table
---@param channel_id string
---@param fn fun(payload: any)
function M.subscribe_updated(connection, channel_id, fn)
  connection:subscribe(channel_id, M.UPDATED, fn)
end

---@param connection table
---@param channel_id string
---@param fn fun(payload: any)
function M.subscribe_event(connection, channel_id, fn)
  connection:subscribe(channel_id, M.EVENT, fn)
end

---@param connection table
---@param channel_id string
function M.unsubscribe(connection, channel_id)
  if type(connection.unsubscribe) ~= "function" then
    return
  end
  pcall(connection.unsubscribe, connection, channel_id, M.UPDATED)
  pcall(connection.unsubscribe, connection, channel_id, M.EVENT)
end

-- Keep a helper available to callers that need the callback form of a raw
-- method; exposed for tests and feature-specific flows.
M._funct = funct
M.normalize_bindings = normalize_bindings

return M
