-- Icon set. Nerd Font glyphs by default, with an ASCII fallback.
--
-- Nerd Font is assumed unless `ui.icons = false`. Every glyph below lives in
-- the Nerd Fonts-patched range, so no extra plugin is required.
local M = {}

-- Structural Unicode glyphs used regardless of `ui.icons`, individually
-- replaceable through `ui.icon_overrides`.
local glyphs = {
  -- Shared semantic glyphs
  dot_active = "●",
  dot_idle = "○",
  arrow = "→",
  list_cursor = "❯",
  refresh = "↻",
  loading = "⟳",
  -- Agent manager & review glyphs
  agent_error = "✗",
  agent_installed = "✓",
  agent_unavailable = "–",
  agent_warning = "⚠",
  review_accepted = "✓",
  review_rejected = "✗",
  review_pending = "▎",
  review_original = "A",
  review_proposal = "B",
  -- Team dashboard glyphs
  team_waiting = "?",
  team_exited = "✕",
  team_paused = "⏸",
  team_mail = "✉",
  team_activity = "↳",
  team_leader = "★",
  team_worker = "◆",
  team_pending = "◇",
  team_collapse = "▾",
  team_hint_left = "‹",
  team_hint_right = "›",
  team_tree_project = "▸",
  team_tree_session = "·",
  -- Choice & form glyphs
  choice_checked = "☒",
  choice_unchecked = "☐",
  choice_text_checked = "[x]",
  choice_text_unchecked = "[ ]",
  -- Transcript glyphs
  turn_dot = "●",
  history_load = "↑",
}

-- Backward-compatible aliases so existing `ui.icon_overrides` configs using
-- pre-consolidation names continue to take effect.
local LEGACY_ALIASES = {
  active_mark = { "check_circle" },
  loading = { "agent_refreshing" },
  list_cursor = { "choice_cursor", "team_tree_current" },
  arrow = { "agent_update", "team_send", "review_result" },
  dot_active = { "agent_system", "team_working" },
  dot_idle = { "agent_missing", "team_idle" },
}

local CANONICAL_KEY = {}
for canonical, aliases in pairs(LEGACY_ALIASES) do
  for _, alias in ipairs(aliases) do
    CANONICAL_KEY[alias] = canonical
  end
end

local spinner = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local spinner_ascii = { "|", "/", "-", "\\" }

local function configured()
  local cfg = require("ade.config").current
  return cfg and cfg.ui.icon_overrides
end

local function lookup_override(overrides, key)
  if type(overrides) ~= "table" then
    return nil
  end
  if overrides[key] ~= nil then
    return overrides[key]
  end
  local aliases = LEGACY_ALIASES[key]
  if aliases then
    for _, alias in ipairs(aliases) do
      if overrides[alias] ~= nil then
        return overrides[alias]
      end
    end
  end
  local canonical = CANONICAL_KEY[key]
  if canonical and overrides[canonical] ~= nil then
    return overrides[canonical]
  end
  return nil
end

function M.override(overrides, key)
  overrides = overrides or configured()
  return lookup_override(overrides, key)
end

function M.glyph(key, fallback)
  local overrides = configured()
  local value = lookup_override(overrides, key)
  if value == false then
    return ""
  end
  local canonical = CANONICAL_KEY[key] or key
  return value or fallback or glyphs[canonical]
end

function M.frames(use_icons, overrides)
  local frames = M.override(overrides, "spinner_frames")
  if frames ~= nil then
    return frames
  end
  return use_icons == false and spinner_ascii or spinner
end

---Nerd Font glyphs (default).
---@return table<string, string>
function M.nerd()
  return {
    tool_ok = "󰄬", -- check
    tool_fail = "󰅖", -- close
    tool_run = "󰝱", -- loading
    tool_pending = "󰝦", -- circle-outline
    user = "󰀄", -- account
    assistant = "󰚩", -- robot
    chat_agent = "󰚩", -- robot
    chat_agent_claude = "", -- star
    chat_agent_opencode = "󰬖", -- console
    chat_agent_pi = "",
    chat_agent_antigravity = "󰫢",
    chat_agent_codex = "",
    thought = "󰟷", -- brain
    plan = "󰉹", -- format-list
    notice = "󰋼", -- information
    child = "󱍔", -- subdirectory
    more = "󰇘", -- dots-horizontal
    chevron_down = "󰅀", -- chevron-down
    chevron_right = "󰅂", -- chevron-right
    arrow_down = "󰁅", -- arrow-down
    warning = "󰀪", -- alert
    plus = "󰐕", -- plus
    history = "󰋚", -- history
    -- Toolbar: mode and status are shown as glyphs rather than words.
    mode_plan = "P",
    mode_build = "B",
    -- Claude's defaults are independent of the generic mode icons.
    mode_claude_default = "D",
    mode_claude_accept_edits = "E",
    mode_claude_plan = "P",
    mode_claude_auto = "A",
    mode_claude_bypass_permissions = "!",
    status_idle = "󰝦", -- circle-outline
    status_waiting = "󰀪", -- alert
    status_cancelling = "󰅖", -- close
    -- Popup & session browser states (overridable via `ui.icon_overrides`).
    active_mark = "󰄬", -- check
    delete_mark = "󰅖", -- close
    agent_installed = "✓",
    agent_error = "",
    agent_unavailable = "–", -- en dash
    refresh = "󰑐",
    loading = "", -- refresh/loading
  }
end

---Plain ASCII fallback for terminals without a patched font.
---@return table<string, string>
function M.ascii()
  return {
    tool_ok = "v",
    tool_fail = "x",
    tool_run = "o",
    tool_pending = ".",
    user = ">",
    assistant = "#",
    chat_agent = "@",
    chat_agent_claude = "C",
    chat_agent_opencode = "O",
    chat_agent_pi = "P",
    chat_agent_antigravity = "A",
    chat_agent_codex = "X",
    thought = "+",
    plan = "*",
    notice = "!",
    child = ">",
    more = "...",
    chevron_down = "v",
    chevron_right = ">",
    arrow_down = "v",
    warning = "W",
    plus = "+",
    history = "H",
    -- Toolbar fallbacks: short letters, since ASCII has no glyphs for these.
    mode_plan = "P",
    mode_build = "B",
    mode_claude_default = "D",
    mode_claude_accept_edits = "E",
    mode_claude_plan = "P",
    mode_claude_auto = "A",
    mode_claude_bypass_permissions = "!",
    status_idle = "o",
    status_waiting = "!",
    status_cancelling = "x",
    active_mark = "v",
    delete_mark = "x",
    agent_installed = "v",
    agent_error = "x",
    agent_unavailable = "-",
    refresh = "↻",
    loading = "~",
  }
end

-- The sets are immutable from the callers' point of view (they only read), so
-- build each one once. `get()` runs on every winbar redraw, where allocating a
-- fresh table each time is pure churn.
local nerd_set = nil
local ascii_set = nil
local resolved = setmetatable({}, { __mode = "k" })

---Resolve the active icon set.
---@param use_icons boolean|nil
---@return table<string, string>
function M.get(use_icons, overrides)
  local base
  if use_icons == false then
    ascii_set = ascii_set or M.ascii()
    base = ascii_set
  else
    nerd_set = nerd_set or M.nerd()
    base = nerd_set
  end
  overrides = overrides or configured()
  if not overrides or next(overrides) == nil then
    return base
  end
  local cache = resolved[overrides] or {}
  resolved[overrides] = cache
  if not cache[base] then
    local set = {}
    for key, default in pairs(base) do
      local value = lookup_override(overrides, key)
      set[key] = value == false and "" or (value or default)
    end
    cache[base] = set
  end
  return cache[base]
end

local profile_chat_agent_icons = {
  claude = "chat_agent_claude",
  opencode = "chat_agent_opencode",
  pi = "chat_agent_pi",
  antigravity = "chat_agent_antigravity",
  codex = "chat_agent_codex",
}

---Resolve a transcript icon by agent name, then profile, then global override.
function M.chat_agent_icon(icons, overrides, agent, profile)
  local agents = M.override(overrides, "chat_agents")
  local value = agents and agents[agent]
  if value == nil and agents then
    value = agents[profile]
  end
  if value ~= nil then
    return value == false and "" or value
  end
  if M.override(overrides, "chat_agent") ~= nil then
    return icons.chat_agent
  end
  local key = profile_chat_agent_icons[profile or agent]
  return key and icons[key] or icons.chat_agent
end

local profile_mode_icons = {
  claude = {
    default = "mode_claude_default",
    acceptEdits = "mode_claude_accept_edits",
    plan = "mode_claude_plan",
    auto = "mode_claude_auto",
    bypassPermissions = "mode_claude_bypass_permissions",
  },
  antigravity = {
    default = "mode_claude_default",
    ["accept-edits"] = "mode_claude_accept_edits",
    acceptEdits = "mode_claude_accept_edits",
    plan = "mode_claude_plan",
    auto = "mode_claude_auto",
  },
  codex = {
    default = "mode_claude_default",
    ["read-only"] = "mode_claude_plan",
    plan = "mode_claude_plan",
    auto = "mode_claude_auto",
    ["full-access"] = "mode_claude_bypass_permissions",
    full_access = "mode_claude_bypass_permissions",
  },
}

---The protocol value is case-sensitive; never use the display label as a custom key.
---Return nil if there is no icon, so callers can fall back to the mode name.
function M.mode_icon(label, id, icons, overrides, agent, profile)
  local modes = M.override(overrides, "modes")
  local by_agent = modes and modes[agent]
  local by_profile = modes and modes[profile]
  local value = by_agent and by_agent[id]
  if value == nil then
    value = by_profile and by_profile[id]
  end
  if value == nil then
    local defaults = profile_mode_icons[profile or agent]
    local function builtin(key)
      key = type(key) == "string" and key:lower() or nil
      return key == "plan" and "mode_plan" or key == "build" and "mode_build" or nil
    end
    local key = (defaults and defaults[id]) or builtin(id) or builtin(label)
    value = key and icons[key]
  end
  return type(value) == "string" and value ~= "" and value or nil
end

return M
