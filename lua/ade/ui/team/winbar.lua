-- Winbar rendering for the unified team panes (`tree`, `members`, `board`, `files`).
--
-- Mirrors `ade.ui.toolbar.chat_title`:
--  * Opens with `%#AdeNormal#` and switches regions with `Toolbar.highlight`
--    (`%$Group$` on 0.12+, `%#Group#` on older Neovim) so layout managers cannot
--    repaint the bar with `WinBar`.
--  * Uses `%=` for left/right alignment and measures display width before
--    inserting highlight escapes, so narrow 32-column sidebars never overflow.

local Toolbar = require("ade.ui.toolbar")

local M = {}

local BASE = "%#AdeNormal#"

local function dw(s)
  return vim.api.nvim_strwidth(s)
end

---@param use_icons boolean|nil
---@return table<string, string>
local function glyphs(use_icons)
  if use_icons == false then
    return {
      board = "[B]",
      members = "[A]",
      files = "[F]",
      tree = "[T]",
      running = "*",
      waiting = "~",
      idle = "-",
      stale = "!",
      suspended = "~",
      scanning = "~",
      question = "?",
      approval = "!",
    }
  end
  return {
    board = "󰙨",
    members = "󰀉",
    files = "󰈙",
    tree = "󰙅",
    running = "●",
    waiting = "◐",
    idle = "○",
    stale = "!",
    suspended = "⏸",
    scanning = "⟳",
    question = "?",
    approval = "⚑",
  }
end

---@param state string|nil
---@return string
local function state_hl(state)
  if state == "running" or state == "active" then
    return "AdeToolbarRunning"
  elseif state == "waiting" or state == "suspended" or state == "paused" then
    return "AdeToolbarWaiting"
  elseif state == "stale" or state == "error" or state == "failed" then
    return "AdeToolbarCancelling"
  end
  return "AdeMuted"
end

---@param parts table[] list of `{ text, hl }`
---@return integer
local function parts_width(parts)
  local total = 0
  for _, part in ipairs(parts) do
    total = total + dw(part.text)
  end
  return total
end

---@param parts table[] list of `{ text, hl }`
---@return string
local function render_parts(parts)
  local out = {}
  for _, part in ipairs(parts) do
    if part.text ~= "" then
      local escaped = Toolbar.escape(part.text)
      if part.hl then
        out[#out + 1] = Toolbar.highlight(part.hl) .. escaped .. BASE
      else
        out[#out + 1] = escaped
      end
    end
  end
  return table.concat(out)
end

---@param text string
---@param hl string|nil
---@return table
local function seg(text, hl)
  return { text = text, hl = hl }
end

---@param g table<string, string>
---@param q integer
---@param a integer
---@return table[]
local function pending_parts(g, q, a)
  local out = {}
  if q > 0 then
    out[#out + 1] = seg(g.question .. tostring(q), "AdeToolbarWaiting")
  end
  if a > 0 then
    if #out > 0 then
      out[#out + 1] = seg(" ", nil)
    end
    out[#out + 1] = seg(g.approval .. tostring(a), "AdeToolbarCancelling")
  end
  return out
end

---@param dest table[]
---@param src table[]
local function extend(dest, src)
  for _, item in ipairs(src) do
    dest[#dest + 1] = item
  end
end

---@param g table<string, string>
---@param info table
---@param width integer
---@return table[] left, table[] right
local function board_parts(g, info, width)
  local left = { seg(g.board .. " Board", "AdeTitle") }
  if not info.team_id then
    return left, { seg("no team", "AdeMuted") }
  end

  local state = info.state or "idle"
  local dot = g[state] or g.idle
  local s_hl = state_hl(state)
  local q = tonumber(info.questions) or 0
  local a = tonumber(info.approvals) or 0

  -- Tiered layouts: wide (>=70), medium (45..69), narrow (<45).
  if width >= 70 then
    left[#left + 1] = seg("  " .. info.team_id, "AdeMuted")
    left[#left + 1] = seg(" · ", "AdeMuted")
    left[#left + 1] = seg(dot .. " " .. state, s_hl)

    local right = {}
    local flow = info.flow or "default"
    local flow_label = info.progress and info.progress ~= "" and (flow .. " · " .. info.progress) or flow
    right[#right + 1] = seg(flow_label, "AdeNormal")
    right[#right + 1] = seg("  " .. tostring(info.turns or 0) .. "/" .. tostring(info.max_turns or "?"), "AdeMuted")
    local badges = pending_parts(g, q, a)
    if #badges > 0 then
      right[#right + 1] = seg("  ", nil)
      extend(right, badges)
    end
    return left, right
  elseif width >= 45 then
    left[#left + 1] = seg("  " .. info.team_id, "AdeMuted")
    left[#left + 1] = seg(" · ", "AdeMuted")
    left[#left + 1] = seg(dot .. " " .. state, s_hl)

    local right = {}
    local flow = info.flow or "default"
    local flow_label = info.progress and info.progress ~= "" and (flow .. " · " .. info.progress) or flow
    right[#right + 1] = seg(flow_label, "AdeNormal")
    local badges = pending_parts(g, q, a)
    if #badges > 0 then
      right[#right + 1] = seg("  ", nil)
      extend(right, badges)
    end
    return left, right
  end

  left[#left + 1] = seg(" · ", "AdeMuted")
  left[#left + 1] = seg(dot .. " " .. state, s_hl)
  return left, pending_parts(g, q, a)
end

---@param g table<string, string>
---@param info table
---@param width integer
---@return table[] left, table[] right
local function members_parts(g, info, width)
  local left = { seg(g.members .. " Agents", "AdeTitle") }
  if not info.team_id then
    return left, { seg("no team", "AdeMuted") }
  end

  local state = info.state or "idle"
  local dot = g[state] or g.idle
  local s_hl = state_hl(state)
  local count = string.format("%d/%d", tonumber(info.workers) or 0, tonumber(info.max_workers) or 3)
  local q = tonumber(info.questions) or 0
  local a = tonumber(info.approvals) or 0
  local badges = pending_parts(g, q, a)

  if width >= 55 then
    left[#left + 1] = seg("  " .. info.team_id, "AdeMuted")
    left[#left + 1] = seg(" · ", "AdeMuted")
    left[#left + 1] = seg(dot .. " " .. state, s_hl)

    local right = { seg("workers " .. count, "AdeNormal") }
    if #badges > 0 then
      right[#right + 1] = seg("  ", nil)
      extend(right, badges)
    end
    return left, right
  end

  left[#left + 1] = seg(" · ", "AdeMuted")
  left[#left + 1] = seg(dot, s_hl)
  left[#left + 1] = seg(" " .. count, "AdeNormal")
  return left, badges
end

---@param g table<string, string>
---@param info table
---@param width integer
---@return table[] left, table[] right
local function files_parts(g, info, width)
  local left = { seg(g.files .. " Files", "AdeTitle") }
  if not info.team_id then
    return left, { seg("no team", "AdeMuted") }
  end

  local changed = tonumber(info.changed) or 0
  local worktrees = tonumber(info.worktrees) or 0
  local scanning = info.scanning == true
  local status_seg = changed > 0
      and seg(tostring(changed) .. " changed", "AdeDiffModify")
    or seg("clean", "AdeMuted")

  if width >= 55 then
    left[#left + 1] = seg("  " .. info.team_id, "AdeMuted")
    left[#left + 1] = seg(" · ", "AdeMuted")
    left[#left + 1] = status_seg

    local right = {}
    if scanning then
      right[#right + 1] = seg(g.scanning .. " scanning", "AdeToolbarRunning")
    elseif worktrees > 0 then
      right[#right + 1] = seg(tostring(worktrees) .. (worktrees == 1 and " worktree" or " worktrees"), "AdeMuted")
    end
    return left, right
  end

  left[#left + 1] = seg(" · ", "AdeMuted")
  left[#left + 1] = status_seg

  local right = {}
  if scanning then
    right[#right + 1] = seg(g.scanning .. " scan", "AdeToolbarRunning")
  elseif worktrees > 0 then
    right[#right + 1] = seg(tostring(worktrees) .. " wt", "AdeMuted")
  end
  return left, right
end

---@param g table<string, string>
---@param info table
---@param width integer
---@return table[] left, table[] right
local function tree_parts(g, info, width)
  local left = { seg(g.tree .. " Teams", "AdeTitle") }
  local active = tonumber(info.active_teams) or 0
  local running = tonumber(info.running_teams) or 0
  local q = tonumber(info.questions) or 0
  local a = tonumber(info.approvals) or 0
  local active_hl = running > 0 and "AdeToolbarRunning" or "AdeMuted"

  if width >= 55 and info.project and info.project ~= "" then
    left[#left + 1] = seg("  " .. info.project, "AdeNormal")
    left[#left + 1] = seg(" · ", "AdeMuted")
    left[#left + 1] = seg(tostring(active) .. " active", active_hl)
  else
    left[#left + 1] = seg("  " .. tostring(active) .. " active", active_hl)
  end

  return left, pending_parts(g, q, a)
end

---@param parts table[]
---@param budget integer
---@return table[]
local function truncate_parts(parts, budget)
  if budget <= 0 then
    return {}
  end
  local out = {}
  local used = 0
  for _, part in ipairs(parts) do
    local w = dw(part.text)
    if used + w <= budget then
      out[#out + 1] = part
      used = used + w
    else
      local rem = budget - used
      if rem > 1 then
        out[#out + 1] = seg(Toolbar.truncate(part.text, rem), part.hl)
      end
      break
    end
  end
  return out
end

---Render a team pane winbar within `width` display cells.
---@param pane "board"|"members"|"files"|"tree"
---@param info table
---@param width integer
---@return string
function M.render(pane, info, width)
  info = info or {}
  width = math.max(0, tonumber(width) or 0)
  if width <= 2 then
    return BASE .. string.rep(" ", width)
  end
  local inner = width - 2
  local g = glyphs(info.icons)

  local left, right
  if pane == "board" then
    left, right = board_parts(g, info, width)
  elseif pane == "members" then
    left, right = members_parts(g, info, width)
  elseif pane == "files" then
    left, right = files_parts(g, info, width)
  else
    left, right = tree_parts(g, info, width)
  end

  local lw = parts_width(left)
  local rw = parts_width(right)
  -- Keep at least 1 cell gap between left and right when both are non-empty.
  if rw > 0 and lw + rw + 1 > inner then
    -- First try trimming right to fit after left, or drop right if left needs it.
    local right_budget = inner - lw - 1
    if right_budget >= 2 then
      right = truncate_parts(right, right_budget)
      rw = parts_width(right)
    else
      right = {}
      rw = 0
    end
  end
  if lw > inner then
    left = truncate_parts(left, inner)
  end

  local left_str = render_parts(left)
  local right_str = render_parts(right)
  if right_str == "" then
    return BASE .. " " .. left_str .. "%=" .. " "
  end
  return BASE .. " " .. left_str .. "%=" .. right_str .. " "
end

return M
