return function(t)
  local fuzzy = require("ade.ui.fuzzy")

  t.describe("fuzzy search engine", function()
    t.it("ranks consecutive and word-boundary matches above scattered matches case-insensitively", function()
      local items = {
        { id = "scattered", label = "antigravity · Code Helper And Next Gen Helper Engine" },
        { id = "exact_long", label = "opencode · Changhe / DeepSeek V4.1 Flash" },
        { id = "exact_short", label = "opencode · Changhe / GLM-5.4" },
      }
      local ranked = fuzzy.filter_builtin(items, "changhe", function(x)
        return x.label
      end)
      t.eq(3, #ranked)
      t.truthy(ranked[1].id == "exact_short" or ranked[1].id == "exact_long")
      t.eq("scattered", ranked[3].id, "scattered match must rank behind contiguous Changhe matches")

      -- Uppercase query produces the exact same ranking.
      local ranked_upper = fuzzy.filter_builtin(items, "CHANGHE", function(x)
        return x.label
      end)
      t.eq(ranked[1].id, ranked_upper[1].id)
      t.eq(ranked[3].id, ranked_upper[3].id)
    end)

    t.it("supports fzf extended search tokens (multi-word AND, exact, prefix, suffix, negate, OR)", function()
      local items = {
        "opencode Changhe / DeepSeek V4.1 Flash",
        "opencode Changhe / GLM-5.4",
        "codex GPT-5.4",
        "claude Claude Sonnet 4.6",
      }
      local id_fn = function(s)
        return s
      end

      -- Multi-token AND in any order.
      local flash = fuzzy.filter_builtin(items, "flash opencode", id_fn)
      t.eq(1, #flash)
      t.match("DeepSeek V4%.1 Flash", flash[1])

      -- Negation (!).
      local no_claude = fuzzy.filter_builtin(items, "!claude 5.4", id_fn)
      t.eq(2, #no_claude)
      for _, row in ipairs(no_claude) do
        t.falsy(row:find("claude", 1, true))
      end

      -- Exact substring ('), whole-word ('word'), prefix (^), suffix ($).
      t.eq(1, #fuzzy.filter(items, "'GLM-5.4", id_fn))
      t.eq(0, #fuzzy.filter(items, "'glm54", id_fn))
      t.eq(1, #fuzzy.filter(items, "'Flash'", id_fn))
      t.eq(0, #fuzzy.filter(items, "'Flas'", id_fn))
      t.eq(1, #fuzzy.filter(items, "^codex", id_fn))
      t.eq(1, #fuzzy.filter(items, "Flash$", id_fn))

      -- OR (|).
      local or_res = fuzzy.filter(items, "^codex | ^claude", id_fn)
      t.eq(2, #or_res)
    end)

    t.it("highlights contiguous word matches and UTF-8 Chinese byte ranges accurately", function()
      local line = "opencode · Changhe / DeepSeek"
      local ranges = fuzzy.highlight_ranges("changhe", line)
      t.eq(1, #ranges, "Changhe should be highlighted as one contiguous span, not scattered from opencode")
      t.eq("Changhe", line:sub(ranges[1].s + 1, ranges[1].e))

      local zh = "vim.tbl_flatten 弃用根源排查"
      local zh_ranges = fuzzy.highlight_ranges("排查", zh)
      t.eq(1, #zh_ranges)
      t.eq("排查", zh:sub(zh_ranges[1].s + 1, zh_ranges[1].e))

      local mixed = "插件 captcha_token 自动获取"
      local cap_ranges = fuzzy.highlight_ranges("cap", mixed)
      t.eq(1, #cap_ranges)
      t.eq("cap", mixed:sub(cap_ranges[1].s + 1, cap_ranges[1].e))
    end)

    t.it("supports incremental subset caching and locks float height while typing", function()
      local items = {
        { id = "1", text = "antigravity Orchestrator (Neon)" },
        { id = "2", text = "opencode Changhe / DeepSeek V4.1 Flash" },
        { id = "3", text = "opencode Changhe / GLM-5.4" },
      }
      local key_fn = function(x)
        return x.text
      end
      local cache = fuzzy.new_cache()
      local r1 = fuzzy.filter_cached(cache, items, "chan", key_fn)
      local r2 = fuzzy.filter_cached(cache, items, "changhe", key_fn)
      local r3 = fuzzy.filter_cached(cache, items, "changhe", key_fn)
      t.eq(3, #r1)
      t.eq("1", r1[3].id, "scattered c-h-a-n in Orchestrator (Neon) must rank last")
      t.eq(2, #r2)
      t.eq(r2, r3, "repeated identical query should return cached results")

      -- Model switcher height must stay locked while filtering so the float does not bounce.
      local Switcher = require("ade.ui.model_switcher")
      local models = {}
      for i = 1, 12 do
        models[i] = { id = "m" .. i, name = "Model " .. i }
      end
      models[13] = { id = "changhe/glm-5.4", name = "Changhe / GLM-5.4" }
      local handle = Switcher.open({
        current_agent = "opencode",
        current_model = "m1",
        agents = { { id = "opencode", available = true, current = true, models = models } },
        on_select = function() end,
      })
      t.cleanup(function()
        handle:close()
      end)
      local initial_height = vim.api.nvim_win_get_height(handle.win)
      for _, ch in ipairs(vim.fn.split("changhe", "\\zs")) do
        vim.api.nvim_feedkeys(ch, "x", false)
      end
      t.eq(initial_height, vim.api.nvim_win_get_height(handle.win), "float height must stay locked while typing")
    end)

    t.it("does not let hidden model descriptions pollute Models & Agents search", function()
      local Switcher = require("ade.ui.model_switcher")
      local handle = Switcher.open({
        current_agent = "opencode",
        current_model = "changhe/glm-5.4",
        agents = {
          {
            id = "antigravity",
            available = true,
            models = {
              {
                id = "orch-neon",
                name = "Orchestrator (Neon)",
                description = "Complex code changes with high efficiency",
              },
            },
          },
          {
            id = "opencode",
            available = true,
            current = true,
            models = {
              { id = "changhe/glm-5.4", name = "Changhe / GLM-5.4", description = "Flagship" },
            },
          },
        },
        on_select = function() end,
      })
      t.cleanup(function()
        handle:close()
      end)

      for _, ch in ipairs(vim.fn.split("changhe", "\\zs")) do
        vim.api.nvim_feedkeys(ch, "x", false)
      end
      local joined = table.concat(handle:lines(), "\n")
      t.truthy(joined:find("Changhe / GLM-5.4", 1, true), "Changhe model must appear")
      t.falsy(joined:find("Orchestrator (Neon)", 1, true), "description-only match must not appear")
    end)
  end)
end
