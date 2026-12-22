-- Plan, notice, compaction and error blocks.
local text_layout = require("ade.ui.text")

local M = {}

local one_line = text_layout.one_line
local render_text = text_layout.render_text
local indent_lines = text_layout.indent_lines

function M.render_plan(block, ctx)
  local ic = ctx.icons
  local out = {
    { text = ic.plan .. " " .. "Plan", segments = { { s = 0, e = -1, group = "AdePlan" } } },
  }
  for _, entry in ipairs(block.entries or {}) do
    local mark, hl
    if entry.status == "completed" then
      mark, hl = ic.tool_ok, "AdePlanDone"
    elseif entry.status == "in_progress" then
      mark, hl = ic.tool_run, "AdePlan"
    else
      mark, hl = ic.tool_pending, "AdePlanPending"
    end
    local text = "  " .. mark .. " " .. one_line(entry.content or "")
    -- `priority` only gets a marker for "high". Every entry carries a priority
    -- in practice, so rendering all of them would add noise to each line
    -- without telling the reader which step the agent considers urgent.
    if entry.priority == "high" then
      text = text .. "  (high)"
    end
    out[#out + 1] = {
      text = text,
      segments = { { s = 2, e = 2 + #mark, group = hl } },
    }
  end
  out[#out + 1] = { text = "", segments = nil }
  return out
end

function M.render_notice(block, ctx)
  local hl = "AdeNotice"
  if block.severity == "warning" then
    hl = "AdeNoticeWarn"
  elseif block.severity == "error" then
    hl = "AdeNoticeError"
  end
  local text = string.format(
    "%s %s%s",
    ctx.icons.notice,
    block.title and (one_line(block.title) .. ": ") or "",
    one_line(block.text or "")
  )
  return { { text = text, segments = { { s = 0, e = -1, group = hl } } }, { text = "", segments = nil } }
end

function M.render_compaction(block, ctx)
  local label
  if block.status == "in_progress" then
    label = "Context compacted" .. " …"
  elseif block.status == "failed" then
    label = "Context compacted" .. " (" .. "failed" .. ")"
  elseif block.status == "cancelled" then
    label = "Context compacted" .. " (" .. "cancelled" .. ")"
  else
    label = "Context compacted"
  end
  local out = {
    { text = "── " .. label .. " ──", segments = { { s = 0, e = -1, group = "AdeSeparator" } } },
  }
  if block.expanded and block.text and block.text ~= "" then
    block._md_compaction = block._md_compaction or {}
    for _, line in ipairs(indent_lines(render_text(block.text, "AdeMuted", ctx.width, block._md_compaction), "  ")) do
      out[#out + 1] = line
    end
  end
  out[#out + 1] = { text = "", segments = nil }
  return out
end

---Rule shown where the speaking agent changes inside a shared thread.
---@param block AdeBlock
---@param ctx table
---@return AdeRenderedLine[]
function M.render_agent_switch(block, ctx)
  local info = type(block.switch_info) == "table" and block.switch_info or {}
  local to_agent = info.to_agent or block.agent_name or "?"
  local model = info.model
  if type(model) == "string" and model ~= "" then
    model = require("ade.ui.presenter").short_model_name(model)
  else
    model = nil
  end
  local text = "── ⇄ Switched to " .. one_line(to_agent)
  if model then
    text = text .. " (" .. one_line(model) .. ")"
  end
  local synced = tonumber(info.synced_turns)
  if synced and synced > 0 then
    text = text .. " · synced " .. tostring(synced) .. " turns"
  end
  text = text .. " ──"
  return {
    { text = text, segments = { { s = 0, e = -1, group = "AdeSeparator" } } },
    { text = "", segments = nil },
  }
end

---Collapsible handoff block (`<CR>` toggles details).
---@param block AdeBlock
---@param ctx table
---@return AdeRenderedLine[]
function M.render_handoff(block, ctx)
  local info = type(block.handoff_info) == "table" and block.handoff_info or {}
  local expanded = block.expanded == true
  local caret = expanded and "▾" or "▸"
  local from_turn = tonumber(info.from_turn) or 0
  local to_turn = tonumber(info.to_turn) or from_turn
  local bytes = tonumber(info.bytes) or 0
  local size
  if bytes >= 1024 * 1024 then
    size = string.format("%.1f MB", bytes / (1024 * 1024))
  elseif bytes >= 1024 then
    size = string.format("%.1f KB", bytes / 1024)
  else
    size = string.format("%d B", bytes)
  end
  local turns = tostring(from_turn) .. "–" .. tostring(to_turn)
  local label = string.format("%s ↳ context handoff: turns %s (%s)", caret, turns, size)
  local out = {
    { text = label, segments = { { s = 0, e = -1, group = "AdeMuted" } } },
  }
  if expanded then
    local function detail(text)
      out[#out + 1] = {
        text = "  " .. text,
        segments = { { s = 2, e = -1, group = "AdeMuted" } },
      }
    end
    detail(string.format("Synced turns: %s", turns))
    detail(string.format("Bytes: %s (%d)", size, bytes))
    detail("Truncated: " .. (info.truncated and "yes" or "no"))
    if type(info.mode) == "string" and info.mode ~= "" then
      detail("Mode: " .. one_line(info.mode))
    end
    if type(info.spill_path) == "string" and info.spill_path ~= "" then
      detail("Full transcript: " .. one_line(info.spill_path))
    end
  end
  out[#out + 1] = { text = "", segments = nil }
  return out
end

function M.render_error(block, ctx)
  block._md_error = block._md_error or {}
  local lines = render_text(block.text or "", "AdeToolError", ctx.width, block._md_error)
  local out = indent_lines(lines, "  ", ctx.icons.tool_fail .. " ")
  for _, line in ipairs(out) do
    line.segments = { { s = 0, e = -1, group = "AdeToolError" } }
    line.decorations = nil
  end
  out[#out + 1] = { text = "", segments = nil }
  return out
end

return M
