-- Unified `:Ade` command grammar, completion, and legacy compatibility aliases.
return function(t)
  vim.cmd("runtime plugin/ade.lua")

  t.describe("unified :Ade command grammar", function()
    t.it("exposes only canonical singular namespaces and daily verbs in top-level completion", function()
      local subs = vim.fn.getcompletion("Ade ", "cmdline")
      for _, expected in ipairs({
        "open",
        "hide",
        "toggle",
        "new",
        "stop",
        "model",
        "mode",
        "session",
        "add",
        "inline",
        "agent",
        "usage",
        "team",
        "service",
        "debug",
        "permission",
      }) do
        t.truthy(vim.tbl_contains(subs, expected), "missing canonical subcommand: " .. expected)
      end
      for _, legacy in ipairs({
        "sessions",
        "agents",
        "delete",
        "file",
        "files",
        "image",
        "diagnostics",
        "inline-stop",
        "inline-reset",
        "close-agent",
        "install",
        "update",
        "uninstall",
        "reconnect",
        "disconnect",
        "login",
        "logout",
        "config",
        "workflows",
      }) do
        t.falsy(vim.tbl_contains(subs, legacy), "legacy subcommand leaked into completion: " .. legacy)
      end
    end)

    t.it("provides nested completion across domain namespaces", function()
      t.truthy(vim.tbl_contains(vim.fn.getcompletion("Ade session ", "cmdline"), "all"))
      t.truthy(vim.tbl_contains(vim.fn.getcompletion("Ade session ", "cmdline"), "delete"))
      t.truthy(vim.tbl_contains(vim.fn.getcompletion("Ade add ", "cmdline"), "current"))
      t.truthy(vim.tbl_contains(vim.fn.getcompletion("Ade add ", "cmdline"), "file"))
      t.truthy(vim.tbl_contains(vim.fn.getcompletion("Ade add ", "cmdline"), "diagnostics"))
      t.truthy(vim.tbl_contains(vim.fn.getcompletion("Ade add ", "cmdline"), "selection"))
      t.truthy(vim.tbl_contains(vim.fn.getcompletion("Ade inline ", "cmdline"), "stop"))
      t.truthy(vim.tbl_contains(vim.fn.getcompletion("Ade inline ", "cmdline"), "reset"))
      t.truthy(vim.tbl_contains(vim.fn.getcompletion("Ade agent ", "cmdline"), "install"))
      t.truthy(vim.tbl_contains(vim.fn.getcompletion("Ade agent ", "cmdline"), "reconnect"))
      t.truthy(vim.tbl_contains(vim.fn.getcompletion("Ade agent ", "cmdline"), "config"))
      t.truthy(vim.tbl_contains(vim.fn.getcompletion("Ade team ", "cmdline"), "workflows"))
      t.truthy(vim.tbl_contains(vim.fn.getcompletion("Ade debug ", "cmdline"), "log"))
      t.truthy(vim.tbl_contains(vim.fn.getcompletion("Ade debug ", "cmdline"), "refresh"))
      t.truthy(vim.tbl_contains(vim.fn.getcompletion("Ade agent install ", "cmdline"), "claude"))
    end)

    t.it("dispatches canonical domain commands and silent legacy aliases", function()
      local ade = require("ade")
      local calls = {}
      local stubs = {
        "pick_session",
        "session_manager",
        "new_session",
        "delete_session",
        "add_file",
        "pick_file",
        "add_image",
        "paste_image",
        "add_diagnostics",
        "add_selection",
        "inline",
        "inline_stop",
        "inline_reset",
        "running_agents",
        "manage_agents",
        "install_agent",
        "update_agent",
        "uninstall_agent",
        "close_agent",
        "reconnect",
        "disconnect",
        "login",
        "logout",
        "pick_config",
        "workflows",
        "show_log",
        "debug_state",
        "refresh_completion",
      }
      local originals = {}
      for _, name in ipairs(stubs) do
        originals[name] = ade[name]
        ade[name] = function(...)
          calls[#calls + 1] = { name = name, args = { ... } }
          return true
        end
      end
      t.cleanup(function()
        for _, name in ipairs(stubs) do
          ade[name] = originals[name]
        end
      end)

      local function last()
        return calls[#calls]
      end

      -- Canonical commands
      vim.cmd("Ade session")
      t.eq("pick_session", last().name)
      vim.cmd("Ade session all")
      t.eq("session_manager", last().name)
      vim.cmd("Ade session delete")
      t.eq("delete_session", last().name)
      vim.cmd("Ade session new codex")
      t.eq("new_session", last().name)
      t.eq("codex", last().args[1].agent)

      vim.cmd("Ade add current")
      t.eq("add_file", last().name)
      vim.cmd("Ade add file")
      t.eq("pick_file", last().name)
      vim.cmd("Ade add image")
      t.eq("paste_image", last().name)
      vim.cmd("Ade add diagnostics")
      t.eq("add_diagnostics", last().name)
      vim.cmd("Ade add selection")
      t.eq("add_selection", last().name)

      vim.cmd("Ade inline diff")
      t.eq("inline", last().name)
      t.eq("diff", last().args[1].review)
      vim.cmd("Ade inline stop")
      t.eq("inline_stop", last().name)
      vim.cmd("Ade inline reset")
      t.eq("inline_reset", last().name)

      vim.cmd("Ade agent")
      t.eq("running_agents", last().name)
      vim.cmd("Ade agent install claude")
      t.eq("manage_agents", last().name)
      t.eq("install_agent", calls[#calls - 1].name)
      t.eq("claude", calls[#calls - 1].args[1])
      vim.cmd("Ade agent close codex")
      t.eq("close_agent", last().name)
      t.eq("codex", last().args[1])
      vim.cmd("Ade agent reconnect")
      t.eq("reconnect", last().name)
      vim.cmd("Ade agent disconnect")
      t.eq("disconnect", last().name)
      vim.cmd("Ade agent login")
      t.eq("login", last().name)
      vim.cmd("Ade agent logout")
      t.eq("logout", last().name)
      vim.cmd("Ade agent config")
      t.eq("pick_config", last().name)

      vim.cmd("Ade team workflows")
      t.eq("workflows", last().name)

      vim.cmd("Ade debug")
      t.eq("debug_state", last().name)
      vim.cmd("Ade debug log")
      t.eq("show_log", last().name)
      vim.cmd("Ade debug refresh")
      t.eq("refresh_completion", last().name)

      -- Legacy compatibility aliases
      vim.cmd("Ade sessions all")
      t.eq("session_manager", last().name)
      vim.cmd("Ade delete")
      t.eq("delete_session", last().name)
      vim.cmd("Ade file")
      t.eq("add_file", last().name)
      vim.cmd("Ade files")
      t.eq("pick_file", last().name)
      vim.cmd("Ade diagnostics")
      t.eq("add_diagnostics", last().name)
      vim.cmd("Ade inline-stop")
      t.eq("inline_stop", last().name)
      vim.cmd("Ade inline-reset")
      t.eq("inline_reset", last().name)
      vim.cmd("Ade close-agent opencode")
      t.eq("close_agent", last().name)
      t.eq("opencode", last().args[1])
      vim.cmd("Ade workflows")
      t.eq("workflows", last().name)
      vim.cmd("AdeLog")
      t.eq("show_log", last().name)
      vim.cmd("AdeDebug")
      t.eq("debug_state", last().name)
      vim.cmd("AdeCompletionRefresh")
      t.eq("refresh_completion", last().name)
    end)
  end)
end
