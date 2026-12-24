-- Tests for the inline Markdown scanner. Delimiters are concealed rather than
-- deleted, so every assertion also checks that the returned ranges stay within
-- the untouched text.
return function(t)
  local markdown = require("ade.ui.markdown")

  ---Collect the visible text of a line: concealed ranges removed.
  ---@param line string
  ---@param segments table[]
  ---@return string
  local function visible(line, segments)
    local hide = {}
    for _, seg in ipairs(segments) do
      if seg.conceal then
        for i = seg.s + 1, seg.e do
          hide[i] = true
        end
      end
    end
    local out = {}
    for i = 1, #line do
      if not hide[i] then
        out[#out + 1] = line:sub(i, i)
      end
    end
    return table.concat(out)
  end

  ---Group of the segment covering byte `i` (0-based), or nil.
  ---Later segments win, mirroring how overlapping extmarks stack at equal
  ---priority (the markup segment is emitted after the base range).
  local function group_at(segments, i)
    local found
    for _, seg in ipairs(segments) do
      if not seg.conceal and i >= seg.s and i < seg.e then
        found = seg.group
      end
    end
    return found
  end

  local function find(text)
    return text
  end

  t.describe("inline markdown", function()
    t.it("leaves plain text alone", function()
      local line = find("just some words")
      local segs = markdown.parse_inline(line, "AdeAssistant")
      t.eq(line, visible(line, segs))
      t.eq("AdeAssistant", group_at(segs, 0))
    end)

    t.it("handles empty input", function()
      t.eq(1, #markdown.parse_inline("", "AdeAssistant"))
    end)

    t.it("conceals bold delimiters and styles the body", function()
      local line = "a **bold** word"
      local segs = markdown.parse_inline(line, "AdeAssistant")
      t.eq("a bold word", visible(line, segs))
      t.eq("AdeBold", group_at(segs, line:find("bold") - 1))
    end)

    t.it("conceals italic delimiters", function()
      local line = "an *italic* word"
      local segs = markdown.parse_inline(line, "AdeAssistant")
      t.eq("an italic word", visible(line, segs))
      t.eq("AdeItalic", group_at(segs, line:find("italic") - 1))
    end)

    t.it("prefers ** over * when both are possible", function()
      local line = "**strong**"
      local segs = markdown.parse_inline(line, "AdeAssistant")
      t.eq("strong", visible(line, segs))
      t.eq("AdeBold", group_at(segs, 2))
    end)

    t.it("handles strikethrough", function()
      local line = "~~gone~~"
      local segs = markdown.parse_inline(line, "AdeAssistant")
      t.eq("gone", visible(line, segs))
      t.eq("AdeStrike", group_at(segs, 2))
    end)

    t.it("conceals backticks and styles inline code", function()
      local line = "run `ls -la` now"
      local segs = markdown.parse_inline(line, "AdeAssistant")
      t.eq("run ls -la now", visible(line, segs))
      t.eq("AdeMdCode", group_at(segs, line:find("ls") - 1))
    end)

    t.it("does not parse markup inside inline code", function()
      local line = "`a **b** c`"
      local segs = markdown.parse_inline(line, "AdeAssistant")
      t.eq("a **b** c", visible(line, segs))
      -- The whole code span keeps the code group.
      t.eq("AdeMdCode", group_at(segs, 2))
      for _, seg in ipairs(segs) do
        t.falsy(seg.group == "AdeBold", "bold inside code must not be applied")
      end
    end)

    t.it("renders a link as its label", function()
      local line = "see [docs](https://example.com) here"
      local segs = markdown.parse_inline(line, "AdeAssistant")
      t.eq("see docs here", visible(line, segs))
      t.eq("AdeMdLink", group_at(segs, line:find("docs") - 1))
    end)

    t.it("leaves an unclosed delimiter as text", function()
      local line = "a **b"
      local segs = markdown.parse_inline(line, "AdeAssistant")
      t.eq("a **b", visible(line, segs))
    end)

    t.it("leaves an unclosed backtick as text", function()
      local line = "run `ls"
      local segs = markdown.parse_inline(line, "AdeAssistant")
      t.eq("run `ls", visible(line, segs))
    end)

    t.it("does not italicise snake_case identifiers", function()
      local line = "call some_function_name now"
      local segs = markdown.parse_inline(line, "AdeAssistant")
      t.eq("call some_function_name now", visible(line, segs))
      t.eq("AdeAssistant", group_at(segs, line:find("some_function") - 1))
    end)

    t.it("does not italicise arithmetic", function()
      local line = "2*3*4 equals 24"
      local segs = markdown.parse_inline(line, "AdeAssistant")
      t.eq("2*3*4 equals 24", visible(line, segs))
    end)

    t.it("keeps offsets correct around multibyte text", function()
      local line = "中文 **粗体** 结束"
      local segs = markdown.parse_inline(line, "AdeAssistant")
      t.eq("中文 粗体 结束", visible(line, segs))
      local byte = line:find("粗")
      t.eq("AdeBold", group_at(segs, byte - 1))
    end)

    t.it("finds segments in source order", function()
      local line = "**a** and `b`"
      local segs = markdown.parse_inline(line, "AdeAssistant")
      local last_conceal = -1
      for _, seg in ipairs(segs) do
        if seg.conceal then
          t.truthy(seg.s >= last_conceal, "segments are out of order")
          last_conceal = seg.s
        end
      end
    end)

    t.it("reports conceal presence", function()
      t.truthy(markdown.has_conceal(markdown.parse_inline("**x**", "A")))
      t.falsy(markdown.has_conceal(markdown.parse_inline("plain", "A")))
    end)

    t.it("keeps every range within the line", function()
      local cases = {
        "**bold**",
        "`code`",
        "[l](u)",
        "~~s~~",
        "a *b* c **d** e `f` g",
        "中文 **粗体** 和 *斜体*",
        "**",
        "``",
        "[]()",
      }
      for _, line in ipairs(cases) do
        for _, seg in ipairs(markdown.parse_inline(line, "A")) do
          t.truthy(seg.s >= 0, "negative start in " .. line)
          t.truthy(seg.e <= #line, "end past the line in " .. line)
          t.truthy(seg.e >= seg.s, "inverted range in " .. line)
        end
      end
    end)
  end)

  t.describe("rendered blocks", function()
    local blocks = require("ade.ui.blocks")
    local state = require("ade.session.state")

    local function render(text)
      local s = state.new("s", "/tmp")
      s:append({ id = "a", kind = "agent", text = text })
      return blocks.render_block(s.blocks[1], {
        icons = blocks.icon_set(true),
        width = 80,
        cwd = "/tmp",
        show_thoughts = false,
      })
    end

    t.it("keeps conceal segments through rendering", function()
      local lines = render("a **bold** word")
      local concealed = 0
      for _, seg in ipairs(lines[2].segments or {}) do
        if seg.conceal then
          concealed = concealed + 1
        end
      end
      t.eq(2, concealed, "bold delimiters should be concealed after rendering")
    end)

    t.it("renders blockquotes with a vertical bar and styled bullets", function()
      local lines = render("> quoted wisdom\n- bullet item")
      local quote_line, bullet_line
      for _, line in ipairs(lines) do
        if line.text:find("quoted wisdom", 1, true) then
          quote_line = line
        elseif line.text:find("bullet item", 1, true) then
          bullet_line = line
        end
      end
      t.truthy(quote_line)
      t.match("^  ▎ quoted wisdom", quote_line.text)
      t.eq("AdeQuoteBar", quote_line.segments[1].group)
      t.truthy(bullet_line)
      t.match("^  • bullet item", bullet_line.text)
      t.eq("AdeMdBullet", bullet_line.segments[1].group)
    end)

    t.it("keeps conceal segments inside thoughts", function()
      local s = state.new("s", "/tmp")
      s:append({ id = "t", kind = "thought", text = "uses `code` here" })
      local lines = blocks.render_block(s.blocks[1], {
        icons = blocks.icon_set(true),
        width = 80,
        cwd = "/tmp",
        show_thoughts = true,
      })
      local groups, concealed = {}, 0
      for _, line in ipairs(lines) do
        for _, seg in ipairs(line.segments or {}) do
          if seg.conceal then
            concealed = concealed + 1
          elseif seg.group then
            groups[seg.group] = true
          end
        end
      end
      t.eq(2, concealed, "backticks should be concealed inside a thought")
      t.truthy(groups["AdeMdCode"], "inline code lost its style inside a thought")
    end)
  end)

  t.describe("headings", function()
    local blocks = require("ade.ui.blocks")
    local state = require("ade.session.state")

    t.it("gives a heading in the body its level group", function()
      local expected = { "AdeH1", "AdeH2", "AdeH3", "AdeH4" }
      for level = 1, 4 do
        local s = state.new("s", "/tmp")
        -- A leading paragraph keeps the heading off the first line, so it stays
        -- body content rather than the turn's title.
        s:append({ id = "a", kind = "agent", text = "intro\n\n" .. string.rep("#", level) .. " Title" })
        local lines = blocks.render_block(s.blocks[1], {
          icons = blocks.icon_set(true),
          width = 80,
          cwd = "/tmp",
          show_thoughts = false,
        })
        local found = nil
        for _, line in ipairs(lines) do
          if line.text:find("Title", 1, true) then
            found = line
            break
          end
        end
        t.truthy(found, "heading text missing")
        local groups = {}
        for _, seg in ipairs(found.segments or {}) do
          groups[seg.group] = true
        end
        t.truthy(groups[expected[level]], "heading level " .. level .. " lost its group")
      end
    end)

    t.it("styles a heading that opens the turn as the block title", function()
      local s = state.new("s", "/tmp")
      s:append({ id = "a", kind = "agent", text = "## 总体结论\nbody" })
      local lines = blocks.render_block(s.blocks[1], {
        icons = blocks.icon_set(true),
        width = 80,
        cwd = "/tmp",
        show_thoughts = false,
      })
      local groups = {}
      for _, seg in ipairs(lines[1].segments or {}) do
        groups[seg.group] = true
      end
      t.truthy(groups["AdeAssistantIcon"], "the glyph keeps its own group")
      t.truthy(groups["AdeAssistantTitle"], "the opening heading should be the block title")
      t.falsy(groups["AdeH2"], "the opening heading should not keep its body group")
    end)

    t.it("separates the user glyph from the user label", function()
      local s = state.new("s", "/tmp")
      s:append({ id = "u", kind = "user", text = "hello" })
      local lines = blocks.render_block(s.blocks[1], {
        icons = blocks.icon_set(true),
        width = 80,
        cwd = "/tmp",
        show_thoughts = false,
      })
      local groups = {}
      for _, seg in ipairs(lines[1].segments or {}) do
        groups[seg.group] = true
      end
      t.truthy(groups["AdeUserIcon"], "the user glyph needs its own group")
      t.truthy(groups["AdeUserTitle"], "the user label needs its own group")
    end)
  end)
end
