-- Scoped inline prompt float & source buffer range/running marks.
--
-- Shares the unified `AdeFloat*` capsule visual language:
--   * Top border: solid capsule `Inline Edit` + agent/model + line range
--   * Body: 1-cell left inset, empty-state placeholder, auto-growing height
--   * Bottom border: `diff` / `write` mode pill + keycap hints (chat-consistent `<C-s>` submit)
--   * Source buffer: persistent soft selection tint while prompting, plus a
--     running virtual-text indicator while the agent executes.
local M = {}

local anchor = require("ade.inline.anchor")
local icons = require("ade.ui.icons")
local keymaps = require("ade.ui.keymaps")

local placeholder_ns = vim.api.nvim_create_namespace("ade.inline.placeholder")
local source_ns = vim.api.nvim_create_namespace("ade.inline.marks")

local state
local running_timers = {}

local function dw(text)
  return vim.api.nvim_strwidth(tostring(text or ""))
end

local function truncate(text, max)
  local s = (tostring(text or ""):gsub("[\r\n]+", " "))
  max = math.max(0, tonumber(max) or 0)
  if max == 0 then
    return ""
  end
  if dw(s) <= max then
    return s
  end
  if max == 1 then
    return "…"
  end
  local out, used = {}, 0
  local n = vim.fn.strchars(s)
  for i = 0, n - 1 do
    local ch = vim.fn.strcharpart(s, i, 1)
    local w = dw(ch)
    if used + w > max - 1 then
      break
    end
    out[#out + 1] = ch
    used = used + w
  end
  return table.concat(out) .. "…"
end

local function window_opts(cfg)
  return (cfg and cfg.inline and cfg.inline.window) or {}
end

local function has_border(border)
  return border ~= "none" and border ~= "" and border ~= false
end

---Resolve the horizontal border glyph used to span the gap between left mode
---pill and right keycap hints on the bottom border.
---@param border any
---@return string
local function bottom_fill_char(border)
  if type(border) == "table" and type(border[6]) == "string" and border[6] ~= "" then
    return border[6]
  end
  if border == "double" then
    return "═"
  end
  if border == "solid" or border == "shadow" then
    return " "
  end
  return "─"
end

---Resolve the configured composer send key(s) so inline submit matches chat.
---@param cfg table|nil
---@return {mode: string, lhs: string}[] pairs
---@return string display_lhs
local function send_keys(cfg)
  local raw = cfg and cfg.keymaps and cfg.keymaps.input and cfg.keymaps.input.send
  if raw == nil then
    raw = "<C-s>"
  end
  local expanded = keymaps.expand(raw, { "n", "i" })
  if #expanded == 0 then
    expanded = { { mode = "n", lhs = "<C-s>" }, { mode = "i", lhs = "<C-s>" } }
  end
  local label = expanded[1].lhs
  for _, entry in ipairs(expanded) do
    if entry.mode == "i" then
      label = entry.lhs
      break
    end
  end
  return expanded, label
end

---@param range {first?: integer, last?: integer, free?: boolean}|nil
---@return string
local function format_range(range)
  if type(range) ~= "table" or not range.first then
    return ""
  end
  local first = tonumber(range.first) or 1
  local last = tonumber(range.last) or first
  if range.free or last <= first then
    return string.format("L%d", first)
  end
  return string.format("L%d–%d (%dL)", first, last, last - first + 1)
end

---@param s table
---@param width integer
---@return table chunks
local function build_title(s, width)
  local groups = window_opts(s.config).highlights or {}
  local title_hl = groups.title or "AdeInlineTitle"
  local border_hl = groups.border or "AdeInlineBorder"
  local avail = math.max(12, width - 2)
  local badge = " Inline Edit "
  local chunks = { { badge, title_hl } }
  local used = dw(badge)

  if s.agent or s.model or s.range then
    local ui_cfg = (s.config and s.config.ui) or {}
    local ic = icons.get(ui_cfg.icons ~= false, ui_cfg.icon_overrides)
    local icon = icons.chat_agent_icon(ic, ui_cfg.icon_overrides, s.agent, s.profile)
    local target = (type(s.model) == "string" and s.model ~= "") and s.model or s.agent or ""
    local range_label = format_range(s.range)
    local suffix = range_label ~= "" and (" · " .. range_label) or ""
    local prefix = icon ~= "" and (icon .. " ") or ""
    local room = avail - used - 2 -- leading & trailing spaces
    if room > 4 then
      local budget_target = room - dw(prefix) - dw(suffix)
      if budget_target < 4 and suffix ~= "" then
        -- Drop range before truncating the model to gibberish on tiny windows.
        suffix = ""
        budget_target = room - dw(prefix)
      end
      local shown = target ~= "" and truncate(target, math.max(0, budget_target)) or ""
      if shown ~= "" or suffix ~= "" then
        chunks[#chunks + 1] = { " ", border_hl }
        if prefix ~= "" and shown ~= "" then
          chunks[#chunks + 1] = { prefix, "AdeFloatQuery" }
        end
        if shown ~= "" then
          chunks[#chunks + 1] = { shown, "AdeFloatQuery" }
        end
        if suffix ~= "" then
          chunks[#chunks + 1] = { suffix, "AdeFloatDescription" }
        end
        chunks[#chunks + 1] = { " ", border_hl }
      end
    end
    return chunks
  end

  if type(s.status) == "string" and s.status ~= "" then
    local extra = " " .. truncate(s.status, math.max(0, avail - used - 2)) .. " "
    if dw(extra) > 2 then
      chunks[#chunks + 1] = { extra, "AdeFloatDescription" }
    end
  end
  return chunks
end

---@param s table
---@param width integer
---@return table chunks
local function build_footer(s, width)
  local groups = window_opts(s.config).highlights or {}
  local border_hl = groups.border or "AdeInlineBorder"
  local mode = s.review_mode == "write" and "write" or "diff"
  local mode_hl = mode == "write" and "AdeInlineModeWrite" or "AdeInlineModeDiff"
  local mode_text = " " .. mode .. " "
  local left = {
    { " ", border_hl },
    { mode_text, mode_hl },
  }
  local left_w = 1 + dw(mode_text)

  local send_label = s.send_label or "<C-s>"
  local all_hints = {
    { send_label, "submit" },
    { "<C-d>", "mode" },
    { "<CR>", "newline" },
    { "Esc", "close" },
  }

  local function measure_hints(list)
    local total = 1 -- trailing space
    for i, item in ipairs(list) do
      total = total + (i == 1 and 1 or 2) + dw(item[1]) + 1 + dw(item[2])
    end
    return total
  end

  local inner = math.max(10, width - 2)
  local chosen = {}
  for count = #all_hints, 1, -1 do
    local slice = {}
    for i = 1, count do
      slice[i] = all_hints[i]
    end
    if left_w + 2 + measure_hints(slice) <= inner then
      chosen = slice
      break
    end
  end

  local chunks = {}
  for _, c in ipairs(left) do
    chunks[#chunks + 1] = c
  end
  if #chosen > 0 then
    local right_w = measure_hints(chosen)
    local gap = math.max(1, inner - left_w - right_w)
    local fill = bottom_fill_char(window_opts(s.config).border or "rounded")
    chunks[#chunks + 1] = { " " .. string.rep(fill, math.max(0, gap - 1)), border_hl }
    for i, item in ipairs(chosen) do
      chunks[#chunks + 1] = { i == 1 and " " or "  ", "AdeFloatFooter" }
      chunks[#chunks + 1] = { item[1], "AdeFloatKey" }
      chunks[#chunks + 1] = { " " .. item[2], "AdeFloatFooter" }
    end
    chunks[#chunks + 1] = { " ", border_hl }
  else
    chunks[#chunks + 1] = { " ", border_hl }
  end
  return chunks
end

---Estimate wrapped visual line count inside the prompt buffer.
---@param buf integer
---@param text_width integer
---@return integer
local function visual_line_count(buf, text_width)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return 1
  end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local usable = math.max(1, text_width)
  local total = 0
  for _, line in ipairs(lines) do
    local w = dw(line)
    total = total + math.max(1, math.ceil(w / usable))
  end
  return math.max(1, total)
end

---@param s table
local function update_placeholder(s)
  if not s or not s.buf or not vim.api.nvim_buf_is_valid(s.buf) then
    return
  end
  vim.api.nvim_buf_clear_namespace(s.buf, placeholder_ns, 0, -1)
  local lines = vim.api.nvim_buf_get_lines(s.buf, 0, 2, false)
  if #lines == 1 and lines[1] == "" then
    vim.api.nvim_buf_set_extmark(s.buf, placeholder_ns, 0, 0, {
      virt_text = { { "Describe the edit…", "AdeInlinePlaceholder" } },
      virt_text_pos = "overlay",
      hl_mode = "combine",
    })
  end
end

---Float geometry for the current state. With `follow_cursor` the source cursor is
---sampled on every call; otherwise the cell captured at open time is reused so
---scrolling does not drag the prompt along.
---@param s table
---@return table|nil
local function geometry(s)
  local opts = window_opts(s.config)
  local prompt = opts.prompt or {}
  s.prompt = prompt
  local width = prompt.width or 72
  local min_h = math.max(1, tonumber(prompt.height) or 2)
  local max_h = math.max(min_h, tonumber(prompt.max_height) or 8)
  local height = min_h
  if s.buf and vim.api.nvim_buf_is_valid(s.buf) then
    -- Subtract 1 cell for `statuscolumn = " "` left padding.
    local needed = visual_line_count(s.buf, math.max(1, width - 2))
    height = math.max(min_h, math.min(max_h, needed))
  end
  local g = anchor.place({
    source = s.source,
    cursor = s.cursor,
    anchor_cell = (prompt.follow_cursor == false) and s.anchor_cell or nil,
    placement = prompt.placement or "cursor",
    width = width,
    height = height,
    offset = prompt.offset,
  })
  if not g then
    return nil
  end
  g.style = (opts.style == "default") and nil or "minimal"
  g.border = opts.border or "rounded"
  if has_border(g.border) then
    g.title = build_title(s, g.width)
    g.title_pos = opts.title_pos or "left"
    g.footer = build_footer(s, g.width)
    g.footer_pos = "left"
  end
  return g
end

---`winhighlight` mapping for the chrome. `style = "minimal"` installs its own
---Normal/FloatBorder mapping, so this must be assigned after the window exists.
---@param cfg table|nil
---@return string
local function winhighlight(cfg)
  local groups = window_opts(cfg).highlights or {}
  local normal = groups.normal or "AdeInlinePrompt"
  local border = groups.border or "AdeInlineBorder"
  local title = groups.title or "AdeInlineTitle"
  return table.concat({
    "Normal:" .. normal,
    "NormalNC:" .. normal,
    "FloatBorder:" .. border,
    "FloatTitle:" .. title,
    "FloatFooter:" .. border,
  }, ",")
end

local function stop_running_timer(bufnr)
  local timer = running_timers[bufnr]
  if timer then
    running_timers[bufnr] = nil
    pcall(timer.stop, timer)
    pcall(timer.close, timer)
  end
end

---Clear selection and running marks on a source buffer.
---@param bufnr integer|nil
function M.clear_marks(bufnr)
  if not bufnr then
    return
  end
  stop_running_timer(bufnr)
  if vim.api.nvim_buf_is_valid(bufnr) then
    pcall(vim.api.nvim_buf_clear_namespace, bufnr, source_ns, 0, -1)
  end
end

---Highlight the target range in the source buffer so the user retains visual
---context after leaving Visual mode to type the inline instruction.
---@param sel table|nil
function M.mark_selection(sel)
  if type(sel) ~= "table" or not sel.bufnr or not vim.api.nvim_buf_is_valid(sel.bufnr) then
    return
  end
  M.clear_marks(sel.bufnr)
  local line_count = vim.api.nvim_buf_line_count(sel.bufnr)
  for _, range in ipairs(sel.ranges or {}) do
    local s_row = math.max(0, math.min(line_count - 1, range.start_row or 0))
    local e_row = math.max(s_row, math.min(line_count - 1, range.end_row or s_row))
    if sel.linewise or sel.free then
      for row = s_row, e_row do
        pcall(vim.api.nvim_buf_set_extmark, sel.bufnr, source_ns, row, 0, {
          line_hl_group = "AdeInlineSelection",
          priority = 40,
        })
      end
    else
      local line_len = #(vim.api.nvim_buf_get_lines(sel.bufnr, e_row, e_row + 1, false)[1] or "")
      local s_col = math.max(0, range.start_col or 0)
      local e_col = math.min(line_len, math.max(s_col, range.end_col or line_len))
      pcall(vim.api.nvim_buf_set_extmark, sel.bufnr, source_ns, s_row, s_col, {
        end_row = e_row,
        end_col = e_col,
        hl_group = "AdeInlineSelection",
        priority = 40,
      })
    end
  end
end

---Keep the target selection highlighted and display an animated virtual-text
---status badge while the inline edit executes.
---@param sel table|nil
---@param opts {label?: string, config?: table}|nil
function M.mark_running(sel, opts)
  if type(sel) ~= "table" or not sel.bufnr or not vim.api.nvim_buf_is_valid(sel.bufnr) then
    return
  end
  M.mark_selection(sel)
  opts = opts or {}
  local cfg = opts.config or {}
  local ui_cfg = cfg.ui or {}
  local tb_cfg = ui_cfg.toolbar or {}
  local ic = icons.get(ui_cfg.icons ~= false, ui_cfg.icon_overrides)
  local frames = icons.frames(ui_cfg.icons ~= false, ui_cfg.icon_overrides)
  local fallback_glyph = ic.tool_run ~= "" and ic.tool_run or "*"
  local label = (type(opts.label) == "string" and opts.label ~= "") and ("Editing with " .. opts.label) or "Editing"
  local line_count = vim.api.nvim_buf_line_count(sel.bufnr)
  local row = math.max(0, math.min(line_count - 1, (sel.first or 1) - 1))
  local mark_id = nil
  local frame_idx = 1

  local function paint()
    if not vim.api.nvim_buf_is_valid(sel.bufnr) then
      stop_running_timer(sel.bufnr)
      return
    end
    local glyph = (type(frames) == "table" and #frames > 0) and frames[frame_idx] or fallback_glyph
    local text = string.format(" %s %s… (:Ade inline stop) ", glyph, label)
    local ok, id = pcall(vim.api.nvim_buf_set_extmark, sel.bufnr, source_ns, row, 0, {
      id = mark_id,
      virt_text = { { "  " }, { text, "AdeInlineRunning" } },
      virt_text_pos = "eol",
      hl_mode = "combine",
      priority = 50,
    })
    if ok then
      mark_id = id
    end
  end

  paint()
  if tb_cfg.animate ~= false and type(frames) == "table" and #frames > 1 then
    local interval = tonumber(tb_cfg.animation_interval) or 120
    local timer = vim.uv.new_timer()
    if timer then
      running_timers[sel.bufnr] = timer
      timer:start(interval, interval, function()
        frame_idx = (frame_idx % #frames) + 1
        vim.schedule(paint)
      end)
    end
  end
end

function M.text()
  if not state or not vim.api.nvim_buf_is_valid(state.buf) then
    return ""
  end
  return table.concat(vim.api.nvim_buf_get_lines(state.buf, 0, -1, false), "\n")
end

function M.is_open()
  return state ~= nil and vim.api.nvim_win_is_valid(state.win)
end

function M.close(reason)
  if not state then
    return
  end
  local s = state
  local text = M.text()
  state = nil
  pcall(vim.api.nvim_del_augroup_by_id, s.group)
  local focused = vim.api.nvim_get_current_win() == s.win
  if vim.api.nvim_win_is_valid(s.win) then
    pcall(vim.api.nvim_win_close, s.win, true)
  end
  if vim.api.nvim_buf_is_valid(s.buf) then
    pcall(vim.api.nvim_buf_delete, s.buf, { force = true })
  end
  if focused and vim.api.nvim_win_is_valid(s.source) then
    vim.api.nvim_set_current_win(s.source)
  end
  if reason ~= "submit" and s.on_close then
    s.on_close(text)
  end
end

function M.reposition(force)
  if not state then
    return
  end
  local g = geometry(state)
  if not g or not vim.api.nvim_win_is_valid(state.win) then
    return M.close()
  end
  -- Avoid a `set_config` (and its redraw work) when nothing moved.
  local last = state.geometry
  if
    not force
    and last
    and last.row == g.row
    and last.col == g.col
    and last.width == g.width
    and last.height == g.height
  then
    return
  end
  state.geometry = g
  pcall(vim.api.nvim_win_set_config, state.win, g)
end

---Update the review mode pill (`"diff"` | `"write"`) or legacy status string.
---@param mode_or_text string
function M.set_status(mode_or_text)
  if not M.is_open() then
    return
  end
  if mode_or_text == "diff" or mode_or_text == "write" then
    state.review_mode = mode_or_text
  else
    state.status = mode_or_text
    if type(mode_or_text) == "string" then
      if mode_or_text:match("%f[%a]write%f[%A]") then
        state.review_mode = "write"
      elseif mode_or_text:match("%f[%a]diff%f[%A]") then
        state.review_mode = "diff"
      end
    end
  end
  M.reposition(true)
end

function M.open(opts)
  if not vim.api.nvim_win_is_valid(opts.source) then
    return false
  end
  M.close()
  local submit_pairs, submit_label = send_keys(opts.config)
  local s = {
    source = opts.source,
    config = opts.config,
    status = opts.title,
    agent = opts.agent,
    profile = opts.profile,
    model = opts.model,
    range = opts.range,
    review_mode = opts.review_mode or "diff",
    send_label = submit_label,
    on_close = opts.on_close,
  }
  s.anchor_cell = anchor.anchor(opts.source)
  s.buf = vim.api.nvim_create_buf(false, true)
  vim.bo[s.buf].bufhidden = "wipe"
  vim.bo[s.buf].buftype = "nofile"
  vim.bo[s.buf].swapfile = false
  vim.bo[s.buf].filetype = "ade_inline"
  if opts.text and opts.text ~= "" then
    vim.api.nvim_buf_set_lines(s.buf, 0, -1, false, vim.split(opts.text, "\n", { plain = true }))
  end
  local g = geometry(s)
  if not g then
    vim.api.nvim_buf_delete(s.buf, { force = true })
    return false
  end
  s.geometry = g
  local ok, win = pcall(vim.api.nvim_open_win, s.buf, true, g)
  if not ok then
    vim.api.nvim_buf_delete(s.buf, { force = true })
    return false
  end
  s.win = win
  s.group = vim.api.nvim_create_augroup("AdeInlineUI" .. s.buf, { clear = true })
  state = s

  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = "no"
  vim.wo[win].foldcolumn = "0"
  vim.wo[win].statuscolumn = " "
  vim.wo[win].cursorline = false
  vim.wo[win].winhighlight = winhighlight(s.config)

  update_placeholder(s)
  if opts.text and opts.text ~= "" then
    local lines = vim.api.nvim_buf_get_lines(s.buf, 0, -1, false)
    pcall(vim.api.nvim_win_set_cursor, win, { #lines, #lines[#lines] })
  end

  local function send()
    local text = M.text()
    if vim.trim(text) ~= "" then
      opts.on_submit(text)
    end
  end
  -- Match chat composer submit/newline semantics: `<C-s>` (or user's
  -- `keymaps.input.send`) submits in Normal & Insert; `<CR>` inserts a newline.
  for _, pair in ipairs(submit_pairs) do
    vim.keymap.set(pair.mode, pair.lhs, send, { buffer = s.buf, silent = true, desc = "Submit inline" })
  end
  vim.keymap.set({ "n", "i" }, "<Esc>", function()
    M.close()
  end, { buffer = s.buf, silent = true, desc = "Close inline prompt" })
  vim.keymap.set("n", "q", function()
    M.close()
  end, { buffer = s.buf, silent = true, desc = "Close inline prompt" })
  vim.keymap.set({ "n", "i" }, "<C-d>", function()
    if opts.on_toggle_review then
      M.set_status(opts.on_toggle_review())
    end
  end, { buffer = s.buf, silent = true, desc = "Toggle inline review mode" })

  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    group = s.group,
    buffer = s.buf,
    callback = function()
      if state == s then
        update_placeholder(s)
        M.reposition()
      end
    end,
  })
  -- Re-anchor when the source scrolls or the layout changes. `WinScrolled`
  -- fires for the float too, so only the source window is honoured.
  vim.api.nvim_create_autocmd({ "WinScrolled", "VimResized" }, {
    group = s.group,
    callback = function(event)
      if event.match == nil or event.match == "" or tonumber(event.match) == s.source then
        M.reposition()
      end
    end,
  })
  if s.prompt.follow_cursor ~= false then
    vim.api.nvim_create_autocmd("CursorMoved", {
      group = s.group,
      callback = function()
        if vim.api.nvim_get_current_win() == s.source then
          M.reposition()
        end
      end,
    })
  end
  vim.api.nvim_create_autocmd("WinClosed", {
    group = s.group,
    callback = function(event)
      if state == s and (tonumber(event.match) == s.win or tonumber(event.match) == s.source) then
        M.close()
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = s.group,
    buffer = s.buf,
    callback = function()
      if state == s then
        M.close()
      end
    end,
  })
  vim.cmd("startinsert!")
  return true
end

return M
