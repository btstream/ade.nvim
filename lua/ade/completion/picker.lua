-- Explicit file selection complements the inline completion menu. Tools only
-- select a path; accepting inserts a mention, never opens a file or sends text.
local core = require("ade.completion")
local files = require("ade.completion.files")
local mentions = require("ade.completion.mentions")
local M = {}
local pending = {}

local function select_paths(paths, accept)
  local items = {}
  for _, path in ipairs(paths) do
    local label = mentions.encode(path):sub(2)
    items[#items + 1] = {
      label = label,
      value = path,
    }
  end
  require("ade.ui.picker").select({
    title = "Insert @file",
    items = items,
    filter = true,
    on_choice = function(value)
      accept(value)
    end,
    on_cancel = function()
      accept(nil)
    end,
  })
end

function M.open(buf, win, opts)
  opts = opts or {}
  local binding = core.binding(buf)
  if not binding or not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_buf(win) ~= buf then
    return
  end
  if pending[buf] then
    pending[buf]()
  end
  local session, tick = binding.getter(), vim.api.nvim_buf_get_changedtick(buf)
  local cwd = core.cwd(binding, session)
  local cursor = vim.api.nvim_win_get_cursor(win)
  local row, col = cursor[1] - 1, cursor[2]
  local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
  local query = core.context(line, col)
  if not query or query.kind ~= "file" then
    query = { first = col, last = col }
  end
  local cancelled, unsubscribe, cancel = false, nil, nil
  cancel = function()
    cancelled = true
    if unsubscribe then
      unsubscribe()
    end
    if pending[buf] == cancel then
      pending[buf] = nil
    end
    binding.requests[cancel] = nil
  end
  pending[buf], binding.requests[cancel] = cancel, "picker"
  local function fresh()
    local current = binding.getter()
    return not cancelled
      and core.binding(buf) == binding
      and core.available(buf)
      and vim.api.nvim_buf_is_valid(buf)
      and vim.api.nvim_win_is_valid(win)
      and vim.api.nvim_win_get_buf(win) == buf
      and vim.api.nvim_win_get_cursor(win)[1] == cursor[1]
      and vim.api.nvim_win_get_cursor(win)[2] == cursor[2]
      and vim.api.nvim_buf_get_changedtick(buf) == tick
      and current == session
      and core.cwd(binding, current) == cwd
  end
  local function accept(path)
    vim.schedule(function()
      if type(path) ~= "string" or path == "" or not fresh() then
        cancel()
        return
      end
      local before, after = line:sub(query.first, query.first), line:sub(query.last + 1, query.last + 1)
      local prefix = query.first > 0 and not before:match("[%s%(%[{]") and " " or ""
      local suffix = after == "" or not after:match("%s")
      local inserted = prefix .. mentions.encode(path) .. (suffix and " " or "")
      vim.api.nvim_buf_set_text(buf, row, query.first, row, query.last, { inserted })
      vim.api.nvim_set_current_win(win)
      vim.api.nvim_win_set_cursor(win, { row + 1, query.first + #inserted })
      vim.cmd("startinsert")
      cancel()
    end)
  end
  unsubscribe = files.list(cwd, binding.config.completion.files, function(paths, err, root)
    if not fresh() then
      cancel()
      return
    end
    if err then
      cancel()
      vim.notify("ade.nvim: " .. err, vim.log.levels.WARN)
      return
    end
    -- Once discovery is done the picker owns its own paths, not a reference to
    -- the cache entry (which may subsequently be evicted by another project).
    if unsubscribe then
      unsubscribe()
      unsubscribe = nil
    end
    local relative, index = {}, 1
    local function build()
      if not fresh() then
        cancel()
        return
      end
      for _ = 1, 256 do
        local path = paths[index]
        if not path then
          local ok, problem = pcall(function()
            if opts.select then
              opts.select(relative, accept)
            else
              select_paths(relative, accept)
            end
          end)
          if not ok then
            cancel()
            vim.notify("ade.nvim: file picker failed: " .. tostring(problem), vim.log.levels.WARN)
          end
          return
        end
        relative[#relative + 1] = root == cwd and path or files.relative(root .. "/" .. path, cwd)
        index = index + 1
      end
      vim.schedule(build)
    end
    build()
  end)
  return cancel
end

return M
