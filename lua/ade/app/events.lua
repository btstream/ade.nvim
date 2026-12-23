-- Client event dispatch.
--
-- The controller used to route every agent event through one long `if` chain.
-- This module keeps the routing in a table so a domain service can register its
-- own handler instead of growing that chain, and so tests can add a handler
-- without touching the controller.
local log = require("ade.log")

local M = {}
M.__index = M

---@param deps {state: fun(): table, refresh_chrome: fun(), notify: fun(message: string, level: integer|nil),
---  add_block: fun(text: string, kind: string|nil, target: table|nil),
---  prune: fun(), on_exit: fun(payload: table): boolean, adoption?: table}
---@return table
function M.new(deps)
  local self = setmetatable({ deps = deps, handlers = {} }, M)
  self:install_defaults()
  return self
end

---Route one event. Unknown names are ignored, matching the old `if` chain.
---@param name string
---@param payload any
function M:dispatch(name, payload)
  local handler = self.handlers[name]
  if not handler then
    log.debug("unhandled client event %s", tostring(name))
    return
  end
  handler(payload)
end

---Register or replace a handler.
---
---Domain services call this to own their events. Replacing a handler is allowed
---on purpose: a test or an integration may want to observe an event without
---duplicating the default behaviour.
---@param name string
---@param fn fun(payload: any)
function M:register(name, fn)
  assert(type(name) == "string" and name ~= "", "event name required")
  assert(type(fn) == "function", "event handler must be a function")
  self.handlers[name] = fn
end

function M:install_defaults()
  local deps = self.deps

  self.handlers.starting = function()
    deps.state().conn.phase = "starting"
    deps.refresh_chrome()
  end

  self.handlers.ready = function()
    deps.state().conn.phase = "ready"
    deps.refresh_chrome()
  end

  local function session_id_for(S, id)
    if type(id) ~= "string" then
      return id
    end
    local threads = S.view and S.view.threads
    if threads and type(threads.resolve_session_id) == "function" then
      if not (S.sess.all and S.sess.all[id]) then
        return threads:resolve_session_id(id) or id
      end
    end
    return id
  end

  self.handlers.session_update = function(payload)
    local S = deps.state()
    local update = payload.update or {}
    local threads = S.view and S.view.threads
    if threads and type(threads.is_silent_recovery) == "function" and threads:is_silent_recovery(payload.sessionId) then
      return
    end
    -- Replaying a long history can take longer than the generic timeout: every
    -- update that arrives proves the agent is still working.
    if S.conn.replaying and S.conn.client and S.conn.client.touch_timeout then
      S.conn.client:touch_timeout("session/load")
    end
    local session, changed, buffered = S.sess.runtime:apply(session_id_for(S, payload.sessionId), update)
    if not session then
      if not buffered then
        log.debug("dropping update for unknown session %s", tostring(payload.sessionId))
      end
      return
    end
    if changed then
      deps.prune()
    end
    if changed and S.sess.current == session and S.view.chat then
      S.view.chat:schedule_render()
      if not S.conn.replaying then
        deps.refresh_chrome()
      end
    end
  end

  local function resolve_client_for(S, payload, session_id)
    if type(payload) == "table" and type(payload.client) == "table" then
      return payload.client
    end
    local session = S.sess and S.sess.all and S.sess.all[session_id] or nil
    local threads = S.view and S.view.threads
    if session and threads and type(threads.client_for) == "function" then
      local pooled = threads:client_for(session, true)
      if pooled then
        return pooled
      end
    end
    return S.conn.client
  end

  self.handlers.permission_request = function(payload)
    local S = deps.state()
    local target_sid = session_id_for(S, payload.session_id)
    local client = resolve_client_for(S, payload, target_sid)
    S.view.interactions:open("permission", {
      session_id = target_sid,
      toolCall = payload.tool_call,
      options = payload.options,
    }, function(response)
      local outcome = response.outcome or {}
      if client then
        client:resolve_permission(payload.key, outcome.outcome == "selected" and outcome.optionId or nil)
      end
    end, nil, payload.key)
  end

  self.handlers.elicitation_request = function(payload)
    local S = deps.state()
    local request = type(payload.request) == "table" and vim.tbl_extend("force", {}, payload.request) or {}
    local target_sid = session_id_for(S, request.sessionId or payload.session_id)
    request.sessionId = target_sid
    local client = resolve_client_for(S, payload, target_sid)
    S.view.interactions:open("elicitation", request, function(response)
      if client then
        client:resolve_elicitation(payload.key, response)
      end
    end, nil, payload.key)
  end

  self.handlers.permission_resolved = function(payload)
    deps.state().view.interactions:resolved(payload.key)
    deps.refresh_chrome()
  end

  self.handlers.prompt_finished = function(payload)
    local S = deps.state()
    local session = S.sess.all[session_id_for(S, payload.session_id)]
    if session and session.prompt_task then
      return -- its scoped task owns settlement
    end
    -- `send_now` settles the turn itself and may already have started the next
    -- queued turn. This event is delivered asynchronously, so only act when it
    -- still refers to the turn that is currently running: otherwise it used to
    -- mark a freshly started turn as idle, and the following prompt hit the
    -- agent's "session already has an active prompt" error.
    if session and session.status ~= "idle" and (payload.turn == nil or session.turn == payload.turn) then
      session:finish_turn(payload.ok and (payload.result and payload.result.stopReason) or "error")
      deps.refresh_chrome()
      if S.view.chat then
        S.view.chat:schedule_render()
      end
    end
  end

  -- Turn adoption (PROTOCOL.md 13): a turn the service was already running when
  -- this front end attached. `deps.adoption` owns the state; these two events
  -- are only the route.
  self.handlers.turn_started = function(payload)
    if deps.team then
      deps.team:turn_started(payload)
    end
  end

  self.handlers.turn_adopted = function(payload)
    if deps.adoption then
      deps.adoption:adopted_turn(payload)
    end
  end

  self.handlers.turn_finished = function(payload)
    -- Bus turns are not adoption (PROTOCOL.md 18.11); the team settles them,
    -- and adoption keeps ignoring sessions it never adopted.
    if deps.team then
      deps.team:turn_finished(payload)
    end
    if deps.adoption then
      deps.adoption:finished_turn(payload)
    end
  end

  self.handlers.exit = function(payload)
    -- An agent exit during editor shutdown is expected: Vim is leaving, and a
    -- VimLeavePre hook (the test harness, a user config or :Ade service stop)
    -- may stop the service first, whose agents then exit. "Agent disconnected"
    -- with ":Ade reconnect" is advice for a live editor, not for `:qa!`.
    -- `v:exiting` is a number (0) while Vim is exiting and v:null otherwise.
    -- A deliberate `:Ade service stop` while the editor stays up is also not a
    -- disconnect to report; the service client carries that intent.
    local leaving = vim.v.exiting ~= vim.NIL
    if not leaving then
      local module = package.loaded["ade.service.connection"]
      local shared = type(module) == "table" and type(module.current) == "function" and module.current() or nil
      leaving = shared ~= nil and type(shared.stop_requested) == "function" and shared:stop_requested() == true
    end
    local interrupted = deps.on_exit(payload)
    if leaving then
      log.debug("agent exited while the editor was leaving; not reporting a disconnect")
      return
    end
    if interrupted then
      deps.add_block("Agent disconnected" .. "  :Ade reconnect", "error")
    end
    deps.notify("Agent disconnected" .. "  :Ade reconnect", vim.log.levels.WARN)
  end

  self.handlers.connection_error = function(payload)
    log.error("connection error: %s", vim.inspect(payload))
  end
end

return M
