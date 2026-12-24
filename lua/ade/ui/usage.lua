-- Built-in floating Usage Monitor dashboard (`:Ade usage`).
--
-- Styled after `Models & Agents` and `Sessions` using the shared `ade.ui.float`
-- chrome and `AdeFloat*` highlight roles:
--   - Top KPI strip: Total Cost, Total Tokens, Cache Hit, Turns
--   - Left navigation rail: Overview / By Model / By Project / Session Log +
--     live Current Context bar
--   - Right detail pane: Activity trend + ranked proportional bars / session log
--   - Bottom 2-line bar: `Range` pills (`session` / `today` / `7d` / `30d`) and
--     coloured keycap hints
local float = require("ade.ui.float")
local highlights = require("ade.ui.highlights")
local icons = require("ade.ui.icons")
local storage = require("ade.storage.usage")
local providers = require("ade.usage.providers")

local FHL = highlights.float

local M = {}

local VIEWS = {
  { id = "providers", label = "Providers" },
  { id = "overview", label = "Overview" },
  { id = "models", label = "By Model" },
  { id = "projects", label = "By Project" },
  { id = "turns", label = "Session Log" },
}

local RANGES = { "session", "today", "7d", "30d" }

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
---@param width integer
---@return string
local function pad_left(text, width)
  local missing = width - dw(text)
  if missing <= 0 then
    return text
  end
  return string.rep(" ", missing) .. text
end

---@param text string
---@param max integer
---@return string
local function trunc(text, max)
  text = float.one_line(text or "")
  if max <= 0 then
    return ""
  end
  if dw(text) <= max then
    return text
  end
  if max <= 1 then
    return "…"
  end
  local out = ""
  local len = #text
  local i = 1
  while i <= len do
    local b = text:byte(i)
    local step = b >= 0xF0 and 4 or b >= 0xE0 and 3 or b >= 0xC0 and 2 or 1
    local ch = text:sub(i, i + step - 1)
    if dw(out .. ch) > max - 1 then
      break
    end
    out = out .. ch
    i = i + step
  end
  return out .. "…"
end

---@param path string
---@param max integer
---@return string
local function short_path(path, max)
  if type(path) ~= "string" or path == "" then
    return "(unknown)"
  end
  local home = vim.uv.os_homedir()
  if home and home ~= "" and vim.startswith(path, home) then
    path = "~" .. path:sub(#home + 1)
  end
  if dw(path) <= max then
    return path
  end
  if max <= 3 then
    return trunc(path, max)
  end
  -- Preserve tail directory name when shortening long paths.
  local tail = path
  while dw("…" .. tail) > max and #tail > 1 do
    local b = tail:byte(1)
    local step = b >= 0xF0 and 4 or b >= 0xE0 and 3 or b >= 0xC0 and 2 or 1
    tail = tail:sub(step + 1)
  end
  return "…" .. tail
end

---@param pct integer
---@param width integer
---@return string filled, string empty
local function progress_bar(pct, width)
  local w = math.max(4, width)
  local clamped = math.max(0, math.min(100, pct or 0))
  local filled = math.floor(w * clamped / 100 + 0.5)
  if clamped > 0 and filled == 0 then
    filled = 1
  end
  return string.rep("█", filled), string.rep("░", math.max(0, w - filled))
end

---@param pct integer
---@param warn_pct integer
---@param critical_pct integer
---@return string
local function pct_group(pct, warn_pct, critical_pct)
  if pct >= critical_pct then
    return "AdeToolbarUsageCritical"
  elseif pct >= warn_pct then
    return "AdeToolbarUsageWarn"
  end
  return FHL.active_mark
end

---Colour group for a *remaining* quota percentage (high remaining = healthy).
---@param remaining_pct integer
---@return string
local function remaining_group(remaining_pct)
  if remaining_pct <= 20 then
    return "AdeToolbarUsageCritical"
  elseif remaining_pct <= 50 then
    return "AdeToolbarUsageWarn"
  end
  return FHL.active_mark
end

---Open the floating Usage Monitor dashboard.
---@param initial table
---@return table handle
function M.open(initial)
  local state = initial or {}
  local selected_idx = 1
  local scroll_top = 1
  local right_rows_count = 0
  local click_regions = {}
  local closed = false
  local ns = vim.api.nvim_create_namespace("ade_usage_monitor")
  local prev_win = vim.api.nvim_get_current_win()

  local width = math.max(76, math.min(116, (vim.o.columns or 100) - 8))
  local rail_w = math.max(20, math.min(24, math.floor(width * 0.24)))
  local body_rows = math.max(10, math.min(18, (vim.o.lines or 34) - 12))
  -- Layout rows: KPI (2) + rule (1) + body (body_rows) + rule (1) + footer (2)
  local height = 2 + 1 + body_rows + 1 + 2

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "ade_usage"

  local win = vim.api.nvim_open_win(
    buf,
    true,
    float.win_config({
      title = "Usage Monitor",
      width = width,
      height = height,
    })
  )
  float.style_window(win, {
    winhighlight = highlights.float_winhl(),
    wrap = false,
    cursorline = false,
  })

  local function close()
    if closed then
      return
    end
    closed = true
    local was_current = vim.api.nvim_get_current_win() == win
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
    if was_current and prev_win and vim.api.nvim_win_is_valid(prev_win) and prev_win ~= win then
      pcall(vim.api.nvim_set_current_win, prev_win)
    end
    if state.on_close then
      pcall(state.on_close)
    end
  end

  local function is_open()
    return not closed and vim.api.nvim_win_is_valid(win) and vim.api.nvim_buf_is_valid(buf)
  end

  local function build_rail()
    local ic = state.icons or icons.get(true)
    local summary = state.summary or {}
    local provs = state.providers or {}
    local ok_provs = 0
    for _, p in ipairs(provs) do
      if p.status == "ok" then
        ok_provs = ok_provs + 1
      end
    end
    local counts = {
      providers = #provs > 0 and tostring(ok_provs > 0 and ok_provs or #provs) or nil,
      models = #(summary.by_model or {}),
      projects = #(summary.by_project or {}),
      turns = #(state.session_records or {}),
    }
    local rows = {}
    for _, v in ipairs(VIEWS) do
      local active = (state.view or "providers") == v.id
      local mark = active and "▸ " or "  "
      local meta = counts[v.id] ~= nil and tostring(counts[v.id]) or ""
      local inner_w = rail_w - 2
      local label_w = inner_w - (meta ~= "" and (dw(meta) + 1) or 0)
      local left = mark .. trunc(v.label, math.max(4, label_w - 2))
      local gap = math.max(1, inner_w - dw(left) - dw(meta))
      local text = " " .. left .. (meta ~= "" and (string.rep(" ", gap) .. meta) or "") .. " "
      text = pad_right(trunc(text, rail_w), rail_w)
      local segs = {}
      if active then
        segs[#segs + 1] = { s = 0, e = #text, group = FHL.rail_active }
        segs[#segs + 1] = { s = 1, e = 1 + #left, group = FHL.rail_active_item }
      else
        segs[#segs + 1] = { s = 1, e = 1 + #left, group = FHL.item }
      end
      if meta ~= "" then
        local ms = #text - 1 - #meta
        if ms >= 0 then
          segs[#segs + 1] = { s = ms, e = ms + #meta, group = FHL.description }
        end
      end
      rows[#rows + 1] = {
        text = text,
        segments = segs,
        action = function()
          selected_idx = 1
          scroll_top = 1
          if state.on_view then
            state.on_view(v.id)
          end
        end,
      }
    end

    rows[#rows + 1] = {
      text = " " .. string.rep("─", math.max(1, rail_w - 2)) .. " ",
      segments = { { s = 1, e = -1, group = FHL.separator } },
    }

    local ctx = state.current_context
    rows[#rows + 1] = {
      text = pad_right(" Current Context", rail_w),
      segments = { { s = 1, e = -1, group = FHL.section } },
    }
    if ctx and ctx.size and ctx.size > 0 then
      local pct = math.floor((ctx.used or 0) / ctx.size * 100 + 0.5)
      local info_text =
        string.format(" %s/%s (%d%%)", storage.format_tokens(ctx.used), storage.format_tokens(ctx.size), pct)
      local hl = pct_group(pct, state.warn_pct or 70, state.critical_pct or 90)
      rows[#rows + 1] = {
        text = pad_right(trunc(info_text, rail_w), rail_w),
        segments = { { s = 1, e = -1, group = hl } },
      }
      local bar_w = math.max(6, rail_w - 2)
      local filled, empty = progress_bar(pct, bar_w)
      rows[#rows + 1] = {
        text = pad_right(" " .. filled .. empty, rail_w),
        segments = {
          { s = 1, e = 1 + #filled, group = hl },
          { s = 1 + #filled, e = 1 + #filled + #empty, group = FHL.separator },
        },
      }
      if type(ctx.cost) == "table" and (ctx.cost.amount or 0) > 0 then
        local ctext = " Session " .. storage.format_cost(ctx.cost.amount, ctx.cost.currency, ctx.estimated)
        rows[#rows + 1] = {
          text = pad_right(trunc(ctext, rail_w), rail_w),
          segments = { { s = 1, e = -1, group = FHL.description } },
        }
      end
    else
      local empty_txt = " " .. (ic.dot_idle or "○") .. " No active usage"
      rows[#rows + 1] = {
        text = pad_right(trunc(empty_txt, rail_w), rail_w),
        segments = { { s = 1, e = -1, group = FHL.empty } },
      }
    end
    return rows
  end

  local function build_right(right_w)
    local summary = state.summary or {}
    local active_view = state.view or "overview"
    local ic = state.icons or icons.get(true)
    local overrides = state.icon_overrides or {}
    local rows = {}

    local function push_heading(left_title, right_hint)
      local gap = math.max(1, right_w - dw(left_title) - dw(right_hint))
      local text = left_title .. string.rep(" ", gap) .. right_hint
      rows[#rows + 1] = {
        text = pad_right(trunc(text, right_w), right_w),
        segments = {
          { s = 0, e = #left_title, group = FHL.section },
          { s = #left_title + gap, e = #left_title + gap + #right_hint, group = FHL.description },
        },
        selectable = false,
      }
    end

    local function push_empty(msg)
      rows[#rows + 1] = {
        text = pad_right(trunc(msg, right_w), right_w),
        segments = { { s = 0, e = -1, group = FHL.empty } },
        selectable = false,
      }
    end

    local function push_ranked_rows(list, label_fn)
      if #list == 0 then
        push_empty("No usage recorded in this range yet.")
        return
      end
      local tok_w = 8
      local cost_w = 9
      local label_w = math.max(14, math.min(24, math.floor(right_w * 0.34)))
      local bar_w = math.max(8, right_w - label_w - tok_w - cost_w - 5)
      for idx, item in ipairs(list) do
        local label = pad_right(trunc(label_fn(item), label_w), label_w)
        local filled, empty = progress_bar(item.pct or 0, bar_w)
        local tok_s = pad_left(storage.format_tokens(item.total_tokens), tok_w)
        local cost_s = pad_left(
          item.cost_amount > 0 and storage.format_cost(item.cost_amount, item.cost_currency, item.has_estimated)
            or "—",
          cost_w
        )
        local text = " " .. label .. " " .. filled .. empty .. " " .. tok_s .. " " .. cost_s .. " "
        local l_start = 1
        local b_start = l_start + #label + 1
        local f_end = b_start + #filled
        local e_end = f_end + #empty
        local t_start = e_end + 1
        local c_start = t_start + #tok_s + 1
        local segs = {
          { s = l_start, e = l_start + #label, group = FHL.item },
          { s = b_start, e = f_end, group = FHL.query },
          { s = f_end, e = e_end, group = FHL.separator },
          { s = t_start, e = t_start + #tok_s, group = FHL.description },
          { s = c_start, e = c_start + #cost_s, group = item.cost_amount > 0 and "Number" or FHL.disabled },
        }
        rows[#rows + 1] = {
          text = pad_right(text, right_w),
          segments = segs,
          selectable = true,
          item_index = idx,
        }
      end
    end

    if active_view == "providers" then
      local provs = state.providers or {}
      local now_ts = state.now_ts or os.time()
      if #provs == 0 then
        push_heading("Providers", "disabled")
        push_empty("No external providers enabled in usage.providers.")
      else
        local select_idx = 0
        for p_idx, p in ipairs(provs) do
          if p_idx > 1 then
            rows[#rows + 1] = { text = string.rep(" ", right_w), segments = {}, selectable = false }
          end
          local icon_key = p.id == "opencode_go" and "opencode" or p.id
          local glyph = icons.chat_agent_icon(ic, overrides, icon_key, icon_key)
          local title = (glyph ~= "" and (glyph .. " ") or "") .. (p.name or p.id)
          local source = type(p.source) == "string" and p.source ~= "" and (" · " .. p.source) or ""
          local base_badge = p.status == "loading" and "loading…"
            or p.status == "unavailable" and "unavailable"
            or p.status == "error" and "error"
            or (p.stale and "cached" or (p.badge or "live"))
          local badge = base_badge
          if p.status == "ok" then
            if p.refreshing then
              badge = base_badge .. " · " .. (ic.loading or "⟳")
            elseif type(p.age_label) == "string" and p.age_label ~= "" then
              badge = base_badge .. " · " .. p.age_label
            end
          end
          local left_head = title .. source
          local max_left = math.max(8, right_w - dw(badge) - 2)
          left_head = trunc(left_head, max_left)
          local gap = math.max(1, right_w - dw(left_head) - dw(badge))
          local head_text = left_head .. string.rep(" ", gap) .. badge
          local badge_hl = p.status == "ok"
              and (p.refreshing and FHL.loading or (p.stale and FHL.description or FHL.active_mark))
            or p.status == "loading" and FHL.loading
            or p.status == "error" and "AdeToolbarUsageCritical"
            or FHL.disabled
          local title_bytes = math.min(#title, #left_head)
          rows[#rows + 1] = {
            text = pad_right(head_text, right_w),
            segments = {
              { s = 0, e = title_bytes, group = FHL.section },
              { s = title_bytes, e = #left_head, group = FHL.description },
              { s = #left_head + gap, e = #left_head + gap + #badge, group = badge_hl },
            },
            selectable = false,
          }

          if p.status == "loading" then
            push_empty("  " .. (ic.loading or "⟳") .. " Fetching " .. (p.name or p.id) .. " usage…")
          elseif p.status ~= "ok" then
            push_empty("  " .. tostring(p.error or "unavailable"))
          elseif p.kind == "quota" then
            local buckets = p.buckets or {}
            if #buckets == 0 then
              push_empty("  No quota windows reported.")
            else
              local lbl_w = math.max(16, math.min(22, math.floor(right_w * 0.30)))
              local pct_w = 9
              local reset_w = 11
              local bar_w = math.max(8, right_w - lbl_w - pct_w - reset_w - 5)
              for _, b in ipairs(buckets) do
                select_idx = select_idx + 1
                local rem = b.remaining_pct or 0
                local hl = remaining_group(rem)
                local lbl = pad_right(trunc(b.label or b.window or "Quota", lbl_w), lbl_w)
                local filled, empty = progress_bar(rem, bar_w)
                local pct_s = pad_left(string.format("%d%% left", rem), pct_w)
                local rst_s = pad_left(providers.format_countdown(b.reset_at, now_ts, rem), reset_w)
                local text = " " .. lbl .. " " .. filled .. empty .. " " .. pct_s .. " " .. rst_s .. " "
                local s1 = 1
                local s2 = s1 + #lbl + 1
                local f_e = s2 + #filled
                local e_e = f_e + #empty
                local s3 = e_e + 1
                local s4 = s3 + #pct_s + 1
                rows[#rows + 1] = {
                  text = pad_right(text, right_w),
                  segments = {
                    { s = s1, e = s1 + #lbl, group = FHL.item },
                    { s = s2, e = f_e, group = hl },
                    { s = f_e, e = e_e, group = FHL.separator },
                    { s = s3, e = s3 + #pct_s, group = hl },
                    { s = s4, e = s4 + #rst_s, group = FHL.description },
                  },
                  selectable = true,
                  item_index = select_idx,
                }
              end
            end
          elseif p.kind == "stats" and type(p.stats) == "table" then
            local st = p.stats
            local function push_model_rows(list, include_provider, cap)
              for mi = 1, math.min(cap, #list) do
                local m = list[mi]
                select_idx = select_idx + 1
                local name = (include_provider and m.provider and m.provider ~= "") and (m.provider .. " · " .. m.id)
                  or m.id
                local mlabel = pad_right(trunc("  " .. name, math.max(16, right_w - 22)), math.max(16, right_w - 22))
                local mtok = pad_left(storage.format_tokens(m.total_tokens), 9)
                local cost_val = (m.cost or 0) > 0 and m.cost or (m.estimated_cost or 0)
                local cost_est = (m.cost or 0) == 0 and (m.estimated_cost or 0) > 0
                local mcost =
                  pad_left(cost_val > 0 and storage.format_cost(cost_val, st.cost_currency, cost_est) or "—", 9)
                local mline = " " .. mlabel .. " " .. mtok .. " " .. mcost .. " "
                local t_s = 1 + #mlabel + 1
                local c_s = t_s + #mtok + 1
                rows[#rows + 1] = {
                  text = pad_right(mline, right_w),
                  segments = {
                    { s = 1, e = 1 + #mlabel, group = FHL.description },
                    { s = t_s, e = t_s + #mtok, group = FHL.tag },
                    { s = c_s, e = c_s + #mcost, group = cost_val > 0 and "Number" or FHL.disabled },
                  },
                  selectable = true,
                  item_index = select_idx,
                }
              end
            end

            select_idx = select_idx + 1
            local summary_line = string.format(
              " Sessions %d · Prompts %d · Tokens %s (cache %d%%) · Cost %s",
              st.sessions or 0,
              st.prompts or 0,
              storage.format_tokens(st.total_tokens or 0),
              st.cache_hit_pct or 0,
              storage.format_cost(st.cost or 0, st.cost_currency, false)
            )
            rows[#rows + 1] = {
              text = pad_right(trunc(summary_line, right_w), right_w),
              segments = { { s = 1, e = -1, group = FHL.item } },
              selectable = true,
              item_index = select_idx,
            }

            if type(st.opencode_go) == "table" then
              local go = st.opencode_go
              local go_badge = "opencode-go · est"
              local go_left = string.format(
                "  Go: %d steps · %s (cache %d%%) · %s",
                go.steps or 0,
                storage.format_tokens(go.total_tokens or 0),
                go.cache_hit_pct or 0,
                go.estimated_cost > 0 and storage.format_cost(go.estimated_cost, go.cost_currency, true) or "$0.00"
              )
              local max_gl = math.max(10, right_w - dw(go_badge) - 2)
              go_left = trunc(go_left, max_gl)
              local ggap = math.max(1, right_w - dw(go_left) - dw(go_badge))
              local gline = go_left .. string.rep(" ", ggap) .. go_badge
              select_idx = select_idx + 1
              rows[#rows + 1] = {
                text = pad_right(gline, right_w),
                segments = {
                  { s = 2, e = #go_left, group = FHL.query },
                  { s = #go_left + ggap, e = #go_left + ggap + #go_badge, group = FHL.active_mark },
                },
                selectable = true,
                item_index = select_idx,
              }
              push_model_rows(go.models or {}, false, 3)
              push_model_rows(st.other_models or {}, true, 2)
            else
              push_model_rows(st.models or {}, true, 3)
            end
          end
        end
      end
    elseif active_view == "overview" then
      local trend = summary.trend or {}
      push_heading("Activity Trend", "range: " .. tostring(state.range or "7d"))
      local max_val = 0
      local use_cost = false
      for _, b in ipairs(trend) do
        if (b.cost or 0) > 0 then
          use_cost = true
        end
      end
      for _, b in ipairs(trend) do
        local v = use_cost and (b.cost or 0) or (b.tokens or 0)
        if v > max_val then
          max_val = v
        end
      end
      if #trend == 0 or max_val == 0 then
        push_empty("  No activity recorded in this window.")
      else
        local SPARK = { "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█" }
        local cols = #trend
        local slot_w = math.max(6, math.floor((right_w - 2) / math.max(1, cols)))
        local val_parts, bar_parts, lbl_parts = { " " }, { " " }, { " " }
        local val_segs, bar_segs, lbl_segs = {}, {}, {}
        local v_off, b_off, l_off = 1, 1, 1
        local function center(text, w)
          local t = trunc(text, w)
          local pad = math.max(0, w - dw(t))
          local left_pad = math.floor(pad / 2)
          return string.rep(" ", left_pad) .. t .. string.rep(" ", pad - left_pad)
        end
        for _, b in ipairs(trend) do
          local v = use_cost and (b.cost or 0) or (b.tokens or 0)
          local val_str = use_cost
              and (b.cost > 0 and storage.format_cost(
                b.cost,
                summary.totals and summary.totals.cost_currency,
                summary.totals and summary.totals.has_estimated
              ) or "·")
            or (b.tokens > 0 and storage.format_tokens(b.tokens) or "·")
          local bar_glyph = "·"
          if v > 0 and max_val > 0 then
            local idx = math.max(1, math.min(#SPARK, math.ceil((v / max_val) * #SPARK)))
            bar_glyph = SPARK[idx] .. SPARK[idx]
          end
          local vc = center(val_str, slot_w)
          local bc = center(bar_glyph, slot_w)
          local lc = center(b.label, slot_w)
          val_parts[#val_parts + 1] = vc
          bar_parts[#bar_parts + 1] = bc
          lbl_parts[#lbl_parts + 1] = lc
          val_segs[#val_segs + 1] = {
            s = v_off,
            e = v_off + #vc,
            group = v > 0 and FHL.description or FHL.disabled,
          }
          bar_segs[#bar_segs + 1] = {
            s = b_off,
            e = b_off + #bc,
            group = v == 0 and FHL.separator or (b.is_current and FHL.active_mark or FHL.query),
          }
          lbl_segs[#lbl_segs + 1] = {
            s = l_off,
            e = l_off + #lc,
            group = b.is_current and FHL.active_item or FHL.description,
          }
          v_off = v_off + #vc
          b_off = b_off + #bc
          l_off = l_off + #lc
        end
        rows[#rows + 1] =
          { text = pad_right(table.concat(val_parts), right_w), segments = val_segs, selectable = false }
        rows[#rows + 1] =
          { text = pad_right(table.concat(bar_parts), right_w), segments = bar_segs, selectable = false }
        rows[#rows + 1] =
          { text = pad_right(table.concat(lbl_parts), right_w), segments = lbl_segs, selectable = false }
      end

      rows[#rows + 1] = { text = string.rep(" ", right_w), segments = {}, selectable = false }
      push_heading("By Agent", "tokens · cost")
      push_ranked_rows(summary.by_agent or {}, function(item)
        local glyph = icons.chat_agent_icon(ic, overrides, item.key, item.key)
        return (glyph ~= "" and (glyph .. " ") or "") .. item.key
      end)
    elseif active_view == "models" then
      push_heading("Models Breakdown", "tokens · cost")
      push_ranked_rows(summary.by_model or {}, function(item)
        return item.key
      end)
    elseif active_view == "projects" then
      push_heading("Projects (cwd)", "tokens · cost")
      local label_w = math.max(14, math.min(24, math.floor(right_w * 0.34)))
      push_ranked_rows(summary.by_project or {}, function(item)
        return short_path(item.key, label_w)
      end)
    else
      push_heading("Current Session Turns", "in / out · ctx% · cost")
      local sess_recs = state.session_records or {}
      if #sess_recs == 0 then
        push_empty("No turns recorded for the current session yet.")
      else
        local idx = 0
        for i = #sess_recs, 1, -1 do
          idx = idx + 1
          local rec = sess_recs[i]
          local turn_s = pad_right("#" .. tostring(rec.turn > 0 and rec.turn or i), 4)
          local agent_s = pad_right(trunc(rec.agent or "?", 12), 12)
          local io_s = string.format(
            "%s in · %s out",
            storage.format_tokens(rec.input_tokens),
            storage.format_tokens(rec.output_tokens)
          )
          local ctx_pct = (rec.context_size or 0) > 0
              and math.floor((rec.context_used or 0) / rec.context_size * 100 + 0.5)
            or nil
          local ctx_s = pad_left(ctx_pct and (tostring(ctx_pct) .. "%") or "—", 5)
          local cost_s = pad_left(
            (rec.cost_amount or 0) > 0 and storage.format_cost(rec.cost_amount, rec.cost_currency, rec.cost_estimated)
              or "—",
            9
          )
          local io_w = math.max(12, right_w - 4 - 12 - 5 - 9 - 6)
          io_s = pad_right(trunc(io_s, io_w), io_w)
          local text = " " .. turn_s .. " " .. agent_s .. " " .. io_s .. " " .. ctx_s .. " " .. cost_s .. " "
          local s1 = 1
          local s2 = s1 + #turn_s + 1
          local s3 = s2 + #agent_s + 1
          local s4 = s3 + #io_s + 1
          local s5 = s4 + #ctx_s + 1
          rows[#rows + 1] = {
            text = pad_right(text, right_w),
            segments = {
              { s = s1, e = s1 + #turn_s, group = FHL.section },
              { s = s2, e = s2 + #agent_s, group = FHL.tag },
              { s = s3, e = s3 + #io_s, group = FHL.description },
              {
                s = s4,
                e = s4 + #ctx_s,
                group = ctx_pct and pct_group(ctx_pct, state.warn_pct or 70, state.critical_pct or 90) or FHL.disabled,
              },
              { s = s5, e = s5 + #cost_s, group = (rec.cost_amount or 0) > 0 and "Number" or FHL.disabled },
            },
            selectable = true,
            item_index = idx,
          }
        end
      end
    end
    return rows
  end

  local function render()
    if not is_open() then
      return
    end
    click_regions = {}
    local lines = {}
    local marks = {}

    local function add_mark(row0, s, e, group)
      if group and e ~= s then
        marks[#marks + 1] = { row = row0, s = s, e = e, group = group }
      end
    end

    -- 1. Top KPI strip (2 rows: labels + values)
    local totals = (state.summary and state.summary.totals) or {}
    local col_w = math.floor((width - 2) / 4)
    local kpi_cells = {
      {
        label = "Total Cost",
        value = totals.cost_amount
            and totals.cost_amount > 0
            and storage.format_cost(totals.cost_amount, totals.cost_currency, totals.has_estimated)
          or "$0.00",
        hl = FHL.active_mark,
      },
      {
        label = "Total Tokens",
        value = storage.format_tokens(totals.total_tokens)
          .. " ("
          .. storage.format_tokens(totals.input_tokens)
          .. "/"
          .. storage.format_tokens(totals.output_tokens)
          .. ")",
        hl = FHL.query,
      },
      {
        label = "Cache Hit",
        value = tostring(totals.cache_hit_pct or 0) .. "% (" .. storage.format_tokens(totals.cached_read_tokens) .. ")",
        hl = FHL.tag,
      },
      {
        label = "Turns",
        value = tostring(totals.turns or 0) .. " · " .. tostring(totals.sessions or 0) .. "s/" .. tostring(
          totals.agents_count or 0
        ) .. "a",
        hl = FHL.item,
      },
    }

    local l_parts, v_parts = { " " }, { " " }
    local l_off, v_off = 1, 1
    for i, cell in ipairs(kpi_cells) do
      local w = i == 4 and (width - 1 - dw(table.concat(l_parts))) or col_w
      local ltxt = pad_right(trunc(cell.label, w), w)
      local vtxt = pad_right(trunc(cell.value, w), w)
      add_mark(0, l_off, l_off + #ltxt, FHL.description)
      add_mark(1, v_off, v_off + #vtxt, cell.hl)
      l_parts[#l_parts + 1] = ltxt
      v_parts[#v_parts + 1] = vtxt
      l_off = l_off + #ltxt
      v_off = v_off + #vtxt
    end
    lines[1] = table.concat(l_parts)
    lines[2] = table.concat(v_parts)

    -- 2. Horizontal rule
    lines[3] = " " .. string.rep("─", math.max(1, width - 2)) .. " "
    add_mark(2, 1, #lines[3] - 1, FHL.separator)

    -- 3. Two-pane body
    local sep_glyph = "│"
    local right_w = math.max(20, width - rail_w - 3)
    local rail_rows = build_rail()
    local right_rows = build_right(right_w)

    -- Count selectable rows & clamp selection/scroll
    local selectable_positions = {}
    for i, r in ipairs(right_rows) do
      if r.selectable then
        selectable_positions[#selectable_positions + 1] = i
      end
    end
    right_rows_count = #selectable_positions
    if right_rows_count == 0 then
      selected_idx = 0
      scroll_top = 1
    else
      selected_idx = math.max(1, math.min(right_rows_count, selected_idx > 0 and selected_idx or 1))
      local active_row_pos = selectable_positions[selected_idx]
      if active_row_pos < scroll_top then
        scroll_top = active_row_pos
      elseif active_row_pos > scroll_top + body_rows - 1 then
        scroll_top = active_row_pos - body_rows + 1
      end
      scroll_top = math.max(1, math.min(math.max(1, #right_rows - body_rows + 1), scroll_top))
    end

    for row_i = 1, body_rows do
      local buf_row0 = #lines
      local left = rail_rows[row_i]
      local right_idx = scroll_top + row_i - 1
      local right = right_rows[right_idx]

      local left_text = left and left.text or string.rep(" ", rail_w)
      local right_text = right and right.text or string.rep(" ", right_w)
      local divider = " " .. sep_glyph .. " "
      local line = left_text .. divider .. right_text
      lines[#lines + 1] = line

      if left then
        for _, seg in ipairs(left.segments or {}) do
          local se = seg.e < 0 and #left_text or math.min(seg.e, #left_text)
          add_mark(buf_row0, seg.s, se, seg.group)
        end
        if left.action then
          click_regions[#click_regions + 1] = {
            row = buf_row0 + 1,
            c1 = 0,
            c2 = #left_text,
            action = left.action,
          }
        end
      end

      local div_s = #left_text + 1
      add_mark(buf_row0, div_s, div_s + #sep_glyph, FHL.separator)

      local r_off = #left_text + #divider
      if right then
        local is_selected = right.selectable and right.item_index == selected_idx
        if is_selected then
          add_mark(buf_row0, r_off, r_off + #right_text, FHL.selection)
        end
        for _, seg in ipairs(right.segments or {}) do
          local se = seg.e < 0 and #right_text or math.min(seg.e, #right_text)
          local grp = seg.group
          if is_selected and grp == FHL.item then
            grp = FHL.selection_item
          end
          add_mark(buf_row0, r_off + seg.s, r_off + se, grp)
        end
        if right.selectable then
          local target_idx = right.item_index
          click_regions[#click_regions + 1] = {
            row = buf_row0 + 1,
            c1 = r_off,
            c2 = r_off + #right_text,
            action = function()
              selected_idx = target_idx
              render()
            end,
          }
        end
      end
    end

    -- 4. Bottom separator
    local sep_row0 = #lines
    lines[#lines + 1] = " " .. string.rep("─", math.max(1, width - 2)) .. " "
    add_mark(sep_row0, 1, #lines[#lines] - 1, FHL.separator)

    -- 5. Footer row 1: Range pills
    local range_row0 = #lines
    local r_parts = { " ", "Range", "  " }
    local r_off = 1
    add_mark(range_row0, r_off, r_off + 5, FHL.label)
    r_off = r_off + 7
    for idx, rname in ipairs(RANGES) do
      local active = (state.range or "7d") == rname
      local pill = active and (" " .. rname .. " ") or rname
      local gap = idx < #RANGES and "  " or ""
      r_parts[#r_parts + 1] = pill
      r_parts[#r_parts + 1] = gap
      add_mark(range_row0, r_off, r_off + #pill, active and FHL.pill_active or FHL.pill)
      click_regions[#click_regions + 1] = {
        row = range_row0 + 1,
        c1 = r_off,
        c2 = r_off + #pill,
        action = function()
          selected_idx = 1
          scroll_top = 1
          if state.on_range then
            state.on_range(rname)
          end
        end,
      }
      r_off = r_off + #pill + #gap
    end
    local pmeta = type(state.providers_meta) == "table" and state.providers_meta or nil
    if pmeta then
      local ic = state.icons or icons.get(true)
      local status_str = nil
      local status_hl = FHL.description
      if pmeta.refreshing then
        status_str = (ic.loading or "⟳") .. " Refreshing…"
        status_hl = FHL.loading
      elseif type(pmeta.age_label) == "string" and pmeta.age_label ~= "" then
        status_str = "Updated " .. pmeta.age_label
        status_hl = FHL.description
      end
      if status_str then
        local left_w = dw(table.concat(r_parts))
        local avail = width - 1 - left_w - dw(status_str)
        if avail >= 2 then
          local pad = string.rep(" ", avail)
          r_parts[#r_parts + 1] = pad
          r_off = r_off + #pad
          r_parts[#r_parts + 1] = status_str
          add_mark(range_row0, r_off, r_off + #status_str, status_hl)
        end
      end
    end
    lines[#lines + 1] = table.concat(r_parts)

    -- 6. Footer row 2: Keycap hints
    local hint_row0 = #lines
    local hints = {
      { "↑↓", "select" },
      { "Tab/1-5", "view" },
      { "[ ]", "range" },
      { "e", "export" },
      { "<C-r>", "refresh" },
      { "q", "close" },
    }
    local h_parts = { " " }
    local h_off = 1
    for i, pair in ipairs(hints) do
      local k, desc = pair[1], pair[2]
      local gap = i < #hints and "  " or ""
      h_parts[#h_parts + 1] = k .. " " .. desc .. gap
      add_mark(hint_row0, h_off, h_off + #k, FHL.key)
      add_mark(hint_row0, h_off + #k + 1, h_off + #k + 1 + #desc, FHL.footer)
      h_off = h_off + #k + 1 + #desc + #gap
    end
    lines[#lines + 1] = table.concat(h_parts)

    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    for _, m in ipairs(marks) do
      local line_len = #(lines[m.row + 1] or "")
      local s = math.max(0, math.min(m.s, line_len))
      local e = math.max(s, math.min(m.e, line_len))
      if e > s then
        pcall(vim.api.nvim_buf_set_extmark, buf, ns, m.row, s, {
          end_col = e,
          hl_group = m.group,
          priority = m.group == FHL.selection and 60 or 100,
        })
      end
    end
  end

  local function cycle_view(step)
    local cur = 1
    for i, v in ipairs(VIEWS) do
      if v.id == (state.view or "providers") then
        cur = i
        break
      end
    end
    local next_idx = ((cur - 1 + step) % #VIEWS) + 1
    selected_idx = 1
    scroll_top = 1
    if state.on_view then
      state.on_view(VIEWS[next_idx].id)
    end
  end

  local function cycle_range(step)
    local cur = 1
    for i, r in ipairs(RANGES) do
      if r == (state.range or "7d") then
        cur = i
        break
      end
    end
    local next_idx = ((cur - 1 + step) % #RANGES) + 1
    selected_idx = 1
    scroll_top = 1
    if state.on_range then
      state.on_range(RANGES[next_idx])
    end
  end

  local function move(delta)
    if right_rows_count <= 0 then
      return
    end
    selected_idx = math.max(1, math.min(right_rows_count, selected_idx + delta))
    render()
  end

  local function map(lhs, fn)
    vim.keymap.set("n", lhs, fn, { buffer = buf, silent = true, nowait = true })
  end

  map("q", close)
  map("<Esc>", close)
  map("j", function()
    move(1)
  end)
  map("<Down>", function()
    move(1)
  end)
  map("k", function()
    move(-1)
  end)
  map("<Up>", function()
    move(-1)
  end)
  map("<Tab>", function()
    cycle_view(1)
  end)
  map("<S-Tab>", function()
    cycle_view(-1)
  end)
  map("]", function()
    cycle_range(1)
  end)
  map("[", function()
    cycle_range(-1)
  end)
  for idx, v in ipairs(VIEWS) do
    map(tostring(idx), function()
      selected_idx = 1
      scroll_top = 1
      if state.on_view then
        state.on_view(v.id)
      end
    end)
  end
  map("e", function()
    if state.on_export then
      state.on_export()
    end
  end)
  map("<C-r>", function()
    if state.on_refresh then
      state.on_refresh()
    end
  end)
  map("<LeftMouse>", function()
    local pos = vim.fn.getmousepos()
    if not pos or pos.winid ~= win then
      return
    end
    local row = pos.line
    local col = (pos.column or 1) - 1
    for _, region in ipairs(click_regions) do
      if region.row == row and col >= region.c1 and col < region.c2 then
        region.action()
        return
      end
    end
  end)

  vim.api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(win),
    once = true,
    callback = function()
      closed = true
      if state.on_close then
        pcall(state.on_close)
      end
    end,
  })

  render()

  return {
    buf = buf,
    win = win,
    is_open = is_open,
    close = close,
    update = function(next_state)
      state = next_state or state
      render()
    end,
  }
end

return M
