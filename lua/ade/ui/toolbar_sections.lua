-- Compose plain display cells first; emit statusline markup only after fitting.
--
-- Responsive 3-tier sizing adapts component formatting before falling back to
-- priority-based truncation/dropping:
--   * wide   (>= 90 cols): full mode word, full model, expanded chips, `Ctx 38% (76k/200k)`, cost
--   * medium (64..89 cols): full mode word, compact `[+N files]` chips, `Ctx 38%`, cost
--   * narrow (< 64 cols):  compact mode glyph, short thinking (`H`/`M`/`L`), `38%`, hides cost
local M = {}
local dw = vim.api.nvim_strwidth

local THINKING_SHORT = {
  xhigh = "XH",
  extra = "XH",
  high = "H",
  medium = "M",
  low = "L",
  minimal = "Min",
  off = "Off",
  none = "Off",
  default = "Def",
}

---@param width integer|nil
---@return "wide"|"medium"|"narrow"
local function width_tier(width)
  local w = tonumber(width) or 80
  if w >= 90 then
    return "wide"
  elseif w >= 64 then
    return "medium"
  end
  return "narrow"
end

---@param label string|nil
---@param tier "wide"|"medium"|"narrow"
---@return string|nil
local function format_thinking(label, tier)
  if type(label) ~= "string" or label == "" then
    return nil
  end
  if tier ~= "narrow" then
    return label
  end
  return THINKING_SHORT[label:lower()] or label:sub(1, 3)
end

local components = {
  mode = function(t, info, ic, mode_highlights, tier)
    if info.mode and info.mode ~= "" then
      return t.mode_text(info.mode, ic, info.mode_key, info.icon_overrides, info.agent, info.profile, tier),
        t.mode_hl(info.mode, info.mode_key, info.mode_plan, mode_highlights, info.agent, info.profile),
        "AdePickMode"
    end
    local icon = require("ade.ui.icons").chat_agent_icon(ic, info.icon_overrides, info.agent, info.profile)
    if icon ~= "" then
      return icon, "AdeToolbarModeDefault", nil
    end
  end,
  model = function(_, info)
    return info.model, "AdeToolbarAccent", "AdePickModel"
  end,
  thinking = function(_, info, _, _, tier)
    return format_thinking(info.thinking, tier), "AdeToolbarMuted", "AdePickThinking"
  end,
  handoff = function(_, info)
    local handoff = info.handoff
    if type(handoff) ~= "table" then
      return nil
    end
    local turns = tonumber(handoff.turn_count)
    if not turns then
      local from = tonumber(handoff.from_turn)
      local to = tonumber(handoff.to_turn)
      turns = from and to and math.max(0, to - from + 1) or 0
    end
    local agent = info.handoff_agent or info.agent or "agent"
    return string.format("⇄ %s · sync %d turns", tostring(agent), turns), "AdeToolbarMuted"
  end,
  status = function(t, info, ic)
    local status = info.waiting and "waiting" or info.status
    if status ~= "waiting" and status ~= "running" and status ~= "cancelling" then
      status = "idle"
    end
    return t.status_text(status, ic, info.spinner, info.icon_overrides),
      "AdeToolbar" .. status:sub(1, 1):upper() .. status:sub(2)
  end,
  queue = function(_, info, _, _, tier)
    if info.queued and info.queued > 0 then
      local label = tier == "narrow" and string.format("+%dq", info.queued) or string.format("+%d queued", info.queued)
      return label, "AdeToolbarMuted"
    end
  end,
  context = function(_, info, _, _, tier)
    local usage = info.usage
    if usage and usage.size and usage.size > 0 then
      local used = usage.used or 0
      local pct = math.floor(used / usage.size * 100 + 0.5)
      local warn_pct = info.usage_warn_pct or 70
      local critical_pct = info.usage_critical_pct or 90
      local hl = "AdeToolbarMuted"
      local prefix = ""
      if pct >= critical_pct then
        hl = "AdeToolbarUsageCritical"
        prefix = "⚠ "
      elseif pct >= warn_pct then
        hl = "AdeToolbarUsageWarn"
      end
      local label
      if tier == "narrow" then
        label = string.format("%s%d%%", prefix, pct)
      elseif tier == "wide" and usage.size >= 1000 then
        local usage_storage = require("ade.storage.usage")
        label = string.format(
          "%sCtx %d%% (%s/%s)",
          prefix,
          pct,
          usage_storage.format_tokens(used),
          usage_storage.format_tokens(usage.size)
        )
      elseif usage.size >= 1000 then
        label = string.format("%sCtx %d%%", prefix, pct)
      else
        label = prefix .. "Context " .. pct .. "%"
      end
      return label, hl, "AdePickUsage"
    end
  end,
  cost = function(_, info, _, _, tier)
    if tier == "narrow" then
      return nil
    end
    local usage = info.usage
    if type(usage) ~= "table" then
      return nil
    end
    local cost = type(usage.cost) == "table" and usage.cost or nil
    local estimated = false
    if not (cost and type(cost.amount) == "number" and cost.amount > 0) then
      cost = type(usage.estimated_cost) == "table" and usage.estimated_cost or nil
      estimated = cost ~= nil
    end
    if type(cost) == "table" and type(cost.amount) == "number" and cost.amount > 0 then
      local usage_storage = require("ade.storage.usage")
      return usage_storage.format_cost(cost.amount, cost.currency, estimated), "AdeToolbarMuted", "AdePickUsage"
    end
  end,
  attachments = function(_, info, _, _, tier)
    local labels = {}
    for _, label in ipairs(info.chips or {}) do
      if label ~= "" then
        labels[#labels + 1] = label
      end
    end
    if #labels == 0 then
      return ""
    end
    if tier ~= "wide" and #labels > 1 then
      local text = string.format("[+%d files]", #labels)
      return text, "AdeUserChip"
    end
    local chips = {}
    for _, label in ipairs(labels) do
      chips[#chips + 1] = "[" .. label .. "]"
    end
    return table.concat(chips, " "), "AdeUserChip"
  end,
}
M.components = components

local priorities = {
  status = 100,
  mode = 90,
  model = 80,
  context = 70,
  thinking = 60,
  handoff = 55,
  queue = 50,
  cost = 45,
  attachments = 20,
}

-- Atomic components drop cleanly rather than showing broken half-truncated
-- numbers like `Ctx 3…` or `$0…`.
local ATOMIC = {
  context = true,
  cost = true,
  queue = true,
}

local function plain(value)
  return (type(value) == "string" or type(value) == "number") and tostring(value):gsub("%c", " ") or ""
end

-- User callbacks run during redraw; a callback error must not break the bar.
local function call(fn, ...)
  local ok, value = pcall(fn, ...)
  if ok then
    return value
  end
end

local function prepare(section, toolbar, info, ic, mode_highlights, tier)
  local out = {}
  for _, entry in ipairs(section) do
    local spec = type(entry) == "table" and entry or { entry }
    local key = spec[1]
    if not spec.cond or call(spec.cond, info) then
      local text, color, action
      if type(key) == "function" then
        text = call(key, info)
      else
        text, color, action = components[key](toolbar, info, ic, mode_highlights, tier)
      end
      if spec.fmt and plain(text) ~= "" then
        text = call(spec.fmt, text, info)
      end
      text = plain(text)
      if spec.max_width then
        text = toolbar.truncate(text, spec.max_width)
      end
      if text ~= "" then
        local sep = spec.separator
        local edges = type(sep) == "table" and sep.text == nil
        local padding = spec.padding or (key == "mode" and 1 or 0)
        local seg = {
          key = key,
          text = text,
          color = spec.color or color,
          action = action,
          right = sep,
          cap = edges,
          atomic = spec.atomic ~= nil and spec.atomic or (ATOMIC[key] == true),
          pad_left = type(padding) == "table" and (padding.left or 0) or padding,
          pad_right = type(padding) == "table" and (padding.right or 0) or padding,
          priority = spec.priority or priorities[key] or 40,
        }
        if edges then
          seg.left, seg.right = sep.left, sep.right
        end
        out[#out + 1] = seg
      end
    end
  end
  return out
end

local function between(before, after, default)
  if before.right ~= nil then
    return before.right, before.color
  elseif after.left ~= nil then
    return after.left, after.color
  end
  return default, before.color
end

local function walk(section, default, add_separator, add_component)
  for i, seg in ipairs(section) do
    if i == 1 then
      if seg.left ~= nil then
        add_separator(seg.left, seg.color)
      end
    else
      add_separator(between(section[i - 1], seg, default))
    end
    add_component(seg)
  end
  local last = section[#section]
  if last and last.cap and last.right ~= nil and #section == 1 then
    -- Single-item section with explicit right edge (like `{ right = ... }` on
    -- `mode` when no model follows): omit trailing divider when nothing follows.
    if last.left ~= nil then
      add_separator(last.right, last.color)
    end
  elseif last and last.cap and last.left ~= nil then
    add_separator(last.right, last.color)
  end
end

local function sep_text(sep)
  return plain(type(sep) == "table" and sep.text or sep)
end

function M.render(toolbar, info, width, ic, config, defaults, clickable, hl)
  local layout = config.sections or {}
  local sep = config.component_separator
  if sep == nil then
    sep = defaults.component_separator
  end
  local tier = width_tier(width)
  local mode_highlights = config.mode_highlights or defaults.mode_highlights
  local left = prepare(layout.left or defaults.sections.left, toolbar, info, ic, mode_highlights, tier)
  local right = prepare(layout.right or defaults.sections.right, toolbar, info, ic, mode_highlights, tier)
  local right_padding = config.right_padding or 0
  local function measure(section)
    local cells = 0
    walk(section, sep, function(value)
      cells = cells + dw(sep_text(value))
    end, function(seg)
      cells = cells + dw(seg.text) + seg.pad_left + seg.pad_right
    end)
    return cells
  end
  while true do
    local excess = measure(left) + measure(right) + (#left > 0 and #right > 0 and 1 or 0) - width
    if excess <= 0 then
      break
    end
    local section, index, lowest
    for _, list in ipairs({ left, right }) do
      for i, seg in ipairs(list) do
        if not lowest or seg.priority <= lowest.priority then
          section, index, lowest = list, i, seg
        end
      end
    end
    if not lowest then
      break
    end
    if lowest.atomic then
      table.remove(section, index)
    else
      local clipped = toolbar.truncate(lowest.text, dw(lowest.text) - excess)
      if clipped ~= "" and dw(clipped) < dw(lowest.text) then
        lowest.text = clipped
      else
        table.remove(section, index)
      end
    end
  end
  local function render(section)
    local parts = {}
    walk(section, sep, function(value, color)
      local text = sep_text(value)
      if text ~= "" then
        parts[#parts + 1] = hl(text, (type(value) == "table" and value.hl) or color)
      end
    end, function(seg)
      local text = string.rep(" ", seg.pad_left) .. seg.text .. string.rep(" ", seg.pad_right)
      parts[#parts + 1] = clickable(text, seg.color, seg.action)
    end)
    return table.concat(parts)
  end
  -- Keep the trailing inset only when it fits without hiding a component.
  local inset = #right > 0
      and math.min(right_padding, math.max(0, width - measure(left) - measure(right) - (#left > 0 and 1 or 0)))
    or 0
  return "%#AdeToolbar#" .. render(left) .. (#right > 0 and "%=" or "") .. render(right) .. string.rep(" ", inset)
end

return M
