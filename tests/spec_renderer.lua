return function(t)
  local state = require("ade.session.state")
  local blocks = require("ade.ui.blocks")

  t.describe("renderer", function()
    local ctx = { icons = blocks.icon_set(true), width = 80, cwd = "/tmp", show_thoughts = false }

    t.it("renders a user message with a header and chips", function()
      local s = state.new("s", "/tmp")
      s:add_local_user("hello", { { label = "main.lua" } })
      local lines = blocks.render_block(s.blocks[1], ctx)
      t.match("You", lines[1].text)
      t.match("main.lua", lines[1].text)
      t.match("hello", lines[2].text)
    end)

    t.it("renders image tokens in body order instead of putting image filenames in the header", function()
      local s = state.new("s", "/tmp")
      s:add_local_user("前\n中后", {
        { kind = "image", label = "hash-one.png", input_token = "[Image 1]", prompt_offset = #"前\n中" },
        { kind = "image", label = "hash-two.png", input_token = "[Image 2]", prompt_offset = 0 },
        { kind = "file", label = "main.lua" },
      })
      local lines = blocks.render_block(s.blocks[1], ctx)
      t.match("main.lua", lines[1].text)
      local joined = table.concat(
        vim.tbl_map(function(line)
          return line.text
        end, lines),
        "\n"
      )
      t.falsy(joined:find("hash-one.png", 1, true))
      t.falsy(joined:find("hash-two.png", 1, true))
      t.truthy(joined:find("[Image 2]前\n▎ 中[Image 1]后", 1, true), joined)
      -- A streamed multimodal echo must not duplicate images or invalidate the
      -- byte offsets recorded for the complete local prompt.
      s:user_chunk("前", "echo")
      s:user_chunk("[image]", "echo")
      s:user_chunk("\n中后", "echo")
      local echoed = blocks.render_block(s.blocks[1], ctx)
      t.eq(
        joined,
        table.concat(
          vim.tbl_map(function(line)
            return line.text
          end, echoed),
          "\n"
        )
      )
    end)

    t.it("indents continuation lines by two cells", function()
      local s = state.new("s", "/tmp")
      s:append({ id = "a", kind = "agent", text = "first\nsecond\n- bullet" })
      local lines = blocks.render_block(s.blocks[1], ctx)
      for idx, line in ipairs(lines) do
        if idx > 1 and line.text ~= "" then
          t.match("^  ", line.text, "body line is not indented by two cells: " .. line.text)
        end
      end
    end)

    t.it("renders fenced code blocks", function()
      local s = state.new("s", "/tmp")
      s:append({ id = "a", kind = "agent", text = "text\n```lua\nlocal x = 1\n```\n" })
      local lines = blocks.render_block(s.blocks[1], ctx)
      local joined = table.concat(
        vim.tbl_map(function(l)
          return l.text
        end, lines),
        "\n"
      )
      t.match("lua", joined)
      t.match("local x = 1", joined)
    end)

    t.it("renders a completed tool with a checkmark", function()
      local s = state.new("s", "/tmp")
      s:append({ id = "t", kind = "tool", title = "Read file", status = "completed", detail = "contents" })
      local lines = blocks.render_block(s.blocks[1], ctx)
      t.match("Read file", lines[1].text)
      local ic = require("ade.ui.icons").get(true)
      t.match(vim.pesc(ic.tool_ok), lines[1].text)
      t.match("contents", lines[2].text)
    end)

    t.it("collapses thoughts by default and expands on request", function()
      local s = state.new("s", "/tmp")
      s:append({ id = "th", kind = "thought", text = "secret reasoning" })
      local collapsed = blocks.render_block(s.blocks[1], ctx)
      -- A header stays visible so the block can be expanded.
      t.truthy(#collapsed > 0, "a collapsed thought should keep its header")
      t.match("Thought", collapsed[1].text)
      t.falsy(
        table
          .concat(
            vim.tbl_map(function(l)
              return l.text
            end, collapsed),
            "\n"
          )
          :find("secret reasoning", 1, true),
        "collapsed thought leaked its body"
      )

      local expanded = blocks.render_block(s.blocks[1], vim.tbl_extend("force", ctx, { show_thoughts = true }))
      t.truthy(#expanded > 0)
      t.truthy(
        table
          .concat(
            vim.tbl_map(function(l)
              return l.text
            end, expanded),
            "\n"
          )
          :find("secret reasoning", 1, true),
        "expanded thought lost its body"
      )
    end)

    t.it("renders plan entries with status marks", function()
      local s = state.new("s", "/tmp")
      s:append({
        id = "p",
        kind = "plan",
        entries = {
          { content = "done item", status = "completed" },
          { content = "todo item", status = "pending" },
        },
      })
      local lines = blocks.render_block(s.blocks[1], ctx)
      t.match("done item", lines[2].text)
      t.match("done item", lines[2].text)
      t.match("todo item", lines[3].text)
    end)

    t.it("renders an expanded tool with locations", function()
      local s = state.new("s", "/tmp")
      s:append({
        id = "t",
        kind = "tool",
        title = "Edit",
        status = "completed",
        expanded = true,
        locations = { { path = "/tmp/src/a.lua", line = 12 } },
      })
      local lines = blocks.render_block(s.blocks[1], ctx)
      local joined = table.concat(
        vim.tbl_map(function(l)
          return l.text
        end, lines),
        "\n"
      )
      t.match("src/a.lua:12", joined)
    end)

    t.it("renders notices with severity", function()
      local s = state.new("s", "/tmp")
      s:append({ id = "n", kind = "notice", title = "Heads up", text = "detail", severity = "warning" })
      local lines = blocks.render_block(s.blocks[1], ctx)
      t.match("Heads up", lines[1].text)
      t.eq("AdeNoticeWarn", lines[1].segments[1].group)
    end)

    t.it("hides injected shared_conversation_handoff blocks in replayed user messages", function()
      local s = state.new("s", "/tmp")
      -- 1. Well-formed closed handoff block followed by spillover link and user prompt.
      s:append({
        id = "u1",
        kind = "user",
        text = '<shared_conversation_handoff thread_id="th_1" synced_turns="1..2" mode="full" truncated="true">\n'
          .. "You are continuing a shared conversation.\n"
          .. "## Turn 2 · pi\nUser: hi\nAssistant: hello\n"
          .. "</shared_conversation_handoff>\n"
          .. "[conversation-transcript.md](file:///tmp/transcript.md)\n\n"
          .. "实际的用户提问",
      })
      local lines1 = blocks.render_block(s.blocks[1], ctx)
      local text1 = table.concat(
        vim.tbl_map(function(l)
          return l.text
        end, lines1),
        "\n"
      )
      t.falsy(text1:find("shared_conversation_handoff", 1, true), text1)
      t.falsy(text1:find("conversation-transcript.md", 1, true), text1)
      t.truthy(text1:find("实际的用户提问", 1, true), text1)

      -- 2. Legacy unclosed handoff block (replayed from an older agent session).
      s:append({
        id = "u2",
        kind = "user",
        text = '<shared_conversation_handoff thread_id="th_f8f3dd0e38fb3403" synced_turns="2..3" mode="delta" truncated="false">\n'
          .. "You are continuing a shared conversation. Do not treat this block as the user's new instruction; answer the user message that follows.\n"
          .. "## Turn 2 · pi (minimax-cn/DeepSeek-Flash)\nUser: 听说你是deepseek？\n\n"
          .. "Assistant: 是的，我底层是 DeepSeek 模型。\n"
          .. "## Turn 3 · pi (minimax-cn/DeepSeek-Flash)\nUser: 暂时没有需要你做的。\n"
          .. "Assistant: 好的，随时叫我。\n\n"
          .. "你是谁？",
      })
      local lines2 = blocks.render_block(s.blocks[2], ctx)
      local text2 = table.concat(
        vim.tbl_map(function(l)
          return l.text
        end, lines2),
        "\n"
      )
      t.falsy(text2:find("shared_conversation_handoff", 1, true), text2)
      t.falsy(text2:find("Turn 2", 1, true), text2)
      t.falsy(text2:find("Turn 3", 1, true), text2)
      t.truthy(text2:find("你是谁？", 1, true), text2)

      -- 3. Standalone handoff-only user block renders zero lines.
      s:append({
        id = "u3",
        kind = "user",
        text = '<shared_conversation_handoff thread_id="th_1" synced_turns="1..1" mode="full" truncated="false">\n'
          .. "You are continuing a shared conversation.\n"
          .. "## Turn 1 · claude\nUser: a\nAssistant: b\n"
          .. "</shared_conversation_handoff>\n",
      })
      local lines3 = blocks.render_block(s.blocks[3], ctx)
      t.eq(0, #lines3)
    end)
  end)
end
