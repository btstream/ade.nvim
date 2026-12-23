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
      local before_repeat = h.focus_input()
      t.truthy(before_repeat >= 1, "creating a draft must focus the composer")
      t.truthy(h.flow:new_session_target({}))
      t.eq(session, h.state.sess.current)
      t.match("Already in a new conversation", h.notifications[#h.notifications].message)
      t.eq(before_repeat + 1, h.focus_input())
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

    t.it("never leaks boolean false into draft controls when inheriting from a native session", function()
      local h = harness()
      local native = h.state.sess.runtime:create("ses_native_1", "/tmp/project", {})
      -- Native sessions may have `agent_name = nil` while running `cfg.agent`.
      native:configure({
        configOptions = {
          {
            id = "model",
            name = "Model",
            category = "model",
            type = "select",
            currentValue = "m1",
            options = { { value = "m1", name = "Model 1" } },
          },
          {
            id = "thinking",
            name = "Thinking",
            category = "thought_level",
            type = "select",
            currentValue = "high",
            options = { { value = "high", name = "High" } },
          },
          {
            id = "mode",
            name = "Mode",
            category = "mode",
            type = "select",
            currentValue = "build",
            options = { { value = "build", name = "Build" } },
          },
        },
      })
      h.state.sess.current = native

      -- Same agent (:Ade new) inherits string controls cleanly.
      t.truthy(h.threads:new_draft({}))
      local draft_same = h.state.sess.current
      t.truthy(draft_same and draft_same.draft_thread)
      t.eq("m1", draft_same.desired_model)
      t.eq("high", draft_same.desired_thinking)
      t.eq("build", draft_same.desired_mode)

      -- Switching to another agent (:Ade new codex) leaves controls nil, never false.
      h.state.sess.current = native
      t.truthy(h.threads:new_draft({ agent = "codex" }))
      local draft_other = h.state.sess.current
      t.truthy(draft_other and draft_other.draft_thread)
      t.eq(nil, draft_other.desired_model)
      t.eq(nil, draft_other.desired_thinking)
      t.eq(nil, draft_other.desired_mode)
      t.eq(0, #(draft_other.config_options or {}))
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

    t.it("lets same-agent model switcher and options update a Draft Thread without bogus RPCs", function()
      local controller = require("ade.controller")
      controller.setup({
        backend = "service",
        agent = "draft_alpha",
        ui = { icons = false },
        agents = {
          draft_alpha = { command = "alpha", args = {}, profile = "generic" },
          codex = { command = "codex", args = {}, profile = "codex" },
        },
      }, { discard_queued = true })
      local S = controller.state()
      local connection = fake_connection()
      S.conn.service.service_connection = function()
        return connection
      end
      local set_calls = {}
      local fake_client = {
        generation = 1,
        agent_id = "draft_alpha",
        cwd = vim.fn.getcwd(),
        is_ready = function()
          return true
        end,
        set_config_option = function(_, sid, id, value)
          set_calls[#set_calls + 1] = { method = "set_config_option", sid = sid, id = id, value = value }
          return true, {}
        end,
        set_mode = function(_, sid, value)
          set_calls[#set_calls + 1] = { method = "set_mode", sid = sid, value = value }
          return true, {}
        end,
      }
      S.conn.phase = "ready"
      S.conn.client = fake_client

      -- Seed a native session with full controls, then start a same-agent draft.
      local native = S.sess.runtime:create("ses_live_1", vim.fn.getcwd(), {})
      native:configure({
        configOptions = {
          {
            id = "model",
            name = "Model",
            category = "model",
            type = "select",
            currentValue = "m1",
            options = {
              { value = "m1", name = "Model 1" },
              { value = "m2", name = "Model 2" },
            },
          },
          {
            id = "thinking",
            name = "Thinking",
            category = "thought_level",
            type = "select",
            currentValue = "low",
            options = {
              { value = "low", name = "Low" },
              { value = "high", name = "High" },
            },
          },
          {
            id = "mode",
            name = "Mode",
            category = "mode",
            type = "select",
            currentValue = "build",
            options = {
              { value = "build", name = "Build" },
              { value = "plan", name = "Plan" },
            },
          },
        },
      })
      S.sess.current = native

      controller.new_session()
      local draft = S.sess.current
      t.truthy(draft and draft.draft_thread)
      t.eq("draft_alpha", draft.agent_name)
      t.eq("m1", draft.desired_model)
      t.eq(2, #(draft.controls.model.options or {}), "same-agent draft inherits full model options")
      t.eq(2, #(draft.controls.mode.options or {}), "same-agent draft inherits full mode options")

      -- Selecting another model of the SAME agent via ModelSwitcher updates the draft locally.
      S.view.model_switcher.entries.draft_alpha = {
        config_options = native.config_options,
      }
      S.view.model_switcher:confirm({ agent = "draft_alpha", model = "m2", thinking = "high" })
      t.eq("m2", draft.desired_model)
      t.eq("high", draft.desired_thinking)
      t.eq("m2", draft.controls.model.current)
      t.eq("high", draft.controls.thinking.current)
      t.eq(0, #set_calls, "draft thread must never send set_config_option with a draft-* id")

      -- Cycling mode on the draft updates locally without sending set_mode RPC.
      S.view.options:cycle_mode()
      t.eq("plan", draft.desired_mode)
      t.eq("plan", draft.controls.mode.current)
      t.eq(0, #set_calls)

      -- Once persisted with a real acp_session_id, Options writes to acp_session_id (not session.id)
      -- and syncs desired_model + thread.select_target.
      draft.draft_thread = false
      draft.thread_id = "th_live_1"
      draft.acp_session_id = "ses_acp_real_99"
      draft.acp_agent = "draft_alpha"
      S.view.options:apply(draft.controls.model, "m1", fake_client, S.view.options.generation(), draft)
      t.truthy(vim.wait(300, function()
        return #set_calls == 1
      end, 10))
      t.eq("ses_acp_real_99", set_calls[1].sid, "live control write must use acp_session_id")
      t.eq("m1", draft.desired_model, "live control write must sync desired_model")
    end)

    t.it(
      "routes thread cancel, draft send without active client, and permission responses to the right client",
      function()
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

        -- Turn:cancel sends acp_session_id to the thread's pooled client, not S.conn.client/session.id.
        local alpha_cancels, codex_cancels = {}, {}
        local alpha_client = {
          agent_id = "alpha",
          cwd = vim.fn.getcwd(),
          is_ready = function()
            return true
          end,
          cancel = function(_, sid)
            alpha_cancels[#alpha_cancels + 1] = sid
          end,
        }
        local codex_client = {
          agent_id = "codex",
          cwd = vim.fn.getcwd(),
          is_ready = function()
            return true
          end,
          cancel = function(_, sid)
            codex_cancels[#codex_cancels + 1] = sid
          end,
        }
        S.conn.client = alpha_client
        S.conn.clients = { ["codex\0" .. vim.fn.getcwd()] = codex_client }
        local th = S.sess.runtime:create("th_99", vim.fn.getcwd(), {})
        th.thread_id = "th_99"
        th.agent_name = "codex"
        th.acp_session_id = "ses_codex_77"
        th.status = "running"
        S.sess.current = th
        controller.cancel()
        t.eq({}, alpha_cancels)
        t.eq({ "ses_codex_77" }, codex_cancels)

        -- Draft Thread can submit even when default S.conn.client is nil/disconnected (threads_ready = true).
        S.conn.client = nil
        S.conn.phase = "disconnected"
        controller.new_session({ agent = "codex" })
        local draft = S.sess.current
        t.truthy(draft and draft.draft_thread)
        local prepared_called = false
        S.view.threads.prepare_turn = function(_, _, _, cb)
          prepared_called = true
          vim.schedule(function()
            cb(false, "stub stop")
          end)
        end
        local accepted = S.sess.prompts:send(draft, "hello codex")
        t.eq(true, accepted, "draft thread prompt must reach prepare_thread even when default client is down")
        t.truthy(vim.wait(300, function()
          return prepared_called
        end, 10))

        -- Switching away from an idle Draft Thread must not send session/close("draft-...").
        local closed_ids = {}
        local orig_close = S.sess.service.close
        S.sess.service.close = function(_, sid)
          closed_ids[#closed_ids + 1] = sid
        end
        S.view.threads.deps.activate(th)
        S.sess.service.close = orig_close
        t.eq({}, closed_ids, "leaving a draft thread must never call session/close on a draft-* id")

        -- Permission response goes to payload.client, not global S.conn.client.
        local resolved_on = nil
        local perm_client = {
          resolve_permission = function(_, key, opt)
            resolved_on = { key = key, opt = opt }
          end,
        }
        S.conn.client = {
          resolve_permission = function()
            error("must not resolve on unrelated global client")
          end,
        }
        S.conn.events:dispatch("permission_request", {
          key = "perm-1",
          session_id = "ses_codex_77",
          tool_call = { title = "Run" },
          options = { { optionId = "allow", name = "Allow" } },
          client = perm_client,
        })
        S.view.interactions:answer("perm-1", { outcome = { outcome = "selected", optionId = "allow" } })
        t.eq({ key = "perm-1", opt = "allow" }, resolved_on)
      end
    )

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

    t.it("applies default_mode = auto for claude and antigravity drafts and retargets", function()
      local h = harness()
      h.threads:new_draft({ agent = "claude" })
      t.eq("claude", h.state.sess.current.agent_name)
      t.eq("auto", h.state.sess.current.desired_mode)

      h.threads:new_draft({ agent = "antigravity" })
      t.eq("antigravity", h.state.sess.current.agent_name)
      t.eq("auto", h.state.sess.current.desired_mode)

      h.threads:new_draft({ agent = "opencode" })
      t.eq("opencode", h.state.sess.current.agent_name)
      t.eq(nil, h.state.sess.current.desired_mode)
    end)
  end)
end
