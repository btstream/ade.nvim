-- Per-agent MRU list of recently selected models.
--
-- Independent files per agent prevent two editors using different agents from
-- overwriting each other's history, and atomic renames keep records intact on
-- crashes.
local M = {}
local uv = vim.uv

M.DEFAULT_LIMIT = 5

---@return string
function M.dir()
  return vim.fn.stdpath("state") .. "/ade/recent_models"
end

---@param agent string
---@return string
local function path(agent)
  return M.dir() .. "/" .. vim.fn.sha256(vim.json.encode(agent)) .. ".json"
end

---@param list any
---@return string[]
local function sanitize(list)
  local out, seen = {}, {}
  if type(list) ~= "table" then
    return out
  end
  for _, value in ipairs(list) do
    if type(value) == "string" and value ~= "" and not seen[value] then
      seen[value] = true
      out[#out + 1] = value
    end
  end
  return out
end

---@param file string
---@return { agent: string, models: string[] }|nil
local function read(file)
  local fh = io.open(file, "rb")
  if not fh then
    return nil
  end
  local raw = fh:read(65537)
  fh:close()
  if raw and #raw <= 65536 then
    local ok, data = pcall(vim.json.decode, raw)
    if ok and type(data) == "table" and type(data.agent) == "string" and type(data.models) == "table" then
      return { agent = data.agent, models = sanitize(data.models) }
    end
  end
  return nil
end

---@param a string[]
---@param b string[]
---@return boolean
local function same_list(a, b)
  if #a ~= #b then
    return false
  end
  for i = 1, #a do
    if a[i] ~= b[i] then
      return false
    end
  end
  return true
end

---Return recently selected model IDs for `agent`, most recent first.
---@param agent string|nil
---@param limit integer|nil
---@return string[]
function M.get(agent, limit)
  if type(agent) ~= "string" or agent == "" then
    return {}
  end
  limit = limit == nil and M.DEFAULT_LIMIT or limit
  if type(limit) ~= "number" or limit <= 0 then
    return {}
  end
  local record = read(path(agent))
  if not record or record.agent ~= agent then
    return {}
  end
  local out = {}
  for i = 1, math.min(#record.models, math.floor(limit)) do
    out[i] = record.models[i]
  end
  return out
end

---Record `model_id` as the most recently selected model for `agent`.
---@param agent string|nil
---@param model_id string|nil
---@param limit integer|nil
function M.record(agent, model_id, limit)
  if type(agent) ~= "string" or agent == "" or type(model_id) ~= "string" or model_id == "" then
    return
  end
  limit = limit == nil and M.DEFAULT_LIMIT or limit
  if type(limit) ~= "number" or limit <= 0 then
    return
  end
  local cap = math.floor(limit)
  local file = path(agent)
  local existing_record = read(file)
  local existing = existing_record and existing_record.agent == agent and existing_record.models or {}

  local next_models = { model_id }
  for _, value in ipairs(existing) do
    if #next_models >= cap then
      break
    end
    if value ~= model_id then
      next_models[#next_models + 1] = value
    end
  end

  if same_list(existing, next_models) then
    return
  end

  pcall(vim.fn.mkdir, M.dir(), "p", 448)
  local data = vim.json.encode({ agent = agent, models = next_models })
  local fd, tmp = uv.fs_mkstemp(file .. ".XXXXXX")
  if fd then
    local wrote = uv.fs_write(fd, data, 0)
    local closed = uv.fs_close(fd)
    if wrote == #data and closed and uv.fs_rename(tmp, file) then
      return
    end
    uv.fs_unlink(tmp)
  end
  require("ade.log").warn("unable to save recent models for %s", agent)
end

return M
