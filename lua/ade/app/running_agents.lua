-- Running Agents live dashboard (`:Ade agents`).
--
-- Service mode lists instances with `agent.list` on the shared service
-- connection and subscribes to `agent.exited` / `thread.updated` while open so
-- the table stays live. Direct mode shows the panel's local direct agent when it
-- is running, or the empty state.
local Agents = require("ade.agents")
local transport = require("ade.service.transport")

local M = {}

local channel_seq = 0

local function describe_error(value)
  local ok, description = pcall(transport.describe, value)
  if ok and type(description) == "string" and description ~= "" then
    return description
  end
  if type(value) == "table" then
    return tostring(value.message or value.code or "the service did not answer")
  end
  return tostring(value or "the service did not answer")
end

local function format_uptime(started_at, now)
  if type(started_at) ~= "number" then
    return ""
  end
  local seconds = math.max(0, (now or os.time()) - math.floor(started_at / 1000))
  if seconds >= 3600 then
    return string.format("%dh%02dm", math.floor(seconds / 3600), math.floor(seconds % 3600 / 60))
  elseif seconds >= 60 then
    return string.format("%dm%02ds", math.floor(seconds / 60), seconds % 60)
  end
  return string.format("%ds", seconds)
end

local function instance_status(instance, turns, pending)
  if instance.stopping == true then
    return "stopping"
  elseif pending > 0 then
    return "waiting"
  elseif turns > 0 then
    return "running"
  end
  return "idle"
end

local RunningAgents = {}
RunningAgents.__index = RunningAgents

---@param deps table
---@return table
function M.new(deps)
  channel_seq = channel_seq + 1
  return setmetatable({
    deps = deps,
    channel = string.format("running-agents-%d-%d", vim.uv.os_getpid(), channel_seq),
    ui = nil,
    connection = nil,
    mode = nil,
    rows = {},
    raw = {},
    loading = false,
    error = nil,
    busy = false,
    round = 0,
    seq = 0,
    list_inflight = false,
    refresh_pending = false,
    subscribed = false,
    disposed = false,
  }, RunningAgents)
end

function RunningAgents:state()
  return self.deps.state()
end

function RunningAgents:config()
  return self.deps.config()
end

function RunningAgents:notify(message, level)
  local target = self.deps.notify
  if type(target) == "function" then
    target(message, level)
  else
    vim.notify("ade.nvim: " .. tostring(message), level or vim.log.levels.INFO)
  end
end

function RunningAgents:service_connection()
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

function RunningAgents:derive_row(instance)
  local cfg = self:config() or {}
  local agent = type(instance.agent) == "string" and instance.agent or "?"
  local profile = Agents.get(cfg.agents and cfg.agents[agent], agent)
  local turns = tonumber(instance.turns_running) or 0
  local pending = tonumber(instance.pending_requests) or 0
  local stopping = instance.stopping == true
  local threads = type(instance.threads) == "table" and instance.threads or nil
  local sessions = tonumber(instance.sessions)
  local now = self.deps.now and self.deps.now() or os.time()
  return {
    instance = instance.instance,
    agent = agent,
    command = instance.command,
    cwd = instance.cwd or "",
    pid = instance.pid or 0,
    started_at = instance.started_at,
    attached = tonumber(instance.attached) or 0,
    turns_running = turns,
    pending_requests = pending,
    sessions = sessions,
    threads = threads,
    threads_count = threads and #threads or nil,
    team = type(instance.team) == "string" and instance.team ~= "" and instance.team or nil,
    stopping = stopping,
    status = instance_status(instance, turns, pending),
    uptime = format_uptime(instance.started_at, now),
    profile = profile.name or agent,
    direct = false,
    raw = instance,
  }
end

function RunningAgents:rebuild_rows()
  local rows = {}
  for _, instance in ipairs(self.raw or {}) do
    if type(instance) == "table" then
      rows[#rows + 1] = self:derive_row(instance)
    end
  end
  table.sort(rows, function(a, b)
    local aa, ba = tostring(a.agent), tostring(b.agent)
    if aa ~= ba then
      return aa < ba
    end
    return tostring(a.instance) < tostring(b.instance)
  end)
  self.rows = rows
end

function RunningAgents:direct_rows()
  local S = self:state()
  if type(S) ~= "table" or not S.conn or S.conn.phase ~= "ready" then
    return {}
  end
  local client = S.conn.client
  if not client then
    return {}
  end
  if type(client.is_ready) == "function" and not client:is_ready() then
    return {}
  end
  local cfg = self:config() or {}
  local session = (S.sess and S.sess.current) or S.session or nil
  local turns = (session and session.status and session.status ~= "idle") and 1 or 0
  local cwd = client.cwd
  if type(cwd) ~= "string" or cwd == "" then
    cwd = self.deps.resolve_cwd and self.deps.resolve_cwd() or cfg.cwd or vim.fn.getcwd()
  end
  local proc = client.proc
  local pid = proc and (proc.pid or (proc.stats and proc.stats.pid)) or 0
  local started_at = proc and proc.started_at or nil
  local agent = cfg.agent or "agent"
  local profile = Agents.get(cfg.agents and cfg.agents[agent], agent)
  local now = self.deps.now and self.deps.now() or os.time()
  local sessions = S.sess and S.sess.all and vim.tbl_count(S.sess.all) or 0
  return {
    {
      instance = proc and proc.instance or "local",
      agent = agent,
      cwd = cwd,
      pid = pid or 0,
      started_at = started_at,
      attached = 1,
      turns_running = turns,
      pending_requests = 0,
      sessions = sessions,
      threads = nil,
      threads_count = nil,
      team = nil,
      stopping = false,
      status = turns > 0 and "running" or "idle",
      uptime = format_uptime(started_at, now),
      profile = profile.name or agent,
      direct = true,
    },
  }
end

function RunningAgents:view()
  local cfg = self:config() or {}
  local ui = type(cfg.ui) == "table" and cfg.ui or {}
  return {
    rows = self.rows,
    loading = self.loading,
    error = self.error,
    mode = self.mode,
    use_icons = ui.icons,
    icon_overrides = ui.icon_overrides,
    on_focus = function(row)
      self:focus_row(row)
    end,
    on_new = function(row)
      self:new_chat(row)
    end,
    on_stop = function(row, force)
      self:stop_row(row, force)
    end,
    on_refresh = function()
      self:refresh()
    end,
    on_installer = function()
      self:open_installer()
    end,
    on_close = function()
      self:window_closed()
    end,
  }
end

function RunningAgents:refresh_view()
  if self.ui then
    self.ui:update(self:view())
  end
end

function RunningAgents:open_window()
  local handle
  if self.deps.ui then
    handle = self.deps.ui.open(self:view())
  else
    local presenter = self.deps.presenter or require("ade.app.presenter")
    handle = presenter.open_running_agents(self:view())
  end
  self.ui = handle
  if handle then
    self:refresh_view()
  end
end

function RunningAgents:subscribe(connection, round)
  if self.subscribed or type(connection.subscribe) ~= "function" then
    return
  end
  self.subscribed = true
  connection:subscribe(self.channel, "agent.exited", function(payload)
    if round ~= self.round or self.disposed then
      return
    end
    self:on_agent_exited(payload)
  end)
  connection:subscribe(self.channel, "thread.updated", function(payload)
    if round ~= self.round or self.disposed then
      return
    end
    self:on_thread_updated(payload)
  end)
end

function RunningAgents:unsubscribe()
  if not self.subscribed then
    return
  end
  self.subscribed = false
  local connection = self.connection
  if connection and type(connection.unsubscribe) == "function" then
    pcall(connection.unsubscribe, connection, self.channel, "agent.exited")
    pcall(connection.unsubscribe, connection, self.channel, "thread.updated")
  end
end

function RunningAgents:release()
  self.round = self.round + 1
  self.loading = false
  self.list_inflight = false
  self.refresh_pending = false
  self:unsubscribe()
  self.connection = nil
end

function RunningAgents:window_closed()
  if self.ui == nil then
    return
  end
  self.ui = nil
  self:release()
end

function RunningAgents:close_window()
  local ui = self.ui
  self.ui = nil
  if ui then
    pcall(ui.close, ui)
  end
  self:release()
end

function RunningAgents:dispose()
  self.disposed = true
  self:close_window()
end

function RunningAgents:open()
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
  self.rows, self.raw = {}, {}
  self.loading, self.error, self.busy = false, nil, false
  self.list_inflight, self.refresh_pending = false, false
  local backend = cfg.backend or "direct"
  if backend == "direct" then
    self.mode = "direct"
    self.connection = nil
    self.rows = self:direct_rows()
    self:open_window()
    return
  end
  local connection = self:service_connection()
  if not connection then
    if backend == "auto" then
      self.mode = "direct"
      self.connection = nil
      self.rows = self:direct_rows()
      self:open_window()
      return
    end
    self.mode = "service"
    self.connection = nil
    self.error = "the service connection is unavailable"
    self:open_window()
    return
  end
  self.mode = "service"
  self.connection = connection
  self:subscribe(connection, self.round)
  self.loading = true
  self:open_window()
  self:refresh()
end

function RunningAgents:refresh()
  if self.mode == "direct" then
    self.rows = self:direct_rows()
    self:refresh_view()
    return
  end
  local connection = self.connection
  if not connection then
    return
  end
  if self.list_inflight then
    self.refresh_pending = true
    return
  end
  local round = self.round
  self.seq = self.seq + 1
  local seq = self.seq
  self.list_inflight = true
  self.loading = true
  self:refresh_view()
  connection:request("agent.list", {}, function(ok, value)
    if self.disposed or round ~= self.round or seq ~= self.seq or not self.connection then
      return
    end
    self.list_inflight = false
    self.loading = false
    if not ok then
      self.error = "unable to list agents: " .. describe_error(value)
      self:refresh_view()
    else
      local instances = type(value) == "table" and value.instances or nil
      if type(instances) ~= "table" then
        self.error = "unable to list agents: the service returned no instance list"
        self:refresh_view()
      else
        self.error = nil
        self.raw = instances
        self:rebuild_rows()
        self:refresh_view()
      end
    end
    if self.refresh_pending and self.ui and not self.disposed then
      self.refresh_pending = false
      self:refresh()
    end
  end)
end

function RunningAgents:on_agent_exited(payload)
  local id = type(payload) == "table" and payload.instance or nil
  if not id then
    return
  end
  local kept = {}
  for _, instance in ipairs(self.raw or {}) do
    if not (type(instance) == "table" and instance.instance == id) then
      kept[#kept + 1] = instance
    end
  end
  self.raw = kept
  self:rebuild_rows()
  self:refresh_view()
end

function RunningAgents:on_thread_updated()
  self:refresh()
end

function RunningAgents:set_busy(value)
  self.busy = value == true
  if self.ui and type(self.ui.set_busy) == "function" then
    pcall(self.ui.set_busy, self.ui, self.busy)
  end
end

function RunningAgents:confirm(details, cb)
  local answered = false
  local function answer(value)
    if answered then
      return
    end
    answered = true
    cb(value == true)
  end
  if type(self.deps.confirm) == "function" then
    local ok, result = pcall(self.deps.confirm, details, answer)
    if not ok then
      answer(false)
    elseif result ~= nil then
      answer(result)
    end
    return
  end
  local presenter = self.deps.presenter or require("ade.app.presenter")
  local label = details.force and "Force stop" or "Stop agent"
  local ok = pcall(presenter.select, {
    title = details.title,
    items = {
      { label = "Keep running", value = false },
      { label = label, value = true },
    },
    filter = false,
    on_choice = function(choice)
      answer(choice == true)
    end,
    on_cancel = function()
      answer(false)
    end,
  })
  if not ok then
    answer(false)
  end
end

function RunningAgents:stop_now(row, force)
  if row.direct then
    if type(self.deps.stop_local) == "function" then
      pcall(self.deps.stop_local, row, force == true)
      if self.ui then
        self:refresh()
      end
    else
      self:notify("stopping a direct agent needs the panel connection", vim.log.levels.WARN)
    end
    return
  end
  local connection = self.connection
  if not connection then
    self:notify("the service connection is unavailable", vim.log.levels.WARN)
    return
  end
  local params = { instance = row.instance }
  if force then
    params.force = true
  end
  local round = self.round
  connection:request("agent.stop", params, function(ok, value)
    if self.disposed or round ~= self.round then
      return
    end
    if ok then
      self:notify(string.format("%s agent %s", force and "force-stopped" or "stopping", tostring(row.agent)))
      if self.ui then
        self:refresh()
      end
    else
      self:notify("unable to stop " .. tostring(row.agent) .. ": " .. describe_error(value), vim.log.levels.WARN)
    end
  end)
end

function RunningAgents:stop_row(row, force)
  if type(row) ~= "table" then
    return
  end
  local busy = row.turns_running > 0 or row.pending_requests > 0 or row.attached > 1
  local needs_confirm = force == true or busy
  local function run()
    self:stop_now(row, force == true)
  end
  if not needs_confirm then
    run()
    return
  end
  local action = force and "Force stop" or "Stop"
  local lines = {
    string.format("%s agent %s?", action, tostring(row.agent)),
    string.format(
      "pid %s · %s · turns %d · pending %d · attached %d",
      tostring(row.pid or "?"),
      tostring(row.cwd or ""),
      row.turns_running or 0,
      row.pending_requests or 0,
      row.attached or 0
    ),
  }
  if force then
    lines[#lines + 1] = "Force stop kills the process immediately."
  end
  self:set_busy(true)
  self:confirm(
    { action = force and "force_stop" or "stop", force = force == true, row = row, title = table.concat(lines, "\n") },
    function(accepted)
      if self.disposed then
        return
      end
      self:set_busy(false)
      if accepted then
        run()
      else
        self:refresh_view()
      end
    end
  )
end

function RunningAgents:focus_row(row)
  if type(row) ~= "table" then
    return
  end
  self:close_window()
  if type(row.threads) == "table" and row.threads[1] and type(self.deps.open_thread) == "function" then
    pcall(self.deps.open_thread, row.threads[1], row)
    return
  end
  if type(self.deps.focus) == "function" then
    pcall(self.deps.focus, row)
  end
end

function RunningAgents:new_chat(row)
  local cfg = self:config() or {}
  local agent = type(row) == "table" and row.agent or cfg.agent
  local cwd = type(row) == "table" and row.cwd or nil
  if type(cwd) ~= "string" or cwd == "" then
    cwd = self.deps.resolve_cwd and self.deps.resolve_cwd() or cfg.cwd or vim.fn.getcwd()
  end
  self:close_window()
  if type(self.deps.new_session) == "function" then
    pcall(self.deps.new_session, { agent = agent, cwd = cwd })
  end
end

function RunningAgents:open_installer()
  self:close_window()
  if type(self.deps.open_installer) == "function" then
    pcall(self.deps.open_installer)
  end
end

return M
