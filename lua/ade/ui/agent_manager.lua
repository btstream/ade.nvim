-- The agent package manager window (`:Ade agents install` / `I` in `:Ade agents`).
--
-- Styled after `ade.ui.model_switcher` using the shared `ade.ui.float` chrome:
-- top summary bar + refresh glyph, horizontal rules, section-grouped rows with
-- full-width selection highlight and right-aligned status badges, expandable
-- `<CR>` details, live install log streaming, adaptive height, and a keycap
-- footer.
--
-- The window owns no decisions. It renders what `app/agent_manager` reports and
-- calls its actions; locking, npm and the transaction live behind that boundary.
local M = {}

local NS = vim.api.nvim_create_namespace("ade_agent_manager")
local float = require("ade.ui.float")
local highlights = require("ade.ui.highlights")
local Icons = require("ade.ui.icons")

local FHL = highlights.float

local function frames()
  return Icons.frames(true) or { "" }
end

local function marker(key)
  local icon = Icons.glyph(key)
  return icon ~= "" and (icon .. " ") or ""
end

local LIVE_LOG_LINES = 6
local DETAIL_LOG_LINES = 20

local HL_NAMES = {
  "AdeAgentsHeader",
  "AdeAgentsHeading",
  "AdeAgentsKey",
  "AdeAgentsInstalled",
  "AdeAgentsPending",
  "AdeAgentsError",
  "AdeAgentsMuted",
  "AdeAgentsName",
  "AdeAgentsVersion",
  "AdeAgentsUpdate",
}

local function define_highlights()
  for _, name in ipairs(HL_NAMES) do
    local spec = highlights.groups[name]
    if spec then
      pcall(vim.api.nvim_set_hl, 0, name, vim.tbl_extend("force", { default = true }, spec))
    end
  end
end

local PHASE_TEXT = {
  checking = "resolving version",
  installing = "installing",
  verifying = "verifying",
  committed = "finishing",
  removed = "removing",
}

---A line builder that records highlight spans (with priorities) and row metadata.
local function builder()
  local b = { lines = {}, hls = {}, ids = {}, headlines = {} }

  ---Append one line made of `{text, hl, priority}` chunks.
  ---@param chunks table[]
  ---@param id string|nil agent the line belongs to (for cursor actions)
  ---@param is_headline boolean|nil
  function b.add(chunks, id, is_headline)
    local text, col = "", 0
    local lnum = #b.lines
    for _, chunk in ipairs(chunks) do
      local piece = (tostring(chunk[1] or "")):gsub("[\r\n]", " ")
      if chunk[2] and piece ~= "" then
        b.hls[#b.hls + 1] = { lnum, col, col + #piece, chunk[2], chunk[3] or 12 }
      end
      text = text .. piece
      col = col + #piece
    end
    b.lines[#b.lines + 1] = text
    b.ids[#b.lines] = id
    if is_headline and id then
      b.headlines[#b.headlines + 1] = { lnum = #b.lines, id = id }
    end
    return #b.lines, col
  end

  function b.add_span(lnum, s, e, hl, priority)
    if e > s and hl then
      b.hls[#b.hls + 1] = { lnum - 1, s, e, hl, priority or 12 }
    end
  end

  function b.add_line_builder(line_buf, id)
    local text = float.line_text(line_buf):gsub("[\r\n]", " ")
    local lnum = #b.lines
    b.lines[#b.lines + 1] = text
    b.ids[#b.lines] = id
    for _, span in ipairs(line_buf.spans or {}) do
      b.hls[#b.hls + 1] = { lnum, span.s, span.e, span.hl, span.priority or 12 }
    end
    return #b.lines
  end

  return b
end

---Which section a row belongs to.
---@param row table
---@return "running"|"installed"|"available"|"external"
function M.section(row)
  if row.task then
    return "running"
  end
  if row.status == "installed" or row.status == "broken" then
    return "installed"
  end
  if row.installable then
    return "available"
  end
  return "external"
end

---Whether an external command can be found.
---@param command string|nil
---@return boolean
local function executable(command)
  return type(command) == "string" and command ~= "" and vim.fn.executable(command) == 1
end

---@param row table
---@return string
local function command_line(row)
  local command = row.command or ""
  if row.args and #row.args > 0 then
    command = command .. " " .. table.concat(row.args, " ")
  end
  return command
end

---Append the last `count` log lines, indented.
local function add_log(b, row, count, width)
  local log = row.log or {}
  local first = math.max(1, #log - count + 1)
  local room = math.max(12, width - 8)
  for index = first, #log do
    b.add({ { "      " }, { float.truncate(log[index], room), "AdeAgentsMuted", 12 } }, row.id)
  end
end

---@param row table
---@param section string
---@return string|nil text, string|nil hl
local function right_badge(row, section)
  if row.current then
    return "active", FHL.active_item
  end
  if section == "running" then
    return "running", "AdeAgentsPending"
  elseif section == "installed" then
    return row.status == "broken" and "broken" or "managed",
      row.status == "broken" and "AdeAgentsError" or "AdeAgentsMuted"
  elseif section == "available" then
    if row.available and row.source == "external" and executable(row.command) then
      return "PATH", "AdeAgentsMuted"
    end
    return "not installed", "AdeAgentsMuted"
  end
  if row.available then
    return executable(row.command) and "PATH" or "missing",
      executable(row.command) and "AdeAgentsMuted" or "AdeAgentsError"
  end
  return "unavailable", "AdeAgentsError"
end

---The headline and expanded detail for one agent.
---@param b table
---@param row table
---@param opts table
---@param width integer
---@param name_col integer
local function add_row(b, row, opts, width, name_col)
  local section = M.section(row)
  local outcome = row.outcome
  local selected = opts.selected_id ~= nil and opts.selected_id == row.id

  local line = float.new_line()
  float.add_chunk(line, "  ")
  if section == "running" then
    float.add_chunk(line, opts.spinner .. " ", "AdeAgentsPending", 18)
  elseif row.status == "broken" or (outcome and outcome.phase == "failed") then
    float.add_chunk(line, marker("agent_error"), "AdeAgentsError", 18)
  elseif section == "installed" then
    float.add_chunk(line, marker("agent_installed"), "AdeAgentsInstalled", 18)
  elseif section == "external" then
    float.add_chunk(
      line,
      marker("agent_system"),
      executable(row.command) and "AdeAgentsInstalled" or "AdeAgentsMuted",
      18
    )
  else
    float.add_chunk(line, marker("agent_missing"), "AdeAgentsMuted", 18)
  end

  local id_text = float.one_line(row.id)
  local name_hl = selected and FHL.selection_item or (row.current and FHL.active_item or nil)
  float.add_chunk(line, id_text, name_hl, 15)
  local name_pad = math.max(1, name_col - float.dw(id_text))
  float.add_chunk(line, string.rep(" ", name_pad))

  local badge_text, badge_hl = right_badge(row, section)
  local badge_w = badge_text and (float.dw(badge_text) + 2) or 0
  local middle_room = math.max(8, width - float.dw(float.line_text(line)) - badge_w - 1)

  local function push_mid(text, hl)
    if middle_room <= 0 or not text or text == "" then
      return
    end
    local piece = float.dw(text) <= middle_room and text or float.truncate(text, middle_room)
    if piece ~= "" then
      float.add_chunk(line, piece, hl, 15)
      middle_room = middle_room - float.dw(piece)
    end
  end

  if section == "running" then
    local task = row.task
    local text = PHASE_TEXT[task.phase] or task.action
    if task.action == "uninstall" then
      text = "uninstalling"
    end
    push_mid(text, "AdeAgentsPending")
    if task.version then
      push_mid(" " .. tostring(task.version), "AdeAgentsVersion")
    end
  elseif section == "installed" then
    if row.install and row.install.version then
      push_mid(tostring(row.install.version), "AdeAgentsVersion")
    end
    if row.status == "broken" then
      push_mid(" broken — press i to reinstall", "AdeAgentsError")
    elseif row.outdated then
      push_mid(" " .. marker("agent_update") .. tostring(row.latest), "AdeAgentsUpdate")
    end
  elseif section == "available" then
    push_mid(tostring(row.package or ""), "AdeAgentsMuted")
  else
    if row.available then
      push_mid(command_line(row), "AdeAgentsMuted")
      if not executable(row.command) then
        push_mid("  not found on PATH", "AdeAgentsError")
      end
    else
      push_mid("unavailable", "AdeAgentsError")
    end
  end
  if outcome and outcome.phase == "failed" and section ~= "running" then
    push_mid("  " .. (outcome.action or "") .. " failed", "AdeAgentsError")
  end

  if badge_text then
    local pad = math.max(2, width - float.dw(float.line_text(line)) - float.dw(badge_text) - 1)
    float.add_chunk(line, string.rep(" ", pad))
    float.add_chunk(line, badge_text, badge_hl, 15)
  end
  local used = float.dw(float.line_text(line))
  if used < width then
    float.add_chunk(line, string.rep(" ", width - used))
  end

  local lnum = b.add_line_builder(line, row.id)
  b.headlines[#b.headlines + 1] = { lnum = lnum, id = row.id }
  if selected then
    b.add_span(lnum, 0, line.col, FHL.selection, 10)
  end

  if section == "running" then
    add_log(b, row, LIVE_LOG_LINES, width)
  elseif not opts.expanded[row.id] and outcome and outcome.phase == "failed" then
    b.add(
      { { "      " }, { float.truncate(tostring(outcome.message), math.max(12, width - 8)), "AdeAgentsError", 15 } },
      row.id
    )
  end

  if opts.expanded[row.id] then
    local function detail(label, value, hl)
      if value ~= nil and value ~= "" then
        local padded_label = label .. string.rep(" ", math.max(1, 10 - #label))
        local room = math.max(12, width - 17)
        b.add({
          { "      " },
          { padded_label, "AdeAgentsMuted", 12 },
          { float.truncate(tostring(value), room), hl, 15 },
        }, row.id)
      end
    end
    detail("Title", row.title)
    if row.installable then
      detail("Package", row.package)
    end
    if row.latest then
      detail("Latest", row.latest, "AdeAgentsVersion")
    end
    detail("Homepage", row.homepage)
    if row.status ~= "not_installed" then
      detail("Location", row.root, "AdeAgentsMuted")
    end
    if row.available then
      detail("Launch", string.format("[%s] %s", tostring(row.source), command_line(row)))
    end
    detail("Problem", row.error, "AdeAgentsError")
    detail("Launch error", row.resolve_error, "AdeAgentsError")
    for _, requirement in ipairs(row.requires or {}) do
      detail("Needs", requirement)
    end
    for _, note in ipairs(row.notes or {}) do
      detail("Note", note, "AdeAgentsMuted")
    end
    if outcome and outcome.phase == "failed" then
      detail("Error", outcome.message, "AdeAgentsError")
    end
    if row.log and #row.log > 0 and section ~= "running" then
      b.add({ { "      " }, { "Last log", "AdeAgentsHeading", 12 } }, row.id)
      add_log(b, row, DETAIL_LOG_LINES, width)
    end
  end
end

local HELP = {
  { "i", "install the agent under the cursor" },
  { "u", "update it (no-op when already at the latest version)" },
  { "U", "update every outdated managed agent" },
  { "X", "uninstall the managed copy" },
  { "C", "check npm for newer versions" },
  { "x", "cancel the running install (service backend)" },
  { "<CR>", "expand / collapse details" },
  { "s", "switch the chat to this agent" },
  { "r", "refresh" },
  { "g?", "toggle this help" },
  { "q", "close" },
}

---Render the whole window.
---@param rows table[]
---@param opts {expanded?: table<string, boolean>, spinner?: string, help?: boolean,
---  checking?: boolean, toolchain?: string|nil, width?: integer, selected_id?: string|nil}|nil
---@return {lines: string[], hls: table[], ids: table<integer, string>, headlines: {lnum: integer, id: string}[]}
function M.render(rows, opts)
  opts = opts or {}
  opts.expanded = opts.expanded or {}
  opts.spinner = opts.spinner or frames()[1]
  local width = math.max(54, tonumber(opts.width) or 86)
  local b = builder()

  local groups = { running = {}, installed = {}, available = {}, external = {} }
  local outdated_count = 0
  local max_id = 6
  for _, row in ipairs(rows or {}) do
    local sec = M.section(row)
    local list = groups[sec]
    list[#list + 1] = row
    if row.outdated then
      outdated_count = outdated_count + 1
    end
    max_id = math.max(max_id, float.dw(row.id))
  end
  local name_col = math.min(20, max_id) + 1

  -- Top status bar (matches `Models & Agents` and `Running Agents`).
  local top = float.new_line()
  local refresh_glyph = Icons.glyph("refresh", "↻")
  if opts.checking then
    float.add_chunk(top, " " .. opts.spinner .. " Checking for newer versions…", "AdeAgentsPending", 15)
  else
    local parts = {}
    if #groups.running > 0 then
      parts[#parts + 1] = { string.format("%d running", #groups.running), "AdeAgentsPending" }
    end
    if #groups.installed > 0 then
      parts[#parts + 1] = { string.format("%d installed", #groups.installed), "AdeAgentsMuted" }
    end
    if #groups.available > 0 then
      parts[#parts + 1] = { string.format("%d available", #groups.available), "AdeAgentsMuted" }
    end
    if #groups.external > 0 then
      parts[#parts + 1] = { string.format("%d unmanaged", #groups.external), "AdeAgentsMuted" }
    end
    if outdated_count > 0 then
      parts[#parts + 1] = {
        string.format("%d update%s", outdated_count, outdated_count == 1 and "" or "s"),
        "AdeAgentsUpdate",
      }
    end
    if #parts == 0 then
      float.add_chunk(top, " No agents configured", "AdeAgentsMuted", 12)
    else
      float.add_chunk(top, " ")
      for i, part in ipairs(parts) do
        if i > 1 then
          float.add_chunk(top, " · ", FHL.separator, 12)
        end
        float.add_chunk(top, part[1], part[2], 12)
      end
    end
  end
  local pad = math.max(1, width - float.dw(float.line_text(top)) - float.dw(refresh_glyph) - 1)
  float.add_chunk(top, string.rep(" ", pad))
  float.add_chunk(top, refresh_glyph, FHL.refresh, 15)
  b.add_line_builder(top)
  b.add_line_builder(float.rule(width))

  if opts.toolchain then
    b.add({
      { "  " .. marker("agent_warning"), FHL.warn, 15 },
      { float.truncate(opts.toolchain, math.max(16, width - 6)), FHL.warn, 15 },
    })
  end

  if opts.help then
    b.add({ { "  Keys", "AdeAgentsHeading", 12 } })
    for _, entry in ipairs(HELP) do
      b.add({
        { "    " },
        { string.format("%-6s", entry[1]), "AdeAgentsKey", 15 },
        { entry[2], "AdeAgentsMuted", 12 },
      })
    end
    b.add({ { "  " .. string.rep("─", math.max(4, width - 4)), FHL.separator, 5 } })
  end

  local sections = {
    { "running", "Running" },
    { "installed", "Installed" },
    { "available", "Available" },
    { "external", "Not managed" },
  }
  local shown_sections = 0
  for _, section in ipairs(sections) do
    local list = groups[section[1]]
    if #list > 0 then
      if shown_sections > 0 then
        b.add({ { "  " .. string.rep("─", math.max(4, width - 4)), FHL.separator, 5 } })
      end
      shown_sections = shown_sections + 1
      b.add({
        { "  " .. section[2], "AdeAgentsHeading", 12 },
        { string.format(" (%d)", #list), "AdeAgentsMuted", 12 },
      })
      for _, row in ipairs(list) do
        add_row(b, row, opts, width, name_col)
      end
    end
  end

  b.add_line_builder(float.rule(width))
  b.add_line_builder(float.footer({
    { "i", "install" },
    { "u", "update" },
    { "U", "all" },
    { "X", "remove" },
    { "C", "check" },
    { "x", "cancel" },
    { "<CR>", "details" },
    { "s", "use" },
    { "g?", "help" },
    { "q", "close" },
  }, width, { key_hl = "AdeAgentsKey", text_hl = "AdeAgentsMuted" }))
  return b
end

---@param deps {manager: table, on_use: fun(id: string), config: fun(): table}
---@return table
function M.new(deps)
  return setmetatable({
    deps = deps,
    win = nil,
    buf = nil,
    augroup = nil,
    expanded = {},
    help = false,
    ids = {},
    headlines = {},
    selected_id = nil,
    width = 86,
    frame = 1,
    timer = nil,
  }, { __index = M })
end

function M:stop_timer()
  if self.timer then
    pcall(function()
      self.timer:stop()
      self.timer:close()
    end)
    self.timer = nil
  end
end

---Animate the spinner only while something is running.
function M:sync_timer()
  local manager = self.deps.manager
  local active = (manager.busy and manager:busy()) or (manager.is_checking and manager:is_checking())
  if active and not self.timer and self:is_open() then
    self.timer = vim.uv.new_timer()
    self.timer:start(
      100,
      100,
      vim.schedule_wrap(function()
        if not self:is_open() then
          self:stop_timer()
          return
        end
        self.frame = self.frame % #frames() + 1
        self:refresh()
      end)
    )
  elseif not active then
    self:stop_timer()
  end
end

function M:close()
  self:stop_timer()
  if self.win and vim.api.nvim_win_is_valid(self.win) then
    pcall(vim.api.nvim_win_close, self.win, true)
  end
  self.win = nil
  if self.augroup then
    pcall(vim.api.nvim_del_augroup_by_id, self.augroup)
    self.augroup = nil
  end
end

---The agent on the cursor line (or the currently selected agent).
---@return string|nil
function M:current_id()
  if not self:is_open() then
    return nil
  end
  local lnum = vim.api.nvim_win_get_cursor(self.win)[1]
  return self.ids[lnum] or self.selected_id
end

---Redraw from the manager's current state, keeping selection on the same agent.
---@param opts {keep_selected?: boolean}|nil
function M:refresh(opts)
  if not (self.buf and vim.api.nvim_buf_is_valid(self.buf)) then
    return
  end
  local manager = self.deps.manager
  local rows = manager:list()
  local cursor_id = self.selected_id
  if self:is_open() and not (opts and opts.keep_selected) then
    local lnum = vim.api.nvim_win_get_cursor(self.win)[1]
    if self.ids[lnum] then
      cursor_id = self.ids[lnum]
    end
  end
  local valid_id = false
  if cursor_id then
    for _, row in ipairs(rows or {}) do
      if row.id == cursor_id then
        valid_id = true
        break
      end
    end
  end
  if not valid_id then
    cursor_id = nil
    local first_probe = M.render(rows, {
      expanded = self.expanded,
      spinner = frames()[self.frame],
      help = self.help,
      checking = manager.is_checking and manager:is_checking() or false,
      toolchain = self.toolchain_problem,
      width = self.width,
    })
    if first_probe.headlines[1] then
      cursor_id = first_probe.headlines[1].id
    end
  end
  self.selected_id = cursor_id

  local rendered = M.render(rows, {
    expanded = self.expanded,
    spinner = frames()[self.frame],
    help = self.help,
    checking = manager.is_checking and manager:is_checking() or false,
    toolchain = self.toolchain_problem,
    width = self.width,
    selected_id = self.selected_id,
  })
  self.ids = rendered.ids
  self.headlines = rendered.headlines
  vim.bo[self.buf].modifiable = true
  vim.api.nvim_buf_set_lines(self.buf, 0, -1, false, rendered.lines)
  vim.bo[self.buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(self.buf, NS, 0, -1)
  for _, hl in ipairs(rendered.hls) do
    pcall(vim.api.nvim_buf_set_extmark, self.buf, NS, hl[1], hl[2], {
      end_col = hl[3],
      hl_group = hl[4],
      priority = hl[5] or 12,
    })
  end

  if self:is_open() then
    local target_height = math.max(8, math.min(#rendered.lines, (vim.o.lines or 24) - 6))
    local row_pos, col_pos = float.center(self.width, target_height)
    pcall(vim.api.nvim_win_set_config, self.win, {
      relative = "editor",
      width = self.width,
      height = target_height,
      row = row_pos,
      col = col_pos,
    })
    local target
    if self.selected_id then
      for _, h in ipairs(self.headlines) do
        if h.id == self.selected_id then
          target = h.lnum
          break
        end
      end
    end
    if not target and self.headlines[1] then
      target = self.headlines[1].lnum
    end
    if target then
      pcall(vim.api.nvim_win_set_cursor, self.win, { target, 0 })
    end
  end
  self:sync_timer()
end

---Move selection across agent headlines.
---@param delta integer
function M:move(delta)
  local list = self.headlines or {}
  if #list == 0 then
    return
  end
  local current = self:current_id() or self.selected_id
  local index = 1
  for i, h in ipairs(list) do
    if h.id == current then
      index = i
      break
    end
  end
  index = math.max(1, math.min(#list, index + delta))
  self.selected_id = list[index].id
  self:refresh({ keep_selected = true })
end

---Put the cursor on an agent's headline.
---@param id string
function M:focus_agent(id)
  self.selected_id = id
  self:refresh({ keep_selected = true })
end

---@param lhs string
---@param fn fun()
function M:map(lhs, fn)
  vim.keymap.set("n", lhs, fn, { buffer = self.buf, nowait = true, silent = true })
end

---Run `fn(id)` for the agent under the cursor.
---@param fn fun(id: string)
---@return fun()
function M:on_agent(fn)
  return function()
    local id = self:current_id()
    if id then
      fn(id)
    else
      vim.notify("ade.nvim: move the cursor onto an agent", vim.log.levels.INFO)
    end
  end
end

---Check node/npm once per window open and surface a missing toolchain.
function M:probe_toolchain()
  local cfg = self.deps.config and self.deps.config() or {}
  local manager_cfg = type(cfg.manager) == "table" and cfg.manager or {}
  local problem
  if vim.fn.executable(manager_cfg.node or "node") ~= 1 then
    problem = "node was not found; managed agents need Node.js 22+"
  elseif vim.fn.executable(manager_cfg.npm or "npm") ~= 1 then
    problem = "npm was not found; installs need npm"
  end
  self.toolchain_problem = problem
end

function M:open()
  define_highlights()
  if self:is_open() then
    vim.api.nvim_set_current_win(self.win)
    self:refresh()
    return
  end
  self.buf = vim.api.nvim_create_buf(false, true)
  vim.bo[self.buf].buftype = "nofile"
  vim.bo[self.buf].bufhidden = "wipe"
  vim.bo[self.buf].swapfile = false
  vim.bo[self.buf].filetype = "ade_agents"
  vim.bo[self.buf].modifiable = false
  self.width = math.min(104, math.max(60, (vim.o.columns or 80) - 8))
  local height = math.max(8, math.min(16, (vim.o.lines or 24) - 6))
  self.win = vim.api.nvim_open_win(
    self.buf,
    true,
    float.win_config({
      title = "Agent Packages",
      width = self.width,
      height = height,
    })
  )
  float.style_window(self.win, { cursorline = false, wrap = false })
  self:probe_toolchain()
  self:refresh()

  local manager = self.deps.manager
  self:map("j", function()
    self:move(1)
  end)
  self:map("<Down>", function()
    self:move(1)
  end)
  self:map("<C-n>", function()
    self:move(1)
  end)
  self:map("k", function()
    self:move(-1)
  end)
  self:map("<Up>", function()
    self:move(-1)
  end)
  self:map("<C-p>", function()
    self:move(-1)
  end)
  self:map("G", function()
    local list = self.headlines or {}
    if #list > 0 then
      self.selected_id = list[#list].id
      self:refresh({ keep_selected = true })
    end
  end)
  self:map("gg", function()
    local list = self.headlines or {}
    if #list > 0 then
      self.selected_id = list[1].id
      self:refresh({ keep_selected = true })
    end
  end)
  self:map(
    "i",
    self:on_agent(function(id)
      manager:install(id)
    end)
  )
  self:map(
    "u",
    self:on_agent(function(id)
      manager:update(id)
    end)
  )
  self:map("U", function()
    if manager.update_all then
      manager:update_all()
    end
  end)
  local uninstall = self:on_agent(function(id)
    manager:uninstall(id)
  end)
  self:map("X", uninstall)
  self:map("d", uninstall)
  self:map("C", function()
    if manager.check_outdated then
      manager:check_outdated()
      self:refresh()
    end
  end)
  self:map(
    "x",
    self:on_agent(function(id)
      local running = (manager.task_of and manager:task_of(id)) or (manager.busy and manager:busy(id))
      if not running then
        return
      end
      if manager.cancel and manager:cancel(id) then
        return
      end
      local task = manager.task_of and manager:task_of(id)
      if task and task.foreign then
        -- The service answers only the front end that sent the request.
        manager.notify(id .. ": this task was started by another Neovim", vim.log.levels.WARN)
      elseif not (manager.can_cancel and manager:can_cancel(id)) then
        -- The direct backend has no way to stop a running npm (PROTOCOL 16.3
        -- moves cancellation into the service).
        manager.notify("cancelling is not supported by the current backend", vim.log.levels.WARN)
      end
    end)
  )
  self:map(
    "<CR>",
    self:on_agent(function(id)
      self.expanded[id] = not self.expanded[id] or nil
      self:refresh()
      self:focus_agent(id)
    end)
  )
  self:map(
    "s",
    self:on_agent(function(id)
      self:close()
      self.deps.on_use(id)
    end)
  )
  self:map("r", function()
    self:refresh()
  end)
  self:map("g?", function()
    self.help = not self.help
    self:refresh()
  end)
  self:map("q", function()
    self:close()
  end)
  self:map("<Esc>", function()
    self:close()
  end)
  self:map("<LeftMouse>", function()
    if not self:is_open() then
      return
    end
    local pos = vim.fn.getmousepos()
    if not pos or pos.winid ~= self.win then
      return
    end
    local lnum = tonumber(pos.line) or 0
    if lnum == 1 and (tonumber(pos.column) or 0) >= self.width - 2 then
      if manager.check_outdated then
        manager:check_outdated()
      end
      self:refresh()
      return
    end
    if self.ids[lnum] then
      self.selected_id = self.ids[lnum]
      self:refresh({ keep_selected = true })
    end
  end)

  self.augroup = vim.api.nvim_create_augroup("AdeAgentManager", { clear = true })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = self.augroup,
    buffer = self.buf,
    callback = function()
      self:stop_timer()
      self.win = nil
      self.buf = nil
    end,
  })
  vim.api.nvim_create_autocmd("WinLeave", {
    group = self.augroup,
    buffer = self.buf,
    callback = function()
      vim.schedule(function()
        local manager = self.deps.manager
        if manager and (manager.asking or 0) > 0 then
          return
        end
        self:close()
      end)
    end,
  })

  -- Like Mason, look for newer versions in the background on open, at most
  -- once every ten minutes. Only `npm view`; nothing is installed.
  if manager.check_outdated then
    local last = manager.checked_at
    if not last or vim.uv.now() - last > 10 * 60 * 1000 then
      manager:check_outdated()
      self:refresh()
    end
  end
end

---Whether the window is showing.
---@return boolean
function M:is_open()
  return self.win ~= nil and vim.api.nvim_win_is_valid(self.win)
end

return M
