return function(t)
  local recent_models = require("ade.storage.recent_models")
  local config = require("ade.config")

  local function with_temp_dir(fn)
    local original_dir = recent_models.dir
    local dir = string.format("/tmp/opencode/ade-recent-models-%d-%d", vim.uv.os_getpid(), math.random(1, 1000000))
    recent_models.dir = function()
      return dir
    end
    local ok, err = pcall(fn, dir)
    recent_models.dir = original_dir
    pcall(vim.fn.delete, dir, "rf")
    if not ok then
      error(err, 0)
    end
  end

  t.describe("recent models storage", function()
    t.it("records models in MRU order, deduplicates, and caps to limit", function()
      with_temp_dir(function()
        t.eq({}, recent_models.get("opencode"))
        recent_models.record("opencode", "m1", 3)
        recent_models.record("opencode", "m2", 3)
        recent_models.record("opencode", "m3", 3)
        t.eq({ "m3", "m2", "m1" }, recent_models.get("opencode", 3))

        -- Re-selecting an existing model moves it to the front without duplication.
        recent_models.record("opencode", "m1", 3)
        t.eq({ "m1", "m3", "m2" }, recent_models.get("opencode", 3))

        -- Exceeding the cap drops the oldest entry.
        recent_models.record("opencode", "m4", 3)
        t.eq({ "m4", "m1", "m3" }, recent_models.get("opencode", 3))

        -- Reading with a smaller limit truncates the returned slice.
        t.eq({ "m4", "m1" }, recent_models.get("opencode", 2))
      end)
    end)

    t.it("isolates history per agent", function()
      with_temp_dir(function()
        recent_models.record("opencode", "github-copilot/gpt-5", 5)
        recent_models.record("claude", "claude-sonnet-4", 5)
        t.eq({ "github-copilot/gpt-5" }, recent_models.get("opencode", 5))
        t.eq({ "claude-sonnet-4" }, recent_models.get("claude", 5))
        t.eq({}, recent_models.get("codex", 5))
      end)
    end)

    t.it("ignores invalid inputs, limit 0, and corrupted JSON files", function()
      with_temp_dir(function(dir)
        recent_models.record("", "m1", 5)
        recent_models.record("opencode", "", 5)
        recent_models.record("opencode", "m1", 0)
        t.eq({}, recent_models.get("opencode", 5))
        t.eq({}, recent_models.get("opencode", 0))

        vim.fn.mkdir(dir, "p")
        local file = dir .. "/" .. vim.fn.sha256(vim.json.encode("opencode")) .. ".json"
        local fh = assert(io.open(file, "wb"))
        fh:write("{not valid json")
        fh:close()
        t.eq({}, recent_models.get("opencode", 5))

        -- Writing recovers cleanly from a corrupted file.
        recent_models.record("opencode", "m2", 5)
        t.eq({ "m2" }, recent_models.get("opencode", 5))
      end)
    end)

    t.it("validates ui.recent_models in config", function()
      t.eq(5, config.defaults.ui.recent_models)
      local valid = config.validate(config.merge(config.defaults, { ui = { recent_models = 0 } }))
      t.eq(0, valid.ui.recent_models)
      t.raises(function()
        config.validate(config.merge(config.defaults, { ui = { recent_models = -1 } }))
      end, "ui.recent_models")
      t.raises(function()
        config.validate(config.merge(config.defaults, { ui = { recent_models = 2.5 } }))
      end, "ui.recent_models must be an integer")
    end)
  end)
end
