-- User, assistant and thought blocks.
local text_layout = require("ade.ui.text")
local decoration = require("ade.ui.decoration")
local context = require("ade.context")

local M = {}

local one_line = text_layout.one_line
local render_text = text_layout.render_text
local indent_lines = text_layout.indent_lines
local wrap_rendered_lines = text_layout.wrap_rendered_lines

-- Markdown body lines are indented by this many cells under the message header.
local BODY_INDENT = 2
local USER_BAR = "▎"
local USER_PREFIX = USER_BAR .. " "
local USER_PREFIX_LEN = #USER_PREFIX
local THOUGHT_RAIL = "│"
local THOUGHT_PREFIX = THOUGHT_RAIL .. " "
local THOUGHT_PREFIX_LEN = #THOUGHT_PREFIX

function M.render_user(block, ctx)
  local ic = ctx.icons
  -- A generated prompt is collapsed to its summary; the full text is shown
  -- when the block is expanded, so the instructions stay available without
  -- filling the transcript.
  local collapsed_summary = block.display_text ~= nil and not block.expanded
  local text, placed
  if collapsed_summary then
    text = block.display_text
    placed = {}
  else
    text, placed = context.display_text(block.text, block.attachments)
  end
  local stripped_handoff = false
  if not collapsed_summary and (not block.attachments or #block.attachments == 0) then
    text, stripped_handoff = context.strip_shared_handoff(text)
  end
  local chips = {}
  if block.attachments then
    for _, att in ipairs(block.attachments) do
      if not placed[att] then
        chips[#chips + 1] = "[" .. one_line(att.label or att.path or "?") .. "]"
      end
    end
  end
  -- A standalone replayed `<shared_conversation_handoff>` chunk with no user
  -- prompt text of its own should stay hidden from the transcript.
  if stripped_handoff and #chips == 0 and not text:find("%S") then
    return {}
  end
  local label = "You"
  local header = USER_PREFIX .. ic.user .. " " .. label
  local icon_start = USER_PREFIX_LEN
  local icon_end = icon_start + #ic.user
  local label_start = icon_end + 1
  local label_end = label_start + #label
  local segments = {
    { s = 0, e = #USER_BAR, group = "AdeUserBar" },
    { s = icon_start, e = icon_end, group = "AdeUserIcon" },
    { s = label_start, e = label_end, group = "AdeUserTitle" },
  }
  if #chips > 0 then
    local offset = #header
    for idx, chip in ipairs(chips) do
      local gap = idx == 1 and "  " or " "
      header = header .. gap .. chip
      local chip_start = offset + #gap
      local chip_end = chip_start + #chip
      segments[#segments + 1] = { s = chip_start, e = chip_end, group = "AdeUserChip" }
      offset = chip_end
    end
  end
  if collapsed_summary then
    local sep_start = #header + 2
    header = header .. "  " .. ic.chevron_right
    segments[#segments + 1] = { s = sep_start, e = -1, group = "AdeWorkSummaryChevron" }
  end
  local out = {
    { text = header, segments = segments, bg = "AdeUserBg" },
  }
  block._md_user = block._md_user or {}
  local body_width = math.max(20, (ctx.width or 80) - BODY_INDENT - 1)
  local body = wrap_rendered_lines(
    render_text(text, "AdeUserBody", body_width, block._md_user),
    body_width,
    { preserve_indent = true }
  )
  for _, line in ipairs(body) do
    local line_segs = { { s = 0, e = #USER_BAR, group = "AdeUserBar" } }
    for _, seg in ipairs(line.segments or {}) do
      line_segs[#line_segs + 1] = {
        s = (seg.s or 0) + USER_PREFIX_LEN,
        e = (seg.e ~= nil and seg.e >= 0) and (seg.e + USER_PREFIX_LEN) or seg.e,
        group = seg.group,
        conceal = seg.conceal,
      }
    end
    out[#out + 1] = {
      text = USER_PREFIX .. (line.text or ""),
      segments = line_segs,
      bg = line.bg or "AdeUserBg",
      bg_col = line.bg and USER_PREFIX_LEN or nil,
      source = line.source,
      decorations = decoration.shift(line.decorations, USER_PREFIX_LEN),
    }
  end
  out[#out + 1] = { text = "", segments = nil }
  return out
end

---A notice/message with a caller-supplied header. Used by the watch view for
---bus messages and the collapsed role card; the reducer never produces it.
---@param block AdeBlock
---@param ctx table
---@return AdeRenderedLine[]
function M.render_message(block, ctx)
  local ic = ctx.icons
  local expanded = block.expanded ~= false
  local caret = block.collapsible and (expanded and ic.chevron_down or ic.chevron_right) or ""
  local header = one_line(block.title or "message")
  if caret ~= "" then
    header = caret .. " " .. header
  end
  local out = {
    { text = header, segments = { { s = 0, e = -1, group = "AdeNotice" } } },
  }
  if block.collapsible and not expanded then
    out[#out + 1] = { text = "", segments = nil }
    return out
  end
  local text = block.text or ""
  if block.display_text ~= nil and not expanded then
    text = block.display_text
  end
  block._md_agent = block._md_agent or {}
  local body_width = math.max(20, ctx.width - BODY_INDENT - 1)
  local body = render_text(text, "AdeAssistant", body_width, block._md_agent)
  for _, line in ipairs(indent_lines(body, string.rep(" ", BODY_INDENT))) do
    out[#out + 1] = line
  end
  out[#out + 1] = { text = "", segments = nil }
  return out
end

function M.render_assistant(block, ctx)
  local ic = ctx.icons
  local prefix = block.child and (ic.child .. " ") or ""
  local speaker = (ctx.show_speakers or block.show_speaker == true) and block.agent_name or nil
  local header_text
  local header_segments = {}
  if speaker then
    local icons_mod = require("ade.ui.icons")
    local icon = icons_mod.chat_agent_icon(ic, ctx.icon_overrides, speaker, speaker)
    local model = type(block.model_name) == "string" and require("ade.ui.presenter").short_model_name(block.model_name)
      or nil
    local name = one_line(speaker)
    local icon_part = icon ~= "" and (icon .. " ") or ""
    header_text = prefix .. icon_part .. name
    if icon_part ~= "" then
      header_segments[#header_segments + 1] = { s = 0, e = #prefix + #icon, group = "AdeAssistantIcon" }
    elseif #prefix > 0 then
      header_segments[#header_segments + 1] = { s = 0, e = #prefix, group = "AdeAssistantIcon" }
    end
    local name_start = #prefix + #icon_part
    header_segments[#header_segments + 1] = { s = name_start, e = name_start + #name, group = "AdeAssistantTitle" }
    if model and model ~= "" then
      local meta_text = " (" .. one_line(model) .. ")"
      local meta_start = #header_text
      header_text = header_text .. meta_text
      header_segments[#header_segments + 1] = { s = meta_start, e = -1, group = "AdeWorkSummaryMuted" }
    end
  else
    local label = "Assistant"
    header_text = prefix .. ic.assistant .. " " .. label
    header_segments[#header_segments + 1] = { s = 0, e = #prefix + #ic.assistant, group = "AdeAssistantIcon" }
    header_segments[#header_segments + 1] = { s = #prefix + #ic.assistant + 1, e = -1, group = "AdeAssistantTitle" }
  end

  block._md_agent = block._md_agent or {}
  -- Every body row starts with two leading spaces so Neovim's `breakindent`
  -- keeps wrapped continuations aligned across all paragraphs (including the
  -- first), tables, quotes and code blocks.
  local body_width = math.max(20, (ctx.width or 80) - BODY_INDENT - 1)
  local body = render_text(block.text or "", "AdeAssistant", body_width, block._md_agent)

  local out = {
    { text = header_text, segments = header_segments },
  }
  for _, line in ipairs(indent_lines(body, string.rep(" ", BODY_INDENT))) do
    out[#out + 1] = line
  end
  out[#out + 1] = { text = "", segments = nil }
  return out
end

function M.render_thought(block, ctx)
  local ic = ctx.icons
  local thoughts = ctx.thoughts or {}
  local streaming = block.status == "streaming"
  -- A block that was never toggled follows the configured default; an explicit
  -- toggle always wins, so a user's choice is never overridden by a re-render.
  -- Live reasoning is visible while it streams even if completed thoughts stay
  -- collapsed.
  local expanded
  if block.expanded ~= nil then
    expanded = block.expanded == true
  elseif streaming and thoughts.expand_while_streaming ~= false then
    expanded = true
  else
    expanded = thoughts.default_expanded == true
  end
  local label = streaming and "Thinking" or "Thought"
  local caret = expanded and ic.chevron_down or ic.chevron_right
  local caret_group = expanded and "AdeWorkSummaryChevronExpanded" or "AdeWorkSummaryChevron"
  -- Only the icon and the label take `AdeThought`; the disclosure caret shares
  -- the Work Summary chevron scale so every collapsible row reads as one UI.
  local icon_start = #caret + 1
  local header = {
    text = caret .. " " .. ic.thought .. " " .. label,
    segments = {
      { s = 0, e = #caret, group = caret_group },
      { s = icon_start, e = -1, group = "AdeThought" },
    },
  }
  if not expanded then
    return { header, { text = "", segments = nil } }
  end

  block._md_thought = block._md_thought or {}
  -- Expanded reasoning renders as a lightweight italic stream along a quiet
  -- vertical rail (no solid card box), hard-wrapped to the window budget so
  -- soft-wrapping can never break the `│ ` rail.
  local body_width = math.max(20, (ctx.width or 80) - BODY_INDENT)
  local body = wrap_rendered_lines(
    render_text(block.text or "", "AdeThoughtBody", body_width, block._md_thought),
    body_width,
    { preserve_indent = true }
  )
  local out = { header }
  for _, line in ipairs(body) do
    local segments = { { s = 0, e = #THOUGHT_RAIL, group = "AdeWorkSummaryRail" } }
    for _, seg in ipairs(line.segments or {}) do
      segments[#segments + 1] = {
        s = (seg.s or 0) + THOUGHT_PREFIX_LEN,
        e = (seg.e ~= nil and seg.e >= 0) and (seg.e + THOUGHT_PREFIX_LEN) or seg.e,
        group = seg.group,
        conceal = seg.conceal,
      }
    end
    out[#out + 1] = {
      text = THOUGHT_PREFIX .. (line.text or ""),
      segments = segments,
      bg = line.bg,
      bg_col = line.bg and THOUGHT_PREFIX_LEN or nil,
      source = line.source,
      decorations = decoration.shift(line.decorations, THOUGHT_PREFIX_LEN),
    }
  end
  out[#out + 1] = { text = "", segments = nil }
  return out
end

M.BODY_INDENT = BODY_INDENT

return M
