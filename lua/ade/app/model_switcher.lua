-- Unified Agent + Model + Thinking switcher state and actions.
--
-- The app layer owns the service catalog (`models.cached` / `models.refresh` /
-- `models.updated`), resolves model-specific controls (including
-- `model_variants`) and applies selections through the session Options service.
-- The floating window (`ade.ui.model_switcher`) only renders a plain view table
-- and reports confirmed selections back here.
local Agents = require("ade.agents")
local Controls = require("ade.session.controls")
local RecentModels = require("ade.storage.recent_models")
local ServiceModels = require("ade.service.models")

local M = {}

local channel_seq = 0

local function error_text(err)
  if type(err) == "table" then
    return tostring(err.message or err.code or "failed")
  end
  return tostring(err or "failed")
end

local Switcher = {}
Switcher.__index = Switcher

---@param deps table
---@return table
function M.new(deps)
  channel_seq = channel_seq + 1
  return setmetatable({
    deps = deps,
    channel = string.format("model-switcher-%d-%d", vim.uv.os_getpid(), channel_seq),
    ui = nil,
    mode = nil,
    connection = nil,
    hello_connection = nil,
    round = 0,
    refresh_seq = 0,
    disposed = false,
    pending_service = false,
    configured = {},
    agent_ids = {},
    params = {},
    unavailable = {},
    entries = {},
    errors = {},
    refreshing = {},
    updated_agents = {},
    status = nil,
    pick_callback = nil,
  }, Switcher)
end

function Switcher:state()
  return self.deps.state()
end

function Switcher:config()
  return self.deps.config()
end

function Switcher:notify(message, level)
  local target = self.deps.notify
  if type(target) == "function" then
    target(message, level)
  else
    vim.notify("ade.nvim: " .. tostring(message), level or vim.log.levels.INFO)
  end
end

function Switcher:current_session()
  local S = self:state()
  if type(S) ~= "table" then
    return nil
  end
  return (S.sess and S.sess.current) or S.session or nil
end

function Switcher:service_connection()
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

local function has_models_feature(connection)
  if type(connection.has_feature) == "function" then
    local ok, has = pcall(connection.has_feature, connection, "models")
    return ok and has == true
  end
  local info = connection.version_info
  local features = type(info) == "table" and info.features or nil
  if type(features) == "table" then
    for _, feature in ipairs(features) do
      if feature == "models" then
        return true
      end
    end
  end
  return false
end

function Switcher:recent_limit(cfg)
  local ui = type(cfg) == "table" and cfg.ui or nil
  if type(ui) == "table" and type(ui.recent_models) == "number" then
    return ui.recent_models
  end
  return RecentModels.DEFAULT_LIMIT
end

local function thinking_info(control)
  if type(control) ~= "table" then
    return nil
  end
  local options = {}
  for _, entry in ipairs(control.options or {}) do
    options[#options + 1] = {
      value = entry.value,
      name = entry.name or tostring(entry.value),
      description = entry.description,
    }
  end
  if #options == 0 then
    return nil
  end
  return {
    id = control.id,
    name = control.name or "Thinking",
    current = control.current,
    options = options,
  }
end

local function controls_for(entry, model_id, profile)
  local variant = type(entry.model_variants) == "table" and entry.model_variants[model_id] or nil
  local proxy
  if type(variant) == "table" then
    if variant.config_options ~= nil then
      -- An explicit variant config option list is authoritative, even when it
      -- is empty: legacy `modes` must not leak back in as a fallback.
      proxy = {
        config_options = type(variant.config_options) == "table" and variant.config_options or nil,
        modes = nil,
      }
    else
      local modes = variant.modes ~= nil and variant.modes or entry.modes
      proxy = { config_options = entry.config_options, modes = modes }
    end
  else
    proxy = { config_options = entry.config_options, modes = entry.modes }
  end
  local ok, controls = pcall(Controls.build, proxy, profile)
  if ok and type(controls) == "table" then
    return controls
  end
  return { extras = {} }
end

local function extract_models(entry, cfg, agent_id)
  local profile = Agents.get(cfg.agents and cfg.agents[agent_id], agent_id)
  local base = controls_for(entry, nil, profile)
  local options = {}
  if base.model and type(base.model.options) == "table" and #base.model.options > 0 then
    options = base.model.options
  elseif type(entry.model_variants) == "table" and next(entry.model_variants) ~= nil then
    for id in pairs(entry.model_variants) do
      options[#options + 1] = { value = id, name = tostring(id) }
    end
    table.sort(options, function(a, b)
      return tostring(a.value) < tostring(b.value)
    end)
  end
  local models = {}
  for _, option in ipairs(options) do
    local model_id = option.value
    local thinking_control = controls_for(entry, model_id, profile).thinking
    models[#models + 1] = {
      id = model_id,
      value = model_id,
      name = option.name or tostring(model_id),
      description = option.description,
      thinking = thinking_info(thinking_control),
    }
  end
  return models, base
end

function Switcher:direct_thinking()
  local session = self:current_session()
  local controls = session and session.controls
  return controls and thinking_info(controls.thinking) or nil
end

function Switcher:direct_view()
  local cfg = self:config() or {}
  local session = self:current_session()
  if session and not session.controls and type(session.refresh_controls) == "function" then
    pcall(session.refresh_controls, session)
  end
  local controls = session and session.controls or { extras = {} }
  local agent_id = (session and session.agent_name) or cfg.agent or "agent"
  local profile = Agents.get(cfg.agents and cfg.agents[agent_id], agent_id)
  local thinking = thinking_info(controls.thinking)
  local models = {}
  local model_control = controls.model
  for _, entry in ipairs(model_control and model_control.options or {}) do
    models[#models + 1] = {
      id = entry.value,
      value = entry.value,
      name = entry.name or tostring(entry.value),
      description = entry.description,
      thinking = thinking,
    }
  end
  local recent = RecentModels.get(agent_id, self:recent_limit(cfg))
  local ui = type(cfg.ui) == "table" and cfg.ui or {}
  return {
    mode = "direct",
    agents = {
      {
        id = agent_id,
        profile = profile.name or agent_id,
        available = true,
        current = true,
        models = models,
        recent = recent,
        refreshing = false,
        error = nil,
      },
    },
    current_agent = agent_id,
    current_model = (
      session
      and type(session.desired_model) == "string"
      and session.desired_model ~= ""
      and session.desired_model
    )
      or (model_control and model_control.current)
      or nil,
    current_thinking = (
      session
      and type(session.desired_thinking) == "string"
      and session.desired_thinking ~= ""
      and session.desired_thinking
    )
      or (controls.thinking and controls.thinking.current)
      or nil,
    use_icons = ui.icons,
    icon_overrides = ui.icon_overrides,
    hint = "Cross-agent switching requires the service backend",
    on_select = function(selection)
      self:confirm(selection)
    end,
    on_refresh = function()
      self:refresh_direct()
    end,
    on_close = function()
      self:window_closed()
    end,
  }
end

function Switcher:service_view()
  local cfg = self:config() or {}
  local session = self:current_session()
  local controls = session and session.controls or nil
  local active_agent = (session and session.agent_name) or cfg.agent
  local active_model = (
    session
    and type(session.desired_model) == "string"
    and session.desired_model ~= ""
    and session.desired_model
  )
    or (controls and controls.model and controls.model.current)
    or nil
  local active_thinking = (
    session
    and type(session.desired_thinking) == "string"
    and session.desired_thinking ~= ""
    and session.desired_thinking
  )
    or (controls and controls.thinking and controls.thinking.current)
    or nil
  local limit = self:recent_limit(cfg)
  local agents = {}
  for _, id in ipairs(self.agent_ids) do
    local entry = self.entries[id]
    local err = self.errors[id]
    if err == nil and type(entry) == "table" and entry.error then
      err = entry.error
    end
    local models, base = {}, nil
    if type(entry) == "table" then
      models, base = extract_models(entry, cfg, id)
      if active_model == nil and id == active_agent and base and base.model then
        active_model = base.model.current
      end
      if active_thinking == nil and id == active_agent and base and base.thinking then
        active_thinking = base.thinking.current
      end
    end
    local profile = Agents.get(cfg.agents and cfg.agents[id], id)
    local unavailable = self.unavailable[id]
    agents[#agents + 1] = {
      id = id,
      profile = profile.name or id,
      available = unavailable == nil,
      reason = unavailable,
      current = id == active_agent,
      models = models,
      recent = RecentModels.get(id, limit),
      refreshing = self.refreshing[id] == true,
      error = err and error_text(err) or nil,
    }
  end
  local ui = type(cfg.ui) == "table" and cfg.ui or {}
  return {
    mode = "service",
    agents = agents,
    current_agent = active_agent,
    current_model = active_model,
    current_thinking = active_thinking,
    use_icons = ui.icons,
    icon_overrides = ui.icon_overrides,
    status = self.status,
    hint = nil,
    on_select = function(selection)
      self:confirm(selection)
    end,
    on_refresh = function(force)
      self:refresh_catalog(force == true)
    end,
    on_close = function()
      self:window_closed()
    end,
  }
end

function Switcher:view()
  if self.mode == "direct" then
    return self:direct_view()
  end
  return self:service_view()
end

function Switcher:refresh_view()
  if self.ui then
    self.ui:update(self:view())
  end
end

function Switcher:open_window()
  if self.ui and self.ui:is_open() then
    self:refresh_view()
    return
  end
  local handle
  if self.deps.ui then
    handle = self.deps.ui.open(self:view())
  else
    local presenter = self.deps.presenter or require("ade.app.presenter")
    handle = presenter.open_model_switcher(self:view())
  end
  self.ui = handle
  if handle then
    self:refresh_view()
  end
end

function Switcher:release()
  self.round = self.round + 1
  self.refreshing = {}
  local connection = self.connection
  self.connection = nil
  if connection and type(connection.unsubscribe) == "function" then
    pcall(ServiceModels.unsubscribe, connection, self.channel)
  end
  local hello = self.hello_connection
  self.hello_connection = nil
  if hello and type(hello.on_hello) == "function" then
    pcall(hello.on_hello, hello, self.channel, nil)
  end
end

function Switcher:window_closed()
  if self.ui == nil then
    return
  end
  self.ui = nil
  local cb = self.pick_callback
  if cb then
    vim.schedule(function()
      if self.pick_callback == cb then
        self.pick_callback = nil
      end
    end)
  end
  self:release()
end

function Switcher:close_window()
  local ui = self.ui
  self.ui = nil
  if ui then
    pcall(ui.close, ui)
  end
  self:release()
end

function Switcher:dispose()
  self.disposed = true
  self.pick_callback = nil
  self:close_window()
end

---Open the switcher only to pick a selection for a new conversation.
---@param cb fun(selection: table)
function Switcher:pick(cb)
  self.pick_callback = cb
  self:open()
end

function Switcher:open_direct(round)
  self.mode = "direct"
  self.connection = nil
  self.pending_service = false
  if round ~= self.round or self.disposed then
    return
  end
  self:open_window()
end

function Switcher:request_cached(round)
  local connection = self.connection
  if not connection then
    return
  end
  ServiceModels.cached(connection, function(ok, value)
    if round ~= self.round or not self.connection or self.disposed then
      return
    end
    if not ok then
      return
    end
    local agents = type(value) == "table" and type(value.agents) == "table" and value.agents or {}
    for agent, entry in pairs(agents) do
      if self.configured[agent] and type(entry) == "table" and not self.updated_agents[agent] then
        self.entries[agent] = entry
        if entry.error then
          self.errors[agent] = entry.error
        end
      end
    end
    self:refresh_view()
  end)
end

function Switcher:start_service(connection, round)
  self.mode = "service"
  self.connection = connection
  self.pending_service = false
  self.entries, self.errors, self.refreshing, self.updated_agents = {}, {}, {}, {}
  local cfg = self:config() or {}
  local cwd = self.deps.resolve_cwd and self.deps.resolve_cwd() or cfg.cwd or vim.fn.getcwd()
  self.agent_ids, self.params, self.unavailable =
    ServiceModels.resolve_agents(cfg, cwd, { executable = self.deps.executable })
  self.configured = {}
  for _, id in ipairs(self.agent_ids) do
    self.configured[id] = true
  end
  if type(connection.subscribe) == "function" then
    ServiceModels.subscribe(connection, self.channel, function(payload)
      if round ~= self.round or self.disposed then
        return
      end
      self:on_models_updated(payload)
    end)
  end
  self:open_window()
  self:request_cached(round)
  self:refresh_catalog(false)
end

function Switcher:open()
  if self.disposed then
    return
  end
  if self.ui and self.ui:is_open() then
    if type(self.ui.focus) == "function" then
      pcall(self.ui.focus, self.ui)
    end
    return
  end
  local cfg = self:config()
  if type(cfg) ~= "table" then
    return
  end
  self.round = self.round + 1
  local round = self.round
  self.entries, self.errors, self.refreshing, self.updated_agents = {}, {}, {}, {}
  self.agent_ids, self.params, self.unavailable, self.configured = {}, {}, {}, {}
  self.status = nil
  self.mode = nil
  self.connection = nil
  local backend = cfg.backend or "direct"
  if backend ~= "service" and backend ~= "auto" then
    self:open_direct(round)
    return
  end
  local connection = self:service_connection()
  if not connection then
    self:open_direct(round)
    return
  end
  local settled, ready = false, false
  if type(connection.ensure) == "function" then
    connection:ensure(function(ok)
      settled, ready = true, ok == true
    end)
  else
    settled, ready = true, true
  end
  if not settled then
    -- The handshake is still in flight: show the current agent's live controls
    -- meanwhile, then upgrade to the service catalog once hello lands.
    self.connection = connection
    self.pending_service = true
    self.mode = "direct"
    local function wait_hello()
      if type(connection.on_hello) ~= "function" then
        return false
      end
      self.hello_connection = connection
      connection:on_hello(self.channel, function()
        connection:on_hello(self.channel, nil)
        if self.hello_connection == connection then
          self.hello_connection = nil
        end
        vim.schedule(function()
          if self.disposed or round ~= self.round then
            return
          end
          self.pending_service = false
          if has_models_feature(connection) then
            self:start_service(connection, round)
          else
            self.mode = "direct"
            self:refresh_view()
          end
        end)
      end)
      return true
    end
    self:open_window()
    if not wait_hello() then
      self.connection = nil
      self.pending_service = false
    end
    return
  end
  if not ready or not has_models_feature(connection) then
    self:open_direct(round)
    return
  end
  self:start_service(connection, round)
end

function Switcher:on_models_updated(payload)
  if type(payload) ~= "table" or type(payload.agent) ~= "string" then
    return
  end
  local agent = payload.agent
  if not self.configured[agent] then
    return
  end
  self.refreshing[agent] = nil
  if type(payload.entry) == "table" then
    self.entries[agent] = payload.entry
    self.updated_agents[agent] = true
    self.errors[agent] = payload.entry.error or nil
  end
  if payload.error then
    self.errors[agent] = payload.error
  end
  self:refresh_view()
end

function Switcher:on_refresh_reply(ok, value)
  if not ok then
    self.status = "refresh failed: " .. error_text(value)
    self.refreshing = {}
    self:refresh_view()
    return
  end
  local results = type(value) == "table" and type(value.agents) == "table" and value.agents or {}
  for _, param in ipairs(self.params or {}) do
    local agent = param.agent
    self.refreshing[agent] = nil
    local result = results[agent]
    if type(result) == "table" then
      if result.ok then
        self.errors[agent] = nil
      elseif result.error then
        self.errors[agent] = result.error
      end
    end
  end
  self:refresh_view()
end

function Switcher:refresh_catalog(force_probe)
  if self.mode ~= "service" or not self.connection then
    if self.mode == "direct" then
      self:refresh_direct()
    end
    return
  end
  local connection = self.connection
  local round = self.round
  self.refresh_seq = self.refresh_seq + 1
  local seq = self.refresh_seq
  self.status = nil
  self.refreshing = {}
  for _, param in ipairs(self.params or {}) do
    self.refreshing[param.agent] = true
  end
  self:refresh_view()
  if #(self.params or {}) == 0 then
    return
  end
  ServiceModels.refresh(connection, self.params, function(ok, value)
    if round ~= self.round or seq ~= self.refresh_seq or not self.connection or self.disposed then
      return
    end
    self:on_refresh_reply(ok, value)
  end, { force_probe = force_probe == true })
end

function Switcher:refresh_direct()
  local session = self:current_session()
  if session and not session.controls and type(session.refresh_controls) == "function" then
    pcall(session.refresh_controls, session)
  end
  self:refresh_view()
end

function Switcher:apply_same_agent(selection)
  local S = self:state()
  local session = self:current_session()
  local options = self.deps.options and self.deps.options() or (S and S.view and S.view.options)
  if not session or not options then
    return
  end
  if not session.controls and type(session.refresh_controls) == "function" then
    pcall(session.refresh_controls, session)
  end
  local controls = session.controls
  if not controls then
    return
  end
  local client = (self.deps.client_for and self.deps.client_for(session))
    or (self.deps.client and self.deps.client())
    or (S and S.conn and S.conn.client)
    or (S and S.client)
  local generation = self.deps.generation and self.deps.generation() or 0
  if not client then
    return
  end
  local model_control = controls.model
  local model_changed = model_control
    and selection.model ~= nil
    and tostring(model_control.current) ~= tostring(selection.model)
  if model_changed then
    options:apply(model_control, selection.model, client, generation, session)
  end
  local thinking_control = controls.thinking or Controls.by_id(controls, "thinking")
  local thinking_id = selection.thinking_id
  if selection.thinking ~= nil then
    if model_changed and thinking_id then
      -- The thinking control may not exist yet in the old snapshot (for
      -- example a model variant that adds/renames `thought_level`). Queue by
      -- id; Options:drain resolves it against the refreshed session controls
      -- once the model write has completed.
      options:apply({ id = thinking_id }, selection.thinking, client, generation, session)
    elseif
      thinking_control and (model_changed or tostring(thinking_control.current) ~= tostring(selection.thinking))
    then
      options:apply(thinking_control, selection.thinking, client, generation, session)
    end
  end
end

function Switcher:confirm(selection)
  if type(selection) ~= "table" or type(selection.agent) ~= "string" then
    return
  end
  local target = {
    agent = selection.agent,
    model = selection.model,
    thinking = selection.thinking,
    thinking_id = selection.thinking_id,
  }
  local entry = self.entries[target.agent]
  if self.pick_callback then
    local cb = self.pick_callback
    self.pick_callback = nil
    self:close_window()
    pcall(cb, target)
    return
  end
  self:close_window()
  local cfg = self:config() or {}
  local session = self:current_session()
  local active_agent = (session and session.agent_name) or cfg.agent
  if target.agent ~= active_agent then
    if type(self.deps.on_switch_agent) == "function" then
      pcall(self.deps.on_switch_agent, target.agent, target, entry)
    else
      self:notify("switching agents needs the service backend or an agent switch hook", vim.log.levels.WARN)
    end
  else
    local handled = false
    if type(self.deps.on_select_thread) == "function" then
      local ok, res = pcall(self.deps.on_select_thread, target, entry)
      handled = ok and res == true
    end
    if not handled then
      self:apply_same_agent(target)
    end
  end
  if type(self.deps.on_select) == "function" then
    pcall(self.deps.on_select, target)
  end
end

return M
