-- Transcript layout: session blocks -> display lines, metadata and mapping.
--
-- Pure computation over a session projection: no buffers, windows or extmarks.
-- `ade.ui.chat` owns the view and hands the result to `ade.ui.buffer_renderer`.
local blocks = require("ade.ui.blocks")
local session_state = require("ade.session.state")
local metrics = require("ade.ui.render_metrics")
local work_summary = require("ade.ui.work_summary")

local M = {}

---Length of a string field, tolerating missing values and other types.
---@param value any
---@return integer
local function len(value)
  return type(value) == "string" and #value or 0
end

local EMPTY_HINT = "Start a conversation with the agent."
local TRIMMED_HINT = "Earlier messages omitted by local memory limits."

---Cheap change detector for a block.
---
---Replaces a signature string built with `table.concat` + `tostring` for every
---block on every render tick. Fields are compared directly instead, which
---avoids the allocations while staying just as precise.
---@param block AdeBlock
---@return table
local function block_signature(block)
  -- `raw_output` is only printed for failed tools; inspecting it on every tick
  -- for every block would cost more than the render itself.
  local raw_len = -1
  if block.raw_output ~= nil and block.status == "failed" then
    local dump = type(block.raw_output) == "string" and block.raw_output or vim.inspect(block.raw_output)
    raw_len = #dump
  end
  -- A shell command is rendered into the card body when expanded, so a later
  -- update that only fills `rawInput` has to invalidate the cached lines.
  local command_len = -1
  if block.tool_kind == "execute" then
    local input = block.raw_input
    if type(input) == "string" then
      command_len = #input
    elseif type(input) == "table" then
      command_len = #(
        type(input.command) == "string" and input.command
        or type(input.cmd) == "string" and input.cmd
        or ""
      )
    end
    -- Diffs come from `content` or, while the call runs, from `rawInput`. The
    -- signature has to cover both or a card would keep showing its first
    -- (empty) state until the block object was replaced.
  end
  local diff_len = -1
  if
    block.kind == "tool" and (block.tool_kind == "edit" or block.tool_kind == "write" or block.tool_kind == "patch")
  then
    diff_len = 0
    for _, item in ipairs(block.content or {}) do
      if type(item) == "table" and item.type == "diff" then
        diff_len = diff_len + len(item.oldText) + len(item.newText)
      end
    end
    local input = block.raw_input
    if type(input) == "table" then
      for _, key in ipairs({ "oldString", "oldText", "newString", "newText", "content", "patchText" }) do
        if type(input[key]) == "string" then
          diff_len = diff_len + #input[key]
        end
      end
    end
  end
  return {
    kind = block.kind,
    status = block.status,
    expanded = block.expanded,
    text_len = len(block.text),
    title_len = len(block.title),
    detail_len = len(block.detail),
    name_len = len(block.name),
    tool_kind = block.tool_kind,
    severity = block.severity,
    entries = type(block.entries) == "table" and #block.entries or 0,
    attachments = type(block.attachments) == "table" and #block.attachments or 0,
    locations = type(block.locations) == "table" and #block.locations or 0,
    child_title = type(block.child) == "table" and block.child.title or nil,
    agent_name = block.agent_name,
    model_name = block.model_name,
    raw_len = raw_len,
    command_len = command_len,
    diff_len = diff_len,
    -- Plan entries render both their text and their status, so a same-count
    -- update has to be detected.
    plan = type(block.entries) == "table" and vim.inspect(block.entries) or nil,
  }
end

---Whether two signatures describe the same render output.
---@param a table|nil
---@param b table
---@return boolean
local function signature_equal(a, b)
  if not a then
    return false
  end
  for k, v in pairs(b) do
    if a[k] ~= v then
      return false
    end
  end
  return true
end

---Build the render context shared by both paths.
---@param session AdeSessionState
---@param view table
---@return table
local function context(session, view)
  return {
    icons = view.icons,
    width = view.width,
    cwd = session.cwd,
    show_thoughts = view.show_thoughts,
    thoughts = view.thoughts,
    diff = view.diff,
    icon_overrides = view.config.ui.icon_overrides,
    show_speakers = type(session.agents_used) == "table" and #session.agents_used > 1,
    lazy_syntax = view.config.ui.render and view.config.ui.render.lazy_syntax,
    checkpoint = view.checkpoint,
  }
end

---Append one separator row set for a turn boundary.
local function append_separator(lines, meta, ctx, form, turn)
  for _, line in ipairs(blocks.render_separator(ctx, { form = form, turn = turn })) do
    lines[#lines + 1] = line.text or ""
    meta[#meta + 1] = { kind = "separator", segments = line.segments, bg = line.bg }
  end
end

---Work Summary configuration for this view.
---@param view table
---@return table
local function work_config(view)
  local ui = type(view.config) == "table" and view.config.ui or nil
  return type(ui) == "table" and type(ui.work_summary) == "table" and ui.work_summary or {}
end

---Work groups currently eligible for/rendering as summary rows.
---@param session AdeSessionState
---@param view table
---@return table[]
local function analyze_work(session, view)
  return work_summary.analyze(session.blocks or {}, {
    work_summary = work_config(view),
    expanded_work_groups = session.expanded_work_groups or {},
    show_thoughts = view.show_thoughts == true,
    status = session.status,
  })
end

---Header lines and expansion state for one WorkRun.
---@param group table
---@param session AdeSessionState
---@param ctx table
---@param view table
---@return AdeRenderedLine[] lines
---@return boolean expanded
local function work_header(group, session, ctx, view)
  local run_blocks = {}
  for index = group.start_idx, group.end_idx do
    run_blocks[#run_blocks + 1] = session.blocks[index]
  end
  local summary = work_summary.summarize(run_blocks)
  local expanded = group.expanded == true
  return work_summary.render_header(summary, ctx, expanded, work_config(view)), expanded
end

---@param group table
---@param expanded boolean
---@param line AdeRenderedLine
---@param first boolean
---@return table
local function work_meta(group, expanded, line, first)
  if first then
    return {
      kind = "work_summary",
      group_id = group.id,
      block_id = group.first_id,
      expanded = expanded,
      segments = line.segments,
      bg = line.bg,
    }
  end
  return { kind = "work_summary_spacer", group_id = group.id }
end

---Render the whole transcript.
---@param session AdeSessionState
---@param view table {icons, width, show_thoughts, thoughts, config, cache}
---@param opts {force: boolean|nil, first?: integer, last?: integer, checkpoint?: function}
---@return table layout
function M.full(session, view, opts)
  local ctx = context(session, view)
  ctx.checkpoint = opts.checkpoint
  local cache = opts.force and {} or view.cache or {}
  local lines, meta = {}, {}
  if session.trimmed then
    lines[1] = TRIMMED_HINT
    meta[1] = { kind = "notice", segments = { { s = 0, e = -1, group = "AdeMuted" } } }
  end

  local starts = {}
  local seen = {}
  local new_cache = {}
  local rendered_groups = {}
  local separator = view.config.ui.separator or {}
  local show_separator = separator.form ~= "off"
  -- A user block opens a turn, so counting them numbers the turns even for a
  -- replayed session, where no `begin_turn` ran for the replayed messages.
  local turn = 0

  local row_starts, turn_counts, render_order = {}, {}, {}
  local first, last = opts.first or 1, opts.last or #session.blocks
  local all_groups = analyze_work(session, view)
  local groups_by_start = {}
  for _, group in ipairs(all_groups) do
    groups_by_start[group.start_idx] = group
    -- A page boundary must never land inside a WorkRun: snap back to the run's
    -- first block so the summary line and its children stay together.
    if group.start_idx < first and first <= group.end_idx then
      first = group.start_idx
    end
  end
  for i = 1, first - 1 do
    if session.blocks[i].kind == "user" then
      turn = turn + 1
    end
  end
  if first > 1 then
    lines[#lines + 1] = require("ade.ui.icons").glyph("history_load") .. " Load earlier messages (<CR>)"
    meta[#meta + 1] = { kind = "page", page = -1, segments = { { s = 0, e = -1, group = "AdeLink" } } }
  end
  if view.page and view.page.continuation then
    lines[#lines + 1] = "（" .. view.page.continuation .. "）"
    meta[#lines + 1] = { kind = "notice", segments = { { s = 0, e = -1, group = "AdeMuted" } } }
  end

  local child_ctx = vim.tbl_extend("force", {}, ctx, {
    width = math.max(20, (ctx.width or 80) - work_summary.RAIL_WIDTH),
  })

  local function render_cached(block, render_ctx)
    render_ctx = render_ctx or ctx
    session_state.block_text(block)
    local sig = block_signature(block)
    local entry = cache[block.id]
    if
      not entry
      or entry.block ~= block
      or entry.width ~= render_ctx.width
      or (session.tracked and entry.revision ~= block._revision)
      or not signature_equal(entry.sig, sig)
    then
      local render_start = metrics.start(view)
      entry = {
        block = block,
        sig = sig,
        revision = block._revision,
        width = render_ctx.width,
        lines = blocks.render_block(block, render_ctx),
      }
      if render_start then
        metrics.record(view, "block_layout", render_start, metrics.describe(block))
      end
      -- A buffer line cannot contain a newline. Agent supplied text may, so
      -- fold it once here; cached lines are already clean.
      for _, line in ipairs(entry.lines) do
        local text = line.text
        if type(text) ~= "string" or text:find("[\r\n]") then
          line.text = (type(text) == "string" and text or tostring(text or "")):gsub("[\r\n]", " ")
        end
      end
    end
    new_cache[block.id] = entry
    return entry
  end

  local function append_lines(block, rendered_lines)
    starts[block.id] = #lines + 1
    for _, line in ipairs(rendered_lines) do
      lines[#lines + 1] = line.text or ""
      meta[#meta + 1] = {
        block_id = block.id,
        kind = block.kind,
        status = block.status,
        location = line.location,
        segments = line.segments,
        bg = line.bg,
        bg_col = line.bg_col,
        source = line.source,
        decorations = line.decorations,
      }
    end
  end

  local function append_entry(block, entry)
    append_lines(block, entry.lines)
  end

  local index = first
  while index <= last do
    local group = groups_by_start[index]
    if group and group.start_idx == index and group.end_idx <= last then
      local header_row = #lines + 1
      rendered_groups[#rendered_groups + 1] = {
        id = group.id,
        start_idx = group.start_idx,
        end_idx = group.end_idx,
      }
      for idx = group.start_idx, group.end_idx do
        local block = session.blocks[idx]
        row_starts[idx], turn_counts[idx], render_order[idx] = header_row, turn, block.id
      end
      starts[group.id] = header_row
      local header_lines, expanded = work_header(group, session, ctx, view)
      for line_index, line in ipairs(header_lines) do
        lines[#lines + 1] = line.text or ""
        meta[#meta + 1] = work_meta(group, expanded, line, line_index == 1)
      end
      if expanded then
        local child_entries = {}
        local last_visible = nil
        for idx = group.start_idx, group.end_idx do
          local block = session.blocks[idx]
          seen[block.id] = true
          local entry = render_cached(block, child_ctx)
          child_entries[idx] = entry
          if work_summary.visible_child_line_count(entry.lines) > 0 then
            last_visible = idx
          end
        end
        for idx = group.start_idx, group.end_idx do
          local block = session.blocks[idx]
          local row = #lines + 1
          if idx ~= group.start_idx then
            row_starts[idx] = row
          end
          local wrapped = work_summary.wrap_child_lines(child_entries[idx].lines, {
            is_last = idx == last_visible,
            width = child_ctx.width,
          })
          append_lines(block, wrapped)
          if opts.checkpoint and idx < last then
            opts.checkpoint()
          end
        end
        lines[#lines + 1] = ""
        meta[#meta + 1] = work_meta(group, expanded, { text = "" }, false)
      elseif opts.checkpoint and group.end_idx < last then
        opts.checkpoint()
      end
      index = group.end_idx + 1
    else
      local block = session.blocks[index]
      row_starts[index], turn_counts[index], render_order[index] = #lines + 1, turn, block.id
      seen[block.id] = true
      local entry = render_cached(block)
      -- The divider belongs to the transcript, not to any block: it is inserted
      -- between two turns rather than appended to one of them, so it never shows
      -- up as a block the cursor can land on. Hidden handoff-only user blocks
      -- render zero lines and do not open a new visible turn.
      if block.kind == "user" and #entry.lines > 0 then
        turn = turn + 1
        if show_separator and turn > 1 then
          append_separator(lines, meta, ctx, separator.form, turn)
        end
      end
      append_entry(block, entry)
      if opts.checkpoint and index < last then
        opts.checkpoint()
      end
      index = index + 1
    end
  end

  -- Drop cache entries for removed blocks.
  for id in pairs(cache) do
    if not seen[id] then
      new_cache[id] = nil
    end
  end

  if #lines == 0 then
    lines = { EMPTY_HINT }
    meta = { { kind = "empty" } }
  end
  view.work_groups = rendered_groups

  return {
    lines = lines,
    meta = meta,
    starts = starts,
    row_starts = row_starts,
    turn_counts = turn_counts,
    render_order = render_order,
    cache = new_cache,
    work_groups = rendered_groups,
    first = first,
    turns = turn,
    offset = 0,
  }
end

---Render only the suffix starting at `first_block`.
---
---Stable prefixes keep their strings, metadata tables and extmarks unchanged;
---the returned lines begin at `offset` (0-based rows before the suffix).
---@param session AdeSessionState
---@param view table
---@param first_block integer
---@return table layout
function M.dirty(session, view, first_block)
  local ctx = context(session, view)
  local all_groups = analyze_work(session, view)
  local previous_groups = type(view.work_groups) == "table" and view.work_groups or {}
  local groups_by_start = {}
  for _, group in ipairs(all_groups) do
    groups_by_start[group.start_idx] = group
  end
  -- Rewind across both current and previously rendered groups to a fixed point:
  -- a mutation can invalidate or split a run that was already collapsed (or
  -- expanded), and its earlier siblings must be re-rendered with it or they
  -- silently disappear / leave an orphaned header behind.
  local rewound = true
  while rewound do
    rewound = false
    for _, groups in ipairs({ all_groups, previous_groups }) do
      for _, group in ipairs(groups) do
        if
          type(group.start_idx) == "number"
          and type(group.end_idx) == "number"
          and group.start_idx < first_block
          and first_block <= group.end_idx + 1
        then
          first_block = group.start_idx
          rewound = true
        end
      end
    end
  end
  local offset = first_block == 1 and 0 or ((view.row_starts[first_block] or (#view.lines_cache + 1)) - 1)
  local lines, meta, present, present_groups = {}, {}, {}, {}
  local rendered_groups = {}
  local turn = first_block == 1 and 0 or (view.turn_counts[first_block] or view.render_turns or 0)
  if first_block == 1 and session.trimmed then
    lines[1] = TRIMMED_HINT
    meta[1] = { kind = "notice", segments = { { s = 0, e = -1, group = "AdeMuted" } } }
  end

  local separator = view.config.ui.separator or {}
  local removed = {}
  for i = first_block, #view.render_order do
    removed[#removed + 1] = view.render_order[i]
  end

  local child_ctx = vim.tbl_extend("force", {}, ctx, {
    width = math.max(20, (ctx.width or 80) - work_summary.RAIL_WIDTH),
  })

  local function render_dirty_block(block, render_ctx)
    render_ctx = render_ctx or ctx
    local entry = view.cache[block.id]
    if not entry or entry.block ~= block or entry.revision ~= block._revision or entry.width ~= render_ctx.width then
      local render_start = metrics.start(view)
      session_state.block_text(block)
      entry = {
        block = block,
        revision = block._revision,
        width = render_ctx.width,
        lines = blocks.render_block(block, render_ctx),
      }
      if render_start then
        metrics.record(view, "block_layout", render_start, metrics.describe(block))
      end
      view.cache[block.id] = entry
    end
    return entry
  end

  local function append_lines(block, rendered_lines)
    view.line_starts[block.id] = offset + #lines + 1
    for _, line in ipairs(rendered_lines) do
      lines[#lines + 1] = (line.text or ""):gsub("[\r\n]", " ")
      meta[#meta + 1] = {
        block_id = block.id,
        kind = block.kind,
        status = block.status,
        location = line.location,
        segments = line.segments,
        bg = line.bg,
        bg_col = line.bg_col,
        source = line.source,
        decorations = line.decorations,
      }
    end
  end

  local function append_entry(block, entry)
    append_lines(block, entry.lines)
  end

  local index = first_block
  while index <= #session.blocks do
    local group = groups_by_start[index]
    if group and group.start_idx == index then
      local header_row = offset + #lines + 1
      view.line_starts[group.id] = header_row
      present_groups[group.id] = true
      rendered_groups[#rendered_groups + 1] = {
        id = group.id,
        start_idx = group.start_idx,
        end_idx = group.end_idx,
      }
      for idx = group.start_idx, group.end_idx do
        local block = session.blocks[idx]
        view.row_starts[idx], view.turn_counts[idx], view.render_order[idx] = header_row, turn, block.id
      end
      local header_lines, expanded = work_header(group, session, ctx, view)
      for line_index, line in ipairs(header_lines) do
        lines[#lines + 1] = line.text or ""
        meta[#meta + 1] = work_meta(group, expanded, line, line_index == 1)
      end
      if expanded then
        local child_entries = {}
        local last_visible = nil
        for idx = group.start_idx, group.end_idx do
          local block = session.blocks[idx]
          present[block.id] = true
          local entry = render_dirty_block(block, child_ctx)
          child_entries[idx] = entry
          if work_summary.visible_child_line_count(entry.lines) > 0 then
            last_visible = idx
          end
        end
        for idx = group.start_idx, group.end_idx do
          local block = session.blocks[idx]
          local row = offset + #lines + 1
          if idx ~= group.start_idx then
            view.row_starts[idx] = row
          end
          local wrapped = work_summary.wrap_child_lines(child_entries[idx].lines, {
            is_last = idx == last_visible,
            width = child_ctx.width,
          })
          append_lines(block, wrapped)
        end
        lines[#lines + 1] = ""
        meta[#meta + 1] = work_meta(group, expanded, { text = "" }, false)
      end
      index = group.end_idx + 1
    else
      local block = session.blocks[index]
      present[block.id] = true
      view.row_starts[index], view.turn_counts[index], view.render_order[index] = offset + #lines + 1, turn, block.id
      local entry = render_dirty_block(block)
      if block.kind == "user" and #entry.lines > 0 then
        turn = turn + 1
        if separator.form ~= "off" and turn > 1 then
          append_separator(lines, meta, ctx, separator.form, turn)
        end
      end
      append_entry(block, entry)
      index = index + 1
    end
  end
  for _, id in ipairs(removed) do
    if not present[id] then
      view.cache[id], view.line_starts[id] = nil, nil
    end
    local group_id = "work:" .. tostring(id)
    if not present_groups[group_id] then
      view.line_starts[group_id] = nil
    end
  end
  local next_groups = {}
  for _, group in ipairs(previous_groups) do
    if type(group.start_idx) == "number" and group.start_idx < first_block then
      next_groups[#next_groups + 1] = group
    elseif type(group.id) == "string" and not present_groups[group.id] then
      view.line_starts[group.id] = nil
    end
  end
  for _, group in ipairs(rendered_groups) do
    next_groups[#next_groups + 1] = group
  end
  table.sort(next_groups, function(a, b)
    return (a.start_idx or 0) < (b.start_idx or 0)
  end)
  view.work_groups = next_groups
  for i = #view.render_order, #session.blocks + 1, -1 do
    view.render_order[i], view.row_starts[i], view.turn_counts[i] = nil, nil, nil
  end
  -- A zero-line thought-only session uses the normal empty hint path.
  if offset == 0 and #lines == 0 then
    lines, meta = { EMPTY_HINT }, { { kind = "empty" } }
  end

  return {
    lines = lines,
    meta = meta,
    offset = offset,
    work_groups = next_groups,
    turns = turn,
  }
end

M.signature = block_signature
M.signature_equal = signature_equal

return M
