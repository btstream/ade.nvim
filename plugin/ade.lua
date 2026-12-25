-- User commands.
local function api()
  local ok, mod = pcall(require, "ade")
  if not ok then
    return nil
  end
  return mod
end

-- Canonical `:Ade` subcommands shown in command-line completion:
--   * Daily high-frequency verbs: open, hide, toggle, new, stop, model, mode
--   * Singular domain namespaces: session, add, inline, agent, usage, team,
--     service, debug (+ permission)
local SUBCOMMANDS = {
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
}

local SESSION_SUBCOMMANDS = { "all", "new", "delete" }
local ADD_SUBCOMMANDS = { "current", "file", "image", "diagnostics", "selection" }
local INLINE_SUBCOMMANDS = { "diff", "write", "stop", "reset" }
local AGENT_SUBCOMMANDS = {
  "list",
  "install",
  "update",
  "uninstall",
  "close",
  "reconnect",
  "disconnect",
  "login",
  "logout",
  "config",
}
local USAGE_SUBCOMMANDS = { "providers", "overview", "models", "projects", "turns", "session", "today", "7d", "30d" }
local TEAM_SUBCOMMANDS = {
  "tree",
  "agents",
  "board",
  "files",
  "start",
  "close",
  "answer",
  "on",
  "off",
  "stop",
  "leader",
  "workflows",
}
local SERVICE_SUBCOMMANDS = { "install", "status", "start", "stop", "agents", "kill" }
local DEBUG_SUBCOMMANDS = { "state", "log", "refresh" }

---@return string[]
local function configured_agent_ids()
  local ok, config = pcall(require, "ade.config")
  local current = ok and (config.current or config.defaults) or {}
  local ids = vim.tbl_keys(current.agents or {})
  table.sort(ids)
  return ids
end

---@return string[]
local function registry_package_ids()
  local ok, registry = pcall(require, "ade.manager.registry")
  local ids = {}
  if ok then
    for _, id in ipairs(registry.ids()) do
      if registry.package_of(id) then
        ids[#ids + 1] = id
      end
    end
  end
  return ids
end

---Workflow names known from the configuration and the last service listing.
---@return string[]
local function workflow_names()
  local names, seen = {}, {}
  local function add(name)
    if type(name) == "string" and name ~= "" and not seen[name] then
      seen[name] = true
      names[#names + 1] = name
    end
  end
  local ok, controller = pcall(require, "ade.controller")
  if ok then
    local state_ok, state = pcall(controller.state)
    if state_ok and type(state) == "table" and state.view and state.view.team then
      for _, name in ipairs(state.view.team:known_workflows()) do
        add(name)
      end
    end
  end
  local config_ok, config = pcall(require, "ade.config")
  local current = config_ok and (config.current or config.defaults) or {}
  for name in pairs((current.teams or {}).workflows or {}) do
    add(name)
  end
  add("default")
  table.sort(names)
  return names
end

---@return string[]
local function team_worker_names()
  local ok, controller = pcall(require, "ade.controller")
  local names = {}
  if not ok then
    return names
  end
  local state_ok, state = pcall(controller.state)
  local view = state_ok and type(state) == "table" and state.view or nil
  local team = view and view.team or nil
  local current = state_ok and type(state) == "table" and state.sess and state.sess.current or nil
  local cwd = current and current.cwd or vim.fn.getcwd()
  local entry = team and team:team_for_cwd(cwd) or nil
  for _, participant in ipairs(entry and entry.participants or {}) do
    if participant.name ~= "leader" and participant.name ~= "human" then
      names[#names + 1] = participant.name
    end
  end
  return names
end

---Complete subcommands and nested domain arguments.
local function complete(arglead, cmdline)
  local trailing = cmdline:match("%s$") ~= nil
  local words = vim.split(vim.trim(cmdline), "%s+")
  -- Argument position (1 = first word after `:Ade`).
  local pos = trailing and #words or math.max(1, #words - 1)

  if pos == 1 then
    return vim.tbl_filter(function(item)
      return vim.startswith(item, arglead)
    end, SUBCOMMANDS)
  end

  local sub = words[2]
  local sub2 = words[3]
  local candidates = {}

  if pos == 2 then
    if sub == "new" or sub == "new!" or sub == "close-agent" then
      candidates = configured_agent_ids()
    elseif sub == "session" or sub == "sessions" then
      candidates = SESSION_SUBCOMMANDS
    elseif sub == "add" then
      candidates = ADD_SUBCOMMANDS
    elseif sub == "inline" then
      candidates = INLINE_SUBCOMMANDS
    elseif sub == "agent" or sub == "agents" then
      candidates = AGENT_SUBCOMMANDS
    elseif sub == "usage" then
      candidates = USAGE_SUBCOMMANDS
    elseif sub == "team" then
      candidates = TEAM_SUBCOMMANDS
    elseif sub == "service" then
      candidates = SERVICE_SUBCOMMANDS
    elseif sub == "debug" then
      candidates = DEBUG_SUBCOMMANDS
    elseif sub == "install" or sub == "update" or sub == "uninstall" then
      candidates = registry_package_ids()
    elseif sub == "image" then
      return vim.fn.getcompletion(arglead, "file")
    end
  elseif pos == 3 then
    if (sub == "session" or sub == "sessions") and (sub2 == "new" or sub2 == "new!") then
      candidates = configured_agent_ids()
    elseif sub == "add" and sub2 == "image" then
      return vim.fn.getcompletion(arglead, "file")
    elseif sub == "agent" or sub == "agents" then
      if sub2 == "install" or sub2 == "update" or sub2 == "uninstall" then
        candidates = registry_package_ids()
      elseif sub2 == "close" then
        candidates = configured_agent_ids()
      end
    elseif sub == "team" then
      if sub2 == "start" then
        candidates = workflow_names()
      elseif sub2 == "stop" or sub2 == "stop!" then
        candidates = team_worker_names()
      end
    end
  end

  return vim.tbl_filter(function(item)
    return vim.startswith(item, arglead)
  end, candidates)
end

---@param text string
---@return string|nil head
---@return string tail
local function split_first(text)
  local trimmed = vim.trim(text or "")
  if trimmed == "" then
    return nil, ""
  end
  local head, tail = trimmed:match("^(%S+)%s*(.-)$")
  return head, tail or ""
end

local function dispatch_new(ade, rest, bang)
  local opts = {}
  local target = vim.trim(rest or "")
  if target ~= "" then
    opts.agent = target
  end
  if bang then
    opts.pick = true
  end
  ade.new_session(opts)
end

local function dispatch_session(ade, rest, bang)
  local action, arg = split_first(rest)
  if action == nil or action == "list" then
    ade.pick_session()
  elseif action == "all" then
    ade.session_manager()
  elseif action == "new" or action == "new!" then
    dispatch_new(ade, arg, bang or action == "new!")
  elseif action == "delete" then
    ade.delete_session()
  else
    vim.notify("ade.nvim: unknown session command " .. action, vim.log.levels.WARN)
  end
end

local function dispatch_add(ade, rest)
  local action, arg = split_first(rest)
  if action == nil or action == "file" or action == "files" then
    ade.pick_file()
  elseif action == "current" or action == "buffer" then
    ade.add_file()
  elseif action == "image" then
    if arg ~= "" then
      ade.add_image(vim.fn.expand(arg))
    else
      ade.paste_image()
    end
  elseif action == "diagnostics" then
    ade.add_diagnostics()
  elseif action == "selection" then
    ade.add_selection()
  else
    vim.notify("ade.nvim: unknown add command " .. action, vim.log.levels.WARN)
  end
end

local function dispatch_inline(ade, rest, args)
  local action = split_first(rest)
  if action == "stop" then
    ade.inline_stop()
    return
  end
  if action == "reset" then
    ade.inline_reset()
    return
  end
  local opts = {}
  if rest ~= "" then
    opts.review = rest
  end
  if args.range > 0 then
    opts.mode = "V"
    opts.pos1 = { 0, args.line1, 1, 0 }
    opts.pos2 = { 0, args.line2, 1, 0 }
  end
  ade.inline(opts)
end

local function dispatch_agent_install(ade, action, rest)
  if action == "uninstall" then
    if rest == "" then
      ade.manage_agents()
      return
    end
    ade.uninstall_agent(rest)
    return
  end
  -- Like :MasonInstall, the window opens so install/update progress is visible.
  local id, version = rest:match("^(%S+)%s*(%S*)$")
  if not id then
    if action == "update" then
      ade.update_agent(nil)
    end
    ade.manage_agents()
    return
  end
  local fn = action == "install" and ade.install_agent or ade.update_agent
  if fn(id, version ~= "" and { version = version } or nil) then
    ade.manage_agents()
  end
end

local function dispatch_agent(ade, rest)
  local action, arg = split_first(rest)
  if action == nil or action == "list" then
    ade.running_agents()
  elseif action == "install" or action == "update" or action == "uninstall" then
    dispatch_agent_install(ade, action, arg)
  elseif action == "close" then
    ade.close_agent(arg ~= "" and arg or nil)
  elseif action == "reconnect" then
    ade.reconnect()
  elseif action == "disconnect" then
    ade.disconnect()
  elseif action == "login" then
    ade.login()
  elseif action == "logout" then
    ade.logout()
  elseif action == "config" then
    ade.pick_config()
  else
    vim.notify("ade.nvim: unknown agent command " .. action, vim.log.levels.WARN)
  end
end

local function dispatch_team(ade, rest, args_bang)
  local action, argument = split_first(rest)
  -- `:Ade team stop! w1` and `:Ade! team stop w1` mean the same thing.
  local bang = args_bang == true
  if action then
    local base = action:match("^(%a+)!$")
    if base then
      action, bang = base, true
    end
  end
  if action == nil or action == "tree" then
    ade.open_team("tree")
  elseif action == "agents" then
    ade.open_team("members")
  elseif action == "board" then
    ade.open_team("board")
  elseif action == "files" then
    ade.open_team("files")
  elseif action == "start" then
    ade.start_team(argument ~= "" and argument or nil)
  elseif action == "close" then
    ade.close_team()
  elseif action == "answer" then
    ade.answer_team(argument ~= "" and argument or nil)
  elseif action == "on" then
    ade.team_on()
  elseif action == "off" then
    ade.team_off()
  elseif action == "stop" then
    ade.team_stop(argument ~= "" and argument or nil, bang)
  elseif action == "leader" then
    ade.team_leader()
  elseif action == "workflows" then
    ade.workflows()
  else
    vim.notify("ade.nvim: unknown team command " .. action, vim.log.levels.WARN)
  end
end

local function dispatch_debug(ade, rest)
  local action = split_first(rest)
  if action == nil or action == "state" then
    ade.debug_state()
  elseif action == "log" then
    ade.show_log()
  elseif action == "refresh" then
    ade.refresh_completion()
  else
    vim.notify("ade.nvim: unknown debug command " .. action, vim.log.levels.WARN)
  end
end

local function dispatch_service(rest)
  local service_sub, service_rest = split_first(rest)
  if service_sub then
    require("ade.service.commands").dispatch(service_sub, {
      rest = service_rest ~= "" and service_rest or nil,
    })
  else
    require("ade.service.commands").dispatch(nil)
  end
end

local function define(name, fn, desc, range, completer)
  pcall(
    vim.api.nvim_create_user_command,
    name,
    fn,
    { desc = "ade.nvim: " .. desc, nargs = "*", range = range, bang = true, complete = completer }
  )
end

local function setup()
  define("Ade", function(args)
    local ade = api()
    if not ade then
      return
    end
    local raw = args.args ~= "" and args.args or "toggle"
    local sub, rest = split_first(raw)
    sub = sub or "toggle"

    -- High-frequency daily verbs.
    if sub == "open" then
      ade.open()
    elseif sub == "hide" or sub == "close" then
      ade.hide()
    elseif sub == "toggle" then
      ade.toggle()
    elseif sub == "new" or sub == "new!" then
      dispatch_new(ade, rest, sub == "new!" or args.bang == true)
    elseif sub == "stop" or sub == "cancel" then
      ade.cancel()
    elseif sub == "model" then
      ade.pick_model()
    elseif sub == "mode" then
      ade.pick_mode()
    elseif sub == "permission" then
      ade.show_permission()
      -- Singular domain namespaces (plus silent plural/legacy aliases).
    elseif sub == "session" or sub == "sessions" then
      dispatch_session(ade, rest, args.bang == true)
    elseif sub == "add" then
      dispatch_add(ade, rest)
    elseif sub == "inline" then
      dispatch_inline(ade, rest, args)
    elseif sub == "agent" or sub == "agents" then
      dispatch_agent(ade, rest)
    elseif sub == "usage" then
      ade.usage(rest ~= "" and rest or nil)
    elseif sub == "team" then
      dispatch_team(ade, rest, args.bang == true)
    elseif sub == "service" then
      dispatch_service(rest)
    elseif sub == "debug" then
      dispatch_debug(ade, rest)
      -- Backward-compatible legacy flat subcommands (hidden from completion).
    elseif sub == "delete" then
      ade.delete_session()
    elseif sub == "file" then
      ade.add_file()
    elseif sub == "files" then
      ade.pick_file()
    elseif sub == "image" then
      dispatch_add(ade, rest ~= "" and ("image " .. rest) or "image")
    elseif sub == "diagnostics" then
      ade.add_diagnostics()
    elseif sub == "inline-stop" then
      ade.inline_stop()
    elseif sub == "inline-reset" then
      ade.inline_reset()
    elseif sub == "install" or sub == "update" or sub == "uninstall" then
      dispatch_agent_install(ade, sub, rest)
    elseif sub == "close-agent" then
      ade.close_agent(rest ~= "" and rest or nil)
    elseif sub == "reconnect" then
      ade.reconnect()
    elseif sub == "disconnect" then
      ade.disconnect()
    elseif sub == "login" then
      ade.login()
    elseif sub == "logout" then
      ade.logout()
    elseif sub == "config" then
      ade.pick_config()
    elseif sub == "workflows" then
      ade.workflows()
    else
      vim.notify("ade.nvim: unknown subcommand " .. sub, vim.log.levels.WARN)
    end
  end, table.concat(SUBCOMMANDS, "|"), true, complete)

  -- Backward-compatible legacy top-level commands (canonical forms live under `:Ade debug`).
  define("AdeCompletionRefresh", function()
    local m = api()
    if m then
      m.refresh_completion()
    end
  end, "refresh project file completion indexes (alias for :Ade debug refresh)")

  define("AdeLog", function()
    local m = api()
    if m then
      m.show_log()
    end
  end, "open the log file (alias for :Ade debug log)")

  define("AdeDebug", function()
    local m = api()
    if m then
      m.debug_state()
    end
  end, "print controller state (alias for :Ade debug state)")
end

setup()

return {}
