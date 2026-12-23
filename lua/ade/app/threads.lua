-- Shared-thread runtime: draft threads, in-chat agent switching, silent
-- A -> B -> A recovery and thread synchronization (docs/shared-threads-design.md
-- section 22 / Option A).
local async = require("ade.async")
local capabilities = require("ade.protocol.capabilities")
local Agents = require("ade.agents")
local ServiceModels = require("ade.service.models")
local ServiceThreads = require("ade.service.threads")
local reducer = require("ade.session.reducer")
local last_sessions = require("ade.storage.last_sessions")
local recent_models = require("ade.storage.recent_models")

local M = {}

local channel_seq = 0

local function describe(value)
  if type(value) == "table" then
    return string.format(
      "%s%s",
      tostring(value.message or "service error"),
      value.code and (" (code " .. tostring(value.code) .. ")") or ""
    )
  end
  return tostring(value or "the service did not answer")
end

local function instance_of(client)
  if type(client) ~= "table" then
    return nil
  end
  if type(client.proc) == "table" and client.proc.instance ~= nil then
    return client.proc.instance
  end
  return client.instance
end

local Threads = {}
Threads.__index = Threads

---@param deps table
---@return table
function M.new(deps)
  channel_seq = channel_seq + 1
  return setmetatable({
    deps = deps,
    channel = string.format("ade-threads-%d-%d", vim.uv.os_getpid(), channel_seq),
    subscribed = nil,
    draft_seq = 0,
    acp_sessions = {},
    live_sessions = {},
    warming = {},
    silent_recoveries = {},
    disposed = false,
  }, Threads)
end

function Threads:state()
  return self.deps.state()
end

function Threads:config()
  return self.deps.config() or {}
end

function Threads:notify(message, level)
  local target = self.deps.notify
  if type(target) == "function" then
    target(message, level)
  else
    vim.notify("ade.nvim: " .. tostring(message), level or vim.log.levels.INFO)
  end
end

function Threads:connection()
  if self.deps.connection ~= nil then
    local connection = self.deps.connection
    if type(connection) == "function" then
      local ok, value = pcall(connection)
      connection = ok and value or nil
    end
    if type(connection) == "table" then
      return connection
    end
  end
  local S = self:state()
  local service = type(S) == "table" and S.conn and S.conn.service or nil
  if type(service) ~= "table" or type(service.service_connection) ~= "function" then
    return nil
  end
  local ok, connection = pcall(service.service_connection, service)
  if not ok or type(connection) ~= "table" then
    return nil
  end
  return connection
end

function Threads:enabled()
  local cfg = self:config()
  if cfg.backend == "direct" then
    return false
  end
  local connection = self:connection()
  if not connection then
    return false
  end
  if ServiceThreads.supported(connection) then
    return true
  end
  if type(connection.has_feature) == "function" then
    local ok, has = pcall(connection.has_feature, connection, "threads")
    return ok and has == true
  end
  local info = connection.version_info
  local features = type(info) == "table" and info.features or nil
  if type(features) == "table" then
    for _, feature in ipairs(features) do
      if feature == "threads" then
        return true
      end
    end
  end
  return false
end

function Threads:is_thread_session(session)
  return type(session) == "table" and (session.draft_thread == true or session.thread_id ~= nil)
end

function Threads:is_enabled()
  return self:enabled()
end

local function remember_last_thread(cfg, session, cwd)
  if not (cfg and cfg.service and cfg.service.restore_on_restart) then
    return
  end
  if type(session) ~= "table" or type(session.thread_id) ~= "string" or session.thread_id == "" then
    return
  end
  local dir = session.cwd or cwd
  if type(cfg.agent) == "string" and type(dir) == "string" and dir ~= "" then
    last_sessions.set(cfg.agent, dir, session.thread_id)
  end
end

function Threads:ensure_subscriptions()
  local connection = self:connection()
  if not connection or self.subscribed == connection then
    return
  end
  if type(connection.subscribe) ~= "function" then
    return
  end
  self.subscribed = connection
  ServiceThreads.subscribe_updated(connection, self.channel, function(payload)
    if self.disposed then
      return
    end
    self:on_thread_updated(payload)
  end)
  ServiceThreads.subscribe_event(connection, self.channel, function(payload)
    if self.disposed then
      return
    end
    self:on_thread_event(payload)
  end)
end

function Threads:release()
  local connection = self.subscribed
  self.subscribed = nil
  if connection then
    ServiceThreads.unsubscribe(connection, self.channel)
  end
end

function Threads:dispose()
  self.disposed = true
  self:release()
end

function Threads:resolve_session_id(session_id)
  local session = self.acp_sessions[session_id]
  if session and session.id then
    return session.id
  end
  return nil
end

function Threads:generation()
  local S = self:state()
  local service = type(S) == "table" and S.conn and S.conn.service or nil
  if type(service) == "table" and type(service.generation) == "function" then
    local ok, value = pcall(service.generation, service)
    if ok then
      return value
    end
  end
  return nil
end

function Threads:begin_silent_recovery(session_id)
  if type(session_id) ~= "string" then
    return
  end
  self.silent_recoveries = self.silent_recoveries or {}
  self.silent_recoveries[session_id] = (self.silent_recoveries[session_id] or 0) + 1
end

function Threads:end_silent_recovery(session_id)
  if type(session_id) ~= "string" or type(self.silent_recoveries) ~= "table" then
    return
  end
  local count = (self.silent_recoveries[session_id] or 0) - 1
  if count <= 0 then
    self.silent_recoveries[session_id] = nil
  else
    self.silent_recoveries[session_id] = count
  end
end

function Threads:is_silent_recovery(session_id)
  local recoveries = self.silent_recoveries or {}
  if session_id == nil then
    return next(recoveries) ~= nil
  end
  return (recoveries[session_id] or 0) > 0
end

local function suppress_client_replay(client, session_id)
  if type(client) ~= "table" or type(session_id) ~= "string" then
    return
  end
  client.suppress_replay_sessions = client.suppress_replay_sessions or {}
  client.suppress_replay_sessions[session_id] = (client.suppress_replay_sessions[session_id] or 0) + 1
end

local function release_client_replay(client, session_id)
  local sessions = type(client) == "table" and client.suppress_replay_sessions or nil
  if type(sessions) ~= "table" or type(session_id) ~= "string" then
    return
  end
  local count = (sessions[session_id] or 0) - 1
  if count <= 0 then
    sessions[session_id] = nil
  else
    sessions[session_id] = count
  end
end

function Threads:session_by_thread(thread_id)
  local S = self:state()
  if not (S and S.sess and S.sess.all) then
    return nil
  end
  for _, session in pairs(S.sess.all) do
    if session.thread_id == thread_id then
      return session
    end
  end
  return nil
end

function Threads:remember_binding(session, agent, acp_session_id)
  if not session.thread_bindings then
    session.thread_bindings = {}
  end
  local binding = session.thread_bindings[agent] or {}
  binding.agent = agent
  if acp_session_id then
    binding.acp_session_id = acp_session_id
  end
  binding.last_synced_turn = binding.last_synced_turn or session.last_synced_turn or 0
  session.thread_bindings[agent] = binding
  if acp_session_id then
    self.acp_sessions[acp_session_id] = session
  end
  return binding
end

local function build_seed_turns(session, cfg)
  local turns = {}
  local current
  local number = 0
  local function tool_call_update(block)
    local tool_id = block.tool_call_id
    if type(tool_id) ~= "string" or tool_id == "" then
      local id = type(block.id) == "string" and block.id or ""
      if vim.startswith(id, "tool:") then
        tool_id = id:sub(6)
      elseif id ~= "" then
        tool_id = id
      end
    end
    if type(tool_id) ~= "string" or tool_id == "" then
      return nil
    end
    local update = {
      sessionUpdate = "tool_call",
      toolCallId = tool_id,
      status = block.status or "completed",
    }
    if block.title ~= nil then
      update.title = block.title
    end
    if block.name ~= nil then
      update.name = block.name
    end
    if block.tool_kind ~= nil then
      update.kind = block.tool_kind
    end
    if block.locations ~= nil then
      update.locations = vim.deepcopy(block.locations)
    end
    if block.content ~= nil then
      update.content = vim.deepcopy(block.content)
    end
    if block.raw_input ~= nil then
      update.rawInput = vim.deepcopy(block.raw_input)
    end
    if block.raw_output ~= nil then
      update.rawOutput = vim.deepcopy(block.raw_output)
    end
    return update
  end
  for _, block in ipairs(session.blocks or {}) do
    if block.kind == "user" then
      number = number + 1
      local text = block.text or ""
      current = {
        turn_no = number,
        agent = block.agent_name or session.agent_name or cfg.agent,
        model = block.model_name or session.desired_model,
        user = text,
        user_blocks = { { type = "text", text = text } },
        assistant = "",
        assistant_text = "",
        blocks = {},
        updates = {},
      }
      turns[#turns + 1] = current
    elseif current and block.kind ~= "agent_switch" and block.kind ~= "handoff" then
      current.blocks[#current.blocks + 1] = {
        kind = block.kind,
        text = block.text,
        title = block.title,
        status = block.status,
      }
      if block.kind == "agent" then
        if current.assistant ~= "" then
          current.assistant = current.assistant .. "\n"
        end
        current.assistant = current.assistant .. (block.text or "")
        current.assistant_text = current.assistant
        if block.text and block.text ~= "" then
          current.updates[#current.updates + 1] = {
            sessionUpdate = "agent_message_chunk",
            content = { type = "text", text = block.text },
          }
        end
      elseif block.kind == "thought" and block.text and block.text ~= "" then
        current.updates[#current.updates + 1] = {
          sessionUpdate = "agent_thought_chunk",
          content = { type = "text", text = block.text },
        }
      elseif block.kind == "tool" then
        local update = tool_call_update(block)
        if update then
          current.updates[#current.updates + 1] = update
        end
      elseif block.kind == "plan" then
        current.updates[#current.updates + 1] = {
          sessionUpdate = "plan",
          entries = vim.deepcopy(block.entries or {}),
        }
      end
    end
  end
  return turns
end

local function opt_string(value)
  if type(value) == "string" and value ~= "" then
    return value
  end
  return nil
end

local function record_recent_model(cfg, agent, model)
  agent = opt_string(agent)
  model = opt_string(model)
  if not agent or not model then
    return
  end
  local ui = type(cfg) == "table" and cfg.ui or nil
  local limit = type(ui) == "table" and type(ui.recent_models) == "number" and ui.recent_models
    or recent_models.DEFAULT_LIMIT
  if limit > 0 then
    recent_models.record(agent, model, limit)
  end
end

local function preview_options(model, thinking, mode)
  model = opt_string(model)
  thinking = opt_string(thinking)
  mode = opt_string(mode)
  local options = {}
  if model ~= nil then
    options[#options + 1] = {
      id = "model",
      name = "Model",
      category = "model",
      type = "select",
      currentValue = model,
      options = { { value = model, name = tostring(model) } },
    }
  end
  if thinking ~= nil then
    options[#options + 1] = {
      id = "thinking",
      name = "Thinking",
      category = "thought_level",
      type = "select",
      currentValue = thinking,
      options = { { value = thinking, name = tostring(thinking) } },
    }
  end
  if mode ~= nil then
    options[#options + 1] = {
      id = "mode",
      name = "Mode",
      category = "mode",
      type = "select",
      currentValue = mode,
      options = { { value = mode, name = tostring(mode) } },
    }
  end
  return options
end

local function adjust_preview(options, model, thinking, mode)
  model = opt_string(model)
  thinking = opt_string(thinking)
  mode = opt_string(mode)
  local out = vim.deepcopy(type(options) == "table" and options or {})
  local found_model, found_thinking, found_mode = false, false, false
  for _, option in ipairs(out) do
    if option.category == "model" and model ~= nil then
      option.currentValue = model
      local present = false
      for _, entry in ipairs(option.options or {}) do
        if entry.value == model then
          present = true
          break
        end
      end
      if not present then
        option.options = option.options or {}
        option.options[#option.options + 1] = { value = model, name = tostring(model) }
      end
      found_model = true
    elseif option.category == "thought_level" and thinking ~= nil then
      option.currentValue = thinking
      local present = false
      for _, entry in ipairs(option.options or {}) do
        if entry.value == thinking then
          present = true
          break
        end
      end
      if not present then
        option.options = option.options or {}
        option.options[#option.options + 1] = { value = thinking, name = tostring(thinking) }
      end
      found_thinking = true
    elseif option.category == "mode" and mode ~= nil then
      option.currentValue = mode
      found_mode = true
    end
  end
  if model ~= nil and not found_model then
    out[#out + 1] = preview_options(model, nil, nil)[1]
  end
  if thinking ~= nil and not found_thinking then
    local all = preview_options(nil, thinking, nil)
    if all[1] then
      out[#out + 1] = all[1]
    end
  end
  if mode ~= nil and not found_mode then
    local all = preview_options(nil, nil, mode)
    if all[1] then
      out[#out + 1] = all[1]
    end
  end
  return out
end

local function apply_catalog_entry(session, entry, model, thinking, mode)
  if not session or type(entry) ~= "table" then
    return false
  end
  local base = type(entry.config_options) == "table" and entry.config_options or nil
  local modes = type(entry.modes) == "table" and entry.modes or nil
  if type(entry.model_variants) == "table" and model ~= nil and type(entry.model_variants[model]) == "table" then
    local variant = entry.model_variants[model]
    if variant.config_options ~= nil then
      base = type(variant.config_options) == "table" and variant.config_options or {}
      modes = nil
    elseif variant.modes ~= nil then
      modes = type(variant.modes) == "table" and variant.modes or modes
    end
  end
  local payload = {}
  local options_next = adjust_preview(base or {}, model, thinking, mode)
  if #options_next > 0 then
    payload.configOptions = options_next
  end
  if modes then
    payload.modes = vim.deepcopy(modes)
    if opt_string(mode) then
      payload.currentModeId = opt_string(mode)
    end
  end
  if next(payload) ~= nil then
    pcall(session.configure, session, payload)
    session._toolbar_labels = nil
    return true
  end
  return false
end

function Threads:refresh_preview(session, agent, model, thinking, mode, fetch, entry, on_done)
  if not session then
    if type(on_done) == "function" then
      pcall(on_done)
    end
    return
  end
  model = opt_string(model)
  thinking = opt_string(thinking)
  mode = opt_string(mode)
  local applied_entry = type(entry) == "table" and apply_catalog_entry(session, entry, model, thinking, mode) or false
  if not applied_entry then
    local existing = type(session.config_options) == "table" and #session.config_options > 0 and session.config_options
      or nil
    local options = existing and adjust_preview(existing, model, thinking, mode)
      or preview_options(model, thinking, mode)
    local payload = {}
    if #options > 0 then
      payload.configOptions = options
    end
    if mode and session.modes then
      payload.currentModeId = mode
    end
    if next(payload) ~= nil then
      pcall(session.configure, session, payload)
    end
  end
  session._toolbar_labels = nil
  local connection = self:connection()
  if not fetch or not connection or not self:enabled() then
    if type(on_done) == "function" then
      pcall(on_done)
    end
    return
  end
  local S = self:state()
  ServiceModels.cached(connection, function(ok, value)
    if not ok or self.disposed or not S.sess.runtime:owns(session) then
      if type(on_done) == "function" then
        pcall(on_done)
      end
      return
    end
    local agents = type(value) == "table" and value.agents or nil
    local cached_entry = type(agents) == "table" and agents[agent] or nil
    if type(cached_entry) == "table" then
      apply_catalog_entry(session, cached_entry, model, thinking, mode)
      if self.deps.refresh_chrome then
        pcall(self.deps.refresh_chrome)
      end
      if self.deps.render then
        pcall(self.deps.render, session)
      end
    end
    if type(on_done) == "function" then
      pcall(on_done)
    end
  end)
end

function Threads:default_mode_for(agent, mode_control)
  return Agents.default_mode(self:config(), agent, mode_control)
end

function Threads:apply_draft_target(session, agent, model, thinking, mode, fetch, entry)
  local cfg = self:config()
  local same_agent = session.agent_name == agent
  if not same_agent then
    -- Do not carry one agent's selected model/thinking/mode (or its old
    -- config option preview) onto a different target agent.
    session.desired_model = nil
    session.desired_thinking = nil
    session.desired_mode = nil
    session.config_options = {}
    session.modes = nil
    session.current_mode = nil
    session.controls = nil
  end
  session.agent_name = agent
  session.profile = Agents.get(cfg.agents and cfg.agents[agent], agent)
  model = opt_string(model)
  thinking = opt_string(thinking)
  mode = opt_string(mode)
  if model ~= nil then
    session.desired_model = model
  elseif not same_agent then
    session.desired_model = nil
  end
  if thinking ~= nil then
    session.desired_thinking = thinking
  elseif not same_agent then
    session.desired_thinking = nil
  end
  if mode ~= nil then
    session.desired_mode = mode
  elseif not same_agent then
    session.desired_mode = self:default_mode_for(agent)
  end
  session.thread_turn_seq = 0
  session.draft_thread = true
  session.thread_id = nil
  self:refresh_preview(
    session,
    agent,
    session.desired_model,
    session.desired_thinking,
    session.desired_mode,
    fetch,
    entry
  )
end

function Threads:new_draft(opts)
  opts = opts or {}
  local S = self:state()
  local cfg = self:config()
  if opts.pick then
    local switcher = S.view and S.view.model_switcher
    if not switcher or type(switcher.pick) ~= "function" then
      self:notify("model switcher is unavailable", vim.log.levels.WARN)
      return true
    end
    switcher:pick(function(selection)
      self:new_draft({
        agent = selection.agent,
        model = selection.model,
        thinking = selection.thinking,
        on_created = opts.on_created,
        on_failed = opts.on_failed,
      })
    end)
    return true
  end
  if not self:enabled() then
    return false
  end
  self:ensure_subscriptions()
  local current = S.sess and S.sess.current or nil
  local agent = opts.agent or (current and current.agent_name) or cfg.agent
  if type(agent) ~= "string" or not (cfg.agents and cfg.agents[agent]) then
    local names = vim.tbl_keys(cfg.agents or {})
    table.sort(names)
    self:notify(
      "unknown agent " .. tostring(agent) .. "; configured: " .. table.concat(names, ", "),
      vim.log.levels.WARN
    )
    return true
  end
  local cwd = opts.cwd or (self.deps.resolve_cwd and self.deps.resolve_cwd()) or cfg.cwd or vim.fn.getcwd()
  if
    current
    and current.draft_thread
    and (current.thread_turn_seq or 0) == 0
    and #(current.blocks or {}) == 0
    and current.cwd == cwd
  then
    local same_agent = current.agent_name == agent
    local same_model = opts.model == nil or tostring(opts.model) == tostring(current.desired_model)
    local same_thinking = opts.thinking == nil or tostring(opts.thinking) == tostring(current.desired_thinking)
    if same_agent and same_model and same_thinking then
      self:notify("Already in a new conversation", vim.log.levels.INFO)
      if self.deps.focus_input then
        pcall(self.deps.focus_input)
      end
      return true
    end
    local model = opts.model or (same_agent and current.desired_model or nil)
    local thinking = opts.thinking or (same_agent and current.desired_thinking or nil)
    local mode = opts.mode or (same_agent and current.desired_mode or self:default_mode_for(agent))
    self:apply_draft_target(current, agent, model, thinking, mode, false)
    if self.deps.refresh_chrome then
      pcall(self.deps.refresh_chrome)
    end
    if self.deps.render then
      pcall(self.deps.render, current)
    end
    return true
  end
  local ok_inline, inline = pcall(require, "ade.inline")
  if ok_inline and type(inline.is_active) == "function" and inline.is_active() then
    pcall(inline.stop)
    self:notify("Stopped the active inline edit before starting a new conversation", vim.log.levels.WARN)
  end
  local current_agent = current and (current.agent_name or cfg.agent) or nil
  local same_agent = current ~= nil and current_agent == agent
  local model = opt_string(opts.model)
  if not model and same_agent then
    model = opt_string(current.desired_model)
      or opt_string(current.controls and current.controls.model and current.controls.model.current)
  end
  local thinking = opt_string(opts.thinking)
  if not thinking and same_agent then
    thinking = opt_string(current.desired_thinking)
      or opt_string(current.controls and current.controls.thinking and current.controls.thinking.current)
  end
  local mode = opt_string(opts.mode)
  if not mode and same_agent then
    mode = opt_string(current.desired_mode)
      or opt_string(current.controls and current.controls.mode and current.controls.mode.current)
      or opt_string(current.current_mode)
  end
  if not mode then
    mode = self:default_mode_for(agent)
  end
  self.draft_seq = (self.draft_seq or 0) + 1
  local id = string.format("draft-%s-%d", agent, self.draft_seq)
  while S.sess.all[id] do
    self.draft_seq = self.draft_seq + 1
    id = string.format("draft-%s-%d", agent, self.draft_seq)
  end
  local session = S.sess.runtime:create(id, cwd, {})
  session.draft_thread = true
  session.thread_id = nil
  session.thread_turn_seq = 0
  session.agent_name = agent
  session.profile = Agents.get(cfg.agents and cfg.agents[agent], agent)
  session.desired_model = model
  session.desired_thinking = thinking
  session.desired_mode = mode
  if same_agent and current then
    local inherited = {}
    if type(current.config_options) == "table" and #current.config_options > 0 then
      inherited.configOptions = vim.deepcopy(current.config_options)
    end
    if type(current.modes) == "table" then
      inherited.modes = vim.deepcopy(current.modes)
    end
    if opt_string(mode) then
      inherited.currentModeId = opt_string(mode)
    end
    if next(inherited) ~= nil then
      pcall(session.configure, session, inherited)
    end
  end
  self:refresh_preview(session, agent, model, thinking, mode, false)
  if self.deps.activate then
    self.deps.activate(session)
  else
    S.sess.current = session
  end
  if self.deps.refresh_chrome then
    pcall(self.deps.refresh_chrome)
  end
  if self.deps.render then
    pcall(self.deps.render, session)
  end
  if self.deps.focus_input then
    pcall(self.deps.focus_input)
  end
  if type(opts.on_created) == "function" then
    pcall(opts.on_created, session)
  end
  return true
end

---Find an already pooled/ready client for `session`'s target agent.
---@param session table|nil
---@return table|nil
function Threads:client_for(session, exact)
  local S = self:state()
  if not session or not S or not S.conn then
    return nil
  end
  local agent = session.agent_name
  local cwd = session.cwd
  if agent and cwd and type(S.conn.clients) == "table" then
    local client = S.conn.clients[agent .. "\0" .. cwd]
    if client and (type(client.is_ready) ~= "function" or client:is_ready()) then
      return client
    end
  end
  local active = S.conn.client
  local active_matches = active
    and (type(active.is_ready) ~= "function" or active:is_ready())
    and (agent == nil or active.agent_id == nil or active.agent_id == agent)
    and (cwd == nil or active.cwd == nil or active.cwd == cwd)
  if exact then
    return active_matches and active or nil
  end
  if active_matches then
    return active
  end
  return active
end

function Threads:ensure_client(agent, cwd, opts)
  opts = type(opts) == "table" and opts or {}
  local activate = opts.activate ~= false
  return async.await(function(done)
    local S = self:state()
    if type(S.conn.clients) == "table" then
      local existing = S.conn.clients[agent .. "\0" .. cwd]
      if existing and (type(existing.is_ready) ~= "function" or existing:is_ready()) then
        if activate then
          S.conn.client = existing
          S.conn.phase = "ready"
        end
        done(true, existing)
        return
      end
    end
    local service = S.conn and S.conn.service
    if service and type(service.ensure_agent_client) == "function" then
      local returned = false
      local function cb(ok, client, err)
        if returned then
          return
        end
        returned = true
        if ok and type(client) == "table" then
          done(true, client)
        else
          done(false, client or err or "unable to attach agent")
        end
      end
      local ok, res = pcall(service.ensure_agent_client, service, agent, cwd, cb, opts)
      if not ok then
        done(false, tostring(res))
      elseif type(res) == "table" and (type(res.is_ready) ~= "function" or res:is_ready()) then
        cb(true, res)
      end
      return
    end
    local client = S.conn.client
    if client and (type(client.is_ready) ~= "function" or client:is_ready()) then
      done(true, client)
    else
      done(false, "No agent process is running")
    end
  end)
end

function Threads:warm_agent(agent, cwd)
  local key = tostring(agent) .. "\0" .. tostring(cwd)
  if self.warming[key] then
    return
  end
  local generation = self:generation()
  self.warming[key] = true
  async.run(function()
    local ok, client = self:ensure_client(agent, cwd, { activate = false })
    self.warming[key] = nil
    if ok and type(client) ~= "table" then
      ok = false
    end
    if not ok or self.disposed then
      return
    end
    if generation ~= nil and self:generation() ~= generation then
      return
    end
    local S = self:state()
    if S.conn and type(S.conn.clients) == "table" and S.conn.clients[key] == nil then
      if type(client.is_ready) ~= "function" or client:is_ready() then
        S.conn.clients[key] = client
      end
    end
    -- A background warm must never replace the active connection/phase.
    if self.deps.refresh_chrome then
      pcall(self.deps.refresh_chrome)
    end
  end, function()
    self.warming[key] = nil
  end)
end

function Threads:promote(session, cb)
  local connection = self:connection()
  if not connection then
    if cb then
      pcall(cb, false, "the service connection is unavailable")
    end
    return
  end
  local cfg = self:config()
  local agent = session.agent_name or cfg.agent
  local params = {
    cwd = session.cwd,
    agent = agent,
    acp_session_id = session.acp_session_id or session.id,
    instance = session.instance,
    title = session.title,
    model = session.desired_model,
    seed_turns = build_seed_turns(session, cfg),
  }
  ServiceThreads.promote(connection, params, function(ok, value)
    if not ok then
      self:notify("unable to promote session to a shared thread: " .. describe(value), vim.log.levels.ERROR)
      if cb then
        pcall(cb, false, value)
      end
      return
    end
    if type(value) == "table" and type(value.thread) == "table" then
      session.thread_id = value.thread.thread_id
      session.thread_turn_seq = value.thread.turn_seq or #(params.seed_turns or {})
      session.thread_bindings = value.bindings or session.thread_bindings or {}
      session.draft_thread = false
      remember_last_thread(cfg, session, session.cwd)
      self:remember_binding(session, agent, session.acp_session_id or session.id)
      self:ensure_subscriptions()
    end
    if cb then
      pcall(cb, true, value)
    end
  end)
end

function Threads:handle_switch_error(value)
  local code = type(value) == "table" and value.code or nil
  if code == -32082 then
    self:notify("Wait for the current turn to finish or run :Ade cancel before switching agents", vim.log.levels.WARN)
  elseif code == -32085 then
    self:notify(
      "Cannot switch agents while this session leads an active team"
        .. (type(value) == "table" and value.message and (": " .. tostring(value.message)) or ""),
      vim.log.levels.WARN
    )
  else
    self:notify("unable to switch agent: " .. describe(value), vim.log.levels.WARN)
  end
end

function Threads:select_persisted_target(session, target, selection, entry)
  local connection = self:connection()
  if not connection then
    self:notify("the service connection is unavailable", vim.log.levels.WARN)
    return false
  end
  local same_agent = session.agent_name == target
  local default_mode = not same_agent and self:default_mode_for(target) or nil
  local params = {
    thread_id = session.thread_id,
    agent = target,
    model = opt_string(selection.model) or (same_agent and opt_string(session.desired_model) or nil),
    thinking = opt_string(selection.thinking) or (same_agent and opt_string(session.desired_thinking) or nil),
    mode = opt_string(selection.mode) or (same_agent and opt_string(session.desired_mode) or default_mode),
  }
  ServiceThreads.select_target(connection, params, function(ok, value)
    if not ok then
      self:handle_switch_error(value)
      return
    end
    local cfg = self:config()
    session.agent_name = target
    session.profile = Agents.get(cfg.agents and cfg.agents[target], target)
    if selection.model ~= nil then
      session.desired_model = opt_string(selection.model)
    elseif same_agent and type(value) == "table" and type(value.thread) == "table" and value.thread.active_model then
      session.desired_model = opt_string(value.thread.active_model)
    elseif not same_agent then
      session.desired_model = nil
    end
    if selection.thinking ~= nil then
      session.desired_thinking = opt_string(selection.thinking)
    elseif same_agent and type(value) == "table" and type(value.thread) == "table" and value.thread.active_thinking then
      session.desired_thinking = opt_string(value.thread.active_thinking)
    elseif not same_agent then
      session.desired_thinking = nil
    end
    if selection.mode ~= nil then
      session.desired_mode = opt_string(selection.mode)
    elseif same_agent and type(value) == "table" and type(value.thread) == "table" and value.thread.active_mode then
      session.desired_mode = opt_string(value.thread.active_mode)
    elseif not same_agent then
      session.desired_mode = default_mode
    end
    session.pending_handoff = type(value) == "table" and value.pending_handoff or nil
    if type(value) == "table" and type(value.binding) == "table" then
      session.thread_bindings = session.thread_bindings or {}
      local existing = session.thread_bindings[target]
      local binding = vim.deepcopy(value.binding)
      if type(existing) == "table" then
        if binding.acp_session_id == nil and type(existing.acp_session_id) == "string" then
          binding.acp_session_id = existing.acp_session_id
        end
        if binding.last_synced_turn == nil and existing.last_synced_turn ~= nil then
          binding.last_synced_turn = existing.last_synced_turn
        end
      end
      session.thread_bindings[target] = binding
      session.last_synced_turn = binding.last_synced_turn or session.last_synced_turn or 0
      if type(binding.acp_session_id) == "string" then
        session.acp_session_id = binding.acp_session_id
        session.acp_agent = target
        self.acp_sessions[binding.acp_session_id] = session
      end
    end
    if type(value) == "table" and type(value.thread) == "table" then
      session.thread_turn_seq = value.thread.turn_seq or session.thread_turn_seq
      if value.thread.title then
        session.title = value.thread.title
      end
    end
    self:refresh_preview(
      session,
      target,
      session.desired_model,
      session.desired_thinking,
      session.desired_mode,
      entry == nil,
      entry
    )
    self:warm_agent(target, session.cwd)
    if self.deps.refresh_chrome then
      pcall(self.deps.refresh_chrome)
    end
    if self.deps.render then
      pcall(self.deps.render, session)
    end
  end)
  return true
end

function Threads:switch_agent(target, selection, entry)
  if self.disposed or not self:enabled() then
    return false
  end
  selection = type(selection) == "table" and selection or {}
  local S = self:state()
  local cfg = self:config()
  local session = S.sess and S.sess.current or nil
  if selection.model ~= nil then
    record_recent_model(cfg, target, selection.model)
  end
  if not session then
    return self:new_draft({
      agent = target,
      model = selection.model,
      thinking = selection.thinking,
    })
  end
  if session.status ~= "idle" then
    self:notify("Wait for the current turn to finish or run :Ade cancel before switching agents", vim.log.levels.WARN)
    return false
  end
  if type(target) ~= "string" or not (cfg.agents and cfg.agents[target]) then
    self:notify("unknown agent " .. tostring(target), vim.log.levels.WARN)
    return false
  end
  self:ensure_subscriptions()
  if session.draft_thread then
    self:apply_draft_target(session, target, selection.model, selection.thinking, selection.mode, entry == nil, entry)
    self:warm_agent(target, session.cwd)
    if self.deps.refresh_chrome then
      pcall(self.deps.refresh_chrome)
    end
    if self.deps.render then
      pcall(self.deps.render, session)
    end
    return true
  end
  if session.thread_id == nil and #(session.blocks or {}) > 0 then
    self:promote(session, function(ok)
      if ok then
        self:select_persisted_target(session, target, selection, entry)
      end
    end)
    return true
  end
  if session.thread_id ~= nil then
    return self:select_persisted_target(session, target, selection, entry)
  end
  session.draft_thread = true
  session.thread_turn_seq = 0
  self:apply_draft_target(session, target, selection.model, selection.thinking, selection.mode, entry == nil, entry)
  self:warm_agent(target, session.cwd)
  if self.deps.refresh_chrome then
    pcall(self.deps.refresh_chrome)
  end
  if self.deps.render then
    pcall(self.deps.render, session)
  end
  return true
end

local function control_kind(session, control)
  if type(control) ~= "table" then
    return nil
  end
  local controls = session and session.controls or nil
  if controls then
    if control == controls.model then
      return "model"
    elseif control == controls.thinking then
      return "thinking"
    elseif control == controls.mode then
      return "mode"
    end
  end
  local category = type(control.option) == "table" and control.option.category or nil
  if category == "model" then
    return "model"
  elseif category == "thought_level" then
    return "thinking"
  elseif category == "mode" or control.source == "modes" then
    return "mode"
  end
  if control.id == "model" then
    return "model"
  elseif control.id == "thinking" or control.id == "reasoning_effort" then
    return "thinking"
  elseif control.id == "mode" then
    return "mode"
  end
  return nil
end

---Handle a same-agent Model Switcher confirmation on a Draft or Persisted Thread.
---Returns true when handled by Threads (no live `session/set_config_option` needed).
---@param selection table
---@param entry table|nil
---@return boolean
function Threads:apply_selection(selection, entry)
  if self.disposed or type(selection) ~= "table" then
    return false
  end
  local S = self:state()
  local cfg = self:config()
  local session = S.sess and S.sess.current or nil
  if not self:is_thread_session(session) then
    return false
  end
  local target = opt_string(selection.agent) or session.agent_name or cfg.agent
  if selection.model ~= nil then
    record_recent_model(cfg, target, selection.model)
  end
  if session.draft_thread then
    self:apply_draft_target(
      session,
      target,
      selection.model,
      selection.thinking,
      session.desired_mode,
      entry == nil,
      entry
    )
    if self.deps.refresh_chrome then
      pcall(self.deps.refresh_chrome)
    end
    if self.deps.render then
      pcall(self.deps.render, session)
    end
    return true
  end
  local has_live_acp = type(session.acp_session_id) == "string"
    and session.acp_session_id ~= ""
    and session.pending_handoff == nil
    and (session.acp_agent == nil or session.acp_agent == target)
    and self:client_for(session, true) ~= nil
    and session.controls ~= nil
    and session.controls.model ~= nil
  if not has_live_acp then
    return self:select_persisted_target(session, target, selection, entry)
  end
  if selection.model ~= nil then
    session.desired_model = opt_string(selection.model)
  end
  if selection.thinking ~= nil then
    session.desired_thinking = opt_string(selection.thinking)
  end
  return false
end

---Handle an `Options:apply()` change on a Draft Thread or unbound Persisted Thread.
---Returns true when handled locally/via `thread.select_target`.
---@param session table|nil
---@param control table|nil
---@param value any
---@return boolean
function Threads:handle_option(session, control, value)
  if not self:is_thread_session(session) or type(control) ~= "table" then
    return false
  end
  local cfg = self:config()
  local target = session.agent_name or cfg.agent
  local kind = control_kind(session, control)
  if session.draft_thread then
    if kind == "model" then
      session.desired_model = opt_string(value)
      record_recent_model(cfg, target, value)
      self:refresh_preview(session, target, session.desired_model, session.desired_thinking, session.desired_mode, true)
    elseif kind == "thinking" then
      session.desired_thinking = opt_string(value)
      self:refresh_preview(
        session,
        target,
        session.desired_model,
        session.desired_thinking,
        session.desired_mode,
        false
      )
    elseif kind == "mode" then
      session.desired_mode = opt_string(value)
      if control.source == "modes" then
        session.current_mode = opt_string(value)
        session:refresh_controls()
      else
        self:refresh_preview(
          session,
          target,
          session.desired_model,
          session.desired_thinking,
          session.desired_mode,
          false
        )
      end
    else
      control.current = value
      if type(control.option) == "table" then
        control.option.currentValue = value
      end
      session:refresh_controls()
    end
    session._toolbar_labels = nil
    if self.deps.refresh_chrome then
      pcall(self.deps.refresh_chrome)
    end
    if self.deps.render then
      pcall(self.deps.render, session)
    end
    return true
  end
  local has_live_acp = type(session.acp_session_id) == "string"
    and session.acp_session_id ~= ""
    and session.pending_handoff == nil
    and (session.acp_agent == nil or session.acp_agent == target)
    and self:client_for(session, true) ~= nil
  if not has_live_acp and kind ~= nil then
    if kind == "model" then
      record_recent_model(cfg, target, value)
    end
    local selection = {}
    selection[kind] = value
    return self:select_persisted_target(session, target, selection)
  end
  return false
end

---Keep thread desired_* fields and persisted thread target in sync after a live
---ACP control write succeeds.
---@param session table|nil
---@param control table|nil
---@param value any
function Threads:sync_applied_option(session, control, value)
  if not self:is_thread_session(session) or type(control) ~= "table" then
    return
  end
  local kind = control_kind(session, control)
  if kind == "model" then
    session.desired_model = opt_string(value)
  elseif kind == "thinking" then
    session.desired_thinking = opt_string(value)
  elseif kind == "mode" then
    session.desired_mode = opt_string(value)
  else
    return
  end
  local connection = self:connection()
  if session.thread_id and session.status == "idle" and connection and self:enabled() then
    local cfg = self:config()
    ServiceThreads.select_target(connection, {
      thread_id = session.thread_id,
      agent = session.agent_name or cfg.agent,
      model = opt_string(session.desired_model),
      thinking = opt_string(session.desired_thinking),
      mode = opt_string(session.desired_mode),
    }, function() end)
  end
end

---Ensure a Draft Thread has cached controls populated before opening a control picker.
---@param session table|nil
---@param cb fun()
---@return boolean deferred
function Threads:ensure_draft_controls(session, cb)
  if not session or not session.draft_thread or not self:enabled() or not self:connection() then
    return false
  end
  local cfg = self:config()
  local agent = session.agent_name or cfg.agent
  self:refresh_preview(
    session,
    agent,
    session.desired_model,
    session.desired_thinking,
    session.desired_mode,
    true,
    nil,
    cb
  )
  return true
end

local function client_tracks(client, id)
  if not client or type(id) ~= "string" then
    return false
  end
  local lists = { client.sessions, type(client.proc) == "table" and client.proc.sessions or nil }
  for _, list in ipairs(lists) do
    if type(list) == "table" then
      if list[id] ~= nil then
        return true
      end
      for _, item in ipairs(list) do
        if item == id or (type(item) == "table" and item.sessionId == id) then
          return true
        end
      end
    end
  end
  return false
end

function Threads:mark_live(client, id)
  if not client or not id then
    return
  end
  self.live_sessions[client] = self.live_sessions[client] or {}
  self.live_sessions[client][id] = true
end

function Threads:apply_session_result(session, result)
  if type(result) ~= "table" then
    return
  end
  local payload = {}
  if type(result.configOptions) == "table" then
    payload.configOptions = result.configOptions
  end
  if type(result.modes) == "table" then
    payload.modes = result.modes
  end
  if type(result.currentModeId) == "string" then
    payload.currentModeId = result.currentModeId
  end
  if next(payload) ~= nil then
    session:configure(payload)
    session._toolbar_labels = nil
  end
end

function Threads:apply_control(client, session, acp_session_id, control, desired)
  if not control or desired == nil or tostring(control.current) == tostring(desired) then
    return true
  end
  local ok, result
  if control.source == "modes" then
    ok, result = client:set_mode(acp_session_id, desired)
  else
    ok, result = client:set_config_option(acp_session_id, control.id, desired)
  end
  if not ok then
    return false, result
  end
  if control.source == "modes" then
    session.current_mode = desired
    session:refresh_controls()
  elseif type(result) == "table" and result.configOptions ~= nil then
    session:configure(result)
  else
    control.current = desired
    if control.option then
      control.option.currentValue = desired
    end
    session:refresh_controls()
  end
  session._toolbar_labels = nil
  return true
end

function Threads:prepare_turn_coro(session, blocks)
  local S = self:state()
  local cfg = self:config()
  local connection = self:connection()
  if not connection then
    return nil, "the service connection is unavailable"
  end
  local target = session.agent_name or cfg.agent
  local cwd = session.cwd or (self.deps.resolve_cwd and self.deps.resolve_cwd()) or cfg.cwd or vim.fn.getcwd()
  local pointer = session.controls
  local desired_model = opt_string(session.desired_model)
    or opt_string(pointer and pointer.model and pointer.model.current)
  local desired_thinking = opt_string(session.desired_thinking)
    or opt_string(pointer and pointer.thinking and pointer.thinking.current)
  local desired_mode = opt_string(session.desired_mode) or opt_string(pointer and pointer.mode and pointer.mode.current)
  session.profile = Agents.get(cfg.agents and cfg.agents[target], target)
  if session.draft_thread or session.thread_id == nil then
    if session.draft_thread then
      local params = {
        cwd = cwd,
        agent = target,
        model = desired_model,
        thinking = desired_thinking,
        mode = desired_mode,
        title = session.title,
      }
      local ok, value = async.await(function(done)
        ServiceThreads.create(connection, params, function(created, result)
          done(created, result)
        end)
      end)
      if not ok or type(value) ~= "table" or type(value.thread) ~= "table" then
        return nil, "thread.create failed: " .. describe(value)
      end
      session.thread_id = value.thread.thread_id
      session.draft_thread = false
      session.thread_turn_seq = value.thread.turn_seq or 0
      session.thread_bindings = value.bindings or {}
      if value.thread.title then
        session.title = value.thread.title
      end
      remember_last_thread(cfg, session, cwd)
      self:ensure_subscriptions()
    else
      return nil, "cannot send a thread turn without a thread_id"
    end
  end
  local ok_client, client = self:ensure_client(target, cwd)
  if not ok_client or type(client) ~= "table" then
    return nil, type(client) == "string" and client or "No agent process is running"
  end
  if S.conn then
    S.conn.client = client
    S.conn.phase = "ready"
  end
  local instance = instance_of(client)
  local previous_instance = session.instance
  session.instance = instance
  local bindings = session.thread_bindings or {}
  local binding = bindings[target]
  local acp_session_id, last_synced_turn
  local live_id
  local same_instance = previous_instance ~= nil and instance ~= nil and previous_instance == instance
  if binding and binding.acp_session_id then
    if
      client_tracks(client, binding.acp_session_id)
      or (self.live_sessions[client] and self.live_sessions[client][binding.acp_session_id])
      or (same_instance and session.acp_session_id == binding.acp_session_id)
    then
      live_id = binding.acp_session_id
    end
  end
  if
    not live_id
    and session.acp_session_id
    and session.agent_name == target
    and (session.acp_agent == nil or session.acp_agent == target)
    and (
      client_tracks(client, session.acp_session_id)
      or (self.live_sessions[client] and self.live_sessions[client][session.acp_session_id])
      or same_instance
    )
  then
    live_id = session.acp_session_id
  end
  local function bind(session_id, reset_sync)
    local params = {
      thread_id = session.thread_id,
      agent = target,
      instance = instance,
      acp_session_id = session_id,
      reset_sync = reset_sync == true,
    }
    local ok, value = async.await(function(done)
      ServiceThreads.bind_session(connection, params, function(bound, result)
        done(bound, result)
      end)
    end)
    if not ok then
      return false, value
    end
    session.thread_bindings = session.thread_bindings or {}
    local bound = type(value) == "table" and value.binding or nil
    if type(bound) == "table" then
      session.thread_bindings[target] = bound
      last_synced_turn = bound.last_synced_turn or last_synced_turn or 0
    else
      last_synced_turn = last_synced_turn or (reset_sync and 0 or (binding and binding.last_synced_turn) or 0)
      session.thread_bindings[target] = {
        agent = target,
        acp_session_id = session_id,
        last_synced_turn = last_synced_turn,
      }
    end
    session.last_synced_turn = last_synced_turn
    session.acp_session_id = session_id
    session.acp_agent = target
    session.instance = instance
    self:remember_binding(session, target, session_id)
    self:mark_live(client, session_id)
    return true
  end

  if live_id then
    acp_session_id = live_id
    last_synced_turn = (binding and binding.last_synced_turn) or session.last_synced_turn or 0
    session.acp_session_id = acp_session_id
    session.acp_agent = target
    session.last_synced_turn = last_synced_turn
    self:remember_binding(session, target, acp_session_id)
    self:mark_live(client, acp_session_id)
  elseif binding and binding.acp_session_id then
    local existing_id = binding.acp_session_id
    local recovered = false
    local caps = capabilities.agent(client)
    local supports_resume = capabilities.supports(caps, "sessionCapabilities.resume")
    if
      not supports_resume
      and type(client.agent_capabilities) ~= "function"
      and type(client.resume_session) == "function"
    then
      supports_resume = true
    end
    if supports_resume and type(client.resume_session) == "function" then
      local ok, result = client:resume_session(existing_id, cwd)
      if ok and type(result) == "table" then
        acp_session_id = existing_id
        last_synced_turn = binding.last_synced_turn or 0
        self:apply_session_result(session, result)
        local bound = bind(existing_id, false)
        if bound then
          recovered = true
        end
      end
    end
    if not recovered and capabilities.supports(caps, "loadSession") and type(client.load_session) == "function" then
      local released = false
      local function release_replay()
        if released then
          return
        end
        released = true
        release_client_replay(client, existing_id)
        self:end_silent_recovery(existing_id)
      end
      self:begin_silent_recovery(existing_id)
      suppress_client_replay(client, existing_id)
      async.finally(release_replay)
      local ok, result = client:load_session(existing_id, cwd)
      release_replay()
      if ok and type(result) == "table" then
        acp_session_id = existing_id
        last_synced_turn = binding.last_synced_turn or 0
        self:apply_session_result(session, result)
        local bound = bind(existing_id, false)
        if bound then
          recovered = true
        end
      end
    end
    if not recovered then
      local ok, result = client:new_session(cwd)
      if not ok or type(result) ~= "table" or type(result.sessionId) ~= "string" then
        return nil, "session/new failed: " .. describe(result)
      end
      acp_session_id = result.sessionId
      last_synced_turn = 0
      self:apply_session_result(session, result)
      local bound, err = bind(acp_session_id, true)
      if not bound then
        return nil, "thread.bind_session failed: " .. describe(err)
      end
    end
  else
    local ok, result = client:new_session(cwd)
    if not ok or type(result) ~= "table" or type(result.sessionId) ~= "string" then
      return nil, "session/new failed: " .. describe(result)
    end
    acp_session_id = result.sessionId
    last_synced_turn = 0
    self:apply_session_result(session, result)
    local bound, err = bind(acp_session_id, true)
    if not bound then
      return nil, "thread.bind_session failed: " .. describe(err)
    end
  end

  if session.controls == nil then
    session:refresh_controls()
  end
  local controls = session.controls or {}
  local ok_model, model_err = self:apply_control(client, session, acp_session_id, controls.model, desired_model)
  if not ok_model then
    return nil, "unable to set model: " .. describe(model_err)
  end
  local thinking_control = session.controls and session.controls.thinking or controls.thinking
  local ok_thinking, thinking_err =
    self:apply_control(client, session, acp_session_id, thinking_control, desired_thinking)
  if not ok_thinking then
    return nil, "unable to set thinking: " .. describe(thinking_err)
  end
  local mode_control = session.controls and session.controls.mode or controls.mode
  if desired_mode == nil then
    desired_mode = self:default_mode_for(target, mode_control)
  elseif desired_mode == self:default_mode_for(target) and mode_control then
    -- If the desired mode is the implicit agent default and this adapter does
    -- not advertise it, fall back cleanly instead of failing the turn.
    desired_mode = self:default_mode_for(target, mode_control)
  end
  local ok_mode, mode_err = self:apply_control(client, session, acp_session_id, mode_control, desired_mode)
  if not ok_mode then
    return nil, "unable to set mode: " .. describe(mode_err)
  end
  session.desired_model = desired_model
  session.desired_thinking = desired_thinking
  session.desired_mode = desired_mode
  local prompt_params = {
    thread_id = session.thread_id,
    agent = target,
    instance = instance,
    acp_session_id = acp_session_id,
    model = desired_model,
    thinking = desired_thinking,
    user_blocks = blocks,
    supports_resource_link = true,
  }
  local prepared_ok, prepared = async.await(function(done)
    ServiceThreads.prepare_turn(connection, prompt_params, function(ok, value)
      done(ok, value)
    end)
  end)
  if not prepared_ok or type(prepared) ~= "table" then
    return nil, "thread.prepare_turn failed: " .. describe(prepared)
  end
  local turn_no = tonumber(prepared.turn_no) or ((session.thread_turn_seq or 0) + 1)
  local handoff = type(prepared.handoff) == "table" and prepared.handoff or nil
  local applied_state = nil
  local function apply_local()
    if applied_state then
      return
    end
    local anchor = session.pending_user
    if not anchor then
      for index = #session.blocks, 1, -1 do
        if session.blocks[index].kind == "user" then
          anchor = session.blocks[index]
          break
        end
      end
    end
    local snapshot = {
      turn_agent = session.turn_agent,
      turn_model = session.turn_model,
      agent_name = session.agent_name,
      model_name = session.model_name,
      profile = session.profile,
      agents_used = vim.deepcopy(session.agents_used or {}),
      thread_turn_seq = session.thread_turn_seq,
      active_turn_handoff = session.active_turn_handoff,
      suppress_user_echo = session.suppress_user_echo,
      pending_handoff = session.pending_handoff,
      last_switch = session.last_switch,
      status = session.status,
    }
    local existing = {}
    for _, block in ipairs(session.blocks) do
      existing[block] = true
    end
    reducer.apply(session, {
      sessionUpdate = "_ade/thread_turn_start",
      thread_id = session.thread_id,
      turn_no = turn_no,
      agent = target,
      model = desired_model,
      thinking = desired_thinking,
      handoff = handoff,
    })
    local inserted = {}
    for _, block in ipairs(session.blocks) do
      if not existing[block] then
        inserted[#inserted + 1] = block
      end
    end
    if #inserted > 0 and anchor and existing[anchor] then
      local ordered = {}
      local placed = false
      for _, block in ipairs(session.blocks) do
        if existing[block] then
          if block == anchor and not placed then
            for _, new_block in ipairs(inserted) do
              ordered[#ordered + 1] = new_block
            end
            placed = true
          end
          ordered[#ordered + 1] = block
        end
      end
      if not placed then
        for _, new_block in ipairs(inserted) do
          ordered[#ordered + 1] = new_block
        end
      end
      for index, block in ipairs(ordered) do
        block._index = index
      end
      session.blocks = ordered
      session.version = (session.version or 0) + 1
    end
    applied_state = { snapshot = snapshot, inserted = inserted }
    if self.deps.refresh_chrome then
      pcall(self.deps.refresh_chrome)
    end
    if self.deps.render then
      pcall(self.deps.render, session)
    end
  end
  local function rollback_local()
    if not applied_state then
      return
    end
    local snapshot = applied_state.snapshot
    local removed = {}
    for _, block in ipairs(applied_state.inserted) do
      removed[block] = true
    end
    local kept = {}
    for _, block in ipairs(session.blocks) do
      if not removed[block] then
        kept[#kept + 1] = block
      end
    end
    for index, block in ipairs(kept) do
      block._index = index
    end
    session.blocks = kept
    session.turn_agent = snapshot.turn_agent
    session.turn_model = snapshot.turn_model
    session.agent_name = snapshot.agent_name
    session.model_name = snapshot.model_name
    session.profile = snapshot.profile
    session.agents_used = snapshot.agents_used
    session.thread_turn_seq = snapshot.thread_turn_seq
    session.active_turn_handoff = snapshot.active_turn_handoff
    session.suppress_user_echo = snapshot.suppress_user_echo
    session.pending_handoff = snapshot.pending_handoff
    session.last_switch = snapshot.last_switch
    session.status = snapshot.status
    session.version = (session.version or 0) + 1
    applied_state = nil
    if self.deps.refresh_chrome then
      pcall(self.deps.refresh_chrome)
    end
    if self.deps.render then
      pcall(self.deps.render, session)
    end
  end
  local abort_connection = connection
  local abort_thread_id = session.thread_id
  return {
    client = client,
    acp_session_id = acp_session_id,
    prompt_blocks = type(prepared.prompt_blocks) == "table" and prepared.prompt_blocks or blocks,
    handoff = handoff,
    turn_no = turn_no,
    agent = target,
    instance = instance,
    apply_local = apply_local,
    rollback_local = rollback_local,
    abort = function()
      async.run(function()
        async.await(function(done)
          ServiceThreads.abort_prepared(abort_connection, {
            thread_id = abort_thread_id,
            turn_no = turn_no,
          }, function(ok, value)
            done(ok, value)
          end)
        end)
      end)
    end,
  }
end

function Threads:prepare_turn(session, blocks, cb)
  if not self:enabled() then
    pcall(cb, false, "shared threads require the service backend")
    return
  end
  self:ensure_subscriptions()
  local settled = false
  local function finish(ok, value)
    if settled then
      return
    end
    settled = true
    pcall(cb, ok, value)
  end
  async.run(function()
    local result, err = self:prepare_turn_coro(session, blocks)
    if result then
      finish(true, result)
    else
      finish(false, err or "unable to prepare thread turn")
    end
  end, function(err)
    finish(false, tostring(err))
  end)
end

---Decode one event from `thread.open` or `thread.event` into an ACP update.
---@param event table
---@return table|nil update
local function event_update(event)
  if type(event) ~= "table" then
    return nil
  end
  local message = event.message
  local decoded = message
  if type(decoded) == "string" then
    local ok, value = pcall(vim.json.decode, decoded)
    decoded = ok and value or nil
  end
  if type(decoded) == "table" then
    if
      decoded.method == "session/update"
      and type(decoded.params) == "table"
      and type(decoded.params.update) == "table"
    then
      return decoded.params.update
    end
    if type(decoded.params) == "table" and type(decoded.params.update) == "table" then
      return decoded.params.update
    end
    if
      (decoded.method == "_ade/thread_turn_start" or decoded.method == "_ade/thread_turn_end")
      and type(decoded.params) == "table"
    then
      local update = vim.tbl_extend("force", {}, decoded.params)
      update.sessionUpdate = decoded.method
      return update
    end
    if type(decoded.sessionUpdate) == "string" then
      return decoded
    end
    if type(decoded.update) == "table" and type(decoded.update.sessionUpdate) == "string" then
      return decoded.update
    end
    if
      type(decoded.kind) == "string"
      and (decoded.kind == "_ade/thread_turn_start" or decoded.kind == "_ade/thread_turn_end")
    then
      local update = vim.tbl_extend("force", {}, decoded)
      update.sessionUpdate = decoded.kind
      update.kind = nil
      update.message = nil
      return update
    end
  end
  local kind = event.kind
  if type(kind) == "string" then
    if kind == "_ade/thread_turn_start" or kind == "_ade/thread_turn_end" then
      local update
      if type(decoded) == "table" and decoded.sessionUpdate == nil then
        update = vim.tbl_extend("force", {}, decoded)
      else
        update = vim.tbl_extend("force", {}, event)
      end
      if type(decoded) == "table" and type(decoded.params) == "table" then
        update = vim.tbl_extend("force", update, decoded.params)
      end
      update.sessionUpdate = kind
      update.message = nil
      return update
    end
    if kind == "session/update" and type(event.update) == "table" then
      return event.update
    end
  end
  if type(event.update) == "table" then
    return event.update
  end
  return nil
end

---Evict a dead background client and settle any turn that belonged to it.
local function settle_background_client(threads, client)
  local S = threads:state()
  if not S or not S.conn then
    return
  end
  local evicted = false
  if type(S.conn.clients) == "table" then
    for key, pooled in pairs(S.conn.clients) do
      if pooled == client then
        S.conn.clients[key] = nil
        evicted = true
      end
    end
  end
  local live = threads.live_sessions and threads.live_sessions[client] or nil
  local dead = {}
  local function collect(list)
    if type(list) ~= "table" then
      return
    end
    for key, item in pairs(list) do
      if type(key) == "string" and (item == true or type(item) == "table") then
        dead[key] = true
      end
      if type(item) == "string" then
        dead[item] = true
      elseif type(item) == "table" and type(item.sessionId) == "string" then
        dead[item.sessionId] = true
      end
    end
  end
  collect(client.sessions)
  if type(client.proc) == "table" then
    collect(client.proc.sessions)
  end
  collect(live)
  if threads.live_sessions then
    threads.live_sessions[client] = nil
  end
  local agent = client.agent_id
  local instance = instance_of(client)
  for _, session in pairs((S.sess and S.sess.all) or {}) do
    local belongs = false
    if type(session.thread_bindings) == "table" then
      for _, binding in pairs(session.thread_bindings) do
        if
          type(binding) == "table"
          and type(binding.acp_session_id) == "string"
          and dead[binding.acp_session_id]
          and (agent == nil or binding.agent == nil or binding.agent == agent)
        then
          belongs = true
          break
        end
      end
    end
    if
      not belongs
      and type(session.acp_session_id) == "string"
      and dead[session.acp_session_id]
      and (agent == nil or session.acp_agent == nil or session.acp_agent == agent)
    then
      belongs = true
    end
    if
      not belongs
      and agent ~= nil
      and session.agent_name == agent
      and instance ~= nil
      and session.instance == instance
    then
      belongs = true
    end
    if belongs and (session.status ~= "idle" or session.prompt_task ~= nil) then
      local task = session.prompt_task
      session.prompt_task = nil
      if task and type(task.cancel) == "function" then
        pcall(task.cancel, task)
      end
      session:finish_turn("error")
      threads:notify(
        string.format("Background turn in %s failed: agent exited", tostring(session.agent_name or agent or "thread")),
        vim.log.levels.WARN
      )
      if S.sess.current == session then
        if threads.deps.render then
          pcall(threads.deps.render, session)
        end
        if threads.deps.refresh_chrome then
          pcall(threads.deps.refresh_chrome)
        end
      end
    end
  end
  if evicted and threads.deps.refresh_chrome then
    pcall(threads.deps.refresh_chrome)
  end
end

---Apply an event from a background pooled client without touching the active
---panel session. Called by the connection's event guard for non-active clients.
function Threads:on_background_event(client, name, payload)
  if name == "exit" then
    settle_background_client(self, client)
    return
  end
  if name ~= "session_update" or type(payload) ~= "table" then
    return
  end
  local id = payload.sessionId
  local session = id and self.acp_sessions[id] or nil
  if not session then
    return
  end
  local S = self:state()
  if session == S.sess.current then
    return
  end
  return reducer.apply(session, payload.update or {})
end

function Threads:on_thread_event(payload)
  if type(payload) ~= "table" then
    return
  end
  local thread_id = payload.thread_id
  local session = thread_id and self:session_by_thread(thread_id) or nil
  if not session then
    return
  end
  local update = event_update(payload)
  if not update then
    return
  end
  if update.sessionUpdate == "_ade/thread_turn_start" then
    if update.agent == nil then
      update.agent = payload.agent
    end
    if update.model == nil then
      update.model = payload.model
    end
    if update.turn_no == nil then
      update.turn_no = payload.turn_no
    end
  end
  local changed = reducer.apply(session, update, { thread_event = true })
  local S = self:state()
  if changed then
    if S.sess.current == session then
      if self.deps.render then
        pcall(self.deps.render, session)
      end
      if self.deps.refresh_chrome then
        pcall(self.deps.refresh_chrome)
      end
    end
  end
end

function Threads:on_thread_updated(payload)
  if type(payload) ~= "table" then
    return
  end
  local thread = type(payload.thread) == "table" and payload.thread or payload
  if type(thread.thread_id) ~= "string" then
    return
  end
  local session = self:session_by_thread(thread.thread_id)
  if not session then
    return
  end
  if thread.title ~= nil then
    session.title = thread.title
  end
  if type(thread.turn_seq) == "number" then
    session.thread_turn_seq = thread.turn_seq
  end
  if type(thread.active_model) == "string" and thread.active_agent == session.agent_name then
    session.desired_model = thread.active_model
  end
  if type(thread.active_thinking) == "string" and thread.active_agent == session.agent_name then
    session.desired_thinking = thread.active_thinking
  end
  local S = self:state()
  if
    session ~= S.sess.current
    and thread.running_turn == nil
    and session.status ~= "idle"
    and not session.prompt_task
  then
    session:finish_turn("end_turn")
    self:notify(
      string.format("Background turn finished in %s", tostring(thread.active_agent or session.agent_name or "thread"))
    )
  end
  if session == S.sess.current then
    if self.deps.render then
      pcall(self.deps.render, session)
    end
  end
  if self.deps.refresh_chrome then
    pcall(self.deps.refresh_chrome)
  end
end

function Threads:open_thread(thread_id, opts, cb)
  if type(opts) == "function" then
    opts, cb = nil, opts
  end
  opts = opts or {}
  local connection = self:connection()
  if not connection or not self:enabled() then
    self:notify("shared threads require the service backend", vim.log.levels.WARN)
    if cb then
      pcall(cb, false, "shared threads require the service backend")
    end
    return false
  end
  self:ensure_subscriptions()
  local params = { thread_id = thread_id }
  if opts.after_seq then
    params.after_seq = opts.after_seq
  end
  ServiceThreads.open(connection, params, function(ok, value)
    if not ok or type(value) ~= "table" or type(value.thread) ~= "table" then
      self:notify("unable to open shared thread: " .. describe(value), vim.log.levels.WARN)
      if cb then
        pcall(cb, false, value)
      end
      return
    end
    local thread = value.thread
    local S = self:state()
    local cfg = self:config()
    local cwd = type(thread.cwd) == "string" and thread.cwd ~= "" and thread.cwd or opts.cwd
    local id = thread.thread_id
    local session = S.sess.runtime:stage(id, cwd)
    session.id = id
    session.cwd = cwd
    session.thread_id = id
    session.draft_thread = false
    session.title = thread.title
    session.agent_name = thread.active_agent or cfg.agent
    session.profile = Agents.get(cfg.agents and cfg.agents[session.agent_name], session.agent_name)
    session.model_name = thread.active_model
    session.desired_model = thread.active_model
    session.desired_thinking = thread.active_thinking
    session.desired_mode = thread.active_mode
    session.thread_turn_seq = thread.turn_seq or 0
    session.thread_bindings = value.bindings or {}
    session.turn_agent = nil
    session.turn_model = nil
    session.agents_used = {}
    if type(thread.agents_used) == "table" then
      for _, agent in ipairs(thread.agents_used) do
        session.agents_used[#session.agents_used + 1] = agent
      end
    end
    for agent, binding in pairs(value.bindings or {}) do
      if type(binding) == "table" and type(binding.acp_session_id) == "string" then
        self.acp_sessions[binding.acp_session_id] = session
        if binding.last_synced_turn and agent == session.agent_name then
          session.last_synced_turn = binding.last_synced_turn
        end
      end
    end
    for _, event in ipairs(type(value.events) == "table" and value.events or {}) do
      local update = event_update(event)
      if update then
        if update.sessionUpdate == "_ade/thread_turn_start" then
          if update.agent == nil then
            update.agent = event.agent
          end
          if update.model == nil then
            update.model = event.model
          end
          if update.turn_no == nil then
            update.turn_no = event.turn_no
          end
        end
        reducer.apply(session, update, { replay = true })
      end
    end
    if session.turn_agent == nil and session.agent_name then
      session.turn_agent = session.agent_name
      session.turn_model = thread.active_model
    end
    if #session.agents_used == 0 and session.agent_name then
      session.agents_used[1] = session.agent_name
    end
    if session.desired_model == nil and session.turn_model then
      session.desired_model = session.turn_model
    end
    session.status = thread.running_turn ~= nil and "running" or "idle"
    session.needs_load = false
    session:finish_thought()
    session.historical = false
    S.sess.runtime:commit(session)
    self:refresh_preview(
      session,
      session.agent_name,
      session.desired_model,
      session.desired_thinking,
      session.desired_mode,
      true
    )
    if type(thread.binding) == "table" and type(thread.binding.acp_session_id) == "string" then
      self.acp_sessions[thread.binding.acp_session_id] = session
    end
    if opts.cwd and cwd and vim.fs.normalize(opts.cwd) ~= vim.fs.normalize(cwd) then
      session.cwd = cwd
    end
    remember_last_thread(cfg, session, cwd)
    if self.deps.activate then
      self.deps.activate(session)
    else
      S.sess.current = session
    end
    if self.deps.refresh_chrome then
      pcall(self.deps.refresh_chrome)
    end
    if self.deps.render then
      pcall(self.deps.render, session)
    end
    if cb then
      pcall(cb, true, session)
    end
  end)
  return true
end

return M
