-- Wave 2: Draft Threads and the :Ade new entry points.
return function(t)
  local Config = require("ade.config")
  local Agents = require("ade.agents")
  local Stores = require("ade.app.stores")
  local Runtime = require("ade.session.runtime")
  local ConnectionFlow = require("ade.app.connection_flow")
  local Threads = require("ade.app.threads")
  local Input = require("ade.ui.input")
  local drafts = require("ade.storage.drafts")

  local function config(over)
    return Config.validate(Config.merge(
      Config.defaults,
      vim.tbl_extend("force", {
        backend = "service",
        agent = "alpha",
        ui = { icons = false },
        agents = {
          alpha = { command = "alpha", args = {}, profile = "generic" },
          claude = { command = "claude", args = {}, profile = "claude" },
          codex = { command = "codex", args = {}, profile = "codex" },
        },
      }, over or {})
    ))
  end

  local function fake_connection(opts)
    opts = opts or {}
    local connection = {
      requests = {},
      listeners = {},
      features = opts.features or { threads = true, models = true },
    }
    function connection:has_feature(name)
      return self.features[name] == true
    end
    function connection:is_connected()
      return false
    end
    function connection:subscribe(channel, method, fn)
      self.listeners[method] = self.listeners[method] or {}
      self.listeners[method][channel] = fn
    end
    function connection:unsubscribe(channel, method)
      local list = self.listeners[method]
      if list then
        list[channel] = nil
      end
    end
    function connection:request(method, params, cb)
      self.requests[#self.requests + 1] = { method = method, params = params, cb = cb }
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

  local function harness(opts)
    opts = opts or {}
    local cfg = config(opts.cfg)
    local state = Stores.new()
    state.config = cfg
    state.sess.runtime =
      Runtime.new(cfg.memory, state.sess.all, cfg.ui.thoughts, Agents.get(cfg.agents[cfg.agent], cfg.agent))
    local connection = opts.connection or fake_connection()
    state.conn.phase = "ready"
    state.conn.client = opts.client or {
      is_ready = function()
        return true
      end,
    }
    state.conn.service = opts.service
      or {
        service_connection = function()
          return connection
        end,
        ensure_agent_client = function(_, _, _, cb)
          cb(true, state.conn.client)
        end,
      }
    local notifications, chrome, focus_input = {}, 0, 0
    local notified = function(message, level)
      notifications[#notifications + 1] = { message = message, level = level }
    end
    local input = opts.input
    local function activate(session)
      state.sess.current = session
      if input then
        local restored = session and drafts.get(session.cwd, session.id) or nil
        input:switch_session(session and session.id or nil, restored, session)
      end
    end
    local threads = Threads.new({
      state = function()
        return state
      end,
      config = function()
        return cfg
      end,
      notify = notified,
      resolve_cwd = function()
        return opts.cwd or "/tmp/project"
      end,
      activate = activate,
      refresh_chrome = function()
        chrome = chrome + 1
      end,
      render = function() end,
      focus_input = function()
        focus_input = focus_input + 1
      end,
      connection = function()
        return connection
      end,
    })
    state.view.threads = threads
    local flow = ConnectionFlow.new({
      state = function()
        return state
      end,
      config = function()
        return cfg
      end,
      notify = notified,
      connect = function() end,
      disconnect = function() end,
      cwd = function()
        return opts.cwd or "/tmp/project"
      end,
      open = function() end,
      hide = function() end,
      dispatch = function() end,
      setup = function() end,
    })
    state.conn.flow = flow
    t.cleanup(function()
      if threads and threads.dispose then
        threads:dispose()
      end
      if input then
        input:destroy()
      end
    end)
    return {
      state = state,
      config = cfg,
      connection = connection,
      threads = threads,
      flow = flow,
      notifications = notifications,
      chrome = function()
        return chrome
      end,
      focus_input = function()
        return focus_input
      end,
    }
  end

  t.describe("draft threads", function()
    t.it("creates instant drafts for :Ade new, :Ade new <agent> and :Ade new!", function()
      local h = harness()
      t.truthy(h.flow:new_session_target({}))
      local session = h.state.sess.current
      t.truthy(session)
      t.eq(true, session.draft_thread)
      t.eq(nil, session.thread_id)
      t.eq(0, session.thread_turn_seq)
      t.eq(0, #session.blocks)
      t.eq("alpha", session.agent_name)
      t.eq(0, #h.connection.requests, "no RPC is sent before Turn 1")

      -- Targeting another agent on the same empty draft retargets it in place.
      t.truthy(h.flow:new_session_target({ agent = "codex" }))
      t.eq(session, h.state.sess.current)
      t.eq("codex", session.agent_name)
      t.eq("codex", session.profile.name)
      t.eq(0, #h.connection.requests)

      -- Repeating :Ade new on the same 0-turn draft only focuses the composer.
      t.truthy(h.flow:new_session_target({}))
      t.eq(session, h.state.sess.current)
      t.match("Already in a new conversation", h.notifications[#h.notifications].message)
      t.eq(1, h.focus_input())
      t.eq(0, #h.connection.requests)

      -- :Ade new! opens the switcher first and starts the draft from its pick.
      local h2 = harness()
      local picked_cb
      h2.state.view.model_switcher = {
        pick = function(_, cb)
          picked_cb = cb
        end,
      }
      t.truthy(h2.threads:new_draft({ pick = true }))
      t.eq(nil, h2.state.sess.current, "no draft exists until the picker confirms")
      t.truthy(picked_cb)
      picked_cb({ agent = "claude", model = "m2", thinking = "high", thinking_id = "thinking" })
      local picked = h2.state.sess.current
      t.truthy(picked and picked.draft_thread)
      t.eq("claude", picked.agent_name)
      t.eq("m2", picked.desired_model)
      t.eq("high", picked.desired_thinking)
      t.eq(0, #h2.connection.requests)
    end)

    t.it("clears the previous agent's desired selections when :Ade new retargets a draft", function()
      local h = harness()
      t.truthy(h.flow:new_session_target({ agent = "claude", model = "m2", thinking = "high", mode = "plan" }))
      local draft = h.state.sess.current
      t.truthy(draft and draft.draft_thread)
      t.eq("claude", draft.agent_name)
      t.eq("m2", draft.desired_model)
      t.eq("high", draft.desired_thinking)
      t.eq("plan", draft.desired_mode)
      t.truthy(draft.config_options and #draft.config_options > 0)
      t.truthy(draft.controls)

      t.truthy(h.flow:new_session_target({ agent = "codex" }))
      t.eq(draft, h.state.sess.current)
      t.eq("codex", draft.agent_name)
      t.eq("codex", draft.profile.name)
      t.eq(nil, draft.desired_model)
      t.eq(nil, draft.desired_thinking)
      t.eq(nil, draft.desired_mode)
      t.eq(nil, draft.controls and draft.controls.model)
      t.eq(nil, draft.controls and draft.controls.thinking)
      t.eq(nil, draft.controls and draft.controls.mode)
      t.eq(0, #h.connection.requests)
    end)

    t.it("never cancels a running turn on the previous thread or loses composer drafts", function()
      local cfg = config()
      local input = Input.new({
        config = cfg,
        on_submit = function() end,
        on_cancel = function() end,
      })
      input.on_draft = function(key, text, attachments, owner, pastes)
        if owner then
          drafts.put(owner.cwd, owner.id, text, attachments, pastes)
        end
      end
      local h = harness({ input = input, config = cfg })
      local old = h.state.sess.runtime:create("old-1", "/tmp/project", {})
      old.agent_name = "alpha"
      old.status = "running"
      old:add_local_user("still running")
      h.state.sess.current = old
      input:switch_session(old.id, nil, old)
      input:restore("old composer draft")

      t.truthy(h.threads:new_draft({}))
      local draft = h.state.sess.current
      t.truthy(draft and draft.draft_thread)
      t.truthy(draft ~= old)
      t.eq("running", old.status, "the old thread's running turn must not be cancelled")
      t.truthy(h.state.sess.all["old-1"] == old)
      t.eq("old composer draft", drafts.get("/tmp/project", "old-1").text)
      t.eq("", input:text(), "the new draft starts with an empty composer")

      -- Switching back restores the old composer draft from Input/storage.
      h.state.sess.current = old
      input:switch_session(old.id, drafts.get("/tmp/project", old.id), old)
      t.eq("old composer draft", input:text())
    end)

    t.it("wires draft creation through controller.new_session without touching the service", function()
      local controller = require("ade.controller")
      controller.setup({
        backend = "service",
        agent = "alpha",
        ui = { icons = false },
        agents = {
          alpha = { command = "alpha", args = {}, profile = "generic" },
          codex = { command = "codex", args = {}, profile = "codex" },
        },
      }, { discard_queued = true })
      local S = controller.state()
      local connection = fake_connection()
      S.conn.service.service_connection = function()
        return connection
      end
      S.conn.phase = "ready"
      S.conn.client = {
        is_ready = function()
          return true
        end,
      }
      controller.new_session()
      local draft = S.sess.current
      t.truthy(draft)
      t.eq(true, draft.draft_thread)
      t.eq(nil, draft.thread_id)
      t.eq("alpha", draft.agent_name)
      t.eq(0, #connection.requests)
      controller.new_session({ agent = "codex" })
      t.eq("codex", S.sess.current.agent_name)
      t.eq(0, #connection.requests)
    end)

    t.it("routes :Ade new through plugin commands and completes configured agents", function()
      vim.cmd("runtime plugin/ade.lua")
      local ade = require("ade")
      local original = ade.new_session
      local calls = {}
      ade.new_session = function(opts)
        calls[#calls + 1] = opts or {}
      end
      t.cleanup(function()
        ade.new_session = original
      end)
      vim.cmd("Ade new")
      t.eq({}, calls[1])
      vim.cmd("Ade new codex")
      t.eq({ agent = "codex" }, calls[2])
      vim.cmd("Ade new!")
      t.eq({ pick = true }, calls[3])
      vim.cmd("Ade new! claude")
      t.eq({ agent = "claude", pick = true }, calls[4])
      local completions = vim.fn.getcompletion("Ade new ", "cmdline")
      t.truthy(vim.tbl_contains(completions, "codex"))
      t.truthy(vim.tbl_contains(completions, "opencode"))
    end)
  end)
end
