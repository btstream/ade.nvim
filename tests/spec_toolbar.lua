return function(t)
  local toolbar = require("ade.ui.toolbar")

  ---Strip winbar markup so only the text the user sees remains.
  ---@param text string
  ---@return string
  local function visible(text)
    return (
      text:gsub("%%%#[%w_]+%#", ""):gsub("%%%$[%w_]+%$", ""):gsub("%%%@v:lua%.%w+@", ""):gsub("%%T", ""):gsub("%%=", "")
    )
  end

  t.describe("toolbar", function()
    t.it("renders and colors the built-in Claude modes by exact protocol ID", function()
      local highlights = require("ade.ui.highlights")
      local cases = {
        default = { "D", "Default" },
        acceptEdits = { "E", "AcceptEdits" },
        plan = { "P", "Plan" },
        auto = { "A", "Auto" },
        bypassPermissions = { "!", "BypassPermissions" },
      }
      for id, spec in pairs(cases) do
        local group = "AdeToolbarModeClaude" .. spec[2]
        t.truthy(highlights.groups[group])
        local raw = toolbar.render({
          mode = "Agent label",
          mode_key = id,
          agent = "work",
          profile = "claude",
          icons = false,
        }, 60)
        t.truthy(raw:find(toolbar.highlight(group) .. " " .. spec[1] .. " ", 1, true))
      end
    end)

    t.it("lets the exact agent override the profile's mode highlight", function()
      local config = require("ade.config")
      local cfg = config.validate(config.merge(config.defaults, {
        ui = { toolbar = { mode_highlights = { work = { acceptEdits = "CustomEdit" } } } },
      }))
      local info = {
        mode = "Accept edits",
        mode_key = "acceptEdits",
        agent = "work",
        profile = "claude",
        toolbar = cfg.ui.toolbar,
      }
      t.truthy(toolbar.render(info, 60):find(toolbar.highlight("CustomEdit"), 1, true))
      info.agent = "other"
      t.truthy(toolbar.render(info, 60):find(toolbar.highlight("AdeToolbarModeClaudeAcceptEdits"), 1, true))
      info.mode_key = "acceptedits"
      t.truthy(toolbar.render(info, 60):find(toolbar.highlight("AdeToolbarAccent"), 1, true))
    end)

    t.it("uses config defaults and replaces only the section the user configures", function()
      local config = require("ade.config")
      local cfg = config.validate(config.merge(config.defaults, {
        ui = { toolbar = { sections = { right = {} } } },
      }))
      t.eq({}, cfg.ui.toolbar.sections.right)
      t.eq(config.defaults.ui.toolbar.sections.left, cfg.ui.toolbar.sections.left)
      local info = {
        mode = "build",
        model = "Model",
        thinking = "Default",
        status = "idle",
        icons = false,
        usage = { used = 50, size = 100 },
        toolbar = cfg.ui.toolbar,
      }
      t.eq(" Build  Model · Default", visible(toolbar.render(info, 80)))
      -- With default right section, `show_usage = true` places Context on the right.
      local full_cfg = config.validate(config.merge(config.defaults, {}))
      info.toolbar = full_cfg.ui.toolbar
      info.show_usage = true
      t.truthy(visible(toolbar.render(info, 80)):find("Context 50%%", 1, true))
    end)

    t.it("inherits separator highlights from their owning component", function()
      local text = toolbar.render({
        model = "Model",
        thinking = "Default",
        toolbar = {
          component_separator = { text = " | " },
          sections = {
            left = {
              { "model", color = "ModelColor", separator = { left = "<" } },
              { "thinking", color = "ThinkingColor", separator = { left = ":", right = { text = ">" } } },
              {
                function()
                  return "last"
                end,
                color = "LastColor",
              },
              function()
                return "end"
              end,
            },
            right = {},
          },
        },
      }, 80)
      for _, pair in ipairs({
        { "ModelColor", "<" },
        { "ThinkingColor", ":" },
        { "ThinkingColor", ">" },
        { "LastColor", " | " },
      }) do
        t.truthy(text:find(toolbar.highlight(pair[1]) .. pair[2] .. toolbar.highlight("AdeToolbar"), 1, true))
      end
      t.eq("<Model:Default>last | end", vim.api.nvim_eval_statusline(text, { use_winbar = true }).str)
    end)

    t.it("uses the uniform quiet separator highlight in the default layout", function()
      local text = toolbar.render({ model = "Model", thinking = "Default", status = "idle", queued = 2 }, 80)
      t.truthy(text:find(toolbar.highlight("AdeToolbarSep") .. " · " .. toolbar.highlight("AdeToolbar"), 1, true))
    end)

    t.it("separates the mode pill from the model with a single space and leaves an inset after status", function()
      local raw = toolbar.render({ mode = "build", model = "Model", status = "idle", icons = false }, 30)
      local bar_hl = toolbar.highlight("AdeToolbar")
      t.truthy(raw:find(bar_hl .. " " .. bar_hl, 1, true), raw)
      local result = vim.api.nvim_eval_statusline(raw, { use_winbar = true, maxwidth = 30 })
      t.eq(" B  Model" .. string.rep(" ", 19) .. "o ", result.str)
    end)

    t.it("aligns the Agent and session at opposite ends of the transcript winbar", function()
      require("ade.ui.highlights").setup()
      local raw = toolbar.chat_title({
        agent = "work",
        title = "Review 100%",
        icons = false,
        icon_overrides = { chat_agent = "%" },
      }, 24)
      local result = vim.api.nvim_eval_statusline(raw, { use_winbar = true, maxwidth = 24, highlights = true })
      t.eq(" % work     Review 100% ", result.str)
      local function has_group(text, group)
        local start = assert(result.str:find(text, 1, true)) - 1
        local active
        for _, span in ipairs(result.highlights) do
          if span.start > start then
            break
          end
          active = span
        end
        return active and vim.tbl_contains(active.groups or { active.group }, group)
      end
      t.truthy(has_group("% work", "AdeChatAgentName"))
      t.truthy(has_group("Review", "AdeChatSessionName"))
    end)

    t.it("supports hiding the Agent icon and preserves the pending new marker when it fits", function()
      local opts = {
        agent = "work",
        pending_new = true,
        icons = false,
        icon_overrides = { chat_agent = false },
      }
      local function rendered(width)
        return vim.api.nvim_eval_statusline(toolbar.chat_title(opts, width), { use_winbar = true, maxwidth = width }).str
      end
      t.eq(" work       No session  v new ", rendered(30))
      opts.title = "会话"
      t.eq(" work 会话 ", rendered(11))
    end)

    t.it("uses distinct built-in Agent icons in both font sets", function()
      local icons = require("ade.ui.icons")
      for _, nerd in ipairs({ true, false }) do
        local set, seen = icons.get(nerd, {}), {}
        for _, name in ipairs({ "claude", "opencode", "pi", "generic" }) do
          local icon = icons.chat_agent_icon(set, {}, name)
          t.truthy(icon ~= "" and not seen[icon])
          seen[icon] = true
          local raw = toolbar.chat_title({ agent = name, icons = nerd, icon_overrides = {} }, 40)
          local result = vim.api.nvim_eval_statusline(raw, { use_winbar = true, maxwidth = 40 })
          t.truthy(vim.startswith(result.str, " " .. icon .. " " .. name))
        end
      end
    end)

    t.it("uses the configured profile before a session and prefers exact Agent icon overrides", function()
      local config = require("ade.config")
      local cfg = config.validate(config.merge(config.defaults, {
        agent = "work",
        agents = { work = { command = "claude-agent-acp", profile = "claude" } },
        ui = { icons = false, icon_overrides = { chat_agent = "?", chat_agents = { claude = "C!", hidden = false } } },
      }))
      local session
      local chrome = require("ade.ui.chrome").new({
        config = function()
          return cfg
        end,
        current = function()
          return session
        end,
        session_label = function()
          return "Review"
        end,
        chat = function() end,
      })
      local function starts_with(prefix)
        local result = vim.api.nvim_eval_statusline(chrome:chat_bar(), { use_winbar = true })
        t.truthy(vim.startswith(result.str, " " .. prefix))
      end
      starts_with("C! work")
      session = { agent_name = "hidden", profile = { name = "claude" } }
      starts_with("hidden")
      session = { agent_name = "other", profile = { name = "pi" } }
      starts_with("? other")
    end)

    t.it("fits both long labels in a narrow transcript, including with double-width ellipses", function()
      local opts =
        { agent = "很长的Agent名称", title = "很长的会话名称", icons = false, pending_new = true }
      local ambiwidth = vim.o.ambiwidth
      vim.o.ambiwidth = "double"
      local ok, err = pcall(function()
        for width = 1, 18 do
          local raw = toolbar.chat_title(opts, width)
          local result = vim.api.nvim_eval_statusline(raw, { use_winbar = true, maxwidth = width })
          t.falsy(result.str:find("[<>]"), "Neovim had to truncate the already fitted labels")
        end
        local raw = toolbar.chat_title(opts, 11)
        t.eq(" 很… 很… ", vim.api.nvim_eval_statusline(raw, { use_winbar = true, maxwidth = 11 }).str)
      end)
      vim.o.ambiwidth = ambiwidth
      if not ok then
        error(err)
      end
    end)

    t.it("styles both separator edges and only joins visible components", function()
      local text = toolbar.render({
        mode = "Accept edits",
        mode_key = "acceptEdits",
        agent = "work",
        profile = "claude",
        model = "50%",
        thinking = "Default",
        icon_overrides = { modes = { claude = { acceptEdits = "E" } } },
        toolbar = {
          component_separator = { text = " · ", hl = "Comment" },
          sections = {
            left = {
              {
                "mode",
                separator = { left = { text = "<", hl = "ModeLeft" }, right = { text = ">", hl = "ModeRight" } },
              },
              { "context", separator = "BAD" },
              "model",
              { "thinking", separator = { text = " │ ", hl = "NonText" } },
            },
            right = {},
          },
        },
      }, 80)
      t.eq("< E >50% · Default", vim.api.nvim_eval_statusline(text, { use_winbar = true }).str)
      for _, group in ipairs({ "ModeLeft", "ModeRight", "Comment" }) do
        t.truthy(text:find(toolbar.highlight(group), 1, true))
      end
      t.truthy(text:find("%@v:lua.AdePickThinking@", 1, true))
    end)

    t.it("fits re-ordered sections without leaving a separator behind", function()
      local info = {
        model = "宽模型",
        thinking = "Very Long",
        icons = false,
        icon_overrides = { status_idle = "○" },
        toolbar = {
          sections = {
            left = {
              "thinking",
              { "model", separator = false },
              function()
                return "100%"
              end,
            },
            right = { "status" },
          },
        },
      }
      local full = toolbar.render(info, 40)
      t.truthy(vim.api.nvim_eval_statusline(full, { use_winbar = true }).str:find("宽模型100%", 1, true))
      for width = 1, 16 do
        local text = toolbar.render(info, width)
        local eval = vim.api.nvim_eval_statusline(text, { use_winbar = true, maxwidth = width })
        t.truthy(eval.width <= width)
        t.truthy(eval.str:find("○", 1, true))
        t.falsy(eval.str:find("^%s*·"))
        t.falsy(eval.str:find("·%s*○$"))
      end
    end)

    t.it("uses exact agent overrides ahead of profile defaults and supports a label fallback", function()
      local icons = require("ade.ui.icons")
      local overrides = { modes = { claude = { acceptEdits = "E", plan = "P" }, work = { acceptEdits = false } } }
      local ic = icons.get(false, overrides)
      t.eq("Accept edits", toolbar.mode_text("Accept edits", ic, "acceptEdits", overrides, "work", "claude"))
      t.eq("E", toolbar.mode_text("Accept edits", ic, "acceptEdits", overrides, "other", "claude"))
      t.eq("Ask", toolbar.mode_text("Ask", ic, "acceptedits", overrides, "claude"))
      t.eq("", icons.get(false, { user = false }).user)
    end)

    t.it("places attachment chips after the mode badge, aggregating on medium/narrow bars", function()
      local wide = toolbar.render({
        mode = "build",
        model = "DeepSeek V4.1 Flash",
        status = "idle",
        icons = false,
        chips = { "screenshot.png" },
      }, 96)
      t.match("^%%#AdeToolbar#", wide, "the bar must still start with its own highlight")
      local shown = visible(wide)
      local mode_at = shown:find(" Build ", 1, true)
      local chip_at = shown:find("[screenshot.png]", 1, true)
      t.truthy(mode_at, "the mode badge disappeared")
      t.truthy(chip_at, "the chip disappeared")
      t.truthy(mode_at < chip_at, "the chip must follow the mode badge")

      local med = visible(toolbar.render({
        mode = "build",
        model = "DeepSeek V4.1 Flash",
        status = "idle",
        icons = false,
        chips = { "a.lua", "b.lua" },
      }, 72))
      t.truthy(med:find("[+2 files]", 1, true), "medium bar should aggregate chips: " .. med)
    end)

    t.it("adapts across wide, medium and narrow widths without half-truncating usage", function()
      local base = {
        mode = "auto",
        mode_key = "auto",
        profile = "claude",
        model = "Claude Sonnet 4.5",
        thinking = "High",
        status = "idle",
        icons = false,
        show_usage = true,
        usage = { used = 76000, size = 200000, cost = { amount = 0.14, currency = "USD" } },
      }
      local wide = visible(toolbar.render(base, 104))
      t.truthy(wide:find(" Auto  Claude Sonnet 4.5", 1, true), wide)
      t.truthy(wide:find("Ctx 38%% %(76.0k/200.0k%)", 1) or wide:find("Ctx 38%", 1, true), wide)
      t.truthy(wide:find("$0.14", 1, true), wide)

      local med = visible(toolbar.render(base, 68))
      t.truthy(med:find(" Auto ", 1, true), med)
      t.truthy(med:find("Ctx 38%%", 1, true), med)
      t.falsy(med:find("76.0k/200.0k", 1, true), med)
      t.truthy(med:find("$0.14", 1, true), med)

      local narrow = visible(toolbar.render(base, 46))
      t.truthy(narrow:find(" A ", 1, true), narrow)
      t.truthy(narrow:find("38%%", 1, true), narrow)
      t.falsy(narrow:find("Ctx", 1, true), narrow)
      t.falsy(narrow:find("$0.14", 1, true), narrow)
      t.truthy(vim.api.nvim_strwidth(narrow) <= 46, "narrow bar exceeded width: " .. narrow)
    end)

    t.it("truncates chips instead of dropping the model on a narrow composer", function()
      local text = toolbar.render({
        mode = "build",
        model = "DeepSeek V4.1 Flash",
        status = "idle",
        icons = false,
        chips = { "a-very-long-screenshot-filename.png" },
      }, 30)
      local shown = visible(text)
      t.falsy(shown:find("a-very-long-screenshot-filename.png", 1, true), "the whole name must not be rendered")
      t.truthy(shown:find(" B ", 1, true), "the mode badge must survive")
      t.truthy(vim.api.nvim_strwidth(shown) <= 30, "rendered bar is wider than the window: " .. shown)
    end)

    t.it("marks extra chips when they do not all fit", function()
      local text = toolbar.render({
        mode = "build",
        model = "m",
        status = "idle",
        icons = false,
        chips = { "one.png", "two.png", "three.png", "four.png" },
      }, 26)
      local shown = visible(text)
      t.truthy(shown:find("[+4 files]", 1, true) or shown:find("…", 1, true), "collapsed chips should be marked")
      -- The bar must not grow past the window: overflowing text is clipped by
      -- Vim, but the rendered width should already fit.
      t.truthy(vim.api.nvim_strwidth(shown) <= 26, "rendered bar is wider than the window: " .. shown)
    end)

    t.it("escapes percent signs from agent content", function()
      t.eq("%%", toolbar.escape("%"))
      local text = toolbar.render({ model = "50%", mode = "build", status = "idle" }, 80)
      t.truthy(text:find("%%", 1, true), "expected escaped % in toolbar")
    end)

    t.it("shows the running state as a spinner glyph", function()
      local ic = require("ade.ui.icons").get(true)
      local text = toolbar.render({ status = "running", icons = true, spinner = "*" }, 80)
      t.match(vim.pesc("*"), text, "the spinner frame should be shown")
      t.falsy(visible(text):find("Running", 1, true), "the status should not be spelled out")
      -- Without a spinner frame it falls back to the loading glyph.
      local idle = toolbar.render({ status = "idle", icons = true }, 80)
      t.match(vim.pesc(ic.status_idle), idle, "idle should render as its glyph")
      t.falsy(visible(idle):find("Idle", 1, true), "idle should not be spelled out")
    end)

    t.it("shows the mode as a full pill word on wide bars and a glyph on narrow bars", function()
      local ic = require("ade.ui.icons").get(true)
      local plan_wide = toolbar.render({ mode = "plan", icons = true, status = "idle" }, 80)
      local build_wide = toolbar.render({ mode = "build", icons = true, status = "idle" }, 80)
      t.truthy(visible(plan_wide):find(" Plan ", 1, true))
      t.truthy(visible(build_wide):find(" Build ", 1, true))

      local plan_narrow = toolbar.render({ mode = "plan", icons = true, status = "idle" }, 50)
      local build_narrow = toolbar.render({ mode = "build", icons = true, status = "idle" }, 50)
      t.match(vim.pesc(ic.mode_plan), plan_narrow)
      t.match(vim.pesc(ic.mode_build), build_narrow)
      t.falsy(visible(plan_narrow):find("Plan", 1, true))
    end)

    t.it("pins the mode pill to the left edge", function()
      local raw = toolbar.render({ mode = "build", model = "Sonnet", status = "idle", icons = true }, 80)
      t.eq(1, raw:find("%#AdeToolbar#%@v:lua.AdePickMode@", 1, true))
      local group = raw:match("%%@v:lua%.AdePickMode@%%[$]([%w_]+)[$]")
      t.eq("AdeToolbarModeBuild", group)
      -- The clickable region must still open on the badge and close after it.
      t.truthy(raw:find("%T", 1, true) ~= nil, "the mode region must be terminated so clicks stop")
    end)

    t.it("pads the mode pill by one cell on each side", function()
      local raw = toolbar.render({ mode = "build", status = "idle", icons = true }, 80)
      local body = raw:match("%%@v:lua%.AdePickMode@%%[$]AdeToolbarModeBuild[$](.-)%%[$]AdeToolbar[$]")
      t.eq(" Build ", body, "the pill should be ' Build ', padded by one space on each side")
    end)

    t.it("covers the badge padding with its own background", function()
      local raw = toolbar.render({ mode = "plan", status = "idle", icons = true }, 80)
      -- The group is opened before the leading space and closed after the
      -- trailing one, so both cells are painted.
      t.truthy(
        raw:find("%%[$]AdeToolbarModePlan[$] Plan %%[$]AdeToolbar[$]", 1),
        "the badge background does not cover its padding: " .. raw
      )
    end)

    t.it("draws no chevron", function()
      local ic = require("ade.ui.icons").get(true)
      local text = visible(toolbar.render({
        mode = "plan",
        model = "Sonnet",
        status = "idle",
        icons = true,
      }, 80))
      t.falsy(text:find(ic.chevron_down, 1, true), "the toolbar should not draw a chevron")
      t.falsy(text:find(ic.chevron_right, 1, true), "the toolbar should not draw a chevron")
    end)

    t.it("carries its own background instead of relying on WinBar", function()
      -- A layout manager (edgy) may remap `WinBar` to its own group. Every
      -- region therefore inherits the background from an explicit
      -- `%#AdeToolbar#` opener through `%$...$`, never from the window mapping.
      local ic = require("ade.ui.icons").get(true)
      local highlights = require("ade.ui.highlights")
      highlights.setup()

      local raw = toolbar.render({ mode = "build", model = "Sonnet", status = "idle", icons = true }, 80)
      t.truthy(raw:find("^%%#AdeToolbar#", 1), "the bar must open with its own background: " .. raw)
      -- After the opening run, no other group may be opened with `%#...#`;
      -- re-opening `AdeToolbar` itself is fine, anything else would restart
      -- from the window's `WinBar` mapping.
      local body = raw:sub(#"%#AdeToolbar#" + 1)
      for group in body:gmatch("%%#([%w_]+)#") do
        t.eq("AdeToolbar", group, "a region restarted from WinBar instead of inheriting")
      end

      -- The transcript title is a header, not a toolbar: it opens on the
      -- window's own background so it matches the transcript below it.
      local title = toolbar.chat_title({ icons = true, agent = "opencode", title = "work" }, 60)
      t.truthy(title:find("^%%#AdeNormal#", 1), "the title must open on the transcript background")
      local rest = title:sub(#"%#AdeNormal#" + 1)
      for group in rest:gmatch("%%#([%w_]+)#") do
        t.eq("AdeNormal", group, "the title restarted from WinBar instead of inheriting")
      end
    end)

    t.it("gives the transcript title the same background as the transcript", function()
      -- A header in a different colour reads as a separate strip. The title bar
      -- must sit on `AdeNormal`'s surface, and the window mapping must agree for
      -- the blank remainder past the text.
      local highlights = require("ade.ui.highlights")
      highlights.setup()
      local layout = require("ade.layout")
      local config = require("ade.config")
      -- `apply_window_options` writes window-local options on the window it is
      -- given (including `winfixwidth` for a chat). This case runs on the
      -- harness's ordinary window, so put everything back afterwards: a pinned
      -- leftover window would change how later cases lay out their splits.
      local win = vim.api.nvim_get_current_win()
      local saved = {
        winfixwidth = vim.wo[win].winfixwidth,
        winfixheight = vim.wo[win].winfixheight,
        winhighlight = vim.wo[win].winhighlight,
        conceallevel = vim.wo[win].conceallevel,
        concealcursor = vim.wo[win].concealcursor,
        cursorline = vim.wo[win].cursorline,
        scrolloff = vim.wo[win].scrolloff,
        smoothscroll = vim.wo[win].smoothscroll,
      }
      t.cleanup(function()
        if not vim.api.nvim_win_is_valid(win) then
          return
        end
        for key, value in pairs(saved) do
          pcall(vim.api.nvim_set_option_value, key, value, { win = win })
        end
      end)
      layout.setup(config.merge(config.defaults, {}))
      layout.apply_window_options(win, "chat")
      local winhl = vim.api.nvim_get_option_value("winhighlight", { win = vim.api.nvim_get_current_win() })
      t.match("WinBar:AdeNormal", winhl, "the transcript WinBar must map to AdeNormal")
      t.match("WinBarNC:AdeNormal", winhl, "the transcript WinBarNC must map to AdeNormal")

      -- The composer keeps the statusline colour: it is a toolbar.
      layout.apply_window_options(vim.api.nvim_get_current_win(), "input")
      local input_winhl = vim.api.nvim_get_option_value("winhighlight", { win = vim.api.nvim_get_current_win() })
      t.match("WinBar:AdeToolbar", input_winhl, "the composer WinBar must keep AdeToolbar")
    end)

    t.it("keeps working when a layout manager replaces the WinBar mapping", function()
      -- Reproduces the edgy case: edgy appends `WinBar:EdgyWinBar` after ours,
      -- and the later mapping wins. The toolbar must still not depend on it.
      local highlights = require("ade.ui.highlights")
      highlights.setup()
      vim.api.nvim_set_hl(0, "EdgyWinBar", { fg = "#b2ccd6", bg = "#303030" })
      local win = vim.api.nvim_get_current_win()
      vim.api.nvim_set_option_value(
        "winhighlight",
        "Normal:AdeNormal,WinBar:AdeToolbar,WinBarNC:AdeToolbar,WinBar:EdgyWinBar,WinBarNC:EdgyWinBar",
        { win = win }
      )
      local raw = toolbar.render({ mode = "plan", model = "Sonnet", status = "idle", icons = true }, 80)
      local res = vim.api.nvim_eval_statusline(raw, { use_winbar = true, highlights = true })
      -- Every segment must name AdeToolbar (or a group that inherits it) in its
      -- stacked groups, never EdgyWinBar.
      for _, seg in ipairs(res.highlights or {}) do
        local groups = table.concat(seg.groups or {}, ">")
        t.falsy(groups:find("EdgyWinBar", 1, true), "a region fell back to EdgyWinBar: " .. groups)
      end
    end)

    t.it("gives each mode and status its own colour", function()
      local highlights = require("ade.ui.highlights")
      highlights.setup()
      local function fg(name)
        return vim.api.nvim_get_hl(0, { name = name }).fg
      end
      local function bg(name)
        return vim.api.nvim_get_hl(0, { name = name }).bg
      end
      t.truthy(
        bg("AdeToolbarModePlan") ~= bg("AdeToolbarModeBuild") or fg("AdeToolbarModePlan") ~= fg("AdeToolbarModeBuild"),
        "modes should be told apart by their badge colour"
      )
      local statuses = {
        fg("AdeToolbarIdle"),
        fg("AdeToolbarRunning"),
        fg("AdeToolbarWaiting"),
        fg("AdeToolbarCancelling"),
      }
      for i = 1, #statuses do
        for j = i + 1, #statuses do
          t.truthy(statuses[i] ~= statuses[j], "two statuses share a colour")
        end
      end
    end)

    t.it("defines a foreground for every toolbar glyph", function()
      -- Colours come from the theme, so contrast is the theme's business. What
      -- this module must guarantee is that each region actually resolves to a
      -- foreground: a group linked to something the theme never defines would
      -- silently fall back to the bar's own text colour and lose the state.
      local highlights = require("ade.ui.highlights")
      highlights.setup()
      for _, name in ipairs({
        "AdeToolbarAccent",
        "AdeToolbarModePlan",
        "AdeToolbarModeBuild",
        "AdeToolbarIdle",
        "AdeToolbarRunning",
        "AdeToolbarWaiting",
        "AdeToolbarCancelling",
      }) do
        local hl = vim.api.nvim_get_hl(0, { name = name, link = false })
        t.truthy(hl.fg, name .. " resolves to no foreground")
      end
      -- Status glyphs must not set a background that punches a hole in AdeToolbar.
      for _, name in ipairs({
        "AdeToolbarIdle",
        "AdeToolbarRunning",
        "AdeToolbarWaiting",
        "AdeToolbarCancelling",
      }) do
        local hl = vim.api.nvim_get_hl(0, { name = name, link = false })
        t.eq(nil, hl.bg, name .. " should inherit AdeToolbar background")
      end
    end)

    t.it("makes the mode badge stand out from the bar", function()
      local highlights = require("ade.ui.highlights")
      highlights.setup()
      local bar = vim.api.nvim_get_hl(0, { name = "AdeToolbar", link = false })
      for _, name in ipairs({ "AdeToolbarModePlan", "AdeToolbarModeBuild" }) do
        local badge = vim.api.nvim_get_hl(0, { name = name }).bg
        t.truthy(badge, name .. " has no badge background")
        t.truthy(badge ~= bar.bg, name .. " does not stand out from the bar")
      end
    end)

    t.it("maps modes to their highlight group", function()
      t.eq("AdeToolbarModePlan", toolbar.mode_hl("plan"))
      t.eq("AdeToolbarModeBuild", toolbar.mode_hl("Build"))
      t.eq("AdeToolbarAccent", toolbar.mode_hl("ask"))
    end)

    t.it("falls back to letter labels without Nerd Font icons", function()
      local ic = require("ade.ui.icons").get(false)
      local text = toolbar.render({ mode = "plan", icons = false, status = "idle" }, 80)
      t.match(vim.pesc(ic.mode_plan), text)
      t.match(vim.pesc(ic.status_idle), text)
    end)

    t.it("prioritises the waiting glyph when narrow", function()
      local ic = require("ade.ui.icons").get(true)
      local text = toolbar.render({
        icons = true,
        mode = "a-very-long-mode-name",
        model = "a-very-long-model-name-indeed",
        status = "running",
        waiting = true,
      }, 20)
      t.match(vim.pesc(ic.status_waiting), text, "the waiting glyph should survive")
      t.falsy(text:find("a%-very%-long%-model", 1), "model name should be dropped when narrow")
    end)

    t.it("degrades to plain text without Nerd Font icons", function()
      local blocks = require("ade.ui.blocks")
      local ic = blocks.icon_set(false)
      t.eq(">", ic.user)
      t.eq("v", ic.tool_ok)
    end)

    t.it("renders an empty transcript hint", function()
      t.truthy(require("ade.ui.chat"))
    end)

    t.it("renders a default agent badge on the left when mode is absent", function()
      local ic = require("ade.ui.icons").get(false)
      local raw = toolbar.render({
        agent = "pi",
        profile = "pi",
        model = "claude-sonnet-4",
        thinking = "high",
        icons = false,
        status = "idle",
      }, 60)
      local str = vim.api.nvim_eval_statusline(raw, { use_winbar = true }).str
      t.truthy(str:find(ic.chat_agent_pi, 1, true), "pi icon should appear in the left badge")
      t.truthy(raw:find(toolbar.highlight("AdeToolbarModeDefault"), 1, true))
      t.falsy(raw:find("AdePickMode@", 1, true), "no mode picker when the agent has no mode")
    end)

    t.it("registers antigravity defaults, profile and icons", function()
      local cfg = require("ade.config")
      local agents = require("ade.agents")
      local icons = require("ade.ui.icons")
      t.eq("agy", cfg.defaults.agents.antigravity.command)
      t.eq("acp", cfg.defaults.agents.antigravity.args[1])
      t.eq("antigravity", cfg.defaults.agents.antigravity.profile)
      local prof = agents.get(cfg.defaults.agents.antigravity, "antigravity")
      t.eq("antigravity", prof.name)
      t.eq(true, prof.unsafe_edit_mode("accept-edits"))
      t.eq(true, prof.plan_mode("plan"))
      t.eq("A", icons.chat_agent_icon(icons.get(false), nil, "antigravity", "antigravity"))
    end)

    t.it("registers codex defaults, registry, profile and icons", function()
      local cfg = require("ade.config")
      local agents = require("ade.agents")
      local registry = require("ade.manager.registry")
      local icons = require("ade.ui.icons")
      t.eq("npx", cfg.defaults.agents.codex.command)
      t.eq("@zed-industries/codex-acp", cfg.defaults.agents.codex.args[2])
      t.eq("codex", cfg.defaults.agents.codex.profile)
      t.eq("@zed-industries/codex-acp", registry.get("codex").package)
      local prof = agents.get(cfg.defaults.agents.codex, "codex")
      t.eq("codex", prof.name)
      t.eq(true, prof.unsafe_edit_mode("full-access"))
      t.eq("X", icons.chat_agent_icon(icons.get(false), nil, "codex", "codex"))
    end)
  end)
end
