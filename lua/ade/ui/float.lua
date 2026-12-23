-- Shared floating window chrome and line-building helpers matching the
-- `ade.ui.model_switcher` visual language.
--
-- Windows keep ownership of their state, keymaps and callbacks; this module
-- only centralizes the common geometry, `winhighlight`, horizontal rules,
-- footer keycaps and chunked extmark span builder so every popup looks like
-- part of the same product.
local highlights = require("ade.ui.highlights")

local M = {}

local HL = highlights.float

---@param value any
---@return string
function M.one_line(value)
  return (tostring(value or ""):gsub("[\r\n]+", " "))
end

---@param text any
---@return integer
function M.dw(text)
  return vim.api.nvim_strwidth(tostring(text or ""))
end

---@param text any
---@param max integer
---@return string
function M.truncate(text, max)
  local s = M.one_line(text)
  max = math.max(0, tonumber(max) or 0)
  if max == 0 then
    return ""
  end
  if vim.api.nvim_strwidth(s) <= max then
    return s
  end
  if max == 1 then
    return "…"
  end
  local out, used = {}, 0
  local n = vim.fn.strchars(s)
  for i = 0, n - 1 do
    local ch = vim.fn.strcharpart(s, i, 1)
    local w = vim.api.nvim_strwidth(ch)
    if used + w > max - 1 then
      break
    end
    out[#out + 1] = ch
    used = used + w
  end
  return table.concat(out) .. "…"
end

---@return table
function M.new_line()
  return { chunks = {}, spans = {}, col = 0 }
end

---@param b table
---@param text string|nil
---@param hl string|nil
---@param priority integer|nil
---@return integer start_col
---@return integer end_col
function M.add_chunk(b, text, hl, priority)
  text = tostring(text or "")
  local start = b.col
  if text ~= "" then
    b.col = start + #text
    b.chunks[#b.chunks + 1] = text
    if hl then
      b.spans[#b.spans + 1] = { s = start, e = b.col, hl = hl, priority = priority or 12 }
    end
  end
  return start, b.col
end

---@param b table
---@return string
function M.line_text(b)
  return table.concat(b.chunks)
end

---Build a horizontal divider rule spanning `width` display columns.
---@param width integer
---@param hl string|nil
---@return table line_builder
function M.rule(width, hl)
  local b = M.new_line()
  M.add_chunk(b, string.rep("─", math.max(1, width)), hl or HL.separator, 5)
  return b
end

---Build a keycap footer line (`{ { "<CR>", "select" }, { "Esc", "close" } }`).
---@param items { [1]: string, [2]: string }[]
---@param width integer
---@param opts { key_hl?: string, text_hl?: string, priority?: integer }|nil
---@return table line_builder
function M.footer(items, width, opts)
  opts = opts or {}
  local key_hl = opts.key_hl or HL.key
  local text_hl = opts.text_hl or HL.footer
  local priority = opts.priority or 12
  local b = M.new_line()
  local used = 0
  local function push(text, hl)
    local remaining = width - used
    if remaining <= 0 or text == "" then
      return
    end
    local piece = M.dw(text) <= remaining and text or M.truncate(text, remaining)
    if piece ~= "" then
      M.add_chunk(b, piece, hl, priority)
      used = used + M.dw(piece)
    end
  end
  for index, pair in ipairs(items or {}) do
    push(index == 1 and " " or "  ", text_hl)
    push(pair[1], key_hl)
    if pair[2] and pair[2] ~= "" then
      push(" " .. pair[2], text_hl)
    end
  end
  return b
end

---Compute centered editor coordinates for a floating window.
---@param width integer
---@param height integer
---@return integer row
---@return integer col
function M.center(width, height)
  local lines = vim.o.lines or 24
  local cols = vim.o.columns or 80
  local row = math.max(0, math.floor((lines - height) / 2) - 1)
  local col = math.max(0, math.floor((cols - width) / 2))
  return row, col
end

---Apply standard floating-window chrome (`winhighlight`, `wrap`, `cursorline`).
---@param win integer
---@param opts { winhighlight?: string, wrap?: boolean, cursorline?: boolean }|nil
function M.style_window(win, opts)
  opts = opts or {}
  if not (win and vim.api.nvim_win_is_valid(win)) then
    return
  end
  vim.wo[win].winhighlight = opts.winhighlight or highlights.float_winhl()
  if opts.wrap ~= nil then
    vim.wo[win].wrap = opts.wrap
  end
  if opts.cursorline ~= nil then
    vim.wo[win].cursorline = opts.cursorline
  end
end

---Write chunk-built lines and apply their extmark spans into a buffer.
---@param buf integer
---@param ns integer
---@param builders table[]
function M.render_lines(buf, ns, builders)
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local lines = {}
  for _, b in ipairs(builders) do
    lines[#lines + 1] = M.line_text(b):gsub("[\r\n]", " ")
  end
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for l0, b in ipairs(builders) do
    for _, span in ipairs(b.spans or {}) do
      pcall(vim.api.nvim_buf_set_extmark, buf, ns, l0 - 1, span.s, {
        end_col = span.e,
        hl_group = span.hl,
        priority = span.priority or 12,
      })
    end
  end
end

---Format a centered padded title string for `nvim_open_win`.
---@param title string|nil
---@return string|nil
function M.title(title)
  if type(title) ~= "string" or title == "" then
    return nil
  end
  local clean = vim.trim(M.one_line(title))
  if clean == "" then
    return nil
  end
  return " " .. clean .. " "
end

---Build default `nvim_open_win` config for a centered popup float.
---@param opts { title?: string, width: integer, height: integer, border?: string, title_pos?: string, focusable?: boolean, zindex?: integer, row?: integer, col?: integer }
---@return table
function M.win_config(opts)
  local row, col = M.center(opts.width, opts.height)
  local cfg = {
    relative = "editor",
    style = "minimal",
    border = opts.border or "rounded",
    width = opts.width,
    height = opts.height,
    row = opts.row ~= nil and opts.row or row,
    col = opts.col ~= nil and opts.col or col,
  }
  local title = M.title(opts.title)
  if title then
    cfg.title = title
    cfg.title_pos = opts.title_pos or "center"
  end
  if opts.focusable ~= nil then
    cfg.focusable = opts.focusable
  end
  if opts.zindex ~= nil then
    cfg.zindex = opts.zindex
  end
  return cfg
end

---Confirm a yes/no action using Neovim's `vim.ui.input` (never a custom modal).
---@param prompt string
---@param cb fun(accepted: boolean)
function M.confirm(prompt, cb)
  local label = M.one_line(prompt)
  if not label:match("%(y/N%)%s*:%s*$") and not label:match("%(Y/n%)%s*:%s*$") then
    label = label:gsub("%s*$", "") .. " (y/N): "
  end
  vim.ui.input({ prompt = label }, function(answer)
    local normalized = type(answer) == "string" and vim.trim(answer):lower() or ""
    cb(normalized == "y" or normalized == "yes")
  end)
end

return M
