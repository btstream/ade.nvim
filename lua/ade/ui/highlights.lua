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
  AdeToolbar = { link = "NormalFloat" },
  -- Model name and primary toolbar text: bold foreground inheriting bar bg.
  AdeToolbarAccent = { fg = "fg", bold = true },
  AdeToolbarMuted = { link = "AdeWorkSummaryMuted" },
  AdeToolbarSep = { link = "AdeWorkSummarySep" },
  -- Modes are solid badge pills with high-contrast foregrounds (matching popup
  -- title/filter pills); `derived_specs` adapts them dynamically to the theme.
  AdeToolbarModeDefault = { link = "AdeToolbarModeClaudeDefault" },
  AdeToolbarModePlan = { bg = "#ffcb6b", fg = "#16181c", bold = true },
  AdeToolbarModeBuild = { bg = "#c792ea", fg = "#16181c", bold = true },
  -- Claude mode badges: independent defaults for each ACP mode.
  AdeToolbarModeClaudeDefault = { bg = "#82aaff", fg = "#16181c", bold = true },
  AdeToolbarModeClaudeAcceptEdits = { bg = "#c3e88d", fg = "#16181c", bold = true },
  AdeToolbarModeClaudePlan = { bg = "#ffcb6b", fg = "#16181c", bold = true },
  AdeToolbarModeClaudeAuto = { bg = "#c792ea", fg = "#16181c", bold = true },
  AdeToolbarModeClaudeBypassPermissions = { bg = "#f07178", fg = "#16181c", bold = true },
  -- Statuses are plain glyphs. Idle is just the bar's own text colour: no
  -- emphasis means no special colour, and it is readable by construction.
  -- (`Comment` would be tempting but is tuned for prose on `Normal`.) The other
  -- states take their theme diagnostic colour.
  AdeToolbarIdle = { link = "Normal" },
  AdeToolbarRunning = { link = "DiagnosticInfo" },
  AdeToolbarWaiting = { link = "DiagnosticWarn" },
  AdeToolbarCancelling = { link = "DiagnosticError" },
  AdeToolbarUsageWarn = { link = "DiagnosticWarn" },
  AdeToolbarUsageCritical = { link = "DiagnosticError" },

  AdeUser = { link = "Function" },
  AdeUserBg = { link = "CursorLine" },
  AdeUserBar = { link = "AdeUserIcon" },
  AdeUserBody = { link = "AdeNormal" },
  AdeUserChip = { link = "Visual" },
  AdeInputImage = { fg = "#292929", bg = "#ffcc80", bold = true },
  AdeInputPaste = { link = "AdeInputImage" },
  AdeInputMention = { link = "AdeLink" },

  -- Inline editing. The prompt shares the unified `AdeFloat*` design system;
  -- mode pills, selection tint, and running indicator adapt dynamically in
  -- `derived_specs`.
  AdeInlinePrompt = { link = "AdeFloatNormal" },
  AdeInlineBorder = { link = "AdeFloatBorder" },
  AdeInlineTitle = { link = "AdeFloatTitle" },
  AdeInlineBanner = { link = "AdeFloatDescription" },
  AdeInlineSelection = { link = "AdeUserBg" },
  AdeInlineSelectionBar = { link = "AdeUserBar" },
  AdeInlinePlaceholder = { link = "AdeFloatPlaceholder" },
  AdeInlineModeDiff = { link = "DiagnosticOk" },
  AdeInlineModeWrite = { link = "DiagnosticWarn" },
  AdeInlineRunning = { link = "DiagnosticInfo" },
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
  AdeThoughtBody = { link = "AdeWorkSummaryMuted" },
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
  -- Muted/Count/Sep/Chevron/Rail derive contrast-guarded upright colours in
  -- `derived_specs` so dim Comment/NonText themes stay legible without italic
  -- oscillation on one line.
  AdeWorkSummaryMuted = { link = "AdeMuted" },
  AdeWorkSummaryCount = { link = "AdeWorkSummaryMuted" },
  AdeWorkSummarySep = { link = "AdeSeparator" },
  AdeWorkSummaryChevron = { link = "AdeSeparator" },
  AdeWorkSummaryChevronExpanded = { link = "DiagnosticInfo" },
  AdeWorkSummaryRail = { link = "AdeWorkSummarySep" },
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
  AdeQuoteBar = { link = "AdeWorkSummaryRail" },
  AdeMdBullet = { link = "AdeUserIcon" },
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
  AdeModelSwitcherPlaceholder = { link = "AdeFloatPlaceholder" },
  AdeModelSwitcherQuery = { link = "AdePickerPrompt" },
  AdeModelSwitcherRefresh = { link = "AdeFloatRefresh" },
  AdeModelSwitcherRailItem = { link = "AdePickerItem" },
  AdeModelSwitcherRailActive = { link = "AdeFloatRailActive" },
  AdeModelSwitcherRailActiveItem = { link = "AdeFloatRailActiveItem" },
  AdeModelSwitcherDisabled = { link = "AdeFloatDisabled" },
  AdeModelSwitcherSection = { link = "AdeFloatSection" },
  AdeModelSwitcherItem = { link = "AdePickerItem" },
  AdeModelSwitcherSelection = { link = "AdePickerSelection" },
  AdeModelSwitcherSelectionItem = { link = "AdeFloatSelectionItem" },
  AdeModelSwitcherActiveMark = { link = "AdeFloatActiveMark" },
  AdeModelSwitcherActiveItem = { link = "AdeFloatActiveItem" },
  AdeModelSwitcherDescription = { link = "AdePickerDescription" },
  AdeModelSwitcherTag = { link = "AdeFloatTag" },
  AdeModelSwitcherMatch = { link = "AdePickerMatch" },
  AdeModelSwitcherLoading = { link = "AdeFloatLoading" },
  AdeModelSwitcherWarn = { link = "AdeFloatWarn" },
  AdeModelSwitcherEmpty = { link = "AdePickerEmpty" },
  AdeModelSwitcherLabel = { link = "AdeFloatLabel" },
  AdeModelSwitcherThinking = { link = "AdeFloatPill" },
  AdeModelSwitcherThinkingActive = { link = "AdeFloatPillActive" },
  AdeModelSwitcherKey = { link = "AdeFloatKey" },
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

---Read a resolved highlight group without following links.
---@param name string
---@return table|nil
local function resolved_hl(name)
  local ok, def = pcall(vim.api.nvim_get_hl, 0, { name = name, link = false })
  if ok and type(def) == "table" then
    return def
  end
  return nil
end

---@param name string
---@return integer|nil
local function hl_fg(name)
  local def = resolved_hl(name)
  return def and def.fg or nil
end

---@param name string
---@return integer|nil
local function hl_bg(name)
  local def = resolved_hl(name)
  return def and def.bg or nil
end

---@param color integer
---@return integer r, integer g, integer b
local function rgb_parts(color)
  local r = math.floor(color / 65536) % 256
  local g = math.floor(color / 256) % 256
  local b = color % 256
  return r, g, b
end

---@param a integer
---@param b integer
---@param t number
---@return integer
local function mix_rgb(a, b, t)
  local ar, ag, ab = rgb_parts(a)
  local br, bg, bb = rgb_parts(b)
  local r = math.max(0, math.min(255, math.floor(ar + (br - ar) * t + 0.5)))
  local g = math.max(0, math.min(255, math.floor(ag + (bg - ag) * t + 0.5)))
  local bl = math.max(0, math.min(255, math.floor(ab + (bb - ab) * t + 0.5)))
  return r * 65536 + g * 256 + bl
end

---@param channel integer
---@return number
local function linearize(channel)
  local c = channel / 255
  if c <= 0.03928 then
    return c / 12.92
  end
  return ((c + 0.055) / 1.055) ^ 2.4
end

---@param color integer
---@return number
local function luminance(color)
  local r, g, b = rgb_parts(color)
  return 0.2126 * linearize(r) + 0.7152 * linearize(g) + 0.0722 * linearize(b)
end

---@param a integer
---@param b integer
---@return number
local function contrast_ratio(a, b)
  local la = luminance(a)
  local lb = luminance(b)
  local hi = math.max(la, lb)
  local lo = math.min(la, lb)
  return (hi + 0.05) / (lo + 0.05)
end

---Ensure `fg` meets `min_ratio` against `bg` by moving it minimally toward
---`target_fg` (works symmetrically for dark and light themes). Leaves `fg`
---untouched when it already has enough contrast.
---@param fg integer
---@param target_fg integer|nil
---@param bg integer|nil
---@param min_ratio number
---@return integer
local function lift_contrast(fg, target_fg, bg, min_ratio)
  if not (fg and target_fg and bg) then
    return fg
  end
  if contrast_ratio(fg, bg) >= min_ratio then
    return fg
  end
  if contrast_ratio(target_fg, bg) <= contrast_ratio(fg, bg) then
    return fg
  end
  local lo, hi = 0.0, 1.0
  for _ = 1, 10 do
    local mid = (lo + hi) * 0.5
    if contrast_ratio(mix_rgb(fg, target_fg, mid), bg) >= min_ratio then
      hi = mid
    else
      lo = mid
    end
  end
  return mix_rgb(fg, target_fg, hi)
end

---Compute derived specs for Work Summary and unified floating popups.
---
---Popup surfaces and secondary text adapt dynamically to the active
---colorscheme: muted text is contrast-guarded against `NormalFloat`, focus
---surfaces receive a subtle tint of the theme's `Title` accent, and fuzzy
---matches use a bold accent foreground rather than a glaring `Search` block.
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

  local chat_bg = hl_bg("Normal")
  local surface_bg = hl_bg("NormalFloat") or chat_bg
  local normal_fg = hl_fg("Normal")
  local comment_fg = hl_fg("Comment")
  local nontext_fg = hl_fg("NonText")
  local accent_fg = hl_fg("Title") or hl_fg("DiagnosticInfo") or hl_fg("Function")

  -- Contrast-guarded transcript metadata (Work Summary rows, expanded timeline
  -- rail, user callout surface, thought stream, markdown chrome, tool-call
  -- headers, and toolbar secondary metadata) against `Normal`.
  local work_muted = comment_upright
  local work_count = comment_bold
  local work_sep = nil
  local work_chevron = nil
  local work_rail = nil
  local tool_tag = nil
  local tool_title = nil
  local user_bg_spec = nil
  local user_bar_spec = nil
  local user_body_spec = nil
  local card_bg_spec = nil
  local thought_header_spec = nil
  local thought_body_spec = nil
  local quote_spec = nil
  local quote_bar_spec = nil
  local bullet_spec = nil
  local separator_spec = nil
  local toolbar_spec = nil
  local toolbar_accent_spec = nil
  local toolbar_muted_spec = nil
  local toolbar_sep_spec = nil
  local toolbar_idle_spec = fg_from("Normal", nil, "Normal")
  local toolbar_running_spec = fg_from("DiagnosticInfo", nil, "DiagnosticInfo")
  local toolbar_waiting_spec = fg_from("DiagnosticWarn", nil, "DiagnosticWarn")
  local toolbar_cancelling_spec = fg_from("DiagnosticError", nil, "DiagnosticError")
  local mode_pill_specs = nil
  if chat_bg and normal_fg then
    local bar_bg = (surface_bg and surface_bg ~= chat_bg) and surface_bg or mix_rgb(chat_bg, normal_fg, 0.04)
    toolbar_spec = { bg = bar_bg, fg = normal_fg }
    toolbar_accent_spec = { fg = normal_fg, bold = true }
    toolbar_idle_spec = { fg = normal_fg }
    if comment_fg then
      local muted_fg = lift_contrast(comment_fg, normal_fg, chat_bg, 4.6)
      local count_fg = lift_contrast(comment_fg, normal_fg, chat_bg, 7.2)
      local title_fg = lift_contrast(comment_fg, normal_fg, chat_bg, 6.5)
      work_muted = { fg = muted_fg, italic = false }
      work_count = { fg = count_fg, bold = true, italic = false }
      tool_tag = { fg = muted_fg, italic = false }
      tool_title = { fg = title_fg, italic = false }
      toolbar_muted_spec = { fg = lift_contrast(comment_fg, normal_fg, bar_bg, 4.8), italic = false }
      thought_body_spec = { fg = lift_contrast(comment_fg, normal_fg, chat_bg, 4.4), italic = true }
      if accent_fg then
        local thought_tint = mix_rgb(muted_fg, accent_fg, 0.22)
        thought_header_spec = { fg = lift_contrast(thought_tint, normal_fg, chat_bg, 5.0), italic = false }
      else
        thought_header_spec = { fg = muted_fg, italic = false }
      end
      local quote_base = hl_fg("@markup.quote") or comment_fg
      quote_spec = { fg = lift_contrast(quote_base, normal_fg, chat_bg, 5.2), italic = true }
    end
    local sep_base = nontext_fg or comment_fg
    if sep_base then
      work_sep = { fg = lift_contrast(sep_base, normal_fg, chat_bg, 2.6) }
      work_rail = { fg = lift_contrast(sep_base, normal_fg, chat_bg, 2.2) }
      quote_bar_spec = { fg = lift_contrast(sep_base, normal_fg, chat_bg, 2.8) }
      separator_spec = { fg = lift_contrast(sep_base, normal_fg, chat_bg, 2.2) }
      toolbar_sep_spec = { fg = lift_contrast(sep_base, normal_fg, bar_bg, 2.5) }
    end
    -- Solid pill mode badges adapted dynamically to the active theme.
    local function pill_for(bg_color)
      if not bg_color then
        return nil
      end
      local ink = bar_bg
      if contrast_ratio(normal_fg, bg_color) > contrast_ratio(bar_bg, bg_color) then
        ink = normal_fg
      end
      return { fg = ink, bg = bg_color, bold = true }
    end
    local c_default = hl_fg("DiagnosticInfo") or hl_fg("Title") or hl_fg("Function")
    local c_plan = hl_fg("Type") or hl_fg("DiagnosticWarn") or hl_fg("WarningMsg")
    local c_auto = hl_fg("Keyword") or hl_fg("DiagnosticWarn") or hl_fg("Special")
    local c_edit = hl_fg("String") or hl_fg("DiagnosticOk")
    local c_bypass = hl_fg("DiagnosticError") or hl_fg("ErrorMsg")
    if c_plan and c_auto and c_plan == c_auto then
      c_auto = hl_fg("Special") or hl_fg("Function") or c_auto
    end
    mode_pill_specs = {
      AdeToolbarModePlan = pill_for(c_plan),
      AdeToolbarModeBuild = pill_for(c_auto),
      AdeToolbarModeClaudeDefault = pill_for(c_default),
      AdeToolbarModeClaudeAcceptEdits = pill_for(c_edit),
      AdeToolbarModeClaudePlan = pill_for(c_plan),
      AdeToolbarModeClaudeAuto = pill_for(c_auto),
      AdeToolbarModeClaudeBypassPermissions = pill_for(c_bypass),
    }
    local chevron_base = comment_fg or nontext_fg
    if chevron_base then
      work_chevron = { fg = lift_contrast(chevron_base, normal_fg, chat_bg, 3.6) }
    end
    if accent_fg then
      local user_bg_int = mix_rgb(chat_bg, accent_fg, 0.08)
      user_bg_spec = { bg = user_bg_int }
      user_bar_spec = { fg = accent_fg, bg = user_bg_int }
      user_body_spec = { fg = normal_fg }
      bullet_spec = { fg = accent_fg }
    end
    local soft_card = mix_rgb(chat_bg, normal_fg, 0.06)
    if soft_card ~= chat_bg and soft_card ~= surface_bg then
      card_bg_spec = { bg = soft_card }
    end
  end

  -- Contrast-guarded secondary (descriptions, metadata, footer, inactive pills)
  -- and tertiary (placeholders, disabled items, empty state) foregrounds.
  local secondary = comment_upright
  local secondary_fg = comment_fg
  local tertiary = comment_upright
  if comment_fg and normal_fg and surface_bg then
    secondary_fg = lift_contrast(comment_fg, normal_fg, surface_bg, 5.5)
    secondary = { fg = secondary_fg, italic = false }
    tertiary = { fg = lift_contrast(comment_fg, normal_fg, surface_bg, 3.5), italic = false }
  end

  -- Section headings: bold secondary lightly tinted toward the theme accent.
  local section = comment_bold
  if secondary_fg and accent_fg and surface_bg then
    local tinted = mix_rgb(secondary_fg, accent_fg, 0.28)
    section = {
      fg = normal_fg and lift_contrast(tinted, normal_fg, surface_bg, 6.0) or tinted,
      bold = true,
      italic = false,
    }
  elseif secondary_fg then
    section = { fg = secondary_fg, bold = true, italic = false }
  end

  -- Soft accent-tinted float elevation ladder with solid accent badge pills:
  --   float surface -> rail active (9%) -> selection (16%) -> badge title & active pill (solid accent)
  local rail_active = bg_from("CursorLine", "CursorLine")
  local selection_bg_int = hl_bg("Visual")
  local selection = bg_from("Visual", "AdeSelection")
  local pill_active = { link = "PmenuSel" }
  local float_title = { link = "FloatTitle" }

  if surface_bg and accent_fg then
    rail_active = { bg = mix_rgb(surface_bg, accent_fg, 0.09) }
    selection_bg_int = mix_rgb(surface_bg, accent_fg, 0.16)
    selection = { bg = selection_bg_int }

    local badge_fg = surface_bg
    if normal_fg and contrast_ratio(normal_fg, accent_fg) > contrast_ratio(surface_bg, accent_fg) then
      badge_fg = normal_fg
    end
    local badge = { fg = badge_fg, bg = accent_fg, bold = true }
    float_title = badge
    pill_active = badge
  end

  -- Fuzzy match: bold warm foreground without a glaring solid background block.
  local match_spec = { link = "Search" }
  if surface_bg then
    local search_bg = hl_bg("Search")
    local candidate = nil
    if search_bg and contrast_ratio(search_bg, surface_bg) >= 5.0 then
      candidate = search_bg
    else
      for _, grp in ipairs({ "DiagnosticWarn", "Type", "Constant", "Special" }) do
        local c = hl_fg(grp)
        if c and contrast_ratio(c, surface_bg) >= 4.5 then
          candidate = c
          break
        end
      end
    end
    candidate = candidate or accent_fg
    if candidate then
      local ref_bg = selection_bg_int or surface_bg
      match_spec = {
        fg = normal_fg and lift_contrast(candidate, normal_fg, ref_bg, 4.5) or candidate,
        bold = true,
      }
    end
  end

  -- Footer keycaps: calm accent foreground harmonized with title & query.
  local key_spec = fg_from("Title", nil, "Special")
  if accent_fg and normal_fg and surface_bg then
    key_spec = { fg = lift_contrast(accent_fg, normal_fg, surface_bg, 5.0) }
  end

  -- Inline mode pills (`diff` / `write`) and running indicator.
  local inline_mode_diff = fg_from("DiagnosticOk", { bold = true }, "DiagnosticOk")
  local inline_mode_write = fg_from("DiagnosticWarn", { bold = true }, "DiagnosticWarn")
  local inline_running = fg_from("DiagnosticInfo", nil, "DiagnosticInfo")
  if surface_bg then
    local diff_fg = hl_fg("DiagnosticOk") or hl_fg("String")
    if diff_fg then
      local diff_bg = mix_rgb(surface_bg, diff_fg, 0.14)
      inline_mode_diff = {
        fg = normal_fg and lift_contrast(diff_fg, normal_fg, diff_bg, 4.5) or diff_fg,
        bg = diff_bg,
        bold = true,
      }
    end
    local write_fg = hl_fg("DiagnosticWarn") or hl_fg("WarningMsg") or hl_fg("Type")
    if write_fg then
      local write_bg = mix_rgb(surface_bg, write_fg, 0.16)
      inline_mode_write = {
        fg = normal_fg and lift_contrast(write_fg, normal_fg, write_bg, 4.5) or write_fg,
        bg = write_bg,
        bold = true,
      }
    end
  end
  if chat_bg and accent_fg then
    local run_bg = mix_rgb(chat_bg, accent_fg, 0.10)
    inline_running = {
      fg = normal_fg and lift_contrast(accent_fg, normal_fg, run_bg, 4.5) or accent_fg,
      bg = run_bg,
      italic = false,
    }
  end

  local out = {
    AdeWorkSummaryMuted = work_muted,
    AdeWorkSummaryCount = work_count,
    AdeFloatTitle = float_title,
    AdeFloatPlaceholder = tertiary,
    AdeFloatQuery = title_bold,
    AdeFloatRailActive = rail_active,
    AdeFloatRailActiveItem = title_bold,
    AdeFloatDisabled = tertiary,
    AdeFloatSection = section,
    AdeFloatSelection = selection,
    AdeFloatSelectionItem = normal_bold,
    AdeFloatActiveMark = ok_bold,
    AdeFloatActiveItem = ok_fg,
    AdeFloatDescription = secondary,
    AdeFloatTag = fg_from("Special", nil, "Special"),
    AdeFloatMatch = match_spec,
    AdeFloatEmpty = tertiary,
    AdeFloatLabel = secondary,
    AdeFloatPill = secondary,
    AdeFloatPillActive = pill_active,
    AdeFloatKey = key_spec,
    AdeFloatFooter = secondary,
    AdeInlineModeDiff = inline_mode_diff,
    AdeInlineModeWrite = inline_mode_write,
    AdeInlineRunning = inline_running,
  }
  if work_sep then
    out.AdeWorkSummarySep = work_sep
  end
  if work_chevron then
    out.AdeWorkSummaryChevron = work_chevron
  end
  if work_rail then
    out.AdeWorkSummaryRail = work_rail
  end
  if tool_tag then
    out.AdeToolTag = tool_tag
  end
  if tool_title then
    out.AdeToolTitle = tool_title
  end
  if user_bg_spec then
    out.AdeUserBg = user_bg_spec
  end
  if user_bar_spec then
    out.AdeUserBar = user_bar_spec
  end
  if user_body_spec then
    out.AdeUserBody = user_body_spec
  end
  if card_bg_spec then
    out.AdeCardBg = card_bg_spec
  end
  if thought_header_spec then
    out.AdeThought = thought_header_spec
  end
  if thought_body_spec then
    out.AdeThoughtBody = thought_body_spec
  end
  if quote_spec then
    out.AdeQuote = quote_spec
  end
  if quote_bar_spec then
    out.AdeQuoteBar = quote_bar_spec
  end
  if bullet_spec then
    out.AdeMdBullet = bullet_spec
  end
  if separator_spec then
    out.AdeSeparator = separator_spec
  end
  if toolbar_spec then
    out.AdeToolbar = toolbar_spec
  end
  if toolbar_accent_spec then
    out.AdeToolbarAccent = toolbar_accent_spec
  end
  if toolbar_muted_spec then
    out.AdeToolbarMuted = toolbar_muted_spec
  end
  if toolbar_sep_spec then
    out.AdeToolbarSep = toolbar_sep_spec
  end
  -- Foreground-only status/usage glyphs so they inherit `AdeToolbar`'s bar_bg
  -- instead of punching a `Normal` or `Diagnostic*` background box into the strip.
  if toolbar_idle_spec then
    out.AdeToolbarIdle = toolbar_idle_spec
  end
  if toolbar_running_spec then
    out.AdeToolbarRunning = toolbar_running_spec
  end
  if toolbar_waiting_spec then
    out.AdeToolbarWaiting = toolbar_waiting_spec
  end
  if toolbar_cancelling_spec then
    out.AdeToolbarCancelling = toolbar_cancelling_spec
  end
  out.AdeToolbarUsageWarn = toolbar_waiting_spec
  out.AdeToolbarUsageCritical = toolbar_cancelling_spec
  if mode_pill_specs then
    for k, spec in pairs(mode_pill_specs) do
      if spec then
        out[k] = spec
      end
    end
  end
  return out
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
