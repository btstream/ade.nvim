-- Pure grouping and phrasing for collapsible Work Summary rows.
--
-- No buffers, windows or session mutation live here: transcript layout calls
-- `analyze`, `summarize` and `render_header` for both full and incremental
-- renders, and the resulting rows and metadata stay byte-identical between them.
local decoration = require("ade.ui.decoration")
local text_layout = require("ade.ui.text")

local M = {}

local MUTED = "AdeWorkSummaryMuted"
local COUNT = "AdeWorkSummaryCount"
local SEP = "AdeWorkSummarySep"
local CHEVRON = "AdeWorkSummaryChevron"
local CHEVRON_EXPANDED = "AdeWorkSummaryChevronExpanded"
local RAIL = "AdeWorkSummaryRail"
local FAILED = "AdeWorkSummaryError"
local SEPARATOR = " · "
local RAIL_GLYPH = "│"
local RAIL_PREFIX = RAIL_GLYPH .. " "

M.RAIL_WIDTH = 2

local OLD_TEXT_KEYS = { "oldString", "old_string", "oldText", "old_text", "before" }
local NEW_TEXT_KEYS = { "newString", "new_string", "newText", "new_text", "content", "after" }
local PATCH_KEYS = { "patchText", "patch" }
local PATH_KEYS = { "path", "filePath", "file_path" }

---@param value table|nil
---@return table
local function summary_config(value)
  if type(value) ~= "table" then
    return {}
  end
  if type(value.work_summary) == "table" then
    return value.work_summary
  end
  if type(value.ui) == "table" and type(value.ui.work_summary) == "table" then
    return value.ui.work_summary
  end
  return value
end

---@param block table|nil
---@param cfg table|nil
---@return boolean
function M.is_work_block(block, cfg)
  if type(block) ~= "table" then
    return false
  end
  local resolved = summary_config(cfg)
  local kind = block.kind
  if kind == "thought" then
    return resolved.include_thoughts ~= false
  elseif kind == "tool" then
    return true
  elseif kind == "plan" then
    return resolved.include_plan == true
  end
  return false
end

---@param first_block table
---@return string
function M.group_id(first_block)
  return "work:" .. tostring(first_block and first_block.id or "")
end

---@param input table|nil
---@param keys string[]
---@return boolean
local function has_key(input, keys)
  if type(input) ~= "table" then
    return false
  end
  for _, key in ipairs(keys) do
    if input[key] ~= nil then
      return true
    end
  end
  return false
end

---Same write detection as `ade.ui.blocks.tool`: an `edit` replaces the whole
---file when it has new content but no old content/patch.
---@param block table
---@return boolean
local function is_write(block)
  local kind = block.tool_kind
  if kind == "write" then
    return true
  end
  if kind ~= "edit" then
    return false
  end
  local input = block.raw_input
  if has_key(input, PATCH_KEYS) or has_key(input, OLD_TEXT_KEYS) then
    return false
  end
  if has_key(input, NEW_TEXT_KEYS) then
    return true
  end
  local title = type(block.title) == "string" and block.title:lower() or ""
  return title == "write" or title == "create" or title == "write file" or title == "create file"
end

---@param block table
---@return string[]
local function block_paths(block)
  local paths, seen = {}, {}
  local function add(path)
    if type(path) == "string" and path ~= "" and not seen[path] then
      seen[path] = true
      paths[#paths + 1] = path
    end
  end
  if type(block.locations) == "table" then
    for _, location in ipairs(block.locations) do
      if type(location) == "table" then
        add(location.path)
      elseif type(location) == "string" then
        add(location)
      end
    end
  end
  local input = block.raw_input
  if type(input) == "table" then
    for _, key in ipairs(PATH_KEYS) do
      add(input[key])
    end
  end
  return paths
end

---@param bucket {paths: table<string, boolean>, missing: integer}
---@param block table
local function count_file_call(bucket, block)
  local paths = block_paths(block)
  if #paths == 0 then
    bucket.missing = bucket.missing + 1
    return
  end
  for _, path in ipairs(paths) do
    bucket.paths[path] = true
  end
end

---@param bucket {paths: table<string, boolean>, missing: integer}
---@return integer
local function bucket_count(bucket)
  local count = bucket.missing
  for _ in pairs(bucket.paths) do
    count = count + 1
  end
  return count
end

---@param count integer
---@param singular string
---@param plural string
---@return string
local function counted(count, singular, plural)
  return tostring(count) .. " " .. (count == 1 and singular or plural)
end

---@param count integer
---@return string
local function file_count(count)
  return counted(count, "file", "files")
end

---@param count integer
---@return string
local function command_count(count)
  return counted(count, "command", "commands")
end

---@param count integer
---@return string
local function page_count(count)
  return counted(count, "page", "pages")
end

---@param count integer
---@return string
local function tool_count(count)
  return counted(count, "tool", "tools")
end

---@param count integer
---@return string
local function search_count(count)
  return counted(count, "search", "searches")
end

---@param count integer
---@return string
local function step_count(count)
  return counted(count, "step", "steps")
end

---@param count integer
---@return string
local function time_count(count)
  return counted(count, "time", "times")
end

---@param segments table[]
---@return string
local function plain_text(segments)
  local parts = {}
  for _, segment in ipairs(segments) do
    parts[#parts + 1] = segment.text or ""
  end
  return table.concat(parts)
end

---Build the aggregate summary for one WorkRun.
---@param run_blocks table[]
---@return {text: string, plain: string, segments: {text: string, group: string}[]}
function M.summarize(run_blocks)
  local buckets = {
    edit = { paths = {}, missing = 0 },
    write = { paths = {}, missing = 0 },
    read = { paths = {}, missing = 0 },
    delete = { paths = {}, missing = 0 },
    move = { paths = {}, missing = 0 },
  }
  local counts = { execute = 0, search = 0, fetch = 0, used = 0, plan = 0, thoughts = 0, failed = 0 }
  local tool_calls = 0
  for _, block in ipairs(run_blocks or {}) do
    local kind = block.kind
    if kind == "thought" or (kind == "tool" and block.tool_kind == "think") then
      counts.thoughts = counts.thoughts + 1
      if kind == "tool" and block.status == "failed" then
        counts.failed = counts.failed + 1
      end
    elseif kind == "plan" then
      counts.plan = counts.plan + 1
    elseif kind == "tool" then
      tool_calls = tool_calls + 1
      if block.status == "failed" then
        counts.failed = counts.failed + 1
      end
      local tool_kind = block.tool_kind
      if tool_kind == "edit" or tool_kind == "write" or tool_kind == "patch" then
        local bucket = (tool_kind == "write" or is_write(block)) and buckets.write or buckets.edit
        count_file_call(bucket, block)
      elseif tool_kind == "execute" then
        counts.execute = counts.execute + 1
      elseif tool_kind == "read" then
        count_file_call(buckets.read, block)
      elseif tool_kind == "search" then
        counts.search = counts.search + 1
      elseif tool_kind == "delete" then
        count_file_call(buckets.delete, block)
      elseif tool_kind == "move" then
        count_file_call(buckets.move, block)
      elseif tool_kind == "fetch" then
        counts.fetch = counts.fetch + 1
      else
        counts.used = counts.used + 1
      end
    end
  end

  local components = {}
  local function component(segments)
    components[#components + 1] = { segments = segments, text = plain_text(segments) }
  end
  local function simple(verb, value, group)
    component({
      { text = verb, group = MUTED },
      { text = value, group = group or COUNT },
    })
  end
  local edit_count = bucket_count(buckets.edit)
  if edit_count > 0 then
    simple("Edited ", file_count(edit_count))
  end
  local write_count = bucket_count(buckets.write)
  if write_count > 0 then
    simple("Wrote ", file_count(write_count))
  end
  if counts.execute > 0 then
    simple("Ran ", command_count(counts.execute))
  end
  local read_count = bucket_count(buckets.read)
  if read_count > 0 and counts.search > 0 then
    component({
      { text = "Read ", group = MUTED },
      { text = file_count(read_count), group = COUNT },
      { text = ", ", group = SEP },
      { text = search_count(counts.search), group = COUNT },
    })
  elseif read_count > 0 then
    simple("Read ", file_count(read_count))
  elseif counts.search > 0 then
    simple("Searched ", time_count(counts.search))
  end
  if counts.fetch > 0 then
    simple("Fetched ", page_count(counts.fetch))
  end
  local delete_count = bucket_count(buckets.delete)
  if delete_count > 0 then
    simple("Deleted ", file_count(delete_count))
  end
  local move_count = bucket_count(buckets.move)
  if move_count > 0 then
    simple("Moved ", file_count(move_count))
  end
  if counts.used > 0 then
    simple("Used ", tool_count(counts.used))
  end
  if counts.plan > 0 then
    component({
      { text = "Updated ", group = MUTED },
      { text = "plan", group = COUNT },
    })
  end
  if tool_calls == 0 and counts.thoughts > 0 then
    if counts.thoughts == 1 then
      component({ { text = "Thought", group = MUTED } })
    else
      component({
        { text = "Thought", group = MUTED },
        { text = SEPARATOR, group = SEP },
        { text = step_count(counts.thoughts), group = COUNT },
      })
    end
  end
  if counts.failed > 0 then
    component({ { text = "(" .. tostring(counts.failed) .. " failed)", group = FAILED } })
  end

  local segments = {}
  for index, item in ipairs(components) do
    if index > 1 then
      segments[#segments + 1] = { text = SEPARATOR, group = SEP }
    end
    for _, segment in ipairs(item.segments) do
      segments[#segments + 1] = { text = segment.text, group = segment.group }
    end
  end
  local text = plain_text(segments)
  return { text = text, plain = text, segments = segments }
end

---@param text string
---@param max integer
---@return string
local function truncate_width(text, max)
  if max <= 0 then
    return ""
  end
  if vim.api.nvim_strwidth(text) <= max then
    return text
  end
  local out, width, index = {}, 0, 1
  while index <= #text do
    local byte = text:byte(index)
    local length = 1
    if byte and byte >= 0xF0 then
      length = 4
    elseif byte and byte >= 0xE0 then
      length = 3
    elseif byte and byte >= 0xC0 then
      length = 2
    end
    local char = text:sub(index, index + length - 1)
    local char_width = vim.api.nvim_strwidth(char)
    if width + char_width > max then
      break
    end
    out[#out + 1] = char
    width = width + char_width
    index = index + length
  end
  return table.concat(out)
end

---Render the summary line (and its trailing spacer when collapsed).
---@param summary {segments: {text: string, group: string}[], text: string}
---@param ctx {width?: integer, icons?: table}
---@param expanded boolean
---@param cfg table|nil
---@return AdeRenderedLine[]
function M.render_header(summary, ctx, expanded, cfg)
  ctx = type(ctx) == "table" and ctx or {}
  local resolved = summary_config(cfg)
  local ic = type(ctx.icons) == "table" and ctx.icons or {}
  local max_width = math.max(1, tonumber(ctx.width) or 80)
  local chevron = nil
  if expanded then
    chevron = ic.chevron_down or "▾"
  elseif resolved.show_chevron ~= false then
    chevron = ic.chevron_right or "▸"
  end
  local parts, segments, used, byte_offset = {}, {}, 0, 0
  local function push(text, group)
    if type(text) ~= "string" or text == "" then
      return
    end
    text = text:gsub("[\r\n]", " ")
    local remaining = max_width - used
    if remaining <= 0 then
      return
    end
    local width = vim.api.nvim_strwidth(text)
    if width > remaining then
      text = truncate_width(text, remaining)
      if text == "" then
        return
      end
      width = vim.api.nvim_strwidth(text)
    end
    local start = byte_offset
    parts[#parts + 1] = text
    byte_offset = byte_offset + #text
    used = used + width
    if group then
      segments[#segments + 1] = { s = start, e = byte_offset, group = group }
    end
  end
  if chevron and chevron ~= "" then
    push(chevron, expanded and CHEVRON_EXPANDED or CHEVRON)
    push(" ")
  end
  for _, segment in ipairs(type(summary) == "table" and summary.segments or {}) do
    push(segment.text, segment.group)
  end
  local header = {
    text = table.concat(parts),
    segments = #segments > 0 and segments or nil,
  }
  if expanded then
    return { header }
  end
  return { header, { text = "", segments = nil } }
end

---Whether a rendered line is a blank inter-block spacer.
---@param line table|nil
---@return boolean
local function is_blank_spacer(line)
  if type(line) ~= "table" then
    return true
  end
  if line.bg ~= nil then
    return false
  end
  if type(line.text) == "string" and line.text ~= "" then
    return false
  end
  return line.segments == nil or #line.segments == 0
end

---Count non-spacer visible lines for a rendered child block.
---@param lines AdeRenderedLine[]|nil
---@return integer
function M.visible_child_line_count(lines)
  local count = type(lines) == "table" and #lines or 0
  while count > 0 and is_blank_spacer(lines[count]) do
    count = count - 1
  end
  return count
end

---Wrap one expanded WorkRun child block under the vertical timeline rail.
---
---Drops trailing inter-block blank spacers so collapsed children stack
---compactly, hard-wraps prose lines to `opts.width` so Neovim soft-wrapping
---never breaks the `"│ "` rail or bleeds `AdeCardBg` into col 0, shifts
---segments and lazy syntax decorations past `"│ "`, and insets card/diff
---backgrounds (`bg_col`) so the rail gutter stays clean.
---@param lines AdeRenderedLine[]|nil
---@param opts { is_last?: boolean, width?: integer }|nil
---@return AdeRenderedLine[]
function M.wrap_child_lines(lines, opts)
  opts = type(opts) == "table" and opts or {}
  local count = M.visible_child_line_count(lines)
  if count == 0 then
    return {}
  end
  local max_width = tonumber(opts.width)
  local shift = #RAIL_PREFIX
  local rail_end = #RAIL_GLYPH
  local has_card = false
  local out = {}
  for index = 1, count do
    local source_line = lines[index]
    local pieces = (max_width and max_width >= 8)
        and text_layout.wrap_rendered_line(source_line, max_width, { preserve_indent = true })
      or { source_line }
    for _, line in ipairs(pieces) do
      if line.bg ~= nil then
        has_card = true
      end
      local segments = { { s = 0, e = rail_end, group = RAIL } }
      for _, seg in ipairs(line.segments or {}) do
        segments[#segments + 1] = {
          s = (seg.s or 0) + shift,
          e = (seg.e ~= nil and seg.e >= 0) and (seg.e + shift) or seg.e,
          group = seg.group,
          conceal = seg.conceal,
        }
      end
      out[#out + 1] = {
        text = RAIL_PREFIX .. (line.text or ""),
        segments = segments,
        bg = line.bg,
        bg_col = line.bg and shift or nil,
        location = line.location,
        source = line.source,
        decorations = decoration.shift(line.decorations, shift),
      }
    end
  end
  if has_card and not opts.is_last then
    out[#out + 1] = {
      text = RAIL_GLYPH,
      segments = { { s = 0, e = rail_end, group = RAIL } },
    }
  end
  return out
end

---Identify collapsible/expandable WorkRuns in `blocks`.
---
---`opts` accepts either the `ui.work_summary` config directly or a table with
---`work_summary` / `cfg`, plus `expanded_work_groups`, `show_thoughts`,
---`status` (or `session_status`) and `turn_finished`.
---@param blocks table[]
---@param opts table|nil
---@return table[]
function M.analyze(blocks, opts)
  opts = type(opts) == "table" and opts or {}
  local cfg = summary_config(opts.work_summary or opts.cfg or opts)
  if cfg.enabled == false then
    return {}
  end
  local trigger = cfg.trigger or opts.trigger or "on_reply"
  if trigger ~= "on_reply" and trigger ~= "on_turn_end" then
    trigger = "on_reply"
  end
  local include_plan = cfg.include_plan == true or opts.include_plan == true
  local include_thoughts = cfg.include_thoughts ~= false and opts.include_thoughts ~= false
  local expanded_groups = opts.expanded_work_groups
    or (type(opts.session) == "table" and opts.session.expanded_work_groups)
    or {}
  local root = type(opts.cfg) == "table" and opts.cfg or (type(opts.ui) == "table" and opts or nil)
  local root_show_thoughts = root
    and (root.show_thoughts == true or (type(root.ui) == "table" and root.ui.show_thoughts == true))
  local show_thoughts = opts.show_thoughts == true or cfg.show_thoughts == true or root_show_thoughts == true
  local status = opts.status or opts.session_status or (type(opts.session) == "table" and opts.session.status) or nil
  local finished = opts.turn_finished == true or status == nil or status == "idle"
  local work_cfg = { include_plan = include_plan, include_thoughts = include_thoughts }
  local groups = {}
  local i = 1
  local total = #(blocks or {})
  local last_user_idx = nil
  if trigger == "on_turn_end" then
    for index = total, 1, -1 do
      local item = blocks[index]
      if type(item) == "table" and item.kind == "user" then
        last_user_idx = index
        break
      end
    end
  end
  while i <= total do
    local block = blocks[i]
    if M.is_work_block(block, work_cfg) then
      local j = i
      while j + 1 <= total and M.is_work_block(blocks[j + 1], work_cfg) do
        j = j + 1
      end
      local next_block = blocks[j + 1]
      local next_kind = type(next_block) == "table" and next_block.kind or nil
      local eligible
      if trigger == "on_reply" then
        eligible = next_kind == "agent"
      else
        if next_kind == "agent" then
          -- A later user block proves this agent reply belonged to an earlier
          -- finished turn, even while a newer turn is running.
          eligible = finished or (last_user_idx ~= nil and last_user_idx > j)
        elseif next_kind == "user" or j == total then
          eligible = next_kind == "user" or finished
        else
          eligible = false
        end
      end
      local safe = true
      local has_thought = false
      for index = i, j do
        local item = blocks[index]
        if item.awaiting == "approval" or item.awaiting == "answer" then
          safe = false
          break
        end
        local item_status = item.status
        if item_status == "in_progress" or item_status == "pending" or item_status == "streaming" then
          safe = false
          break
        end
        if item.kind == "thought" or item.tool_kind == "think" then
          has_thought = true
        end
      end
      -- A lone thought already collapses to a single disclosure row on its own;
      -- wrapping it in an outer Work Summary would create a duplicate "Thought"
      -- header and force two `<CR>` presses to read the reasoning.
      local lone_thought = i == j and blocks[i].kind == "thought"
      if eligible and safe and not lone_thought then
        local first = blocks[i]
        local id = M.group_id(first)
        local expanded = expanded_groups[id] == true
        if show_thoughts and has_thought then
          expanded = true
        end
        groups[#groups + 1] = {
          id = id,
          group_id = id,
          first_id = first.id,
          start_idx = i,
          end_idx = j,
          expanded = expanded,
          collapsed = not expanded,
        }
      end
      i = j + 1
    else
      i = i + 1
    end
  end
  return groups
end

return M
