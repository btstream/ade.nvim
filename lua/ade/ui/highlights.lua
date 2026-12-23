-- Semantic highlight groups.
--
-- Everything here is static: each group links to one of Neovim's own groups, so
-- the panel looks like any other buffer and follows the colorscheme without this
-- module inspecting colours at runtime.
--
-- Content groups (`AdeBold`, `AdeH1`, ...) link to the treesitter `@markup.*`
-- captures on purpose. A bold word, a heading or a quote therefore renders the
-- same in the transcript as it does in an ordinary Markdown buffer, including
-- under themes that only define the generic captures.
--
-- Two ways to customise, both of which win over these defaults:
--
--   * `ui.highlights` in `setup()` — a table of group -> definition
--   * `vim.api.nvim_set_hl(0, "AdeUser", { fg = "#ff0000" })` at any time
--
-- The defaults are applied with `default = true` (`:hi-default`), which never
-- replaces a group that already exists.
local M = {}

M.groups = {
  AdeNormal = { link = "Normal" },
  AdeMuted = { link = "Comment" },
  AdeBorder = { link = "FloatBorder" },
  AdeTitle = { link = "Title" },
  AdeChatAgentName = { link = "AdeTitle" },
  AdeChatSessionName = { link = "AdeNormal" },

  -- Team dashboard v2: one colour per role label, one background per board
  -- column. Users can override any of these groups directly.
  AdeTeamRole1 = { link = "Function" },
  AdeTeamRole2 = { link = "String" },
  AdeTeamRole3 = { link = "Constant" },
  AdeTeamRole4 = { link = "Type" },
  AdeTeamRole5 = { link = "Identifier" },
  AdeTeamRole6 = { link = "Special" },
  AdeTeamLeader = { link = "Title" },
  AdeTeamMuted = { link = "Comment" },
  AdeBoardColumn1 = { fg = "#11111b", bg = "#89b4fa" },
  AdeBoardColumn2 = { fg = "#11111b", bg = "#a6e3a1" },
  AdeBoardColumn3 = { fg = "#11111b", bg = "#f9e2af" },
  AdeBoardColumn4 = { fg = "#11111b", bg = "#f5c2e7" },
  AdeBoardColumn5 = { fg = "#11111b", bg = "#94e2d5" },
  AdeBoardColumn6 = { fg = "#11111b", bg = "#cba6f7" },
  AdeBoardCard = { link = "NormalFloat" },
  AdeBoardCardBorder = { link = "FloatBorder" },
  AdeBoardCardCursor = { link = "Search" },

  -- Toolbar. The panel maps `WinBar` to `AdeToolbar`, so a region that only
  -- sets a foreground still paints the bar's background: the bar reads as one
  -- strip, and only the glyph colour changes between states.
  AdeToolbar = { link = "Normal" },
  -- Only a foreground: the background is inherited from `AdeToolbar` via the
  -- `%$...$` markup, so there is nothing to set here.
  AdeToolbarAccent = { fg = "fg" },
  -- Modes are badges with a distinct foreground on a dark background.
  AdeToolbarModeDefault = { link = "AdeToolbarModeClaudeDefault" },
  AdeToolbarModePlan = { bg = "None", fg = "#ffcb6b" },
  AdeToolbarModeBuild = { bg = "None", fg = "#c792ea" },
  -- Claude mode badges: independent defaults for each ACP mode.
  AdeToolbarModeClaudeDefault = { bg = "None", fg = "#82aaff" },
  AdeToolbarModeClaudeAcceptEdits = { bg = "None", fg = "#c3e88d" },
  AdeToolbarModeClaudePlan = { bg = "None", fg = "#ffcb6b" },
  AdeToolbarModeClaudeAuto = { bg = "None", fg = "#c792ea" },
  AdeToolbarModeClaudeBypassPermissions = { bg = "#212121", fg = "#ff5370" },
  -- Statuses are plain glyphs. Idle is just the bar's own text colour: no
  -- emphasis means no special colour, and it is readable by construction.
  -- (`Comment` would be tempting but is tuned for prose on `Normal`.) The other
  -- states take their theme diagnostic colour.
  AdeToolbarIdle = { link = "Normal" },
  AdeToolbarRunning = { link = "DiagnosticInfo" },
  AdeToolbarWaiting = { link = "DiagnosticWarn" },
  AdeToolbarCancelling = { link = "DiagnosticError" },

  AdeUser = { link = "Function" },
  AdeUserChip = { link = "Visual" },
  AdeInputImage = { fg = "#292929", bg = "#ffcc80", bold = true },
  AdeInputPaste = { link = "AdeInputImage" },
  AdeInputMention = { link = "AdeLink" },

  -- Inline editing. The prompt is a modal-looking float; pending hunks take the
  -- warning colour and the current one the info colour.
  AdeInlinePrompt = { link = "InputUIFloatWinNormal" },
  AdeInlineBorder = { link = "InputUIFloatBorder" },
  AdeInlineTitle = { link = "FloatTitle" },
  AdeInlineBanner = { link = "Comment" },
  -- Shared diff roles. Card rows paint these as a background; the review links
  -- its hunk and bar groups to them, so one override reaches every diff surface.
  -- They follow the theme's own diff colours on purpose: the plugin does no
  -- colour maths at runtime.
  AdeDiffAdd = { link = "DiffAdd" },
  AdeDiffDelete = { link = "DiffDelete" },
  AdeDiffModify = { link = "DiffChange" },
  -- Side-by-side review. The columns are padded scratch buffers, not Vim
  -- diff windows, so these are the only surfaces a review paints.
  AdeReviewNormal = { link = "Normal" },
  -- Filler rows: a hatch in a fixed subdued grey, visible on themes whose
  -- `DiffDelete` sets no foreground.
  AdeReviewFiller = { fg = "#5c6370" },
  AdeReviewGutter = { link = "LineNr" },
  AdeReviewGutterCur = { link = "CursorLineNr" },
  AdeReviewFold = { link = "Folded" },
  AdeReviewFoldCol = { link = "FoldColumn" },
  AdeReviewEob = { link = "Normal" },
  AdeReviewSep = { link = "WinSeparator" },
  -- The cursor row, mirrored into every column by `cursorbind`. The background
  -- is copied from `CursorLine` without its underline (see `define_review`).
  AdeReviewCursorLine = { link = "CursorLine" },
  -- Pane headers: a badge saying which side this is, its label and, on the
  -- result column, the decision count.
  AdeReviewBadgeOriginal = { link = "Comment" },
  AdeReviewBadgeResult = { link = "DiagnosticInfo" },
  AdeReviewBadgeProposal = { link = "DiagnosticOk" },
  AdeReviewPath = { link = "Comment" },
  AdeReviewVersion = { link = "NonText" },
  -- Row surfaces. No foreground: syntax colours remain in charge of the text.
  -- The original column shows what goes away, the proposal what comes in, the
  -- result what is still undecided. Backgrounds are copied from the theme's
  -- diff groups in `define_review`.
  AdeReviewAdd = { link = "AdeDiffAdd" },
  AdeReviewDelete = { link = "AdeDiffDelete" },
  AdeReviewPending = { link = "AdeDiffModify" },
  -- Characters that changed inside a paired row.
  AdeReviewAddText = { link = "DiffText" },
  AdeReviewDeleteText = { link = "DiffText" },
  -- A side that lost the decision: the replaced original or the dropped
  -- proposal. A foreground, so it overrides syntax colours.
  AdeReviewDimmed = { link = "Comment" },
  -- The one-cell state bar beside every row of a hunk, in every column.
  AdeReviewStatePending = { link = "DiagnosticWarn" },
  AdeReviewStateCurrent = { link = "DiagnosticInfo" },
  AdeReviewStateAccepted = { link = "AdeInlineAccepted" },
  AdeReviewStateRejected = { link = "AdeInlineRejected" },
  -- Key hints after the hunk under the cursor.
  AdeReviewHint = { link = "Comment" },
  AdeInlineAccepted = { link = "DiagnosticOk" },
  AdeInlineRejected = { link = "ErrorMsg" },
  AdeAssistant = { link = "Normal" },
  -- The block header is split in two so the glyph and the label can be coloured
  -- independently: the icon marks who is speaking, the title names the turn.
  -- Both default to the speaker's own colour, which keeps the header reading as
  -- one unit until someone deliberately splits them.
  AdeUserIcon = { link = "AdeUser" },
  AdeUserTitle = { link = "AdeUserIcon" },
  AdeAssistantIcon = { link = "Keyword" },
  AdeAssistantTitle = { link = "Keyword" },
  -- Thoughts are quiet reasoning text; there is no standard capture for them.
  AdeThought = { link = "@markup.raw" },
  -- Tool headers label a call, they are not the content, so they stay quiet.
  AdeToolTitle = { link = "Comment" },
  AdeToolTag = { link = "Comment" },

  -- There is deliberately no `AdeToolBody` group: card body text must inherit
  -- whatever is behind it so the card's own background shows through.
  --
  -- Both surfaces come from theme groups rather than a colour blended at
  -- runtime. `CursorLine` is the raised one, `NormalFloat` the sunken one, so a
  -- code block inside a card still reads as a separate region.
  AdeCardBg = { link = "CursorLine" },
  AdeCodeBlockBg = { link = "NormalFloat" },
  -- Diffs inside a tool card. The line colour is the diff background itself, so
  -- a change reads like it does in a review window; the sign gets its own group
  -- because some themes only colour the background.
  AdeDiffAddSign = { link = "DiffAdd" },
  AdeDiffRemoveSign = { link = "DiffDelete" },
  AdeDiffHunk = { link = "@label" },
  AdeDiffMeta = { link = "Comment" },
  AdeDiffFile = { link = "Title" },
  -- Same captures a Markdown buffer uses for a fenced block's info string and
  -- for table borders, so both look identical to a `.md` file.
  AdeCodeLang = { link = "@label" },

  AdeTableHead = { link = "@markup.heading" },
  -- The frame is chrome, not content: one quiet grey group for every border
  -- character. `@punctuation.special` would be the Markdown-parity choice, but
  -- themes colour it as an accent (orange under gruvbox), which turns a table
  -- into a neon grid.
  AdeTableBorder = { link = "NonText" },

  AdeToolRunning = { link = "DiagnosticWarn" },
  AdeToolSuccess = { link = "DiagnosticOk" },
  AdeToolError = { link = "DiagnosticError" },
  AdeToolCancelled = { link = "Comment" },
  -- Work Summary (collapsible thought/tool runs inside a thread).
  -- Muted/Count derive upright Comment fg in `define_derived` so themes with
  -- italic comments do not produce slanted/upright oscillation on one line.
  AdeWorkSummaryMuted = { link = "AdeMuted" },
  AdeWorkSummaryCount = { link = "AdeWorkSummaryMuted" },
  AdeWorkSummarySep = { link = "AdeSeparator" },
  AdeWorkSummaryChevron = { link = "AdeSeparator" },
  AdeWorkSummaryChevronExpanded = { link = "DiagnosticInfo" },
  AdeWorkSummaryError = { link = "AdeToolError" },
  -- Shared-thread transition & context handoff rows.
  AdeThreadSwitchIcon = { link = "DiagnosticInfo" },
  AdeThreadSwitchMuted = { link = "AdeWorkSummaryMuted" },
  AdeThreadSwitchAccent = { link = "AdeWorkSummaryCount" },
  AdeThreadHandoffMuted = { link = "AdeWorkSummaryMuted" },
  AdeThreadHandoffMeta = { link = "AdeWorkSummaryCount" },

  -- Content shares the treesitter captures used by a Markdown buffer, except
  -- inline code: `@markup.raw` is a warm accent there, which reads as emphasis
  -- in prose. `String` keeps inline code distinguishable from running text
  -- without shouting.
  AdeMdCode = { link = "String" },
  AdeBold = { link = "@markup.strong" },
  AdeItalic = { link = "@markup.italic" },
  AdeStrike = { link = "@markup.strikethrough" },
  AdeMdLink = { link = "@markup.link" },
  -- One per level, so a theme that distinguishes headings keeps doing so. When
  -- it defines only `@markup.heading`, the numbered captures fall back to it —
  -- the same chain a Markdown buffer follows.
  AdeH1 = { link = "@markup.heading.1" },
  AdeH2 = { link = "@markup.heading.2" },
  AdeH3 = { link = "@markup.heading.3" },
  AdeH4 = { link = "@markup.heading.4" },
  AdeQuote = { link = "@markup.quote" },
  AdeLink = { link = "@markup.link" },

  AdePlan = { link = "DiagnosticInfo" },
  AdePlanDone = { link = "DiagnosticOk" },
  AdePlanPending = { link = "Comment" },
  AdeNotice = { link = "DiagnosticInfo" },
  AdeNoticeWarn = { link = "DiagnosticWarn" },
  AdeNoticeError = { link = "DiagnosticError" },
  AdePermission = { link = "DiagnosticWarn" },
  AdeChild = { link = "Comment" },
  AdeSeparator = { link = "NonText" },
  AdeStreaming = { link = "DiagnosticInfo" },

  -- Unified floating window design system (modelled after `Models & Agents`).
  -- Every popup window (`picker`, `session_browser`, `running_agents`,
  -- `agent_manager`, `workflows`, `form`, `permission_details`, `help`, team
  -- popups) shares these semantic roles so all floats look like one product.
  AdeFloatNormal = { link = "NormalFloat" },
  AdeFloatBorder = { link = "FloatBorder" },
  AdeFloatTitle = { link = "FloatTitle" },
  AdeFloatSeparator = { link = "NonText" },
  AdeFloatPlaceholder = { link = "Comment" },
  AdeFloatQuery = { link = "Title" },
  AdeFloatRefresh = { link = "DiagnosticInfo" },
  AdeFloatItem = { link = "Normal" },
  AdeFloatRailActive = { link = "CursorLine" },
  AdeFloatRailActiveItem = { link = "Title" },
  AdeFloatDisabled = { link = "Comment" },
  AdeFloatSection = { link = "AdeWorkSummaryCount" },
  AdeFloatSelection = { link = "AdeSelection" },
  AdeFloatSelectionItem = { bold = true },
  AdeFloatActiveMark = { link = "DiagnosticOk" },
  AdeFloatActiveItem = { link = "DiagnosticOk" },
  AdeFloatDescription = { link = "Comment" },
  AdeFloatTag = { link = "Special" },
  AdeFloatMatch = { link = "Search" },
  AdeFloatLoading = { link = "DiagnosticInfo" },
  AdeFloatWarn = { link = "DiagnosticWarn" },
  AdeFloatEmpty = { link = "Comment" },
  AdeFloatLabel = { link = "Comment" },
  AdeFloatPill = { link = "Comment" },
  AdeFloatPillActive = { link = "PmenuSel" },
  AdeFloatKey = { link = "Special" },
  AdeFloatFooter = { link = "Comment" },

  -- Pickers the plugin draws itself (`ade.ui.picker` and `:Ade sessions`).
  -- Window chrome links to `AdeFloat*` while keeping `AdePicker*` names for
  -- user overrides.
  AdePickerNormal = { link = "AdeFloatNormal" },
  AdePickerBorder = { link = "AdeFloatBorder" },
  AdePickerTitle = { link = "AdeFloatTitle" },
  AdePickerSelection = { link = "AdeFloatSelection" },
  AdePickerItem = { link = "AdeFloatItem" },
  AdePickerMatch = { link = "AdeFloatMatch" },
  AdePickerCurrent = { link = "AdeFloatActiveMark" },
  AdePickerCurrentItem = { link = "AdeFloatActiveItem" },
  AdePickerDescription = { link = "AdeFloatDescription" },
  AdePickerMeta = { link = "AdeFloatDescription" },
  AdePickerEmpty = { link = "AdeFloatEmpty" },
  AdePickerSeparator = { link = "AdeFloatSeparator" },
  AdePickerPrompt = { link = "AdeFloatQuery" },
  AdePickerFooter = { link = "AdeFloatFooter" },

  -- Running Agents dashboard (`:Ade agents`). Centralized here so groups
  -- survive `:colorscheme` changes.
  AdeRunningHeader = { link = "AdeFloatTitle" },
  AdeRunningHeading = { link = "AdeFloatSection" },
  AdeRunningKey = { link = "AdeFloatKey" },
  AdeRunningMuted = { link = "AdeFloatDescription" },
  AdeRunningName = { link = "Function" },
  AdeRunningRunning = { link = "DiagnosticInfo" },
  AdeRunningWaiting = { link = "DiagnosticWarn" },
  AdeRunningIdle = { link = "AdeFloatDescription" },
  AdeRunningStopping = { link = "DiagnosticError" },
  AdeRunningTeam = { link = "DiagnosticInfo" },
  AdeRunningError = { link = "DiagnosticError" },

  -- Package installer (`:Ade agents install`). Centralized here so groups
  -- survive `:colorscheme` changes.
  AdeAgentsHeader = { link = "AdeFloatTitle" },
  AdeAgentsHeading = { link = "AdeFloatSection" },
  AdeAgentsKey = { link = "AdeFloatKey" },
  AdeAgentsInstalled = { link = "DiagnosticOk" },
  AdeAgentsPending = { link = "DiagnosticWarn" },
  AdeAgentsError = { link = "DiagnosticError" },
  AdeAgentsMuted = { link = "AdeFloatDescription" },
  AdeAgentsName = { link = "Function" },
  AdeAgentsVersion = { link = "Number" },
  AdeAgentsUpdate = { link = "DiagnosticInfo" },

  -- Unified Agent + Model + Thinking switcher (`:Ade model`).
  -- Chrome links to `AdePicker*` so existing picker customization carries over,
  -- while inner regions get their own 3-tier focus hierarchy (rail scope,
  -- primary model cursor, and thinking effort pill) without `Normal` bg bleed
  -- or `StatusLine` blocks on inline icons.
  AdeModelSwitcherNormal = { link = "AdePickerNormal" },
  AdeModelSwitcherBorder = { link = "AdePickerBorder" },
  AdeModelSwitcherTitle = { link = "AdePickerTitle" },
  AdeModelSwitcherSeparator = { link = "AdePickerSeparator" },
  AdeModelSwitcherPlaceholder = { link = "AdePickerDescription" },
  AdeModelSwitcherQuery = { link = "AdePickerPrompt" },
  AdeModelSwitcherRefresh = { link = "DiagnosticInfo" },
  AdeModelSwitcherRailItem = { link = "AdePickerItem" },
  AdeModelSwitcherRailActive = { link = "CursorLine" },
  AdeModelSwitcherRailActiveItem = { link = "Title" },
  AdeModelSwitcherDisabled = { link = "AdePickerDescription" },
  AdeModelSwitcherSection = { link = "AdeWorkSummaryCount" },
  AdeModelSwitcherItem = { link = "AdePickerItem" },
  AdeModelSwitcherSelection = { link = "AdePickerSelection" },
  AdeModelSwitcherSelectionItem = { bold = true },
  AdeModelSwitcherActiveMark = { link = "DiagnosticOk" },
  AdeModelSwitcherActiveItem = { link = "DiagnosticOk" },
  AdeModelSwitcherDescription = { link = "AdePickerDescription" },
  AdeModelSwitcherTag = { link = "Special" },
  AdeModelSwitcherMatch = { link = "AdePickerMatch" },
  AdeModelSwitcherLoading = { link = "DiagnosticInfo" },
  AdeModelSwitcherWarn = { link = "DiagnosticWarn" },
  AdeModelSwitcherEmpty = { link = "AdePickerEmpty" },
  AdeModelSwitcherLabel = { link = "AdePickerMeta" },
  AdeModelSwitcherThinking = { link = "AdePickerDescription" },
  AdeModelSwitcherThinkingActive = { link = "PmenuSel" },
  AdeModelSwitcherKey = { link = "Special" },
  AdeModelSwitcherFooter = { link = "AdePickerFooter" },

  -- Question and permission cards use their own theme roles.
  -- Default to AdeNormal so the card blends with the chat background while
  -- AdeChoiceBorder provides the thin frame separating it.
  AdeChoiceNormal = { link = "AdeNormal" },
  AdeChoiceBorder = { link = "DiagnosticInfo" },
  AdeChoiceTitle = { link = "DiagnosticInfo" },
  AdeChoiceTab = { link = "Comment" },
  AdeChoiceTabActive = { link = "DiagnosticInfo" },
  AdeChoiceQuestion = { link = "Title" },
  AdeChoiceOptionActive = { link = "DiagnosticInfo" },
  AdeChoiceFocus = { link = "CursorLine" },
  AdeChoiceSelected = { link = "DiagnosticOk" },
  AdeChoiceMuted = { link = "Comment" },
  AdeChoiceCustom = { link = "DiagnosticInfo" },
  AdeChoiceHint = { link = "Special" },

  -- Generic selection groups. The pickers link to these by default; the
  -- transcript and panels use them directly.
  AdeSelection = { link = "Visual" },
  AdePinned = { link = "StatusLine" },
}

---Groups supplied through `ui.highlights`. Applied after the defaults and
---replacing them, because naming a group there is an explicit choice.
---@type table<string, table>
local overrides = {}

local augroup = nil

---Define a group unless something already defined it.
---
---Built-in groups use `default` so a user value set with `nvim_set_hl` before
---`setup` survives.
---@param name string
---@param spec table
---@return boolean
local function set_hl(name, spec)
  -- `default` belongs *in* the spec: `nvim_set_hl` takes three parameters, and
  -- a fourth is silently ignored when the call is wrapped in `pcall`.
  return pcall(vim.api.nvim_set_hl, 0, name, vim.tbl_extend("force", spec, { default = true }))
end

---@param name string
---@param spec table
local function force_hl(name, spec)
  pcall(vim.api.nvim_set_hl, 0, name, spec)
end

---Names overridden by the last `setup`. They are redefined from scratch on the
---next apply so removing an override falls back to the built-in spec instead of
---keeping a stale colour.
local forced = {}

---Give the review row groups the theme's diff background.
---
---Only the background is copied, so the theme's diff foreground or underline
---never replaces syntax colours. That is a read, never a blend: the colour is
---still the theme's, and `ColorScheme` repeats the copy. A theme without a
---diff background falls back to a link.
local function define_review()
  for _, kind in ipairs({
    { "AdeReviewAdd", "DiffAdd" },
    { "AdeReviewDelete", "DiffDelete" },
    { "AdeReviewPending", "DiffChange" },
    { "AdeReviewAddText", "DiffText" },
    { "AdeReviewDeleteText", "DiffText" },
    { "AdeReviewCursorLine", "CursorLine" },
  }) do
    local group, source = kind[1], kind[2]
    local ok, def = pcall(vim.api.nvim_get_hl, 0, { name = source, link = false })
    if ok and type(def) == "table" and def.bg then
      force_hl(group, { bg = def.bg })
    else
      force_hl(group, { link = source })
    end
  end
end

---Extract foreground colour from a theme group without inheriting `bg` or
---unwanted style flags (such as `italic` on `Comment`). Falls back to a plain
---link when the theme does not expose a foreground colour.
---@param source string
---@param extra table|nil
---@param fallback string|nil
---@return table
local function fg_from(source, extra, fallback)
  local ok, def = pcall(vim.api.nvim_get_hl, 0, { name = source, link = false })
  if ok and type(def) == "table" and (def.fg ~= nil or def.ctermfg ~= nil) then
    local spec = {}
    if def.fg ~= nil then
      spec.fg = def.fg
    end
    if def.ctermfg ~= nil then
      spec.ctermfg = def.ctermfg
    end
    if type(extra) == "table" then
      for k, v in pairs(extra) do
        spec[k] = v
      end
    end
    return spec
  end
  if fallback then
    return { link = fallback }
  end
  return { link = source }
end

---Extract background colour from a theme group without inheriting `fg` or
---`underline`. Falls back to a plain link when the theme sets no background.
---@param source string
---@param fallback string|nil
---@return table
local function bg_from(source, fallback)
  local ok, def = pcall(vim.api.nvim_get_hl, 0, { name = source, link = false })
  if ok and type(def) == "table" and (def.bg ~= nil or def.ctermbg ~= nil) then
    local spec = {}
    if def.bg ~= nil then
      spec.bg = def.bg
    end
    if def.ctermbg ~= nil then
      spec.ctermbg = def.ctermbg
    end
    return spec
  end
  return { link = fallback or source }
end

---Compute derived specs for Work Summary and Model Switcher groups.
---
---Like `define_review`, this only reads resolved theme colours (never blending
---them) so foregrounds remain upright and backgrounds never clobber syntax or
---icon accents layered on top.
---@return table<string, table>
local function derived_specs()
  local comment_upright = fg_from("Comment", { italic = false }, "AdeMuted")
  local comment_bold = fg_from("Comment", { bold = true, italic = false }, "AdeWorkSummaryMuted")
  local title_bold = fg_from("Title", { bold = true }, "Title")
  local ok_fg = fg_from("DiagnosticOk", nil, "DiagnosticOk")
  local ok_bold = fg_from("DiagnosticOk", { bold = true }, "DiagnosticOk")
  local normal_bold = fg_from("Normal", { bold = true }, nil)
  if normal_bold.link == "Normal" then
    normal_bold = { bold = true }
  end
  local selection_bg = M.is_customized("AdePickerSelection") and { link = "AdePickerSelection" }
    or bg_from("Visual", "AdePickerSelection")

  return {
    AdeWorkSummaryMuted = comment_upright,
    AdeWorkSummaryCount = comment_bold,
    AdeFloatPlaceholder = comment_upright,
    AdeFloatQuery = title_bold,
    AdeFloatRailActive = bg_from("CursorLine", "CursorLine"),
    AdeFloatRailActiveItem = title_bold,
    AdeFloatDisabled = comment_upright,
    AdeFloatSection = comment_bold,
    AdeFloatSelection = selection_bg,
    AdeFloatSelectionItem = normal_bold,
    AdeFloatActiveMark = ok_bold,
    AdeFloatActiveItem = ok_fg,
    AdeFloatDescription = comment_upright,
    AdeFloatTag = fg_from("Special", nil, "Special"),
    AdeFloatEmpty = comment_upright,
    AdeFloatLabel = comment_upright,
    AdeFloatPill = comment_upright,
    AdeFloatFooter = comment_upright,
    AdePickerDescription = comment_upright,
    AdePickerMeta = comment_upright,
    AdePickerEmpty = comment_upright,
    AdePickerFooter = comment_upright,
    AdePickerCurrent = ok_bold,
    AdePickerCurrentItem = ok_fg,
    AdePickerSelection = selection_bg,
    AdeRunningHeading = comment_bold,
    AdeRunningMuted = comment_upright,
    AdeRunningIdle = comment_upright,
    AdeAgentsHeading = comment_bold,
    AdeAgentsMuted = comment_upright,
    AdeModelSwitcherPlaceholder = comment_upright,
    AdeModelSwitcherQuery = title_bold,
    AdeModelSwitcherRailActive = bg_from("CursorLine", "CursorLine"),
    AdeModelSwitcherRailActiveItem = title_bold,
    AdeModelSwitcherDisabled = comment_upright,
    AdeModelSwitcherSection = comment_bold,
    AdeModelSwitcherSelection = selection_bg,
    AdeModelSwitcherSelectionItem = normal_bold,
    AdeModelSwitcherActiveMark = ok_bold,
    AdeModelSwitcherActiveItem = ok_fg,
    AdeModelSwitcherDescription = comment_upright,
    AdeModelSwitcherTag = fg_from("Special", nil, "Special"),
    AdeModelSwitcherEmpty = comment_upright,
    AdeModelSwitcherLabel = comment_upright,
    AdeModelSwitcherThinking = comment_upright,
    AdeModelSwitcherFooter = comment_upright,
  }
end

---Define every group. Safe to call again after a colorscheme change.
---
---Every group is a literal spec or a link; derived groups only read resolved
---theme attributes (never blending colours). That keeps overrides predictable:
---setting one role group reaches every surface linked to it.
local function apply()
  for _, name in ipairs(forced) do
    force_hl(name, {})
  end
  local derived = derived_specs()
  for name, spec in pairs(derived) do
    set_hl(name, spec)
  end
  for name, spec in pairs(M.groups) do
    set_hl(name, spec)
  end
  define_review()
  -- The previous overrides were cleared above, which makes `default` skip them;
  -- put their built-in spec back before applying the current overrides.
  for _, name in ipairs(forced) do
    if derived[name] then
      force_hl(name, derived[name])
    elseif M.groups[name] then
      force_hl(name, M.groups[name])
    end
  end
  for name, spec in pairs(overrides) do
    force_hl(name, spec)
  end
  forced = vim.tbl_keys(overrides)
end

M.apply = apply

---Apply highlights.
---
---A colorscheme load clears every user group, so the definitions are re-applied
---on ColorScheme. Without this the whole panel loses its colours when the user
---switches theme after setup.
---@param config table<string, table>|nil group name -> `nvim_set_hl` definition
function M.setup(config)
  overrides = type(config) == "table" and config or {}
  apply()

  if augroup then
    pcall(vim.api.nvim_del_augroup_by_id, augroup)
  end
  augroup = vim.api.nvim_create_augroup("AdeHighlights", { clear = true })
  vim.api.nvim_create_autocmd("ColorScheme", {
    group = augroup,
    callback = function()
      apply()
    end,
  })
end

---------------------------------------------------------------------------
-- Float & picker groups
---------------------------------------------------------------------------

---Shared semantic highlight group names used by all floating popups.
M.float = {
  normal = "AdeFloatNormal",
  border = "AdeFloatBorder",
  title = "AdeFloatTitle",
  separator = "AdeFloatSeparator",
  placeholder = "AdeFloatPlaceholder",
  query = "AdeFloatQuery",
  refresh = "AdeFloatRefresh",
  item = "AdeFloatItem",
  rail_active = "AdeFloatRailActive",
  rail_active_item = "AdeFloatRailActiveItem",
  disabled = "AdeFloatDisabled",
  section = "AdeFloatSection",
  selection = "AdeFloatSelection",
  selection_item = "AdeFloatSelectionItem",
  active_mark = "AdeFloatActiveMark",
  active_item = "AdeFloatActiveItem",
  description = "AdeFloatDescription",
  tag = "AdeFloatTag",
  match = "AdeFloatMatch",
  loading = "AdeFloatLoading",
  warn = "AdeFloatWarn",
  empty = "AdeFloatEmpty",
  label = "AdeFloatLabel",
  pill = "AdeFloatPill",
  pill_active = "AdeFloatPillActive",
  key = "AdeFloatKey",
  footer = "AdeFloatFooter",
}

---Group names used by the plugin's own pickers.
---
---Kept here so the picker modules and their tests share one source of truth
---instead of repeating string literals.
M.picker = {
  normal = "AdePickerNormal",
  border = "AdePickerBorder",
  title = "AdePickerTitle",
  selection = "AdePickerSelection",
  item = "AdePickerItem",
  match = "AdePickerMatch",
  current = "AdePickerCurrent",
  current_item = "AdePickerCurrentItem",
  description = "AdePickerDescription",
  meta = "AdePickerMeta",
  empty = "AdePickerEmpty",
  separator = "AdePickerSeparator",
  prompt = "AdePickerPrompt",
  footer = "AdePickerFooter",
}

M.model_switcher = {
  normal = "AdeModelSwitcherNormal",
  border = "AdeModelSwitcherBorder",
  title = "AdeModelSwitcherTitle",
  separator = "AdeModelSwitcherSeparator",
  placeholder = "AdeModelSwitcherPlaceholder",
  query = "AdeModelSwitcherQuery",
  refresh = "AdeModelSwitcherRefresh",
  rail_item = "AdeModelSwitcherRailItem",
  rail_active = "AdeModelSwitcherRailActive",
  rail_active_item = "AdeModelSwitcherRailActiveItem",
  disabled = "AdeModelSwitcherDisabled",
  section = "AdeModelSwitcherSection",
  item = "AdeModelSwitcherItem",
  selection = "AdeModelSwitcherSelection",
  selection_item = "AdeModelSwitcherSelectionItem",
  active_mark = "AdeModelSwitcherActiveMark",
  active_item = "AdeModelSwitcherActiveItem",
  description = "AdeModelSwitcherDescription",
  tag = "AdeModelSwitcherTag",
  match = "AdeModelSwitcherMatch",
  loading = "AdeModelSwitcherLoading",
  warn = "AdeModelSwitcherWarn",
  empty = "AdeModelSwitcherEmpty",
  label = "AdeModelSwitcherLabel",
  thinking = "AdeModelSwitcherThinking",
  thinking_active = "AdeModelSwitcherThinkingActive",
  key = "AdeModelSwitcherKey",
  footer = "AdeModelSwitcherFooter",
}

---Whether a highlight group currently differs from its built-in default.
---@param name string
---@return boolean
function M.is_customized(name)
  if overrides[name] ~= nil then
    return true
  end
  local default_spec = M.groups[name]
  if not default_spec then
    return false
  end
  local ok, current = pcall(vim.api.nvim_get_hl, 0, { name = name, link = true })
  if not ok or type(current) ~= "table" or next(current) == nil then
    return false
  end
  if default_spec.link then
    return current.link ~= default_spec.link
  end
  return false
end

---`winhighlight` string that maps a generic popup float's chrome onto
---`AdeFloat*` groups.
---@return string
function M.float_winhl()
  return table.concat({
    "Normal:" .. M.float.normal,
    "NormalNC:" .. M.float.normal,
    "FloatBorder:" .. M.float.border,
    "FloatTitle:" .. M.float.title,
    "FloatFooter:" .. M.float.footer,
  }, ",")
end

---`winhighlight` string that maps a picker float's chrome onto the
---`AdePicker*` groups.
---
---`style = "minimal"` installs its own `Normal:NormalFloat,FloatBorder:...`
---mapping, so this must be assigned *after* the window is created.
---@return string
function M.picker_winhl()
  return table.concat({
    "Normal:" .. M.picker.normal,
    "NormalNC:" .. M.picker.normal,
    "FloatBorder:" .. M.picker.border,
    "FloatTitle:" .. M.picker.title,
    "FloatFooter:" .. M.picker.footer,
  }, ",")
end

---`winhighlight` string that maps the unified model switcher's chrome onto the
---`AdeModelSwitcher*` groups (which link to `AdePicker*` by default).
---@return string
function M.model_switcher_winhl()
  return table.concat({
    "Normal:" .. M.model_switcher.normal,
    "NormalNC:" .. M.model_switcher.normal,
    "FloatBorder:" .. M.model_switcher.border,
    "FloatTitle:" .. M.model_switcher.title,
  }, ",")
end

---Resolve a status to a highlight group.
---@param status string|nil
---@return string
function M.tool_status(status)
  if status == "completed" then
    return "AdeToolSuccess"
  elseif status == "failed" then
    return "AdeToolError"
  elseif status == "in_progress" or status == "pending" then
    return "AdeToolRunning"
  elseif status == "cancelled" then
    return "AdeToolCancelled"
  end
  return "AdeMuted"
end

return M
