local Winbar = require("ade.ui.team.winbar")
local Files = require("ade.ui.team.files")

return function(t)
  t.describe("team pane winbars", function()
    t.it("stays within every window width and opens with AdeNormal", function()
      local samples = {
        board = {
          team_id = "team-a1b2c3",
          state = "running",
          flow = "code-review",
          progress = "2/4",
          turns = 12,
          max_turns = 40,
          questions = 2,
          approvals = 1,
        },
        members = {
          team_id = "team-a1b2c3",
          state = "waiting",
          workers = 2,
          max_workers = 3,
          questions = 1,
          approvals = 1,
        },
        files = {
          team_id = "team-a1b2c3",
          changed = 7,
          worktrees = 2,
          scanning = false,
        },
        tree = {
          project = "acp.nvim",
          active_teams = 2,
          running_teams = 1,
          questions = 2,
          approvals = 1,
        },
      }
      for _, use_icons in ipairs({ true, false }) do
        for pane, base_info in pairs(samples) do
          local info = vim.tbl_extend("force", { icons = use_icons }, base_info)
          for _, width in ipairs({ 2, 16, 32, 45, 55, 70, 80, 120 }) do
            local bar = Winbar.render(pane, info, width)
            t.truthy(bar:find("^%%#AdeNormal#"), pane .. " should open with %#AdeNormal#")
            local eval = vim.api.nvim_eval_statusline(bar, { use_winbar = true, maxwidth = width })
            t.truthy(
              eval.width <= width,
              string.format("%s overflowed at width %d (got %d: %q)", pane, width, eval.width, eval.str)
            )
            t.falsy(eval.str:find("<", 1, true), string.format("%s truncated with '<' at %d", pane, width))
          end
        end
      end
    end)

    t.it("hides zero pending badges and shows non-zero badges", function()
      local clean = Winbar.render("members", {
        team_id = "t1",
        state = "running",
        workers = 1,
        max_workers = 3,
        questions = 0,
        approvals = 0,
      }, 32)
      local clean_str = vim.api.nvim_eval_statusline(clean, { use_winbar = true, maxwidth = 32 }).str
      t.falsy(clean_str:find("?", 1, true))
      t.falsy(clean_str:find("⚑", 1, true))

      local pending = Winbar.render("members", {
        team_id = "t1",
        state = "waiting",
        workers = 2,
        max_workers = 3,
        questions = 2,
        approvals = 1,
      }, 32)
      local pending_str = vim.api.nvim_eval_statusline(pending, { use_winbar = true, maxwidth = 32 }).str
      t.truthy(pending_str:find("?2", 1, true))
      t.truthy(pending_str:find("⚑1", 1, true))
    end)

    t.it("renders files states (changed, clean, scanning) and Files:summary()", function()
      local changed = vim.api.nvim_eval_statusline(
        Winbar.render("files", { team_id = "t1", changed = 5, worktrees = 2, scanning = false }, 32),
        { use_winbar = true, maxwidth = 32 }
      ).str
      t.truthy(changed:find("5 changed", 1, true))
      t.truthy(changed:find("2 wt", 1, true))

      local scanning = vim.api.nvim_eval_statusline(
        Winbar.render("files", { team_id = "t1", changed = 5, worktrees = 2, scanning = true }, 32),
        { use_winbar = true, maxwidth = 32 }
      ).str
      t.truthy(scanning:find("scan", 1, true))

      local clean = vim.api.nvim_eval_statusline(
        Winbar.render("files", { team_id = "t1", changed = 0, worktrees = 2, scanning = false }, 32),
        { use_winbar = true, maxwidth = 32 }
      ).str
      t.truthy(clean:find("clean", 1, true))

      local f = Files.new({})
      f.order = {
        { scannable = true, pending = false, files = { { path = "a.lua" }, { path = "b.lua" } } },
        { scannable = true, pending = true, files = { { path = "c.lua" } } },
        { scannable = false, pending = false, files = {} },
      }
      local sum = f:summary()
      t.eq(2, sum.worktrees)
      t.eq(3, sum.changed)
      t.eq(true, sum.scanning)
    end)

    t.it("handles missing team gracefully", function()
      for _, pane in ipairs({ "board", "members", "files" }) do
        local str = vim.api.nvim_eval_statusline(
          Winbar.render(pane, {}, 32),
          { use_winbar = true, maxwidth = 32 }
        ).str
        t.truthy(str:find("no team", 1, true))
      end
    end)
  end)
end
