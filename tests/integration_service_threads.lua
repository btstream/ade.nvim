-- Live integration: shared threads through the REAL Rust nvim_ade_server.
--
--   ADE_TEST_SERVICE_BIN=$PWD/service/target/debug/nvim_ade_server \
--     nvim --headless -u tests/minimal_init.lua -l tests/integration_service_threads.lua
--
-- The script drives the plugin exactly as a person would (ade.open, :Ade new,
-- controller.submit, in-chat agent switches) against two ACP agent fixtures and
-- verifies the real handoff compiler, SQLite thread store, thread.open replay
-- and agent.list bindings.
local root = vim.fn.fnamemodify(vim.fn.getcwd(), ":p")

local service_bin = os.getenv("ADE_TEST_SERVICE_BIN")
if not service_bin or service_bin == "" then
  service_bin = root .. "service/target/debug/nvim_ade_server"
end
if vim.fn.executable(service_bin) ~= 1 and vim.fn.filereadable(service_bin) ~= 1 then
  io.write("SKIP: no service binary (set ADE_TEST_SERVICE_BIN or build service/)\n")
  vim.cmd("qa!")
  return
end

-- Keep the Unix socket path well under Linux's 108-byte SUN_LEN.
local isolated = string.format("/tmp/ade-e2e-th-%d", vim.uv.os_getpid())
vim.fn.delete(isolated, "rf")
local server_dir = isolated .. "/s"
local work = isolated .. "/work"
vim.env.NVIM_ADE_SERVER_DIR = server_dir
vim.env.XDG_DATA_HOME = isolated .. "/data"
vim.env.XDG_STATE_HOME = isolated .. "/state"
vim.env.XDG_CACHE_HOME = isolated .. "/cache"
for _, dir in ipairs({
  server_dir,
  work,
  vim.env.XDG_DATA_HOME,
  vim.env.XDG_STATE_HOME,
  vim.env.XDG_CACHE_HOME,
}) do
  vim.fn.mkdir(dir, "p", 448)
end
vim.api.nvim_create_autocmd("VimLeave", {
  callback = function()
    pcall(vim.fn.delete, isolated, "rf")
  end,
})

local ade = require("ade")
local controller = require("ade.controller")
local ServiceModels = require("ade.service.models")
local last_sessions = require("ade.storage.last_sessions")
local ui_blocks = require("ade.ui.blocks")
local icons = require("ade.ui.icons")

local agent_script = root .. "tests/threads_e2e_agent.py"
local log_path = isolated .. "/agent.log"
local service_connection = require("ade.service.connection")

local failures = {}
local function check(name, fn)
  local ok, err = pcall(fn)
  if ok then
    io.write("ok   " .. name .. "\n")
  else
    failures[#failures + 1] = name .. ": " .. tostring(err)
    io.write("FAIL " .. name .. "\n")
  end
end

local function wait(cond, timeout, label)
  if not vim.wait(timeout or 15000, cond, 20) then
    error("timed out: " .. (label or "condition"), 2)
  end
end

local function connection()
  return service_connection.shared()
end

local function service_request(method, params, timeout)
  local done, ok, value = false, false, nil
  connection():request(method, params or {}, function(result_ok, result_value)
    done, ok, value = true, result_ok, result_value
  end)
  if not vim.wait(timeout or 15000, function()
    return done
  end, 20) then
    error("timed out waiting for " .. method, 2)
  end
  assert(ok, method .. " failed: " .. vim.inspect(value))
  return value
end

local function log_events()
  local out = {}
  local fh = io.open(log_path, "rb")
  if not fh then
    return out
  end
  for line in fh:lines() do
    if line ~= "" then
      local ok, value = pcall(vim.json.decode, line)
      if ok and type(value) == "table" then
        out[#out + 1] = value
      end
    end
  end
  fh:close()
  return out
end

local function events_for(name, event)
  local out = {}
  for _, item in ipairs(log_events()) do
    if item.agent_name == name and item.event == event then
      out[#out + 1] = item
    end
  end
  return out
end

local function prompt_text(event)
  local parts = {}
  for _, block in ipairs(event.blocks or {}) do
    if type(block) == "table" and type(block.text) == "string" then
      parts[#parts + 1] = block.text
    end
  end
  return table.concat(parts, "\n---\n")
end

local function block_texts(session)
  local users, agents = {}, {}
  for _, block in ipairs(session.blocks or {}) do
    if block.kind == "user" then
      users[#users + 1] = block
    elseif block.kind == "agent" then
      agents[#agents + 1] = block
    end
  end
  return users, agents
end

local function has_agent_text(session, needle)
  local _, agents = block_texts(session)
  for _, block in ipairs(agents) do
    if type(block.text) == "string" and block.text:find(needle, 1, true) then
      return true
    end
  end
  return false
end

local function wait_idle_with_agent(session, needle)
  wait(function()
    return session.status == "idle" and has_agent_text(session, needle)
  end, 25000, "agent reply " .. tostring(needle))
end

local setup_opts = {
  backend = "service",
  service = {
    path = service_bin,
    keep_alive = true,
    idle_timeout = 60,
    restore_on_restart = true,
  },
  cwd = work,
  agent = "alpha",
  agents = {
    alpha = {
      command = "python3",
      args = { agent_script },
      env = {
        THREADS_AGENT_LOG = log_path,
        THREADS_AGENT_NAME = "alpha",
        THREADS_AGENT_SESSION = "alpha-sess",
      },
    },
    beta = {
      command = "python3",
      args = { agent_script },
      env = {
        THREADS_AGENT_LOG = log_path,
        THREADS_AGENT_NAME = "beta",
        THREADS_AGENT_SESSION = "beta-sess",
      },
    },
  },
  ui = {},
  layout = { input_height = 6 },
}

ade.setup(setup_opts)
local st = controller.state()

local thread_id = nil
local blocks_before_beta = nil
local blocks_before_alpha = nil

check("models.refresh and models.cached return real controls for alpha and beta", function()
  local cfg = st.config
  local ids, params = ServiceModels.resolve_agents(cfg, work, {
    executable = function(command)
      return command == "python3"
    end,
  })
  local names = {}
  for _, item in ipairs(params) do
    names[item.agent] = true
  end
  assert(names.alpha and names.beta, "expected alpha and beta launch entries, got " .. vim.inspect(ids))

  local done, ok, value = false, false, nil
  ServiceModels.refresh(connection(), params, function(result_ok, result_value)
    done, ok, value = true, result_ok, result_value
  end, { force_probe = true, timeout_ms = 20000 })
  wait(function()
    return done
  end, 30000, "models.refresh")
  assert(ok, "models.refresh failed: " .. vim.inspect(value))
  for _, name in ipairs({ "alpha", "beta" }) do
    local result = type(value.agents) == "table" and value.agents[name] or nil
    assert(result and result.ok == true, name .. " refresh failed: " .. vim.inspect(result))
  end

  local cached = service_request("models.cached", {})
  for _, name in ipairs({ "alpha", "beta" }) do
    local entry = type(cached.agents) == "table" and cached.agents[name] or nil
    assert(type(entry) == "table", name .. " missing from models.cached")
    assert(type(entry.config_options) == "table" and #entry.config_options > 0, vim.inspect(entry))
    local seen = {}
    for _, option in ipairs(entry.config_options) do
      seen[option.id or option.category] = true
    end
    assert(seen.model and seen.thinking, name .. " controls in cached entry: " .. vim.inspect(entry.config_options))
    assert(type(entry.modes) == "table" and entry.modes.currentModeId == "build", name .. " modes missing")
  end
end)

ade.open()

check("ade.open starts in a Draft Thread with an empty thread.list", function()
  wait(function()
    return st.conn.phase == "ready" and st.sess.current ~= nil
  end, 30000, "panel ready")
  local session = st.sess.current
  assert(session.draft_thread == true, "expected a Draft Thread, got " .. tostring(session.id))
  assert(tostring(session.id):match("^draft%-") ~= nil, "expected draft id, got " .. tostring(session.id))
  local listed = service_request("thread.list", { cwd = work })
  assert(type(listed.threads) == "table" and #listed.threads == 0, vim.inspect(listed))
end)

check("Turn 1 creates a persisted th_* thread and writes threads.sqlite3", function()
  local session = st.sess.current
  controller.submit("first question", {})
  wait(function()
    local current = st.sess.current
    return current
      and type(current.thread_id) == "string"
      and current.thread_id:match("^th_") ~= nil
      and current.status == "idle"
      and has_agent_text(current, "alpha reply 1")
  end, 30000, "Turn 1")
  thread_id = session.thread_id
  wait(function()
    local ok, listed = pcall(service_request, "thread.list", { cwd = work })
    if not ok then
      return false
    end
    for _, thread in ipairs(listed.threads or {}) do
      if thread.thread_id == thread_id then
        return true
      end
    end
    return false
  end, 10000, "thread.list contains the new thread")
  local db = vim.env.NVIM_ADE_SERVER_DIR .. "/threads.sqlite3"
  assert(vim.fn.filereadable(db) == 1, "threads.sqlite3 was not written at " .. db)
  assert(last_sessions.get("alpha", work) == thread_id, "Turn 1 must save the promoted thread id")
  local users, agents = block_texts(session)
  assert(#users == 1 and users[1].text == "first question", vim.inspect(users))
  assert(#agents == 1 and agents[1].agent_name == "alpha", vim.inspect(agents))
end)

check("switching to beta keeps Turn 1 intact and shows pending_handoff", function()
  local session = st.sess.current
  blocks_before_beta = #session.blocks
  assert(st.view.threads:switch_agent("beta", { model = "m2", thinking = "high" }))
  wait(function()
    local current = st.sess.current
    return current and current.agent_name == "beta" and current.pending_handoff ~= nil
  end, 15000, "switch to beta")
  assert(#session.blocks == blocks_before_beta, "switching agents must not rewrite Turn 1 blocks")
  assert((session.pending_handoff.turn_count or 0) >= 1, vim.inspect(session.pending_handoff))
end)

check("Turn 2 sends a full handoff, suppresses the echo and orders live blocks", function()
  local session = st.sess.current
  controller.submit("second question", {})
  wait_idle_with_agent(session, "beta reply 1")
  local prompts = events_for("beta", "prompt")
  assert(#prompts >= 1, "beta never received a prompt")
  local prompt = prompts[#prompts]
  local text = prompt_text(prompt)
  assert(text:find("<shared_conversation_handoff", 1, true), "missing handoff header: " .. text)
  assert(text:find('mode="full"', 1, true), "expected full handoff: " .. text)
  assert(text:find("first question", 1, true), "full handoff must include Turn 1: " .. text)
  assert(prompt.text == "second question", "user prompt should follow the handoff: " .. tostring(prompt.text))

  local users, agents = block_texts(session)
  assert(#users == 2, "echoed user message must be suppressed: " .. vim.inspect(vim.tbl_map(function(b)
    return b.text
  end, users)))
  assert(users[1].text == "first question" and users[2].text == "second question", vim.inspect(users))
  assert(#agents == 2, vim.inspect(agents))
  assert(agents[1].agent_name == "alpha" and agents[1].text:find("alpha reply 1", 1, true))
  assert(agents[2].agent_name == "beta" and agents[2].text:find("beta reply 1", 1, true))

  local user_index
  for index, block in ipairs(session.blocks) do
    if block.kind == "user" and block.text == "second question" then
      user_index = index
    end
  end
  assert(user_index and user_index >= 3, "second user block missing")
  assert(session.blocks[user_index - 2].kind == "agent_switch", vim.inspect(session.blocks[user_index - 2]))
  assert(session.blocks[user_index - 1].kind == "handoff", vim.inspect(session.blocks[user_index - 1]))
  assert(session.blocks[user_index + 1].kind == "agent", vim.inspect(session.blocks[user_index + 1]))

  local ctx = {
    icons = icons.get(false),
    width = 80,
    show_thoughts = false,
    thoughts = st.config.ui.thoughts,
    diff = st.config.ui.diff,
    icon_overrides = {},
    show_speakers = true,
    lazy_syntax = false,
  }
  local alpha_text = table.concat(
    vim.tbl_map(function(line)
      return line.text
    end, ui_blocks.render_block(agents[1], ctx)),
    "\n"
  )
  local beta_text = table.concat(
    vim.tbl_map(function(line)
      return line.text
    end, ui_blocks.render_block(agents[2], ctx)),
    "\n"
  )
  assert(alpha_text:find("alpha", 1, true), "alpha speaker header missing: " .. alpha_text)
  assert(beta_text:find("beta", 1, true), "beta speaker header missing: " .. beta_text)
end)

check("switching back to alpha reuses its session with a delta handoff", function()
  local session = st.sess.current
  blocks_before_alpha = #session.blocks
  assert(st.view.threads:switch_agent("alpha", { model = "m1", thinking = "low" }))
  wait(function()
    local current = st.sess.current
    return current and current.agent_name == "alpha" and current.pending_handoff ~= nil
  end, 15000, "switch back to alpha")
  assert(#session.blocks == blocks_before_alpha, "switching back must not rewrite the transcript")

  controller.submit("third question", {})
  wait_idle_with_agent(session, "alpha reply 2")
  local prompts = events_for("alpha", "prompt")
  assert(#prompts == 2, "expected two alpha prompts, got " .. #prompts)
  local first, third = prompts[1], prompts[2]
  assert(
    third.sessionId == first.sessionId,
    "alpha session was not reused: " .. tostring(first.sessionId) .. " vs " .. tostring(third.sessionId)
  )
  local text = prompt_text(third)
  assert(text:find("<shared_conversation_handoff", 1, true), "missing delta handoff header: " .. text)
  assert(text:find('mode="delta"', 1, true), "expected delta handoff: " .. text)
  assert(text:find('synced_turns="2..2"', 1, true), "expected turns 2..2: " .. text)
  assert(text:find("second question", 1, true), "delta must include Turn 2: " .. text)
  assert(text:find("beta reply 1", 1, true), "delta must include Turn 2 reply: " .. text)
  assert(not text:find("first question", 1, true), "delta must not include Turn 1: " .. text)
  assert(not text:find("alpha reply 1", 1, true), "delta must not include Turn 1 reply: " .. text)

  local users, agents = block_texts(session)
  assert(
    #users == 3,
    vim.inspect(vim.tbl_map(function(b)
      return b.text
    end, users))
  )
  assert(users[3].text == "third question", vim.inspect(users))
  assert(#agents == 3, vim.inspect(agents))
  assert(agents[3].agent_name == "alpha" and agents[3].text:find("alpha reply 2", 1, true))
end)

check("agent.list exposes the thread binding on its instance", function()
  local listed = service_request("agent.list", {})
  local found = false
  for _, instance in ipairs(listed.instances or {}) do
    for _, id in ipairs(instance.threads or {}) do
      if id == thread_id then
        found = true
      end
    end
  end
  assert(found, "agent.list did not report " .. tostring(thread_id) .. ": " .. vim.inspect(listed))
end)

check(":Ade new starts a fresh Draft Thread and thread.open replays all three turns", function()
  if vim.fn.exists(":Ade") == 0 then
    vim.cmd("runtime plugin/ade.lua")
  end
  vim.cmd("Ade new")
  wait(function()
    local current = st.sess.current
    return current and current.draft_thread == true and current.thread_id == nil
  end, 10000, "fresh Draft Thread from :Ade new")
  local draft = st.sess.current
  assert(tostring(draft.id):match("^draft%-") ~= nil, "expected a draft id: " .. tostring(draft.id))
  assert(#draft.blocks == 0, "new draft should start empty")
  assert(last_sessions.get("alpha", work) == thread_id, "a Draft Thread must not overwrite the saved thread id")

  local done, opened_ok, opened_session = false, false, nil
  assert(st.view.threads:open_thread(thread_id, { cwd = work }, function(ok, value)
    done, opened_ok, opened_session = true, ok, value
  end))
  wait(function()
    return done
  end, 15000, "thread.open replay")
  assert(opened_ok and type(opened_session) == "table", "open_thread failed")
  wait(function()
    local current = st.sess.current
    return current and current.thread_id == thread_id and current.status == "idle"
  end, 10000, "reopened thread is current")

  local session = st.sess.current
  local users, agents = block_texts(session)
  assert(#users == 3, "expected three clean user blocks, got " .. #users .. ": " .. vim.inspect(vim.tbl_map(function(b)
    return b.text
  end, users)))
  assert(
    users[1].text == "first question" and users[2].text == "second question" and users[3].text == "third question",
    vim.inspect(users)
  )
  for index, user in ipairs(users) do
    assert(
      type(user.message_id) == "string" and user.message_id:match("^ade%-thread%-") ~= nil,
      "user block " .. index .. " lost its synthetic ade-thread-* message id: " .. tostring(user.message_id)
    )
  end
  assert(#agents == 3, "expected three agent blocks, got " .. #agents)
  assert(agents[1].agent_name == "alpha" and agents[1].text:find("alpha reply 1", 1, true))
  assert(agents[2].agent_name == "beta" and agents[2].text:find("beta reply 1", 1, true))
  assert(agents[3].agent_name == "alpha" and agents[3].text:find("alpha reply 2", 1, true))
  for _, block in ipairs(session.blocks or {}) do
    if type(block.text) == "string" then
      assert(not block.text:find("ECHOED:", 1, true), "live echo leaked into replay: " .. block.text)
    end
  end
end)

-- Clean up: stop the real service and delete the isolated tree.
pcall(function()
  connection():close("integration complete")
end)
pcall(function()
  require("ade.service.commands").stop({ notify = function() end, timeout = 5000 })
end)
vim.wait(200, function()
  return false
end)

if #failures > 0 then
  io.write("\n" .. #failures .. " service thread integration failures:\n")
  for _, failure in ipairs(failures) do
    io.write("  - " .. failure .. "\n")
  end
  vim.cmd("cq 1")
else
  io.write("\nall service thread integration checks passed\n")
  vim.cmd("qa!")
end
