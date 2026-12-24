-- Tests for local usage monitoring: storage ledger, pricing estimation,
-- turn capture, toolbar threshold warnings, and `:Ade usage` dashboard UI.
return function(t)
  local Config = require("ade.config")
  local storage = require("ade.storage.usage")
  local Usage = require("ade.app.usage")
  local usage_ui = require("ade.ui.usage")
  local toolbar = require("ade.ui.toolbar")
  local icons = require("ade.ui.icons")
  local providers = require("ade.usage.providers")
  local agy_provider = require("ade.usage.providers.antigravity")
  local codex_provider = require("ade.usage.providers.codex")
  local opencode_go_provider = require("ade.usage.providers.opencode_go")
  local opencode_provider = require("ade.usage.providers.opencode")

  local function with_temp_usage_dir(fn)
    local orig = storage.dir
    local dir = vim.fn.tempname()
    storage.dir = function()
      return dir
    end
    local ok, err = pcall(fn, dir)
    storage.dir = orig
    pcall(vim.fn.delete, dir, "rf")
    if not ok then
      error(err, 0)
    end
  end

  t.describe("usage storage and pricing", function()
    t.it("matches exact and longest-substring model pricing and estimates USD cost", function()
      local pricing = Config.defaults.usage.pricing
      -- OpenAI convention: cached_read <= input_tokens (uncached = input - cached_read)
      local est_oai = storage.estimate_cost("gpt-5.4", {
        input_tokens = 1000000,
        cached_read_tokens = 500000,
        output_tokens = 100000,
      }, pricing)
      t.truthy(est_oai)
      t.eq(true, est_oai.estimated)
      t.eq("USD", est_oai.currency)
      -- 0.5M * 2.5 + 0.5M * 0.25 + 0.1M * 10 = 1.25 + 0.125 + 1.0 = 2.375
      t.truthy(math.abs(est_oai.amount - 2.375) < 1e-6, "got " .. tostring(est_oai.amount))

      -- Anthropic convention: cached_read > input_tokens (input is already uncached)
      local est_claude = storage.estimate_cost("claude-sonnet-4-5", {
        input_tokens = 100000,
        cached_read_tokens = 1000000,
        output_tokens = 100000,
      }, pricing)
      t.truthy(est_claude)
      -- 0.1M * 3 + 1.0M * 0.3 + 0.1M * 15 = 0.3 + 0.3 + 1.5 = 2.1
      t.truthy(math.abs(est_claude.amount - 2.1) < 1e-6, "got " .. tostring(est_claude.amount))

      -- Unknown model yields nil
      t.eq(nil, storage.estimate_cost("mystery-local-model", { input_tokens = 1000, output_tokens = 500 }, pricing))
    end)

    t.it("persists monthly JSONL records, filters ranges, aggregates and exports JSON", function()
      with_temp_usage_dir(function(dir)
        local now_ts = os.time({ year = 2026, month = 12, day = 24, hour = 14, min = 0, sec = 0 })
        t.truthy(storage.append({
          ts = now_ts - 2 * 86400,
          session_id = "s1",
          agent = "claude",
          model = "claude-sonnet-4-5",
          cwd = "/proj/a",
          turn = 1,
          input_tokens = 20000,
          cached_read_tokens = 15000,
          output_tokens = 4000,
          cost_amount = 0.12,
          cost_currency = "USD",
          cost_estimated = false,
        }))
        t.truthy(storage.append({
          ts = now_ts - 3600,
          session_id = "s2",
          agent = "codex",
          model = "gpt-5.4",
          cwd = "/proj/b",
          turn = 2,
          input_tokens = 10000,
          cached_read_tokens = 5000,
          output_tokens = 2000,
          cost_amount = 0.04,
          cost_currency = "USD",
          cost_estimated = true,
        }))
        -- Corrupt line must be skipped cleanly.
        local fh = io.open(dir .. "/2026-12.jsonl", "ab")
        fh:write("{bad json\n")
        fh:close()

        local week = storage.read_range(now_ts - 6 * 86400, now_ts)
        t.eq(2, #week)
        local summary = storage.summarize(week, { range = "7d", now_ts = now_ts })
        t.eq(2, summary.totals.turns)
        t.eq(2, summary.totals.sessions)
        t.eq(2, summary.totals.agents_count)
        t.eq(true, summary.totals.has_estimated)
        t.truthy(math.abs(summary.totals.cost_amount - 0.16) < 1e-6)
        t.eq("claude", summary.by_agent[1].key)
        t.eq(75, summary.by_agent[1].pct)
        t.eq("claude-sonnet-4-5", summary.by_model[1].key)
        t.eq("/proj/a", summary.by_project[1].key)
        t.eq(7, #summary.trend)
        t.eq("Today", summary.trend[7].label)

        local exported, err = storage.export_json(summary, week, dir .. "/out.json")
        t.eq(nil, err)
        t.eq(dir .. "/out.json", exported)
        local raw = table.concat(vim.fn.readfile(exported), "\n")
        local parsed = vim.json.decode(raw)
        t.eq(2, #parsed.records)
        t.eq(2, parsed.summary.totals.turns)
      end)
    end)

    t.it("prunes monthly JSONL files older than retention_days", function()
      with_temp_usage_dir(function(dir)
        vim.fn.mkdir(dir, "p")
        local old_file = dir .. "/2025-01.jsonl"
        local cur_file = dir .. "/2026-12.jsonl"
        vim.fn.writefile({ "{}" }, old_file)
        vim.fn.writefile({ "{}" }, cur_file)
        local now_ts = os.time({ year = 2026, month = 12, day = 24, hour = 12, min = 0, sec = 0 })
        storage.prune(90, now_ts)
        t.eq(0, vim.fn.filereadable(old_file))
        t.eq(1, vim.fn.filereadable(cur_file))
      end)
    end)
  end)

  t.describe("usage service capture", function()
    t.it("deduplicates cumulative session cost and estimates when cost is omitted", function()
      with_temp_usage_dir(function()
        local cfg = Config.validate(Config.merge(Config.defaults, {}))
        local session = {
          id = "sess-1",
          agent = "claude",
          model = "claude-sonnet-4-5",
          cwd = "/proj/demo",
          turn = 1,
          usage = { used = 25000, size = 200000, cost = { amount = 0.05, currency = "USD" } },
          usage_history = {},
        }
        local svc = Usage.new({
          state = function()
            return { sess = { current = session } }
          end,
          config = function()
            return cfg
          end,
          notify = function() end,
          presenter = {
            icons = icons.get,
            open_usage = function(snap)
              return {
                snap = snap,
                is_open = function()
                  return false
                end,
              }
            end,
          },
          now = function()
            return 1798080000
          end,
        })

        local r1 = svc:record_turn(session, 1, {
          usage = { inputTokens = 10000, outputTokens = 2000, cachedReadTokens = 6000 },
        })
        t.truthy(r1)
        t.truthy(math.abs(r1.cost_amount - 0.05) < 1e-6)
        t.eq(false, r1.cost_estimated)

        -- Second turn reports cumulative session cost 0.09 -> delta must be 0.04.
        session.usage.cost = { amount = 0.09, currency = "USD" }
        session.usage.used = 40000
        local r2 = svc:record_turn(session, 2, {
          usage = { input_tokens = 12000, output_tokens = 1500 },
        })
        t.truthy(r2)
        t.truthy(math.abs(r2.cost_amount - 0.04) < 1e-6)
        t.eq(2, #session.usage_history)

        -- Session without reported cost falls back to local estimation (`~`).
        local est_sess = {
          id = "sess-2",
          agent = "codex",
          model = "gpt-5.4",
          cwd = "/proj/demo",
          turn = 1,
          usage = { used = 50000, size = 200000 },
          usage_history = {},
        }
        local r3 = svc:record_turn(est_sess, 1, {
          usage = { inputTokens = 100000, outputTokens = 20000 },
        })
        t.truthy(r3)
        t.eq(true, r3.cost_estimated)
        t.truthy(r3.cost_amount > 0)
        t.truthy(est_sess.usage.estimated_cost and est_sess.usage.estimated_cost.amount > 0)
      end)
    end)
  end)

  t.describe("toolbar usage monitor", function()
    t.it("highlights context thresholds, displays estimated cost and links AdePickUsage", function()
      local cfg = Config.validate(Config.merge(Config.defaults, {}))
      t.eq(true, cfg.ui.toolbar.show_usage)

      local base = {
        mode = "build",
        model = "Model",
        status = "idle",
        icons = false,
        show_usage = true,
        usage_warn_pct = 70,
        usage_critical_pct = 90,
        toolbar = cfg.ui.toolbar,
      }

      local ok_bar = toolbar.render(
        vim.tbl_extend("force", base, {
          usage = {
            used = 76000,
            size = 200000,
            estimated_cost = { amount = 0.14, currency = "USD", estimated = true },
          },
        }),
        100
      )
      t.truthy(ok_bar:find("Ctx 38%% %(76.0k/200.0k%)", 1) or ok_bar:find("Ctx 38", 1, true), ok_bar)
      t.truthy(ok_bar:find("~$0.14", 1, true), ok_bar)
      t.truthy(ok_bar:find("AdePickUsage", 1, true), ok_bar)
      t.truthy(ok_bar:find("AdeToolbarMuted", 1, true), ok_bar)

      local warn_bar = toolbar.render(
        vim.tbl_extend("force", base, {
          usage = { used = 156000, size = 200000, cost = { amount = 0.42, currency = "USD" } },
        }),
        100
      )
      t.truthy(warn_bar:find("AdeToolbarUsageWarn", 1, true), warn_bar)
      t.truthy(warn_bar:find("$0.42", 1, true), warn_bar)

      local crit_bar = toolbar.render(
        vim.tbl_extend("force", base, {
          usage = { used = 186000, size = 200000 },
        }),
        100
      )
      t.truthy(crit_bar:find("AdeToolbarUsageCritical", 1, true), crit_bar)
      t.truthy(crit_bar:find("⚠", 1, true), crit_bar)
    end)
  end)

  t.describe("provider usage adapters and TTL cache", function()
    t.it("parses agy usage --json quotas, UTC reset timestamps and countdowns", function()
      local raw = vim.json.encode({
        status = "SUCCESS",
        command = {
          name = "usage",
          data = {
            groups = {
              {
                name = "Gemini Models",
                buckets = {
                  {
                    id = "gemini-weekly",
                    name = "Weekly Limit Remaining",
                    window = "weekly",
                    remaining_fraction = 0.365,
                    reset_time = "2026-12-24T07:48:02Z",
                  },
                  {
                    id = "gemini-5h",
                    name = "Five Hour Limit Remaining",
                    window = "5h",
                    remaining_fraction = 0.7296,
                    reset_time = "2026-12-24T07:07:07Z",
                  },
                },
              },
              {
                name = "Claude and GPT models",
                buckets = {
                  { id = "3p-weekly", window = "weekly", remaining_fraction = 1 },
                  { id = "3p-5h", window = "5h", remaining_fraction = 1 },
                },
              },
            },
          },
        },
      })
      local now_ts = agy_provider.parse_iso_utc("2026-12-24T03:31:07Z")
      local snap = agy_provider.parse(raw, now_ts)
      t.eq("ok", snap.status)
      t.eq("quota", snap.kind)
      t.eq(4, #snap.buckets)
      -- 5h is sorted before Weekly within each group.
      t.eq("Gemini · 5h", snap.buckets[1].label)
      t.eq(73, snap.buckets[1].remaining_pct)
      t.eq("in 3h 36m", providers.format_countdown(snap.buckets[1].reset_at, now_ts, 73))
      t.eq("Gemini · Weekly", snap.buckets[2].label)
      t.eq(37, snap.buckets[2].remaining_pct)
      t.eq("Claude & GPT · 5h", snap.buckets[3].label)
      t.eq(100, snap.buckets[3].remaining_pct)
      t.eq("full", providers.format_countdown(snap.buckets[3].reset_at, now_ts, 100))
    end)

    t.it("parses codex rollout rate_limits and handles expired reset windows", function()
      local now_ts = 1798080000
      local line = vim.json.encode({
        type = "event_msg",
        payload = {
          type = "token_count",
          rate_limits = {
            plan_type = "plus",
            primary = { used_percent = 5.0, window_minutes = 300, resets_at = now_ts + 7200 },
            secondary = { used_percent = 12.0, window_minutes = 10080, resets_at = now_ts + 86400 * 3 },
          },
        },
      })
      local snap = codex_provider.parse_rollout_lines({ line }, now_ts)
      t.truthy(snap)
      t.eq("ok", snap.status)
      t.eq("plus", snap.plan)
      t.eq(2, #snap.buckets)
      t.eq("Codex · 5h", snap.buckets[1].label)
      t.eq(95, snap.buckets[1].remaining_pct)
      t.eq("Codex · Weekly", snap.buckets[2].label)
      t.eq(88, snap.buckets[2].remaining_pct)

      -- Expired window marks reset & restores 100%.
      local expired_snap = codex_provider.parse_rollout_lines({ line }, now_ts + 86400 * 10)
      t.eq(true, expired_snap.stale)
      t.eq(100, expired_snap.buckets[1].remaining_pct)

      -- Live `codex app-server` account/rateLimits/read JSON-RPC response.
      local rpc_snap = codex_provider.parse_rpc_response({
        id = 2,
        result = {
          rateLimits = {
            limitId = "codex",
            planType = "plus",
            primary = { usedPercent = 0, windowDurationMins = 300, resetsAt = now_ts + 10800 },
            secondary = { usedPercent = 5, windowDurationMins = 10080, resetsAt = now_ts + 86400 * 4 },
          },
        },
      }, now_ts)
      t.truthy(rpc_snap)
      t.eq("ok", rpc_snap.status)
      t.eq("live · plus", rpc_snap.badge)
      t.eq("codex app-server", rpc_snap.source)
      t.eq(100, rpc_snap.buckets[1].remaining_pct)
      t.eq(95, rpc_snap.buckets[2].remaining_pct)
    end)

    t.it("parses opencode stats --models --json and builds opencode-go breakdown with estimated cost", function()
      local raw = vim.json.encode({
        sessions = 5,
        prompts = 19,
        steps = 229,
        cost = 0.2014,
        tokens = {
          input = 400000,
          output = 70000,
          reasoning = 110000,
          cache = { read = 12000000, write = 0 },
        },
        models = {
          {
            model = { id = "kimi-k3.1-pro-fast", providerID = "opencode-go" },
            steps = 33,
            tokens = { input = 88600, output = 15327, reasoning = 16698, cache = { read = 1182720, write = 0 } },
            cost = 0,
          },
          {
            model = { id = "deepseek-v4.1-flash", providerID = "opencode-go" },
            steps = 31,
            tokens = { input = 92226, output = 14492, reasoning = 19742, cache = { read = 2299648, write = 0 } },
            cost = 0,
          },
          {
            model = { id = "deepseek-v4.1-flash-1214", providerID = "changhe" },
            steps = 48,
            tokens = { input = 120000, output = 20000, reasoning = 0, cache = { read = 500000, write = 0 } },
            cost = 0.12,
          },
        },
      })
      local snap = opencode_provider.parse(raw, {
        days = 7,
        range_label = "7d",
        now_ts = 1798080000,
        pricing = Config.defaults.usage.pricing,
      })
      t.eq("ok", snap.status)
      t.eq("stats", snap.kind)
      t.eq(5, snap.stats.sessions)
      t.eq(19, snap.stats.prompts)
      t.eq(97, snap.stats.cache_hit_pct)
      t.truthy(snap.stats.opencode_go, "must build dedicated opencode-go breakdown")
      t.eq(64, snap.stats.opencode_go.steps)
      t.eq(2, #snap.stats.opencode_go.models)
      t.truthy(snap.stats.opencode_go.estimated_cost > 0, "opencode-go must estimate equivalent USD cost")
      t.eq(1, #snap.stats.other_models)
      t.eq("changhe", snap.stats.other_models[1].provider)
    end)

    t.it("parses opencode api /api/experimental/usage/limits for OpenCode Go quotas", function()
      local now_ts = 1798087725
      local raw = vim.json.encode({
        data = {
          workspace = { id = "org_1", name = "Personal" },
          go = {
            rolling = { percent = 0, limited = false, resetsAt = (now_ts + 18000) * 1000 },
            weekly = { percent = 19, limited = false, resetsAt = (now_ts + 86400 * 3) * 1000 },
            monthly = { percent = 9, limited = false, resetsAt = (now_ts + 86400 * 22) * 1000 },
          },
          budgets = {},
        },
      })
      local snap = opencode_go_provider.parse(raw, now_ts)
      t.eq("ok", snap.status)
      t.eq("quota", snap.kind)
      t.eq("live · Personal", snap.badge)
      t.eq(3, #snap.buckets)
      t.eq("Go · 5h", snap.buckets[1].label)
      t.eq(100, snap.buckets[1].remaining_pct)
      t.eq("in 5h 0m", providers.format_countdown(snap.buckets[1].reset_at, now_ts, 100))
      t.eq("Go · Weekly", snap.buckets[2].label)
      t.eq(81, snap.buckets[2].remaining_pct)
      t.eq("Go · Monthly", snap.buckets[3].label)
      t.eq(91, snap.buckets[3].remaining_pct)
    end)

    t.it(
      "persists disk cache across restarts, renders stale-while-revalidate and preserves last good data on error",
      function()
        with_temp_usage_dir(function()
          providers.clear_cache({ disk = true })
          local cfg = Config.validate(Config.merge(Config.defaults, {
            usage = {
              providers = {
                cache_ttl = 60,
                codex = { enabled = false },
                opencode_go = { enabled = false },
                opencode = { enabled = false },
              },
            },
          }))
          local now_ts = 1798080000
          local calls = 0
          local pending_cb = nil
          local async_adapters = {
            antigravity = {
              fetch = function(_, cb)
                calls = calls + 1
                pending_cb = cb
              end,
            },
          }

          -- First fetch populates disk cache.
          providers.refresh(cfg, {
            range = "7d",
            adapters = async_adapters,
            now = function()
              return now_ts
            end,
          })
          t.eq(1, calls)
          pending_cb({
            id = "antigravity",
            name = "antigravity",
            kind = "quota",
            badge = "live",
            status = "ok",
            fetched_at = now_ts,
            buckets = { { id = "g-5h", label = "Gemini · 5h", remaining_pct = 70 } },
          })
          t.eq(1, vim.fn.filereadable(providers.cache_path()))
          local disk_doc = vim.json.decode(table.concat(vim.fn.readfile(providers.cache_path()), "\n"))
          t.eq(now_ts, disk_doc.updated_at)

          -- Simulate Neovim restart (clear memory only, keep disk file) and advance past TTL.
          providers.clear_cache()
          now_ts = now_ts + 180
          local updates = {}
          providers.refresh(cfg, {
            range = "7d",
            adapters = async_adapters,
            now = function()
              return now_ts
            end,
          }, function(snaps)
            updates[#updates + 1] = snaps
          end)
          -- Immediate callback returns hydrated disk cache marked refreshing = true.
          t.eq(1, #updates)
          t.eq("ok", updates[1][1].status)
          t.eq(70, updates[1][1].buckets[1].remaining_pct)
          t.eq(true, updates[1][1].refreshing)
          t.eq("3m ago", updates[1][1].age_label)
          t.eq(
            true,
            providers.meta(cfg, {
              range = "7d",
              now = function()
                return now_ts
              end,
            }).refreshing
          )

          -- Async completion updates UI to fresh data and clears refreshing flag.
          pending_cb({
            id = "antigravity",
            name = "antigravity",
            kind = "quota",
            badge = "live",
            status = "ok",
            fetched_at = now_ts,
            buckets = { { id = "g-5h", label = "Gemini · 5h", remaining_pct = 62 } },
          })
          t.eq(2, #updates)
          t.eq(62, updates[2][1].buckets[1].remaining_pct)
          t.eq(false, updates[2][1].refreshing)
          t.eq("just now", updates[2][1].age_label)
          local meta = providers.meta(cfg, {
            range = "7d",
            now = function()
              return now_ts
            end,
          })
          t.eq(now_ts, meta.updated_at)
          t.eq(false, meta.refreshing)
          t.eq("just now", meta.age_label)

          -- Offline/error refresh preserves last good cached snapshot as stale
          -- and backs off automatic retries until TTL expires.
          now_ts = now_ts + 120
          providers.refresh(cfg, {
            range = "7d",
            force = true,
            adapters = async_adapters,
            now = function()
              return now_ts
            end,
          }, function(snaps)
            updates[#updates + 1] = snaps
          end)
          t.eq(3, calls)
          pending_cb({
            id = "antigravity",
            name = "antigravity",
            kind = "quota",
            status = "error",
            error = "network offline",
            fetched_at = now_ts,
          })
          local after_err = updates[#updates][1]
          t.eq("ok", after_err.status)
          t.eq(true, after_err.stale)
          t.eq(62, after_err.buckets[1].remaining_pct)
          t.eq("network offline", after_err.last_error)

          -- Within backoff window (+20s < 60s), auto refresh does not retry.
          now_ts = now_ts + 20
          providers.refresh(cfg, {
            range = "7d",
            adapters = async_adapters,
            now = function()
              return now_ts
            end,
          })
          t.eq(3, calls, "failed refresh must back off within TTL")

          -- External disk cache update from another Neovim instance is hot-loaded.
          local ext_ts = now_ts + 10
          vim.fn.writefile({
            vim.json.encode({
              version = 1,
              updated_at = ext_ts,
              entries = {
                antigravity = {
                  id = "antigravity",
                  name = "antigravity",
                  kind = "quota",
                  badge = "live",
                  status = "ok",
                  fetched_at = ext_ts,
                  buckets = { { id = "g-5h", label = "Gemini · 5h", remaining_pct = 88 } },
                },
              },
            }),
          }, providers.cache_path())
          local hot = providers.snapshot(cfg, {
            range = "7d",
            now = function()
              return ext_ts
            end,
          })
          t.eq(88, hot[1].buckets[1].remaining_pct)

          providers.clear_cache({ disk = true })
        end)
      end
    )

    t.it("defaults to a 5-minute TTL, skips refreshes inside the window and refreshes on force", function()
      t.eq(300, Config.defaults.usage.providers.cache_ttl)
      with_temp_usage_dir(function()
        providers.clear_cache({ disk = true })
        local cfg = Config.validate(Config.merge(Config.defaults, {
          usage = {
            providers = {
              codex = { enabled = false },
              opencode_go = { enabled = false },
              opencode = { enabled = false },
            },
          },
        }))
        local calls = 0
        local now_ts = 1798080000
        local fake_adapters = {
          antigravity = {
            fetch = function(_, cb)
              calls = calls + 1
              cb({
                id = "antigravity",
                name = "antigravity",
                kind = "quota",
                status = "ok",
                fetched_at = now_ts,
                buckets = {},
              })
            end,
          },
        }
        providers.refresh(cfg, {
          range = "7d",
          adapters = fake_adapters,
          now = function()
            return now_ts
          end,
        })
        t.eq(1, calls)
        -- Within 5-minute TTL (+240s): cache hit, no second fetch.
        now_ts = now_ts + 240
        providers.refresh(cfg, {
          range = "7d",
          adapters = fake_adapters,
          now = function()
            return now_ts
          end,
        })
        t.eq(1, calls)
        -- Past 5-minute TTL (+310s): triggers background refresh.
        now_ts = now_ts + 70
        providers.refresh(cfg, {
          range = "7d",
          adapters = fake_adapters,
          now = function()
            return now_ts
          end,
        })
        t.eq(2, calls)
        -- Forced refresh bypasses TTL.
        providers.refresh(cfg, {
          range = "7d",
          force = true,
          adapters = fake_adapters,
          now = function()
            return now_ts
          end,
        })
        t.eq(3, calls)
        providers.clear_cache({ disk = true })
      end)
    end)
  end)

  t.describe("usage monitor popup and config validation", function()
    t.it("opens the floating dashboard on Providers, switches views/ranges, exports and closes cleanly", function()
      with_temp_usage_dir(function()
        local cfg = Config.validate(Config.merge(Config.defaults, {}))
        local session = {
          id = "s-ui",
          agent = "antigravity",
          model = "claude-sonnet-4-5",
          cwd = "/proj/acp",
          turn = 1,
          usage = { used = 80000, size = 200000, cost = { amount = 0.12, currency = "USD" } },
          usage_history = {},
        }
        local notified = {}
        local fake_snaps = {
          {
            id = "antigravity",
            name = "antigravity",
            kind = "quota",
            source = "agy usage --json",
            badge = "live",
            status = "ok",
            buckets = {
              { id = "gemini-5h", label = "Gemini · 5h", remaining_pct = 73, reset_at = 1798087200 },
              { id = "gemini-wk", label = "Gemini · Weekly", remaining_pct = 37, reset_at = 1798094400 },
            },
          },
          {
            id = "opencode",
            name = "opencode",
            kind = "stats",
            source = "opencode stats --days 7",
            badge = "live · 7d",
            status = "ok",
            stats = {
              sessions = 5,
              prompts = 19,
              total_tokens = 12700000,
              cache_hit_pct = 95,
              cost = 0.20,
              cost_currency = "USD",
              models = { { id = "deepseek-v4.1-flash", total_tokens = 2400000, cost = 0, estimated_cost = 0.24 } },
              opencode_go = {
                steps = 31,
                total_tokens = 2400000,
                cache_hit_pct = 96,
                estimated_cost = 0.24,
                cost_currency = "USD",
                models = { { id = "deepseek-v4.1-flash", total_tokens = 2400000, cost = 0, estimated_cost = 0.24 } },
              },
              other_models = {},
            },
          },
        }
        local fake_providers = {
          snapshot = function()
            return fake_snaps
          end,
          meta = function()
            return { updated_at = 1798080000, refreshing = false, age_label = "2m ago" }
          end,
          refresh = function(_, _, cb)
            if cb then
              cb(fake_snaps)
            end
          end,
        }
        local svc = Usage.new({
          state = function()
            return { sess = { current = session } }
          end,
          config = function()
            return cfg
          end,
          notify = function(msg)
            notified[#notified + 1] = msg
          end,
          presenter = {
            icons = icons.get,
            open_usage = usage_ui.open,
          },
          providers = fake_providers,
          now = function()
            return 1798080000
          end,
        })
        svc:record_turn(session, 1, {
          usage = { inputTokens = 15000, outputTokens = 3000, cachedReadTokens = 10000 },
        })
        svc:open("7d")
        t.cleanup(function()
          svc:dispose()
        end)
        t.truthy(svc.handle and svc.handle.is_open())
        local prov_text = table.concat(vim.api.nvim_buf_get_lines(svc.handle.buf, 0, -1, false), "\n")
        t.truthy(prov_text:find("Total Cost", 1, true))
        t.truthy(prov_text:find("Gemini · 5h", 1, true))
        t.truthy(prov_text:find("73%% left", 1) or prov_text:find("73% left", 1, true))
        t.truthy(prov_text:find("deepseek-v4.1-flash", 1, true))
        t.truthy(prov_text:find("Updated 2m ago", 1, true))

        -- Switch to Overview, By Model and Session Log views.
        svc:view("7d", "overview")
        svc:refresh()
        local joined = table.concat(vim.api.nvim_buf_get_lines(svc.handle.buf, 0, -1, false), "\n")
        t.truthy(joined:find("Activity Trend", 1, true))
        t.truthy(joined:find("Current Context", 1, true))
        t.truthy(joined:find("antigravity", 1, true))

        svc:view("7d", "models")
        svc:refresh()
        local model_text = table.concat(vim.api.nvim_buf_get_lines(svc.handle.buf, 0, -1, false), "\n")
        t.truthy(model_text:find("Models Breakdown", 1, true))
        t.truthy(model_text:find("claude-sonnet-4-5", 1, true))

        svc:view("session", "turns")
        svc:refresh()
        local turn_text = table.concat(vim.api.nvim_buf_get_lines(svc.handle.buf, 0, -1, false), "\n")
        t.truthy(turn_text:find("Current Session Turns", 1, true))
        t.truthy(turn_text:find("#1", 1, true))

        local out = svc:export("7d")
        t.truthy(out and vim.fn.filereadable(out) == 1)
        t.truthy(#notified >= 1)

        svc:dispose()
        t.eq(nil, svc.handle)
      end)
    end)

    t.it("validates usage configuration bounds", function()
      for _, bad in ipairs({
        { enabled = "yes" },
        { retention_days = -1 },
        { warn_pct = 0 },
        { warn_pct = 90, critical_pct = 80 },
        { pricing = { [""] = { input = 1, output = 1 } } },
        { pricing = { foo = { input = -1, output = 1 } } },
        { providers = "off" },
        { providers = { enabled = 1 } },
        { providers = { cache_ttl = -5 } },
        { providers = { antigravity = { enabled = "yes" } } },
      }) do
        t.raises(function()
          Config.validate(Config.merge(Config.defaults, { usage = bad }))
        end, "usage")
      end
    end)
  end)
end
