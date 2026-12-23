-- Orca-style unified Agent + Model + Thinking switcher.
--
-- One floating window with a top filter bar, a left rail of agents, a right
-- model list (Recent + all models, or cross-agent fuzzy results while typing)
-- and a bottom thinking/reasoning effort bar. The app layer owns the catalog
-- and the selection side effects; this module only renders the view state and
-- translates keys/mouse clicks into callbacks.
local icons = require("ade.ui.icons")
local highlights = require("ade.ui.highlights")
local fuzzy = require("ade.ui.fuzzy")
local model_text = require("ade.ui.session_browser.model")

local HL = highlights.model_switcher
local M = {}

local function one_line(value)
  return (tostring(value or ""):gsub("[\r\n]+", " "))
end

local function truncate(text, max)
  return model_text.truncate(one_line(text), max)
end

local function dw(text)
  return vim.api.nvim_strwidth(tostring(text or ""))
end

local function icon_glyph(ic, overrides, key, alternate, fallback)
  local explicit = icons.override(overrides, key)
  if explicit == nil and alternate then
    explicit = icons.override(overrides, alternate)
  end
  if explicit ~= nil then
    return explicit == false and "" or explicit
  end
  local value = ic and ic[key]
  if value == nil and alternate and ic then
    value = ic[alternate]
  end
  if value ~= nil then
    return value
  end
  return fallback or ""
end

local function model_key(agent, model)
  return tostring(agent) .. "\0" .. tostring(model)
end

local function new_line()
  return { chunks = {}, spans = {}, regions = {}, col = 0 }
end

local function add_chunk(b, text, hl, priority)
  text = text or ""
  local start = b.col
  if text ~= "" then
    b.col = start + #text
    b.chunks[#b.chunks + 1] = text
    if hl then
      b.spans[#b.spans + 1] = { s = start, e = b.col, hl = hl, priority = priority or 5 }
    end
  end
  return start, b.col
end

local function line_text(b)
  return table.concat(b.chunks)
end

---Open the unified model switcher.
---@param view table
---@return table handle
function M.open(view)
  local state = { view = view }
  local query = ""
  local selected_agent = view.current_agent
  local selected_key = nil
  local selected_occurrence = 1
  local selected_pos = nil
  local last_selectable = nil
  local thinking_overrides = {}
  local lines = {}
  local region_rows = {}
  local current_regions = {}
  local key_actions = {}
  local settled = false
  local search_cache = fuzzy.new_cache()
  local cached_agents_ref = nil
  local cached_candidates = nil
  local locked_content_height = nil
  local last_win_height = nil
  local width = math.max(50, math.min(116, vim.o.columns - 2))
  local prev_win = vim.api.nvim_get_current_win()
  local ns = vim.api.nvim_create_namespace("ade_model_switcher")

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "ade_model_switcher"
  vim.b[buf].ade_picker = true

  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    style = "minimal",
    border = "rounded",
    title = " Models & Agents ",
    title_pos = "center",
    width = width,
    height = 10,
    row = math.max(0, math.floor((vim.o.lines - 10) / 2) - 1),
    col = math.max(0, math.floor((vim.o.columns - width) / 2)),
  })
  vim.wo[win].winhighlight = highlights.model_switcher_winhl()
  vim.wo[win].cursorline = false
  vim.wo[win].wrap = false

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

  local function find_agent(id)
    for _, agent in ipairs(state.view.agents or {}) do
      if agent.id == id then
        return agent
      end
    end
    return nil
  end

  local function compute_entries(ic, overrides)
    local entries, selectable = {}, {}
    local agents = state.view.agents or {}
    local function note(text, hl)
      entries[#entries + 1] = { type = "note", text = one_line(text), hl = hl or HL.description }
    end
    local warn_glyph = icon_glyph(ic, overrides, "warning", nil, "󰀪")
    local warn_prefix = warn_glyph ~= "" and (warn_glyph .. " ") or ""
    if type(state.view.status) == "string" and state.view.status ~= "" then
      note("  " .. warn_prefix .. model_text.error_text(state.view.status), HL.warn)
    end
    local function add_model(agent, model, opts)
      opts = opts or {}
      entries[#entries + 1] = {
        type = "model",
        agent = agent,
        model = model,
        recent = opts.recent == true,
        tag = opts.tag == true,
      }
    end
    if query ~= "" then
      if cached_agents_ref ~= agents or not cached_candidates then
        cached_agents_ref = agents
        cached_candidates = {}
        for _, agent in ipairs(agents) do
          if agent.available ~= false then
            for _, model in ipairs(agent.models or {}) do
              cached_candidates[#cached_candidates + 1] = {
                agent = agent,
                model = model,
                haystack = table.concat({
                  agent.id,
                  tostring(model.name or ""),
                  tostring(model.id or ""),
                }, " "),
              }
            end
          end
        end
      end
      local ranked = fuzzy.filter_cached(search_cache, cached_candidates, query, function(item)
        return item.haystack
      end)
      for _, item in ipairs(ranked) do
        add_model(item.agent, item.model, { tag = true })
      end
      if #entries == 0 then
        note("  no matching models", HL.empty)
      end
    else
      search_cache.query = nil
      search_cache.results = nil
      local agent = find_agent(selected_agent)
      if not agent then
        note("  no agents configured", HL.empty)
      elseif agent.available == false then
        note("  " .. one_line(agent.id) .. " is unavailable", HL.disabled)
        if type(agent.reason) == "string" and agent.reason ~= "" then
          note("  " .. one_line(agent.reason), HL.disabled)
        end
      else
        if agent.refreshing or agent.loading then
          local glyph = icon_glyph(ic, overrides, "loading", nil, "")
          note("  " .. glyph .. (glyph ~= "" and " " or "") .. "Loading...", HL.loading)
        end
        if type(agent.error) == "string" and agent.error ~= "" then
          note("  " .. warn_prefix .. model_text.error_text(agent.error), HL.warn)
        end
        local models = agent.models or {}
        if #models > 0 then
          local by_id = {}
          for _, model in ipairs(models) do
            local id = tostring(model.id)
            if by_id[id] == nil then
              by_id[id] = model
            end
          end
          local recent_rows = {}
          for _, id in ipairs(agent.recent or {}) do
            local model = by_id[tostring(id)]
            if model then
              recent_rows[#recent_rows + 1] = model
            end
          end
          if #recent_rows > 0 then
            entries[#entries + 1] = { type = "header", text = "  Recent" }
            for _, model in ipairs(recent_rows) do
              add_model(agent, model, { recent = true })
            end
            entries[#entries + 1] = { type = "separator" }
          end
          for _, model in ipairs(models) do
            add_model(agent, model)
          end
        elseif
          not (agent.refreshing or agent.loading) and not (type(agent.error) == "string" and agent.error ~= "")
        then
          note("  no models reported", HL.empty)
        end
      end
    end
    for _, entry in ipairs(entries) do
      if entry.type == "model" then
        selectable[#selectable + 1] = entry
        entry.selectable_index = #selectable
      end
    end
    return entries, selectable, agents
  end

  local function default_index(selectable, agent)
    if
      agent
      and agent.id == state.view.current_agent
      and state.view.current_model ~= nil
      and tostring(state.view.current_model) ~= ""
    then
      for i, entry in ipairs(selectable) do
        if tostring(entry.model.id) == tostring(state.view.current_model) then
          return i
        end
      end
    end
    return #selectable > 0 and 1 or nil
  end

  local function sync_selection(selectable, agents)
    local agent = find_agent(selected_agent)
    if not agent then
      selected_agent = state.view.current_agent
      agent = find_agent(selected_agent)
    end
    if not agent and #agents > 0 then
      selected_agent = agents[1].id
      agent = agents[1]
    end
    local target
    if selected_key then
      local seen = 0
      for i, entry in ipairs(selectable) do
        if model_key(entry.agent.id, entry.model.id) == selected_key then
          seen = seen + 1
          if seen == (selected_occurrence or 1) then
            target = i
            break
          end
        end
      end
      if not target then
        for i, entry in ipairs(selectable) do
          if model_key(entry.agent.id, entry.model.id) == selected_key then
            target = i
            break
          end
        end
      end
    end
    if not target then
      target = default_index(selectable, agent)
    end
    selected_pos = target
    last_selectable = selectable
    if selected_pos then
      local row = selectable[selected_pos]
      selected_agent = row.agent.id
      selected_key = model_key(row.agent.id, row.model.id)
      local seen = 0
      for i = 1, selected_pos do
        local entry = selectable[i]
        if model_key(entry.agent.id, entry.model.id) == selected_key then
          seen = seen + 1
        end
      end
      selected_occurrence = seen
    else
      selected_key = nil
      selected_occurrence = 1
    end
  end

  local function highlighted()
    if selected_pos and last_selectable then
      return last_selectable[selected_pos]
    end
    return nil
  end

  local function thinking_state(row)
    if not row or not row.model then
      return nil
    end
    local info = row.model.thinking
    if type(info) ~= "table" then
      return nil
    end
    local options = type(info.options) == "table" and info.options or {}
    if #options == 0 then
      return nil
    end
    local key = model_key(row.agent.id, row.model.id)
    local selected = thinking_overrides[key]
    local valid = false
    if selected ~= nil then
      for _, option in ipairs(options) do
        if option.value == selected then
          valid = true
          break
        end
      end
    end
    if not valid then
      selected = info.current
    end
    local index = 1
    for i, option in ipairs(options) do
      if option.value == selected then
        index = i
        break
      end
    end
    selected = options[index].value
    return {
      key = key,
      id = info.id,
      name = info.name or "Thinking",
      options = options,
      value = selected,
      index = index,
      agent_id = row.agent.id,
      model_id = row.model.id,
    }
  end

  local function commit_line(b)
    local l0 = #lines
    lines[#lines + 1] = (line_text(b):gsub("[\r\n]", " "))
    for _, span in ipairs(b.spans) do
      region_rows._spans = region_rows._spans or {}
      region_rows._spans[#region_rows._spans + 1] = { l0, span.s, span.e, span.hl, span.priority }
    end
    if #b.regions > 0 then
      region_rows[l0 + 1] = b.regions
    end
  end

  local function render()
    if settled or not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_win_is_valid(win) then
      return
    end
    local content_width = width
    local rail_width = math.max(14, math.min(22, math.floor(content_width * 0.24)))
    local main_width = math.max(20, content_width - rail_width - 2)
    local use_icons = state.view.use_icons
    local overrides = state.view.icon_overrides
    local ic = icons.get(use_icons, overrides)
    local entries, selectable, agents = compute_entries(ic, overrides)
    sync_selection(selectable, agents)
    local row = highlighted()
    local tstate = thinking_state(row)
    lines = {}
    region_rows = {}
    local function add_region(line_no, kind, s, e, payload)
      local list = region_rows[line_no] or {}
      region_rows[line_no] = list
      list[#list + 1] = { kind = kind, s = s, e = e, payload = payload }
    end

    local custom_rail_item = highlights.is_customized(HL.rail_item) or highlights.is_customized(highlights.picker.item)
    local custom_item = highlights.is_customized(HL.item) or highlights.is_customized(highlights.picker.item)

    -- Top search / filter bar.
    local top = new_line()
    local refresh_text = icon_glyph(ic, overrides, "refresh", "loading", "↻")
    local cursor_col = 1
    if query == "" then
      add_chunk(top, " Search all models and agents...", HL.placeholder, 12)
    else
      local room = math.max(8, content_width - dw(refresh_text) - 8)
      add_chunk(top, " ", nil, 5)
      local _, query_end = add_chunk(top, truncate(query, room), HL.query, 15)
      cursor_col = query_end
    end
    local pad = math.max(1, content_width - dw(line_text(top)) - dw(refresh_text) - 1)
    add_chunk(top, string.rep(" ", pad))
    local rs, re = add_chunk(top, refresh_text, HL.refresh, 15)
    add_region(1, "refresh", rs, re)
    commit_line(top)

    local rule = new_line()
    add_chunk(rule, string.rep("─", content_width), HL.separator, 5)
    commit_line(rule)

    local max_content = math.max(4, math.min(14, (vim.o.lines or 24) - 8))
    local natural_height = math.max(5, math.min(max_content, math.max(#entries, #agents, 5)))
    -- Keep window height locked while typing so filtering never bounces the float.
    if query == "" or locked_content_height == nil then
      locked_content_height = natural_height
    end
    local content_height = math.min(max_content, locked_content_height)
    local selected_entry_index
    for i, entry in ipairs(entries) do
      if entry.selectable_index == selected_pos then
        selected_entry_index = i
        break
      end
    end
    local entry_start = 1
    if #entries > content_height then
      local focus = selected_entry_index or 1
      entry_start = math.max(1, math.min(focus - math.floor(content_height / 2), #entries - content_height + 1))
    end
    local rail_focus = 1
    for i, agent in ipairs(agents) do
      if agent.id == selected_agent then
        rail_focus = i
        break
      end
    end
    local rail_start = 1
    if #agents > content_height then
      rail_start = math.max(1, math.min(rail_focus - math.floor(content_height / 2), #agents - content_height + 1))
    end

    local active_glyph = icon_glyph(ic, overrides, "active_mark", nil, "󰄬")
    local marker_w = math.max(2, active_glyph ~= "" and (dw(active_glyph) + 1) or 0)
    local active_marker = active_glyph ~= "" and (active_glyph .. " ") or string.rep(" ", marker_w)
    local blank_marker = string.rep(" ", marker_w)

    for slot = 1, content_height do
      local b = new_line()
      local agent = agents[rail_start + slot - 1]
      local rail = new_line()
      if agent then
        local selected_rail = agent.id == selected_agent
        local icon = icons.chat_agent_icon(ic, overrides, agent.id, agent.profile or agent.id)
        local marker = (agent.current and active_glyph ~= "") and active_marker or blank_marker
        local max_name = math.max(3, rail_width - dw(marker) - dw(icon) - (icon ~= "" and 1 or 0) - 1)
        add_chunk(rail, " ")
        add_chunk(rail, marker, (agent.current and active_glyph ~= "") and HL.active_mark or nil, 18)
        if icon ~= "" then
          add_chunk(rail, icon .. " ", agent.available == false and HL.disabled or nil, 15)
        end
        local name_hl, name_prio
        if agent.available == false then
          name_hl, name_prio = HL.disabled, 15
        elseif selected_rail then
          name_hl, name_prio = HL.rail_active_item, 15
        elseif custom_rail_item then
          name_hl, name_prio = HL.rail_item, 5
        end
        add_chunk(rail, truncate(one_line(agent.id), max_name), name_hl, name_prio)
      end
      local rail_used = dw(line_text(rail))
      if rail_used < rail_width then
        add_chunk(rail, string.rep(" ", rail_width - rail_used))
      end
      local rail_end = rail.col
      add_chunk(b, line_text(rail))
      for _, span in ipairs(rail.spans) do
        b.spans[#b.spans + 1] = span
      end
      if agent then
        if agent.id == selected_agent then
          b.spans[#b.spans + 1] = { s = 0, e = rail_end, hl = HL.rail_active, priority = 10 }
        end
        b.regions[#b.regions + 1] = { kind = "rail", s = 0, e = rail_end, payload = agent }
      end
      add_chunk(b, "│", HL.separator, 5)
      local main_start_col = b.col
      local entry = entries[entry_start + slot - 1]
      if entry then
        if entry.type == "model" then
          local a, m = entry.agent, entry.model
          local active = a.id == state.view.current_agent and tostring(state.view.current_model) == tostring(m.id)
          local focused = entry.selectable_index == selected_pos
          local marker = (active and active_glyph ~= "") and active_marker or blank_marker
          local icon_agent = entry.tag and icons.chat_agent_icon(ic, overrides, a.id, a.profile or a.id) or ""
          local agent_name = one_line(a.id)
          local base_prefix = " "
            .. marker
            .. (entry.tag and ((icon_agent ~= "" and (icon_agent .. " ") or "") .. agent_name .. " · ") or "")
          local desc = type(m.description) == "string" and one_line(m.description) or ""
          local desc_part = ""
          local available_room = math.max(6, main_width - dw(base_prefix) - 1)
          if desc ~= "" and available_room > 12 then
            local desc_room = math.min(math.floor(available_room * 0.4), 28)
            desc_part = "  " .. truncate(desc, math.max(4, desc_room - 2))
          end
          local name_room = math.max(4, main_width - dw(base_prefix) - dw(desc_part) - 1)
          local name_text = truncate(one_line(m.name or tostring(m.id)), name_room)
          add_chunk(b, " ")
          add_chunk(b, marker, (active and active_glyph ~= "") and HL.active_mark or nil, 18)
          if entry.tag then
            if icon_agent ~= "" then
              add_chunk(b, icon_agent .. " ", HL.tag, 15)
            end
            add_chunk(b, agent_name, HL.tag, 15)
            add_chunk(b, " · ", HL.separator, 15)
          end
          local model_hl, model_prio
          if focused then
            model_hl, model_prio = HL.selection_item, 15
          elseif active then
            model_hl, model_prio = HL.active_item, 15
          elseif custom_item then
            model_hl, model_prio = HL.item, 5
          end
          add_chunk(b, name_text, model_hl, model_prio)
          if desc_part ~= "" then
            add_chunk(b, desc_part, HL.description, 15)
          end
          local main_text = line_text(b):sub(main_start_col + 1)
          local main_used = dw(main_text)
          if main_used < main_width then
            add_chunk(b, string.rep(" ", main_width - main_used))
          end
          local main_end_col = b.col
          b.regions[#b.regions + 1] = { kind = "model", s = main_start_col, e = main_end_col, payload = entry }
          if focused then
            b.spans[#b.spans + 1] = { s = main_start_col, e = main_end_col, hl = HL.selection, priority = 10 }
          end
          if query ~= "" then
            for _, range in ipairs(fuzzy.highlight_ranges(query, main_text)) do
              b.spans[#b.spans + 1] = {
                s = main_start_col + range.s,
                e = main_start_col + range.e,
                hl = HL.match,
                priority = 30,
              }
            end
          end
        elseif entry.type == "separator" then
          add_chunk(b, truncate("  " .. string.rep("─", math.max(4, main_width - 4)), main_width), HL.separator, 5)
        elseif entry.type == "header" then
          add_chunk(b, truncate(entry.text or "", main_width), HL.section, 12)
        else
          add_chunk(b, truncate(one_line(entry.text), main_width), entry.hl or HL.description, 12)
        end
      end
      commit_line(b)
    end

    local rule2 = new_line()
    add_chunk(rule2, string.rep("─", content_width), HL.separator, 5)
    commit_line(rule2)

    -- Bottom thinking / reasoning effort bar.
    local thinking_line = new_line()
    local label = tstate and one_line(tstate.name) or "Thinking"
    add_chunk(thinking_line, " " .. label .. "  ", HL.label, 12)
    if tstate then
      for index, option in ipairs(tstate.options) do
        local pill = " " .. one_line(option.name or option.value) .. " "
        local selected = index == tstate.index
        local ps, pe =
          add_chunk(thinking_line, pill, selected and HL.thinking_active or HL.thinking, selected and 15 or 12)
        thinking_line.regions[#thinking_line.regions + 1] = {
          kind = "thinking",
          s = ps,
          e = pe,
          payload = { value = option.value, index = index },
        }
        add_chunk(thinking_line, " ")
      end
    else
      add_chunk(thinking_line, "—", HL.description, 12)
    end
    commit_line(thinking_line)

    -- Footer hints (and the direct-backend fallback hint).
    local function add_footer_hints(line_buf, items)
      local used = 0
      local function push_part(text, hl)
        local remaining = content_width - used
        if remaining <= 0 or text == "" then
          return
        end
        local piece = dw(text) <= remaining and text or truncate(text, remaining)
        if piece ~= "" then
          add_chunk(line_buf, piece, hl, 12)
          used = used + dw(piece)
        end
      end
      for index, pair in ipairs(items) do
        push_part(index == 1 and " " or "  ", HL.footer)
        push_part(pair[1], HL.key)
        push_part(" " .. pair[2], HL.footer)
      end
    end

    local footer = new_line()
    local hint = type(state.view.hint) == "string" and state.view.hint ~= "" and state.view.hint or nil
    if hint then
      add_footer_hints(footer, {
        { "<CR>", "select" },
        { "[ ]", "thinking" },
        { "<C-r>", "refresh" },
        { "Esc", "close" },
      })
      commit_line(footer)
      local hint_line = new_line()
      add_chunk(hint_line, truncate(" " .. one_line(hint), content_width), HL.description, 12)
      commit_line(hint_line)
    else
      add_footer_hints(footer, {
        { "↑↓", "select" },
        { "Tab", "agent" },
        { "[ ]", "thinking" },
        { "<C-r>", "refresh" },
        { "<CR>", "select" },
        { "Esc", "close" },
      })
      commit_line(footer)
    end

    local spans = region_rows._spans or {}
    region_rows._spans = nil
    current_regions = region_rows

    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    for _, span in ipairs(spans) do
      pcall(vim.api.nvim_buf_set_extmark, buf, ns, span[1], span[2], {
        end_col = span[3],
        hl_group = span[4],
        priority = span[5],
      })
    end
    local target_height = math.max(6, math.min(#lines, (vim.o.lines or 24) - 2))
    if last_win_height ~= target_height then
      last_win_height = target_height
      pcall(vim.api.nvim_win_set_height, win, target_height)
    end
    pcall(vim.api.nvim_win_set_cursor, win, { 1, cursor_col })
  end

  local function move(delta)
    local selectable = last_selectable or {}
    if #selectable == 0 then
      return
    end
    local pos = math.max(1, math.min(#selectable, (selected_pos or 1) + delta))
    local row = selectable[pos]
    selected_key = model_key(row.agent.id, row.model.id)
    local seen = 0
    for i = 1, pos do
      local entry = selectable[i]
      if model_key(entry.agent.id, entry.model.id) == selected_key then
        seen = seen + 1
      end
    end
    selected_occurrence = seen
    render()
  end

  local function select_agent(id)
    selected_agent = id
    selected_key = nil
    selected_occurrence = 1
    render()
  end

  local function cycle_agent(delta)
    local agents = state.view.agents or {}
    if #agents == 0 then
      return
    end
    local index = 1
    for i, agent in ipairs(agents) do
      if agent.id == selected_agent then
        index = i
        break
      end
    end
    index = ((index - 1 + delta) % #agents) + 1
    query = ""
    select_agent(agents[index].id)
  end

  local function step_thinking(delta)
    local row = highlighted()
    local tstate = thinking_state(row)
    if not tstate then
      return
    end
    local index = ((tstate.index - 1 + delta) % #tstate.options) + 1
    thinking_overrides[tstate.key] = tstate.options[index].value
    render()
  end

  local function selection_for(row)
    local tstate = thinking_state(row)
    return {
      agent = row.agent.id,
      model = row.model.id,
      thinking = tstate and tstate.value or nil,
      thinking_id = tstate and tstate.id or nil,
    }
  end

  local function choose_row(row)
    if not row then
      return
    end
    local selection = selection_for(row)
    finish(function()
      if type(state.view.on_select) == "function" then
        pcall(state.view.on_select, selection)
      end
    end)
  end

  local function confirm_current()
    choose_row(highlighted())
  end

  local function type_char(char)
    if query == "" and char == "q" then
      finish(nil)
      return
    end
    query = query .. char
    render()
  end

  local function backspace()
    if query ~= "" then
      local count = vim.fn.strchars(query)
      query = vim.fn.strcharpart(query, 0, math.max(0, count - 1))
      render()
    end
  end

  local function clear_query()
    if query ~= "" then
      query = ""
      render()
    end
  end

  local function click_at(line, col)
    local regions = current_regions[line] or {}
    for _, region in ipairs(regions) do
      if col >= region.s and col < region.e then
        if region.kind == "refresh" then
          if type(state.view.on_refresh) == "function" then
            pcall(state.view.on_refresh, true)
          end
        elseif region.kind == "rail" then
          query = ""
          select_agent(region.payload.id)
        elseif region.kind == "thinking" then
          local row = highlighted()
          local tstate = thinking_state(row)
          if tstate then
            thinking_overrides[tstate.key] = region.payload.value
            render()
          end
        elseif region.kind == "model" then
          choose_row(region.payload)
        end
        return
      end
    end
  end

  local function mouse_click()
    if not vim.api.nvim_win_is_valid(win) then
      return
    end
    local pos = vim.fn.getmousepos()
    if not pos or pos.winid ~= win then
      return
    end
    local line = tonumber(pos.line) or 0
    local col = math.max(0, (tonumber(pos.column) or 1) - 1)
    click_at(line, col)
  end

  local function map(lhs, fn)
    key_actions[lhs] = fn
    vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, silent = true })
  end

  map("<CR>", confirm_current)
  map("<Esc>", function()
    finish(nil)
  end)
  map("<C-c>", function()
    finish(nil)
  end)
  map("<Down>", function()
    move(1)
  end)
  map("<C-n>", function()
    move(1)
  end)
  map("<Up>", function()
    move(-1)
  end)
  map("<C-p>", function()
    move(-1)
  end)
  map("<Tab>", function()
    cycle_agent(1)
  end)
  map("<C-l>", function()
    cycle_agent(1)
  end)
  map("<S-Tab>", function()
    cycle_agent(-1)
  end)
  map("<C-h>", function()
    cycle_agent(-1)
  end)
  map("[", function()
    step_thinking(-1)
  end)
  map("<M-h>", function()
    step_thinking(-1)
  end)
  map("]", function()
    step_thinking(1)
  end)
  map("<M-l>", function()
    step_thinking(1)
  end)
  map("<C-r>", function()
    if type(state.view.on_refresh) == "function" then
      pcall(state.view.on_refresh, true)
    end
  end)
  map("<BS>", backspace)
  map("<C-u>", clear_query)
  map("j", function()
    if query == "" then
      move(1)
    else
      type_char("j")
    end
  end)
  map("k", function()
    if query == "" then
      move(-1)
    else
      type_char("k")
    end
  end)
  map("q", function()
    if query == "" then
      finish(nil)
    else
      type_char("q")
    end
  end)
  map("<LeftMouse>", mouse_click)

  local charset = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/-_.@: "
  for _, char in ipairs(vim.fn.split(charset, "\\zs")) do
    if char ~= "j" and char ~= "k" and char ~= "q" then
      map(char, function()
        type_char(char)
      end)
    end
  end

  render()

  vim.api.nvim_create_autocmd("BufLeave", {
    buffer = buf,
    callback = function()
      finish(nil)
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
  function handle:query()
    return query
  end
  function handle:press(key)
    local fn = key_actions[key]
    if fn then
      fn()
    end
  end
  function handle:click(line, col)
    click_at(line, col or 0)
  end
  function handle:regions()
    return vim.deepcopy(current_regions)
  end
  function handle:agent()
    return selected_agent
  end
  function handle:selected()
    local row = highlighted()
    if not row then
      return nil
    end
    return selection_for(row)
  end
  function handle:thinking()
    local row = highlighted()
    local tstate = thinking_state(row)
    if not tstate then
      return nil
    end
    return vim.deepcopy(tstate)
  end
  return handle
end

return M
