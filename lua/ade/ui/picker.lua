-- Built-in floating selector styled after `ade.ui.model_switcher`.
--
-- All choice pickers (models, modes, thinking levels, permissions, `@file`,
-- team actions, etc.) go through this single built-in float with zero external
-- picker dependencies (`snacks`, `telescope`, `fzf-lua`, `vim.ui.select`).
-- Confirmations and free-text prompts use Neovim's `vim.ui.input` directly.
local float = require("ade.ui.float")
local highlights = require("ade.ui.highlights")

local HL = highlights.picker
local FHL = highlights.float

local M = {}

---@class AdePickerItem
---@field label string
---@field description string|nil
---@field value any

---Case-insensitive subsequence match, returning the byte ranges it covered.
---
---Ranges are 0-based and half-open, ready to hand to `nvim_buf_set_extmark`.
---Adjacent characters are merged into one range so a multi-character match is a
---single highlight instead of one mark per letter.
---@param needle string
---@param haystack string
---@return {s: integer, e: integer}[]|nil ranges, or nil when there is no match
function M.fuzzy_ranges(needle, haystack)
  local ranges = {}
  if needle == "" then
    return ranges
  end
  local hay = haystack:lower()
  local needle_lower = needle:lower()
  local pos = 1
  for i = 1, #needle_lower do
    local found = hay:find(needle_lower:sub(i, i), pos, true)
    if not found then
      return nil
    end
    local last = ranges[#ranges]
    if last and last.e == found - 1 then
      last.e = found
    else
      ranges[#ranges + 1] = { s = found - 1, e = found }
    end
    pos = found + 1
  end
  return ranges
end

---Case-insensitive subsequence match, the same idea as a fuzzy finder.
---@param needle string
---@param haystack string
---@return boolean
local function fuzzy(needle, haystack)
  return M.fuzzy_ranges(needle, haystack) ~= nil
end

---Format one item into a single line, keeping the description readable.
---@param item AdePickerItem
---@param width integer|nil
---@return string
local function format_item(item, width)
  local label = item.label or tostring(item.value)
  if not item.description or item.description == "" then
    return label
  end
  local desc = item.description:gsub("%s*\n%s*", " ")
  if width and #desc > width then
    desc = desc:sub(1, math.max(1, width - 1)) .. "…"
  end
  return string.format("%s  %s", label, desc)
end

---Add the current-value marker used by the config option pickers.
---@param items AdePickerItem[]
---@param current any
---@return AdePickerItem[]
function M.mark_current(items, current)
  return items
end

---------------------------------------------------------------------------
-- Built-in floating picker (styled after `ade.ui.model_switcher`)
---------------------------------------------------------------------------

---@param opts {title: string, items: AdePickerItem[], on_choice: fun(value: any, item?: AdePickerItem), on_cancel?: fun(), width?: integer, height?: integer, format?: fun(item: AdePickerItem): string, filter?: boolean, focus?: boolean, dismiss_on_leave?: boolean}
local function internal_select(opts)
  local all_items = opts.items or {}
  local filter_enabled = opts.filter ~= false and #all_items > 8
  local max_width = math.max(44, math.min(96, (vim.o.columns or 80) - 8))
  local width = opts.width or max_width
  local max_list_height = opts.height or math.max(1, math.min(#all_items, math.min(14, (vim.o.lines or 24) - 8)))
  local header_rows = filter_enabled and 2 or 0
  local footer_rows = 2

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "ade_picker"
  vim.b[buf].ade_picker = true

  local format = opts.format or function(item)
    return item.label
  end

  local query = ""
  local visible = all_items
  local selected = #visible > 0 and 1 or nil
  local ns = vim.api.nvim_create_namespace("ade_picker")
  local settled = false
  local prev_win = vim.api.nvim_get_current_win()
  local custom_item = highlights.is_customized(HL.item) or highlights.is_customized(FHL.item)

  local enter = opts.focus ~= false
  local init_height = math.max(4, max_list_height + header_rows + footer_rows)
  local win = vim.api.nvim_open_win(
    buf,
    enter,
    float.win_config({
      title = opts.title or "Select",
      width = width,
      height = init_height,
    })
  )
  -- `style = "minimal"` installs its own Normal/FloatBorder mapping, so the
  -- picker groups have to be applied after the window exists.
  float.style_window(win, {
    winhighlight = highlights.picker_winhl(),
    wrap = false,
    cursorline = false,
  })

  local function close()
    local was_current = vim.api.nvim_get_current_win() == win
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
    if was_current and prev_win and vim.api.nvim_win_is_valid(prev_win) and prev_win ~= win then
      pcall(vim.api.nvim_set_current_win, prev_win)
    end
  end

  local function cancel()
    if settled then
      return
    end
    settled = true
    close()
    if opts.on_cancel then
      opts.on_cancel()
    end
  end

  local function choose()
    if settled then
      return
    end
    local item = selected and visible[selected] or nil
    if not item then
      return
    end
    settled = true
    close()
    if opts.on_choice then
      opts.on_choice(item.value, item)
    end
  end

  local function render()
    if settled or not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_win_is_valid(win) then
      return
    end
    local builders = {}
    local cursor_row = 1
    local cursor_col = 0

    -- Optional top search bar (matches `model_switcher`).
    if filter_enabled then
      local top = float.new_line()
      local count_text = string.format("%d / %d", #visible, #all_items)
      if query == "" then
        float.add_chunk(top, " Search...", FHL.placeholder, 12)
        cursor_col = 1
      else
        local room = math.max(8, width - float.dw(count_text) - 5)
        float.add_chunk(top, " ", nil, 5)
        local _, query_end = float.add_chunk(top, float.truncate(query, room), HL.prompt, 15)
        cursor_col = query_end
      end
      local pad = math.max(1, width - float.dw(float.line_text(top)) - float.dw(count_text) - 1)
      float.add_chunk(top, string.rep(" ", pad))
      float.add_chunk(top, count_text, HL.meta, 12)
      builders[#builders + 1] = top
      builders[#builders + 1] = float.rule(width, HL.separator)
    end

    local list_height = math.max(1, math.min(max_list_height, math.max(#visible, 1)))
    local start_idx = 1
    if #visible > list_height then
      local focus = selected or 1
      start_idx = math.max(1, math.min(focus - math.floor(list_height / 2), #visible - list_height + 1))
    end

    if #visible == 0 then
      local empty = float.new_line()
      float.add_chunk(empty, "  no match", HL.empty, 12)
      builders[#builders + 1] = empty
    else
      for slot = 1, list_height do
        local idx = start_idx + slot - 1
        local item = visible[idx]
        if item then
          local is_sel = idx == selected
          local b = float.new_line()
          local raw_label = float.one_line(format(item) or "")
          local desc = (not opts.format and type(item.description) == "string") and float.one_line(item.description)
            or ""
          local desc_part = ""
          if desc ~= "" and width > 28 then
            local desc_room = math.min(math.floor(width * 0.42), 36)
            desc_part = float.truncate(desc, math.max(6, desc_room))
          end
          local prefix = "  "
          local gap = desc_part ~= "" and 2 or 0
          local label_room = math.max(6, width - float.dw(prefix) - float.dw(desc_part) - gap - 1)
          local label = float.truncate(raw_label, label_room)
          float.add_chunk(b, prefix)
          local label_hl, label_prio
          if is_sel then
            label_hl, label_prio = FHL.selection_item, 15
          elseif custom_item then
            label_hl, label_prio = HL.item, 5
          end
          local ls, le = float.add_chunk(b, label, label_hl, label_prio)
          if desc_part ~= "" then
            local pad = math.max(2, width - float.dw(float.line_text(b)) - float.dw(desc_part) - 1)
            float.add_chunk(b, string.rep(" ", pad))
            float.add_chunk(b, desc_part, HL.description, 15)
          end
          local used = float.dw(float.line_text(b))
          if used < width then
            float.add_chunk(b, string.rep(" ", width - used))
          end
          if is_sel then
            b.spans[#b.spans + 1] = { s = 0, e = b.col, hl = HL.selection, priority = 10 }
            if not filter_enabled then
              cursor_row = #builders + 1
              cursor_col = 0
            end
          end
          if query ~= "" and le > ls then
            local label_text = float.line_text(b):sub(ls + 1, le)
            for _, range in ipairs(M.fuzzy_ranges(query, label_text) or {}) do
              b.spans[#b.spans + 1] = {
                s = ls + range.s,
                e = ls + range.e,
                hl = HL.match,
                priority = 30,
              }
            end
          end
          builders[#builders + 1] = b
        end
      end
    end

    -- Bottom rule + keycap footer.
    builders[#builders + 1] = float.rule(width, HL.separator)
    local hints = filter_enabled
        and {
          { "↑↓", "select" },
          { "<C-u>", "clear" },
          { "<CR>", "confirm" },
          { "Esc", "close" },
        }
      or {
        { "j/k", "select" },
        { "<CR>", "confirm" },
        { "Esc", "close" },
      }
    builders[#builders + 1] = float.footer(hints, width, { key_hl = FHL.key, text_hl = HL.footer })

    float.render_lines(buf, ns, builders)
    local target = math.max(3, math.min(#builders, (vim.o.lines or 24) - 2))
    pcall(vim.api.nvim_win_set_height, win, target)
    pcall(vim.api.nvim_win_set_cursor, win, { cursor_row, cursor_col })
  end

  local function refilter()
    if query == "" then
      visible = all_items
    else
      local matched = {}
      for _, item in ipairs(all_items) do
        local haystack = (item.label or "") .. " " .. (item.description or "")
        if fuzzy(query, haystack) then
          matched[#matched + 1] = item
        end
      end
      visible = matched
    end
    selected = #visible > 0 and 1 or nil
    render()
  end

  local map = function(lhs, rhs)
    vim.keymap.set("n", lhs, rhs, { buffer = buf, nowait = true, silent = true })
  end
  local function move(delta)
    if #visible == 0 then
      return
    end
    selected = math.max(1, math.min(#visible, (selected or 1) + delta))
    render()
  end
  map("<CR>", choose)
  map("<Esc>", cancel)
  map("<C-c>", cancel)
  map("<Down>", function()
    move(1)
  end)
  map("<Up>", function()
    move(-1)
  end)
  map("<C-n>", function()
    move(1)
  end)
  map("<C-p>", function()
    move(-1)
  end)
  map("j", function()
    if not filter_enabled or query == "" then
      move(1)
    else
      query = query .. "j"
      refilter()
    end
  end)
  map("k", function()
    if not filter_enabled or query == "" then
      move(-1)
    else
      query = query .. "k"
      refilter()
    end
  end)
  map("q", function()
    if not filter_enabled or query == "" then
      cancel()
    else
      query = query .. "q"
      refilter()
    end
  end)
  map("G", function()
    if not filter_enabled or query == "" then
      if #visible > 0 then
        selected = #visible
        render()
      end
    else
      query = query .. "G"
      refilter()
    end
  end)
  map("gg", function()
    if #visible > 0 then
      selected = 1
      render()
    end
  end)

  if filter_enabled then
    map("<BS>", function()
      if query ~= "" then
        local count = vim.fn.strchars(query)
        query = vim.fn.strcharpart(query, 0, math.max(0, count - 1))
        refilter()
      end
    end)
    map("<C-u>", function()
      if query ~= "" then
        query = ""
        refilter()
      end
    end)
    for _, char in ipairs(vim.fn.split("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/-_.@: ", "\\zs")) do
      if char ~= "j" and char ~= "k" and char ~= "q" and char ~= "G" then
        vim.keymap.set("n", char, function()
          query = query .. char
          refilter()
        end, { buffer = buf, nowait = true, silent = true })
      end
    end
  end

  render()
  if not enter then
    local now = vim.uv.now()
    if not M._last_focus_notice or now - M._last_focus_notice > 5000 then
      M._last_focus_notice = now
      vim.notify("有需要选择的事项；先切到聊天窗口或在面板里回答", vim.log.levels.INFO)
    end
  end

  if opts.dismiss_on_leave ~= false then
    vim.api.nvim_create_autocmd("BufLeave", {
      buffer = buf,
      once = true,
      callback = function()
        cancel()
      end,
    })
  end
  return {
    buf = buf,
    win = win,
    close = cancel,
    move = move,
    choose = choose,
  }
end

---------------------------------------------------------------------------
-- public API
---------------------------------------------------------------------------

---Show a selector using the built-in floating picker.
---@param opts {title: string, items: AdePickerItem[], on_choice: fun(value: any, item?: AdePickerItem), on_cancel?: fun(), width?: integer, height?: integer, format?: fun(item: AdePickerItem): string, filter?: boolean, focus?: boolean, dismiss_on_leave?: boolean}
---@return {close: fun(), buf: integer, win: integer}|nil handle
function M.select(opts)
  local items = opts.items or {}
  if #items == 0 then
    vim.notify("ade.nvim: nothing to select", vim.log.levels.WARN)
    return nil
  end
  return internal_select(opts)
end

---Yes/no confirmation routed through Neovim's `vim.ui.input`.
---@param title string
---@param on_choice fun(choice: string)
function M.confirm(title, on_choice)
  float.confirm(title, function(accepted)
    if on_choice then
      on_choice(accepted and "yes" or "no")
    end
  end)
end

-- Exposed for tests.
M._internal_select = internal_select
M._format_item = format_item

return M
