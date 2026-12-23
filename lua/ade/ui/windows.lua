-- Small standalone windows: the help sheet and log viewing.
local layout = require("ade.layout")
local log = require("ade.log")
local keymaps = require("ade.ui.keymaps")

local M = {}

---Header and footer of the help sheet. The key list in between is generated
---from the live `keymaps` configuration, so a rebound action never leaves the
---sheet describing the default.
local HELP_INTRO = { "# ade.nvim", "" }
local HELP_OUTRO = { "", "The panel hides without stopping the agent." }

---Width of the key column, so the descriptions line up whatever the keys are.
local HELP_KEY_COLUMN = 20

---Render the cheat sheet for a resolved `keymaps` table.
---@param keymaps_config table|nil
---@return string[]
function M.help_lines(keymaps_config)
  local lines = {}
  vim.list_extend(lines, HELP_INTRO)

  for _, view in ipairs({ "input", "chat" }) do
    local title = view == "input" and "Composer" or "Transcript"
    lines[#lines + 1] = title
    local entries = keymaps.help_entries(view, (keymaps_config or {})[view])
    for _, entry in ipairs(entries) do
      local keys = entry.keys
      if #keys < HELP_KEY_COLUMN then
        keys = keys .. string.rep(" ", HELP_KEY_COLUMN - #keys)
      end
      lines[#lines + 1] = "  " .. keys .. entry.desc
    end
    lines[#lines + 1] = ""
  end

  -- Drop the blank line the last view added before the footer.
  lines[#lines] = nil
  vim.list_extend(lines, HELP_OUTRO)
  return lines
end

---Open the keymap cheat sheet in a floating window.
---@param keymaps_config table|nil resolved `keymaps` configuration
function M.show_help(keymaps_config)
  local float = require("ade.ui.float")
  local highlights = require("ade.ui.highlights")
  local FHL = highlights.float
  local raw_lines = M.help_lines(keymaps_config)
  local width = math.min(72, math.max(46, vim.o.columns - 8))
  local builders = {}
  local ns = vim.api.nvim_create_namespace("ade_help")
  for _, line in ipairs(raw_lines) do
    local b = float.new_line()
    if line == "# ade.nvim" then
      float.add_chunk(b, "ade.nvim", FHL.query, 15)
    elseif line == "Composer" or line == "Transcript" then
      float.add_chunk(b, line, FHL.section, 15)
    elseif line:match("^  %S") then
      local keys, desc = line:match("^(  .-%s%s+)(.+)$")
      if keys and desc then
        float.add_chunk(b, keys, FHL.key, 12)
        float.add_chunk(b, desc, nil, 12)
      else
        float.add_chunk(b, line, nil, 12)
      end
    elseif line == "The panel hides without stopping the agent." then
      float.add_chunk(b, line, FHL.description, 12)
    else
      float.add_chunk(b, line, nil, 12)
    end
    builders[#builders + 1] = b
  end
  builders[#builders + 1] = float.rule(width)
  builders[#builders + 1] = float.footer({ { "q / Esc", "close" } }, width)

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].swapfile = false
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "ade_help"
  float.render_lines(buf, ns, builders)
  local height = math.min(#builders, vim.o.lines - 6)
  local win = vim.api.nvim_open_win(
    buf,
    true,
    float.win_config({
      title = "ade.nvim",
      width = width,
      height = height,
    })
  )
  float.style_window(win, { wrap = false })
  local function close()
    pcall(vim.api.nvim_win_close, win, true)
  end
  vim.keymap.set("n", "q", close, { buffer = buf, silent = true })
  vim.keymap.set("n", "<Esc>", close, { buffer = buf, silent = true })
end

---Open the log file in the last non-ADE window.
---@param notify fun(message: string, level: integer|nil)
function M.show_log(notify)
  local path = log.path()
  if vim.fn.filereadable(path) ~= 1 then
    notify("no log file yet at " .. path, vim.log.levels.INFO)
    return
  end
  local target = layout.saved_focus()
  if target and vim.api.nvim_win_is_valid(target) then
    vim.api.nvim_set_current_win(target)
  end
  vim.cmd.edit(vim.fn.fnameescape(path))
end

return M
