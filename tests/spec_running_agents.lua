-- Wave 1: Running Agents live dashboard (`:Ade agents`) and command
-- reorganization (`:Ade agent` removed, `:Ade agents install` for packages).
return function(t)
  local RunningAgents = require("ade.app.running_agents")

  local NOW = 1000000

  local function fake_connection(opts)
    opts = opts or {}
    local connection = {
      requests = {},
      listeners = {},
      subscribed = {},
    }
    function connection:subscribe(channel, method, fn)
      self.listeners[method] = self.listeners[method] or {}
      self.listeners[method][channel] = fn
      self.subscribed[method] = true
    end
    function connection:unsubscribe(channel, method)
      local list = self.listeners[method]
      if list then
        list[channel] = nil
      end
      self.subscribed[method] = false
    end
    function connection:request(method, params, cb)
      self.requests[#self.requests + 1] = { method = method, params = params, cb = cb }
    end
    function connection:reply(method, ok, value)
      for index = #self.requests, 1, -1 do
        local request = self.requests[index]
        if request.method == method and not request.replied then
          request.replied = true
          request.cb(ok, value)
          return true
        end
      end
      return false
    end
    function connection:emit(method, payload)
      for _, fn in pairs(self.listeners[method] or {}) do
        fn(payload)
      end
    end
    function connection:requests_of(method)
      local out = {}
      for _, request in ipairs(self.requests) do
        if request.method == method then
          out[#out + 1] = request
        end
      end
      return out
    end
    return connection
  end

  local function instances()
    return {
      {
        instance = "i-running",
        agent = "alpha",
        cwd = "/tmp/project/alpha-very-long-directory-name",
        pid = 111,
        started_at = (NOW - 45) * 1000,
        attached = 1,
        turns_running = 1,
        pending_requests = 0,
        sessions = 3,
        threads = { "th1", "th2" },
        team = nil,
        stopping = false,
      },
      {
        instance = "i-waiting",
        agent = "claude",
        cwd = "/tmp/project/claude",
        pid = 222,
        started_at = (NOW - 125) * 1000,
        attached = 2,
        turns_running = 1,
        pending_requests = 1,
        sessions = 4,
        stopping = false,
      },
      {
        instance = "i-idle",
        agent = "codex",
        cwd = "/tmp/project/codex",
        pid = 333,
        started_at = (NOW - 3725) * 1000,
        attached = 1,
        turns_running = 0,
        pending_requests = 0,
        sessions = 0,
        threads = { "th9" },
        team = "t7",
        stopping = false,
      },
      {
        instance = "i-stopping",
        agent = "pi",
        cwd = "/tmp/project/pi",
        pid = 444,
        started_at = (NOW - 10) * 1000,
        attached = 1,
        turns_running = 0,
        pending_requests = 0,
        sessions = 1,
        stopping = true,
      },
    }
  end

  local function make_app(opts)
    opts = opts or {}
    local connection = opts.connection or fake_connection()
    local cfg = vim.tbl_deep_extend("force", {
      agent = "alpha",
      backend = "service",
      ui = { icons = true },
      agents = {
        alpha = { command = "alpha", args = {}, profile = "generic" },
        claude = { command = "claude", args = {}, profile = "claude" },
        codex = { command = "codex", args = {}, profile = "codex" },
        pi = { command = "pi", args = {}, profile = "pi" },
      },
    }, opts.cfg or {})
    local client = opts.client
    local state = opts.state
      or {
        config = cfg,
        conn = {
          phase = opts.phase or "ready",
          client = client,
          service = {
            service_connection = function()
              return connection
            end,
          },
        },
        sess = { current = opts.session, all = {} },
      }
    local calls = {
      notifications = {},
      confirms = {},
      focus = {},
      new_sessions = {},
      installers = 0,
      stop_local = {},
    }
    local app = RunningAgents.new({
      state = function()
        return state
      end,
      config = function()
        return cfg
      end,
      notify = function(message, level)
        calls.notifications[#calls.notifications + 1] = { message = message, level = level }
      end,
      resolve_cwd = function()
        return "/tmp/project"
      end,
      now = function()
        return NOW
      end,
      connection = opts.connection_override,
      confirm = opts.confirm or function(details, cb)
        calls.confirms[#calls.confirms + 1] = { details = details, cb = cb }
      end,
      focus = function(row)
        calls.focus[#calls.focus + 1] = row
      end,
      new_session = function(new_opts)
        calls.new_sessions[#calls.new_sessions + 1] = new_opts
      end,
      open_installer = function()
        calls.installers = calls.installers + 1
      end,
      stop_local = function(row, force)
        calls.stop_local[#calls.stop_local + 1] = { row = row, force = force }
      end,
    })
    t.cleanup(function()
      if app.ui then
        pcall(app.ui.close, app.ui)
      end
    end)
    return app, {
      connection = connection,
      calls = calls,
      state = state,
      cfg = cfg,
    }
  end

  local function load_instances(h, list)
    h.connection:reply("agent.list", true, { instances = list or instances() })
  end

  local function line_with(handle, needle)
    for _, line in ipairs(handle:lines()) do
      if line:find(needle, 1, true) then
        return line
      end
    end
    return nil
  end

  t.describe("running agents dashboard", function()
    t.it("renders live instances with status, agent, cwd, pid, turns, threads/team and uptime", function()
      local app, h = make_app()
      app:open()
      local ui = app.ui
      t.truthy(ui and ui:is_open())
      t.match("Loading", table.concat(ui:lines(), "\n"))
      t.truthy(h.connection.subscribed["agent.exited"])
      t.truthy(h.connection.subscribed["thread.updated"])
      load_instances(h)
      local rows = app:view().rows
      t.eq(4, #rows)
      local by_id = {}
      for _, row in ipairs(rows) do
        by_id[row.instance] = row
      end
      t.eq("running", by_id["i-running"].status)
      t.eq("waiting", by_id["i-waiting"].status)
      t.eq("idle", by_id["i-idle"].status)
      t.eq("stopping", by_id["i-stopping"].status)
      t.eq(2, by_id["i-running"].threads_count)

      local running_line = line_with(ui, "alpha")
      t.truthy(running_line)
      t.match("running", running_line)
      t.match("111", running_line)
      t.match("threads 2", running_line)
      t.match("45s", running_line)
      local waiting_line = line_with(ui, "claude")
      t.truthy(waiting_line)
      t.match("waiting", waiting_line)
      t.match("sessions 4", waiting_line)
      local idle_line = line_with(ui, "codex")
      t.truthy(idle_line)
      t.match("idle", idle_line)
      t.match("threads 1 team t7", idle_line)
      t.match("1h02m", idle_line)
      local stopping_line = line_with(ui, "pi")
      t.truthy(stopping_line)
      t.match("stopping", stopping_line)
      t.match("444", stopping_line)
    end)

    t.it("updates live on agent.exited and refreshes on thread.updated", function()
      local app, h = make_app()
      app:open()
      local ui = app.ui
      load_instances(h)
      t.eq(1, #h.connection:requests_of("agent.list"))

      h.connection:emit("agent.exited", { instance = "i-running" })
      t.eq(3, #app:view().rows)
      t.falsy(line_with(ui, "i-running") or line_with(ui, "alpha"), "the exited instance must disappear live")
      t.eq(1, #h.connection:requests_of("agent.list"))

      h.connection:emit("thread.updated", { thread = { thread_id = "th1" } })
      t.eq(2, #h.connection:requests_of("agent.list"))
      local updated = instances()
      updated[1].instance = "i-new"
      updated[1].agent = "alpha"
      updated[1].turns_running = 0
      h.connection:reply("agent.list", true, { instances = updated })
      t.truthy(line_with(ui, "i-new") or line_with(ui, "alpha"))
      t.match("idle", line_with(ui, "alpha"))
    end)

    t.it("asks before stopping a busy agent and cancels cleanly", function()
      local app, h = make_app()
      app:open()
      local ui = app.ui
      load_instances(h)

      ui:press("x")
      t.eq(1, #h.calls.confirms)
      t.eq("stop", h.calls.confirms[1].details.action)
      t.eq(false, h.calls.confirms[1].details.force)
      t.eq(false, h.calls.confirms[1].details.row.stopping)
      t.eq(0, #h.connection:requests_of("agent.stop"))

      h.calls.confirms[1].cb(false)
      t.eq(0, #h.connection:requests_of("agent.stop"))

      ui:press("x")
      t.eq(2, #h.calls.confirms)
      h.calls.confirms[2].cb(true)
      local stops = h.connection:requests_of("agent.stop")
      t.eq(1, #stops)
      t.eq("i-running", stops[1].params.instance)
      t.eq(nil, stops[1].params.force)
      h.connection:reply("agent.stop", true, { exited = true })
    end)

    t.it("always confirms force stop and sends force = true", function()
      local app, h = make_app()
      app:open()
      local ui = app.ui
      load_instances(h)
      -- Move from the busy alpha row to the idle codex row: X must still confirm.
      ui:press("j")
      ui:press("j")
      t.eq("i-idle", ui:current_row().instance)
      ui:press("X")
      t.eq(1, #h.calls.confirms)
      t.eq("force_stop", h.calls.confirms[1].details.action)
      t.eq(true, h.calls.confirms[1].details.force)
      t.eq(0, #h.connection:requests_of("agent.stop"))
      h.calls.confirms[1].cb(true)
      local stops = h.connection:requests_of("agent.stop")
      t.eq(1, #stops)
      t.eq("i-idle", stops[1].params.instance)
      t.eq(true, stops[1].params.force)
    end)

    t.it("opens the package installer with I and starts a new chat with n", function()
      local app, h = make_app()
      app:open()
      local ui = app.ui
      load_instances(h)
      ui:press("I")
      t.eq(1, h.calls.installers)
      t.falsy(ui:is_open())
      t.falsy(h.connection.subscribed["agent.exited"])

      local app2, h2 = make_app()
      app2:open()
      load_instances(h2)
      app2.ui:press("n")
      t.eq(1, #h2.calls.new_sessions)
      t.eq({ agent = "alpha", cwd = "/tmp/project/alpha-very-long-directory-name" }, h2.calls.new_sessions[1])
      t.falsy(app2.ui and app2.ui:is_open())
    end)

    t.it("starts a new chat with n even when the list is empty", function()
      local app, h = make_app()
      app:open()
      h.connection:reply("agent.list", true, { instances = {} })
      t.eq(0, #app:view().rows)
      app.ui:press("n")
      t.eq(1, #h.calls.new_sessions)
      t.eq({ agent = "alpha", cwd = "/tmp/project" }, h.calls.new_sessions[1])
      t.falsy(app.ui and app.ui:is_open())
    end)

    t.it("coalesces thread.updated bursts into one trailing agent.list refresh", function()
      local app, h = make_app()
      app:open()
      load_instances(h)
      t.eq(1, #h.connection:requests_of("agent.list"))
      h.connection:emit("thread.updated", { thread = { thread_id = "th1" } })
      h.connection:emit("thread.updated", { thread = { thread_id = "th2" } })
      h.connection:emit("thread.updated", { thread = { thread_id = "th3" } })
      t.eq(2, #h.connection:requests_of("agent.list"), "a burst must not overlap agent.list RPCs")
      local updated = instances()
      updated[1].turns_running = 0
      h.connection:reply("agent.list", true, { instances = updated })
      t.eq(3, #h.connection:requests_of("agent.list"), "one trailing refresh runs after the reply")
      h.connection:reply("agent.list", true, { instances = updated })
      local alpha
      for _, row in ipairs(app:view().rows) do
        if row.instance == "i-running" then
          alpha = row
        end
      end
      t.truthy(alpha)
      t.eq(0, alpha.turns_running)
    end)

    t.it("falls back to the direct snapshot in auto mode when the service is unavailable", function()
      local client = {
        cwd = "/tmp/project",
        is_ready = function()
          return true
        end,
        proc = { pid = 888, instance = "inst-auto" },
      }
      local state = {
        config = nil,
        conn = {
          phase = "ready",
          client = client,
          service = {
            service_connection = function()
              return nil
            end,
          },
        },
        sess = { current = nil, all = {} },
      }
      local app, h = make_app({
        cfg = { backend = "auto" },
        client = client,
        state = state,
        connection = nil,
      })
      state.config = h.cfg
      app:open()
      t.eq("direct", app.mode)
      t.eq(1, #app:view().rows)
      t.match("888", table.concat(app.ui:lines(), "\n"))
      t.eq(0, #h.connection.requests)
    end)

    t.it("sanitizes newlines in errors, cwd, agent and team strings", function()
      local UI = require("ade.ui.running_agents")
      local view = {
        mode = "service",
        loading = true,
        error = "first\nerror\r\nline",
        use_icons = false,
        icon_overrides = {},
        rows = {
          {
            instance = "i1",
            agent = "agent\nname",
            profile = "generic",
            cwd = "/tmp/project/\nleaf",
            pid = 42,
            status = "running",
            turns_running = 1,
            pending_requests = 0,
            sessions = 1,
            team = "team\nseven",
            uptime = "12s\n",
          },
        },
      }
      local ok, handle = pcall(UI.open, view)
      t.truthy(ok, tostring(handle))
      for _, line in ipairs(handle:lines()) do
        t.falsy(line:find("[\r\n]"), "rendered line contains a newline")
      end
      handle:close()

      local app, h = make_app()
      app:open()
      local result = pcall(function()
        h.connection:reply("agent.list", false, { code = -32000, message = "boom\nsecond line" })
      end)
      t.truthy(result)
      for _, line in ipairs(app.ui:lines()) do
        t.falsy(line:find("[\r\n]"), "error rendered a newline")
      end
    end)

    t.it("focuses the selected row with <CR>", function()
      local app, h = make_app()
      app:open()
      load_instances(h)
      app.ui:press("<CR>")
      t.eq(1, #h.calls.focus)
      t.eq("i-running", h.calls.focus[1].instance)
      t.falsy(app.ui and app.ui:is_open())
    end)

    t.it("lists the local direct agent in direct mode or shows the empty state", function()
      local client = {
        cwd = "/tmp/project",
        is_ready = function()
          return true
        end,
        proc = { pid = 777, instance = "inst-direct" },
      }
      local app, h = make_app({
        cfg = { backend = "direct" },
        client = client,
        session = { status = "idle" },
        connection = nil,
      })
      app:open()
      t.eq("direct", app.mode)
      t.eq(1, #app:view().rows)
      local line = line_with(app.ui, "alpha")
      t.truthy(line)
      t.match("777", line)
      t.match("idle", line)
      t.eq(0, #h.connection.requests)

      local app2 = make_app({
        cfg = { backend = "direct" },
        client = nil,
        session = nil,
        connection = nil,
      })
      app2:open()
      t.eq(0, #app2:view().rows)
      t.match("No running agents", table.concat(app2.ui:lines(), "\n"))
    end)
  end)

  t.describe("command reorganization", function()
    t.it("routes :Ade agent / :Ade agent install and preserves legacy plural aliases", function()
      t.eq("function", type(require("ade").running_agents))
      vim.cmd("runtime plugin/ade.lua")
      local ade = require("ade")
      local originals = {
        pick_agent = ade.pick_agent,
        running_agents = ade.running_agents,
        manage_agents = ade.manage_agents,
      }
      local calls = { pick = 0, running = 0, install = 0 }
      ade.pick_agent = function()
        calls.pick = calls.pick + 1
      end
      ade.running_agents = function()
        calls.running = calls.running + 1
      end
      ade.manage_agents = function()
        calls.install = calls.install + 1
      end
      local original_notify = vim.notify
      local notices = {}
      vim.notify = function(message, level)
        notices[#notices + 1] = { message = tostring(message), level = level }
      end
      t.cleanup(function()
        ade.pick_agent = originals.pick_agent
        ade.running_agents = originals.running_agents
        ade.manage_agents = originals.manage_agents
        vim.notify = original_notify
      end)

      vim.cmd("Ade agent")
      t.eq(0, calls.pick)
      t.eq(1, calls.running)
      t.eq(0, calls.install)
      t.eq(0, #notices)

      vim.cmd("Ade agent install")
      t.eq(1, calls.install)
      t.eq(1, calls.running)

      -- Legacy plural aliases keep working silently.
      vim.cmd("Ade agents")
      t.eq(2, calls.running)
      vim.cmd("Ade agents install")
      t.eq(2, calls.install)

      local subs = vim.fn.getcompletion("Ade ", "cmdline")
      t.truthy(vim.tbl_contains(subs, "agent"), "canonical :Ade agent must be completed")
      t.falsy(vim.tbl_contains(subs, "agents"), "plural alias :Ade agents must not clutter completion")
      local agent_subs = vim.fn.getcompletion("Ade agent ", "cmdline")
      t.truthy(vim.tbl_contains(agent_subs, "install"))
      t.truthy(vim.tbl_contains(agent_subs, "list"))
    end)
  end)
end
