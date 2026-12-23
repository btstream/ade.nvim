return function(t)
  local ade = require("ade")
  local controller = require("ade.controller")
  local picker = require("ade.ui.picker")

  local root = vim.fn.fnamemodify(vim.fn.getcwd(), ":p")

  -- A fixed cwd whose path contains the letters the filter tests type ("old"
  -- and "development"): the here scope must ignore the path, so these tests
  -- do not depend on where the repository happens to be checked out.
  local filter_cwd = string.format("/tmp/opencode/ade-sessions-filter-%d-old/Development", vim.uv.os_getpid())

  local function setup()
    vim.fn.mkdir(filter_cwd, "p")
    ade.setup({
      agent = "opencode",
      agents = { opencode = { command = "python3", args = { root .. "tests/mock_agent.py" } } },
      ui = { session_picker = "internal" },
      permissions = { prompt = "native" },
      cwd = filter_cwd,
    })
    controller.open()
    local S = controller.state()
    vim.wait(8000, function()
      return S.sess.current ~= nil
    end, 20)
    return S
  end

  ---Run a prompt to completion.
  local function run_turn(S, text)
    controller.submit(text, {})
    vim.wait(15000, function()
      return S.sess.current and S.sess.current.status == "idle"
    end, 20)
  end

  ---Record the picker requests instead of rendering them.
  local function capture_picker()
    local calls = {}
    local original = picker.select
    picker.select = function(opts)
      calls[#calls + 1] = opts
    end
    return calls, function()
      picker.select = original
    end
  end

  t.describe("session titles", function()
    t.it("starts without a title", function()
      local S = setup()
      t.eq(nil, S.sess.current.title)
      controller.hide()
    end)

    t.it("picks up the auto-generated title after a turn", function()
      local S = setup()
      run_turn(S, "hello")
      vim.wait(4000, function()
        return S.sess.current.title ~= nil
      end, 20)
      t.eq("Mock titled session", S.sess.current.title)
      controller.hide()
    end)

    t.it("shows the title in the transcript winbar", function()
      local S = setup()
      run_turn(S, "hello")
      vim.wait(4000, function()
        return S.sess.current.title ~= nil
      end, 20)
      local bar = controller.chat_bar(S.view.chat.win)
      t.match("Mock titled session", bar)
      controller.hide()
    end)

    t.it("keeps the title within the window width", function()
      local S = setup()
      run_turn(S, "hello")
      vim.wait(4000, function()
        return S.sess.current.title ~= nil
      end, 20)
      for _, width in ipairs({ 20, 30, 45 }) do
        vim.api.nvim_win_set_width(S.view.chat.win, width)
        local win_width = vim.api.nvim_win_get_width(S.view.chat.win)
        local bar = vim.api.nvim_get_option_value("winbar", { win = S.view.chat.win })
        local res = vim.api.nvim_eval_statusline(bar, {
          winid = S.view.chat.win,
          maxwidth = win_width,
          use_winbar = true,
        })
        t.truthy(res.width <= win_width, string.format("chat winbar overflows at %d", win_width))
        t.match("Mock", res.str)
      end
      controller.hide()
    end)
  end)

  t.describe("session delete", function()
    ---Open the session browser and return its window, buffer and picker handle.
    local function open_browser(S)
      controller.pick_session()
      local found
      vim.wait(6000, function()
        for _, win in ipairs(vim.api.nvim_list_wins()) do
          local buf = vim.api.nvim_win_get_buf(win)
          if vim.bo[buf].filetype == "ade_sessions" then
            found = { win = win, buf = buf }
            return true
          end
        end
        return false
      end, 20)
      return found
    end

    local function browser_lines(browser)
      return vim.api.nvim_buf_get_lines(browser.buf, 0, -1, false)
    end

    local function find_row(browser, needle)
      for i, line in ipairs(browser_lines(browser)) do
        if line:find(needle, 1, true) then
          return i
        end
      end
      return nil
    end

    t.it("lists sessions without a delete entry", function()
      local S = setup()
      local browser = open_browser(S)
      t.truthy(browser, "session browser did not open")
      t.eq("ade_sessions", vim.bo[browser.buf].filetype)
      local lines = browser_lines(browser)
      local joined = table.concat(lines, "\n")
      t.match("sess_old", joined .. "sess_old")
      for _, line in ipairs(lines) do
        t.falsy(line:lower():find("delete session", 1, true), "delete must not be a list entry")
      end
      pcall(vim.api.nvim_win_close, browser.win, true)
      controller.hide()
    end)

    t.it("marks the active session with a cursor icon", function()
      local S = setup()
      local browser = open_browser(S)
      t.truthy(browser)
      -- The active session in the right pane carries the configured active_mark glyph.
      local active = require("ade.ui.icons").get(true).active_mark
      local marked = false
      for _, line in ipairs(browser_lines(browser)) do
        if line:find("│ " .. active .. " ", 1, true) then
          marked = true
        end
      end
      t.truthy(marked, "no active-session marker")
      pcall(vim.api.nvim_win_close, browser.win, true)
      controller.hide()
    end)

    t.it("shows session times in local time", function()
      local S = setup()
      local browser = open_browser(S)
      t.truthy(browser)
      -- Every mock session reports `2026-01-01T00:00:00Z`; the browser must
      -- render the smart compact local time, not raw UTC text.
      local expected = require("ade.ui.time").compact("2026-01-01T00:00:00Z")
      local joined = table.concat(browser_lines(browser), "\n")
      t.truthy(joined:find(expected, 1, true), "the session time must be local: expected " .. expected)
      pcall(vim.api.nvim_win_close, browser.win, true)
      controller.hide()
    end)

    t.it("filters sessions by typing", function()
      local S = setup()
      local browser = open_browser(S)
      t.truthy(browser)
      for _, ch in ipairs({ "O", "l", "d" }) do
        vim.api.nvim_feedkeys(ch, "x", false)
      end
      local joined = table.concat(browser_lines(browser), "\n")
      t.match("Old conversation", joined)
      t.falsy(joined:find("sess_mock", 1, true), "the other session should be filtered out")
      pcall(vim.api.nvim_win_close, browser.win, true)
      controller.hide()
    end)

    t.it("filters here rows by title, not by the shared cwd", function()
      local S = setup()
      t.eq(filter_cwd, S.sess.current.cwd, "the test cwd must be the fixed one")
      local browser = open_browser(S)
      t.truthy(browser)
      -- The cwd contains "development"; in the here scope every row shares it,
      -- so it must not keep rows whose title/id do not match.
      for _, ch in ipairs({ "d", "e", "v", "e", "l", "o", "p" }) do
        vim.api.nvim_feedkeys(ch, "x", false)
      end
      local joined = table.concat(browser_lines(browser), "\n")
      t.falsy(joined:find("sess_mock", 1, true), "the cwd must not match in the here scope")
      t.falsy(joined:find("Old conversation", 1, true), "the cwd must not match in the here scope")
      t.match("no matching sessions", joined)
      pcall(vim.api.nvim_win_close, browser.win, true)
      controller.hide()
    end)

    t.it("deletes a non-active session with <C-d>", function()
      local S = setup()
      local browser = open_browser(S)
      t.truthy(browser)

      local row = find_row(browser, "Old conversation")
      t.truthy(row, "target session not listed")
      vim.api.nvim_win_set_cursor(browser.win, { row, 0 })

      -- Inline confirmation bar in the session browser footer: <C-d> arms, y confirms.
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<C-d>", true, false, true), "x", false)
      local armed = table.concat(browser_lines(browser), "\n")
      t.match('Delete "Old conversation"%?', armed)
      t.match("delete%?", armed)
      vim.api.nvim_feedkeys("y", "x", false)
      vim.wait(6000, function()
        return S.sess.all["sess_old"] == nil
      end, 20)

      t.eq(nil, S.sess.all["sess_old"])
      t.truthy(S.sess.current and S.sess.current.id == "sess_mock", "active session must survive")

      -- And the row disappears from the dialog once the callback lands.
      vim.wait(4000, function()
        return find_row(browser, "Old conversation") == nil
      end, 20)
      t.eq(nil, find_row(browser, "Old conversation"))
      pcall(vim.api.nvim_win_close, browser.win, true)
      controller.hide()
    end)

    t.it("does not delete when the confirmation is declined", function()
      local S = setup()
      local browser = open_browser(S)
      t.truthy(browser)
      local row = find_row(browser, "Old conversation")
      vim.api.nvim_win_set_cursor(browser.win, { row, 0 })

      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<C-d>", true, false, true), "x", false)
      t.match('Delete "Old conversation"%?', table.concat(browser_lines(browser), "\n"))
      vim.api.nvim_feedkeys("n", "x", false)
      vim.wait(400)

      t.truthy(vim.api.nvim_win_is_valid(browser.win), "cancelling inline delete must keep the browser open")
      t.falsy(table.concat(browser_lines(browser), "\n"):find("Delete ", 1, true))
      t.truthy(find_row(browser, "Old conversation"), "session was deleted despite declining")
      pcall(vim.api.nvim_win_close, browser.win, true)
      controller.hide()
    end)

    t.it("reports when the agent cannot delete", function()
      local S = setup()
      -- Pretend the agent has no delete capability.
      S.conn.client.has_session_capability = function(_, name)
        return name ~= "delete"
      end
      local browser = open_browser(S)
      t.truthy(browser)
      vim.api.nvim_win_set_cursor(browser.win, { 4, 0 })

      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<C-d>", true, false, true), "x", false)
      vim.wait(300)

      local joined = table.concat(browser_lines(browser), "\n")
      t.falsy(joined:find("Delete ", 1, true), "should not arm delete confirmation when delete is unsupported")
      t.match("cannot delete", joined)
      pcall(vim.api.nvim_win_close, browser.win, true)
      controller.hide()
    end)
  end)

  t.describe("turn cancellation", function()
    t.it("forces the turn idle when cancel is pressed twice", function()
      local S = setup()
      controller.submit("slow", {})
      vim.wait(4000, function()
        return S.sess.current.status == "running"
      end, 20)
      controller.cancel()
      t.eq("cancelling", S.sess.current.status)
      controller.cancel()
      t.eq("idle", S.sess.current.status)
      t.eq(nil, S.sess.current.prompt_task)
      controller.hide()
    end)
  end)
end
