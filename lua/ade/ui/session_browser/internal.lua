-- Built-in floating backend for the unified session browser (`:Ade sessions`).
--
-- Styled after `ade.ui.model_switcher` using the shared `ade.ui.float` chrome:
--   - Top search bar (cursor stays in the filter bar) + scroll counter + `↻`
--   - Left rail with configured agents, live icons, status glyphs & counts
--   - Right title-first session list with sliding viewport, smart compact times
--     and muted directory paths (omitted in `here` scope)
--   - Bottom bar with `Scope:` pills (`here` / `agent` / `all`), colored keycap
--     hints, and an inline `<C-d>` delete confirmation bar
local float = require("ade.ui.float")
local fuzzy = require("ade.ui.fuzzy")
local icons = require("ade.ui.icons")
local highlights = require("ade.ui.highlights")
local model = require("ade.ui.session_browser.model")

local HL = highlights.picker
local FHL = highlights.float

local M = {}

---@param text any
---@return integer
local function dw(text)
  return float.dw(text)
end

---@param text string
---@param width integer
---@return string
local function pad_right(text, width)
  local missing = width - dw(text)
  if missing <= 0 then
    return text
  end
  return text .. string.rep(" ", missing)
end

---@param text string
---@param max integer
---@return string
local function trunc(text, max)
  return model.truncate(float.one_line(text), max)
end

---@param entry table|nil
---@return string|nil
local function entry_key(entry)
  if type(entry) ~= "table" then
    return nil
  end
  if entry.thread_id ~= nil and entry.sessionId == nil then
    return "thread\0" .. tostring(entry.thread_id)
  end
  return tostring(entry.agent or "") .. "\0" .. tostring(entry.sessionId or "")
end

---Open the session browser.
---@param view table
---@return table handle
function M.open(view)
  local state = view
  local query = ""
  -- nil means "all agents"; only applies to the `all` scope.
  local agent_filter = nil
  local pending_agent_filter = nil
  local threads_only = false
  local visible = {}
  local visible_threads = {}
  local line_entries = {}
  local selected_idx = 1
  local scroll_top = 1
  local last_selectable = {}
  local last_page_size = 10
  local click_regions = {}
  local locked_body_rows = nil
  local last_win_cfg = nil
  local settled = false
  local busy = false
  local pending_delete = nil
  local status = ""
  local ns = vim.api.nvim_create_namespace("ade_session_browser")
  local prev_win = vim.api.nvim_get_current_win()

  local width = math.max(66, math.min(118, (vim.o.columns or 80) - 8))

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
      height = 10,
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
      vim.api.nvim_win_close(win, true)
    end
    if was_current and prev_win and vim.api.nvim_win_is_valid(prev_win) and prev_win ~= win then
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

  ---@param target string
  ---@return boolean
  local function has_scope(target)
    for _, s in ipairs(state.scopes or {}) do
      if s == target then
        return true
      end
    end
    return false
  end

  ---@return string[]
  local function rail_agents()
    local source = (type(state.all_agents) == "table" and #state.all_agents > 0) and state.all_agents
      or (state.agents or {})
    local out, seen = {}, {}
    for _, agent in ipairs(source) do
      if type(agent) == "string" and agent ~= "" and not seen[agent] then
        seen[agent] = true
        out[#out + 1] = agent
      end
    end
    if type(state.current_agent) == "string" and state.current_agent ~= "" and not seen[state.current_agent] then
      table.insert(out, 1, state.current_agent)
    end
    return out
  end

  ---@return table<string, integer>
  local function agent_counts()
    local counts = {}
    if state.scope ~= "all" and type(state.all_counts) == "table" then
      for agent, n in pairs(state.all_counts) do
        counts[agent] = n
      end
    end
    local live_counts = {}
    for _, entry in ipairs(state.entries or {}) do
      if entry.agent then
        live_counts[entry.agent] = (live_counts[entry.agent] or 0) + 1
      end
    end
    if state.scope == "all" then
      return live_counts
    end
    if state.current_agent then
      counts[state.current_agent] = live_counts[state.current_agent] or 0
    end
    return counts
  end

  local function recompute()
    if state.scope ~= "all" then
      agent_filter = nil
      threads_only = false
    elseif pending_agent_filter ~= nil then
      agent_filter = pending_agent_filter
      pending_agent_filter = nil
      threads_only = false
    end

    local trimmed = vim.trim(query)
    if threads_only then
      visible = {}
    else
      local base_rows = {}
      for _, entry in ipairs(state.entries or {}) do
        if agent_filter == nil or entry.agent == agent_filter then
          base_rows[#base_rows + 1] = entry
        end
      end
      table.sort(base_rows, model.compare_entries)
      if trimmed == "" then
        visible = base_rows
      else
        local active_scope = state.scope
        visible = fuzzy.filter(base_rows, query, {
          key = function(entry)
            return model.haystack(entry, active_scope)
          end,
          is_path = active_scope ~= "here",
        })
      end
    end

    visible_threads = {}
    if state.scope == "all" and type(state.thread_entries) == "table" then
      local base_threads = {}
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
          base_threads[#base_threads + 1] = entry
        end
      end
      table.sort(base_threads, function(a, b)
        local aa = tonumber(a.updated_at or a.updatedAt) or 0
        local bb = tonumber(b.updated_at or b.updatedAt) or 0
        if aa == bb then
          return tostring(a.thread_id or "") < tostring(b.thread_id or "")
        end
        return aa > bb
      end)
      if trimmed == "" then
        visible_threads = base_threads
      else
        visible_threads = fuzzy.filter(base_threads, query, {
          key = function(entry)
            local agents = type(entry.agents_used) == "table" and entry.agents_used or {}
            return table.concat({
              tostring(entry.title or entry.thread_id or ""),
              tostring(entry.cwd or ""),
              table.concat(agents, " "),
            }, " ")
          end,
          is_path = true,
        })
      end
    end
  end

  ---Build left-rail cell specs (`{ text, spans, click }`) of exact width `rail_w`.
  ---@param rail_w integer
  ---@param icon_set table
  ---@return table[]
  local function build_rail(rail_w, icon_set)
    local agents = rail_agents()
    local counts = agent_counts()
    local rows = {}
    local show_all = has_scope("all") and #agents > 1

    local function push_rail_item(opts)
      local b = float.new_line()
      local badge = opts.badge or ""
      local badge_w = badge ~= "" and (dw(badge) + 1) or 0
      local prefix = opts.prefix or "  "
      local icon = opts.icon or ""
      local icon_part = icon ~= "" and (icon .. " ") or ""
      local label_room = math.max(3, rail_w - dw(prefix) - dw(icon_part) - badge_w - 1)
      local label = trunc(opts.label, label_room)

      float.add_chunk(b, prefix, opts.prefix_hl, opts.prefix_prio or 20)
      local label_hl = opts.disabled and FHL.disabled or (opts.active and FHL.rail_active_item or nil)
      local label_prio = opts.disabled and 16 or (opts.active and 16 or 5)
      if icon_part ~= "" then
        float.add_chunk(b, icon_part, label_hl, label_prio)
      end
      float.add_chunk(b, label, label_hl, label_prio)
      local pad = math.max(1, rail_w - dw(float.line_text(b)) - dw(badge) - 1)
      float.add_chunk(b, string.rep(" ", pad))
      if badge ~= "" then
        float.add_chunk(b, badge, opts.badge_hl or HL.meta, opts.badge_prio or 15)
      end
      local rem = rail_w - dw(float.line_text(b))
      if rem > 0 then
        float.add_chunk(b, string.rep(" ", rem))
      end
      if opts.active then
        b.spans[#b.spans + 1] = { s = 0, e = b.col, hl = FHL.rail_active, priority = 10 }
      end
      rows[#rows + 1] = {
        line = float.line_text(b),
        spans = b.spans,
        click = opts.click,
      }
    end

    local function push_rail_sep()
      local text = " " .. string.rep("─", math.max(2, rail_w - 2)) .. " "
      rows[#rows + 1] = {
        line = text,
        spans = { { s = 1, e = #text - 1, hl = HL.separator, priority = 5 } },
      }
    end

    if show_all then
      local total = 0
      local known = false
      if state.scope == "all" then
        total = #(state.entries or {})
        known = true
      elseif type(state.all_counts) == "table" then
        for _, n in pairs(state.all_counts) do
          total = total + n
          known = true
        end
      end
      push_rail_item({
        icon = "◈",
        label = "All",
        badge = known and tostring(total) or "",
        active = state.scope == "all" and agent_filter == nil and not threads_only,
        click = { kind = "rail_all" },
      })
      push_rail_sep()
    end

    for _, agent in ipairs(agents) do
      local is_current = agent == state.current_agent
      local unavail = state.unavailable and state.unavailable[agent]
      local is_refreshing = state.refreshing and state.refreshing[agent]
      local astate = state.agent_state and state.agent_state[agent]
      local has_err = astate and astate.error ~= nil

      local badge, badge_hl = "", HL.meta
      if type(unavail) == "string" and unavail ~= "" then
        badge = icon_set.agent_unavailable or "–"
        badge_hl = FHL.disabled
      elseif is_refreshing then
        badge = icon_set.loading or "⟳"
        badge_hl = FHL.loading
      elseif has_err then
        badge = icon_set.agent_error or "✗"
        badge_hl = "DiagnosticError"
      elseif counts[agent] ~= nil then
        badge = tostring(counts[agent])
        badge_hl = HL.meta
      end

      local active = false
      if state.scope == "all" then
        active = (not threads_only) and (agent_filter == agent or (not show_all and agent_filter == nil))
      else
        active = is_current
      end

      local glyph = icons.chat_agent_icon(icon_set, state.icon_overrides, agent, agent)
      local active_glyph = icon_set.active_mark or ""
      local prefix_w = math.max(2, active_glyph ~= "" and (dw(active_glyph) + 1) or 0)
      local prefix = (is_current and active_glyph ~= "") and pad_right(active_glyph .. " ", prefix_w)
        or string.rep(" ", prefix_w)
      push_rail_item({
        prefix = prefix,
        prefix_hl = (is_current and active_glyph ~= "") and HL.current or nil,
        icon = glyph,
        label = agent,
        badge = badge,
        badge_hl = badge_hl,
        disabled = type(unavail) == "string" and unavail ~= "",
        active = active,
        click = not (type(unavail) == "string" and unavail ~= "") and { kind = "rail_agent", agent = agent } or nil,
      })
    end

    if state.scope == "all" and type(state.thread_entries) == "table" and #state.thread_entries > 0 then
      push_rail_sep()
      push_rail_item({
        icon = "⇄",
        label = "Shared",
        badge = tostring(#state.thread_entries),
        active = threads_only,
        click = { kind = "rail_shared" },
      })
    end

    return rows
  end

  ---Build one right-pane session row of exact display width `right_w`.
  ---@param entry table
  ---@param right_w integer
  ---@param icon_set table
  ---@param opts { is_thread?: boolean, selected?: boolean, custom_item?: boolean }
  ---@return table
  local function build_session_row(entry, right_w, icon_set, opts)
    local is_thread = opts.is_thread == true
    local selected = opts.selected == true
    local current
    if is_thread then
      current = entry.thread_id ~= nil and entry.thread_id == state.current_thread_id
    else
      current = entry.agent == state.current_agent and entry.sessionId == state.current_id
    end
    local deleting = (not is_thread) and pending_delete ~= nil and entry_key(entry) == pending_delete.key
    local missing = is_missing(entry)

    local b = float.new_line()

    -- Leading marker (column-aligned even when overridden or disabled).
    local active_glyph = icon_set.active_mark or ""
    local delete_glyph = icon_set.delete_mark or ""
    local marker_w = math.max(
      2,
      active_glyph ~= "" and (dw(active_glyph) + 1) or 0,
      delete_glyph ~= "" and (dw(delete_glyph) + 1) or 0
    )
    if deleting and delete_glyph ~= "" then
      float.add_chunk(b, pad_right(delete_glyph .. " ", marker_w), "DiagnosticError", 22)
    elseif current and active_glyph ~= "" then
      float.add_chunk(b, pad_right(active_glyph .. " ", marker_w), HL.current, 20)
    else
      float.add_chunk(b, string.rep(" ", marker_w))
    end

    -- Compact agent tag when mixing multiple agents (`all` scope without agent filter).
    local show_agent_tag = is_thread or (state.scope == "all" and agent_filter == nil)
    if show_agent_tag then
      local tag_text
      if is_thread then
        local agents = type(entry.agents_used) == "table" and entry.agents_used or {}
        local parts = {}
        for _, a in ipairs(agents) do
          local glyph = icons.chat_agent_icon(icon_set, state.icon_overrides, a, a)
          parts[#parts + 1] = glyph ~= "" and glyph or a
        end
        tag_text = #parts > 0 and table.concat(parts, " ") or "shared"
      else
        local agent = tostring(entry.agent or "")
        local glyph = icons.chat_agent_icon(icon_set, state.icon_overrides, agent, agent)
        tag_text = (glyph ~= "" and (glyph .. " ") or "") .. trunc(agent, 12)
      end
      float.add_chunk(b, tag_text, missing and FHL.disabled or FHL.tag, missing and 16 or 15)
      float.add_chunk(b, " · ", missing and FHL.disabled or HL.meta, missing and 16 or 15)
    end

    -- Right-aligned metadata: optional short path + smart compact time + trailing space.
    local time_text
    if deleting then
      time_text = "delete?"
    elseif is_thread then
      time_text = model.compact_time(entry.updated_at or entry.updatedAt)
    else
      time_text = model.compact_time(entry.updatedAt)
    end

    local path_text = ""
    local show_path = state.scope ~= "here" or missing
    if show_path then
      local max_path_w = math.max(10, math.min(24, math.floor(right_w * 0.28)))
      if missing then
        path_text = "(missing)"
      elseif type(entry.cwd) == "string" and entry.cwd ~= "" then
        path_text = model.truncate_left(model.short_path(entry.cwd), max_path_w)
      end
    end

    local meta_w = 1 -- trailing right pad
    if time_text ~= "" then
      meta_w = meta_w + dw(time_text)
    end
    if path_text ~= "" then
      meta_w = meta_w + dw(path_text) + (time_text ~= "" and 2 or 0)
    end
    if meta_w > 1 then
      meta_w = meta_w + 2 -- breathing room between title and metadata
    end

    local prefix_w = dw(float.line_text(b))
    local title_room = math.max(6, right_w - prefix_w - meta_w)
    local raw_title = is_thread
        and (type(entry.title) == "string" and entry.title ~= "" and entry.title or tostring(entry.thread_id or ""))
      or model.label_of(entry)
    local title_text = trunc(raw_title, title_room)

    local title_hl, title_prio
    if missing then
      title_hl, title_prio = FHL.disabled, 16
    elseif current and not deleting then
      title_hl, title_prio = HL.current_item, 15
    elseif selected then
      title_hl, title_prio = FHL.selection_item, 14
    elseif opts.custom_item then
      title_hl, title_prio = HL.item, 5
    end
    float.add_chunk(b, title_text, title_hl, title_prio)

    -- Pad before right-aligned metadata.
    local right_meta_w = (path_text ~= "" and dw(path_text) or 0)
      + (path_text ~= "" and time_text ~= "" and 2 or 0)
      + (time_text ~= "" and dw(time_text) or 0)
      + 1
    local gap = math.max(1, right_w - dw(float.line_text(b)) - right_meta_w)
    float.add_chunk(b, string.rep(" ", gap))

    if path_text ~= "" then
      float.add_chunk(b, path_text, missing and FHL.disabled or HL.description, missing and 16 or 15)
      if time_text ~= "" then
        float.add_chunk(b, "  ")
      end
    end
    if time_text ~= "" then
      local time_hl = deleting and "DiagnosticError" or (missing and FHL.disabled or HL.meta)
      local time_prio = deleting and 22 or (missing and 16 or 15)
      float.add_chunk(b, time_text, time_hl, time_prio)
    end
    local rem = right_w - dw(float.line_text(b))
    if rem > 0 then
      float.add_chunk(b, string.rep(" ", rem))
    end

    if selected then
      b.spans[#b.spans + 1] = { s = 0, e = b.col, hl = HL.selection, priority = 10 }
    end

    local text = float.line_text(b)
    if query ~= "" then
      for _, range in ipairs(fuzzy.highlight_ranges(query, text)) do
        b.spans[#b.spans + 1] = { s = range.s, e = range.e, hl = HL.match, priority = 30 }
      end
    end

    return { line = text, spans = b.spans }
  end

  local function render()
    if settled or not (vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_win_is_valid(win)) then
      return
    end
    local icon_set = icons.get(state.use_icons, state.icon_overrides)
    local custom_item = highlights.is_customized(HL.item) or highlights.is_customized(FHL.item)
    local rail_w = math.max(18, math.min(24, math.floor(width * 0.23)))
    local sep_text = " │ "
    local right_w = math.max(36, width - rail_w - dw(sep_text))

    local rail_rows = build_rail(rail_w, icon_set)

    -- Build logical right-pane items (status notes, section headers, sessions,
    -- shared threads), then slice a sliding viewport.
    local display_items = {}
    local selectable_items = {}

    local function push_note(text, hl)
      local b = float.new_line()
      float.add_chunk(b, pad_right(trunc(text, right_w - 1), right_w), hl, 15)
      display_items[#display_items + 1] = { kind = "note", line = float.line_text(b), spans = b.spans }
    end

    -- Surface agent errors or unavailable reasons cleanly at the top of the right pane.
    local inspected_agents = {}
    if state.scope == "all" then
      inspected_agents = agent_filter and { agent_filter } or (state.agents or {})
    elseif state.current_agent then
      inspected_agents = { state.current_agent }
    end
    local warn_glyph = icon_set.warning or ""
    local warn_prefix = warn_glyph ~= "" and (warn_glyph .. " ") or ""
    for _, agent in ipairs(inspected_agents) do
      local unavail = state.unavailable and state.unavailable[agent]
      local astate = state.agent_state and state.agent_state[agent]
      if type(unavail) == "string" and unavail ~= "" then
        push_note("  " .. warn_prefix .. agent .. ": " .. unavail, FHL.warn)
      elseif astate and astate.error then
        push_note("  " .. warn_prefix .. agent .. ": " .. model.error_text(astate.error), FHL.warn)
      end
    end

    local function push_section(label, count)
      local b = float.new_line()
      float.add_chunk(b, "  " .. trunc(label, right_w - 10), FHL.section, 15)
      if count ~= nil then
        float.add_chunk(b, string.format(" (%d)", count), HL.meta, 12)
      end
      local rem = right_w - dw(float.line_text(b))
      if rem > 0 then
        float.add_chunk(b, string.rep(" ", rem))
      end
      display_items[#display_items + 1] = { kind = "section", line = float.line_text(b), spans = b.spans }
    end

    if not threads_only then
      local heading
      if query ~= "" then
        heading = "Matches"
      elseif state.scope == "here" then
        local cwd_path = state.cwd or (visible[1] and visible[1].cwd) or ""
        local short_cwd = model.short_path(cwd_path)
        heading = short_cwd ~= "" and short_cwd or "Current folder"
      elseif state.scope == "agent" then
        heading = tostring(state.current_agent or "Agent") .. " · All folders"
      elseif agent_filter then
        heading = agent_filter
      else
        heading = "All sessions"
      end
      push_section(heading, #visible)

      for _, entry in ipairs(visible) do
        local item = { kind = "row", entry = entry, is_thread = false }
        display_items[#display_items + 1] = item
        item.display_idx = #display_items
        selectable_items[#selectable_items + 1] = item
        item.select_idx = #selectable_items
      end
    end

    if #visible_threads > 0 then
      if #display_items > 0 then
        local sep_b = float.new_line()
        float.add_chunk(sep_b, "  " .. string.rep("─", math.max(4, right_w - 4)) .. "  ", HL.separator, 5)
        display_items[#display_items + 1] = { kind = "sep", line = float.line_text(sep_b), spans = sep_b.spans }
      end
      push_section("Shared Threads", #visible_threads)
      for _, entry in ipairs(visible_threads) do
        local item = { kind = "row", entry = entry, is_thread = true }
        display_items[#display_items + 1] = item
        item.display_idx = #display_items
        selectable_items[#selectable_items + 1] = item
        item.select_idx = #selectable_items
      end
    end

    if #selectable_items == 0 then
      local empty_b = float.new_line()
      float.add_chunk(empty_b, pad_right("  no matching sessions", right_w), HL.empty, 12)
      display_items[#display_items + 1] = { kind = "empty", line = float.line_text(empty_b), spans = empty_b.spans }
    end

    last_selectable = selectable_items
    if #selectable_items == 0 then
      selected_idx = 0
      scroll_top = 1
    else
      selected_idx = math.max(1, math.min(selected_idx > 0 and selected_idx or 1, #selectable_items))
    end

    -- Viewport sizing: header (2) + body + footer (3: rule + Scope + hints/confirm)
    -- always fits inside the floating window. Lock height while searching so
    -- typing never bounces the float up and down.
    local max_window_height = math.max(9, (vim.o.lines or 24) - 4)
    local max_body_rows = math.max(4, math.min(18, max_window_height - 5))
    last_page_size = max_body_rows
    local natural_body_rows = math.min(max_body_rows, math.max(#rail_rows, math.min(#display_items, max_body_rows), 1))
    if query == "" or locked_body_rows == nil then
      locked_body_rows = natural_body_rows
    end
    local body_rows = math.min(max_body_rows, locked_body_rows)

    if #selectable_items > 0 then
      local focus_display = selectable_items[selected_idx].display_idx
      if focus_display < scroll_top then
        scroll_top = focus_display
      elseif focus_display > scroll_top + body_rows - 1 then
        scroll_top = focus_display - body_rows + 1
      end
      if scroll_top > 1 and display_items[scroll_top - 1] and display_items[scroll_top - 1].kind == "section" then
        if focus_display == scroll_top then
          scroll_top = scroll_top - 1
        end
      end
      scroll_top = math.max(1, math.min(scroll_top, math.max(1, #display_items - body_rows + 1)))
    else
      scroll_top = 1
    end

    -- Line 1: Search bar + transient status + counter + refresh glyph.
    local builders = {}
    click_regions = {}
    local top = float.new_line()
    local refresh_glyph = icon_set.refresh or icons.glyph("refresh", "↻")
    local counter_text = ""
    if #selectable_items > 0 and (#display_items > body_rows or #selectable_items > 1) then
      counter_text = string.format("%d / %d", selected_idx, #selectable_items)
    end
    local msg_parts = {}
    if type(status) == "string" and status ~= "" then
      msg_parts[#msg_parts + 1] = status
    end
    if type(state.status) == "string" and state.status ~= "" then
      msg_parts[#msg_parts + 1] = state.status
    end
    local msg_text = table.concat(msg_parts, " · ")

    local right_reserve = dw(refresh_glyph) + 2
    if counter_text ~= "" then
      right_reserve = right_reserve + dw(counter_text) + 2
    end
    local cursor_col = 1
    if query == "" then
      float.add_chunk(top, " Search sessions...", FHL.placeholder, 12)
      cursor_col = 1
    else
      local query_room = math.max(8, width - right_reserve - 4)
      float.add_chunk(top, " ")
      local _, qend = float.add_chunk(top, trunc(query, query_room), HL.prompt, 20)
      cursor_col = qend
    end

    if msg_text ~= "" then
      local msg_room = width - dw(float.line_text(top)) - right_reserve - 3
      if msg_room >= 8 then
        float.add_chunk(top, "   ")
        float.add_chunk(top, trunc(msg_text, msg_room), FHL.warn, 16)
      end
    end

    local pad = math.max(1, width - dw(float.line_text(top)) - right_reserve + 1)
    float.add_chunk(top, string.rep(" ", pad))
    if counter_text ~= "" then
      float.add_chunk(top, counter_text, HL.meta, 12)
      float.add_chunk(top, "  ")
    end
    local rs, re = float.add_chunk(top, refresh_glyph, FHL.refresh, 15)
    float.add_chunk(top, " ")
    click_regions[1] = { { s = rs, e = re + 1, action = { kind = "refresh" } } }
    builders[#builders + 1] = top
    builders[#builders + 1] = float.rule(width, HL.separator)

    -- Middle split body: Left rail │ Right session viewport.
    line_entries = {}
    local blank_rail = string.rep(" ", rail_w)
    local blank_right = string.rep(" ", right_w)
    for slot = 1, body_rows do
      local lnum = #builders + 1
      local b = float.new_line()
      local row_clicks = {}

      local r_row = rail_rows[slot]
      if r_row then
        local base = b.col
        float.add_chunk(b, r_row.line)
        for _, sp in ipairs(r_row.spans or {}) do
          b.spans[#b.spans + 1] = { s = base + sp.s, e = base + sp.e, hl = sp.hl, priority = sp.priority }
        end
        if r_row.click then
          row_clicks[#row_clicks + 1] = { s = base, e = b.col, action = r_row.click }
        end
      else
        float.add_chunk(b, blank_rail)
      end

      float.add_chunk(b, sep_text, HL.separator, 5)

      local right_start = b.col
      local item = display_items[scroll_top + slot - 1]
      if item then
        if item.kind == "row" then
          local built = build_session_row(item.entry, right_w, icon_set, {
            is_thread = item.is_thread,
            selected = item.select_idx == selected_idx,
            custom_item = custom_item,
          })
          float.add_chunk(b, built.line)
          for _, sp in ipairs(built.spans) do
            b.spans[#b.spans + 1] = {
              s = right_start + sp.s,
              e = right_start + sp.e,
              hl = sp.hl,
              priority = sp.priority,
            }
          end
          line_entries[lnum] = item.entry
          row_clicks[#row_clicks + 1] = {
            s = right_start,
            e = b.col,
            action = { kind = "row", select_idx = item.select_idx },
          }
        else
          float.add_chunk(b, item.line)
          for _, sp in ipairs(item.spans or {}) do
            b.spans[#b.spans + 1] = {
              s = right_start + sp.s,
              e = right_start + sp.e,
              hl = sp.hl,
              priority = sp.priority,
            }
          end
        end
      else
        float.add_chunk(b, blank_right)
      end

      if #row_clicks > 0 then
        click_regions[lnum] = row_clicks
      end
      builders[#builders + 1] = b
    end

    -- Bottom chrome (exact 2-line mirror of `Models & Agents`):
    --   Line N+1: horizontal rule
    --   Line N+2: `Scope` pills (`here` / `agent` / `all`)
    --   Line N+3: colored keycap hints (or inline `<C-d>` delete confirmation)
    builders[#builders + 1] = float.rule(width, HL.separator)

    local scope_lnum = #builders + 1
    local scope_line = float.new_line()
    local scope_clicks = {}
    float.add_chunk(scope_line, " Scope  ", FHL.label, 12)
    local scopes = state.scopes or {}
    if #scopes > 0 then
      for idx, sc in ipairs(scopes) do
        if idx > 1 then
          float.add_chunk(scope_line, " ")
        end
        local pill_hl = sc == state.scope and FHL.pill_active or FHL.pill
        local pill_prio = sc == state.scope and 20 or 12
        local ps, pe = float.add_chunk(scope_line, " " .. sc .. " ", pill_hl, pill_prio)
        scope_clicks[#scope_clicks + 1] = { s = ps, e = pe, action = { kind = "scope", scope = sc } }
      end
    else
      float.add_chunk(scope_line, "—", HL.description, 12)
    end
    if #scope_clicks > 0 then
      click_regions[scope_lnum] = scope_clicks
    end
    builders[#builders + 1] = scope_line

    local foot = float.new_line()
    if pending_delete then
      local right_text = "y/<CR> confirm  n/Esc cancel "
      local prefix = " " .. warn_prefix .. "Delete "
      local suffix = "?"
      local label_room = math.max(6, width - dw(prefix) - dw(suffix) - dw(right_text) - 4)
      local quoted = '"' .. trunc(pending_delete.label or "", label_room) .. '"'
      float.add_chunk(foot, prefix, FHL.warn, 15)
      float.add_chunk(foot, quoted, FHL.query, 15)
      float.add_chunk(foot, suffix, FHL.warn, 15)
      local gap = math.max(2, width - dw(float.line_text(foot)) - dw(right_text))
      float.add_chunk(foot, string.rep(" ", gap))
      if dw(float.line_text(foot)) + dw(right_text) <= width then
        float.add_chunk(foot, "y", FHL.key, 15)
        float.add_chunk(foot, "/", HL.footer, 12)
        float.add_chunk(foot, "<CR>", FHL.key, 15)
        float.add_chunk(foot, " confirm  ", "DiagnosticError", 15)
        float.add_chunk(foot, "n", FHL.key, 15)
        float.add_chunk(foot, "/", HL.footer, 12)
        float.add_chunk(foot, "Esc", FHL.key, 15)
        float.add_chunk(foot, " cancel ", HL.footer, 12)
      end
    else
      local hints = {
        { "↑↓", "select" },
        { "<CR>", "open" },
        { "Tab", "agent" },
        { "[ ]", "scope" },
        { "<C-d>", "delete" },
        { "<C-r>", "refresh" },
      }
      if type(state.on_new) == "function" then
        hints[#hints + 1] = { "n", "new" }
      end
      hints[#hints + 1] = { "Esc", "close" }

      local used = 0
      for index, pair in ipairs(hints) do
        local lead = index == 1 and " " or "  "
        local seg_w = dw(lead) + dw(pair[1]) + 1 + dw(pair[2])
        if used + seg_w <= width - 1 then
          float.add_chunk(foot, lead, HL.footer, 12)
          float.add_chunk(foot, pair[1], FHL.key, 15)
          float.add_chunk(foot, " " .. pair[2], HL.footer, 12)
          used = used + seg_w
        end
      end
    end
    builders[#builders + 1] = foot

    float.render_lines(buf, ns, builders)

    local target_height = math.max(6, math.min(#builders, (vim.o.lines or 24) - 4))
    local row_pos, col_pos = float.center(width, target_height)
    if
      not last_win_cfg
      or last_win_cfg.width ~= width
      or last_win_cfg.height ~= target_height
      or last_win_cfg.row ~= row_pos
      or last_win_cfg.col ~= col_pos
    then
      last_win_cfg = { width = width, height = target_height, row = row_pos, col = col_pos }
      pcall(vim.api.nvim_win_set_config, win, {
        relative = "editor",
        width = width,
        height = target_height,
        row = row_pos,
        col = col_pos,
      })
    end
    -- Keep the cursor on the top search bar (like `Models & Agents`), never
    -- covering row markers.
    pcall(vim.api.nvim_win_set_cursor, win, { 1, cursor_col })
  end

  ---@return table|nil
  local function current_entry()
    local line = vim.api.nvim_win_get_cursor(win)[1]
    -- Honor direct `nvim_win_set_cursor` calls onto a visible row (used by tests).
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

  ---Cycle the left-rail target (`All` -> available agents -> `Shared`), matching
  ---`<Tab>` / `<S-Tab>` / `<C-l>` / `<C-h>` in `Models & Agents`.
  local function cycle_rail(delta)
    if busy then
      return
    end
    pending_delete = nil
    local agents = rail_agents()
    local items = {}
    local show_all = has_scope("all") and #agents > 1
    if show_all then
      items[#items + 1] = { kind = "all" }
    end
    for _, agent in ipairs(agents) do
      local unavail = state.unavailable and state.unavailable[agent]
      if not (type(unavail) == "string" and unavail ~= "") then
        items[#items + 1] = { kind = "agent", agent = agent }
      end
    end
    if state.scope == "all" and type(state.thread_entries) == "table" and #state.thread_entries > 0 then
      items[#items + 1] = { kind = "shared" }
    end
    if #items <= 1 then
      return
    end

    local cur = 1
    if threads_only then
      for i, item in ipairs(items) do
        if item.kind == "shared" then
          cur = i
          break
        end
      end
    elseif state.scope == "all" then
      if agent_filter == nil then
        cur = 1
      else
        for i, item in ipairs(items) do
          if item.kind == "agent" and item.agent == agent_filter then
            cur = i
            break
          end
        end
      end
    else
      for i, item in ipairs(items) do
        if item.kind == "agent" and item.agent == state.current_agent then
          cur = i
          break
        end
      end
    end

    local target = items[((cur - 1 + (delta or 1)) % #items) + 1]
    selected_idx = 1
    scroll_top = 1
    if target.kind == "all" then
      threads_only = false
      agent_filter = nil
      pending_agent_filter = nil
      if state.scope ~= "all" and type(state.on_select_scope) == "function" then
        state.on_select_scope("all")
      else
        recompute()
        render()
      end
    elseif target.kind == "agent" then
      threads_only = false
      if state.scope == "all" then
        agent_filter = target.agent
        recompute()
        render()
      elseif has_scope("all") and type(state.on_select_scope) == "function" then
        pending_agent_filter = target.agent
        state.on_select_scope("all")
      end
    elseif target.kind == "shared" then
      threads_only = true
      agent_filter = nil
      recompute()
      render()
    end
  end

  local function type_char(char)
    if busy then
      return
    end
    if pending_delete then
      if char:lower() == "y" then
        confirm_delete()
      else
        cancel_delete()
      end
      return
    end
    query = query .. char
    selected_idx = 1
    scroll_top = 1
    recompute()
    render()
  end

  local function backspace()
    if cancel_delete() then
      return
    end
    if query ~= "" then
      local count = vim.fn.strchars(query)
      query = vim.fn.strcharpart(query, 0, math.max(0, count - 1))
      selected_idx = 1
      scroll_top = 1
      recompute()
      render()
    end
  end

  local function step_scope(delta)
    if busy then
      return
    end
    pending_delete = nil
    local scopes = state.scopes or {}
    if #scopes <= 1 then
      if type(state.on_cycle_scope) == "function" then
        state.on_cycle_scope()
      end
      return
    end
    local cur = 1
    for i, s in ipairs(scopes) do
      if s == state.scope then
        cur = i
        break
      end
    end
    local target = scopes[((cur - 1 + delta) % #scopes) + 1]
    if type(state.on_select_scope) == "function" then
      state.on_select_scope(target)
    elseif type(state.on_cycle_scope) == "function" then
      state.on_cycle_scope()
    end
  end

  local function open_current()
    local entry = current_entry()
    if entry and type(state.on_open) == "function" then
      state.on_open(entry)
    end
  end

  local function handle_mouse()
    if busy or not vim.api.nvim_win_is_valid(win) then
      return
    end
    local pos = vim.fn.getmousepos()
    if not pos or pos.winid ~= win then
      return
    end
    local lnum = tonumber(pos.line) or 0
    local col0 = math.max(0, (tonumber(pos.column) or 1) - 1)
    local regions = click_regions[lnum]
    if not regions then
      return
    end
    for _, region in ipairs(regions) do
      if col0 >= region.s and col0 < region.e then
        local act = region.action
        if act.kind == "refresh" then
          pending_delete = nil
          if type(state.on_refresh) == "function" then
            state.on_refresh()
          end
        elseif act.kind == "scope" then
          pending_delete = nil
          if act.scope ~= state.scope and type(state.on_select_scope) == "function" then
            state.on_select_scope(act.scope)
          end
        elseif act.kind == "rail_all" then
          pending_delete = nil
          threads_only = false
          agent_filter = nil
          pending_agent_filter = nil
          if state.scope ~= "all" and type(state.on_select_scope) == "function" then
            state.on_select_scope("all")
          else
            selected_idx = 1
            scroll_top = 1
            recompute()
            render()
          end
        elseif act.kind == "rail_agent" then
          pending_delete = nil
          threads_only = false
          if state.scope == "all" then
            agent_filter = act.agent
            selected_idx = 1
            scroll_top = 1
            recompute()
            render()
          elseif
            act.agent ~= state.current_agent
            and has_scope("all")
            and type(state.on_select_scope) == "function"
          then
            pending_agent_filter = act.agent
            selected_idx = 1
            scroll_top = 1
            state.on_select_scope("all")
          end
        elseif act.kind == "rail_shared" then
          pending_delete = nil
          threads_only = true
          agent_filter = nil
          selected_idx = 1
          scroll_top = 1
          recompute()
          render()
        elseif act.kind == "row" then
          pending_delete = nil
          if selected_idx == act.select_idx then
            open_current()
          else
            selected_idx = act.select_idx
            render()
          end
        end
        return
      end
    end
  end

  -- Install text mappings first so navigation/close bindings below win.
  -- Matches `Models & Agents`: includes space and `:`, and preserves case.
  local charset = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/-_.@: "
  for _, char in ipairs(vim.fn.split(charset, "\\zs")) do
    vim.keymap.set("n", char, function()
      type_char(char)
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
    open_current()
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
    cycle_rail(1)
  end, "next agent")
  map("<C-l>", function()
    cycle_rail(1)
  end, "next agent")
  map("<S-Tab>", function()
    cycle_rail(-1)
  end, "previous agent")
  map("<C-h>", function()
    cycle_rail(-1)
  end, "previous agent")
  map("[", function()
    step_scope(-1)
  end, "previous scope")
  map("<M-h>", function()
    step_scope(-1)
  end, "previous scope")
  map("]", function()
    step_scope(1)
  end, "next scope")
  map("<M-l>", function()
    step_scope(1)
  end, "next scope")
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
    type_char("n")
  end, "new conversation")
  map("<Esc>", function()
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
  map("q", function()
    if cancel_delete() then
      return
    end
    if query == "" then
      finish(nil)
    else
      type_char("q")
    end
  end, "close")
  map("j", function()
    if cancel_delete() then
      return
    end
    if query == "" then
      move(1)
    else
      type_char("j")
    end
  end, "next")
  map("k", function()
    if cancel_delete() then
      return
    end
    if query == "" then
      move(-1)
    else
      type_char("k")
    end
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
    if cancel_delete() then
      return
    end
    if query == "" then
      if #last_selectable > 0 then
        selected_idx = #last_selectable
        render()
      end
    else
      type_char("G")
    end
  end, "last")
  map("gg", function()
    if cancel_delete() then
      return
    end
    if query == "" then
      if #last_selectable > 0 then
        selected_idx = 1
        render()
      end
    else
      type_char("gg")
    end
  end, "first")
  map("<BS>", backspace, "erase filter")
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
  map("<LeftMouse>", handle_mouse, "click")

  recompute()
  render()

  vim.api.nvim_create_autocmd("BufLeave", {
    buffer = buf,
    callback = function()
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
