-- Configuration defaults, merging and validation.
local M = {}

---The template name a zero-config editor derives from its own leader launch.
---
---`teams.templates` normally names every worker template. When it is empty the
---front end derives exactly one from the current leader's own launch
---(`app/team.lua`), and this is its name: a workflow may name it without
---declaring a template, so a zero-config editor can still ask for workers. Its
---command never comes from configuration. `app/team.lua` reuses this constant.
M.BUILTIN_TEMPLATE = "worker"

---@class AdeAgentConfig
---@field command? string
---@field args? string[]
---@field env? table<string, string>
---@field default_mode? string|false

M.defaults = {
  -- Agent used when none is specified explicitly.
  agent = "opencode",

  -- Which implementation drives the chat.
  --   "direct"  the Lua ACP client in this plugin
  --   "service" nvim_ade_server holds the agent (it outlives Neovim)
  --   "auto"    use the service when it is reachable, otherwise direct
  -- Direct stays the default: the service backend is new, and a user who never
  -- installs the binary should keep working exactly as before.
  ---@type "direct"|"service"|"auto"
  backend = "auto",

  -- nvim_ade_server installation and startup.
  service = {
    -- A binary to use instead of the managed install. When set, install only
    -- checks `<path> version`; nothing is downloaded or compiled.
    path = nil,
    -- Where prebuilt archives are downloaded from.
    release_base = "https://github.com/btstream/ade.nvim/releases/download",
    -- Milliseconds for one `:Ade service install` run (download + extract, or
    -- a full cargo build).
    install_timeout = 10 * 60 * 1000,
    -- Milliseconds to wait for the service's ready line after spawning it.
    start_timeout = 5000,
    -- Leave a running agent behind when this Neovim exits or switches agent.
    -- Off means every exit stops the agent, which is the old direct behaviour.
    keep_alive = true,
    -- Seconds of idleness before the service stops itself (60-86400).
    idle_timeout = 1800,
    -- Record the event log (PROTOCOL.md 10) so a later Neovim can rebuild a
    -- conversation. The log only lives as long as the agent instance: it is
    -- deleted when the instance stops or the service restarts. With
    -- `event_log = false`, reopening later cannot show what happened while
    -- nobody was attached.
    event_log = true,
    -- Per-instance cap for that log, in MiB (16-4096).
    event_log_max_mb = 256,
    -- When the server already has sessions (this Neovim was closed while an
    -- agent kept running), reopen the most recent session for this cwd instead
    -- of starting an empty one.
    restore = true,
    restore_on_restart = true,
    -- Automatic reconnection attempts after an unexpected connection loss.
    -- 0 disables it; the backoff is 0.5s, 1s, 2s, 4s, 8s, then 15s each.
    reconnect_attempts = 8,
  },

  ---@type table<string, AdeAgentConfig>
  agents = {
    opencode = {
      command = "opencode",
      args = { "acp" },
      profile = "opencode",
    },
    -- The two other agents the compatibility work targets. A user config
    -- merged over these keeps the preset and can override any field.
    claude = {
      command = "claude-agent-acp",
      args = {},
      profile = "claude",
      default_mode = "auto",
    },
    pi = {
      command = "npx",
      -- The pi adapter is the georgeharker fork (`@geohar/pi-acp`), not the
      -- unscoped upstream `pi-acp` package: the fork carries the resume/close
      -- and MCP behaviour this plugin targets.
      args = { "-y", "@geohar/pi-acp" },
      profile = "pi",
    },
    antigravity = {
      command = "agy",
      args = { "acp" },
      profile = "antigravity",
      default_mode = "auto",
    },
    codex = {
      command = "npx",
      args = { "-y", "@zed-industries/codex-acp" },
      profile = "codex",
    },
  },

  -- Managed agent installs (Mason-style). Empty by default: nothing is
  -- downloaded until the user runs `:Ade install <id>`.
  manager = {
    -- Where agent packages live. A dedicated data directory, never the plugin
    -- or the project.
    root = nil, -- defaults to stdpath("data") .. "/ade/agents"
    -- Executables used for installs. Absolute paths are allowed.
    node = "node",
    npm = "npm",
    -- Milliseconds before an install is abandoned.
    install_timeout = 300000,
    -- Bytes of npm output kept per install for the log view.
    max_log_bytes = 1024 * 1024,
    -- Ask before installing/removing. Off by default: like Mason, pressing
    -- `i` in `:Ade agents install` (or running `:Ade install`) is the decision.
    confirm = false,
    -- Agents to install in the background after setup when missing, e.g.
    -- { "claude", "pi" }. Empty: nothing is downloaded unless asked.
    ensure_installed = {},
  },

  -- Client capabilities. Each switch exists so a capability can be turned off
  -- while diagnosing an agent, even after the implementation lands.
  capabilities = {
    elicitation = { form = true, url = false },
    auth_terminal = true,
    terminal_output_meta = true,
    boolean_config_options = true,
    fs = false,
    terminal = false,
  },

  -- Working directory for sessions. Defaults to vim.fn.getcwd().
  cwd = nil,

  -- MCP servers handed to `session/new`, `session/load` and `session/resume`.
  -- Each entry is an ACP `McpServer`: `{ type = "stdio", command, args, env }`
  -- or `{ type = "http"|"sse", url, headers }`. Entries the agent does not
  -- advertise support for are dropped rather than sent and rejected.
  mcp_servers = {},

  -- Teams (PROTOCOL.md section 20). `enabled` is the global switch; every new
  -- session starts with its own switch at `session_default`.
  teams = {
    enabled = true,
    session_default = true,
    auto_start = false,
    default = "default",
    -- Named workflows: `{ <name> = { summary?, text?, leader?, team?, columns? } }`.
    workflows = {},
    max_workers = 3,
    spawn_confirm = { auto = {} },
    limits = { max_turns_per_task = 30, max_turns_total = 200 },
    templates = {}, -- resolved to the inherited `worker` template when empty
    -- Deprecated team pane keys (W0f). `wide` and `members_width` are carried
    -- over to `teams.layout` during normalisation when the new keys are not
    -- set; see `M.team_aliases`.
    dashboard = {
      wide = 160,
      members_width = 32,
      keys = { interrupt = "<M-CR>" },
    },
    -- Team pane placement. The defaults reproduce the previous hard-coded
    -- behaviour: all panes split to the right, tree/members 32 columns, the
    -- board takes the free space, and below `float_below` columns every pane
    -- is a float.
    layout = {
      -- inherit: follow `layout.backend` (native | external)
      backend = "inherit", -- inherit | native | external
      -- native only: below this editor width every pane is a float
      float_below = 160,
      -- native only: same-side panes share one column/row. Off keeps the old
      -- layout: every pane opens its own column (left/right) or row
      -- (top/bottom), and an unsized pane takes the free space.
      stack = false,
      panes = {
        tree = { position = "right", size = 32 },
        members = { position = "right", size = 32 },
        -- No size: the board takes the free space.
        board = { position = "right" },
        -- The files pane stays docked on narrow editors unless explicitly
        -- configured to float.
        files = { position = "right", size = 32 },
      },
    },
  },

  completion = {
    native = true, -- keep <C-x><C-u>; external sources are explicitly configured
    max_items = 200, -- native menu only; the built-in file picker receives the full index
    -- Deprecated: file picking now always uses the built-in floating picker.
    picker = "internal",
    files = {
      backend = "auto", -- rg -> fd -> git -> asynchronous builtin walker
      command = false, -- optional argv; must emit NUL-delimited project-relative paths
      root = false, -- git root derived from session.cwd, or session.cwd outside git
      hidden = true,
      ignored = false,
      cache_ms = 10000,
      max_bytes = 16 * 1024 * 1024,
      max_projects = 4,
    },
  },

  memory = {
    max_block_bytes = 1024 * 1024,
    max_session_bytes = 16 * 1024 * 1024,
    max_cached_sessions = 8,
    max_total_bytes = 64 * 1024 * 1024,
    max_queued_messages = 16,
    max_queue_bytes = 4 * 1024 * 1024,
    max_drafts = 20,
  },

  log = {
    level = "warn",
    max_bytes = 1024 * 1024,
    -- When true, protocol payloads are logged at debug level with secrets redacted.
    protocol = false,
  },

  transport = {
    -- Maximum size of a single newline delimited JSON message. Large edits and
    -- tool outputs are delivered as one message, so this is well above the
    -- normal chunk size; exceeding it still closes the connection.
    max_line_bytes = 32 * 1024 * 1024,
    -- How many bytes of stderr to keep for diagnostics.
    stderr_keep_bytes = 64 * 1024,
    -- Milliseconds to wait for graceful shutdown before killing the process.
    shutdown_timeout = 2000,
    -- Milliseconds to wait for a response to a regular request.
    request_timeout = 30000,
    -- Per-method overrides. npx-based adapters can take a long time to boot.
    timeouts = {
      initialize = 120000,
      session_new = 60000,
      session_load = 120000,
    },
    -- Absolute ceiling for a prompt turn, in milliseconds. Prompts may run for
    -- minutes, so this is deliberately generous; it exists only so a wedged
    -- agent cannot hang the turn forever. 0 disables it.
    prompt_timeout = 6 * 600000,
    -- Bound queued decoded-line payloads and yield between dispatch batches.
    -- 0 means no total cap: memory grows instead of disconnecting.
    max_pending_bytes = 64 * 1024 * 1024,
    -- Spill complete unread lines asynchronously above this working-set target.
    -- 0 keeps everything in memory. This is not a hard memory bound: incoming
    -- callbacks, incomplete lines, JSON decoding and in-flight I/O also retain data.
    spill_bytes = 64 * 1024 * 1024,
    -- After decoding, split text updates larger than this into ordered parts so
    -- reduce/render can yield between them. 0 disables chunking.
    text_chunk_bytes = 64 * 1024,
    dispatch_budget_ms = 4,
  },

  layout = {
    ---@type "native"|"external"
    backend = "native",
    ---@type "right"|"left"
    position = "right",
    -- Width as a fraction of the editor columns (0 < width <= 1) or an absolute cell count (> 1).
    width = 65,
    min_width = 42,
    max_width = 120,
    input_height = 8,
    min_input_height = 4,
    max_input_height = 24,
    focus_input_on_open = true,
    -- Keep the previously focused window when the panel is closed.
    restore_focus = true,
    -- Lock the ADE windows to their own buffers ('winfixbuf'), so commands and
    -- plugins cannot replace the transcript or the composer with another file.
    lock_buffer = true,
  },

  ui = {
    -- Use Nerd Font icons. Set to false for a plain ASCII interface.
    icons = true,
    -- Per-profile Agent icons: chat_agents = { claude = "C" }.
    -- Per-mode overrides: modes = { claude = { acceptEdits = "E" } }.
    icon_overrides = {},
    -- Show agent thoughts expanded. Off by default, matching Zed's clean
    -- transcript; a collapsed header is still drawn so they can be opened.
    -- Kept for compatibility: `thoughts.default_expanded` supersedes it.
    show_thoughts = false,
    thoughts = {
      -- Expand reasoning by default instead of showing a collapsed header.
      default_expanded = false,
      -- Draw a header when collapsed. Turning this off hides completed
      -- thoughts entirely, with no way to expand them from the transcript.
      show_collapsed_header = true,
      -- Show reasoning live while it streams, and close it once finished.
      expand_while_streaming = true,
      collapse_on_finish = true,
    },
    -- Collapsible summary for a contiguous run of thoughts/tools before an
    -- agent reply. Press <CR> on the summary to expand the run.
    work_summary = {
      enabled = true,
      trigger = "on_reply", -- "on_reply" | "on_turn_end"
      include_thoughts = true,
      include_plan = false,
      show_chevron = true,
    },
    follow_output = true,
    wrap = true,
    -- Number of recent user messages the composer can recall. 0 disables it.
    input_history_limit = 50,
    -- Number of recently selected models shown at the top of the model picker.
    -- 0 disables the Recent section.
    recent_models = 5,
    paste_preview = {
      enabled = true,
      min_lines = 4,
      min_bytes = 512,
    },

    -- Deprecated: all selectors now use the built-in floating picker styled
    -- after `Models & Agents`. Kept so older configs continue to load cleanly.
    ---@type "internal"
    picker = "internal",

    -- Deprecated: `:Ade sessions` now always uses the built-in floating window.
    ---@type "internal"
    session_picker = "internal",

    -- Override any highlight group, e.g.
    --   highlights = { AdeUser = { fg = "#ff0000" } }
    -- Definitions given here replace the built-in ones. Groups can also be set
    -- from anywhere with `vim.api.nvim_set_hl`.
    ---@type table<string, table>
    highlights = {},

    render = {
      -- Opt-in: keep all text, but parse/paint code syntax near the viewport.
      lazy_syntax = false,
      profile = false,
      budget_ms = 4,
      overscan = 1,
      -- Above this many rows a full commit is written in slices. 0 disables.
      commit_rows = 2000,
      pagination = {
        -- Opt-in: native search/selection see only materialised history.
        enabled = false,
        page_blocks = 64,
        max_blocks = 192,
        page_bytes = 256 * 1024,
      },
    },

    title = {
      ---@type "auto"|"winbar"|"off"
      placement = "auto",
    },

    choice = {
      -- Any `nvim_open_win()` border: "none", "single", "double", "rounded",
      -- "solid", "shadow", or an 8-character array.
      ---@type string|string[]
      border = "rounded",
    },

    toolbar = {
      ---@type "auto"|"winbar"|"off"
      placement = "auto",
      show_usage = true,
      -- Refresh animation for the running indicator.
      animate = true,
      animation_interval = 120,
      component_separator = { text = " · ", hl = "AdeToolbarSep" },
      right_padding = 1,
      -- Agent configuration name or profile -> exact ACP mode ID -> highlight.
      mode_highlights = {
        claude = {
          default = "AdeToolbarModeClaudeDefault",
          acceptEdits = "AdeToolbarModeClaudeAcceptEdits",
          plan = "AdeToolbarModeClaudePlan",
          auto = "AdeToolbarModeClaudeAuto",
          bypassPermissions = "AdeToolbarModeClaudeBypassPermissions",
        },
        antigravity = {
          default = "AdeToolbarModeDefault",
          ["accept-edits"] = "AdeToolbarModeClaudeAcceptEdits",
          acceptEdits = "AdeToolbarModeClaudeAcceptEdits",
          plan = "AdeToolbarModePlan",
          auto = "AdeToolbarModeClaudeAuto",
        },
        codex = {
          default = "AdeToolbarModeDefault",
          ["read-only"] = "AdeToolbarModePlan",
          plan = "AdeToolbarModePlan",
          auto = "AdeToolbarModeClaudeAuto",
          ["full-access"] = "AdeToolbarModeClaudeBypassPermissions",
          full_access = "AdeToolbarModeClaudeBypassPermissions",
        },
      },
      sections = {
        left = {
          -- Solid mode pill separated from the model name by a single space.
          { "mode", separator = { right = { text = " ", hl = "AdeToolbar" } } },
          "model",
          { "thinking", max_width = 12 },
          { "handoff", max_width = 28 },
          { "attachments", separator = { text = " ", hl = "AdeToolbar" } },
        },
        right = {
          {
            "context",
            cond = function(ctx)
              return ctx.show_usage
            end,
          },
          {
            "cost",
            cond = function(ctx)
              return ctx.show_usage
            end,
          },
          "queue",
          "status",
        },
      },
    },

    -- Divider drawn between conversation turns.
    ---@type { form: "dot"|"turn"|"off" }
    separator = {
      -- "dot"  a thin rule with a centred dot
      -- "turn" the same rule with the turn number in the middle
      -- "off"  no divider
      form = "dot",
    },

    -- File-modifying tool calls (`edit`, `write`, `patch`) render their change
    -- as a diff inside the card.
    ---@type { context: integer, max_lines: integer, max_bytes: integer, syntax: boolean, max_syntax_rows: integer }
    diff = {
      -- Unchanged lines kept around each hunk.
      context = 3,
      -- Ceiling on rendered diff rows; the rest is summarised in one row.
      max_lines = 800,
      -- A larger old+new payload is not diffed at all (`diff too large`).
      max_bytes = 512 * 1024,
      -- Colour the diff rows with the file's own syntax.
      syntax = true,
      -- Above this many rows the colour is skipped: parsing is cheap per row but
      -- a first paint of a huge diff should still be instant.
      max_syntax_rows = 800,
    },
  },

  -- Buffer-local mappings for the two views.
  --
  -- Each view lists its own actions because the same action can want a
  -- different key in the composer and in the transcript (`add_selection` is
  -- `<C-]>` while typing but `S` while reading). A value is one of:
  --
  --   "<key>"                 one key, bound to every mode the action declares
  --   { "<key>", "<key>" }    several keys
  --   { n = "..", i = ".." }  per-mode keys
  --   false                   leave the action unbound
  --
  -- See `ade.ui.keymaps`: it owns which modes each action declares, and
  -- `config.validate` rejects keys it cannot use.
  keymaps = {
    input = {
      -- "<C-s>" while typing, and as the stop key when the composer is empty.
      send = "<C-s>",
      -- Unclaimed history keys are filled in during normalisation.
      pick_file = false,
      -- Reads an image from the system clipboard while composing. This
      -- deliberately overrides `i_CTRL-V` (literal insert) in the composer and
      -- `CTRL-V` (blockwise Visual) in its Normal mode, matching the terminal
      -- agent UIs. The terminal itself never forwards image bytes.
      paste_image = "<C-v>",
      cancel = "<C-c>",
      close_panel = "q",
      add_selection = "<C-]>",
      -- Normal mode uses a letter, insert mode an Alt combination. `<C-m>` must
      -- not be used: in a terminal it is the same key as <CR>.
      pick_model = { n = "M", i = "<M-m>" },
      pick_mode = { n = "m", i = "<M-b>" },
      cycle_mode = "<S-Tab>",
      pick_thinking = { n = "gT", i = "<M-e>" },
      new_session = "<C-n>",
      pick_session = "L",
      -- Moves the cursor into the pending question/permission card that floats
      -- over the bottom of the chat window.
      focus_choice = "<M-a>",
    },
    chat = {
      close_panel = "q",
      -- Both keys focus the composer: `i` is the Vim habit, `<C-s>` the one
      -- shared with the composer's own send key.
      focus_input = { "i", "<C-s>" },
      toggle_block = "<Tab>",
      prev_block = "[b",
      next_block = "]b",
      open_location = "<CR>",
      help = "g?",
      add_selection = "S",
      add_file = "F",
      add_diagnostics = "R",
      pick_model = "M",
      pick_mode = "m",
      cycle_mode = "<S-Tab>",
      pick_thinking = "gT",
      new_session = "<C-n>",
      pick_session = "L",
      scroll_bottom = "G",
      scroll_top = "gg",
      focus_choice = "<M-a>",
    },
    -- Inline editing. `visual` applies to the captured selection, `normal`
    -- inserts at the cursor.
    inline = {
      normal = "<leader>ai",
      visual = "<leader>ai",
    },
  },

  permissions = {
    ---@type "select"|"native"
    prompt = "select",
    -- option kinds that are selected automatically (use with care)
    auto_allow = {},
    -- show diff/command details in the permission picker
    show_details = true,
  },

  -- Local usage monitoring: per-turn token/cost ledger, Toolbar context
  -- threshold highlights, and fallback per-1M-token USD pricing table.
  usage = {
    enabled = true,
    -- Days to keep monthly JSONL ledger files (0 keeps history forever).
    retention_days = 90,
    -- Context window percentage thresholds for Toolbar warning highlights.
    warn_pct = 70,
    critical_pct = 90,
    -- Fallback USD prices per 1M tokens when an agent reports tokens without
    -- an explicit cost. Keys match exact model IDs or case-insensitive substrings.
    pricing = {
      ["claude-opus"] = { input = 15, output = 75, cache_read = 1.5, cache_write = 18.75 },
      ["claude-sonnet"] = { input = 3, output = 15, cache_read = 0.3, cache_write = 3.75 },
      ["claude-haiku"] = { input = 0.8, output = 4, cache_read = 0.08, cache_write = 1.0 },
      ["gpt-5"] = { input = 2.5, output = 10, cache_read = 0.25 },
      ["gpt-4.1"] = { input = 2, output = 8, cache_read = 0.5 },
      ["o3"] = { input = 2, output = 8, cache_read = 0.5 },
      ["o4-mini"] = { input = 1.1, output = 4.4, cache_read = 0.275 },
      ["gemini-2.5-pro"] = { input = 1.25, output = 10, cache_read = 0.31 },
      ["gemini-2.5-flash"] = { input = 0.15, output = 0.6, cache_read = 0.0375 },
      ["deepseek"] = { input = 0.27, output = 1.1, cache_read = 0.07 },
      ["kimi"] = { input = 0.6, output = 2.5, cache_read = 0.15 },
      ["glm"] = { input = 0.5, output = 2.0, cache_read = 0.1 },
      ["qwen"] = { input = 0.4, output = 1.2, cache_read = 0.1 },
      ["minimax"] = { input = 0.3, output = 1.2, cache_read = 0.06 },
    },
    -- External provider quota/stats probes surfaced inside `:Ade usage`.
    providers = {
      enabled = true,
      cache_ttl = 300,
      antigravity = { enabled = true },
      codex = { enabled = true },
      opencode_go = { enabled = true },
      opencode = { enabled = true },
    },
  },

  context = {
    max_file_bytes = 512 * 1024,
    max_selection_lines = 2000,

    -- Images are sent as ACP `image` blocks, which requires the agent's
    -- promptCapabilities.image. Only the path is kept while composing; base64
    -- is produced at send time. The default keeps one image plus its base64
    -- and JSON overhead inside `memory.max_queue_bytes`.
    images = {
      enabled = true,
      max_bytes = 3 * 1024 * 1024,
      max_per_message = 4,
      -- "auto" follows WAYLAND_DISPLAY / DISPLAY / TERMUX / pngpaste /
      -- powershell.exe. Set false to disable reading, or an argv whose stdout
      -- is the image (for an existing screenshot helper).
      clipboard = "auto",
      -- What a pasted or mentioned image path becomes. "link" keeps the file a
      -- resource_link; "inline" embeds the bytes for that message only.
      path_mode = "link",
      -- Cached clipboard images are content-addressed under
      -- stdpath("state")/ade/images and pruned by age and total size.
      ttl_hours = 24,
      max_cache_bytes = 64 * 1024 * 1024,
    },
  },

  inline = {
    enabled = true,
    -- How a finished inline request is returned to the buffer.
    --   "diff"  review every hunk before it is applied
    --   "write" apply immediately, still as one undoable change
    -- `by_filetype` overrides `mode` for exact filetypes, then for the first
    -- component of a compound filetype, then for "*". A buffer marked with the
    -- diff UI's "always accept" wins over all of them.
    review = {
      mode = "diff",
      by_filetype = {},
    },
    -- No visual selection: "cursor" lets the request decide what to change
    -- (the cursor is only a hint). "context" instead bounds edits to the
    -- visible context window around the cursor.
    scope = "cursor",
    -- Whole-line selections are what both Zed and CodeCompanion use for inline
    -- edits; turn this off to replace only the exact characters.
    expand_selection = true,
    -- Context shared above and below the selection, in bytes.
    context_bytes = 50000,
    max_copy_bytes = 8 * 1024 * 1024,
    -- A sibling copy keeps relative imports and project-root detection working.
    -- "state" writes to the state directory instead.
    copy_dir = "sibling",
    -- Allow the agent's write tools on files other than the copy.
    allow_writes = false,
    -- Allow shell commands. Only `execute` is affected; `delete`, `move` and
    -- unknown kinds are always refused unless listed in `allow_kinds`.
    allow_commands = false,
    -- Tool kinds that may run during an inline turn even though the defaults
    -- above refuse them. Values are ACP tool kinds ("execute", "delete", ...).
    allow_kinds = {},
    -- What to do when the agent's current mode edits without asking
    -- (Claude's acceptEdits/bypassPermissions/auto).
    --   "ask"    warn once and let the user continue or cancel
    --   "switch" temporarily switch to the safest mode, restore afterwards
    --   "off"    say nothing; rely on the on-disk change check below
    guard_mode = "ask",
    -- Floating windows used by inline editing. Colours are not set here: the
    -- groups named below are defined by `ui.highlights` and can be overridden
    -- there or with `nvim_set_hl`.
    window = {
      -- Any `nvim_open_win()` border: "none", "single", "double", "rounded",
      -- "solid", "shadow", or an 8-element table of characters.
      border = "rounded",
      -- "left" | "center" | "right"
      title_pos = "left",
      -- "minimal" hides the number/sign columns; "default" keeps window options.
      style = "minimal",
      highlights = {
        normal = "AdeInlinePrompt",
        border = "AdeInlineBorder",
        title = "AdeInlineTitle",
      },
      prompt = {
        -- "cursor" anchors near the cursor (flipping above when there is no
        -- room below); "window" anchors at the source window's top-left.
        placement = "cursor",
        -- Requested size. The height grows automatically up to `max_height` as
        -- lines are added; the result is always clamped to the screen.
        width = 72,
        height = 2,
        max_height = 8,
        -- Screen-cell offset from the anchor, applied before clamping.
        offset = { row = 0, col = 0 },
        -- Re-anchor when the cursor moves in the source window.
        follow_cursor = true,
      },
      review = {
        -- Where the review opens. "buffer" uses real side-by-side windows in a
        -- new tabpage; "float" renders the card-style view inside a floating
        -- window, since the side-by-side view needs real windows.
        target = "buffer",
        -- "3-column" is original | result | proposal; "2-column" drops the
        -- read-only original and shows result | proposal.
        layout = "3-column",
        -- Below this many columns the tabbed view falls back to the card
        -- renderer, which needs far less width.
        min_split_width = 90,
        -- Unchanged lines kept around each change: shown around each card in
        -- the fallback, and left unfolded around each hunk in the columns when
        -- `fold` is on.
        -- `syntax` colours the card rows with the file's own syntax.
        context = 3,
        syntax = true,
        -- Ceiling on rendered card rows.
        max_rows = 4000,
        -- Jump to the next pending hunk after accepting/rejecting one. On by
        -- default, so deciding a hunk moves the cursor to the next one that
        -- still needs a decision (wrapping around); set false to stay put.
        advance = true,
        -- Side-by-side window options: fold unchanged context further than
        -- `context` rows, and keep the columns scrolling and moving together.
        -- Off by default: the review opens fully unfolded.
        fold = false,
        sync_scroll = true,
        -- Relative line numbers, counted in real lines (filler rows are
        -- skipped). Off by default: absolute numbers can be compared across
        -- columns.
        relative_number = false,
        -- Show the accept/reject keys after the hunk under the cursor.
        hints = true,
        -- Deprecated and ignored: the review gutter no longer draws a fold
        -- column (`foldcolumn=0` always), since folds are off by default.
        -- Kept so existing configurations still validate.
        foldcolumn = 0,
        -- Float geometry. Only used when target = "float".
        placement = "center",
        width = 140,
        height = 25,
      },
    },
  },

  -- Show timeline notices sent by the agent (requires the session.notices capability).
  notices = true,
}

---Whether `t` is a plain table that should be merged rather than replaced.
---
---`vim.islist({})` is true, so an *empty* table must be treated as a map when
---the default at the same key is a map: otherwise `ui = {}` would wipe every
---default instead of leaving them intact.
---@param t any
---@param default any
---@return boolean
local function is_map(t, default)
  if type(t) ~= "table" then
    return false
  end
  if next(t) == nil then
    -- Empty table: follow the default's shape.
    return type(default) == "table" and not vim.islist(default)
  end
  return not vim.islist(t)
end

---Deep merge `over` into `base` without mutating either.
---
---Nested tables are copied, so the merged result never shares structure with
---`base` (the module defaults) or with `over` (the user's table). Sharing them
---meant validation-time normalisation such as `agent.args = agent.args or {}`
---wrote into the global defaults.
---@param base table
---@param over table|nil
---@return table
function M.merge(base, over)
  local out = {}
  for k, v in pairs(base) do
    if type(v) == "table" then
      out[k] = M.merge(v, nil)
    else
      out[k] = v
    end
  end
  for k, v in pairs(over or {}) do
    if is_map(v, out[k]) and is_map(out[k], out[k]) then
      out[k] = M.merge(out[k], v)
    elseif type(v) == "table" and not vim.islist(v) then
      out[k] = M.merge({}, v)
    elseif type(v) == "table" then
      -- Lists are replaced wholesale, but still deep-copied so callers cannot
      -- mutate the merged config through the table they passed in.
      out[k] = vim.deepcopy(v)
    else
      out[k] = v
    end
  end
  return out
end

local function fail(fmt, ...)
  error("ade.nvim: " .. string.format(fmt, ...), 0)
end

local function check_enum(value, allowed, path)
  for _, v in ipairs(allowed) do
    if value == v then
      return
    end
  end
  fail("%s must be one of %s, got %s", path, table.concat(allowed, ", "), vim.inspect(value))
end

local function check_border(value, path)
  local border_ok = type(value) == "table"
  if border_ok then
    if vim.islist(value) then
      if #value ~= 8 then
        fail(path .. " must be a name or a table of 8 characters")
      end
      for _, char in ipairs(value) do
        if type(char) ~= "string" or vim.fn.strdisplaywidth(char) > 1 then
          fail(path .. " characters must be strings of at most one display cell")
        end
      end
    else
      border_ok = false
    end
  end
  if not border_ok then
    check_enum(value, { "none", "single", "double", "rounded", "solid", "shadow" }, path)
  end
end

local function check_number(value, min, max, path)
  if type(value) ~= "number" then
    fail("%s must be a number, got %s", path, type(value))
  end
  -- NaN compares false to everything, so it would slip past the range check.
  if value ~= value then
    fail("%s must be a number, got NaN", path)
  end
  if value < min or value > max then
    fail("%s must be between %s and %s, got %s", path, min, max, value)
  end
end

---Validate and normalize a merged configuration table.
---@param cfg table
---@return table
---The configuration last accepted by `setup`.
---
---Health checks need the effective config, but they must not go through the
---controller: that would make the diagnostic module depend on the whole app just
---to read a table. `setup` stores the validated result here.
---@type table|nil
M.current = nil

---Remember the config a `setup` call settled on.
---@param cfg table
function M.remember(cfg)
  M.current = cfg
end

---The effective configuration, falling back to the defaults before any setup.
---@return table
function M.effective()
  return M.current or M.validate(M.merge(M.defaults, {}))
end

local function check_hl(value, path)
  if type(value) ~= "string" or not value:match("^@?[%w_.]+$") then
    fail("%s must be a highlight group name", path)
  end
end

local function check_separator(value, path, allow_edges)
  if value == false or type(value) == "string" then
    return
  end
  if type(value) ~= "table" then
    fail("%s must be a string, false or a separator table", path)
  end
  if value.text ~= nil then
    if type(value.text) ~= "string" or value.left ~= nil or value.right ~= nil then
      fail("%s must specify text (with optional hl) or left/right", path)
    end
    if value.hl ~= nil then
      check_hl(value.hl, path .. ".hl")
    end
  elseif allow_edges and (value.left ~= nil or value.right ~= nil) and value.hl == nil then
    for _, side in ipairs({ "left", "right" }) do
      if value[side] ~= nil then
        check_separator(value[side], path .. "." .. side, false)
      end
    end
  else
    fail("%s must specify separator text", path)
  end
end

local function validate_toolbar(toolbar)
  check_number(toolbar.right_padding, 0, 10000, "ui.toolbar.right_padding")
  if toolbar.right_padding % 1 ~= 0 then
    fail("ui.toolbar.right_padding must be an integer")
  end
  if toolbar.component_separator ~= nil then
    check_separator(toolbar.component_separator, "ui.toolbar.component_separator", false)
  end
  local mode_highlights = toolbar.mode_highlights
  if type(mode_highlights) ~= "table" then
    fail("ui.toolbar.mode_highlights must be a table")
  end
  for agent, modes in pairs(mode_highlights) do
    if type(agent) ~= "string" or type(modes) ~= "table" then
      fail("ui.toolbar.mode_highlights must map agent names to tables of mode IDs")
    end
    for id, group in pairs(modes) do
      if type(id) ~= "string" then
        fail("ui.toolbar.mode_highlights.%s must use string mode IDs", agent)
      end
      check_hl(group, "ui.toolbar.mode_highlights." .. agent .. "." .. id)
    end
  end
  if toolbar.sections == nil then
    return
  end
  if type(toolbar.sections) ~= "table" then
    fail("ui.toolbar.sections must be a table")
  end
  local components = require("ade.ui.toolbar_sections").components
  for side, list in pairs(toolbar.sections) do
    if side ~= "left" and side ~= "right" then
      fail("ui.toolbar.sections only accepts left and right")
    end
    if type(list) ~= "table" or not vim.islist(list) then
      fail("ui.toolbar.sections.%s must be a list", side)
    end
    for i, entry in ipairs(list) do
      local path = string.format("ui.toolbar.sections.%s[%d]", side, i)
      local spec = type(entry) == "table" and entry or { entry }
      local key = spec[1]
      if type(key) ~= "function" and (type(key) ~= "string" or not components[key]) then
        fail("%s must name a built-in component or provide a function", path)
      end
      if spec.separator ~= nil then
        check_separator(spec.separator, path .. ".separator", true)
      end
      if spec.color ~= nil then
        check_hl(spec.color, path .. ".color")
      end
      for _, field in ipairs({ "cond", "fmt" }) do
        if spec[field] ~= nil and type(spec[field]) ~= "function" then
          fail("%s.%s must be a function", path, field)
        end
      end
      local function check_padding(value, suffix)
        check_number(value, 0, 10000, path .. suffix)
        if value % 1 ~= 0 then
          fail("%s%s must be an integer", path, suffix)
        end
      end
      if type(spec.padding) == "table" then
        for k, v in pairs(spec.padding) do
          if k ~= "left" and k ~= "right" then
            fail("%s.padding only accepts left and right", path)
          end
          check_padding(v, ".padding." .. k)
        end
      elseif spec.padding ~= nil then
        check_padding(spec.padding, ".padding")
      end
      if spec.max_width ~= nil then
        check_padding(spec.max_width, ".max_width")
      end
      if spec.priority ~= nil then
        check_number(spec.priority, -10000, 10000, path .. ".priority")
      end
    end
  end
end

local function validate_icons(overrides)
  if type(overrides) ~= "table" then
    fail("ui.icon_overrides must be a table")
  end
  local function check_icon(value, path)
    if value ~= false and (type(value) ~= "string" or value:find("%c")) then
      fail("%s must be a single-line string or false", path)
    end
  end
  for key, value in pairs(overrides) do
    local path = "ui.icon_overrides." .. tostring(key)
    if key == "modes" then
      if type(value) ~= "table" then
        fail("%s must be a table", path)
      end
      for agent, modes in pairs(value) do
        if type(agent) ~= "string" or type(modes) ~= "table" then
          fail("%s must map agent names to tables of mode IDs", path)
        end
        for id, icon in pairs(modes) do
          if type(id) ~= "string" then
            fail("%s.%s must use string mode IDs", path, agent)
          end
          check_icon(icon, path .. "." .. agent .. "." .. id)
        end
      end
    elseif key == "chat_agents" then
      if type(value) ~= "table" then
        fail("%s must be a table", path)
      end
      for agent, icon in pairs(value) do
        if type(agent) ~= "string" or agent == "" then
          fail("%s must use non-empty string agent or profile names", path)
        end
        check_icon(icon, path .. "." .. agent)
      end
    elseif key == "spinner_frames" and value ~= false then
      if type(value) ~= "table" or not vim.islist(value) or #value == 0 then
        fail("%s must be false or a non-empty list of frames", path)
      end
      for _, frame in ipairs(value) do
        if type(frame) ~= "string" or frame == "" or frame:find("%c") then
          fail("%s must contain non-empty single-line strings", path)
        end
      end
    else
      check_icon(value, path)
    end
  end
end

---Read a value from the user's raw table, before defaults were merged.
---@param raw any
---@param path string[]
---@return any
local function raw_get(raw, path)
  local node = raw
  for _, key in ipairs(path) do
    if type(node) ~= "table" then
      return nil
    end
    node = node[key]
  end
  return node
end

---Carry the deprecated `teams.dashboard` keys over to `teams.layout`.
---
---Defaults are deep-merged, so a new key that still holds its default is
---indistinguishable from one the user set. `raw` is the user's table before
---merging, which tells the two apart; a value set at the new key always wins.
---
---Without `raw` nothing is carried over: guessing from the merged table could
---overwrite a new key the caller already set to its default.
---@param cfg table merged configuration
---@param raw table|nil user configuration
function M.team_aliases(cfg, raw)
  if type(raw) ~= "table" then
    return
  end
  local teams = cfg.teams
  if type(teams) ~= "table" then
    return
  end
  local layout, dashboard = teams.layout, teams.dashboard
  if type(layout) ~= "table" or type(dashboard) ~= "table" then
    return
  end
  if dashboard.wide ~= nil and raw_get(raw, { "teams", "layout", "float_below" }) == nil then
    layout.float_below = dashboard.wide
  end
  if dashboard.members_width == nil then
    return
  end
  local panes = layout.panes
  if type(panes) ~= "table" then
    return
  end
  for _, name in ipairs({ "tree", "members" }) do
    local pane = panes[name]
    if type(pane) == "table" and raw_get(raw, { "teams", "layout", "panes", name, "size" }) == nil then
      pane.size = dashboard.members_width
    end
  end
end

---Validate and normalize a merged configuration table.
---@param cfg table
---@param raw table|nil the user's configuration before defaults were merged
function M.validate(cfg, raw)
  M.team_aliases(cfg, raw)
  M.normalize_keymaps(cfg)
  check_enum(cfg.backend, { "direct", "service", "auto" }, "backend")
  local service = cfg.service
  if type(service) ~= "table" then
    fail("service must be a table, got %s", type(service))
  end
  if service.path ~= nil and service.path ~= "" then
    if type(service.path) ~= "string" then
      fail("service.path must be a string or nil")
    end
    if service.path:find("\0", 1, true) then
      fail("service.path must not contain NUL")
    end
  end
  if type(service.release_base) ~= "string" then
    fail("service.release_base must be an https:// URL")
  end
  local base_error = require("ade.service.url").release_base_error(service.release_base)
  if base_error then
    fail("%s", base_error)
  end
  check_number(service.install_timeout, 1000, 3600000, "service.install_timeout")
  check_number(service.start_timeout, 100, 120000, "service.start_timeout")
  if type(service.keep_alive) ~= "boolean" then
    fail("service.keep_alive must be a boolean")
  end
  check_number(service.idle_timeout, 60, 86400, "service.idle_timeout")
  if service.idle_timeout % 1 ~= 0 then
    fail("service.idle_timeout must be a whole number of seconds")
  end
  if type(service.event_log) ~= "boolean" then
    fail("service.event_log must be a boolean")
  end
  check_number(service.event_log_max_mb, 16, 4096, "service.event_log_max_mb")
  if service.event_log_max_mb % 1 ~= 0 then
    fail("service.event_log_max_mb must be a whole number of megabytes")
  end
  if type(service.restore) ~= "boolean" then
    fail("service.restore must be a boolean")
  end
  if type(service.restore_on_restart) ~= "boolean" then
    fail("service.restore_on_restart must be a boolean")
  end
  check_number(service.reconnect_attempts, 0, 50, "service.reconnect_attempts")
  if service.reconnect_attempts % 1 ~= 0 then
    fail("service.reconnect_attempts must be a whole number")
  end
  if cfg.backend == "service" and service.path ~= nil and type(service.path) ~= "string" then
    fail("service.path must be a string or nil")
  end
  local completion = cfg.completion
  if type(completion) ~= "table" or type(completion.files) ~= "table" then
    fail("completion and completion.files must be tables")
  end
  local files = completion.files
  -- `completion.picker` is deprecated (always built-in); accept legacy values without failing setup.
  check_enum(completion.picker, { "internal", "vim", "fzf-lua", "snacks", "telescope" }, "completion.picker")
  check_enum(files.backend, { "auto", "rg", "fd", "git", "builtin" }, "completion.files.backend")
  for _, key in ipairs({ "hidden", "ignored" }) do
    if type(files[key]) ~= "boolean" then
      fail("completion.files.%s must be a boolean", key)
    end
  end
  if type(completion.native) ~= "boolean" then
    fail("completion.native must be a boolean")
  end
  for _, spec in ipairs({
    { completion.max_items, 1, 10000, "completion.max_items" },
    { files.cache_ms, 0, 3600000, "completion.files.cache_ms" },
    { files.max_bytes, 1024, 1024 * 1024 * 1024, "completion.files.max_bytes" },
    { files.max_projects, 1, 64, "completion.files.max_projects" },
  }) do
    check_number(unpack(spec))
    if spec[1] % 1 ~= 0 then
      fail("%s must be an integer", spec[4])
    end
  end
  if files.root ~= false and type(files.root) ~= "string" and type(files.root) ~= "function" then
    fail("completion.files.root must be false, a string or a function")
  end
  if type(files.root) == "string" and files.root:find("\0", 1, true) then
    fail("completion.files.root must not contain NUL")
  end
  if files.command ~= false then
    if type(files.command) ~= "table" or not vim.islist(files.command) or #files.command == 0 then
      fail("completion.files.command must be false or a non-empty argv list")
    end
    for _, arg in ipairs(files.command) do
      if type(arg) ~= "string" or arg:find("\0", 1, true) then
        fail("completion.files.command arguments must be strings without NUL")
      end
    end
    if files.command[1] == "" then
      fail("completion.files.command executable must not be empty")
    end
  end
  for _, key in ipairs({ "max_block_bytes", "max_session_bytes", "max_total_bytes", "max_queue_bytes" }) do
    check_number(cfg.memory[key], 1024, 1024 * 1024 * 1024, "memory." .. key)
  end
  for _, key in ipairs({ "max_cached_sessions", "max_queued_messages", "max_drafts" }) do
    check_number(cfg.memory[key], 1, 10000, "memory." .. key)
  end
  if cfg.memory.max_block_bytes > cfg.memory.max_session_bytes then
    fail("memory.max_block_bytes must not exceed memory.max_session_bytes")
  end
  check_enum(cfg.agent, vim.tbl_keys(cfg.agents), "agent")
  check_enum(cfg.layout.backend, { "native", "external" }, "layout.backend")
  check_enum(cfg.layout.position, { "right", "left" }, "layout.position")
  check_number(cfg.layout.width, 0.05, 1000, "layout.width")
  check_number(cfg.layout.input_height, 1, 200, "layout.input_height")
  -- `ui.picker` / `ui.session_picker` are deprecated (always built-in); keep
  -- legacy values accepted so existing user configs do not fail validation.
  check_enum(cfg.ui.picker, { "internal", "vim" }, "ui.picker")
  check_enum(cfg.ui.session_picker, { "internal", "snacks" }, "ui.session_picker")
  check_enum(cfg.ui.title.placement, { "auto", "winbar", "off" }, "ui.title.placement")
  if type(cfg.ui.choice) ~= "table" then
    fail("ui.choice must be a table")
  end
  check_border(cfg.ui.choice.border, "ui.choice.border")
  check_enum(cfg.ui.toolbar.placement, { "auto", "winbar", "off" }, "ui.toolbar.placement")
  check_number(cfg.ui.input_history_limit, 0, 10000, "ui.input_history_limit")
  if cfg.ui.input_history_limit % 1 ~= 0 then
    fail("ui.input_history_limit must be an integer")
  end
  check_number(cfg.ui.recent_models, 0, 100, "ui.recent_models")
  if cfg.ui.recent_models % 1 ~= 0 then
    fail("ui.recent_models must be an integer")
  end
  local paste = cfg.ui.paste_preview
  if type(paste) ~= "table" or type(paste.enabled) ~= "boolean" then
    fail("ui.paste_preview must be a table with a boolean enabled field")
  end
  for key, min in pairs({ min_lines = 2, min_bytes = 1 }) do
    local path = "ui.paste_preview." .. key
    check_number(paste[key], min, 200 * 1024, path)
    if paste[key] % 1 ~= 0 then
      fail("%s must be an integer", path)
    end
  end
  validate_toolbar(cfg.ui.toolbar)
  validate_icons(cfg.ui.icon_overrides)
  check_enum(cfg.ui.separator.form, { "dot", "turn", "off" }, "ui.separator.form")
  if type(cfg.ui.diff) ~= "table" then
    fail("ui.diff must be a table")
  end
  local render = cfg.ui.render
  if type(render) ~= "table" or type(render.pagination) ~= "table" then
    fail("ui.render and ui.render.pagination must be tables")
  end
  for _, key in ipairs({ "lazy_syntax", "profile" }) do
    if type(render[key]) ~= "boolean" then
      fail("ui.render." .. key .. " must be a boolean")
    end
  end
  if type(render.pagination.enabled) ~= "boolean" then
    fail("ui.render.pagination.enabled must be a boolean")
  end
  check_number(render.budget_ms, 1, 100, "ui.render.budget_ms")
  check_number(render.commit_rows, 0, 1000000, "ui.render.commit_rows")
  check_number(render.overscan, 0, 5, "ui.render.overscan")
  for _, key in ipairs({ "page_blocks", "max_blocks" }) do
    check_number(render.pagination[key], 1, 10000, "ui.render.pagination." .. key)
    if render.pagination[key] % 1 ~= 0 then
      fail("ui.render.pagination." .. key .. " must be an integer")
    end
  end
  if render.pagination.max_blocks < render.pagination.page_blocks then
    fail("ui.render.pagination.max_blocks must be at least page_blocks")
  end
  check_number(render.pagination.page_bytes, 1024, 1024 * 1024 * 1024, "ui.render.pagination.page_bytes")
  check_number(cfg.ui.diff.context, 0, 100, "ui.diff.context")
  check_number(cfg.ui.diff.max_lines, 1, 100000, "ui.diff.max_lines")
  check_number(cfg.ui.diff.max_bytes, 1024, 1024 * 1024 * 1024, "ui.diff.max_bytes")
  check_number(cfg.ui.diff.max_syntax_rows, 0, 100000, "ui.diff.max_syntax_rows")
  if type(cfg.ui.diff.syntax) ~= "boolean" then
    fail("ui.diff.syntax must be a boolean")
  end
  check_enum(cfg.permissions.prompt, { "select", "native" }, "permissions.prompt")
  if type(cfg.ui.thoughts) ~= "table" then
    fail("ui.thoughts must be a table")
  end
  -- `vim.islist({})` is true, so an empty table has to be allowed: `ui = {}`
  -- must not fail just because the defaults leave this map empty.
  if type(cfg.ui.highlights) ~= "table" or (next(cfg.ui.highlights) ~= nil and vim.islist(cfg.ui.highlights)) then
    fail("ui.highlights must be a table of group -> definition")
  end
  if type(cfg.ui.thoughts.default_expanded) ~= "boolean" then
    fail("ui.thoughts.default_expanded must be a boolean")
  end
  if type(cfg.ui.thoughts.show_collapsed_header) ~= "boolean" then
    fail("ui.thoughts.show_collapsed_header must be a boolean")
  end
  if type(cfg.ui.thoughts.expand_while_streaming) ~= "boolean" then
    fail("ui.thoughts.expand_while_streaming must be a boolean")
  end
  if type(cfg.ui.thoughts.collapse_on_finish) ~= "boolean" then
    fail("ui.thoughts.collapse_on_finish must be a boolean")
  end
  local work_summary = cfg.ui.work_summary
  if type(work_summary) ~= "table" then
    fail("ui.work_summary must be a table")
  end
  for _, key in ipairs({ "enabled", "include_thoughts", "include_plan", "show_chevron" }) do
    if type(work_summary[key]) ~= "boolean" then
      fail("ui.work_summary." .. key .. " must be a boolean")
    end
  end
  check_enum(work_summary.trigger, { "on_reply", "on_turn_end" }, "ui.work_summary.trigger")

  check_number(cfg.layout.min_width, 1, 10000, "layout.min_width")
  check_number(cfg.layout.max_width, 1, 10000, "layout.max_width")
  if cfg.layout.min_width > cfg.layout.max_width then
    fail("layout.min_width must not exceed layout.max_width")
  end
  check_number(cfg.layout.min_input_height, 1, 200, "layout.min_input_height")
  check_number(cfg.layout.max_input_height, 1, 200, "layout.max_input_height")
  if cfg.layout.min_input_height > cfg.layout.max_input_height then
    fail("layout.min_input_height must not exceed layout.max_input_height")
  end

  -- Transport limits: a bad value here either aborts on the first message or
  -- makes every prompt "too large", so validate eagerly.
  check_number(cfg.transport.max_line_bytes, 1024, 1024 * 1024 * 1024, "transport.max_line_bytes")
  check_number(cfg.transport.stderr_keep_bytes, 0, 1024 * 1024 * 1024, "transport.stderr_keep_bytes")
  check_number(cfg.transport.shutdown_timeout, 0, 600000, "transport.shutdown_timeout")
  check_number(cfg.transport.request_timeout, 0, 3600000, "transport.request_timeout")
  if type(cfg.transport.timeouts) ~= "table" then
    fail("transport.timeouts must be a table, got %s", type(cfg.transport.timeouts))
  end
  for _, method in ipairs({ "initialize", "session_new", "session_load" }) do
    check_number(cfg.transport.timeouts[method], 0, 24 * 3600 * 1000, "transport.timeouts." .. method)
  end
  check_number(cfg.transport.prompt_timeout, 0, 24 * 3600 * 1000, "transport.prompt_timeout")
  -- 0 disables the total cap; any positive value must still be usable.
  check_number(cfg.transport.max_pending_bytes, 0, 1024 * 1024 * 1024, "transport.max_pending_bytes")
  if cfg.transport.max_pending_bytes > 0 and cfg.transport.max_pending_bytes < 1024 then
    fail("transport.max_pending_bytes must be 0 or at least 1024")
  end
  check_number(cfg.transport.spill_bytes, 0, 1024 * 1024 * 1024, "transport.spill_bytes")
  if cfg.transport.spill_bytes > 0 and cfg.transport.spill_bytes < 1024 then
    fail("transport.spill_bytes must be 0 or at least 1024")
  end
  check_number(cfg.transport.text_chunk_bytes, 0, 1024 * 1024, "transport.text_chunk_bytes")
  if cfg.transport.text_chunk_bytes > 0 and cfg.transport.text_chunk_bytes < 1024 then
    fail("transport.text_chunk_bytes must be 0 or at least 1024")
  end
  check_number(cfg.transport.dispatch_budget_ms, 1, 100, "transport.dispatch_budget_ms")

  check_enum(cfg.log.level, { "trace", "debug", "info", "warn", "error" }, "log.level")
  check_number(cfg.log.max_bytes, 0, 1024 * 1024 * 1024, "log.max_bytes")
  if type(cfg.log.protocol) ~= "boolean" then
    fail("log.protocol must be a boolean, got %s", type(cfg.log.protocol))
  end

  local usage = cfg.usage
  if type(usage) ~= "table" then
    fail("usage must be a table")
  end
  if type(usage.enabled) ~= "boolean" then
    fail("usage.enabled must be a boolean")
  end
  check_number(usage.retention_days, 0, 3650, "usage.retention_days")
  check_number(usage.warn_pct, 1, 100, "usage.warn_pct")
  check_number(usage.critical_pct, 1, 100, "usage.critical_pct")
  if usage.critical_pct < usage.warn_pct then
    fail("usage.critical_pct must be >= usage.warn_pct")
  end
  if type(usage.pricing) ~= "table" then
    fail("usage.pricing must be a table")
  end
  for model_key, spec in pairs(usage.pricing) do
    if type(model_key) ~= "string" or model_key == "" or type(spec) ~= "table" then
      fail("usage.pricing entries must map non-empty model names to tables")
    end
    check_number(spec.input, 0, 10000, "usage.pricing." .. model_key .. ".input")
    check_number(spec.output, 0, 10000, "usage.pricing." .. model_key .. ".output")
    if spec.cache_read ~= nil then
      check_number(spec.cache_read, 0, 10000, "usage.pricing." .. model_key .. ".cache_read")
    end
    if spec.cache_write ~= nil then
      check_number(spec.cache_write, 0, 10000, "usage.pricing." .. model_key .. ".cache_write")
    end
  end
  local providers = usage.providers
  if type(providers) ~= "table" then
    fail("usage.providers must be a table")
  end
  if type(providers.enabled) ~= "boolean" then
    fail("usage.providers.enabled must be a boolean")
  end
  check_number(providers.cache_ttl, 0, 3600, "usage.providers.cache_ttl")
  for _, pname in ipairs({ "antigravity", "codex", "opencode_go", "opencode" }) do
    local pcfg = providers[pname]
    if type(pcfg) ~= "table" or type(pcfg.enabled) ~= "boolean" then
      fail("usage.providers." .. pname .. ".enabled must be a boolean")
    end
  end

  check_number(cfg.context.max_file_bytes, 0, 1024 * 1024 * 1024, "context.max_file_bytes")
  check_number(cfg.context.max_selection_lines, 0, 1000000, "context.max_selection_lines")

  local inline = cfg.inline
  if type(inline) ~= "table" then
    fail("inline must be a table")
  end
  if type(inline.enabled) ~= "boolean" then
    fail("inline.enabled must be a boolean")
  end
  check_enum(inline.scope, { "cursor", "context" }, "inline.scope")
  check_enum(inline.copy_dir, { "sibling", "state" }, "inline.copy_dir")
  if type(inline.expand_selection) ~= "boolean" then
    fail("inline.expand_selection must be a boolean")
  end
  if type(inline.allow_writes) ~= "boolean" then
    fail("inline.allow_writes must be a boolean")
  end
  if type(inline.allow_commands) ~= "boolean" then
    fail("inline.allow_commands must be a boolean")
  end
  if
    type(inline.allow_kinds) ~= "table" or (next(inline.allow_kinds) ~= nil and not vim.islist(inline.allow_kinds))
  then
    fail("inline.allow_kinds must be a list")
  end
  for _, kind in ipairs(inline.allow_kinds) do
    if type(kind) ~= "string" or kind == "" then
      fail("inline.allow_kinds entries must be non-empty tool kinds")
    end
  end
  check_enum(inline.guard_mode, { "ask", "switch", "off" }, "inline.guard_mode")
  check_number(inline.context_bytes, 1024, 8 * 1024 * 1024, "inline.context_bytes")
  check_number(inline.max_copy_bytes, 1024, 64 * 1024 * 1024, "inline.max_copy_bytes")
  local window = inline.window
  if type(window) ~= "table" then
    fail("inline.window must be a table")
  end
  check_border(window.border, "inline.window.border")
  check_enum(window.title_pos, { "left", "center", "right" }, "inline.window.title_pos")
  check_enum(window.style, { "minimal", "default" }, "inline.window.style")
  if type(window.highlights) ~= "table" then
    fail("inline.window.highlights must be a table")
  end
  for _, name in ipairs({ "normal", "border", "title" }) do
    local group = window.highlights[name]
    if type(group) ~= "string" or group == "" or group:find("%s") then
      fail("inline.window.highlights.%s must be a non-empty highlight group name", name)
    end
  end
  local prompt = window.prompt
  if type(prompt) ~= "table" then
    fail("inline.window.prompt must be a table")
  end
  check_enum(prompt.placement, { "cursor", "window" }, "inline.window.prompt.placement")
  check_number(prompt.width, 10, 1000, "inline.window.prompt.width")
  check_number(prompt.height, 1, 100, "inline.window.prompt.height")
  if prompt.max_height ~= nil then
    check_number(prompt.max_height, 1, 100, "inline.window.prompt.max_height")
  end
  if type(prompt.offset) ~= "table" then
    fail("inline.window.prompt.offset must be a table")
  end
  check_number(prompt.offset.row, -1000, 1000, "inline.window.prompt.offset.row")
  check_number(prompt.offset.col, -1000, 1000, "inline.window.prompt.offset.col")
  if type(prompt.follow_cursor) ~= "boolean" then
    fail("inline.window.prompt.follow_cursor must be a boolean")
  end
  local review = inline.review
  if type(review) ~= "table" then
    fail("inline.review must be a table")
  end
  check_enum(review.mode, { "diff", "write" }, "inline.review.mode")
  local overrides = review.by_filetype
  if overrides == nil then
    overrides = {}
  end
  if type(overrides) ~= "table" or (next(overrides) ~= nil and vim.islist(overrides)) then
    fail("inline.review.by_filetype must be a table of filetype -> mode")
  end
  local count = 0
  for pattern, value in pairs(overrides) do
    count = count + 1
    if type(pattern) ~= "string" or pattern == "" or pattern:find("%s") then
      fail("inline.review.by_filetype keys must be non-empty filetypes without whitespace")
    end
    if type(value) == "table" then
      if (next(value) ~= nil and vim.islist(value)) or type(value.mode) ~= "string" then
        fail("inline.review.by_filetype[%q] must be a mode or a table with a mode", pattern)
      end
      value = value.mode
    end
    check_enum(value, { "diff", "write" }, "inline.review.by_filetype[" .. pattern .. "]")
  end
  if count > 256 then
    fail("inline.review.by_filetype has %d entries; at most 256 are supported", count)
  end
  local review_window = window.review
  if type(review_window) ~= "table" then
    fail("inline.window.review must be a table")
  end
  check_enum(review_window.placement, { "center", "cursor" }, "inline.window.review.placement")
  check_enum(review_window.target, { "buffer", "float" }, "inline.window.review.target")
  check_number(review_window.width, 20, 2000, "inline.window.review.width")
  check_number(review_window.height, 3, 500, "inline.window.review.height")
  check_enum(review_window.layout, { "3-column", "2-column" }, "inline.window.review.layout")
  check_number(review_window.min_split_width, 10, 2000, "inline.window.review.min_split_width")
  check_number(review_window.max_rows, 10, 1000000, "inline.window.review.max_rows")
  check_number(review_window.context, 0, 1000, "inline.window.review.context")
  check_number(review_window.foldcolumn, 0, 20, "inline.window.review.foldcolumn")
  for _, key in ipairs({ "advance", "syntax", "fold", "sync_scroll", "relative_number", "hints" }) do
    if type(review_window[key]) ~= "boolean" then
      fail("inline.window.review.%s must be a boolean", key)
    end
  end

  local images = cfg.context.images
  if type(images) ~= "table" then
    fail("context.images must be a table")
  end
  if type(images.enabled) ~= "boolean" then
    fail("context.images.enabled must be a boolean")
  end
  check_enum(images.path_mode, { "link", "inline" }, "context.images.path_mode")
  check_number(images.max_bytes, 1024, 64 * 1024 * 1024, "context.images.max_bytes")
  check_number(images.max_per_message, 1, 64, "context.images.max_per_message")
  if images.max_per_message % 1 ~= 0 then
    fail("context.images.max_per_message must be an integer")
  end
  check_number(images.ttl_hours, 0, 24 * 365, "context.images.ttl_hours")
  check_number(images.max_cache_bytes, 0, 1024 * 1024 * 1024, "context.images.max_cache_bytes")
  if images.clipboard ~= "auto" and images.clipboard ~= false then
    if type(images.clipboard) ~= "table" or not vim.islist(images.clipboard) or #images.clipboard == 0 then
      fail('context.images.clipboard must be "auto", false or a non-empty argv list')
    end
    for _, arg in ipairs(images.clipboard) do
      if type(arg) ~= "string" or arg == "" or arg:find("\0", 1, true) then
        fail("context.images.clipboard arguments must be non-empty strings without NUL")
      end
    end
  end
  -- base64 inflates by 4/3, and the JSON envelope adds a little more. A limit
  -- that cannot fit the transport would only fail after the user pressed send.
  local encoded = math.ceil(images.max_bytes * 4 / 3) + 64 * 1024
  if encoded > cfg.transport.max_line_bytes then
    fail(
      "context.images.max_bytes (%d) encodes to %d bytes, which exceeds transport.max_line_bytes (%d)",
      images.max_bytes,
      encoded,
      cfg.transport.max_line_bytes
    )
  end

  check_number(cfg.ui.toolbar.animation_interval, 10, 60000, "ui.toolbar.animation_interval")

  -- Managed installs. Validation stays local: nothing here may become a shell
  -- string, so a command may not carry its own arguments.
  local manager = cfg.manager
  if type(manager) ~= "table" then
    fail("manager must be a table, got %s", type(manager))
  end
  if manager.root ~= nil and manager.root ~= "" then
    if type(manager.root) ~= "string" then
      fail("manager.root must be a string or nil")
    end
  end
  for _, key in ipairs({ "node", "npm" }) do
    local value = manager[key]
    if type(value) ~= "string" or value == "" then
      fail("manager.%s must be a non-empty string", key)
    end
    if value:find("%s") and not vim.startswith(value, "/") then
      fail("manager.%s must be a single executable, not a command line", key)
    end
  end
  check_number(manager.install_timeout, 1000, 3600000, "manager.install_timeout")
  check_number(manager.max_log_bytes, 1024, 64 * 1024 * 1024, "manager.max_log_bytes")
  if manager.confirm ~= nil and type(manager.confirm) ~= "boolean" then
    fail("manager.confirm must be a boolean")
  end
  if manager.ensure_installed ~= nil then
    if type(manager.ensure_installed) ~= "table" then
      fail("manager.ensure_installed must be a list of agent ids")
    end
    for _, id in ipairs(manager.ensure_installed) do
      if type(id) ~= "string" or id == "" then
        fail("manager.ensure_installed must be a list of agent ids")
      end
    end
  end

  -- Per-agent install source and optional default mode.
  for name, agent in pairs(cfg.agents) do
    if type(agent) == "table" and agent.source ~= nil then
      local allowed = { auto = true, managed = true, external = true }
      if not allowed[agent.source] then
        fail("agents.%s.source must be auto, managed or external, got %s", name, vim.inspect(agent.source))
      end
    end
    if type(agent) == "table" and agent.default_mode ~= nil and agent.default_mode ~= false then
      if type(agent.default_mode) ~= "string" or agent.default_mode == "" then
        fail("agents.%s.default_mode must be a non-empty string or false", name)
      end
    end
  end

  if type(cfg.mcp_servers) ~= "table" or (next(cfg.mcp_servers) ~= nil and not vim.islist(cfg.mcp_servers)) then
    fail("mcp_servers must be a list")
  end
  for index, server in ipairs(cfg.mcp_servers) do
    local where = "mcp_servers[" .. index .. "]"
    if type(server) ~= "table" then
      fail("%s must be a table", where)
    end
    local kind = server.type
    if kind == nil or kind == "stdio" then
      if type(server.command) ~= "string" or server.command == "" then
        fail("%s.command must be a non-empty string", where)
      end
      if server.args ~= nil and not vim.islist(server.args) then
        fail("%s.args must be a list", where)
      end
    elseif kind == "http" or kind == "sse" then
      if type(server.url) ~= "string" or not server.url:match("^%a[%w+.-]*://") then
        fail("%s.url must be an absolute URL", where)
      end
    else
      fail('%s.type must be "stdio", "http" or "sse"', where)
    end
  end

  local teams = cfg.teams
  if type(teams) ~= "table" then
    fail("teams must be a table")
  end
  if teams.definitions ~= nil then
    fail(
      "teams.definitions was removed; write named workflows instead: "
        .. 'teams.workflows = { dev = { summary = "...", team = { { name = "w1", template = "..." } } } }'
    )
  end
  if teams.workflow ~= nil then
    fail(
      "teams.workflow was removed; replace the built-in default flow with "
        .. 'teams.workflows = { default = { summary = "...", text = "..." } }'
    )
  end
  if type(teams.enabled) ~= "boolean" then
    fail("teams.enabled must be a boolean")
  end
  if type(teams.session_default) ~= "boolean" then
    fail("teams.session_default must be a boolean")
  end
  if teams.spawn_from_chat ~= nil then
    fail(
      "teams.spawn_from_chat was removed; teams.enabled is the global switch and teams.session_default controls new sessions"
    )
  end
  if type(teams.auto_start) ~= "boolean" then
    fail("teams.auto_start must be a boolean")
  end
  if
    type(teams.max_workers) ~= "number"
    or teams.max_workers % 1 ~= 0
    or teams.max_workers < 1
    or teams.max_workers > 8
  then
    fail("teams.max_workers must be an integer between 1 and 8")
  end
  if type(teams.templates) ~= "table" then
    fail("teams.templates must be a table")
  end
  -- With no `teams.templates`, `app/team.lua` derives one template from the
  -- current leader's own launch. A workflow may name it so a zero-config
  -- editor can still ask for workers; its command never comes from config.
  local function builtin_template_name(name, teams_table)
    return type(name) == "string"
      and name == M.BUILTIN_TEMPLATE
      and next(teams_table.templates or {}) == nil
      and type(cfg.agents[cfg.agent]) == "table"
  end
  for name, template in pairs(teams.templates) do
    if type(name) ~= "string" or not name:match("^[a-z0-9][a-z0-9_%-]*$") or #name > 32 then
      fail("teams.templates keys must match [a-z0-9][a-z0-9_-]{0,31}, got %s", vim.inspect(name))
    end
    local where = "teams.templates." .. name
    if type(template) ~= "table" then
      fail("%s must be a table", where)
    end
    if type(template.agent) ~= "string" or template.agent == "" then
      fail("%s.agent must be a non-empty string", where)
    end
    if template.agent == "inherit" then
      if name ~= M.BUILTIN_TEMPLATE or next(teams.templates, next(teams.templates)) ~= nil then
        fail('%s.agent = "inherit" is only supported for the sole template "worker"', where)
      end
    elseif type(cfg.agents[template.agent]) ~= "table" then
      fail("%s.agent %q is not a configured agent", where, template.agent)
    end
    if template.model ~= nil and type(template.model) ~= "string" then
      fail("%s.model must be a string or nil", where)
    end
    if template.role ~= nil and type(template.role) ~= "string" then
      fail("%s.role must be a string or nil", where)
    end
    if type(template.role) == "string" and #template.role > 16 * 1024 then
      fail("%s.role is longer than 16 KiB", where)
    end
    if template.models ~= nil then
      if type(template.models) ~= "table" or not vim.islist(template.models) then
        fail("%s.models must be a list", where)
      end
      local models, seen = {}, {}
      for _, model in ipairs(template.models) do
        if type(model) ~= "string" or model == "" then
          fail("%s.models entries must be non-empty strings", where)
        end
        if not seen[model] then
          seen[model] = true
          models[#models + 1] = model
        end
      end
      template.models = models
    end
    if template.worktree ~= nil and type(template.worktree) ~= "boolean" then
      fail("%s.worktree must be a boolean or nil", where)
    end
  end
  local confirm = teams.spawn_confirm
  if type(confirm) ~= "table" then
    fail("teams.spawn_confirm must be a table")
  end
  if type(confirm.auto) ~= "table" or not vim.islist(confirm.auto) then
    fail("teams.spawn_confirm.auto must be a list")
  end
  local auto, seen = {}, {}
  for _, name in ipairs(confirm.auto) do
    if type(name) ~= "string" or (teams.templates[name] == nil and not builtin_template_name(name, teams)) then
      fail("teams.spawn_confirm.auto includes unknown template %s", vim.inspect(name))
    end
    if not seen[name] then
      seen[name] = true
      auto[#auto + 1] = name
    end
  end
  teams.spawn_confirm.auto = auto

  -- Named workflows (19.1). Every value is sent to the service as-is, so the
  -- checks here are the same ones the service applies; a mistake is reported
  -- at setup instead of when the leader is already running.
  local workflows = teams.workflows
  if type(workflows) ~= "table" then
    fail("teams.workflows must be a table")
  end
  local name_pattern = "^[a-z0-9][a-z0-9_%-]*$"
  local function check_name(value, where)
    if type(value) ~= "string" or not value:match(name_pattern) or #value > 32 then
      fail("%s must match [a-z0-9][a-z0-9_-]{0,31}", where)
    end
  end
  local function check_text(value, limit, where, what)
    if type(value) ~= "string" then
      fail("%s must be a string", where)
    end
    if #value > limit then
      fail("%s is longer than %s", where, what)
    end
  end
  for name, workflow in pairs(workflows) do
    check_name(name, "teams.workflows keys")
    local where = "teams.workflows." .. name
    if type(workflow) ~= "table" then
      fail("%s must be a table", where)
    end
    for key in pairs(workflow) do
      if key ~= "summary" and key ~= "text" and key ~= "leader" and key ~= "team" and key ~= "columns" then
        fail("%s has unknown field %s", where, vim.inspect(key))
      end
    end
    if workflow.summary ~= nil then
      if
        type(workflow.summary) ~= "string"
        or workflow.summary == ""
        or vim.fn.strchars(workflow.summary) > 120
        or workflow.summary:find("\n", 1, true)
        or workflow.summary:find("\r", 1, true)
      then
        fail("%s.summary must be one line of 1..120 characters", where)
      end
    elseif workflow.text == nil then
      -- The service requires a summary; derive one from the text so the
      -- draft's `default = { text = "..." }` replacement keeps working.
      fail("%s.summary is required when text is absent", where)
    end
    if workflow.text ~= nil then
      check_text(workflow.text, 4 * 1024, where .. ".text", "4 KiB")
    end
    if workflow.leader ~= nil then
      local leader = workflow.leader
      if type(leader) ~= "table" then
        fail("%s.leader must be a table", where)
      end
      for key in pairs(leader) do
        if key ~= "agent" and key ~= "model" and key ~= "role" then
          fail("%s.leader has unknown field %s", where, vim.inspect(key))
        end
      end
      for _, key in ipairs({ "agent", "model", "role" }) do
        if leader[key] ~= nil and type(leader[key]) ~= "string" then
          fail("%s.leader.%s must be a string", where, key)
        end
      end
      if leader.agent ~= nil then
        if type(leader.agent) ~= "string" or cfg.agents[leader.agent] == nil then
          fail("%s.leader.agent must be a configured agent", where)
        end
      end
      if leader.role ~= nil then
        -- 19.1: the leader's role is up to 4 KiB (a member's is 16 KiB).
        check_text(leader.role, 4 * 1024, where .. ".leader.role", "4 KiB")
      end
    end
    if workflow.team ~= nil then
      local members = workflow.team
      if type(members) ~= "table" or not vim.islist(members) then
        fail("%s.team must be a list", where)
      end
      if #members > 8 then
        fail("%s.team has more than 8 entries", where)
      end
      if #members > teams.max_workers then
        fail("%s.team has %d members but teams.max_workers is %d", where, #members, teams.max_workers)
      end
      local seen = {}
      for index, member in ipairs(members) do
        local at = string.format("%s.team[%d]", where, index)
        if type(member) ~= "table" then
          fail("%s must be a table", at)
        end
        for key in pairs(member) do
          if key ~= "name" and key ~= "template" and key ~= "model" and key ~= "role" and key ~= "task" then
            fail("%s has unknown field %s", at, vim.inspect(key))
          end
        end
        if type(member.name) ~= "string" or not member.name:match(name_pattern) or #member.name > 32 then
          fail("%s.name must match [a-z0-9][a-z0-9_-]{0,31}", at)
        end
        if member.name == "leader" or member.name == "human" then
          fail("%s.name %q must not be leader or human", at, member.name)
        end
        if seen[member.name] then
          fail("%s.name %q is already used", at, member.name)
        end
        seen[member.name] = true
        if
          type(member.template) ~= "string"
          or (teams.templates[member.template] == nil and not builtin_template_name(member.template, teams))
        then
          fail("%s.template must name a configured template", at)
        end
        if member.model ~= nil and type(member.model) ~= "string" then
          fail("%s.model must be a string or nil", at)
        end
        local allowed = member.template and teams.templates[member.template] or nil
        if
          type(member.model) == "string"
          and type(allowed) == "table"
          and type(allowed.models) == "table"
          and #allowed.models > 0
          and not vim.tbl_contains(allowed.models, member.model)
        then
          fail("%s.model %q is not allowed by template %s", at, member.model, member.template)
        end
        if member.role ~= nil then
          check_text(member.role, 16 * 1024, at .. ".role", "16 KiB")
        end
        if member.task ~= nil then
          check_text(member.task, 64 * 1024, at .. ".task", "64 KiB")
        end
      end
    end
    if workflow.columns ~= nil then
      local columns = workflow.columns
      if type(columns) ~= "table" or not vim.islist(columns) then
        fail("%s.columns must be a list", where)
      end
      if #columns == 0 or #columns > 16 then
        fail("%s.columns must have 1..16 entries", where)
      end
      local seen = {}
      for index, title in ipairs(columns) do
        if type(title) ~= "string" or title == "" or vim.fn.strchars(title) > 40 then
          fail("%s.columns[%d] must be 1..40 characters", where, index)
        end
        if seen[title] then
          fail("%s.columns[%d] %q is already used", where, index, title)
        end
        seen[title] = true
      end
    end
  end
  if teams.default ~= nil then
    if type(teams.default) ~= "string" or (teams.default ~= "default" and workflows[teams.default] == nil) then
      fail('teams.default must name a configured workflow or the built-in "default"')
    end
  end

  local dashboard = teams.dashboard
  if type(dashboard) ~= "table" then
    fail("teams.dashboard must be a table")
  end
  if type(dashboard.wide) ~= "number" or dashboard.wide % 1 ~= 0 or dashboard.wide < 40 or dashboard.wide > 10000 then
    fail("teams.dashboard.wide must be an integer between 40 and 10000")
  end
  if dashboard.keys ~= nil then
    if type(dashboard.keys) ~= "table" then
      fail("teams.dashboard.keys must be a table")
    end
    local interrupt = dashboard.keys.interrupt
    if interrupt == nil or (type(interrupt) ~= "string" and type(interrupt) ~= "table" and interrupt ~= false) then
      fail("teams.dashboard.keys.interrupt must be a key, a list or false")
    end
    if type(interrupt) == "string" and interrupt == "" then
      fail("teams.dashboard.keys.interrupt must not be empty")
    end
    local ok, keymaps = pcall(require, "ade.ui.keymaps")
    if ok then
      local send = keymaps.expand(cfg.keymaps.input.send, { "n", "i" })
      local armed = keymaps.expand(interrupt, { "n", "i" })
      for _, left in ipairs(send) do
        for _, right in ipairs(armed) do
          if left.lhs == right.lhs and left.mode == right.mode then
            fail("teams.dashboard.keys.interrupt clashes with keymaps.input.send: " .. left.lhs)
          end
        end
      end
    end
  end
  if
    dashboard.members_width ~= nil
    and (
      type(dashboard.members_width) ~= "number"
      or dashboard.members_width % 1 ~= 0
      or dashboard.members_width < 16
      or dashboard.members_width > 120
    )
  then
    fail("teams.dashboard.members_width must be an integer between 16 and 120")
  end

  local team_layout = teams.layout
  if type(team_layout) ~= "table" then
    fail("teams.layout must be a table")
  end
  check_enum(team_layout.backend, { "inherit", "native", "external" }, "teams.layout.backend")
  check_number(team_layout.float_below, 40, 10000, "teams.layout.float_below")
  if team_layout.float_below % 1 ~= 0 then
    fail("teams.layout.float_below must be an integer")
  end
  if type(team_layout.stack) ~= "boolean" then
    fail("teams.layout.stack must be a boolean, got %s", type(team_layout.stack))
  end
  if type(team_layout.panes) ~= "table" then
    fail("teams.layout.panes must be a table")
  end
  for _, name in ipairs({ "tree", "members", "board", "files" }) do
    local pane = team_layout.panes[name]
    local at = "teams.layout.panes." .. name
    if type(pane) ~= "table" then
      fail("%s must be a table", at)
    end
    check_enum(pane.position, { "left", "right", "top", "bottom", "float" }, at .. ".position")
    if pane.size ~= nil then
      check_number(pane.size, 0.05, 1000, at .. ".size")
    end
  end

  local limits = teams.limits
  if type(limits) ~= "table" then
    fail("teams.limits must be a table")
  end
  for _, key in ipairs({ "max_turns_per_task", "max_turns_total" }) do
    local value = limits[key]
    if type(value) ~= "number" or value % 1 ~= 0 or value < 1 then
      fail("teams.limits.%s must be a positive integer", key)
    end
  end
  if limits.max_turns_per_task > limits.max_turns_total then
    fail("teams.limits.max_turns_per_task must not exceed max_turns_total")
  end

  if type(cfg.permissions.auto_allow) ~= "table" or not vim.islist(cfg.permissions.auto_allow) then
    fail("permissions.auto_allow must be a list")
  end
  if type(cfg.permissions.show_details) ~= "boolean" then
    fail("permissions.show_details must be a boolean")
  end
  if type(cfg.notices) ~= "boolean" then
    fail("notices must be a boolean, got %s", type(cfg.notices))
  end
  local caps = cfg.capabilities
  if type(caps) ~= "table" then
    fail("capabilities must be a table, got %s", type(caps))
  end
  if type(caps.elicitation) ~= "table" then
    fail("capabilities.elicitation must be a table, got %s", type(caps.elicitation))
  end
  for _, key in ipairs({ "form", "url" }) do
    if type(caps.elicitation[key]) ~= "boolean" then
      fail("capabilities.elicitation.%s must be a boolean, got %s", key, type(caps.elicitation[key]))
    end
  end
  for _, key in ipairs({ "auth_terminal", "terminal_output_meta", "boolean_config_options", "fs", "terminal" }) do
    if type(caps[key]) ~= "boolean" then
      fail("capabilities.%s must be a boolean, got %s", key, type(caps[key]))
    end
  end
  if cfg.cwd ~= nil and cfg.cwd ~= vim.NIL and type(cfg.cwd) ~= "string" then
    fail("cwd must be a string, got %s", type(cfg.cwd))
  end

  local agent = cfg.agents[cfg.agent]
  if not agent or type(agent.command) ~= "string" or agent.command == "" then
    fail("agents.%s.command must be a non-empty string", cfg.agent)
  end
  agent.args = agent.args or {}
  if not vim.islist(agent.args) then
    fail("agents.%s.args must be a list", cfg.agent)
  end
  if agent.profile ~= nil and type(agent.profile) ~= "string" then
    fail("agents.%s.profile must be a string", cfg.agent)
  end
  if agent.env ~= nil then
    if type(agent.env) ~= "table" then
      fail("agents.%s.env must be a table", cfg.agent)
    end
    for k, v in pairs(agent.env) do
      if type(k) ~= "string" or type(v) ~= "string" then
        fail("agents.%s.env must map strings to strings", cfg.agent)
      end
    end
  end

  return cfg
end

---Validate one keymaps entry.
---
---A value is a key, a list of keys, or a per-mode map of keys; `false` disables
---the binding. Anything else is a configuration mistake worth reporting: an
---unmapped action silently doing nothing is much harder to debug than an error
---at setup time.
---@param value any
---@param path string
local function check_keymap_value(value, path)
  if value == false or value == nil then
    return
  end
  local function key(lhs, where)
    if type(lhs) ~= "string" then
      fail("%s%s must be a string, got %s", path, where, type(lhs))
    end
    if lhs ~= "" and not pcall(vim.keycode, lhs) then
      fail("%s%s is not a valid key notation: %s", path, where, lhs)
    end
  end
  if type(value) == "string" then
    key(value, "")
    return
  end
  if type(value) ~= "table" then
    fail("%s must be a string, a list of strings, a mode map or false, got %s", path, type(value))
  end
  if vim.islist(value) then
    for i, lhs in ipairs(value) do
      key(lhs, "[" .. i .. "]")
    end
    return
  end
  for mode, keys in pairs(value) do
    if not vim.tbl_contains({ "n", "i", "v", "x", "t", "c" }, mode) then
      fail("%s has an unknown mode %q", path, mode)
    end
    if keys == false then
      -- Match keymaps.expand: false disables just this mode.
    elseif type(keys) == "string" then
      key(keys, "." .. mode)
    elseif type(keys) == "table" and vim.islist(keys) then
      for i, lhs in ipairs(keys) do
        key(lhs, "." .. mode .. "[" .. i .. "]")
      end
    else
      fail("%s.%s must be a string, a list of strings or false", path, mode)
    end
  end
end

---Validate every entry of a resolved `keymaps` table.
---
---Expects a merged configuration, so every action's value in a view table is
---already the resolved one.
---@param cfg table
function M.normalize_keymaps(cfg)
  local keymaps = cfg.keymaps
  if type(keymaps) ~= "table" then
    fail("keymaps must be a table")
  end

  -- Lazy require: `ade.config` is loaded very early, and the action table lives
  -- with the code that installs the mappings.
  local ok, layout = pcall(require, "ade.ui.keymaps")
  if not ok then
    fail("unable to load ade.ui.keymaps: %s", tostring(layout))
  end

  local views = {}
  local view_list = {}
  for view in pairs(layout.actions) do
    views[view] = true
    view_list[#view_list + 1] = view
  end
  table.sort(view_list)

  -- Actions are grouped by view, so a bare `keymaps.send` is a mistake: it has
  -- to say which view it belongs to. Naming the owning view turns "unknown
  -- entry" into an actionable message.
  for name in pairs(keymaps) do
    if not views[name] then
      local owners = {}
      for view, actions in pairs(layout.actions) do
        for _, spec in ipairs(actions) do
          if spec.action == name then
            owners[#owners + 1] = view
          end
        end
      end
      if #owners > 0 then
        fail(
          "keymaps.%s must be nested under a view: %s",
          name,
          table.concat(
            vim.tbl_map(function(view)
              return "keymaps." .. view .. "." .. name
            end, owners),
            " / "
          )
        )
      end
      fail("unknown keymaps entry %q; expected one of: %s", name, table.concat(view_list, ", "))
    end
  end

  for view in pairs(views) do
    local entries = keymaps[view]
    if entries == nil then
      keymaps[view] = {}
    elseif type(entries) ~= "table" then
      fail("keymaps.%s must be a table", view)
    else
      local known = {}
      for _, spec in ipairs(layout.view_actions(view)) do
        known[spec.action] = true
      end
      for action, value in pairs(entries) do
        if not known[action] then
          fail("unknown keymaps.%s action %q", view, action)
        end
        check_keymap_value(value, "keymaps." .. view .. "." .. action)
      end
      if view == "input" then
        layout.resolve_history_keys(entries, type(cfg.ui) ~= "table" or cfg.ui.input_history_limit ~= 0)
      end

      -- Two actions on one key in the same mode: the later mapping would win
      -- silently, so say which pair clashes instead.
      for _, claim in pairs(layout.claims(view, entries)) do
        if claim.conflict then
          if claim.lhs == claim.conflict_lhs then
            fail("keymaps.%s: %s and %s both use %s", view, claim.action, claim.conflict, claim.lhs)
          end
          -- Different spellings of one key (`<Tab>` and `<C-i>`): name both so
          -- the user can see why they clash.
          fail(
            "keymaps.%s: %s (%s) and %s (%s) are the same key",
            view,
            claim.action,
            claim.lhs,
            claim.conflict,
            claim.conflict_lhs
          )
        end
      end
    end
  end
end

---Resolve the team pane backend: `teams.layout.backend = "inherit"` follows
---`layout.backend`.
---@param cfg table
---@return "native"|"external"
function M.team_backend(cfg)
  local layout = type(cfg) == "table" and cfg.teams and cfg.teams.layout or nil
  local backend = type(layout) == "table" and layout.backend or "inherit"
  if backend ~= "native" and backend ~= "external" then
    local main = type(cfg) == "table" and cfg.layout or nil
    backend = type(main) == "table" and main.backend or "native"
  end
  return backend == "external" and "external" or "native"
end

---Resolve the panel width in columns for a total `total` width.
---@param cfg table
---@param total integer
---@return integer
function M.panel_width(cfg, total)
  local w = cfg.layout.width
  local cols = (w <= 1) and math.floor(total * w + 0.5) or math.floor(w)
  cols = math.max(cols, cfg.layout.min_width)
  cols = math.min(cols, cfg.layout.max_width)
  -- Never take more than 60% of the screen.
  cols = math.min(cols, math.max(1, math.floor(total * 0.6)))
  return cols
end

return M
