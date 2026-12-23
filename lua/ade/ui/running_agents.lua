-- Live Running Agents dashboard (`:Ade agents`).
--
-- Renders the view assembled by `ade.app.running_agents`: one row per agent
-- instance with status, agent icon/name, cwd, pid, active turns and pending
-- requests, bound threads/sessions/team badge, and uptime. Keys and clicks call
-- the app callbacks; the window itself owns no connection or lifecycle logic.
local float = require("ade.ui.float")
local highlights = require("ade.ui.highlights")
local icons = require("ade.ui.icons")
local model = require("ade.ui.session_browser.model")

local M = {}

local HL = {
  header = "AdeRunningHeader",
  heading = "AdeRunningHeading",
  key = "AdeRunningKey",
  muted = "AdeRunningMuted",
  name = "AdeRunningName",
  running = "AdeRunningRunning",
  waiting = "AdeRunningWaiting",
  idle = "AdeRunningIdle",
  stopping = "AdeRunningStopping",
  team = "AdeRunningTeam",
  error = "AdeRunningError",
}

local function define_highlights()
  -- Groups are centralized in `ade.ui.highlights` so they survive colorscheme
  -- changes; ensure defaults are applied if `open()` runs standalone.
  for _, name in pairs(HL) do
    local spec = highlights.groups[name]
    if spec then
      pcall(vim.api.nvim_set_hl, 0, name, vim.tbl_extend("force", { default = true }, spec))
    end
  end
end

local function one_line(value)
  return (tostring(value or ""):gsub("[\r\n]+", " "))
end

local function pad_right(text, width)
  return model.pad_right(tostring(text or ""), width)
end

local function truncate(text, width)
  return model.truncate(tostring(text or ""), width)
end

local function truncate_left(text, width)
  return model.truncate_left(tostring(text or ""), width)
end

local function status_icon(ic, status)
  if status == "running" then
    return icons.glyph("team_working", "●")
  elseif status == "waiting" then
    return icons.glyph("team_waiting", "?")
  elseif status == "stopping" then
    return ic.status_cancelling or icons.glyph("team_exited", "✕")
  end
  return icons.glyph("team_idle", "○")
end

local function status_hl(status)
  if status == "running" then
    return HL.running
  elseif status == "waiting" then
    return HL.waiting
  elseif status == "stopping" then
    return HL.stopping
  end
  return HL.idle
end

local function threads_text(row)
  local parts = {}
  if row.threads_count ~= nil then
    parts[#parts + 1] = string.format("threads %d", row.threads_count)
  elseif row.sessions ~= nil then
    parts[#parts + 1] = string.format("sessions %d", row.sessions)
  end
  if type(row.team) == "string" and row.team ~= "" then
    parts[#parts + 1] = "team " .. one_line(row.team)
  end
  if #parts == 0 then
    return "-"
  end
  return table.concat(parts, " ")
end

local function column_widths(width)
  local content = width - 1
  local status_w = 10
  local agent_w = 12
  local pid_w = 6
  local turns_w = 5
  local pending_w = 5
  local threads_w = 17
  local uptime_w = 6
  local gaps = 6
  local cwd_w = math.max(6, content - status_w - agent_w - pid_w - turns_w - pending_w - threads_w - uptime_w - gaps)
  return {
    content = content,
    status = status_w,
    agent = agent_w,
    cwd = cwd_w,
    pid = pid_w,
    turns = turns_w,
    pending = pending_w,
    threads = threads_w,
    uptime = uptime_w,
  }
end

---Render the whole window.
---@param view table
---@param width integer
---@return table
function M.render(view, width)
  local cols = column_widths(width)
  local ic = icons.get(view.use_icons, view.icon_overrides)
  local lines, spans, line_rows = {}, {}, {}
  local function add_line(chunks, row)
    local text, col = "", 0
    local l0 = #lines
    for _, chunk in ipairs(chunks) do
      local piece = (chunk[1] or ""):gsub("[\r\n]", " ")
      if piece ~= "" and chunk[2] then
        spans[#spans + 1] = { l0, col, col + #piece, chunk[2] }
      end
      text = text .. piece
      col = col + #piece
    end
    lines[#lines + 1] = text
    line_rows[#lines] = row
  end

  local footer_line = float.footer({
    { "<CR>", "focus" },
    { "n", "new" },
    { "x", "stop" },
    { "X", "force stop" },
    { "r", "refresh" },
    { "I", "install" },
    { "q", "close" },
  }, width, { key_hl = HL.key, text_hl = HL.muted })
  local count_text = tostring(#(view.rows or {})) .. " instance" .. (#(view.rows or {}) == 1 and "" or "s")
  local refresh_glyph = icons.glyph("refresh", "↻")
  local left_top = " " .. count_text .. " · live"
  local top_pad = math.max(1, width - float.dw(left_top) - float.dw(refresh_glyph) - 1)
  add_line({
    { left_top, HL.muted },
    { string.rep(" ", top_pad) },
    { refresh_glyph, HL.running },
  })
  add_line({ { string.rep("─", width), highlights.float.separator } })
  if view.loading then
    local glyph = ic.loading
    if glyph == nil then
      glyph = icons.glyph("loading", "⟳")
    end
    add_line({ { " " .. glyph .. (glyph ~= "" and " " or "") .. "Loading...", HL.running } })
  end
  if type(view.error) == "string" and view.error ~= "" then
    add_line({ { " ⚠ " .. one_line(view.error), HL.error } })
  end

  local rows = view.rows or {}
  if #rows == 0 then
    if view.mode == "direct" then
      add_line({ { "  No running agents (local agent is not connected)", HL.muted } })
    else
      add_line({ { "  No running agents", HL.muted } })
    end
    add_line({ { string.rep("─", width), highlights.float.separator } })
    local fchunks = {}
    local fpos = 0
    local ftext = float.line_text(footer_line)
    for _, sp in ipairs(footer_line.spans or {}) do
      if sp.s > fpos then
        fchunks[#fchunks + 1] = { ftext:sub(fpos + 1, sp.s) }
      end
      fchunks[#fchunks + 1] = { ftext:sub(sp.s + 1, sp.e), sp.hl }
      fpos = sp.e
    end
    if fpos < #ftext then
      fchunks[#fchunks + 1] = { ftext:sub(fpos + 1) }
    end
    add_line(fchunks)
    return { lines = lines, spans = spans, line_rows = line_rows }
  end

  local header_chunks = {
    { " " },
    { pad_right("STATUS", cols.status), HL.heading },
    { " " },
    { pad_right("AGENT", cols.agent), HL.heading },
    { " " },
    { pad_right("CWD", cols.cwd), HL.heading },
    { " " },
    { pad_right("PID", cols.pid), HL.heading },
    { " " },
    { pad_right("TURNS", cols.turns), HL.heading },
    { " " },
    { pad_right("PEND", cols.pending), HL.heading },
    { " " },
    { pad_right("THREADS/TEAM", cols.threads), HL.heading },
    { " " },
    { pad_right("UPTIME", cols.uptime), HL.heading },
  }
  add_line(header_chunks)

  for _, row in ipairs(rows) do
    local status = row.status or "idle"
    local status_text = status_icon(ic, status)
    if status_text ~= "" then
      status_text = status_text .. " "
    end
    status_text = status_text .. one_line(status)
    local agent_icon = icons.chat_agent_icon(ic, view.icon_overrides, row.agent, row.profile or row.agent)
    local agent_text = (agent_icon ~= "" and (agent_icon .. " ") or "") .. one_line(row.agent)
    local cwd_text = truncate_left(model.short_path(one_line(row.cwd or "")), cols.cwd)
    local pid_text = row.pid ~= nil and one_line(row.pid) or "-"
    local turns_text = one_line(row.turns_running or 0)
    local pending_text = one_line(row.pending_requests or 0)
    local bound_text = truncate(threads_text(row), cols.threads)
    local uptime_text = row.uptime ~= nil and row.uptime ~= "" and one_line(row.uptime) or "-"
    local chunks = {
      { " " },
      { pad_right(truncate(status_text, cols.status), cols.status), status_hl(status) },
      { " " },
      { pad_right(truncate(agent_text, cols.agent), cols.agent), HL.name },
      { " " },
      { pad_right(cwd_text, cols.cwd), HL.muted },
      { " " },
      { pad_right(truncate(pid_text, cols.pid), cols.pid), HL.muted },
      { " " },
      { pad_right(truncate(turns_text, cols.turns), cols.turns), turns_text ~= "0" and HL.waiting or HL.muted },
      { " " },
      { pad_right(truncate(pending_text, cols.pending), cols.pending), pending_text ~= "0" and HL.waiting or HL.muted },
      { " " },
      { pad_right(bound_text, cols.threads), row.team and HL.team or HL.muted },
      { " " },
      { pad_right(truncate(uptime_text, cols.uptime), cols.uptime), HL.muted },
    }
    add_line(chunks, row)
  end
  add_line({ { string.rep("─", width), highlights.float.separator } })
  local fchunks = {}
  local fpos = 0
  local ftext = float.line_text(footer_line)
  for _, sp in ipairs(footer_line.spans or {}) do
    if sp.s > fpos then
      fchunks[#fchunks + 1] = { ftext:sub(fpos + 1, sp.s) }
    end
    fchunks[#fchunks + 1] = { ftext:sub(sp.s + 1, sp.e), sp.hl }
    fpos = sp.e
  end
  if fpos < #ftext then
    fchunks[#fchunks + 1] = { ftext:sub(fpos + 1) }
  end
  add_line(fchunks)
  return { lines = lines, spans = spans, line_rows = line_rows }
end

---Open the running agents window.
---@param view table
---@return table handle
function M.open(view)
  define_highlights()
  local state = { view = view }
  local settled = false
  local busy = false
  local lines, line_rows, spans = {}, {}, {}
  local keys = {}
  local ns = vim.api.nvim_create_namespace("ade_running_agents")
  local width = math.max(76, math.min(136, vim.o.columns - 4))
  local prev_win = vim.api.nvim_get_current_win()

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "ade_running_agents"
  vim.bo[buf].modifiable = false

  local height = math.max(8, math.min(16, (vim.o.lines or 24) - 6))
  local win = vim.api.nvim_open_win(
    buf,
    true,
    float.win_config({
      title = "Running Agents",
      width = width,
      height = height,
    })
  )
  float.style_window(win, {
    winhighlight = highlights.picker_winhl(),
    cursorline = true,
    wrap = false,
  })

  local function close_window()
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
    if prev_win and vim.api.nvim_win_is_valid(prev_win) and prev_win ~= win then
      pcall(vim.api.nvim_set_current_win, prev_win)
    end
  end

  local function finish(fn)
    if settled then
      return
    end
    settled = true
    close_window()
    if type(state.view.on_close) == "function" then
      pcall(state.view.on_close)
    end
    if fn then
      fn()
    end
  end

  local function current_row()
    if not (vim.api.nvim_win_is_valid(win)) then
      return nil
    end
    local lnum = vim.api.nvim_win_get_cursor(win)[1]
    return line_rows[lnum]
  end

  local function render()
    if settled or not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_win_is_valid(win) then
      return
    end
    local rendered = M.render(state.view, width)
    lines = rendered.lines
    spans = rendered.spans
    local previous_instance = current_row() and current_row().instance or nil
    line_rows = rendered.line_rows
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    for _, span in ipairs(spans) do
      pcall(vim.api.nvim_buf_set_extmark, buf, ns, span[1], span[2], {
        end_col = span[3],
        hl_group = span[4],
      })
    end
    local target_height = math.max(8, math.min(#lines, (vim.o.lines or 24) - 4))
    pcall(vim.api.nvim_win_set_height, win, target_height)
    local target
    if previous_instance ~= nil then
      for lnum = 1, #lines do
        local row = line_rows[lnum]
        if row and row.instance == previous_instance then
          target = lnum
          break
        end
      end
    end
    if not target then
      for lnum = 1, #lines do
        if line_rows[lnum] then
          target = lnum
          break
        end
      end
    end
    pcall(vim.api.nvim_win_set_cursor, win, { target or 1, 0 })
  end

  local function move_row(delta)
    if not vim.api.nvim_win_is_valid(win) then
      return
    end
    local lnum = vim.api.nvim_win_get_cursor(win)[1]
    local candidate = lnum + delta
    while candidate >= 1 and candidate <= #lines do
      if line_rows[candidate] then
        pcall(vim.api.nvim_win_set_cursor, win, { candidate, 0 })
        return
      end
      candidate = candidate + delta
    end
  end

  local function map(lhs, fn)
    keys[lhs] = fn
    vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, silent = true })
  end

  local function with_row(fn)
    return function()
      local row = current_row()
      if row then
        fn(row)
      end
    end
  end

  map(
    "<CR>",
    with_row(function(row)
      if type(state.view.on_focus) == "function" then
        state.view.on_focus(row)
      end
    end)
  )
  map("n", function()
    if type(state.view.on_new) == "function" then
      state.view.on_new(current_row())
    end
  end)
  map(
    "x",
    with_row(function(row)
      if type(state.view.on_stop) == "function" then
        state.view.on_stop(row, false)
      end
    end)
  )
  map(
    "X",
    with_row(function(row)
      if type(state.view.on_stop) == "function" then
        state.view.on_stop(row, true)
      end
    end)
  )
  map("r", function()
    if type(state.view.on_refresh) == "function" then
      state.view.on_refresh()
    end
  end)
  map("I", function()
    if type(state.view.on_installer) == "function" then
      state.view.on_installer()
    end
  end)
  map("j", function()
    move_row(1)
  end)
  map("k", function()
    move_row(-1)
  end)
  map("<Down>", function()
    move_row(1)
  end)
  map("<Up>", function()
    move_row(-1)
  end)
  map("<C-n>", function()
    move_row(1)
  end)
  map("<C-p>", function()
    move_row(-1)
  end)
  map("q", function()
    finish(nil)
  end)
  map("<Esc>", function()
    finish(nil)
  end)
  map("<C-c>", function()
    finish(nil)
  end)
  map("<LeftMouse>", function()
    if not vim.api.nvim_win_is_valid(win) then
      return
    end
    local pos = vim.fn.getmousepos()
    if not pos or pos.winid ~= win then
      return
    end
    local lnum = tonumber(pos.line) or 0
    if line_rows[lnum] then
      pcall(vim.api.nvim_win_set_cursor, win, { lnum, 0 })
    end
  end)

  render()

  vim.api.nvim_create_autocmd("BufLeave", {
    buffer = buf,
    callback = function()
      if not busy then
        finish(nil)
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    callback = function()
      if not settled then
        settled = true
        if type(state.view.on_close) == "function" then
          pcall(state.view.on_close)
        end
      end
    end,
  })

  local handle = { win = win, buf = buf }
  function handle:update(next_view)
    if settled then
      return
    end
    if next_view then
      state.view = next_view
    end
    render()
  end
  function handle:set_busy(value)
    busy = value == true
  end
  function handle:close()
    finish(nil)
  end
  function handle:is_open()
    return not settled and vim.api.nvim_win_is_valid(win)
  end
  function handle:focus()
    if self:is_open() then
      pcall(vim.api.nvim_set_current_win, win)
    end
  end
  function handle:lines()
    return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  end
  function handle:current_row()
    return current_row()
  end
  function handle:press(key)
    local fn = keys[key]
    if fn then
      fn()
    end
  end
  return handle
end

return M
