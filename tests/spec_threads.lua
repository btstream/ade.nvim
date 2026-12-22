-- Wave 2: Shared Thread runtime, A -> B -> A silent recovery, multi-speaker
-- rendering and session-browser / running-agents integration.
return function(t)
  local Config = require("ade.config")
  local Agents = require("ade.agents")
  local Stores = require("ade.app.stores")
  local Runtime = require("ade.session.runtime")
  local Threads = require("ade.app.threads")
  local Prompts = require("ade.app.prompts")
  local Events = require("ade.app.events")
  local Scope = require("ade.tasks")
  local ConnectionFlow = require("ade.app.connection_flow")
  local state_mod = require("ade.session.state")
  local reducer = require("ade.session.reducer")
  local ui_blocks = require("ade.ui.blocks")
  local icons = require("ade.ui.icons")

  local function config(over)
    return Config.validate(Config.merge(
      Config.defaults,
      vim.tbl_extend("force", {
        backend = "service",
        agent = "alpha",
        ui = { icons = false },
        agents = {
          alpha = { command = "alpha", args = {}, profile = "generic" },
          codex = { command = "codex", args = {}, profile = "codex" },
          claude = { command = "claude", args = {}, profile = "claude" },
        },
      }, over or {})
    ))
  end

  local function config_options(model, thinking, mode)
    return {
      {
        id = "model",
        name = "Model",
        category = "model",
        type = "select",
        currentValue = model or "m1",
        options = {
          { value = "m1", name = "Model One" },
          { value = "m2", name = "Model Two" },
          { value = "m3", name = "Model Three" },
        },
      },
      {
        id = "thinking",
        name = "Thinking",
        category = "thought_level",
        type = "select",
        currentValue = thinking or "low",
        options = {
          { value = "low", name = "Low" },
          { value = "medium", name = "Medium" },
          { value = "high", name = "High" },
        },
      },
      {
        id = "mode",
        name = "Mode",
        category = "mode",
        type = "select",
        currentValue = mode or "build",
        options = {
          { value = "build", name = "Build" },
          { value = "plan", name = "Plan" },
        },
      },
    }
  end

  local function fake_connection(opts)
    opts = opts or {}
    local connection = {
      requests = {},
      listeners = {},
      handlers = {},
      features = opts.features or { threads = true, models = true, sessions = true },
    }
    function connection:has_feature(name)
      return self.features[name] == true
    end
    function connection:ensure(cb)
      cb(true, nil)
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
      local handler = self.handlers[method]
      if handler then
        local ok, value = handler(params)
        if ok ~= nil and cb then
          cb(ok, value)
        end
      end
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

  local function make_client(opts)
    opts = opts or {}
    local agent = opts.agent or "alpha"
    local client = {
      id = "client-" .. agent,
      generation = 1,
      cwd = opts.cwd or "/tmp/project",
      agent_id = agent,
      proc = { instance = opts.instance or ("inst-" .. agent) },
      calls = {},
      session_id = opts.session_id or ("ses-" .. agent),
      config_options = opts.config_options or config_options("m1", "low"),
      capabilities = opts.capabilities or { loadSession = true, sessionCapabilities = { resume = {} } },
      sessions = opts.sessions,
    }
    function client:is_ready()
      return true
    end
    function client:agent_capabilities()
      return self.capabilities or {}
    end
    function client:supports_prompt()
      return true
    end
    function client:new_session(cwd)
      self.calls[#self.calls + 1] = { method = "new_session", cwd = cwd }
      if self.on_new_session then
        return self:on_new_session(cwd)
      end
      return true, { sessionId = self.session_id, configOptions = vim.deepcopy(self.config_options) }
    end
    function client:resume_session(id, cwd)
      self.calls[#self.calls + 1] = { method = "resume_session", id = id, cwd = cwd }
      if self.on_resume then
        return self:on_resume(id, cwd)
      end
      return false, { code = -32601, message = "resume unsupported" }
    end
    function client:load_session(id, cwd, extra, load_opts)
      self.calls[#self.calls + 1] = { method = "load_session", id = id, cwd = cwd, opts = load_opts, extra = extra }
      if self.on_load then
        return self:on_load(id, cwd, load_opts)
      end
      return false, { code = -32601, message = "load unsupported" }
    end
    function client:set_config_option(session_id, config_id, value)
      self.calls[#self.calls + 1] = {
        method = "set_config_option",
        session_id = session_id,
        id = config_id,
        value = value,
      }
      for _, option in ipairs(self.config_options or {}) do
        if option.id == config_id then
          option.currentValue = value
        end
      end
      return true, {}
    end
    function client:set_mode(session_id, mode_id)
      self.calls[#self.calls + 1] = { method = "set_mode", session_id = session_id, value = mode_id }
      return true, {}
    end
    function client:prompt(session_id, blocks, turn)
      self.calls[#self.calls + 1] = {
        method = "prompt",
        session_id = session_id,
        blocks = blocks,
        turn = turn,
      }
      if self.on_prompt then
        return self:on_prompt(session_id, blocks, turn)
      end
      return true, { stopReason = "end_turn" }
    end
    function client:close_session() end
    function client:delete_session() end
    function client:calls_of(method)
      local out = {}
      for _, call in ipairs(self.calls) do
        if call.method == method then
          out[#out + 1] = call
        end
      end
      return out
    end
    return client
  end

  local function harness(opts)
    opts = opts or {}
    local cfg = config(opts.cfg)
    local state = Stores.new()
    state.config = cfg
    state.sess.runtime =
      Runtime.new(cfg.memory, state.sess.all, cfg.ui.thoughts, Agents.get(cfg.agents[cfg.agent], cfg.agent))
    local connection = opts.connection or fake_connection()
    local clients = opts.clients
      or {
        alpha = make_client({ agent = "alpha", session_id = "ses_alpha" }),
        codex = make_client({ agent = "codex", session_id = "ses_codex" }),
        claude = make_client({ agent = "claude", session_id = "ses_claude" }),
      }
    state.conn.phase = "ready"
    state.conn.clients = {}
    state.conn.client = clients[cfg.agent]
    state.conn.service = {
      service_connection = function()
        return connection
      end,
      ensure_agent_client = function(_, agent, cwd, cb)
        local client = clients[agent]
        if not client then
          cb(false, nil, "no client for " .. agent)
          return nil
        end
        state.conn.clients[agent .. "\0" .. cwd] = client
        state.conn.client = client
        state.conn.phase = "ready"
        cb(true, client)
        return client
      end,
    }
    local notifications, chrome, rendered = {}, 0, 0
    local function activate(session)
      state.sess.current = session
    end
    local threads = Threads.new({
      state = function()
        return state
      end,
      config = function()
        return cfg
      end,
      notify = function(message, level)
        notifications[#notifications + 1] = { message = message, level = level }
      end,
      resolve_cwd = function()
        return opts.cwd or "/tmp/project"
      end,
      activate = activate,
      refresh_chrome = function()
        chrome = chrome + 1
      end,
      render = function()
        rendered = rendered + 1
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
      notify = function(message, level)
        notifications[#notifications + 1] = { message = message, level = level }
      end,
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
    local events = Events.new({
      state = function()
        return state
      end,
      refresh_chrome = function() end,
      notify = function() end,
      add_block = function() end,
      prune = function() end,
      on_exit = function()
        return false
      end,
    })
    state.conn.events = events
    local scope = Scope.new(function()
      return state
    end)
    local added_blocks = {}
    local prompts = Prompts.new({
      config = function()
        return cfg
      end,
      runtime = function()
        return state.sess.runtime
      end,
      client = function()
        return state.conn.client
      end,
      client_for = function(session)
        return threads:client_for(session)
      end,
      connection = function()
        return state.conn.phase
      end,
      prepare_thread = function(session, blocks, cb)
        threads:prepare_turn(session, blocks, cb)
      end,
      run = function(key, client, session, fn, on_error, on_finally)
        return scope:run(key, client, session, fn, on_error, on_finally)
      end,
      selected = function(session)
        return state.sess.current == session
      end,
      on_turn_start = function() end,
      on_turn_end = function() end,
      on_changed = function() end,
      on_render = function() end,
      add_block = function(message, kind, target)
        added_blocks[#added_blocks + 1] = message
        if target then
          target:append({ id = state_mod.next_id(kind or "notice"), kind = kind or "notice", text = message })
        end
      end,
      prune = function() end,
      dispatch_queued = function() end,
      refresh_title = function() end,
      retry = function()
        return false
      end,
      notify = function(message, level)
        notifications[#notifications + 1] = { message = message, level = level }
      end,
    })
    t.cleanup(function()
      threads:dispose()
      scope:reset()
    end)
    return {
      state = state,
      config = cfg,
      connection = connection,
      clients = clients,
      threads = threads,
      prompts = prompts,
      flow = flow,
      events = events,
      notifications = notifications,
      added_blocks = added_blocks,
      chrome = function()
        return chrome
      end,
      rendered = function()
        return rendered
      end,
    }
  end

  local function bind_handler(record)
    return function(params)
      if record then
        record[#record + 1] = params
      end
      return true,
        {
          binding = {
            agent = params.agent,
            acp_session_id = params.acp_session_id,
            last_synced_turn = params.reset_sync and 0 or nil,
          },
        }
    end
  end

  local function render_ctx(cfg, show_speakers)
    return {
      icons = icons.get(false),
      width = 80,
      show_thoughts = false,
      thoughts = cfg.ui.thoughts,
      diff = cfg.ui.diff,
      icon_overrides = {},
      show_speakers = show_speakers,
      lazy_syntax = false,
    }
  end

  local function notification_update(method, params)
    return vim.json.encode({ jsonrpc = "2.0", method = method, params = params })
  end

  t.describe("shared thread runtime", function()
    t.it("runs an A -> B turn with handoff blocks, speaker headers and suppressed user echo", function()
      local h = harness()
      h.threads:new_draft({ agent = "alpha" })
      local session = h.state.sess.current
      local bind_calls, prepare_calls, select_calls, create_calls = {}, {}, {}, {}
      h.connection.handlers["thread.create"] = function(params)
        create_calls[#create_calls + 1] = params
        return true,
          {
            thread = {
              thread_id = "th_1",
              cwd = params.cwd,
              active_agent = "alpha",
              active_model = "m1",
              active_thinking = "low",
              turn_seq = 0,
              agents_used = {},
            },
            bindings = {},
          }
      end
      h.connection.handlers["thread.bind_session"] = bind_handler(bind_calls)
      h.connection.handlers["thread.select_target"] = function(params)
        select_calls[#select_calls + 1] = params
        return true,
          {
            thread = {
              thread_id = "th_1",
              active_agent = params.agent,
              active_model = params.model,
              active_thinking = params.thinking,
              turn_seq = 1,
            },
            binding = { agent = params.agent, last_synced_turn = 1 },
            pending_handoff = { from_turn = 1, to_turn = 1, turn_count = 1 },
          }
      end
      h.connection.handlers["thread.prepare_turn"] = function(params)
        prepare_calls[#prepare_calls + 1] = params
        if params.agent == "alpha" then
          return true,
            {
              turn_no = 1,
              prompt_blocks = { { type = "text", text = "alpha prompt" } },
              handoff = nil,
            }
        end
        return true,
          {
            turn_no = 2,
            prompt_blocks = { { type = "text", text = "handoff preamble\nsecond question" } },
            handoff = {
              from_turn = 1,
              to_turn = 1,
              bytes = 3200,
              truncated = true,
              mode = "build",
              spill_path = "/tmp/threads/th_1/transcript.md",
            },
          }
      end
      h.connection.handlers["models.cached"] = function()
        return true, { agents = {} }
      end

      local alpha = h.clients.alpha
      alpha.on_prompt = function(_, _, _)
        h.events:dispatch("session_update", {
          sessionId = "ses_alpha",
          update = { sessionUpdate = "agent_message_chunk", content = { type = "text", text = "A reply" } },
        })
        return true, { stopReason = "end_turn" }
      end
      t.truthy(h.prompts:send(session, "first question", nil))
      t.eq("th_1", session.thread_id)
      t.eq(false, session.draft_thread)
      t.eq("ses_alpha", session.acp_session_id)
      t.eq("alpha", session.turn_agent)
      t.eq(1, session.turn_agent and #alpha:calls_of("prompt"))

      local blocks_before_switch = #session.blocks
      t.truthy(h.threads:switch_agent("codex", { model = "m2", thinking = "high" }))
      t.eq("codex", select_calls[1].agent)
      t.eq("th_1", select_calls[1].thread_id)
      t.eq("codex", session.agent_name)
      t.eq("m2", session.desired_model)
      t.eq("high", session.desired_thinking)
      t.truthy(session.pending_handoff)
      t.eq(blocks_before_switch, #session.blocks, "switching agents keeps the transcript untouched")
      local toolbar = require("ade.ui.toolbar")
      local bar = toolbar.render({
        icons = false,
        agent = session.agent_name,
        model = "m2",
        status = "idle",
        handoff = session.pending_handoff,
        handoff_agent = session.agent_name,
      }, 100)
      t.match("⇄ codex · sync 1 turns", bar)

      local codex = h.clients.codex
      local echo_ignored = false
      codex.on_prompt = function(_, _, _)
        t.eq(true, session.suppress_user_echo)
        t.truthy(session.active_turn_handoff)
        h.events:dispatch("session_update", {
          sessionId = "ses_codex",
          update = {
            sessionUpdate = "user_message_chunk",
            content = { type = "text", text = "handoff preamble\nsecond question" },
          },
        })
        h.events:dispatch("session_update", {
          sessionId = "ses_codex",
          update = { sessionUpdate = "agent_message_chunk", content = { type = "text", text = "B reply" } },
        })
        echo_ignored = true
        return true, { stopReason = "end_turn" }
      end

      t.truthy(h.prompts:send(session, "second question", nil))
      t.truthy(echo_ignored)
      t.eq("ses_codex", session.acp_session_id)
      t.eq("codex", session.turn_agent)
      t.eq("m2", session.turn_model)
      t.eq({ "alpha", "codex" }, session.agents_used)
      t.eq(2, #prepare_calls)
      t.eq("codex", prepare_calls[2].agent)
      t.eq("ses_codex", prepare_calls[2].acp_session_id)
      t.eq("m2", prepare_calls[2].model)
      t.eq("high", prepare_calls[2].thinking)
      t.eq("second question", prepare_calls[2].user_blocks[1].text:match("(second question)"))
      t.eq(true, prepare_calls[2].supports_resource_link)
      t.eq(1, #alpha:calls_of("new_session"))
      t.eq(1, #codex:calls_of("new_session"))
      t.eq("ses_codex", bind_calls[2].acp_session_id)
      t.eq(true, bind_calls[2].reset_sync)
      local prompts = codex:calls_of("prompt")
      t.eq(1, #prompts)
      t.eq("ses_codex", prompts[1].session_id)
      t.eq("handoff preamble\nsecond question", prompts[1].blocks[1].text)
      local model_sets, thinking_sets = {}, {}
      for _, call in ipairs(codex.calls) do
        if call.method == "set_config_option" then
          if call.id == "model" then
            model_sets[#model_sets + 1] = call.value
          elseif call.id == "thinking" then
            thinking_sets[#thinking_sets + 1] = call.value
          end
        end
      end
      t.eq({ "m2" }, model_sets)
      t.eq({ "high" }, thinking_sets)

      local user_blocks, agent_blocks, switch_blocks, handoff_blocks = {}, {}, {}, {}
      for _, block in ipairs(session.blocks) do
        if block.kind == "user" then
          user_blocks[#user_blocks + 1] = block
        elseif block.kind == "agent" then
          agent_blocks[#agent_blocks + 1] = block
        elseif block.kind == "agent_switch" then
          switch_blocks[#switch_blocks + 1] = block
        elseif block.kind == "handoff" then
          handoff_blocks[#handoff_blocks + 1] = block
        end
      end
      t.eq(2, #user_blocks, "the echoed handoff preamble must be suppressed")
      t.eq("first question", user_blocks[1].text)
      t.eq("second question", user_blocks[2].text)
      t.eq("alpha", agent_blocks[1].agent_name)
      t.eq("codex", agent_blocks[2].agent_name)
      t.eq("m2", agent_blocks[2].model_name)
      t.eq(1, #switch_blocks)
      t.eq("alpha", switch_blocks[1].switch_info.from_agent)
      t.eq("codex", switch_blocks[1].switch_info.to_agent)
      t.eq("m2", switch_blocks[1].switch_info.model)
      t.eq(1, switch_blocks[1].switch_info.synced_turns)
      t.eq(1, #handoff_blocks)
      t.eq(3200, handoff_blocks[1].handoff_info.bytes)
      t.eq("/tmp/threads/th_1/transcript.md", handoff_blocks[1].handoff_info.spill_path)

      local ctx = render_ctx(h.config, true)
      local assistant = table.concat(
        vim.tbl_map(function(line)
          return line.text
        end, ui_blocks.render_block(agent_blocks[2], ctx)),
        "\n"
      )
      t.match("codex %(m2%)", assistant)
      local divider = ui_blocks.render_block(switch_blocks[1], ctx)[1].text
      t.match("Switched to codex %(m2%) · synced 1 turns", divider)
      local handoff_closed = ui_blocks.render_block(handoff_blocks[1], ctx)[1].text
      t.match("context handoff: turns 1–1 %(3%.1 KB%)", handoff_closed)
      handoff_blocks[1].expanded = true
      local handoff_open = table.concat(
        vim.tbl_map(function(line)
          return line.text
        end, ui_blocks.render_block(handoff_blocks[1], ctx)),
        "\n"
      )
      t.match("transcript%.md", handoff_open)
      t.match("Truncated: yes", handoff_open)
      t.match("Mode: build", handoff_open)
    end)

    t.it("preserves last_synced_turn through session/resume", function()
      local h = harness()
      local session = h.state.sess.runtime:create("thread-session-resume", "/tmp/project", {})
      session.cwd = "/tmp/project"
      session.thread_id = "th_resume"
      session.draft_thread = false
      session.agent_name = "codex"
      session.profile = Agents.get(h.config.agents.codex, "codex")
      session.thread_bindings = {
        codex = { agent = "codex", acp_session_id = "ses_B", last_synced_turn = 2 },
      }
      session.desired_model = "m1"
      session.desired_thinking = "low"
      session:configure({ configOptions = config_options("m1", "low") })
      h.state.sess.current = session
      local binds, prepares = {}, {}
      h.connection.handlers["thread.bind_session"] = bind_handler(binds)
      h.connection.handlers["thread.prepare_turn"] = function(params)
        prepares[#prepares + 1] = params
        return true, { turn_no = 3, prompt_blocks = { { type = "text", text = "hello" } }, handoff = nil }
      end
      h.connection.handlers["models.cached"] = function()
        return true, { agents = {} }
      end
      local codex = h.clients.codex
      codex.on_resume = function(_, _, _)
        return true, { configOptions = config_options("m1", "low") }
      end
      t.truthy(h.prompts:send(session, "resume me", nil))
      t.eq(1, #codex:calls_of("resume_session"))
      t.eq(0, #codex:calls_of("load_session"))
      t.eq(0, #codex:calls_of("new_session"))
      t.eq("ses_B", codex:calls_of("resume_session")[1].id)
      t.eq(1, #binds)
      t.eq("ses_B", binds[1].acp_session_id)
      t.eq(false, binds[1].reset_sync)
      t.eq("ses_B", prepares[1].acp_session_id)
      t.eq(2, session.last_synced_turn)
      t.eq(2, session.thread_bindings.codex.last_synced_turn)
    end)

    t.it("reuses a live session tracked by the target instance", function()
      local h = harness()
      local session = h.state.sess.runtime:create("thread-session-live", "/tmp/project", {})
      session.cwd = "/tmp/project"
      session.thread_id = "th_live"
      session.draft_thread = false
      session.agent_name = "codex"
      session.profile = Agents.get(h.config.agents.codex, "codex")
      session.thread_bindings = {
        codex = { agent = "codex", acp_session_id = "ses_B", last_synced_turn = 2 },
      }
      session.desired_model = "m1"
      session.desired_thinking = "low"
      session:configure({ configOptions = config_options("m1", "low") })
      h.state.sess.current = session
      h.clients.codex.sessions = { "ses_B" }
      local prepares = {}
      h.connection.handlers["thread.prepare_turn"] = function(params)
        prepares[#prepares + 1] = params
        return true, { turn_no = 3, prompt_blocks = { { type = "text", text = "hello" } }, handoff = nil }
      end
      h.connection.handlers["models.cached"] = function()
        return true, { agents = {} }
      end
      t.truthy(h.prompts:send(session, "live", nil))
      local codex = h.clients.codex
      t.eq(0, #codex:calls_of("resume_session"))
      t.eq(0, #codex:calls_of("load_session"))
      t.eq(0, #codex:calls_of("new_session"))
      t.eq("ses_B", prepares[1].acp_session_id)
      t.eq(2, session.last_synced_turn)
    end)

    t.it("recovers with silent session/load and drops replayed updates", function()
      local h = harness()
      local session = h.state.sess.runtime:create("thread-session-load", "/tmp/project", {})
      session.cwd = "/tmp/project"
      session.thread_id = "th_load"
      session.draft_thread = false
      session.agent_name = "codex"
      session.profile = Agents.get(h.config.agents.codex, "codex")
      session.thread_bindings = {
        codex = { agent = "codex", acp_session_id = "ses_B", last_synced_turn = 2 },
      }
      session.desired_model = "m1"
      session.desired_thinking = "low"
      session:configure({ configOptions = config_options("m1", "low") })
      h.state.sess.current = session
      local binds, prepares = {}, {}
      h.connection.handlers["thread.bind_session"] = bind_handler(binds)
      h.connection.handlers["thread.prepare_turn"] = function(params)
        prepares[#prepares + 1] = params
        return true, { turn_no = 3, prompt_blocks = { { type = "text", text = "hello" } }, handoff = nil }
      end
      h.connection.handlers["models.cached"] = function()
        return true, { agents = {} }
      end
      local codex = h.clients.codex
      codex.capabilities = { loadSession = true }
      codex.on_load = function(_, id, _, opts)
        t.truthy(h.threads:is_silent_recovery(id))
        t.eq(true, opts and opts.silent_recovery)
        h.events:dispatch("session_update", {
          sessionId = id,
          update = { sessionUpdate = "agent_message_chunk", content = { type = "text", text = "replayed duplicate" } },
        })
        return true, { configOptions = config_options("m1", "low") }
      end
      t.truthy(h.prompts:send(session, "load me", nil))
      t.eq(0, #codex:calls_of("resume_session"))
      t.eq(1, #codex:calls_of("load_session"))
      t.eq(true, codex:calls_of("load_session")[1].opts.silent_recovery)
      t.eq(0, #codex:calls_of("new_session"))
      t.eq(false, binds[1].reset_sync)
      t.eq("ses_B", prepares[1].acp_session_id)
      t.eq(2, session.last_synced_turn)
      for _, block in ipairs(session.blocks) do
        t.falsy(block.text and block.text:find("replayed duplicate", 1, true), "replayed updates must be dropped")
      end
      t.eq(false, codex.suppress_replay_updates or false)

      local Client = require("ade.protocol.client")
      local client = Client.new({ agent = {}, cwd = "/tmp", client_capabilities = {}, on_event = function() end })
      local captured
      client.request = function(_, method, params)
        captured = { method = method, params = params }
        return true, {}
      end
      client:load_session("ses_B", "/tmp", nil, { silent_recovery = true })
      t.eq("session/load", captured.method)
      t.eq(true, captured.params.silent_recovery)
    end)

    t.it("falls back to session/new + bind_session reset_sync = true", function()
      local h = harness()
      local session = h.state.sess.runtime:create("thread-session-fallback", "/tmp/project", {})
      session.cwd = "/tmp/project"
      session.thread_id = "th_fallback"
      session.draft_thread = false
      session.agent_name = "codex"
      session.profile = Agents.get(h.config.agents.codex, "codex")
      session.thread_bindings = {
        codex = { agent = "codex", acp_session_id = "ses_B", last_synced_turn = 2 },
      }
      session.desired_model = "m1"
      session.desired_thinking = "low"
      session:configure({ configOptions = config_options("m1", "low") })
      h.state.sess.current = session
      local binds, prepares = {}, {}
      h.connection.handlers["thread.bind_session"] = bind_handler(binds)
      h.connection.handlers["thread.prepare_turn"] = function(params)
        prepares[#prepares + 1] = params
        return true, { turn_no = 1, prompt_blocks = { { type = "text", text = "hello" } }, handoff = nil }
      end
      h.connection.handlers["models.cached"] = function()
        return true, { agents = {} }
      end
      local codex = h.clients.codex
      codex.capabilities = {}
      codex.session_id = "ses_new"
      codex.on_resume = function()
        return false, { code = -32601, message = "no resume" }
      end
      codex.on_load = function()
        return false, { code = -32601, message = "no load" }
      end
      t.truthy(h.prompts:send(session, "fallback", nil))
      t.eq(1, #codex:calls_of("new_session"))
      t.eq(1, #binds)
      t.eq("ses_new", binds[1].acp_session_id)
      t.eq(true, binds[1].reset_sync)
      t.eq("ses_new", prepares[1].acp_session_id)
      t.eq(0, session.last_synced_turn)
    end)

    t.it("auto-promotes a legacy native session on the first cross-agent switch", function()
      local h = harness()
      local legacy = h.state.sess.runtime:create("ses_legacy", "/tmp/project", {
        configOptions = config_options("m1", "low"),
      })
      legacy.agent_name = "alpha"
      legacy.acp_session_id = "ses_legacy"
      legacy.instance = "inst-alpha"
      legacy.profile = Agents.get(h.config.agents.alpha, "alpha")
      legacy:add_local_user("old question")
      legacy:append({
        id = "a1",
        kind = "agent",
        text = "old answer",
        agent_name = "alpha",
      })
      h.state.sess.current = legacy
      h.state.conn.client = h.clients.alpha
      local promote_calls, select_calls = {}, {}
      h.connection.handlers["thread.promote"] = function(params)
        promote_calls[#promote_calls + 1] = params
        return true,
          {
            thread = { thread_id = "th_legacy", turn_seq = 1, active_agent = "alpha", cwd = params.cwd },
            bindings = {
              alpha = { agent = "alpha", acp_session_id = "ses_legacy", last_synced_turn = 1 },
            },
          }
      end
      h.connection.handlers["thread.select_target"] = function(params)
        select_calls[#select_calls + 1] = params
        return true,
          {
            thread = { thread_id = "th_legacy", turn_seq = 1, active_agent = params.agent, active_model = params.model },
            binding = { agent = params.agent, last_synced_turn = 1 },
            pending_handoff = { from_turn = 1, to_turn = 1, turn_count = 1 },
          }
      end
      h.connection.handlers["models.cached"] = function()
        return true, { agents = {} }
      end
      local blocks_before = #legacy.blocks
      t.truthy(h.threads:switch_agent("codex", { model = "m2", thinking = "high" }))
      t.eq(1, #promote_calls)
      t.eq("ses_legacy", promote_calls[1].acp_session_id)
      t.eq("alpha", promote_calls[1].agent)
      t.eq(1, #promote_calls[1].seed_turns, "both blocks belong to one seeded turn")
      t.eq("old question", promote_calls[1].seed_turns[1].user)
      t.eq("old answer", promote_calls[1].seed_turns[1].assistant)
      t.eq(1, #select_calls)
      t.eq("th_legacy", legacy.thread_id)
      t.eq("codex", legacy.agent_name)
      t.eq(blocks_before, #legacy.blocks, "the existing transcript must stay intact")

      legacy.status = "running"
      local before_requests = #h.connection.requests
      t.falsy(h.threads:switch_agent("claude", { model = "m1" }))
      t.eq(before_requests, #h.connection.requests)
      t.match("Wait for the current turn to finish", h.notifications[#h.notifications].message)
      t.eq("codex", legacy.agent_name)
    end)

    t.it("replays thread.open across speakers and applies live thread.event updates", function()
      local h = harness()
      local open_calls = {}
      local events = {
        {
          seq = 1,
          turn_no = 1,
          agent = "alpha",
          kind = "_ade/thread_turn_start",
          message = notification_update("_ade/thread_turn_start", {
            thread_id = "th_open",
            turn_no = 1,
            agent = "alpha",
            model = "m1",
          }),
        },
        {
          seq = 2,
          turn_no = 1,
          agent = "alpha",
          kind = "session/update",
          message = notification_update("session/update", {
            sessionId = "ses_A",
            update = { sessionUpdate = "user_message_chunk", content = { type = "text", text = "first" } },
          }),
        },
        {
          seq = 3,
          turn_no = 1,
          agent = "alpha",
          kind = "session/update",
          message = notification_update("session/update", {
            sessionId = "ses_A",
            update = { sessionUpdate = "agent_message_chunk", content = { type = "text", text = "A says" } },
          }),
        },
        {
          seq = 4,
          turn_no = 2,
          agent = "codex",
          kind = "_ade/thread_turn_start",
          message = notification_update("_ade/thread_turn_start", {
            thread_id = "th_open",
            turn_no = 2,
            agent = "codex",
            model = "m2",
            handoff = { from_turn = 1, to_turn = 1, bytes = 1024, truncated = false },
          }),
        },
        {
          seq = 5,
          turn_no = 2,
          agent = "codex",
          kind = "session/update",
          message = notification_update("session/update", {
            sessionId = "ses_B",
            update = { sessionUpdate = "agent_message_chunk", content = { type = "text", text = "B says" } },
          }),
        },
      }
      h.connection.handlers["thread.open"] = function(params)
        open_calls[#open_calls + 1] = params
        return true,
          {
            thread = {
              thread_id = "th_open",
              cwd = "/tmp/project",
              title = "Shared thread title",
              active_agent = "codex",
              active_model = "m2",
              active_thinking = "high",
              active_mode = "build",
              turn_seq = 2,
              agents_used = { "alpha", "codex" },
              updated_at = 123,
            },
            bindings = {
              alpha = { agent = "alpha", acp_session_id = "ses_A", last_synced_turn = 1 },
              codex = { agent = "codex", acp_session_id = "ses_B", last_synced_turn = 2 },
            },
            events = events,
            last_seq = 5,
          }
      end
      t.truthy(h.threads:open_thread("th_open", { cwd = "/tmp/project" }))
      t.eq("th_open", open_calls[1].thread_id)
      local session = h.state.sess.current
      t.truthy(session)
      t.eq("th_open", session.thread_id)
      t.eq("Shared thread title", session.title)
      t.eq("codex", session.agent_name)
      t.eq("m2", session.desired_model)
      t.eq("high", session.desired_thinking)
      t.eq({ "alpha", "codex" }, session.agents_used)
      local kinds = {}
      for _, block in ipairs(session.blocks) do
        kinds[#kinds + 1] = block.kind
      end
      t.truthy(vim.tbl_contains(kinds, "agent_switch"))
      t.truthy(vim.tbl_contains(kinds, "handoff"))
      local agent_blocks = {}
      for _, block in ipairs(session.blocks) do
        if block.kind == "agent" then
          agent_blocks[#agent_blocks + 1] = block
        end
      end
      t.eq(2, #agent_blocks)
      t.eq("alpha", agent_blocks[1].agent_name)
      t.eq("codex", agent_blocks[2].agent_name)
      t.eq("A says", agent_blocks[1].text)
      t.eq("B says", agent_blocks[2].text)

      local before_blocks = #session.blocks
      h.connection:emit("thread.event", {
        thread_id = "th_open",
        seq = 6,
        turn_no = 3,
        agent = "claude",
        kind = "_ade/thread_turn_start",
        message = notification_update("_ade/thread_turn_start", {
          thread_id = "th_open",
          turn_no = 3,
          agent = "claude",
          model = "m3",
        }),
      })
      h.connection:emit("thread.event", {
        thread_id = "th_open",
        seq = 7,
        turn_no = 3,
        agent = "claude",
        kind = "session/update",
        message = notification_update("session/update", {
          sessionId = "ses_C",
          update = { sessionUpdate = "agent_message_chunk", content = { type = "text", text = "C says" } },
        }),
      })
      t.truthy(#session.blocks > before_blocks)
      local last = session.blocks[#session.blocks]
      t.eq("C says", last.text)
      t.eq("claude", last.agent_name)
      t.eq("m3", last.model_name)
      t.truthy(h.rendered() > 0)
    end)
  end)

  t.describe("shared thread browser and agents integration", function()
    t.it("lists and opens shared threads in :Ade sessions all and starts a draft with n", function()
      local SessionBrowser = require("ade.app.session_browser")
      local original_cwd = vim.fn.getcwd()
      local dir = string.format("/tmp/opencode/ade-thread-browser-%d-%d", vim.uv.os_getpid(), math.random(1, 1000000))
      vim.fn.mkdir(dir, "p", 448)
      t.cleanup(function()
        pcall(vim.cmd, "cd " .. vim.fn.fnameescape(original_cwd))
        vim.fn.delete(dir, "rf")
      end)
      local cfg = config({ ui = { icons = false, session_picker = "internal" } })
      local connection = fake_connection()
      local opened_thread, new_sessions = {}, {}
      local state = {
        config = cfg,
        conn = {
          phase = "ready",
          service = {
            service_connection = function()
              return connection
            end,
          },
          flow = {
            pending_work = function()
              return 0, 0
            end,
          },
        },
        sess = {
          current = nil,
          catalog = {},
          service = {
            load = function() end,
            delete = function(_, _, done)
              done(true)
            end,
          },
        },
        view = {
          threads = {
            open_thread = function(_, id, opts)
              opened_thread = { id = id, opts = opts }
            end,
          },
        },
      }
      connection.handlers["sessions.cached"] = function()
        return true, { sessions = {}, agents = {} }
      end
      connection.handlers["sessions.refresh"] = function()
        return true, { agents = {} }
      end
      connection.handlers["thread.list"] = function()
        return true,
          {
            threads = {
              {
                thread_id = "th_list",
                cwd = dir,
                title = "Shared conversation",
                active_agent = "codex",
                active_model = "m2",
                agents_used = { "alpha", "codex" },
                turn_seq = 2,
                updated_at = 1700000000000,
              },
            },
          }
      end
      local view_updates = {}
      local ui_module = {
        open = function(view)
          local handle = { view = view, updates = { view } }
          function handle:update(next_view)
            if next_view then
              self.view = next_view
              self.updates[#self.updates + 1] = next_view
              view_updates[#view_updates + 1] = next_view
            end
          end
          function handle:set_busy() end
          function handle:close()
            if self.closed then
              return
            end
            self.closed = true
            if type(self.view.on_close) == "function" then
              pcall(self.view.on_close)
            end
          end
          function handle:is_open()
            return self.closed ~= true
          end
          return handle
        end,
      }
      local browser = SessionBrowser.new({
        state = function()
          return state
        end,
        config = function()
          return cfg
        end,
        notify = function() end,
        setup = function() end,
        open = function() end,
        resolve_cwd = function()
          return dir
        end,
        presenter = {},
        ui = ui_module,
        catalog = {},
        generation = function()
          return 0
        end,
        is_dir = function(path)
          return vim.fn.isdirectory(path) == 1
        end,
        executable = function()
          return true
        end,
        new_session = function(opts)
          new_sessions[#new_sessions + 1] = opts or {}
        end,
      })
      t.cleanup(function()
        browser:dispose()
      end)
      browser:open("all")
      local view = view_updates[#view_updates] or browser:view()
      t.eq("all", browser.scope)
      t.eq(1, #(view.thread_entries or {}))
      t.eq("th_list", view.thread_entries[1].thread_id)
      view.on_open(view.thread_entries[1])
      t.eq("th_list", opened_thread and opened_thread.id)
      t.eq(dir, opened_thread and opened_thread.opts.cwd)

      -- The built-in window renders the Shared Threads section and supports n.
      vim.o.columns = 160
      local internal = require("ade.ui.session_browser.internal")
      local opened_row
      local handle = internal.open({
        scopes = { "here", "agent", "all" },
        scope = "all",
        agents = { "alpha", "codex" },
        entries = {},
        thread_entries = {
          {
            thread_id = "th_list",
            cwd = dir,
            title = "Shared conversation",
            agents_used = { "alpha", "codex" },
            updated_at = 1700000000000,
          },
        },
        agent_state = {},
        refreshing = {},
        unavailable = {},
        current_agent = "alpha",
        current_id = nil,
        current_thread_id = "th_list",
        use_icons = false,
        can_delete = function()
          return true
        end,
        on_open = function(entry)
          opened_row = entry
        end,
        on_delete = function(_, done)
          done(true)
        end,
        on_refresh = function() end,
        on_cycle_scope = function() end,
        on_new = function()
          new_sessions[#new_sessions + 1] = {}
        end,
        on_close = function() end,
        is_dir = function()
          return true
        end,
      })
      t.cleanup(function()
        pcall(handle.close, handle)
      end)
      local text = table.concat(handle:lines(), "\n")
      t.match("Shared Threads", text)
      t.match("Shared conversation", text)
      vim.api.nvim_set_current_win(handle.win)
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("n", true, false, true), "x", false)
      t.eq(1, #new_sessions)
      pcall(handle.close, handle)
      handle = internal.open({
        scopes = { "here", "agent", "all" },
        scope = "all",
        agents = { "alpha", "codex" },
        entries = {},
        thread_entries = {
          {
            thread_id = "th_list",
            cwd = dir,
            title = "Shared conversation",
            agents_used = { "alpha", "codex" },
            updated_at = 1700000000000,
          },
        },
        agent_state = {},
        refreshing = {},
        unavailable = {},
        current_agent = "alpha",
        current_id = nil,
        current_thread_id = "th_list",
        use_icons = false,
        can_delete = function()
          return true
        end,
        on_open = function(entry)
          opened_row = entry
        end,
        on_delete = function(_, done)
          done(true)
        end,
        on_refresh = function() end,
        on_cycle_scope = function() end,
        on_new = function() end,
        on_close = function() end,
        is_dir = function()
          return true
        end,
      })
      t.cleanup(function()
        pcall(handle.close, handle)
      end)
      vim.api.nvim_set_current_win(handle.win)
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "x", false)
      t.truthy(opened_row)
      t.eq("th_list", opened_row.thread_id)
    end)

    t.it("pools service clients by agent/cwd, reuses them and disposes them on teardown", function()
      local Connection = require("ade.app.connection")
      local client_mod = require("ade.protocol.client")
      local original_new = client_mod.new
      local created = {}
      client_mod.new = function(opts)
        local c = {
          agent_id = opts.agent_id,
          cwd = opts.cwd,
          generation = 1,
          left = 0,
          stopped = 0,
          handler = opts.on_event,
        }
        function c:is_ready()
          return true
        end
        function c:start(cb)
          cb(true, nil)
        end
        function c:leave()
          self.left = self.left + 1
        end
        function c:shutdown()
          self.stopped = self.stopped + 1
        end
        created[#created + 1] = c
        return c
      end
      t.cleanup(function()
        client_mod.new = original_new
      end)
      local cfg = config()
      local state = Stores.new()
      state.config = cfg
      local service = {
        has_feature = function()
          return false
        end,
        request = function() end,
      }
      local events = {}
      local connection = Connection.new({
        config = function()
          return cfg
        end,
        resolve_cwd = function()
          return "/tmp/project"
        end,
        state = function()
          return state
        end,
        generation = function()
          return 0
        end,
        reset_operations = function() end,
        on_event = function(name, payload, client)
          events[#events + 1] = { name = name, payload = payload, client = client }
        end,
        notify = function() end,
        on_changed = function() end,
        on_ready = function() end,
        on_start_failed = function() end,
        runtime_lost = function() end,
        reset_permissions = function() end,
        stop_animation = function() end,
        interactions = function() end,
        on_render = function() end,
        store = function()
          return nil
        end,
        service = service,
      })
      local first
      connection:ensure_agent_client("codex", "/tmp/project", function(ok, client)
        t.truthy(ok)
        first = client
      end)
      t.truthy(vim.wait(1000, function()
        return first ~= nil
      end, 10))
      t.eq(1, #created)
      t.eq("codex", created[1].agent_id)
      t.eq(first, state.conn.client)
      t.eq(first, state.conn.clients["codex\0/tmp/project"])
      local again
      connection:ensure_agent_client("codex", "/tmp/project", function(ok, client)
        again = client
      end)
      t.eq(first, again, "the pooled client is reused without another attach")
      t.eq(1, #created)

      local second
      connection:ensure_agent_client("claude", "/tmp/project", function(ok, client)
        second = client
      end)
      t.truthy(vim.wait(1000, function()
        return second ~= nil
      end, 10))
      t.eq(2, #created)
      t.eq("claude", created[2].agent_id)
      t.truthy(second ~= first)
      t.eq(second, state.conn.client, "the newly attached agent becomes active")
      t.eq(first, state.conn.clients["codex\0/tmp/project"], "the previous agent stays warm")
      t.eq(0, created[1].left + created[1].stopped)

      -- Background client events must not reach the active panel handler.
      state.view.threads = {
        on_background_event = function(_, client, name, payload)
          events[#events + 1] = { background = true, client = client, name = name, payload = payload }
        end,
      }
      created[1].handler("session_update", { sessionId = "ses_x" })
      local last_event = events[#events]
      t.truthy(last_event.background)
      t.eq(first, last_event.client)
      t.eq("ses_x", last_event.payload.sessionId)

      connection:terminate()
      t.eq(1, created[1].left)
      t.eq(1, created[2].left)
      t.eq({}, state.conn.clients)
    end)

    t.it("opens bound threads from :Ade agents <CR> and creates a Draft Thread with n", function()
      local RunningAgents = require("ade.app.running_agents")
      local h = harness()
      local opened_thread, focused = {}, {}
      local app = RunningAgents.new({
        state = function()
          return h.state
        end,
        config = function()
          return h.config
        end,
        notify = function() end,
        presenter = {},
        resolve_cwd = function()
          return "/tmp/project"
        end,
        focus = function(row)
          focused[#focused + 1] = row
        end,
        open_thread = function(thread_id, row)
          opened_thread[#opened_thread + 1] = { id = thread_id, row = row }
        end,
        new_session = function(opts)
          return h.flow.new_session_target and h.flow:new_session_target(opts)
        end,
        open_installer = function() end,
      })
      local row = {
        instance = "i1",
        agent = "codex",
        cwd = "/tmp/project",
        threads = { "th_bound" },
      }
      app:focus_row(row)
      t.eq(1, #opened_thread)
      t.eq("th_bound", opened_thread[1].id)
      t.truthy(row == opened_thread[1].row)
      app:new_chat(row)
      local draft = h.state.sess.current
      t.truthy(draft and draft.draft_thread)
      t.eq("codex", draft.agent_name)
      t.eq("/tmp/project", draft.cwd)
      t.eq(0, #h.connection.requests, "n creates the draft without any RPC")
      t.eq(0, #focused)
    end)
  end)
end
