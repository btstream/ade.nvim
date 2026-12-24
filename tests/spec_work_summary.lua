-- Collapsible Work Summary rows for runs of thoughts/tools before an agent reply.
return function(t)
  local Config = require("ade.config")
  local State = require("ade.session.state")
  local transcript = require("ade.ui.transcript")
  local work = require("ade.ui.work_summary")
  local icons = require("ade.ui.icons")
  local Chat = require("ade.ui.chat")
  local viewport = require("ade.ui.viewport")
  local highlights = require("ade.ui.highlights")

  local function config(over)
    return Config.validate(Config.merge(Config.defaults, over or {}))
  end

  local function make_view(cfg, opts)
    opts = opts or {}
    return {
      config = cfg,
      icons = icons.get(cfg.ui.icons),
      width = opts.width or 80,
      show_thoughts = opts.show_thoughts ~= nil and opts.show_thoughts or cfg.ui.show_thoughts,
      thoughts = cfg.ui.thoughts,
      diff = cfg.ui.diff,
    }
  end

  local function full_layout(session, cfg, opts)
    return transcript.full(session, make_view(cfg, opts), opts or {})
  end

  local function lines_text(layout)
    local out = {}
    for _, line in ipairs(layout.lines or {}) do
      out[#out + 1] = line
    end
    return table.concat(out, "\n")
  end

  local function find_meta(meta, kind, pred)
    for row, entry in ipairs(meta or {}) do
      if entry.kind == kind and (not pred or pred(entry)) then
        return row, entry
      end
    end
  end

  local function tool(id, kind, opts)
    opts = opts or {}
    return {
      id = id,
      kind = "tool",
      tool_kind = kind,
      status = opts.status or "completed",
      title = opts.title,
      raw_input = opts.raw_input,
      locations = opts.locations,
      detail = opts.detail,
      expanded = opts.expanded,
      awaiting = opts.awaiting,
    }
  end

  local function thought(id, text, opts)
    opts = opts or {}
    return {
      id = id,
      kind = "thought",
      text = text,
      status = opts.status,
      expanded = opts.expanded,
    }
  end

  local function agent(id, text)
    return { id = id, kind = "agent", text = text }
  end

  local function segment_group(summary, text)
    for _, segment in ipairs(summary.segments or {}) do
      if segment.text == text then
        return segment.group
      end
    end
    return nil
  end

  local function summary_of(list)
    return work.summarize(list)
  end

  local function assert_summary(list, expected)
    local summary = summary_of(list)
    t.eq(expected, summary.text)
    t.eq(expected, summary.plain)
  end

  local function chat_text(chat)
    return table.concat(vim.api.nvim_buf_get_lines(chat.buf, 0, -1, false), "\n")
  end

  local function count_groups_for(chat)
    local count = 0
    for _, entry in ipairs(chat.meta or {}) do
      if entry.kind == "work_summary" then
        count = count + 1
      end
    end
    return count
  end

  local function ensure_columns()
    if vim.o.columns < 120 then
      vim.o.columns = 120
    end
  end

  t.describe("work summary phrasing", function()
    t.it("renders the exact two-tone phrase and byte-accurate segments", function()
      local run_blocks = {}
      for i = 1, 7 do
        run_blocks[#run_blocks + 1] = tool("e" .. i, "execute")
      end
      run_blocks[#run_blocks + 1] = tool("r1", "read", { raw_input = { path = "src/main.lua" } })
      run_blocks[#run_blocks + 1] = tool("r2", "read", { raw_input = { filePath = "src/main.lua" } })
      for i = 1, 4 do
        run_blocks[#run_blocks + 1] = tool("s" .. i, "search")
      end
      local summary = summary_of(run_blocks)
      t.eq("Ran 7 commands · Read 1 file, 4 searches", summary.text)
      t.eq("AdeWorkSummaryMuted", segment_group(summary, "Ran "))
      t.eq("AdeWorkSummaryCount", segment_group(summary, "7 commands"))
      t.eq("AdeWorkSummarySep", segment_group(summary, " · "))
      t.eq("AdeWorkSummaryMuted", segment_group(summary, "Read "))
      t.eq("AdeWorkSummaryCount", segment_group(summary, "1 file"))
      t.eq("AdeWorkSummarySep", segment_group(summary, ", "))
      t.eq("AdeWorkSummaryCount", segment_group(summary, "4 searches"))

      local cfg = config({ ui = { icons = false } })
      local ctx = { icons = icons.get(false), width = 80 }
      local right = icons.get(false).chevron_right
      local down = icons.get(false).chevron_down
      local collapsed = work.render_header(summary, ctx, false, cfg.ui.work_summary)
      t.eq(right .. " Ran 7 commands · Read 1 file, 4 searches", collapsed[1].text)
      t.eq("", collapsed[2].text)
      local found_collapsed_chevron = false
      for _, segment in ipairs(collapsed[1].segments or {}) do
        local piece = collapsed[1].text:sub(segment.s + 1, segment.e)
        t.truthy(#piece > 0, "empty highlight segment")
        if piece == right and segment.s == 0 then
          t.eq("AdeWorkSummaryChevron", segment.group)
          found_collapsed_chevron = true
        else
          local expected_group = segment_group(summary, piece)
          t.truthy(expected_group, "unexpected segment piece: " .. piece)
          t.eq(expected_group, segment.group)
        end
      end
      t.truthy(found_collapsed_chevron, "collapsed chevron must use AdeWorkSummaryChevron at col 0")

      local expanded = work.render_header(summary, ctx, true, cfg.ui.work_summary)
      t.eq(down .. " Ran 7 commands · Read 1 file, 4 searches", expanded[1].text)
      t.eq(
        collapsed[1].text:find("Ran 7 commands", 1, true),
        expanded[1].text:find("Ran 7 commands", 1, true),
        "summary text must stay horizontally aligned across collapse and expand"
      )
      local found_chevron = false
      for _, segment in ipairs(expanded[1].segments or {}) do
        if expanded[1].text:sub(segment.s + 1, segment.e) == down then
          found_chevron = segment.group == "AdeWorkSummaryChevronExpanded"
        end
      end
      t.truthy(found_chevron, "expanded chevron must use AdeWorkSummaryChevronExpanded")

      local without_chevron = config({ ui = { icons = false, work_summary = { show_chevron = false } } })
      local hidden = work.render_header(summary, ctx, false, without_chevron.ui.work_summary)
      t.eq("Ran 7 commands · Read 1 file, 4 searches", hidden[1].text)
      t.falsy(hidden[1].text:find(right, 1, true))

      local narrow = work.render_header(summary, { icons = icons.get(false), width = 12 }, false, cfg.ui.work_summary)
      for _, line in ipairs(narrow) do
        t.truthy(vim.api.nvim_strwidth(line.text) <= 12, "line exceeded width: " .. line.text)
        t.falsy(line.text:find("[\r\n]"), "summary row contains a newline")
      end
    end)

    t.it("truncates narrow rows on UTF-8 glyph boundaries", function()
      local cfg = config({ ui = { icons = true } })
      local ic = icons.get(true)
      local summary = work.summarize({
        tool("e", "execute"),
        tool("s1", "search"),
        tool("s2", "search"),
      })
      local function valid_utf8(text)
        local index = 1
        while index <= #text do
          local byte = text:byte(index)
          local length = 1
          if not byte then
            return false
          elseif byte >= 0xF0 then
            length = 4
          elseif byte >= 0xE0 then
            length = 3
          elseif byte >= 0xC0 then
            length = 2
          end
          if byte >= 0x80 and length == 1 then
            return false
          end
          for offset = 1, length - 1 do
            local continuation = text:byte(index + offset)
            if not continuation or continuation < 0x80 or continuation >= 0xC0 then
              return false
            end
          end
          index = index + length
        end
        return true
      end
      for _, expanded in ipairs({ false, true }) do
        for width = 1, 36 do
          local lines = work.render_header(summary, { icons = ic, width = width }, expanded, cfg.ui.work_summary)
          for _, line in ipairs(lines) do
            t.truthy(vim.api.nvim_strwidth(line.text) <= width, "width " .. width .. ": " .. line.text)
            t.falsy(line.text:find("[\r\n]"), "summary row contains a newline")
            t.truthy(valid_utf8(line.text), "invalid UTF-8 at width " .. width .. ": " .. vim.inspect(line.text))
            for _, segment in ipairs(line.segments or {}) do
              t.truthy(segment.s >= 0 and segment.e <= #line.text and segment.s <= segment.e)
              t.truthy(valid_utf8(line.text:sub(segment.s + 1, segment.e)))
            end
          end
        end
      end
    end)

    t.it("handles singular/plural, path deduplication and fallbacks", function()
      assert_summary({ tool("e", "execute") }, "Ran 1 command")
      assert_summary({
        tool("r1", "read", { raw_input = { path = "a.lua" } }),
        tool("r2", "read", { raw_input = { filePath = "a.lua" } }),
      }, "Read 1 file")
      assert_summary({ tool("r1", "read"), tool("r2", "read") }, "Read 2 files")
      assert_summary({ tool("s", "search") }, "Searched 1 time")
      assert_summary({
        tool("s1", "search"),
        tool("s2", "search"),
        tool("s3", "search"),
        tool("s4", "search"),
      }, "Searched 4 times")
      assert_summary({
        tool("r", "read", { raw_input = { file_path = "a.lua" } }),
        tool("s", "search"),
      }, "Read 1 file, 1 search")
      assert_summary({
        tool("r1", "read", { locations = { { path = "a.lua" } } }),
        tool("r2", "read", { raw_input = { path = "b.lua" } }),
        tool("s1", "search"),
        tool("s2", "search"),
      }, "Read 2 files, 2 searches")

      assert_summary({
        tool("e1", "edit", { raw_input = { path = "a.lua", oldString = "a", newString = "b" } }),
        tool("e2", "edit", { raw_input = { filePath = "a.lua", oldString = "b", newString = "c" } }),
      }, "Edited 1 file")
      assert_summary({
        tool("e1", "edit", { raw_input = { path = "a.lua", oldString = "a", newString = "b" } }),
        tool("e2", "edit", { raw_input = { path = "b.lua", oldString = "a", newString = "b" } }),
      }, "Edited 2 files")
      assert_summary({ tool("e", "edit", { raw_input = { oldString = "a", newString = "b" } }) }, "Edited 1 file")
      assert_summary({ tool("e", "patch", { raw_input = { path = "a.lua", patchText = "@@" } }) }, "Edited 1 file")
      assert_summary({ tool("w", "write", { raw_input = { path = "a.lua" } }) }, "Wrote 1 file")
      assert_summary({ tool("w", "edit", { raw_input = { path = "a.lua", content = "whole" } }) }, "Wrote 1 file")

      assert_summary({
        tool("d1", "delete", { raw_input = { path = "a.lua" } }),
        tool("d2", "delete", { raw_input = { path = "a.lua" } }),
      }, "Deleted 1 file")
      assert_summary({
        tool("m1", "move", { raw_input = { path = "a.lua" } }),
        tool("m2", "move", { raw_input = { path = "b.lua" } }),
      }, "Moved 2 files")
      assert_summary({ tool("f1", "fetch"), tool("f2", "fetch") }, "Fetched 2 pages")
      assert_summary({ tool("u1", "mystery"), tool("u2") }, "Used 2 tools")
      assert_summary({ { id = "p", kind = "plan", entries = {} } }, "Updated plan")
    end)

    t.it("aggregates thoughts and failures in the documented order", function()
      assert_summary({ thought("t1", "only one") }, "Thought")
      assert_summary({
        thought("t1", "one"),
        thought("t2", "two"),
        thought("t3", "three"),
      }, "Thought · 3 steps")
      assert_summary({ thought("t1", "reasoning"), tool("e", "execute") }, "Ran 1 command")
      assert_summary({ tool("think", "think") }, "Thought")
      assert_summary({
        tool("e1", "execute", { status = "failed" }),
        tool("e2", "execute"),
      }, "Ran 2 commands · (1 failed)")
      local failed = summary_of({ tool("e1", "execute", { status = "failed" }) })
      t.eq("AdeWorkSummaryError", segment_group(failed, "(1 failed)"))

      assert_summary(
        {
          tool("edit", "edit", { raw_input = { path = "a.lua", oldString = "a", newString = "b" } }),
          tool("write", "write", { raw_input = { path = "b.lua" } }),
          tool("run", "execute"),
          tool("read", "read", { raw_input = { path = "c.lua" } }),
          tool("search", "search"),
          tool("fetch", "fetch"),
          tool("delete", "delete", { raw_input = { path = "d.lua" } }),
          tool("move", "move", { raw_input = { path = "e.lua" } }),
          tool("other", "custom"),
          { id = "plan", kind = "plan", entries = {} },
          tool("failed", "execute", { status = "failed" }),
        },
        "Edited 1 file · Wrote 1 file · Ran 2 commands · Read 1 file, 1 search · Fetched 1 page · Deleted 1 file · Moved 1 file · Used 1 tool · Updated plan · (1 failed)"
      )
    end)
  end)

  t.describe("work summary grouping", function()
    t.it("collapses immediately on agent arrival and matches a full render incrementally", function()
      local cfg = config({ ui = { icons = false } })
      local s = State.new("s", "/proj")
      s:track_changes()
      local chat = Chat.new({ config = cfg })
      t.cleanup(function()
        pcall(chat.destroy, chat)
      end)
      chat:set_session(s)
      s:append({ id = "u1", kind = "user", text = "run it" })
      local th = s:append(thought("w1", "secret reasoning", { status = "streaming" }))
      local tl = s:append(tool("w2", "execute", {
        title = "cargo build",
        status = "in_progress",
        detail = "compiling\nlines",
      }))
      chat:render()
      t.eq(nil, find_meta(chat.meta, "work_summary"), "active work must stay expanded")
      t.truthy(chat_text(chat):find("Thought", 1, true))
      t.truthy(chat_text(chat):find("Run Command", 1, true))

      s:update(th, { expanded = true }, false)
      chat:render()
      t.truthy(chat_text(chat):find("secret reasoning", 1, true), "expanded active thought must stay visible")
      s:update(th, { status = nil, expanded = false }, false)
      s:update(tl, { status = "completed" }, false)
      chat:render()
      t.eq(nil, find_meta(chat.meta, "work_summary"), "work stays visible until the reply arrives")

      s:append(agent("a1", "finished answer"))
      chat:render()
      local row, meta = find_meta(chat.meta, "work_summary")
      t.truthy(row, "agent reply should collapse the preceding run")
      t.eq("work:w1", meta.group_id)
      t.eq("w1", meta.block_id)
      t.eq(false, meta.expanded)
      local live_text = chat_text(chat)
      t.truthy(live_text:find(icons.get(false).chevron_right .. " Ran 1 command", 1, true))
      t.falsy(live_text:find("secret reasoning", 1, true), "collapsed work leaked thought text")
      t.falsy(live_text:find("cargo build", 1, true), "collapsed work leaked tool text")
      t.truthy(live_text:find("finished answer", 1, true))

      local ref = Chat.new({ config = cfg })
      ref:set_session(s)
      ref:render(true)
      t.eq(table.concat(vim.api.nvim_buf_get_lines(ref.buf, 0, -1, false), "\n"), live_text)
      t.eq(vim.inspect(ref.meta), vim.inspect(chat.meta))
      ref:destroy()
    end)

    t.it("folds each narration segment above its own agent reply", function()
      local cfg = config({ ui = { icons = false } })
      local s = State.new("s", "/proj")
      s:append(thought("w1", "first reasoning"))
      s:append(tool("w2", "execute", { title = "first command" }))
      s:append(agent("a1", "first reply"))
      s:append(tool("w3", "read", { raw_input = { path = "a.lua" } }))
      s:append(agent("a2", "second reply"))
      local layout = full_layout(s, cfg)
      local summaries = {}
      for row, entry in ipairs(layout.meta) do
        if entry.kind == "work_summary" then
          summaries[#summaries + 1] = { row = row, entry = entry }
        end
      end
      t.eq(2, #summaries)
      t.eq("work:w1", summaries[1].entry.group_id)
      t.eq("work:w3", summaries[2].entry.group_id)
      t.eq(false, summaries[1].entry.expanded)
      t.eq(false, summaries[2].entry.expanded)
      local text = lines_text(layout)
      t.truthy(text:find("first reasoning", 1, true) == nil)
      t.truthy(text:find("first reply", 1, true))
      t.truthy(text:find("second reply", 1, true))
      t.truthy(text:find(icons.get(false).chevron_right .. " Ran 1 command", 1, true))
      t.truthy(text:find(icons.get(false).chevron_right .. " Read 1 file", 1, true))
    end)

    t.it("supports trigger = on_turn_end", function()
      local cfg = config({ ui = { icons = false, work_summary = { trigger = "on_turn_end" } } })
      local s = State.new("s", "/proj")
      s.status = "running"
      s:append(tool("w1", "execute", { title = "sleep" }))
      s:append(agent("a1", "reply"))
      local running = full_layout(s, cfg)
      t.eq(
        nil,
        find_meta(running.meta, "work_summary", function(entry)
          return entry.expanded == false
        end)
      )
      t.truthy(lines_text(running):find("Run Command", 1, true))

      s.status = "idle"
      local idle = full_layout(s, cfg)
      local _, meta = find_meta(idle.meta, "work_summary")
      t.truthy(meta)
      t.eq(false, meta.expanded)
      t.truthy(lines_text(idle):find(icons.get(false).chevron_right .. " Ran 1 command", 1, true))

      -- Incremental Chat rendering notices the status transition without a
      -- block mutation (the on_turn_end trigger).
      local live = State.new("live", "/proj")
      live:track_changes()
      live.status = "running"
      live:append(tool("w1", "execute", { title = "sleep" }))
      live:append(agent("a1", "reply"))
      local chat = Chat.new({ config = cfg })
      t.cleanup(function()
        pcall(chat.destroy, chat)
      end)
      chat:set_session(live)
      chat:render(true)
      t.eq(nil, find_meta(chat.meta, "work_summary"))
      live.status = "idle"
      chat:render()
      local _, live_meta = find_meta(chat.meta, "work_summary")
      t.truthy(live_meta, "on_turn_end should collapse when the turn becomes idle")
      t.eq(false, live_meta.expanded)
      local ref = Chat.new({ config = cfg })
      ref:set_session(live)
      ref:render(true)
      t.eq(table.concat(vim.api.nvim_buf_get_lines(ref.buf, 0, -1, false), "\n"), chat_text(chat))
      ref:destroy()

      -- A run followed by the next user block also belongs to a finished turn.
      local trailing = State.new("t", "/proj")
      trailing.status = "running"
      trailing:append(tool("w1", "execute", { title = "sleep" }))
      trailing:append({ id = "u2", kind = "user", text = "next" })
      local layout = full_layout(trailing, cfg)
      t.truthy(find_meta(layout.meta, "work_summary"))
    end)

    t.it("keeps earlier turns collapsed on on_turn_end and repaints multi-segment status flips", function()
      local cfg = config({ ui = { icons = false, work_summary = { trigger = "on_turn_end" } } })

      -- A later user block proves the first run belongs to a finished turn.
      local earlier = work.analyze({
        thought("w1", "reasoning"),
        tool("w1b", "execute"),
        agent("a1", "reply"),
        { id = "u2", kind = "user", text = "next turn" },
        tool("w2", "execute"),
        agent("a2", "reply two"),
      }, { work_summary = cfg.ui.work_summary, status = "running" })
      t.eq(1, #earlier)
      t.eq("work:w1", earlier[1].id)
      t.eq(false, earlier[1].expanded)

      -- A lone thought already collapses to one disclosure row on its own and
      -- must not be double-wrapped in an outer Work Summary.
      local lone = work.analyze({
        thought("t1", "only reasoning"),
        agent("a1", "reply"),
      }, { work_summary = cfg.ui.work_summary, status = "idle" })
      t.eq(0, #lone)

      local s = State.new("s", "/proj")
      s:track_changes()
      s.status = "running"
      s:append({ id = "u1", kind = "user", text = "turn one" })
      s:append(thought("w1", "reasoning"))
      s:append(tool("w2", "execute"))
      s:append(agent("a1", "first reply"))
      s:append(tool("w3", "read", { raw_input = { path = "a.lua" } }))
      s:append(agent("a2", "second reply"))
      s:append({ id = "n1", kind = "notice", text = "tail notice" })
      local chat = Chat.new({ config = cfg })
      t.cleanup(function()
        pcall(chat.destroy, chat)
      end)
      chat:set_session(s)
      chat:render(true)
      local function count_groups()
        local count = 0
        for _, entry in ipairs(chat.meta) do
          if entry.kind == "work_summary" then
            count = count + 1
          end
        end
        return count
      end
      t.eq(0, count_groups(), "on_turn_end must wait for idle")
      s.status = "idle"
      chat:render()
      t.eq(2, count_groups(), "both narration segments collapse when the turn settles")
      local ref = Chat.new({ config = cfg })
      ref:set_session(s)
      ref:render(true)
      t.eq(table.concat(vim.api.nvim_buf_get_lines(ref.buf, 0, -1, false), "\n"), chat_text(chat))
      t.eq(vim.inspect(ref.meta), vim.inspect(chat.meta))
      ref:destroy()

      -- A block mutation and the status flip in the same render must still do
      -- a full layout (a trailing notice means the changed block is not
      -- adjacent to the run).
      local both = State.new("both", "/proj")
      both:track_changes()
      both.status = "running"
      both:append(tool("w1", "execute"))
      both:append(agent("a1", "reply"))
      local notice = both:append({ id = "n1", kind = "notice", text = "tail" })
      local chat2 = Chat.new({ config = cfg })
      chat2:set_session(both)
      chat2:render(true)
      t.eq(0, count_groups_for(chat2))
      both:update(notice, { text = "tail updated" }, false)
      both.status = "idle"
      chat2:render()
      t.eq(1, count_groups_for(chat2))
      local ref2 = Chat.new({ config = cfg })
      ref2:set_session(both)
      ref2:render(true)
      t.eq(table.concat(vim.api.nvim_buf_get_lines(ref2.buf, 0, -1, false), "\n"), chat_text(chat2))
      ref2:destroy()
      chat2:destroy()

      -- Starting a newer running turn must keep the earlier turn collapsed.
      local multi = State.new("multi", "/proj")
      multi:track_changes()
      multi.status = "idle"
      multi:append({ id = "u1", kind = "user", text = "turn one" })
      multi:append(tool("w1", "execute"))
      multi:append(agent("a1", "first reply"))
      local chat3 = Chat.new({ config = cfg })
      t.cleanup(function()
        pcall(chat3.destroy, chat3)
      end)
      chat3:set_session(multi)
      chat3:render(true)
      t.eq(1, count_groups_for(chat3))
      multi:begin_turn()
      multi:append({ id = "u2", kind = "user", text = "turn two" })
      multi:append(tool("w2", "execute", { status = "in_progress" }))
      chat3:render()
      t.eq(1, count_groups_for(chat3), "Turn 1 stays collapsed while Turn 2 runs")
      local ref3 = Chat.new({ config = cfg })
      ref3:set_session(multi)
      ref3:render(true)
      t.eq(table.concat(vim.api.nvim_buf_get_lines(ref3.buf, 0, -1, false), "\n"), chat_text(chat3))
      ref3:destroy()
    end)

    t.it("enforces awaiting, active-status, boundary and show_thoughts exemptions", function()
      local cfg = config({ ui = { icons = false } })
      for _, awaiting in ipairs({ "approval", "answer" }) do
        local s = State.new("s", "/proj")
        s:append(tool("w1", "execute", { title = "ask user", awaiting = awaiting }))
        s:append(agent("a1", "reply"))
        local layout = full_layout(s, cfg)
        t.eq(nil, find_meta(layout.meta, "work_summary"), "awaiting=" .. awaiting)
        t.truthy(lines_text(layout):find("Run Command", 1, true))
      end
      for _, status in ipairs({ "in_progress", "pending", "streaming" }) do
        local s = State.new("s", "/proj")
        s:append(tool("w1", "execute", { title = "busy", status = status }))
        s:append(agent("a1", "reply"))
        local layout = full_layout(s, cfg)
        t.eq(nil, find_meta(layout.meta, "work_summary"), "status=" .. status)
        t.truthy(lines_text(layout):find("Run Command", 1, true))
      end

      for _, boundary in ipairs({
        "agent_switch",
        "handoff",
        "error",
        "notice",
        "compaction",
        "system",
        "message",
        "user",
        "plan",
      }) do
        local groups = work.analyze({
          tool("w1", "execute"),
          { id = "b", kind = boundary, text = "boundary" },
          agent("a1", "reply"),
        }, { enabled = true })
        t.eq(0, #groups, boundary .. " was absorbed into a work run")
      end

      local plan_session = State.new("p", "/proj")
      plan_session:append(thought("w1", "reasoning"))
      plan_session:append(tool("w2", "execute"))
      plan_session:append({ id = "p1", kind = "plan", entries = { { content = "step one", status = "pending" } } })
      plan_session:append(agent("a1", "reply"))
      local default_layout = full_layout(plan_session, cfg)
      t.eq(nil, find_meta(default_layout.meta, "work_summary"))
      t.truthy(lines_text(default_layout):find("step one", 1, true))

      local with_plan = config({ ui = { icons = false, work_summary = { include_plan = true } } })
      local plan_layout = full_layout(plan_session, with_plan)
      local _, plan_meta = find_meta(plan_layout.meta, "work_summary")
      t.truthy(plan_meta)
      t.eq("w1", plan_meta.block_id)
      local plan_text = lines_text(plan_layout)
      t.truthy(plan_text:find(icons.get(false).chevron_right .. " Ran 1 command · Updated plan", 1, true))
      t.falsy(plan_text:find("step one", 1, true))

      local shown = State.new("t", "/proj")
      shown:append(thought("w1", "visible reasoning"))
      shown:append(tool("w2", "execute"))
      shown:append(agent("a1", "reply"))
      local shown_layout = full_layout(shown, cfg, { show_thoughts = true })
      local _, shown_meta = find_meta(shown_layout.meta, "work_summary")
      t.truthy(shown_meta)
      t.eq(true, shown_meta.expanded, "show_thoughts must expand runs containing thoughts")
      t.truthy(lines_text(shown_layout):find("visible reasoning", 1, true))
    end)

    t.it("rewinds across previous collapsed and expanded groups when an inner block invalidates the run", function()
      local cfg = config({ ui = { icons = false } })
      local mutations = {
        {
          name = "awaiting approval",
          apply = function(session, block)
            session:update(block, { awaiting = "approval" }, false)
          end,
        },
        {
          name = "in_progress",
          apply = function(session, block)
            session:update(block, { status = "in_progress" }, false)
          end,
        },
        {
          name = "plan boundary",
          apply = function(session, block)
            session:update(block, {
              kind = "plan",
              entries = { { content = "step one", status = "pending" } },
            }, false)
          end,
        },
      }
      for _, expanded in ipairs({ false, true }) do
        for _, mutation in ipairs(mutations) do
          local s = State.new("s", "/proj")
          s:track_changes()
          s:append({ id = "u", kind = "user", text = "question" })
          s:append(thought("w1", "reasoning"))
          local inner = s:append(tool("w2", "execute", { title = "cmd" }))
          s:append(tool("w3", "read", { raw_input = { path = "a.lua" } }))
          s:append(agent("a", "reply"))
          if expanded then
            s.expanded_work_groups["work:w1"] = true
          end
          local chat = Chat.new({ config = cfg })
          t.cleanup(function()
            pcall(chat.destroy, chat)
          end)
          chat:set_session(s)
          chat:render(true)
          local _, meta = find_meta(chat.meta, "work_summary")
          t.truthy(meta)
          t.eq(expanded, meta.expanded)

          mutation.apply(s, inner)
          chat:render()
          local ref = Chat.new({ config = cfg })
          t.cleanup(function()
            pcall(ref.destroy, ref)
          end)
          ref:set_session(s)
          ref:render(true)
          local label = (expanded and "expanded " or "collapsed ") .. mutation.name
          t.eq(
            table.concat(vim.api.nvim_buf_get_lines(ref.buf, 0, -1, false), "\n"),
            chat_text(chat),
            label .. ": dirty render diverged from full"
          )
          t.eq(vim.inspect(ref.meta), vim.inspect(chat.meta), label .. ": meta diverged from full")
          t.eq(nil, chat.line_starts["work:w1"], label .. ": stale group line start leaked")
          t.truthy(chat.line_starts.w1, label .. ": first work block disappeared from the render")
        end
      end
    end)

    t.it("snaps a history page boundary out of a work run", function()
      local cfg = config({ ui = { icons = false } })
      local s = State.new("paged", "/proj")
      s:append({ id = "u1", kind = "user", text = "question" })
      s:append(thought("w1", "reasoning"))
      s:append(tool("w2", "execute", { title = "build" }))
      s:append(agent("a1", "answer"))
      local layout = transcript.full(s, make_view(cfg), { first = 3, last = #s.blocks })
      local _, meta = find_meta(layout.meta, "work_summary")
      t.truthy(meta, "page starting inside the run must include the whole summary")
      t.eq("work:w1", meta.group_id)
      t.eq(layout.meta[1].page, -1)
      local text = lines_text(layout)
      t.truthy(text:find(icons.get(false).chevron_right .. " Ran 1 command", 1, true))
      t.falsy(text:find("Run Command · build", 1, true))
    end)

    t.it("syncs page.first when a paginated page boundary snaps to a run start", function()
      local cfg = config({
        ui = {
          icons = false,
          render = {
            lazy_syntax = true,
            pagination = { enabled = true, page_blocks = 2, max_blocks = 10, page_bytes = 4096 },
          },
        },
      })
      local s = State.new("paged", "/proj")
      s:track_changes()
      s:append({ id = "u1", kind = "user", text = "question" })
      s:append(agent("a0", "intro"))
      s:append(thought("w1", "reasoning"))
      s:append(tool("w2", "execute"))
      s:append(tool("w3", "read", { raw_input = { path = "a.lua" } }))
      s:append(agent("a1", "reply"))
      ensure_columns()
      local chat = Chat.new({ config = cfg })
      local win = vim.api.nvim_open_win(chat.buf, true, {
        relative = "editor",
        row = 0,
        col = 0,
        width = 78,
        height = 16,
      })
      chat.win = win
      chat:set_session(s)
      t.truthy(vim.wait(5000, function()
        return chat.render_version == s.version and not chat.layout_job
      end, 10))
      t.eq(3, chat.page.first, "page.first must follow the snapped run start")
      t.eq(6, chat.page.last)
      t.truthy(find_meta(chat.meta, "work_summary"))
      if vim.api.nvim_win_is_valid(win) then
        vim.api.nvim_win_close(win, true)
      end
      chat:destroy()
    end)

    t.it("opens replayed sessions with work already collapsed", function()
      local cfg = config({ ui = { icons = false } })
      local s = State.new("thread", "/proj")
      s.historical = true
      s.status = "idle"
      s:append({ id = "u1", kind = "user", text = "first" })
      s:append(thought("w1", "replayed reasoning"))
      s:append(tool("w2", "execute", { title = "echo" }))
      s:append(tool("w3", "read", { title = "a.lua", raw_input = { path = "a.lua" } }))
      s:append(agent("a1", "replayed answer"))
      local layout = full_layout(s, cfg)
      local _, meta = find_meta(layout.meta, "work_summary")
      t.truthy(meta)
      t.eq(false, meta.expanded)
      t.eq("work:w1", meta.group_id)
      local text = lines_text(layout)
      t.truthy(text:find(icons.get(false).chevron_right .. " Ran 1 command · Read 1 file", 1, true))
      t.falsy(text:find("replayed reasoning", 1, true))
      t.falsy(text:find("echo", 1, true))
      t.truthy(text:find("replayed answer", 1, true))
    end)
  end)

  t.describe("work summary interaction", function()
    t.it("toggles the group with <CR>, toggles inner tools independently and keeps the cursor anchored", function()
      local cfg = config({ ui = { icons = false } })
      local s = State.new("s", "/proj")
      s:track_changes()
      s:append({ id = "u", kind = "user", text = "question" })
      s:append(thought("w1", "plan it"))
      local inner_tool = s:append(tool("w2", "execute", {
        title = "cargo build",
        status = "completed",
        expanded = false,
        detail = "line one\nline two",
      }))
      s:append(agent("a", "answer"))

      ensure_columns()
      local chat = Chat.new({ config = cfg })
      local win = vim.api.nvim_open_win(chat.buf, true, {
        relative = "editor",
        row = 0,
        col = 0,
        width = 78,
        height = 16,
      })
      chat.win = win
      chat:set_session(s)
      chat:render(true)
      t.cleanup(function()
        if vim.api.nvim_win_is_valid(win) then
          vim.api.nvim_win_close(win, true)
        end
        pcall(chat.destroy, chat)
      end)

      local ic = icons.get(false)
      local summary_row, summary_meta = find_meta(chat.meta, "work_summary")
      t.truthy(summary_row)
      t.eq("work:w1", summary_meta.group_id)
      t.eq(false, summary_meta.expanded)
      local collapsed_lines = vim.api.nvim_buf_get_lines(chat.buf, 0, -1, false)
      t.eq(ic.chevron_right .. " Ran 1 command", collapsed_lines[summary_row])
      t.eq("", collapsed_lines[summary_row + 1])
      t.falsy(chat_text(chat):find("cargo build", 1, true))

      vim.api.nvim_win_set_cursor(win, { summary_row, 0 })
      t.truthy(chat:toggle_current())
      t.eq("work:w1", chat.keep_block)
      t.eq(true, s.expanded_work_groups["work:w1"])
      chat:render()
      local expanded_row, expanded_meta = find_meta(chat.meta, "work_summary")
      t.truthy(expanded_row)
      t.eq(true, expanded_meta.expanded)
      local expanded_lines = vim.api.nvim_buf_get_lines(chat.buf, 0, -1, false)
      t.eq(ic.chevron_down .. " Ran 1 command", expanded_lines[expanded_row])
      -- Expanded children stack compactly under the vertical guide rail (`│ `),
      -- followed by a single blank spacer before the assistant reply.
      t.match("^│ ", expanded_lines[expanded_row + 1])
      t.match("^│ ", expanded_lines[expanded_row + 2])
      t.eq("AdeWorkSummaryRail", chat.meta[expanded_row + 1].segments[1].group)
      t.eq("│", expanded_lines[expanded_row + 1]:sub(1, chat.meta[expanded_row + 1].segments[1].e))
      t.eq(expanded_row, vim.api.nvim_win_get_cursor(win)[1], "cursor moved off the summary header")
      t.eq(chat.line_starts["work:w1"], vim.api.nvim_win_get_cursor(win)[1])
      t.truthy(find_meta(chat.meta, "thought", function(entry)
        return entry.block_id == "w1"
      end))
      t.truthy(find_meta(chat.meta, "tool", function(entry)
        return entry.block_id == "w2"
      end))

      local tool_row
      for row, entry in ipairs(chat.meta) do
        if entry.kind == "tool" and entry.block_id == "w2" then
          tool_row = row
        end
      end
      t.truthy(tool_row)
      vim.api.nvim_win_set_cursor(win, { tool_row, 0 })
      t.truthy(chat:toggle_current())
      t.eq("w2", chat.keep_block)
      t.eq(true, inner_tool.expanded)
      t.eq(true, s.expanded_work_groups["work:w1"], "inner tool toggle must not fold the group")
      chat:render()
      local _, still_expanded = find_meta(chat.meta, "work_summary")
      t.eq(true, still_expanded.expanded)
      t.eq(chat.line_starts.w2, vim.api.nvim_win_get_cursor(win)[1], "inner toggle must keep its own cursor")
      -- Expanded inner card rows inset their background past `"│ "` so the
      -- vertical rail gutter stays unshaded.
      local renderer = require("ade.ui.buffer_renderer")
      local bg_marks = vim.api.nvim_buf_get_extmarks(chat.buf, renderer.ns_bg, 0, -1, { details = true })
      local card_marks = {}
      for _, mark in ipairs(bg_marks) do
        if mark[4].hl_group == "AdeCardBg" then
          card_marks[#card_marks + 1] = mark
          t.eq(#"│ ", mark[3], "inner tool card bg must start after the rail prefix")
        end
      end
      t.truthy(#card_marks > 0, "expanded inner tool card must paint AdeCardBg")
      -- Incremental render with expanded inner card must match a fresh full render.
      local ref = Chat.new({ config = cfg })
      ref:set_session(s)
      ref:render(true)
      t.eq(table.concat(vim.api.nvim_buf_get_lines(ref.buf, 0, -1, false), "\n"), chat_text(chat))
      t.eq(vim.inspect(ref.meta), vim.inspect(chat.meta))
      ref:destroy()

      local header_row = find_meta(chat.meta, "work_summary")
      vim.api.nvim_win_set_cursor(win, { header_row, 0 })
      t.truthy(chat:toggle_current())
      t.eq("work:w1", chat.keep_block)
      t.eq(nil, s.expanded_work_groups["work:w1"])
      chat:render()
      local _, collapsed_again = find_meta(chat.meta, "work_summary")
      t.eq(false, collapsed_again.expanded)
      t.eq(chat.line_starts["work:w1"], vim.api.nvim_win_get_cursor(win)[1])
      t.falsy(chat_text(chat):find("cargo build", 1, true))
    end)

    t.it("does not persist expanded_work_groups when toggling a show_thoughts-pinned summary", function()
      local cfg = config({ ui = { icons = false, show_thoughts = true } })
      local s = State.new("s", "/proj")
      s:track_changes()
      s:append(thought("w1", "visible reasoning"))
      s:append(tool("w2", "execute"))
      s:append(agent("a", "answer"))
      local chat = Chat.new({ config = cfg })
      local win = vim.api.nvim_get_current_win()
      local original_buf = vim.api.nvim_win_get_buf(win)
      vim.api.nvim_win_set_buf(win, chat.buf)
      chat.win = win
      t.cleanup(function()
        if vim.api.nvim_win_is_valid(win) and vim.api.nvim_buf_is_valid(original_buf) then
          pcall(vim.api.nvim_win_set_buf, win, original_buf)
        end
        pcall(chat.destroy, chat)
      end)
      chat:set_session(s)
      chat:render(true)
      local row, meta = find_meta(chat.meta, "work_summary")
      t.truthy(row)
      t.eq(true, meta.expanded, "show_thoughts pins the group open")
      t.truthy(chat_text(chat):find("visible reasoning", 1, true))
      vim.api.nvim_win_set_cursor(win, { row, 0 })
      t.truthy(chat:toggle_current())
      t.eq(nil, s.expanded_work_groups["work:w1"], "pinned header toggle must not pollute session state")
      chat:render()
      local _, pinned = find_meta(chat.meta, "work_summary")
      t.eq(true, pinned.expanded)
      t.truthy(chat_text(chat):find("visible reasoning", 1, true))
      chat:set_show_thoughts(false)
      local _, collapsed = find_meta(chat.meta, "work_summary")
      t.eq(false, collapsed.expanded)
      t.falsy(chat_text(chat):find("visible reasoning", 1, true))
    end)

    t.it("keeps work_summary rows as block-navigation stops", function()
      local cfg = config({ ui = { icons = false } })
      local s = State.new("s", "/proj")
      s:append(agent("a0", "intro"))
      s:append(tool("w1", "execute"))
      s:append(tool("w2", "read", { raw_input = { path = "a.lua" } }))
      s:append(agent("a1", "reply"))
      s:append(agent("a2", "tail"))
      ensure_columns()
      local chat = Chat.new({ config = cfg })
      local win = vim.api.nvim_open_win(chat.buf, true, {
        relative = "editor",
        row = 0,
        col = 0,
        width = 78,
        height = 16,
      })
      chat.win = win
      chat:set_session(s)
      chat:render(true)
      t.cleanup(function()
        if vim.api.nvim_win_is_valid(win) then
          vim.api.nvim_win_close(win, true)
        end
        pcall(chat.destroy, chat)
      end)
      local summary_row = find_meta(chat.meta, "work_summary")
      vim.api.nvim_win_set_cursor(win, { chat.line_starts.a0, 0 })
      chat:jump_block(1)
      t.eq(summary_row, vim.api.nvim_win_get_cursor(win)[1], "collapsed run must be one navigation stop")
      chat:jump_block(1)
      t.eq(chat.line_starts.a1, vim.api.nvim_win_get_cursor(win)[1], "hidden inner blocks must be skipped")
      chat:jump_block(-1)
      t.eq(summary_row, vim.api.nvim_win_get_cursor(win)[1], "going back lands on the collapsed summary")
      chat:jump_block(-1)
      t.eq(chat.line_starts.a0, vim.api.nvim_win_get_cursor(win)[1])

      vim.api.nvim_win_set_cursor(win, { chat.line_starts.a0, 0 })
      chat:jump_block(1)
      vim.api.nvim_win_set_cursor(win, { summary_row, 0 })
      t.truthy(chat:toggle_current())
      chat:render()
      local expanded_row = find_meta(chat.meta, "work_summary")
      vim.api.nvim_win_set_cursor(win, { expanded_row, 0 })
      chat:jump_block(1)
      t.eq(chat.line_starts.w1, vim.api.nvim_win_get_cursor(win)[1], "expanded header then first inner block")
      chat:jump_block(1)
      t.eq(chat.line_starts.w2, vim.api.nvim_win_get_cursor(win)[1])
      chat:jump_block(1)
      t.eq(chat.line_starts.a1, vim.api.nvim_win_get_cursor(win)[1])
      chat:jump_block(-1)
      t.eq(chat.line_starts.w2, vim.api.nvim_win_get_cursor(win)[1])
      chat:jump_block(-1)
      t.eq(chat.line_starts.w1, vim.api.nvim_win_get_cursor(win)[1])
      chat:jump_block(-1)
      t.eq(chat.line_starts["work:w1"], vim.api.nvim_win_get_cursor(win)[1], "backward jump reaches the header")
      chat:jump_block(-1)
      t.eq(chat.line_starts.a0, vim.api.nvim_win_get_cursor(win)[1])

      -- Viewport anchors use the stable group id across expand/collapse.
      chat.follow = false
      vim.api.nvim_win_set_cursor(win, { chat.line_starts["work:w1"], 0 })
      local saved = viewport.capture(chat)
      t.eq("work:w1", saved.cursor.id)
      s:toggle_work_group("work:w1")
      chat:render()
      viewport.restore(chat, saved)
      t.eq(
        chat.line_starts["work:w1"],
        vim.api.nvim_win_get_cursor(win)[1],
        "viewport restore lands on the summary row"
      )
      local collapsed = viewport.capture(chat)
      t.eq("work:w1", collapsed.cursor.id)
      s:toggle_work_group("work:w1")
      chat:render()
      viewport.restore(chat, collapsed)
      t.eq(chat.line_starts["work:w1"], vim.api.nvim_win_get_cursor(win)[1], "viewport restore survives expansion")
    end)
  end)

  t.describe("work summary state", function()
    t.it("matches numeric block ids when toggling a work group", function()
      local s = State.new("s", "/proj")
      s:track_changes()
      s:append(tool(42, "execute"))
      s:append(agent(43, "done"))
      s:toggle_work_group("work:42")
      t.eq(true, s.expanded_work_groups["work:42"])
      t.eq(1, s:changed_since(0), "the change log points at the numeric-id group")
      s:toggle_work_group("work:42")
      t.eq(nil, s.expanded_work_groups["work:42"])
    end)
  end)

  t.describe("work summary configuration and highlights", function()
    t.it("validates ui.work_summary defaults and invalid values", function()
      t.eq(true, Config.defaults.ui.work_summary.enabled)
      t.eq("on_reply", Config.defaults.ui.work_summary.trigger)
      t.eq(true, Config.defaults.ui.work_summary.include_thoughts)
      t.eq(false, Config.defaults.ui.work_summary.include_plan)
      t.eq(true, Config.defaults.ui.work_summary.show_chevron)
      local cfg = config({ ui = { work_summary = { trigger = "on_turn_end", enabled = false } } })
      t.eq("on_turn_end", cfg.ui.work_summary.trigger)
      t.eq(false, cfg.ui.work_summary.enabled)
      for _, change in ipairs({
        { work_summary = "off" },
        { work_summary = { enabled = "yes" } },
        { work_summary = { trigger = "later" } },
        { work_summary = { include_thoughts = 1 } },
        { work_summary = { include_plan = "yes" } },
        { work_summary = { show_chevron = 0 } },
      }) do
        t.raises(function()
          Config.validate(Config.merge(Config.defaults, { ui = change }))
        end, "work_summary")
      end
    end)

    t.it("renders compact vertical rail lines, card connectors and shifted syntax decorations", function()
      local cfg = config({ ui = { icons = false } })
      local s = State.new("rail", "/proj")
      s:append(tool("w1", "execute", {
        title = "first",
        status = "completed",
        expanded = true,
        detail = "hello",
      }))
      s:append(tool("w2", "read", {
        title = "lua/a.lua",
        status = "completed",
        expanded = false,
        raw_input = { path = "lua/a.lua" },
      }))
      s:append(agent("a1", "reply"))
      s.expanded_work_groups["work:w1"] = true
      local layout = full_layout(s, cfg)
      local rail_connector_found = false
      for row, line in ipairs(layout.lines) do
        if line == "│" and layout.meta[row].block_id == "w1" then
          rail_connector_found = true
          t.eq("AdeWorkSummaryRail", layout.meta[row].segments[1].group)
        end
      end
      t.truthy(rail_connector_found, "expanded non-last child card must emit a quiet rail connector")
      -- Last visible child (w2) is followed directly by a work_summary_spacer
      -- before the assistant reply.
      local w2_row = layout.starts.w2
      t.eq("work_summary_spacer", layout.meta[w2_row + 1].kind)
      t.eq("", layout.lines[w2_row + 1])
      t.eq(w2_row + 2, layout.starts.a1)

      -- Lazy syntax decorations shift by `#"│ "` bytes.
      local wrapped = work.wrap_child_lines({
        {
          text = "  local x = 1",
          bg = "AdeCardBg",
          decorations = { { source = "s", row = 0, offset = 2 } },
        },
        { text = "", segments = nil },
      }, { is_last = true })
      t.eq(1, #wrapped)
      t.eq("│   local x = 1", wrapped[1].text)
      t.eq(#"│ ", wrapped[1].bg_col)
      t.eq(2 + #"│ ", wrapped[1].decorations[1].offset)

      -- Long prose lines inside an expanded card hard-wrap under `│ ` so
      -- Neovim soft-wrapping never snaps back to col 0 or paints AdeCardBg
      -- across the vertical rail gutter.
      local long_wrapped = work.wrap_child_lines({
        {
          text = '  The user says "在不在？" (Are you there?). Simple greeting. Respond in Chinese, concise.',
          bg = "AdeCardBg",
          segments = {},
        },
      }, { is_last = true, width = 44 })
      t.truthy(#long_wrapped >= 2, "long card prose must wrap into multiple rail lines")
      for _, line in ipairs(long_wrapped) do
        t.match("^│   ", line.text, "every wrapped chunk must preserve rail and card indent")
        t.eq(#"│ ", line.bg_col, "every wrapped chunk must inset AdeCardBg past the rail")
        t.truthy(vim.api.nvim_strwidth(line.text) <= 46, "wrapped chunk exceeded rail + budget: " .. line.text)
      end
    end)

    t.it("registers the Work Summary highlight groups and lifts low-contrast dark themes", function()
      t.eq("AdeMuted", highlights.groups.AdeWorkSummaryMuted.link)
      t.eq("AdeWorkSummaryMuted", highlights.groups.AdeWorkSummaryCount.link)
      t.eq("AdeSeparator", highlights.groups.AdeWorkSummarySep.link)
      t.eq("AdeSeparator", highlights.groups.AdeWorkSummaryChevron.link)
      t.eq("DiagnosticInfo", highlights.groups.AdeWorkSummaryChevronExpanded.link)
      t.eq("AdeWorkSummarySep", highlights.groups.AdeWorkSummaryRail.link)
      t.eq("AdeToolError", highlights.groups.AdeWorkSummaryError.link)

      vim.cmd("hi clear")
      vim.api.nvim_set_hl(0, "Normal", { fg = "#eeffff", bg = "#212121" })
      vim.api.nvim_set_hl(0, "Comment", { fg = "#4a4a4a", italic = true })
      vim.api.nvim_set_hl(0, "NonText", { fg = "#353535" })
      highlights.setup()

      t.eq("DiagnosticInfo", vim.api.nvim_get_hl(0, { name = "AdeWorkSummaryChevronExpanded" }).link)
      t.eq("AdeToolError", vim.api.nvim_get_hl(0, { name = "AdeWorkSummaryError" }).link)
      local muted = vim.api.nvim_get_hl(0, { name = "AdeWorkSummaryMuted", link = false })
      local count = vim.api.nvim_get_hl(0, { name = "AdeWorkSummaryCount", link = false })
      local sep = vim.api.nvim_get_hl(0, { name = "AdeWorkSummarySep", link = false })
      local chevron = vim.api.nvim_get_hl(0, { name = "AdeWorkSummaryChevron", link = false })
      local rail = vim.api.nvim_get_hl(0, { name = "AdeWorkSummaryRail", link = false })
      local tool_tag = vim.api.nvim_get_hl(0, { name = "AdeToolTag", link = false })
      local tool_title = vim.api.nvim_get_hl(0, { name = "AdeToolTitle", link = false })

      t.truthy(muted.fg and muted.fg > 0x4a4a4a, "AdeWorkSummaryMuted should lift above dim Comment")
      t.falsy(muted.italic, "AdeWorkSummaryMuted should stay upright")
      t.truthy(count.fg and count.fg > muted.fg, "AdeWorkSummaryCount should read brighter than Muted")
      t.eq(true, count.bold, "AdeWorkSummaryCount should be bold")
      t.falsy(count.italic, "AdeWorkSummaryCount should stay upright")
      t.truthy(sep.fg and sep.fg > 0x353535, "AdeWorkSummarySep should lift above near-invisible NonText")
      t.truthy(
        rail.fg and rail.fg > 0x353535 and rail.fg < muted.fg,
        "AdeWorkSummaryRail should stay quieter than text"
      )
      t.truthy(chevron.fg and chevron.fg > 0x4a4a4a, "AdeWorkSummaryChevron should lift above dim Comment")
      t.truthy(tool_tag.fg and tool_tag.fg > 0x4a4a4a, "AdeToolTag should lift above dim Comment")
      t.truthy(tool_title.fg and tool_title.fg > tool_tag.fg, "AdeToolTitle should read clearer than AdeToolTag")

      highlights.setup({ AdeWorkSummaryCount = { fg = "#abcdef" } })
      t.eq(0xabcdef, vim.api.nvim_get_hl(0, { name = "AdeWorkSummaryCount", link = false }).fg)
      highlights.setup()
    end)
  end)
end
