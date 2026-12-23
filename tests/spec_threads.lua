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
      ensure_agent_client = function(_, agent, cwd, cb, ensure_opts)
        local client = clients[agent]
        if not client then
          cb(false, nil, "no client for " .. agent)
          return nil
        end
        state.conn.clients[agent .. "\0" .. cwd] = client
        if not (type(ensure_opts) == "table" and ensure_opts.activate == false) then
          state.conn.client = client
          state.conn.phase = "ready"
        end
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
      capability_client_for = function(session)
        return threads:client_for(session, true)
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
      local divider_line = ui_blocks.render_block(switch_blocks[1], ctx)[1]
      t.match("Switched to codex %(m2%) · synced 1 turns", divider_line.text)
      local divider_groups = {}
      for _, seg in ipairs(divider_line.segments or {}) do
        divider_groups[seg.group] = true
      end
      t.truthy(divider_groups.AdeThreadSwitchIcon)
      t.truthy(divider_groups.AdeThreadSwitchMuted)
      t.truthy(divider_groups.AdeThreadSwitchAccent)
      local handoff_closed_line = ui_blocks.render_block(handoff_blocks[1], ctx)[1]
      t.match("context handoff: turns 1–1 %(3%.1 KB%)", handoff_closed_line.text)
      local closed_groups = {}
      for _, seg in ipairs(handoff_closed_line.segments or {}) do
        closed_groups[seg.group] = true
      end
      t.truthy(closed_groups.AdeWorkSummaryChevron)
      t.truthy(closed_groups.AdeThreadHandoffMuted)
      t.truthy(closed_groups.AdeThreadHandoffMeta)
      handoff_blocks[1].expanded = true
      local handoff_open_lines = ui_blocks.render_block(handoff_blocks[1], ctx)
      local handoff_open = table.concat(
        vim.tbl_map(function(line)
          return line.text
        end, handoff_open_lines),
        "\n"
      )
      t.match("transcript%.md", handoff_open)
      t.match("Truncated: yes", handoff_open)
      t.match("Mode: build", handoff_open)
      local open_groups = {}
      for _, line in ipairs(handoff_open_lines) do
        for _, seg in ipairs(line.segments or {}) do
          open_groups[seg.group] = true
        end
      end
      t.truthy(open_groups.AdeWorkSummaryChevronExpanded)
      t.truthy(open_groups.AdeNoticeWarn)
      t.truthy(open_groups.AdeLink)
    end)

    t.it("waits for a newly attached client to become ready before using it", function()
      local h = harness()
      local codex = h.clients.codex
      local ready = false
      codex.is_ready = function()
        return ready
      end
      h.state.conn.service.ensure_agent_client = function(_, agent, cwd, cb)
        h.state.conn.clients[agent .. "\0" .. cwd] = codex
        vim.defer_fn(function()
          ready = true
          cb(true, codex)
        end, 10)
        return codex
      end
      local result
      require("ade.async").run(function()
        local ok, client = h.threads:ensure_client("codex", "/tmp/project")
        result = { ok = ok, client = client }
      end)
      t.truthy(vim.wait(1000, function()
        return result ~= nil
      end, 10))
      t.truthy(result.ok)
      t.eq(codex, result.client)
      t.eq(true, ready, "ensure_client must not complete before the returned client is ready")
    end)

    t.it("records a promoted Draft Thread id in last_sessions", function()
      local last_sessions = require("ade.storage.last_sessions")
      local h = harness()
      h.connection.handlers["thread.create"] = function(params)
        return true,
          {
            thread = {
              thread_id = "th_promoted",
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
      h.connection.handlers["thread.bind_session"] = bind_handler()
      h.connection.handlers["thread.prepare_turn"] = function(params)
        return true,
          {
            turn_no = 1,
            prompt_blocks = vim.deepcopy(params.user_blocks or {}),
            handoff = nil,
          }
      end
      h.connection.handlers["models.cached"] = function()
        return true, { agents = {} }
      end
      h.threads:new_draft({ agent = "alpha" })
      local session = h.state.sess.current
      t.eq(nil, last_sessions.get("alpha", "/tmp/project"))
      t.truthy(h.prompts:send(session, "first question", nil))
      t.eq("th_promoted", session.thread_id)
      t.eq("th_promoted", last_sessions.get("alpha", "/tmp/project"))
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
      codex.on_load = function(_, id)
        t.truthy(h.threads:is_silent_recovery(id))
        t.truthy((codex.suppress_replay_sessions or {})[id] ~= nil and (codex.suppress_replay_sessions or {})[id] > 0)
        h.events:dispatch("session_update", {
          sessionId = id,
          update = { sessionUpdate = "agent_message_chunk", content = { type = "text", text = "replayed duplicate" } },
        })
        return true, { configOptions = config_options("m1", "low") }
      end
      t.truthy(h.prompts:send(session, "load me", nil))
      t.eq(0, #codex:calls_of("resume_session"))
      t.eq(1, #codex:calls_of("load_session"))
      t.eq(nil, codex:calls_of("load_session")[1].opts)
      t.eq(0, #codex:calls_of("new_session"))
      t.eq(false, binds[1].reset_sync)
      t.eq("ses_B", prepares[1].acp_session_id)
      t.eq(2, session.last_synced_turn)
      for _, block in ipairs(session.blocks) do
        t.falsy(block.text and block.text:find("replayed duplicate", 1, true), "replayed updates must be dropped")
      end
      t.eq(nil, (codex.suppress_replay_sessions or {})["ses_B"])
      t.eq(false, h.threads:is_silent_recovery("ses_B"))
    end)

    t.it("keeps silent session/load suppression per session and off the wire", function()
      local Client = require("ade.protocol.client")
      local inbound = {}
      local client = Client.new({
        agent = {},
        cwd = "/tmp",
        client_capabilities = {},
        on_event = function(name, payload)
          if name == "session_update" then
            inbound[#inbound + 1] = payload
          end
        end,
      })
      local handlers = {}
      client.rpc = {
        on_notification = function(_, method, fn)
          handlers[method] = fn
        end,
        on_request = function() end,
      }
      client:install_handlers()
      local captured
      client.request = function(_, method, params)
        captured = { method = method, params = params }
        return true, {}
      end
      client:load_session("ses_B", "/tmp", nil, { silent_recovery = true })
      t.eq("session/load", captured.method)
      t.eq(nil, captured.params.silent_recovery)

      client:suppress_replay("ses_B")
      t.eq(1, client.suppress_replay_sessions["ses_B"])
      local update = { sessionUpdate = "agent_message_chunk", content = { type = "text", text = "x" } }
      handlers["session/update"]({ sessionId = "ses_B", update = update })
      t.eq(0, #inbound, "the recovering session's replayed updates are dropped")
      handlers["session/update"]({ sessionId = "ses_sibling", update = update })
      t.eq(1, #inbound, "a sibling session on the same pooled client keeps streaming")
      t.eq("ses_sibling", inbound[1].sessionId)

      client:suppress_replay("ses_B")
      client:unsuppress_replay("ses_B")
      t.eq(1, client.suppress_replay_sessions["ses_B"])
      handlers["session/update"]({ sessionId = "ses_B", update = update })
      t.eq(1, #inbound)
      client:unsuppress_replay("ses_B")
      t.eq(nil, client.suppress_replay_sessions["ses_B"])
      handlers["session/update"]({ sessionId = "ses_B", update = update })
      t.eq(2, #inbound)
      handlers["session/update"]({ update = update })
      t.eq(3, #inbound, "updates without a sessionId are not suppressed")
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
      legacy:append({
        id = "tool:tc-1",
        kind = "tool",
        title = "Read file",
        name = "read",
        tool_kind = "read",
        status = "completed",
        raw_input = { path = "a.txt" },
      })
      legacy:append({
        id = "plan:1",
        kind = "plan",
        text = "",
        entries = { { content = "step one", status = "pending" } },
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
              { agent = "alpha", acp_session_id = "ses_legacy", last_synced_turn = 1 },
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
      t.eq(1, #promote_calls[1].seed_turns, "all blocks belong to one seeded turn")
      local seed = promote_calls[1].seed_turns[1]
      t.eq("old question", seed.user)
      t.eq("old question", seed.user_blocks[1].text)
      t.eq("old answer", seed.assistant)
      t.eq("old answer", seed.assistant_text)
      local saw_tool, saw_plan = false, false
      for _, update in ipairs(seed.updates or {}) do
        if update.sessionUpdate == "tool_call" then
          saw_tool = update.toolCallId == "tc-1" and update.title == "Read file" and update.status == "completed"
        elseif update.sessionUpdate == "plan" then
          saw_plan = update.entries and update.entries[1] and update.entries[1].content == "step one"
        end
      end
      t.truthy(saw_tool, "seed updates preserve tool calls")
      t.truthy(saw_plan, "seed updates preserve plans")
      t.eq("ses_legacy", legacy.thread_bindings.alpha.acp_session_id)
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
          kind = 5,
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
          kind = 1,
          message = notification_update("session/update", {
            sessionId = "ses_A",
            update = {
              sessionUpdate = "user_message_chunk",
              messageId = "ade-thread-1-0",
              content = { type = "text", text = "first" },
            },
          }),
        },
        {
          seq = 3,
          turn_no = 1,
          agent = "alpha",
          kind = 1,
          message = notification_update("session/update", {
            sessionId = "ses_A",
            update = { sessionUpdate = "agent_message_chunk", content = { type = "text", text = "A says" } },
          }),
        },
        {
          seq = 4,
          turn_no = 2,
          agent = "codex",
          kind = 5,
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
          kind = 1,
          message = notification_update("session/update", {
            sessionId = "ses_B",
            update = {
              sessionUpdate = "user_message_chunk",
              messageId = "ade-thread-2-0",
              content = { type = "text", text = "handoff prompt" },
            },
          }),
        },
        {
          seq = 6,
          turn_no = 2,
          agent = "codex",
          kind = 1,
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
      local user_texts = {}
      for _, block in ipairs(session.blocks) do
        if block.kind == "user" then
          user_texts[#user_texts + 1] = block.text
        end
      end
      t.eq({ "first", "handoff prompt" }, user_texts, "replayed synthetic handoff user chunks are kept")

      local before_blocks = #session.blocks
      h.connection:emit("thread.event", {
        thread_id = "th_open",
        seq = 7,
        turn_no = 3,
        agent = "claude",
        kind = 5,
        message = notification_update("_ade/thread_turn_start", {
          thread_id = "th_open",
          turn_no = 3,
          agent = "claude",
          model = "m3",
          handoff = { from_turn = 2, to_turn = 2, bytes = 256, truncated = false },
        }),
      })
      h.connection:emit("thread.event", {
        thread_id = "th_open",
        seq = 8,
        turn_no = 3,
        agent = "claude",
        kind = 1,
        message = notification_update("session/update", {
          sessionId = "ses_C",
          update = {
            sessionUpdate = "user_message_chunk",
            messageId = "ade-thread-3-0",
            content = { type = "text", text = "live synthetic" },
          },
        }),
      })
      t.truthy(session.suppress_user_echo)
      h.events:dispatch("session_update", {
        sessionId = session.id,
        update = {
          sessionUpdate = "user_message_chunk",
          content = { type = "text", text = "live echo" },
        },
      })
      h.connection:emit("thread.event", {
        thread_id = "th_open",
        seq = 9,
        turn_no = 3,
        agent = "claude",
        kind = 1,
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
      local live_user_texts = {}
      for _, block in ipairs(session.blocks) do
        if block.kind == "user" then
          live_user_texts[#live_user_texts + 1] = block.text
        end
      end
      t.eq({ "first", "handoff prompt", "live synthetic" }, live_user_texts)
      t.truthy(h.rendered() > 0)
    end)

    t.it("normalizes array bindings and recovers A -> B -> A after thread.open", function()
      local ServiceThreads = require("ade.service.threads")
      local created_value
      ServiceThreads.create({
        request = function(_, _, _, cb)
          cb(true, {
            thread = { thread_id = "th_create" },
            bindings = { { agent = "claude", acp_session_id = "ses_cl", last_synced_turn = 0 } },
          })
        end,
      }, { agent = "claude" }, function(_, value)
        created_value = value
      end)
      t.eq("ses_cl", created_value.bindings.claude.acp_session_id)

      local h = harness()
      local binding_map = {
        alpha = { agent = "alpha", last_synced_turn = 2 },
        codex = { agent = "codex", last_synced_turn = 2 },
      }
      local prepare_calls, select_calls = {}, {}
      h.connection.handlers["thread.open"] = function()
        return true,
          {
            thread = {
              thread_id = "th_aba",
              cwd = "/tmp/project",
              title = "ABA",
              active_agent = "alpha",
              active_model = "m1",
              active_thinking = "low",
              active_mode = "build",
              turn_seq = 2,
              agents_used = { "alpha", "codex" },
              updated_at = 1,
            },
            bindings = {
              { agent = "alpha", acp_session_id = "ses_A", last_synced_turn = 2 },
              { agent = "codex", acp_session_id = "ses_B", last_synced_turn = 2 },
            },
            events = {},
            last_seq = 0,
          }
      end
      h.connection.handlers["thread.bind_session"] = bind_handler()
      h.connection.handlers["thread.select_target"] = function(params)
        select_calls[#select_calls + 1] = params
        return true,
          {
            thread = {
              thread_id = "th_aba",
              active_agent = params.agent,
              active_model = params.model or "m1",
              active_thinking = params.thinking or "low",
              turn_seq = 2,
            },
            binding = vim.deepcopy(binding_map[params.agent]),
            pending_handoff = { from_turn = 1, to_turn = 2, turn_count = 2 },
          }
      end
      h.connection.handlers["thread.prepare_turn"] = function(params)
        prepare_calls[#prepare_calls + 1] = params
        local turn_no = 2 + #prepare_calls
        local handoff = #prepare_calls > 1 and { from_turn = 1, to_turn = 2, turn_count = 2 } or nil
        return true,
          {
            turn_no = turn_no,
            prompt_blocks = vim.deepcopy(params.user_blocks or {}),
            handoff = handoff,
          }
      end
      h.connection.handlers["models.cached"] = function()
        return true, { agents = {} }
      end
      local alpha, codex = h.clients.alpha, h.clients.codex
      alpha.on_resume = function()
        return true, { configOptions = config_options("m1", "low") }
      end
      codex.on_resume = function()
        return true, { configOptions = config_options("m2", "high") }
      end
      t.truthy(h.threads:open_thread("th_aba", { cwd = "/tmp/project" }))
      local session = h.state.sess.current
      t.eq("ses_A", session.thread_bindings.alpha and session.thread_bindings.alpha.acp_session_id)
      t.eq("ses_B", session.thread_bindings.codex and session.thread_bindings.codex.acp_session_id)

      t.truthy(h.prompts:send(session, "turn a1", nil))
      t.truthy(h.threads:switch_agent("codex", { model = "m2", thinking = "high" }))
      t.eq("codex", select_calls[1].agent)
      t.truthy(h.prompts:send(session, "turn b", nil))
      -- Simulate the alpha process having exited between turns: recovery must
      -- come from the binding loaded by thread.open, not from live state.
      h.threads.live_sessions[h.clients.alpha] = nil
      t.truthy(h.threads:switch_agent("alpha", { model = "m1", thinking = "low" }))
      t.eq("alpha", select_calls[2].agent)
      t.truthy(h.prompts:send(session, "turn a2", nil))

      local alpha_resumes = alpha:calls_of("resume_session")
      local codex_resumes = codex:calls_of("resume_session")
      t.eq(2, #alpha_resumes)
      t.eq("ses_A", alpha_resumes[1].id)
      t.eq("ses_A", alpha_resumes[2].id)
      t.eq(1, #codex_resumes)
      t.eq("ses_B", codex_resumes[1].id)
      t.eq(0, #alpha:calls_of("new_session"))
      t.eq(0, #codex:calls_of("new_session"))
    end)

    t.it("orders live switch/handoff before the user block and rolls back on immediate prompt failure", function()
      local h = harness()
      h.threads:new_draft({ agent = "alpha" })
      local session = h.state.sess.current
      local prepare_n = 0
      h.connection.handlers["thread.create"] = function(params)
        return true,
          {
            thread = {
              thread_id = "th_order",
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
      h.connection.handlers["thread.bind_session"] = bind_handler()
      h.connection.handlers["thread.select_target"] = function(params)
        return true,
          {
            thread = {
              thread_id = "th_order",
              active_agent = params.agent,
              active_model = params.model,
              active_thinking = params.thinking,
              turn_seq = 1,
            },
            binding = { agent = params.agent },
            pending_handoff = { from_turn = 1, to_turn = 1, turn_count = 1 },
          }
      end
      h.connection.handlers["thread.prepare_turn"] = function(params)
        prepare_n = prepare_n + 1
        if params.agent == "alpha" then
          return true,
            {
              turn_no = 1,
              prompt_blocks = vim.deepcopy(params.user_blocks or {}),
              handoff = nil,
            }
        end
        return true,
          {
            turn_no = 2,
            prompt_blocks = vim.deepcopy(params.user_blocks or {}),
            handoff = { from_turn = 1, to_turn = 1, bytes = 512, truncated = false },
          }
      end
      h.connection.handlers["models.cached"] = function()
        return true, { agents = {} }
      end

      t.truthy(h.prompts:send(session, "first question", nil))
      t.truthy(h.threads:switch_agent("codex", { model = "m2", thinking = "high" }))
      local pending_before = session.pending_handoff
      t.truthy(pending_before)
      local codex = h.clients.codex
      codex.on_prompt = function()
        return false, { code = -32000, message = "authentication required" }
      end
      h.prompts:send(session, "failed question", nil)

      local function kinds()
        local out = {}
        for _, block in ipairs(session.blocks) do
          out[#out + 1] = block.kind
        end
        return out
      end
      local after_failure = kinds()
      t.falsy(vim.tbl_contains(after_failure, "agent_switch"), "failed prompt rolls back the switch divider")
      t.falsy(vim.tbl_contains(after_failure, "handoff"), "failed prompt rolls back the handoff block")
      t.eq("alpha", session.turn_agent)
      t.eq(1, session.thread_turn_seq)
      t.eq(pending_before, session.pending_handoff)
      t.falsy(session.suppress_user_echo)
      t.eq(nil, session.active_turn_handoff)
      t.eq({ "alpha" }, session.agents_used)

      codex.on_prompt = function(_, _, _)
        h.events:dispatch("session_update", {
          sessionId = "ses_codex",
          update = { sessionUpdate = "agent_message_chunk", content = { type = "text", text = "B reply" } },
        })
        return true, { stopReason = "end_turn" }
      end
      t.truthy(h.prompts:send(session, "retry question", nil))
      local last_switch, last_handoff, last_user, last_agent = 0, 0, 0, 0
      for index, block in ipairs(session.blocks) do
        if block.kind == "agent_switch" then
          last_switch = index
        elseif block.kind == "handoff" then
          last_handoff = index
        elseif block.kind == "user" then
          last_user = index
        elseif block.kind == "agent" then
          last_agent = index
        end
      end
      t.truthy(last_switch > 0)
      t.truthy(last_handoff > 0)
      t.truthy(last_agent > last_user)
      t.truthy(last_handoff < last_user)
      t.truthy(last_switch < last_handoff)
      local switch_count, handoff_count = 0, 0
      for _, block in ipairs(session.blocks) do
        if block.kind == "agent_switch" then
          switch_count = switch_count + 1
        elseif block.kind == "handoff" then
          handoff_count = handoff_count + 1
        end
      end
      t.eq(1, switch_count)
      t.eq(1, handoff_count)
      t.eq("codex", session.turn_agent)
      t.eq(2, session.thread_turn_seq)
    end)

    t.it("aborts a prepared thread turn when the local prompt path throws before transmit", function()
      local h = harness()
      h.threads:new_draft({ agent = "alpha" })
      local session = h.state.sess.current
      local aborts = {}
      h.connection.handlers["thread.create"] = function(params)
        return true,
          {
            thread = {
              thread_id = "th_abort",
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
      h.connection.handlers["thread.bind_session"] = bind_handler()
      h.connection.handlers["thread.select_target"] = function(params)
        return true,
          {
            thread = {
              thread_id = "th_abort",
              active_agent = params.agent,
              active_model = params.model,
              active_thinking = params.thinking,
              turn_seq = 1,
            },
            binding = { agent = params.agent },
            pending_handoff = { from_turn = 1, to_turn = 1, turn_count = 1 },
          }
      end
      h.connection.handlers["thread.prepare_turn"] = function(params)
        if params.agent == "alpha" then
          return true, { turn_no = 1, prompt_blocks = vim.deepcopy(params.user_blocks or {}), handoff = nil }
        end
        return true,
          {
            turn_no = 2,
            prompt_blocks = vim.deepcopy(params.user_blocks or {}),
            handoff = { from_turn = 1, to_turn = 1, bytes = 512, truncated = false },
          }
      end
      h.connection.handlers["thread.abort_prepared"] = function(params)
        aborts[#aborts + 1] = params
        return true, {}
      end
      h.connection.handlers["models.cached"] = function()
        return true, { agents = {} }
      end

      t.truthy(h.prompts:send(session, "first question", nil))
      t.truthy(h.threads:switch_agent("codex", { model = "m2", thinking = "high" }))
      h.clients.codex.on_prompt = function()
        error("local failure before transmit")
      end
      h.prompts:send(session, "second question", nil)
      t.eq(1, #aborts)
      t.eq("th_abort", aborts[1].thread_id)
      t.eq(2, aborts[1].turn_no)
      for _, block in ipairs(session.blocks) do
        t.truthy(block.kind ~= "agent_switch" and block.kind ~= "handoff")
      end
      t.eq("alpha", session.turn_agent)
      t.eq(1, session.thread_turn_seq)
      t.falsy(session.suppress_user_echo)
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

    t.it("keeps warm_agent off the active connection and settles dead background clients", function()
      local h = harness()
      local active = h.clients.alpha
      h.state.conn.client = active
      h.state.conn.phase = "ready"
      h.state.conn.clients["alpha\0/tmp/project"] = active
      h.threads:warm_agent("codex", "/tmp/project")
      t.eq(active, h.state.conn.client, "a background warm must not replace the active client")
      t.eq("ready", h.state.conn.phase)
      t.eq(h.clients.codex, h.state.conn.clients["codex\0/tmp/project"])

      local bg = h.state.sess.runtime:create("thread-bg", "/tmp/project", {})
      bg.cwd = "/tmp/project"
      bg.thread_id = "th_bg"
      bg.draft_thread = false
      bg.agent_name = "codex"
      bg.profile = Agents.get(h.config.agents.codex, "codex")
      bg.thread_bindings = {
        codex = { agent = "codex", acp_session_id = "ses_bg", last_synced_turn = 0 },
      }
      bg.acp_session_id = "ses_bg"
      bg.acp_agent = "codex"
      bg.status = "running"
      bg.suppress_user_echo = true
      bg.active_turn_handoff = { from_turn = 1, to_turn = 1 }
      local cancelled = false
      bg.prompt_task = {
        cancel = function()
          cancelled = true
        end,
      }
      h.clients.codex.sessions = { "ses_bg" }
      h.threads:on_background_event(h.clients.codex, "exit", {})
      t.eq(nil, h.state.conn.clients["codex\0/tmp/project"], "the dead background client is evicted")
      t.eq(active, h.state.conn.client)
      t.eq("idle", bg.status)
      t.eq(nil, bg.prompt_task)
      t.eq(nil, bg.suppress_user_echo)
      t.eq(nil, bg.active_turn_handoff)
      t.truthy(cancelled)
      t.match("Background turn in codex failed", h.notifications[#h.notifications].message)
    end)

    t.it("registers the initial connect client and rejects stale attaches", function()
      local Connection = require("ade.app.connection")
      local client_mod = require("ade.protocol.client")
      local original_new = client_mod.new
      local created = {}
      local pending_start = false
      local start_waiters = {}
      client_mod.new = function(opts)
        local c = {
          agent_id = opts.agent_id,
          cwd = opts.cwd,
          generation = 1,
          left = 0,
          stopped = 0,
          ready = false,
          handler = opts.on_event,
        }
        function c:is_ready()
          return self.ready
        end
        function c:start(cb)
          if pending_start then
            start_waiters[#start_waiters + 1] = cb
            return
          end
          self.ready = true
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
      local cfg = config({
        backend = "direct",
        agents = {
          alpha = { command = "alpha", args = {}, profile = "generic", source = "external" },
          codex = { command = "codex", args = {}, profile = "codex", source = "external" },
        },
      })
      local state = Stores.new()
      state.config = cfg
      local current_generation = 0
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
          return current_generation
        end,
        reset_operations = function() end,
        on_event = function() end,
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
        service = {
          has_feature = function()
            return false
          end,
          request = function() end,
        },
      })
      connection:connect()
      t.eq(1, #created)
      t.eq(created[1], state.conn.client)
      t.eq(created[1], state.conn.clients["alpha\0/tmp/project"], "the connect client is in the pool")

      pending_start = true
      local attach_ok, attach_client, attach_err = nil, nil, nil
      local stale = connection:ensure_agent_client("codex", "/tmp/project", function(ok, client, err)
        attach_ok, attach_client, attach_err = ok, client, err
      end)
      t.truthy(stale)
      t.eq(2, #created)
      current_generation = 1
      t.eq(1, #start_waiters)
      start_waiters[1](true, nil)
      t.truthy(vim.wait(1000, function()
        return attach_ok ~= nil
      end, 10))
      t.eq(false, attach_ok)
      t.eq(nil, attach_client)
      t.match("connection changed", attach_err)
      t.eq(created[1], state.conn.client, "a stale attach cannot replace the active client")
      t.eq(nil, state.conn.clients["codex\0/tmp/project"])
      t.eq(1, stale.left, "the stale client is released")
    end)

    t.it("disposes pooled non-active clients when setup reconfigures", function()
      local controller = require("ade.controller")
      local setup_cfg = {
        backend = "service",
        agent = "alpha",
        ui = { icons = false },
        agents = {
          alpha = { command = "alpha", args = {}, profile = "generic" },
          codex = { command = "codex", args = {}, profile = "codex" },
        },
      }
      controller.setup(vim.deepcopy(setup_cfg), { discard_queued = true })
      local S = controller.state()
      local active = { left = 0 }
      function active:leave()
        self.left = self.left + 1
      end
      local pooled = { left = 0 }
      function pooled:leave()
        self.left = self.left + 1
      end
      S.conn.client = active
      S.conn.clients = {
        ["alpha\0/tmp/project"] = active,
        ["codex\0/tmp/project"] = pooled,
      }
      S.conn.service.terminate = function() end
      controller.setup(vim.deepcopy(setup_cfg), { discard_queued = true })
      t.eq(1, active.left)
      t.eq(1, pooled.left, "pooled clients are disposed before the pool table is cleared")
      t.eq({}, controller.state().conn.clients)
    end)

    t.it("marks shared-thread tool blocks awaiting when interactions resolve by ACP session id", function()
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
      local session = S.sess.runtime:create("thread-interactions", "/tmp/project", {})
      session.agent_name = "codex"
      session.profile = Agents.get(S.config.agents.codex, "codex")
      session.acp_session_id = "ses_thread_B"
      session.thread_bindings = {
        codex = { agent = "codex", acp_session_id = "ses_thread_B", last_synced_turn = 0 },
      }
      session:configure({ configOptions = config_options("m1", "low") })
      reducer.apply(session, {
        sessionUpdate = "tool_call",
        toolCallId = "tc_shared",
        title = "Read file",
        status = "in_progress",
      })
      S.sess.current = session
      local interactions = S.view.interactions
      interactions.policies = {}
      interactions.presenters = {
        elicitation = {
          present = function()
            return true
          end,
          dismiss = function() end,
        },
      }
      local responded = false
      local interaction = interactions:open("elicitation", {
        sessionId = "ses_thread_B",
        toolCallId = "tc_shared",
        elicitationId = "e1",
      }, function()
        responded = true
      end, 42)
      local block = session.tools["tc_shared"]
      t.truthy(block)
      t.eq("answer", block.awaiting)
      t.eq(interaction.id, block.interaction_id)
      t.truthy(interactions:answer(interaction.id, { action = "accept" }))
      t.eq(nil, block.awaiting)
      t.eq(nil, block.interaction_id)
      t.truthy(responded)
    end)

    t.it("never saves draft ids and restores shared threads through thread.open", function()
      local last_sessions = require("ade.storage.last_sessions")
      local Restore = require("ade.app.restore")
      local Window = require("ade.app.window")
      local cwd = string.format("/tmp/opencode/ade-thread-restore-%d-%d", vim.uv.os_getpid(), math.random(1, 1000000))
      vim.fn.mkdir(cwd, "p", 448)
      t.cleanup(function()
        vim.fn.delete(cwd, "rf")
      end)

      local state = {
        conn = { phase = "ready", client = { created = true } },
        sess = { current = nil, runtime = { select = function() end } },
        view = {},
      }
      local window = Window.new({
        state = function()
          return state
        end,
        config = function()
          return config({ service = { restore_on_restart = true } })
        end,
        actions = {},
        refresh_chrome = function() end,
        prune_sessions = function() end,
      })
      window:select_session({ id = "draft-alpha-1", draft_thread = true, cwd = cwd, status = "idle", queue = {} })
      t.eq(nil, last_sessions.get("alpha", cwd), "a Draft Thread is never persisted")
      window:select_session({ id = "draft-alpha-2", cwd = cwd, status = "idle", queue = {} })
      t.eq(nil, last_sessions.get("alpha", cwd), "a draft-* id is never persisted even without the flag")
      window:select_session({
        id = "th_saved",
        thread_id = "th_saved",
        cwd = cwd,
        status = "idle",
        queue = {},
      })
      t.eq("th_saved", last_sessions.get("alpha", cwd), "a persisted Shared Thread records its thread id")
      last_sessions.forget("alpha", cwd, "th_saved")

      -- A stale draft pointer from an older version is forgotten and never
      -- passed to session/load on restart.
      last_sessions.set("alpha", cwd, "draft-alpha-9")
      local loaded, created, notes = {}, 0, {}
      local restore = Restore.new({
        config = function()
          return config()
        end,
        cwd = function()
          return cwd
        end,
        supported = function()
          return true
        end,
        load = function(id)
          loaded[#loaded + 1] = id
        end,
        create = function()
          created = created + 1
        end,
        notify = function(message)
          notes[#notes + 1] = message
        end,
      })
      t.falsy(restore:after_ready({ created = true, sessions = {} }))
      t.eq({}, loaded, "a stale draft pointer must not reach session/load")
      t.eq(0, created)
      t.eq(nil, last_sessions.get("alpha", cwd), "the stale draft pointer is forgotten")

      -- A persisted th_* id restores through thread.open, not ACP load.
      last_sessions.set("alpha", cwd, "th_live")
      local opened, loaded2, created2, notes2 = nil, {}, 0, {}
      local restore_thread = Restore.new({
        config = function()
          return config()
        end,
        cwd = function()
          return cwd
        end,
        supported = function()
          return false
        end,
        load = function(id)
          loaded2[#loaded2 + 1] = id
        end,
        create = function()
          created2 = created2 + 1
        end,
        notify = function(message)
          notes2[#notes2 + 1] = message
        end,
        threads = function()
          return {
            is_enabled = function()
              return true
            end,
            open_thread = function(_, id, opts, cb)
              opened = { id = id, opts = opts }
              if cb then
                cb(true, { id = id })
              end
              return true
            end,
          }
        end,
      })
      t.truthy(restore_thread:after_ready({ created = true, sessions = {} }))
      t.truthy(opened)
      t.eq("th_live", opened.id)
      t.eq(cwd, opened.opts.cwd)
      t.eq({}, loaded2, "a Shared Thread must not go through ACP session/load")
      t.eq(0, created2)
      t.match("restored session th_live", table.concat(notes2, "\n"))

      -- A missing thread (-32080) is forgotten and falls back to a fresh Draft Thread.
      last_sessions.set("alpha", cwd, "th_gone")
      local missing_id, loaded3, created3, notes3 = nil, {}, 0, {}
      local restore_missing = Restore.new({
        config = function()
          return config()
        end,
        cwd = function()
          return cwd
        end,
        supported = function()
          return true
        end,
        load = function(id)
          loaded3[#loaded3 + 1] = id
        end,
        create = function()
          created3 = created3 + 1
        end,
        notify = function(message)
          notes3[#notes3 + 1] = message
        end,
        threads = function()
          return {
            is_enabled = function()
              return true
            end,
            open_thread = function(_, id, _, cb)
              missing_id = id
              if cb then
                cb(false, { code = -32080, message = "unknown thread" })
              end
              return true
            end,
          }
        end,
      })
      t.truthy(restore_missing:after_ready({ created = true, sessions = {} }))
      t.eq("th_gone", missing_id)
      t.eq({}, loaded3)
      t.eq(nil, last_sessions.get("alpha", cwd), "a missing Shared Thread pointer is forgotten")
      t.eq(1, created3, "a missing thread falls back to a fresh Draft Thread")
      t.match("no longer exists", table.concat(notes3, "\n"))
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
