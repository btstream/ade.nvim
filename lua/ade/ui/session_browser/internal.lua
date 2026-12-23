-- Built-in floating backend for the unified session browser.
--
-- This is the superset of the old session picker and cross-agent manager: one
-- window, scopes on the first line (`here`, `agent`, `all`), the per-agent
-- status line below it, and the same rows, keys and highlight groups the two
-- dialogs used before. The owner supplies a plain state table and replaces it
-- as sources update, so the window never has to be reopened for a refresh.
local float = require("ade.ui.float")
local icons = require("ade.ui.icons")
local highlights = require("ade.ui.highlights")
local picker = require("ade.ui.picker")
local model = require("ade.ui.session_browser.model")

local HL = highlights.picker
local FHL = highlights.float

local M = {}

---@class AdeSessionBrowserView
---@field scopes string[] available scopes in cycle order
---@field scope string the active scope
---@field entries table[] rows for the current scope
---@field agents string[] agents shown in the status line (and filtrable)
---@field agent_state table<string, table> `{listed_at, error, can_delete}`
---@field refreshing table<string, boolean>
---@field unavailable table<string, string> agent -> why it is not listed
---@field current_agent string|nil
---@field current_id string|nil
---@field use_icons boolean|nil
---@field status string|nil transient text in the footer
---@field can_delete fun(entry: table): boolean
---@field on_open fun(entry: table)
---@field on_delete fun(entry: table, done: fun(ok: boolean))
---@field on_refresh fun()
---@field on_cycle_scope fun()
---@field on_close fun()
---@field is_dir fun(path: string): boolean

---Open the session browser.
---@param view AdeSessionBrowserView
---@return table handle
function M.open(view)
  local icon_set = icons.get(view.use_icons)
  local state = view
  local query = ""
  -- nil means "all agents"; only applies to the `all` scope.
  local agent_filter = nil
  local visible = {}
  local visible_threads = {}
  local line_entries = {}
  local selected_idx = 1
  local scroll_top = 1
  local last_selectable = {}
  local last_page_size = 10
  local settled = false
  local busy = false
  local pending_delete = nil
  local status = ""
  local ns = vim.api.nvim_create_namespace("ade_session_browser")

  local function entry_key(entry)
    if type(entry) ~= "table" then
      return nil
    end
    return tostring(entry.agent or "") .. "\0" .. tostring(entry.sessionId or "")
  end
  local prev_win = vim.api.nvim_get_current_win()

  local width = math.max(62, math.min(120, vim.o.columns - 12))

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "ade_sessions"

  local win = vim.api.nvim_open_win(
    buf,
    true,
    float.win_config({
      title = "Sessions",
      width = width,
      height = 9,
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
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
    if prev_win and vim.api.nvim_win_is_valid(prev_win) and prev_win ~= win then
      pcall(vim.api.nvim_set_current_win, prev_win)
    end
  end

  local function finish(fn, ...)
    if settled then
      return
    end
    settled = true
    close()
    -- Tell the owner the window is gone before running a load callback: the
    -- browser must drop its listeners and in-flight requests either way.
    if type(state.on_close) == "function" then
      pcall(state.on_close)
    end
    if fn then
      fn(...)
    end
  end

  ---@param entry table
  ---@return boolean
  local function is_missing(entry)
    if type(state.is_dir) ~= "function" then
      return false
    end
    return not state.is_dir(entry.cwd or "")
  end

  local function recompute()
    if state.scope ~= "all" then
      agent_filter = nil
    end
    visible = model.visible(state.entries, query, agent_filter, state.scope)
    visible_threads = {}
    if state.scope == "all" and type(state.thread_entries) == "table" then
      for _, entry in ipairs(state.thread_entries) do
        local agents = type(entry.agents_used) == "table" and entry.agents_used or {}
        local matches_agent = true
        if agent_filter then
          matches_agent = false
          for _, agent in ipairs(agents) do
            if agent == agent_filter then
              matches_agent = true
              break
            end
          end
        end
        if matches_agent then
          local haystack = table.concat({
            tostring(entry.title or entry.thread_id or ""),
            tostring(entry.cwd or ""),
            table.concat(agents, " "),
          }, " ")
          if query == "" or model.fuzzy(query, haystack) then
            visible_threads[#visible_threads + 1] = entry
          end
        end
      end
      table.sort(visible_threads, function(a, b)
        local aa = tonumber(a.updated_at or a.updatedAt) or 0
        local bb = tonumber(b.updated_at or b.updatedAt) or 0
        if aa == bb then
          return tostring(a.thread_id or "") < tostring(b.thread_id or "")
        end
        return aa > bb
      end)
    end
  end

  ---@param entry table
  ---@param line string
  ---@param marker_len integer
  ---@param time_width integer
  ---@return table row
  local function row_meta(entry, line, marker_len, time_width)
    local current = entry.agent == state.current_agent and entry.sessionId == state.current_id
    return {
      entry = entry,
      line = line,
      marker_len = marker_len,
      -- The trailing timestamp, painted with the muted metadata group.
      time_start = math.max(0, #line - (time_width or 0)),
      time_width = time_width or 0,
      current = current,
      missing = is_missing(entry),
    }
  end

  local function footer_text(content)
    local hints = "<CR> open  <C-d> delete  <C-r> refresh  <Tab> scope"
    if state.scope == "all" then
      hints = hints .. "  <S-Tab> agent  n new"
    end
    hints = hints .. "  q close"
    local prefix = query ~= "" and ("Search: " .. query) or "Type to filter"
    -- Transient messages come before the key hints: at a narrow width the
    -- hints are the part that may be cut, never "cannot delete sessions".
    local messages = {}
    if type(status) == "string" and status ~= "" then
      messages[#messages + 1] = status
    end
    if type(state.status) == "string" and state.status ~= "" then
      messages[#messages + 1] = state.status
    end
    local text = prefix
    if #messages > 0 then
      text = text .. "   " .. table.concat(messages, "   ")
    end
    text = text .. "   " .. hints
    return model.truncate(text, content)
  end

  local function render()
    local content = width - 2
    local scope_text = model.scope_line(state)
    if agent_filter then
      scope_text = scope_text .. "   agent: " .. agent_filter
    end
    -- Stable columns: derived from every row, not only the filtered ones, so
    -- typing does not make the table jump sideways.
    local agent_width = 6
    for _, entry in ipairs(state.entries or {}) do
      agent_width = math.max(agent_width, math.min(12, vim.fn.strdisplaywidth(tostring(entry.agent or ""))))
    end
    agent_width = math.min(12, agent_width) + 2
    -- The title is what the user reads; the cwd is supporting context. Cap the
    -- path column at roughly a third of the row and give the rest to the title.
    local cwd_width = math.max(12, math.min(32, math.floor(content * 0.30)))
    local title_room = content - (2 + agent_width + cwd_width + 1 + 18)
    if title_room < 12 then
      cwd_width = math.max(8, cwd_width - (12 - title_room))
    end

    -- Build all logical middle items (session rows + optional Shared Threads
    -- section) first, then slice a viewport so the top header and bottom footer
    -- stay pinned even when there are dozens or hundreds of sessions.
    local display_items = {}
    local selectable_items = {}

    for _, entry in ipairs(visible) do
      local current = entry.agent == state.current_agent and entry.sessionId == state.current_id
      local deleting = pending_delete ~= nil and entry_key(entry) == pending_delete.key
      local marker = deleting and "✗ " or (current and (icon_set.arrow_right .. " ") or "  ")
      local cwd_text = model.short_path(entry.cwd)
      if is_missing(entry) then
        cwd_text = cwd_text .. " (missing)"
      end
      local when_text = deleting and "delete?" or model.short_time(entry.updatedAt)
      local left = marker
        .. model.pad_right(model.truncate(tostring(entry.agent or ""), agent_width - 1), agent_width)
        .. model.pad_right(model.truncate_left(cwd_text, cwd_width), cwd_width + 1)
      local remaining = content - vim.fn.strdisplaywidth(left)
      local time_part = when_text ~= "" and ("  " .. when_text) or ""
      local time_width = vim.fn.strdisplaywidth(time_part)
      local title_width = math.max(4, remaining - time_width)
      local title_text = model.truncate(model.label_of(entry), title_width)
      local line = left .. model.pad_right(title_text, math.max(0, remaining - time_width)) .. time_part
      line = model.truncate(line, content)
      local meta = row_meta(entry, line, #marker, #time_part)
      meta.deleting = deleting
      local item = { kind = "row", line = line, entry = entry, meta = meta }
      display_items[#display_items + 1] = item
      item.display_idx = #display_items
      selectable_items[#selectable_items + 1] = item
      item.select_idx = #selectable_items
    end

    if #visible_threads > 0 then
      display_items[#display_items + 1] = { kind = "section", line = "  Shared Threads" }
      for _, entry in ipairs(visible_threads) do
        local current = entry.thread_id ~= nil and entry.thread_id == state.current_thread_id
        local marker = current and (icon_set.arrow_right .. " ") or "  "
        local agents = type(entry.agents_used) == "table" and entry.agents_used or {}
        local agent_parts = {}
        for _, agent in ipairs(agents) do
          local icon = icons.chat_agent_icon(icon_set, nil, agent, agent)
          agent_parts[#agent_parts + 1] = icon ~= "" and icon or agent
        end
        local agent_text = #agent_parts > 0 and table.concat(agent_parts, " ") or "shared"
        local cwd_text = model.short_path(entry.cwd or "")
        if is_missing(entry) then
          cwd_text = cwd_text .. " (missing)"
        end
        local when_raw = entry.updated_at or entry.updatedAt
        local when_text = ""
        if type(when_raw) == "number" then
          when_text = os.date("%Y-%m-%d %H:%M", math.floor(when_raw / 1000))
        else
          when_text = model.short_time(when_raw)
        end
        local left = marker
          .. model.pad_right(model.truncate(agent_text, agent_width - 1), agent_width)
          .. model.pad_right(model.truncate_left(cwd_text, cwd_width), cwd_width + 1)
        local remaining = content - vim.fn.strdisplaywidth(left)
        local time_part = when_text ~= "" and ("  " .. when_text) or ""
        local time_width = vim.fn.strdisplaywidth(time_part)
        local title_width = math.max(4, remaining - time_width)
        local label = type(entry.title) == "string" and entry.title ~= "" and entry.title
          or tostring(entry.thread_id or "")
        local title_text = model.truncate(label, title_width)
        local line = left .. model.pad_right(title_text, math.max(0, remaining - time_width)) .. time_part
        line = model.truncate(line, content)
        local meta = row_meta(entry, line, #marker, #time_part)
        meta.current = current
        local item = { kind = "row", line = line, entry = entry, meta = meta }
        display_items[#display_items + 1] = item
        item.display_idx = #display_items
        selectable_items[#selectable_items + 1] = item
        item.select_idx = #selectable_items
      end
    end

    last_selectable = selectable_items
    if #selectable_items == 0 then
      selected_idx = 0
      scroll_top = 1
    else
      selected_idx = math.max(1, math.min(selected_idx > 0 and selected_idx or 1, #selectable_items))
    end

    -- Cap the list viewport so header (3) + list + footer (2) always fits in
    -- the window and on screen, keeping the footer pinned at the bottom.
    local max_window_height = math.max(6, (vim.o.lines or 24) - 4)
    local max_list_rows = math.max(1, math.min(18, max_window_height - 5))
    last_page_size = max_list_rows
    local slice_count = math.max(1, math.min(#display_items, max_list_rows))
    if #selectable_items > 0 then
      local focus_display = selectable_items[selected_idx].display_idx
      if focus_display < scroll_top then
        scroll_top = focus_display
      elseif focus_display > scroll_top + slice_count - 1 then
        scroll_top = focus_display - slice_count + 1
      end
      -- When scrolling up to the first item of a section, include its section
      -- heading if it sits immediately above.
      if scroll_top > 1 and display_items[scroll_top - 1] and display_items[scroll_top - 1].kind == "section" then
        if focus_display == scroll_top then
          scroll_top = scroll_top - 1
        end
      end
      scroll_top = math.max(1, math.min(scroll_top, math.max(1, #display_items - slice_count + 1)))
    end

    local counter_text = ""
    if #selectable_items > slice_count then
      counter_text = string.format("%d / %d", selected_idx, #selectable_items)
    end
    local top_line = scope_text
    local counter_start = nil
    if counter_text ~= "" then
      local pad = math.max(2, content - vim.fn.strdisplaywidth(scope_text) - vim.fn.strdisplaywidth(counter_text))
      if vim.fn.strdisplaywidth(scope_text) + pad + vim.fn.strdisplaywidth(counter_text) <= content then
        top_line = scope_text .. string.rep(" ", pad) .. counter_text
        counter_start = #top_line - #counter_text
      end
    end

    local lines = {
      top_line,
      model.agent_header_text(state, icon_set, content),
      string.rep("─", content),
    }
    local rows = {}
    line_entries = {}
    local first_row_line = 4
    local cursor_line = first_row_line

    if #display_items == 0 then
      lines[#lines + 1] = "  no matching sessions"
    else
      local stop = math.min(#display_items, scroll_top + slice_count - 1)
      for idx = scroll_top, stop do
        local item = display_items[idx]
        lines[#lines + 1] = item.line
        if item.kind == "row" then
          item.meta.line_no = #lines
          rows[#rows + 1] = item.meta
          line_entries[#lines] = item.entry
          if item.select_idx == selected_idx then
            cursor_line = #lines
          end
        end
      end
    end

    lines[#lines + 1] = string.rep("─", content)
    local confirm_line_buf = nil
    local footer
    if pending_delete then
      local b = float.new_line()
      local right_text = "y/<CR> confirm  n/Esc cancel"
      local prefix = " ⚠ Delete "
      local suffix = "?"
      local label_room = math.max(6, content - float.dw(prefix) - float.dw(suffix) - float.dw(right_text) - 5)
      local quoted = '"' .. float.truncate(pending_delete.label or "", label_room) .. '"'
      float.add_chunk(b, prefix, FHL.warn, 15)
      float.add_chunk(b, quoted, FHL.query, 15)
      float.add_chunk(b, suffix, FHL.warn, 15)
      local gap = math.max(2, content - float.dw(float.line_text(b)) - float.dw(right_text))
      float.add_chunk(b, string.rep(" ", gap))
      if float.dw(float.line_text(b)) + float.dw(right_text) <= content then
        float.add_chunk(b, "y", FHL.key, 15)
        float.add_chunk(b, "/", HL.footer, 12)
        float.add_chunk(b, "<CR>", FHL.key, 15)
        float.add_chunk(b, " confirm  ", "DiagnosticError", 15)
        float.add_chunk(b, "n", FHL.key, 15)
        float.add_chunk(b, "/", HL.footer, 12)
        float.add_chunk(b, "Esc", FHL.key, 15)
        float.add_chunk(b, " cancel", HL.footer, 12)
      end
      confirm_line_buf = b
      footer = float.line_text(b)
    else
      footer = footer_text(content)
    end
    lines[#lines + 1] = footer

    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)

    local target_height = math.max(6, math.min(#lines, (vim.o.lines or 24) - 4))
    local row_pos, col_pos = float.center(width, target_height)
    pcall(vim.api.nvim_win_set_config, win, {
      relative = "editor",
      width = width,
      height = target_height,
      row = row_pos,
      col = col_pos,
    })
    pcall(vim.api.nvim_win_set_cursor, win, { cursor_line, 0 })

    -- Scope tabs: active scope pill (`PmenuSel`), inactive upright muted.
    local scope_line = lines[1] or ""
    local scope_end = counter_start or #scope_line
    local from, to = model.scope_active_range(state)
    if from then
      if from > 0 then
        vim.api.nvim_buf_set_extmark(buf, ns, 0, 0, {
          end_col = from,
          hl_group = FHL.pill,
          priority = 12,
        })
      end
      vim.api.nvim_buf_set_extmark(buf, ns, 0, from, {
        end_col = to,
        hl_group = FHL.pill_active,
        priority = 20,
      })
      if to < scope_end then
        vim.api.nvim_buf_set_extmark(buf, ns, 0, to, {
          end_col = scope_end,
          hl_group = FHL.pill,
          priority = 12,
        })
      end
    end
    if counter_start then
      vim.api.nvim_buf_set_extmark(buf, ns, 0, counter_start, {
        end_col = #scope_line,
        hl_group = HL.meta,
        priority = 12,
      })
    end
    -- Agent status line and the rule below it.
    vim.api.nvim_buf_set_extmark(buf, ns, 1, 0, {
      end_col = #(lines[2] or ""),
      hl_group = HL.description,
      priority = 12,
    })
    vim.api.nvim_buf_set_extmark(buf, ns, 2, 0, {
      end_col = #(lines[3] or ""),
      hl_group = HL.separator,
      priority = 5,
    })

    -- Section heading ("  Shared Threads") if present.
    for lnum, text in ipairs(lines) do
      if text == "  Shared Threads" then
        vim.api.nvim_buf_set_extmark(buf, ns, lnum - 1, 0, {
          end_col = #text,
          hl_group = FHL.section,
          priority = 12,
        })
      end
    end

    if #rows == 0 then
      vim.api.nvim_buf_set_extmark(buf, ns, first_row_line - 1, 0, {
        end_col = #(lines[first_row_line] or ""),
        hl_group = HL.empty,
        priority = 12,
      })
    end

    local custom_item = highlights.is_customized(HL.item) or highlights.is_customized(FHL.item)
    local function paint_row(meta)
      local row = meta.line_no
      if custom_item then
        vim.api.nvim_buf_set_extmark(buf, ns, row - 1, 0, {
          end_row = row - 1,
          end_col = #meta.line,
          hl_group = HL.item,
          priority = 5,
        })
      end
      if row == cursor_line then
        vim.api.nvim_buf_set_extmark(buf, ns, row - 1, 0, {
          end_row = row - 1,
          end_col = #meta.line,
          hl_group = HL.selection,
          priority = 10,
        })
        vim.api.nvim_buf_set_extmark(buf, ns, row - 1, meta.marker_len, {
          end_row = row - 1,
          end_col = #meta.line,
          hl_group = FHL.selection_item,
          priority = 14,
        })
      end
      if meta.missing then
        -- Dim a row whose directory is gone: it cannot be opened, and the
        -- `(missing)` suffix says why.
        vim.api.nvim_buf_set_extmark(buf, ns, row - 1, 0, {
          end_row = row - 1,
          end_col = #meta.line,
          hl_group = HL.description,
          priority = 16,
        })
      end
      if meta.time_width > 0 and meta.time_start + meta.time_width <= #meta.line + 1 then
        vim.api.nvim_buf_set_extmark(buf, ns, row - 1, meta.time_start, {
          end_col = #meta.line,
          hl_group = HL.meta,
          priority = 15,
        })
      end
      if meta.current and not meta.deleting then
        vim.api.nvim_buf_set_extmark(buf, ns, row - 1, 0, {
          end_col = meta.marker_len,
          hl_group = HL.current,
          priority = 20,
        })
        vim.api.nvim_buf_set_extmark(buf, ns, row - 1, meta.marker_len, {
          end_col = #meta.line,
          hl_group = HL.current_item,
          priority = 15,
        })
      end
      if meta.deleting then
        vim.api.nvim_buf_set_extmark(buf, ns, row - 1, 0, {
          end_col = meta.marker_len,
          hl_group = "DiagnosticError",
          priority = 22,
        })
        if meta.time_width > 0 and meta.time_start + meta.time_width <= #meta.line + 1 then
          vim.api.nvim_buf_set_extmark(buf, ns, row - 1, meta.time_start, {
            end_col = #meta.line,
            hl_group = "DiagnosticError",
            priority = 22,
          })
        end
      end
      for _, range in ipairs(picker.fuzzy_ranges(query, meta.line) or {}) do
        vim.api.nvim_buf_set_extmark(buf, ns, row - 1, range.s, {
          end_col = range.e,
          hl_group = HL.match,
          priority = 30,
        })
      end
    end

    for _, meta in ipairs(rows) do
      paint_row(meta)
    end

    vim.api.nvim_buf_set_extmark(buf, ns, #lines - 2, 0, {
      end_col = #(lines[#lines - 1] or ""),
      hl_group = HL.separator,
    })
    if confirm_line_buf then
      for _, span in ipairs(confirm_line_buf.spans or {}) do
        pcall(vim.api.nvim_buf_set_extmark, buf, ns, #lines - 1, span.s, {
          end_col = span.e,
          hl_group = span.hl,
          priority = span.priority or 15,
        })
      end
    else
      vim.api.nvim_buf_set_extmark(buf, ns, #lines - 1, 0, {
        end_col = #footer,
        hl_group = HL.footer,
      })
      if query ~= "" then
        -- The typed query is live input, so it gets the prompt colour.
        local prompt = model.truncate("Search: " .. query, content)
        vim.api.nvim_buf_set_extmark(buf, ns, #lines - 1, 0, {
          end_col = #prompt,
          hl_group = HL.prompt,
          priority = 20,
        })
      end
    end
  end

  ---@return table|nil
  local function current_entry()
    local line = vim.api.nvim_win_get_cursor(win)[1]
    local entry = line_entries[line]
    if entry then
      for i, item in ipairs(last_selectable) do
        if item.entry == entry then
          selected_idx = i
          break
        end
      end
      return entry
    end
    local item = last_selectable[selected_idx]
    return item and item.entry or nil
  end

  local function cancel_delete()
    if not pending_delete then
      return false
    end
    pending_delete = nil
    status = ""
    render()
    return true
  end

  local function confirm_delete()
    if busy or not pending_delete then
      return
    end
    local target = pending_delete.entry
    pending_delete = nil
    busy = true
    status = "deleting..."
    render()
    if type(state.on_delete) ~= "function" then
      busy = false
      status = "delete failed"
      render()
      return
    end
    state.on_delete(target, function(ok)
      if not vim.api.nvim_win_is_valid(win) then
        return
      end
      busy = false
      status = ok and "deleted" or "delete failed"
      render()
    end)
  end

  local function move(delta)
    if busy or #last_selectable == 0 then
      return
    end
    if pending_delete then
      pending_delete = nil
    end
    -- Respect a direct `nvim_win_set_cursor` placed on a visible row.
    local cur_entry = line_entries[vim.api.nvim_win_get_cursor(win)[1]]
    if cur_entry then
      for i, item in ipairs(last_selectable) do
        if item.entry == cur_entry then
          selected_idx = i
          break
        end
      end
    end
    selected_idx = math.max(1, math.min(#last_selectable, (selected_idx > 0 and selected_idx or 1) + delta))
    render()
  end

  ---Arm inline confirmation to delete the session under the cursor.
  local function delete_current()
    if busy then
      return
    end
    local entry = current_entry()
    if not entry then
      return
    end
    if entry.kind == "thread" or (entry.thread_id ~= nil and entry.sessionId == nil) then
      status = "shared threads cannot be deleted from this list"
      render()
      return
    end
    local allowed = true
    if type(state.can_delete) == "function" then
      allowed = state.can_delete(entry) == true
    end
    if not allowed then
      status = "this agent cannot delete sessions"
      render()
      return
    end

    pending_delete = {
      entry = entry,
      label = model.label_of(entry),
      key = entry_key(entry),
    }
    status = ""
    render()
  end

  ---Cycle the agent filter: all -> each configured agent -> all.
  local function cycle_agent()
    if busy or state.scope ~= "all" then
      return
    end
    pending_delete = nil
    local agents = state.agents or {}
    if #agents == 0 then
      return
    end
    local index = 0
    if agent_filter then
      for position, agent in ipairs(agents) do
        if agent == agent_filter then
          index = position
          break
        end
      end
    end
    agent_filter = agents[index + 1]
    selected_idx = 1
    scroll_top = 1
    recompute()
    render()
  end

  -- Install text mappings first so navigation/close bindings below win.
  for _, char in ipairs(vim.fn.split("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/-_.@", "\\zs")) do
    vim.keymap.set("n", char, function()
      if busy then
        return
      end
      if pending_delete then
        local lowered = char:lower()
        if lowered == "y" then
          confirm_delete()
        else
          cancel_delete()
        end
        return
      end
      query = query .. char:lower()
      selected_idx = 1
      scroll_top = 1
      recompute()
      render()
    end, { buffer = buf, nowait = char ~= "g", silent = true })
  end

  local function map(lhs, rhs, desc)
    vim.keymap.set("n", lhs, rhs, { buffer = buf, nowait = true, silent = true, desc = desc })
  end

  map("<CR>", function()
    if busy then
      return
    end
    if pending_delete then
      confirm_delete()
      return
    end
    local entry = current_entry()
    if entry and type(state.on_open) == "function" then
      -- The app closes the window when a load really starts: a refusal (missing
      -- directory, pinned cwd) leaves it open, as does a cancelled switch.
      state.on_open(entry)
    end
  end, "open session")
  map("<C-d>", delete_current, "delete session")
  map("<C-r>", function()
    if busy then
      return
    end
    pending_delete = nil
    if type(state.on_refresh) == "function" then
      state.on_refresh()
    end
  end, "refresh")
  map("<Tab>", function()
    if busy then
      return
    end
    pending_delete = nil
    if type(state.on_cycle_scope) == "function" then
      state.on_cycle_scope()
    end
  end, "next scope")
  map("<S-Tab>", cycle_agent, "filter by agent")
  map("n", function()
    if busy then
      return
    end
    if pending_delete then
      cancel_delete()
      return
    end
    if query == "" and type(state.on_new) == "function" then
      state.on_new()
      return
    end
    query = query .. "n"
    selected_idx = 1
    scroll_top = 1
    recompute()
    render()
  end, "new conversation")
  map("<Esc>", function()
    if cancel_delete() then
      return
    end
    finish(nil)
  end, "close")
  map("q", function()
    if cancel_delete() then
      return
    end
    finish(nil)
  end, "close")
  map("<C-c>", function()
    if cancel_delete() then
      return
    end
    finish(nil)
  end, "close")
  map("j", function()
    move(1)
  end, "next")
  map("k", function()
    move(-1)
  end, "previous")
  map("<Down>", function()
    move(1)
  end, "next")
  map("<Up>", function()
    move(-1)
  end, "previous")
  map("<C-n>", function()
    move(1)
  end, "next")
  map("<C-p>", function()
    move(-1)
  end, "previous")
  map("<PageDown>", function()
    move(last_page_size)
  end, "page down")
  map("<PageUp>", function()
    move(-last_page_size)
  end, "page up")
  map("G", function()
    pending_delete = nil
    if #last_selectable > 0 then
      selected_idx = #last_selectable
      render()
    end
  end, "last")
  map("gg", function()
    pending_delete = nil
    if #last_selectable > 0 then
      selected_idx = 1
      render()
    end
  end, "first")
  map("<BS>", function()
    if cancel_delete() then
      return
    end
    if query ~= "" then
      query = query:sub(1, -2)
      selected_idx = 1
      scroll_top = 1
      recompute()
      render()
    end
  end, "erase filter")
  map("<C-u>", function()
    if cancel_delete() then
      return
    end
    query = ""
    selected_idx = 1
    scroll_top = 1
    recompute()
    render()
  end, "clear filter")

  recompute()
  render()

  vim.api.nvim_create_autocmd("BufLeave", {
    buffer = buf,
    callback = function()
      -- A confirmation picker takes focus away on purpose; only a real leave
      -- closes the browser.
      if not busy then
        finish(nil)
      end
    end,
  })

  local handle = { win = win, buf = buf }
  ---Replace the state and repaint. A closed window ignores late updates.
  function handle:update(next_state)
    if settled then
      return
    end
    local prev_scope = state.scope
    if next_state then
      state = next_state
    end
    if state.scope ~= prev_scope then
      selected_idx = 1
      scroll_top = 1
    end
    recompute()
    render()
  end
  ---Keep the window open while a modal confirmation owns focus.
  function handle:set_busy(value)
    busy = value == true
  end
  function handle:close()
    finish(nil)
  end
  function handle:is_open()
    return not settled and vim.api.nvim_win_is_valid(win)
  end
  -- Test hooks: the filtered rows and the rendered buffer.
  function handle:visible()
    local out = {}
    for _, entry in ipairs(visible) do
      out[#out + 1] = entry
    end
    for _, entry in ipairs(visible_threads) do
      out[#out + 1] = entry
    end
    return out
  end
  function handle:lines()
    return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  end
  function handle:query()
    return query
  end
  function handle:agent_filter()
    return agent_filter
  end
  handle.delete_current = delete_current
  return handle
end

return M
