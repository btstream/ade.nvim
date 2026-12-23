-- Card history window (PROTOCOL.md 19.4).
local M = {}

local function fields_text(fields)
  local out = {}
  for key, value in pairs(fields or {}) do
    out[#out + 1] = key .. "=" .. tostring(value)
  end
  table.sort(out)
  return table.concat(out, " · ")
end

local function body(card)
  return tostring(card.body or "")
end

local function unified(old, new)
  if vim.diff then
    local ok, diff = pcall(vim.diff, old or "", new or "", { result_type = "unified", ctxlen = 2 })
    if ok and type(diff) == "string" then
      return diff
    end
  end
  return (old or "") .. "\n---\n" .. (new or "")
end

---@param team string
---@param card string
---@param versions table[] newest first
---@return integer buf
function M.open(team, card, versions)
  local previous = vim.api.nvim_get_current_win()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "ade_team_history"
  local lines = {
    string.format(
      "卡片 %s 历史 · team %s · %d 个版本（新到旧）",
      tostring(card),
      tostring(team),
      #(versions or {})
    ),
  }
  for index, version in ipairs(versions or {}) do
    lines[#lines + 1] = ""
    lines[#lines + 1] =
      string.format("── 版本 %d/%d · %s", index, #versions, tostring(version.updated_by or "?"))
    lines[#lines + 1] = string.format(
      "%s · %s · owner %s · stage %s",
      tostring(version.title or ""),
      tostring(version.column or ""),
      tostring(version.owner or "-"),
      tostring(version.stage or "-")
    )
    local fields = fields_text(version.fields)
    if fields ~= "" then
      lines[#lines + 1] = fields
    end
    for _, line in ipairs(vim.split(body(version), "\n", { plain = true })) do
      lines[#lines + 1] = "  " .. line
    end
    local older = versions[index + 1]
    if older then
      lines[#lines + 1] = "  --- 与上一版对比 ---"
      for _, line in ipairs(vim.split(unified(body(older), body(version)), "\n", { plain = true })) do
        lines[#lines + 1] = "  " .. line
      end
      local old_fields, new_fields = fields_text(older.fields), fields_text(version.fields)
      if old_fields ~= new_fields then
        lines[#lines + 1] = "  fields: " .. old_fields .. "  ->  " .. new_fields
      end
    end
  end
  local float = require("ade.ui.float")
  local highlights = require("ade.ui.highlights")
  local width = math.min(100, math.max(50, math.floor(vim.o.columns * 0.8)))
  local height = math.max(10, math.floor((vim.o.lines - vim.o.cmdheight) * 0.7))
  lines[#lines + 1] = string.rep("─", width)
  local footer_line = float.footer({ { "q / Esc", "close" } }, width)
  lines[#lines + 1] = float.line_text(footer_line)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  local ns = vim.api.nvim_create_namespace("ade_team_history")
  vim.api.nvim_buf_set_extmark(buf, ns, #lines - 2, 0, {
    end_col = #lines[#lines - 1],
    hl_group = highlights.float.separator,
    priority = 5,
  })
  for _, span in ipairs(footer_line.spans or {}) do
    pcall(vim.api.nvim_buf_set_extmark, buf, ns, #lines - 1, span.s, {
      end_col = span.e,
      hl_group = span.hl,
      priority = span.priority or 12,
    })
  end
  local win = vim.api.nvim_open_win(
    buf,
    true,
    float.win_config({
      title = "Card history",
      width = width,
      height = height,
    })
  )
  float.style_window(win, { wrap = true })
  vim.keymap.set("n", "q", function()
    pcall(vim.api.nvim_win_close, win, true)
  end, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set("n", "<Esc>", function()
    pcall(vim.api.nvim_win_close, win, true)
  end, { buffer = buf, nowait = true, silent = true })
  pcall(vim.api.nvim_set_current_win, previous)
  return buf
end

return M
