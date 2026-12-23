-- Wave 1: unified Agent + Model + Thinking switcher and the models service
-- helpers.
return function(t)
  local ModelSwitcher = require("ade.app.model_switcher")
  local ServiceModels = require("ade.service.models")
  local recent_models = require("ade.storage.recent_models")

  local function control(id, category, current, options, name)
    return {
      id = id,
      name = name,
      category = category,
      kind = "select",
      current = current,
      options = options or {},
      source = "config",
    }
  end

  local function session_for(agent, controls)
    return {
      id = "s1",
      agent_name = agent,
      controls = controls or {
        model = control("model", "model", "m1", {}),
        thinking = control("thinking", "thought_level", "low", {}),
        extras = {},
      },
      refresh_controls = function() end,
    }
  end

  local function config_options(model_options, current_model, thinking_options, current_thinking)
    local out = {
      {
        id = "model",
        name = "Model",
        category = "model",
        type = "select",
        currentValue = current_model,
        options = model_options,
      },
    }
    if thinking_options then
      out[#out + 1] = {
        id = "thinking",
        name = "Thinking",
        category = "thought_level",
        type = "select",
        currentValue = current_thinking,
        options = thinking_options,
      }
    end
    return out
  end

  local function entry_for(agent, options, variants)
    return {
      agent = agent,
      config_options = options,
      model_variants = variants,
      source = "probe",
      updated_at = 1,
    }
  end

  local function alpha_entry()
    return entry_for(
      "alpha",
      config_options(
        {
          { value = "m1", name = "Alpha One" },
          { value = "m2", name = "Alpha Two" },
        },
        "m1",
        {
          { value = "low", name = "Low" },
          { value = "medium", name = "Medium" },
        },
        "low"
      )
    )
  end

  local function claude_entry()
    return entry_for(
      "claude",
      config_options(
        {
          { value = "c1", name = "Claude Beta" },
          { value = "c2", name = "Gamma Model" },
        },
        "c1",
        {
          { value = "low", name = "Low" },
          { value = "high", name = "High" },
        },
        "low"
      )
    )
  end

  local function fake_connection(opts)
    opts = opts or {}
    local connection = {
      requests = {},
      listeners = {},
      features = opts.features or { models = true },
      ensure_ok = opts.ensure_ok ~= false,
      ensure_pending = opts.ensure_pending == true,
      hellos = {},
    }
    function connection:ensure(cb)
      if self.ensure_pending then
        self.ensure_cb = cb
        return
      end
      cb(self.ensure_ok, self.ensure_ok and nil or "the service is unavailable")
    end
    function connection:has_feature(name)
      return self.features[name] == true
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
    function connection:subscriber_count(method)
      local count = 0
      for _ in pairs(self.listeners[method] or {}) do
        count = count + 1
      end
      return count
    end
    function connection:on_hello(channel, fn)
      self.hellos[channel] = fn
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

  local function with_recent_dir(fn)
    local original = recent_models.dir
    local dir = string.format("/tmp/opencode/ade-switcher-recent-%d-%d", vim.uv.os_getpid(), math.random(1, 1000000))
    recent_models.dir = function()
      return dir
    end
    local ok, err = pcall(fn, dir)
    recent_models.dir = original
    vim.fn.delete(dir, "rf")
    if not ok then
      error(err, 0)
    end
  end

  local function make_app(opts)
    opts = opts or {}
    local cfg = vim.tbl_deep_extend("force", {
      agent = "alpha",
      backend = "service",
      ui = { icons = true, recent_models = 5 },
      launch_origin = {},
      agents = {
        alpha = { command = "alpha", args = {}, profile = "generic" },
        claude = { command = "claude", args = {}, profile = "claude" },
      },
    }, opts.cfg or {})
    local connection = opts.connection
    local session = opts.session or session_for(cfg.agent)
    local client = opts.client
      or {
        id = "client",
        set_config_option = function()
          return true, {}
        end,
      }
    local apply_calls = {}
    local options = opts.options
      or {
        apply = function(_, control_arg, value, client_arg, generation, session_arg)
          apply_calls[#apply_calls + 1] = {
            id = control_arg.id,
            value = value,
            client = client_arg,
            generation = generation,
            session = session_arg,
          }
        end,
      }
    local selections, notifications, switches = {}, {}, {}
    local state = opts.state
      or {
        config = cfg,
        conn = {
          phase = "ready",
          client = client,
          service = {
            service_connection = function()
              return connection
            end,
          },
        },
        sess = { current = session, all = {} },
        view = { options = options },
      }
    local app = ModelSwitcher.new({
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
        return "/tmp/project"
      end,
      options = function()
        return options
      end,
      client = function()
        return client
      end,
      generation = function()
        return 7
      end,
      executable = opts.executable or function()
        return true
      end,
      connection = opts.connection_override,
      on_select = function(selection)
        selections[#selections + 1] = selection
      end,
      on_switch_agent = function(target, selection)
        switches[#switches + 1] = { target = target, selection = selection }
      end,
    })
    t.cleanup(function()
      if app.ui then
        pcall(app.ui.close, app.ui)
      end
    end)
    return app,
      {
        cfg = cfg,
        connection = connection,
        session = session,
        client = client,
        options = options,
        state = state,
        apply_calls = apply_calls,
        selections = selections,
        notifications = notifications,
        switches = switches,
      }
  end

  local function load_service(h, entries)
    local agents = {}
    for agent, entry in pairs(entries) do
      agents[agent] = entry
    end
    h.connection:reply("models.cached", true, { agents = agents })
    for agent, entry in pairs(entries) do
      h.connection:emit("models.updated", { agent = agent, entry = entry })
    end
    local results = {}
    for agent in pairs(entries) do
      results[agent] = { ok = true }
    end
    h.connection:reply("models.refresh", true, { agents = results })
  end

  local function click_region(handle, kind, predicate)
    local regions = handle:regions()
    local line_numbers = {}
    for line in pairs(regions) do
      if type(line) == "number" then
        line_numbers[#line_numbers + 1] = line
      end
    end
    table.sort(line_numbers)
    for _, line in ipairs(line_numbers) do
      for _, region in ipairs(regions[line]) do
        if region.kind == kind and (not predicate or predicate(region, line)) then
          handle:click(line, region.s)
          return true
        end
      end
    end
    return false
  end

  t.describe("model switcher", function()
    t.it("opens from cached models, shows loading and updates live on models.updated", function()
      local connection = fake_connection()
      local app, h = make_app({ connection = connection })
      app:open()
      local ui = app.ui
      t.truthy(ui and ui:is_open(), "the switcher did not open")
      local text = table.concat(ui:lines(), "\n")
      t.match("Search all models and agents%.%.%.", text)
      local ic = require("ade.ui.icons").get(true)
      t.truthy(text:find(ic.refresh, 1, true), "refresh glyph missing")
      t.truthy(text:find(ic.loading .. " Loading...", 1, true), "loading glyph missing")
      local cached = connection:requests_of("models.cached")
      local refresh = connection:requests_of("models.refresh")
      t.eq(1, #cached)
      t.eq(1, #refresh)
      t.eq(nil, refresh[1].params.force_probe)
      local names = {}
      for _, param in ipairs(refresh[1].params.agents) do
        names[#names + 1] = param.agent
      end
      t.eq({ "alpha", "claude" }, names)
      t.eq(1, connection:subscriber_count("models.updated"))

      connection:reply("models.cached", true, { agents = { alpha = alpha_entry(), claude = claude_entry() } })
      text = table.concat(ui:lines(), "\n")
      t.match("Alpha One", text)
      t.match("Alpha Two", text)

      local updated = alpha_entry()
      updated.config_options[1].options[#updated.config_options[1].options + 1] = { value = "m3", name = "Alpha New" }
      connection:emit("models.updated", { agent = "alpha", entry = updated })
      text = table.concat(ui:lines(), "\n")
      t.match("Alpha New", text)
      connection:emit("models.updated", { agent = "claude", entry = claude_entry() })
      connection:reply("models.refresh", true, { agents = { alpha = { ok = true }, claude = { ok = true } } })
      text = table.concat(ui:lines(), "\n")
      t.falsy(text:find("Loading", 1, true), "loading hint stayed after refresh")

      ui:press("<Esc>")
      t.falsy(ui:is_open())
      t.eq(0, connection:subscriber_count("models.updated"))
    end)

    t.it("shows Recent first, switches rail agents, searches across agents and dims unavailable agents", function()
      with_recent_dir(function()
        recent_models.record("alpha", "m2", 5)
        local connection = fake_connection()
        local app, h = make_app({
          connection = connection,
          cfg = {
            agents = {
              missing = { command = "missing-cmd", args = {}, profile = "generic" },
            },
          },
          executable = function(command)
            return command ~= "missing-cmd"
          end,
        })
        app:open()
        local ui = app.ui
        load_service(h, { alpha = alpha_entry(), claude = claude_entry() })
        local lines = ui:lines()
        local text = table.concat(lines, "\n")
        t.match("Recent", text)
        local active = require("ade.ui.icons").get(true).active_mark
        t.match(vim.pesc(active) .. " .-Alpha One", text)
        local recent_line, two_line, one_line
        for index, line in ipairs(lines) do
          if line:find("Recent", 1, true) and not recent_line then
            recent_line = index
          end
          if line:find("Alpha Two", 1, true) and not two_line then
            two_line = index
          end
          if line:find("Alpha One", 1, true) and not one_line then
            one_line = index
          end
        end
        t.truthy(recent_line and two_line and one_line)
        t.truthy(recent_line < two_line, "Recent section must be above the model list")
        t.truthy(two_line < one_line, "Recent model must come before the full list")

        ui:press("<Tab>")
        t.eq("claude", ui:selected().agent)
        t.eq("c1", ui:selected().model)
        text = table.concat(ui:lines(), "\n")
        t.match("Claude Beta", text)
        t.falsy(text:find("Alpha One", 1, true))

        ui:press("<Tab>")
        t.eq("missing", ui:agent())
        text = table.concat(ui:lines(), "\n")
        t.match("missing is unavailable", text)
        t.match("not found: missing%-cmd", text)

        ui:press("<Tab>")
        t.eq("alpha", ui:selected().agent)
        t.eq("m1", ui:selected().model, "returning to an agent should highlight its active model")
        for _, char in ipairs({ "g", "a", "m" }) do
          ui:press(char)
        end
        t.eq("gam", ui:query())
        text = table.concat(ui:lines(), "\n")
        t.match("claude ·", text)
        t.match("Gamma", text)
        t.eq("claude", ui:selected().agent, "cross-agent selection should sync the focused agent")
        t.eq("c2", ui:selected().model)

        ui:press("<BS>")
        t.eq("ga", ui:query())
        ui:press("<C-u>")
        t.eq("", ui:query())

        -- Clicking the alpha rail entry returns to alpha's models.
        t.truthy(click_region(ui, "rail", function(region)
          return region.payload.id == "alpha"
        end))
        t.eq("alpha", ui:selected().agent)
        local before = #connection:requests_of("models.refresh")
        t.truthy(click_region(ui, "refresh"))
        local refreshes = connection:requests_of("models.refresh")
        t.eq(before + 1, #refreshes)
        t.eq(true, refreshes[#refreshes].params.force_probe)
      end)
    end)

    t.it("resolves model_variants thinking and confirms with the select callback", function()
      local connection = fake_connection()
      local session = session_for("alpha", {
        model = control("model", "model", "m1", {
          { value = "m1", name = "Alpha One" },
          { value = "m2", name = "Alpha Two" },
        }),
        thinking = control("thinking", "thought_level", "low", {
          { value = "low", name = "Low" },
          { value = "medium", name = "Medium" },
        }),
        extras = {},
      })
      local variants = {
        m2 = {
          config_options = config_options(
            {
              { value = "m1", name = "Alpha One" },
              { value = "m2", name = "Alpha Two" },
            },
            "m2",
            {
              { value = "low", name = "Low" },
              { value = "high", name = "High" },
            },
            "low"
          ),
        },
      }
      local entry = entry_for(
        "alpha",
        config_options(
          {
            { value = "m1", name = "Alpha One" },
            { value = "m2", name = "Alpha Two" },
          },
          "m1",
          {
            { value = "low", name = "Low" },
            { value = "medium", name = "Medium" },
          },
          "low"
        ),
        variants
      )
      local app, h = make_app({
        connection = connection,
        session = session,
        cfg = { agents = { claude = { command = "claude", args = {}, profile = "claude" } } },
      })
      app:open()
      local ui = app.ui
      load_service(h, { alpha = entry })
      local thinking = ui:thinking()
      t.truthy(thinking)
      t.eq({ "Low", "Medium" }, { thinking.options[1].name, thinking.options[2].name })
      t.eq("low", ui:selected().thinking)

      ui:press("<Down>")
      t.eq("m2", ui:selected().model)
      thinking = ui:thinking()
      t.eq({ "Low", "High" }, { thinking.options[1].name, thinking.options[2].name })
      t.falsy(table.concat(ui:lines(), "\n"):find("Medium", 1, true))

      ui:press("]")
      t.eq("high", ui:thinking().value)
      ui:press("[")
      t.eq("low", ui:thinking().value)
      t.truthy(click_region(ui, "thinking", function(region)
        return region.payload.value == "high"
      end))
      t.eq("high", ui:thinking().value)

      ui:press("<CR>")
      t.falsy(ui:is_open())
      t.eq(1, #h.selections)
      t.eq({ agent = "alpha", model = "m2", thinking = "high", thinking_id = "thinking" }, h.selections[1])
      t.eq(2, #h.apply_calls)
      t.eq("model", h.apply_calls[1].id)
      t.eq("m2", h.apply_calls[1].value)
      t.eq("thinking", h.apply_calls[2].id)
      t.eq("high", h.apply_calls[2].value)
      t.eq(7, h.apply_calls[1].generation)
    end)

    t.it("falls back to the current live controls without the service backend", function()
      with_recent_dir(function()
        local session = session_for("alpha", {
          model = control("model", "model", "m1", {
            { value = "m1", name = "Alpha One" },
            { value = "m2", name = "Alpha Two" },
          }),
          thinking = control("thinking", "thought_level", "low", {
            { value = "low", name = "Low" },
            { value = "high", name = "High" },
          }),
          extras = {},
        })
        local app, h = make_app({
          session = session,
          cfg = { backend = "direct" },
          connection = nil,
        })
        app:open()
        local ui = app.ui
        t.eq("direct", app.mode)
        local text = table.concat(ui:lines(), "\n")
        t.match("Alpha One", text)
        t.match("Alpha Two", text)
        t.match("Cross%-agent switching requires the service backend", text)
        local thinking = ui:thinking()
        t.eq({ "Low", "High" }, { thinking.options[1].name, thinking.options[2].name })
        ui:press("]")
        t.eq("high", ui:thinking().value)
        ui:press("<CR>")
        t.eq(1, #h.selections)
        t.eq({ agent = "alpha", model = "m1", thinking = "high", thinking_id = "thinking" }, h.selections[1])
        t.eq(1, #h.apply_calls)
        t.eq("thinking", h.apply_calls[1].id)
        t.eq("high", h.apply_calls[1].value)
      end)
    end)

    t.it("falls back when the service hello lacks the models feature", function()
      local connection = fake_connection({ features = {} })
      local session = session_for("alpha")
      local app, h = make_app({ connection = connection, session = session })
      app:open()
      t.eq("direct", app.mode)
      t.eq(0, #connection.requests, "the switcher must not call models.* without the feature")
      local text = table.concat(app.ui:lines(), "\n")
      t.match("Cross%-agent switching requires the service backend", text)
      app.ui:press("<Esc>")
      t.truthy(#h.notifications >= 0)
    end)

    t.it("shows a refresh error hint and routes cross-agent selections to the switch hook", function()
      local connection = fake_connection()
      local app, h = make_app({ connection = connection })
      app:open()
      local ui = app.ui
      connection:reply("models.cached", true, { agents = { alpha = alpha_entry(), claude = claude_entry() } })
      connection:emit("models.updated", { agent = "alpha", entry = alpha_entry() })
      connection:emit("models.updated", { agent = "claude", entry = claude_entry() })
      connection:reply("models.refresh", false, { code = -32091, message = "model catalog refresh timed out" })
      t.match("model catalog refresh timed out", table.concat(ui:lines(), "\n"))

      for _, char in ipairs({ "g", "a", "m" }) do
        ui:press(char)
      end
      ui:press("<CR>")
      t.eq(1, #h.switches)
      t.eq("claude", h.switches[1].target)
      t.eq({ agent = "claude", model = "c2", thinking = "low", thinking_id = "thinking" }, h.switches[1].selection)
      t.eq(1, #h.selections)
      t.eq("claude", h.selections[1].agent)
      t.eq(0, #h.apply_calls)
    end)

    t.it("closes on q only when the filter is empty", function()
      local connection = fake_connection()
      local app = make_app({ connection = connection })
      app:open()
      local ui = app.ui
      load_service(app, { alpha = alpha_entry(), claude = claude_entry() })
      ui:press("a")
      t.eq("a", ui:query())
      ui:press("q")
      t.eq("aq", ui:query(), "q is a search character once filtering")
      t.truthy(ui:is_open())
      ui:press("<C-u>")
      ui:press("q")
      t.falsy(ui:is_open())
    end)

    t.it("matches uppercase queries and highlights them case-insensitively", function()
      local picker = require("ade.ui.picker")
      t.truthy(picker.fuzzy_ranges("Claude", "claude opus"))
      t.truthy(picker.fuzzy_ranges("OPUS", "claude opus"))
      t.eq(nil, picker.fuzzy_ranges("Claude", "codex"))

      local connection = fake_connection()
      local app, h = make_app({ connection = connection })
      local entry = entry_for(
        "alpha",
        config_options({
          { value = "m1", name = "Claude Opus 4" },
          { value = "m2", name = "GPT-5 Codex" },
        }, "m1", nil, nil)
      )
      app:open()
      local ui = app.ui
      load_service(h, { alpha = entry })
      for _, char in ipairs({ "C", "l", "a", "u", "d", "e" }) do
        ui:press(char)
      end
      t.eq("Claude", ui:query())
      t.eq("m1", ui:selected().model)
      local text = table.concat(ui:lines(), "\n")
      t.match("Claude Opus 4", text)
      t.falsy(text:find("no matching models", 1, true))
      ui:press("<C-u>")
      for _, char in ipairs({ "O", "P", "U", "S" }) do
        ui:press(char)
      end
      t.eq("OPUS", ui:query())
      t.eq("m1", ui:selected().model)
    end)

    t.it("upgrades a pending handshake to the service catalog without opening a second float", function()
      local connection = fake_connection({ ensure_pending = true })
      local app = make_app({ connection = connection })
      app:open()
      local first_ui = app.ui
      t.truthy(first_ui and first_ui:is_open())
      t.eq("direct", app.mode)
      local hello
      for _, fn in pairs(connection.hellos) do
        hello = fn
      end
      t.truthy(hello, "pending open must register an on_hello listener")
      if connection.ensure_cb then
        connection.ensure_cb(true)
      end
      hello()
      vim.wait(500, function()
        return app.mode == "service"
      end, 10)
      t.eq("service", app.mode)
      t.truthy(app.ui == first_ui, "the service upgrade must reuse the existing window")
      t.truthy(first_ui:is_open())
      local count = 0
      for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].filetype == "ade_model_switcher" then
          count = count + 1
        end
      end
      t.eq(1, count, "only one model switcher window may exist")
      first_ui:press("<Esc>")
    end)

    t.it("sanitizes newlines in status, errors, descriptions and names", function()
      local connection = fake_connection()
      local app, h = make_app({ connection = connection })
      app:open()
      local ui = app.ui
      local entry = alpha_entry()
      entry.config_options[1].options[1].name = "Alpha\nOne"
      entry.config_options[1].options[1].description = "first line\r\nsecond line"
      local ok, err = pcall(function()
        connection:reply("models.cached", true, { agents = { alpha = entry } })
        connection:emit("models.updated", { agent = "alpha", entry = entry })
        connection:reply("models.refresh", false, { code = -32091, message = "timeout\nsecond line" })
      end)
      t.truthy(ok, tostring(err))
      local lines = ui:lines()
      for _, line in ipairs(lines) do
        t.falsy(line:find("[\r\n]"), "rendered line contains a newline")
      end
      local text = table.concat(lines, "\n")
      t.match("Alpha One", text)
      t.match("timeout second line", text)
    end)

    t.it("preserves a renamed thinking control across model_variants and ignores leaked modes", function()
      local connection = fake_connection()
      local variant_options = {
        {
          id = "model",
          name = "Model",
          category = "model",
          type = "select",
          currentValue = "m2",
          options = {
            { value = "m1", name = "Alpha One" },
            { value = "m2", name = "Alpha Two" },
            { value = "m3", name = "Alpha Three" },
          },
        },
        {
          id = "reasoning_effort",
          name = "Reasoning",
          category = "thought_level",
          type = "select",
          currentValue = "low",
          options = {
            { value = "low", name = "Low" },
            { value = "high", name = "High" },
          },
        },
      }
      local entry = entry_for(
        "alpha",
        config_options({
          { value = "m1", name = "Alpha One" },
          { value = "m2", name = "Alpha Two" },
          { value = "m3", name = "Alpha Three" },
        }, "m1", nil, nil),
        {
          m2 = { config_options = variant_options },
          -- Explicitly empty variant options must not fall back to entry.modes.
          m3 = { config_options = {} },
        }
      )
      entry.modes = {
        currentModeId = "low",
        availableModes = {
          { id = "low", name = "Low" },
          { id = "high", name = "High" },
        },
      }
      local session = session_for("alpha", {
        model = control("model", "model", "m1", {
          { value = "m1", name = "Alpha One" },
          { value = "m2", name = "Alpha Two" },
          { value = "m3", name = "Alpha Three" },
        }),
        thinking = nil,
        extras = {},
      })
      local app, h = make_app({
        connection = connection,
        session = session,
        cfg = { agents = { alpha = { command = "alpha", args = {}, profile = "pi" } } },
      })
      app:open()
      local ui = app.ui
      load_service(h, { alpha = entry })
      t.eq(nil, ui:thinking(), "m1 has no thinking controls")
      ui:press("<Down>")
      t.eq("m2", ui:selected().model)
      local thinking = ui:thinking()
      t.truthy(thinking)
      t.eq("reasoning_effort", thinking.id)
      t.eq("Reasoning", thinking.name)
      ui:press("]")
      local selection = ui:selected()
      t.eq("high", selection.thinking)
      t.eq("reasoning_effort", selection.thinking_id)
      ui:press("<CR>")
      t.eq(2, #h.apply_calls)
      t.eq("model", h.apply_calls[1].id)
      t.eq("m2", h.apply_calls[1].value)
      t.eq("reasoning_effort", h.apply_calls[2].id)
      t.eq("high", h.apply_calls[2].value)

      local app2, h2 = make_app({
        connection = fake_connection(),
        session = session_for("alpha"),
        cfg = { agents = { alpha = { command = "alpha", args = {}, profile = "pi" } } },
      })
      app2:open()
      load_service(h2, { alpha = entry })
      app2.ui:press("<Down>")
      app2.ui:press("<Down>")
      t.eq("m3", app2.ui:selected().model)
      t.eq(nil, app2.ui:thinking(), "an explicit empty variant must not leak legacy modes")
    end)

    t.it("respects icon_overrides for refresh and loading glyphs", function()
      local connection = fake_connection()
      local app = make_app({
        connection = connection,
        cfg = { ui = { icon_overrides = { refresh = false, loading = false } } },
      })
      app:open()
      local text = table.concat(app.ui:lines(), "\n")
      t.falsy(text:find("↻", 1, true))
      t.falsy(text:find("⟳", 1, true))
      t.match("Loading%.%.%.", text)
    end)
  end)

  t.describe("models service helper", function()
    t.it("wraps cached, refresh with force_probe, and models.updated subscriptions", function()
      local connection = fake_connection()
      local calls = {}
      local cb = function() end
      ServiceModels.cached(connection, cb)
      ServiceModels.refresh(connection, { { agent = "alpha" } }, cb, { force_probe = true, timeout_ms = 1234 })
      t.eq("models.cached", calls[1] and calls[1].method or connection.requests[1].method)
      t.eq({}, connection.requests[1].params)
      t.eq("models.refresh", connection.requests[2].method)
      t.eq(true, connection.requests[2].params.force_probe)
      t.eq(1234, connection.requests[2].params.timeout_ms)
      t.eq(1, #connection.requests[2].params.agents)
      local before_empty = #connection.requests
      local empty_ok, empty_value
      ServiceModels.refresh(connection, {}, function(ok, value)
        empty_ok, empty_value = ok, value
      end)
      t.eq(before_empty, #connection.requests, "an empty agent list must not send a request")
      t.eq(true, empty_ok)
      t.eq({}, empty_value.agents)
      local seen
      ServiceModels.subscribe(connection, "test", function(payload)
        seen = payload
      end)
      connection:emit("models.updated", { agent = "alpha" })
      t.eq({ agent = "alpha" }, seen)
      ServiceModels.unsubscribe(connection, "test")
      t.eq(0, connection:subscriber_count("models.updated"))
    end)

    t.it("resolves configured agents sorted and reports unavailable ones", function()
      local cfg = {
        agents = {
          zed = { command = "zed", args = {}, profile = "generic" },
          alpha = { command = "alpha", args = { "acp" }, profile = "generic" },
          missing = { command = "missing", args = {}, profile = "generic" },
        },
        launch_origin = {},
      }
      local ids, params, unavailable = ServiceModels.resolve_agents(cfg, "/tmp/project", {
        executable = function(command)
          return command ~= "missing"
        end,
      })
      t.eq({ "alpha", "missing", "zed" }, ids)
      t.eq(2, #params)
      t.eq("alpha", params[1].agent)
      t.eq("/tmp/project", params[1].cwd)
      t.match("not found", unavailable.missing)
    end)

    t.it("uses dedicated AdeModelSwitcher highlight roles and layered priorities", function()
      local highlights = require("ade.ui.highlights")
      highlights.setup()
      local ui = require("ade.ui.model_switcher").open({
        current_agent = "alpha",
        current_model = "m1",
        status = "rate limited",
        agents = {
          {
            id = "alpha",
            current = true,
            available = true,
            recent = { "m1" },
            models = {
              {
                id = "m1",
                name = "Alpha One",
                description = "Primary",
                thinking = {
                  id = "reasoning_effort",
                  name = "Thinking",
                  current = "high",
                  options = {
                    { value = "low", name = "low" },
                    { value = "high", name = "high" },
                  },
                },
              },
              {
                id = "m2",
                name = "Alpha Two",
                description = "Secondary",
                thinking = {
                  id = "reasoning_effort",
                  name = "Thinking",
                  current = "high",
                  options = {
                    { value = "low", name = "low" },
                    { value = "high", name = "high" },
                  },
                },
              },
            },
          },
          { id = "beta", available = false, reason = "not installed", models = {} },
        },
      })
      -- Move focus to m2 so both active-unfocused (m1) and focused (m2) render at once.
      ui:press("<Down>")
      ui:press("<Down>")

      local winhl = vim.wo[ui.win].winhighlight
      t.truthy(winhl:find("Normal:AdeModelSwitcherNormal", 1, true), winhl)
      t.truthy(winhl:find("FloatBorder:AdeModelSwitcherBorder", 1, true), winhl)
      t.truthy(winhl:find("FloatTitle:AdeModelSwitcherTitle", 1, true), winhl)

      local ns = vim.api.nvim_get_namespaces().ade_model_switcher
      local marks = vim.api.nvim_buf_get_extmarks(ui.buf, ns, 0, -1, { details = true })
      local seen = {}
      local prios = {}
      for _, mark in ipairs(marks) do
        local hl = mark[4] and mark[4].hl_group
        if hl then
          seen[hl] = true
          prios[hl] = mark[4].priority
        end
      end
      t.truthy(seen.AdeModelSwitcherPlaceholder)
      t.truthy(seen.AdeModelSwitcherRefresh)
      t.truthy(seen.AdeModelSwitcherWarn)
      t.truthy(seen.AdeModelSwitcherSection)
      t.truthy(seen.AdeModelSwitcherRailActive)
      t.truthy(seen.AdeModelSwitcherRailActiveItem)
      t.truthy(seen.AdeModelSwitcherDisabled)
      t.truthy(seen.AdeModelSwitcherActiveMark)
      t.truthy(seen.AdeModelSwitcherActiveItem)
      t.truthy(seen.AdeModelSwitcherSelection)
      t.truthy(seen.AdeModelSwitcherSelectionItem)
      t.truthy(seen.AdeModelSwitcherThinking)
      t.truthy(seen.AdeModelSwitcherThinkingActive)
      t.truthy(seen.AdeModelSwitcherKey)
      t.truthy(seen.AdeModelSwitcherFooter)
      t.falsy(seen.AdePickerCurrent, "inline icons must not use AdePickerCurrent (StatusLine)")
      t.falsy(seen.AdeModelSwitcherItem, "default model rows inherit float normal instead of painting Normal bg")
      t.truthy(prios.AdeModelSwitcherSelection < prios.AdeModelSwitcherSelectionItem)
      t.truthy(prios.AdeModelSwitcherRailActive < prios.AdeModelSwitcherRailActiveItem)
      t.truthy(prios.AdeModelSwitcherRailActive < prios.AdeModelSwitcherActiveMark)

      t.eq({ 1, 1 }, vim.api.nvim_win_get_cursor(ui.win), "empty search places cursor at start of input")
      for _, char in ipairs({ "d", "e", "e" }) do
        ui:press(char)
      end
      t.eq({ 1, 4 }, vim.api.nvim_win_get_cursor(ui.win), "typing advances cursor to end of query")
      ui:press("<BS>")
      t.eq({ 1, 3 }, vim.api.nvim_win_get_cursor(ui.win), "backspace moves cursor back with query")
      ui:press("<C-u>")
      t.eq({ 1, 1 }, vim.api.nvim_win_get_cursor(ui.win), "clearing query resets cursor to start of input")

      ui:close()
    end)
  end)
end
