# Cross-Agent Shared Threads, Unified Model Switcher & Running Agents

Status: **Approved design**, 2026-12-22.
Target protocol: `service/PROTOCOL.md` sections 22 & 23 (`api_version = 10`, service `0.11.0`).

This document is the single source of truth shared between the Rust service (`service/`) and Neovim Lua front end (`lua/`, `plugin/`, `tests/`).

---

## 1. Goals & Decisions

1. **Default shared threads (Option A)**: Every new conversation starts as a logical `Thread` (in local draft state until Turn 1 is sent). Single-agent chats look identical to today; switching to another agent mid-conversation hands off context seamlessly without tearing down the chat transcript.
2. **Orca-style unified Agent + Model + Thinking switcher**: One floating picker (`:Ade model`, `<M-m>`, toolbar click, `:Ade new!`) with:
   - Top cross-agent fuzzy search bar + `↻` refresh button (`<C-r>`).
   - Left vertical Agent icon rail (`<C-h>/<C-l>` / `<Tab>/<S-Tab>` / click).
   - Right model list (with per-agent `Recent` section + active `✓` marker + loading `⟳` / unavailable states).
   - Bottom Thinking / Reasoning effort bar (`[`/`]` / `<M-h>/<M-l>` / click), dynamically synced to the highlighted `(agent, model)`.
3. **Command reorganization**:
   - Remove `:Ade agent` (in-chat switching moves to `:Ade model` / `<M-m>` / toolbar click).
   - Repurpose `:Ade agents` to the **Running Agents live dashboard** (`agent.list`, showing status, agent icon, cwd, pid, turns/pending, bound threads, uptime; actions `<CR>` focus/attach, `n` new chat, `x` stop, `X` force kill, `r` refresh, `I` switch to package installer).
   - Keep managed package installer accessible via `:Ade agents install`, `:Ade install`, `:Ade update`, `:Ade uninstall`, and pressing `I` inside `:Ade agents`.
   - New conversation flow:
     - `:Ade new` / `<C-n>` / chat winbar `+`: instant Draft Thread in current `cwd` with current/last `(agent, model, thinking)`; never interrupts a running turn on the previous thread (previous thread finishes in the background in `nvim_ade_server`).
     - `:Ade new <agent>`: instant Draft Thread targeting `<agent>`.
     - `:Ade new!`: opens the unified model switcher first, then starts a Draft Thread with the selected `(agent, model, thinking)`.
     - Pressing `n` in `:Ade sessions all` or `:Ade agents` also starts a new conversation.
4. **Persistent storage directory (`state_dir`)**:
   - Separate persistent state from ephemeral `$XDG_RUNTIME_DIR/ade`:
     1. `NVIM_ADE_SERVER_STATE_DIR` (explicit override)
     2. `NVIM_ADE_SERVER_DIR` (when explicitly set, e.g. tests, so test isolation stays intact)
     3. Unix: `$XDG_STATE_HOME/ade` → `$HOME/.local/state/ade`; Windows: `%LOCALAPPDATA%\ade`.
   - Directory mode `0700` (when default), files mode `0600`, reject symlinks.
   - `<state_dir>/threads.sqlite3`: persistent SQLite database (WAL, `user_version = 1`), independent of `--event-log off` and never cleared by `clear_events_for_restart()`.
   - `<state_dir>/threads/<thread_id>/transcript.md`: read-only full transcript spillover file written atomically when deterministic handoff exceeds budget.
5. **Deterministic structured handoff + file spillover**:
   - Pure deterministic compilation of missing turns `(last_synced_turn + 1)..=(turn_no - 1)` with default budget `24 KiB` (clamped `[4096, 131072]`).
   - Structured pruning: keep user text + attachment metadata, assistant final text, write/exec tool summaries (name, title, paths, status, exit code, ≤512B key/error output), latest plan; omit `thought` by default and drop bulky read/search file bodies (keep paths/queries only).
   - Over-budget spillover: keep recent turns full, condense older turns to skeleton, write `<state_dir>/threads/<thread_id>/transcript.md` atomically (`0600`), mention its path in `<shared_conversation_handoff>`, and append an ACP `resource_link` when `supports_resource_link == true`.
6. **A → B → A native session recovery chain**:
   1. Reuse live session in running instance → preserve `last_synced_turn`.
   2. `sessionCapabilities.resume` → `session/resume` → preserve `last_synced_turn`.
   3. `loadSession` → `session/load` with front-end `silent_recovery = true` (consume `configOptions`/`modes` response, drop replayed `session/update` frames so UI does not duplicate blocks; relay does not mirror into `thread_events` because no `prepare_turn` slot is active) → preserve `last_synced_turn`.
   4. Fallback → `session/new` + `thread.bind_session { reset_sync: true }` → full handoff from Turn 1.

---

## 2. Service Protocol Additions (`api_version = 10`, service `0.11.0`)

### 2.1 `hello.features` and `agent.list`
- `hello.features` adds `"threads"` and `"models"` (present regardless of `--event-log`).
- `agent.list` (§3.5) each instance object adds:
  - `"threads": string[]` — active `thread_id`s currently bound to sessions on this instance.
  - `"team": string | null` — team id if this instance is a team worker, else `null`.

### 2.2 Error Codes (§4)
- **Threads (§22)**:
  - `-32080`: unknown `thread_id`
  - `-32081`: invalid thread params or state (e.g. `cwd` mismatch)
  - `-32082`: turn currently running (`running_turn != null`)
  - `-32083`: `(instance, acp_session_id)` already bound to another active thread
  - `-32084`: prepared turn slot missing or expired
  - `-32085`: session leads an active team (agent switching blocked while leading a team)
  - `-32086`: persistent store or spillover file I/O error
- **Models (§23)**:
  - `-32090`: probe `session/new` failed without controls
  - `-32091`: model catalog refresh timed out
  - `-32092`: agent process exited during model refresh
  - `-32093`: agent reported no models or controls

### 2.3 Section 22: Shared Threads (`feature: "threads"`)

#### Data Shapes
```jsonc
thread = {
  "thread_id":       "th_...",
  "cwd":             "/abs/path",
  "title":           "string?",
  "active_agent":    "claude",
  "active_model":    "string?",
  "active_thinking": "string?",
  "active_mode":     "string?",
  "turn_seq":        0,
  "running_turn":    null | integer,
  "agents_used":     ["claude", "codex"],
  "created_at":      integer, // unix ms
  "updated_at":      integer  // unix ms
}

binding = {
  "agent":            "codex",
  "acp_session_id":   "ses_..." | null,
  "last_synced_turn": 0,
  "last_model":       "string?" | null,
  "last_thinking":    "string?" | null,
  "last_mode":        "string?" | null,
  "updated_at":       integer
}

handoff_meta = {
  "from_turn":  integer,
  "to_turn":    integer,
  "bytes":      integer,
  "truncated":  boolean,
  "spill_path": "string" | null
}
```

#### RPC Methods
1. `thread.create { cwd, agent, model?, thinking?, mode?, title? }` → `{ thread, bindings }`
2. `thread.list { cwd?, limit?, cursor? }` → `{ threads: thread[], next_cursor?: string }` (ordered `updated_at DESC`, default `limit = 200`, max `1000`)
3. `thread.open { thread_id, after_seq? }` → `{ thread, bindings, events: [{ seq, turn_no, agent, model?, kind, message }], last_seq, truncated_before_turn? }`
   - Subscribes calling connection to `thread.updated` and `thread.event` for `thread_id`.
   - 32 MiB cap on returned events (trims whole earliest turns and sets `truncated_before_turn`).
   - Synthetic notifications inside `events`:
     - `_ade/thread_turn_start`: `{ sessionId?, thread_id, turn_no, agent, model?, thinking?, handoff?: handoff_meta }`
     - Synthetic `user_message_chunk` (clean `user_blocks`, never handoff preamble)
     - Agent `session/update` notifications verbatim (excluding echoed `user_message_chunk`)
     - `_ade/thread_turn_end`: `{ sessionId?, thread_id, turn_no, status: "completed"|"cancelled"|"error", error?: string }`
4. `thread.close { thread_id }` → `{}` (unsubscribes connection; does not delete data or stop agents)
5. `thread.select_target { thread_id, agent, model?, thinking?, mode? }` → `{ thread, binding, pending_handoff: { from_turn, to_turn, turn_count } | null }`
   - Rejects with `-32082` if `running_turn != null`; `-32085` if active session leads a team.
   - Updates metadata only (no switch event written until a turn actually starts).
6. `thread.bind_session { thread_id, agent, instance, acp_session_id, reset_sync? }` → `{ binding }`
   - Changing `acp_session_id` (unless `reset_sync == false` on identical id) resets `last_synced_turn = 0`; `reset_sync: true` always sets `last_synced_turn = 0`.
7. `thread.prepare_turn { thread_id, agent, instance, acp_session_id, model?, thinking?, user_blocks, supports_resource_link?, handoff_budget_bytes? }` → `{ turn_no, prompt_blocks, handoff: handoff_meta | null }`
   - Registers a prepared slot `(instance, acp_session_id) -> (thread_id, turn_no, conn_id)` (15 s expiry if no `session/prompt` arrives or connection drops).
   - When the connection sends `session/prompt` for `acp_session_id`, relay transitions slot to `active`, records `_ade/thread_turn_start` + clean `user_blocks`, mirrors non-`user_message_chunk` `session/update` frames into `thread_events`, and broadcasts `thread.event` to other subscribers of `thread_id`.
   - On `session/prompt` success response: writes `_ade/thread_turn_end`, computes/persists `summary_json`, sets `last_synced_turn = turn_no`, `turn_seq = turn_no`, `running_turn = null`, updates `agents_used`, emits `thread.updated`.
   - On immediate JSON-RPC error response (e.g. `-32000` auth required) with zero agent events recorded: **rolls back** the empty turn (`turn_seq` unchanged, `running_turn = null`, `last_synced_turn` unchanged) so login retry re-runs `prepare_turn` cleanly.
   - On mid-turn error/exit after agent events occurred: finalizes turn as `status = "error"` with partial `summary_json` and `running_turn = null`.
8. `thread.abort_prepared { thread_id, turn_no }` → `{}` (idempotent cleanup if local error happens before `session/prompt`).
9. `thread.promote { cwd, agent, acp_session_id, instance?, title?, model?, seed_turns? }` → `{ thread, bindings }`
   - Converts an existing single-agent native session into a persistent `Thread` with `bindings[agent].last_synced_turn = turn_seq`.
10. `thread.rename { thread_id, title }` → `{ thread }`
11. `thread.delete { thread_id, force? }` → `{}` (rejects `-32082` if running unless `force: true`; cascades SQLite rows and removes `<state_dir>/threads/<thread_id>/`).

#### Server Notifications
- `thread.updated { thread }`
- `thread.event { thread_id, seq, turn_no, agent, model?, kind, message }` (sent to subscribed connections other than the originating turn's connection)

### 2.4 Section 23: Agent Model & Control Catalog (`feature: "models"`)

#### Data Shape
```jsonc
agent_controls_entry = {
  "agent":          "antigravity",
  "config_options": [ ... ],
  "modes":          { ... } | null,
  "model_variants": { "<model_id>": { "config_options": [ ... ] } },
  "updated_at":     integer,
  "source":         "live" | "probe",
  "error":          { "code": integer, "message": string } | null
}
```

#### RPC Methods & Notifications
1. `models.cached {}` → `{ agents: { "<agent>": agent_controls_entry } }` (instant read from `threads.sqlite3`)
2. `models.refresh { agents: [{ agent, command, args, cwd, env?, launch? }], force_probe?, timeout_ms? }` → `{ agents: { "<agent>": { ok: true } | { ok: false, error: { code, message } } } }`
   - Reuses live session state when available and `!force_probe`.
   - Otherwise probes via running initialized instance or unlisted temporary instance: `session/new { cwd, mcpServers: [] }` → capture `configOptions`/`modes` → clean up via `session/delete` (if `sessionCapabilities.delete`) else `session/close` (if `sessionCapabilities.close`) → stop temporary instance.
   - Concurrent refreshes for the same `agent` join one execution; counts as busy for idle exit.
   - Emits per-agent notification to requester: `models.updated { agent, entry }` or `models.updated { agent, error }`.
3. **Passive capture**: Relay automatically updates `model_catalog` (and `model_variants[model_id]` on model config change) from live `session/new`, `session/load`, `session/set_config_option`, and `config_option_update`.

---

## 3. SQLite Schema (`<state_dir>/threads.sqlite3`, `user_version = 1`)

```sql
CREATE TABLE threads (
  thread_id       TEXT PRIMARY KEY,
  cwd             TEXT NOT NULL,
  title           TEXT,
  active_agent    TEXT NOT NULL,
  active_model    TEXT,
  active_thinking TEXT,
  active_mode     TEXT,
  turn_seq        INTEGER NOT NULL DEFAULT 0,
  agents_used     TEXT NOT NULL DEFAULT '[]',
  created_ms      INTEGER NOT NULL,
  updated_ms      INTEGER NOT NULL
);
CREATE INDEX idx_threads_cwd_updated ON threads(cwd, updated_ms DESC);
CREATE INDEX idx_threads_updated     ON threads(updated_ms DESC);

CREATE TABLE thread_bindings (
  thread_id        TEXT NOT NULL REFERENCES threads(thread_id) ON DELETE CASCADE,
  agent            TEXT NOT NULL,
  acp_session_id   TEXT,
  last_synced_turn INTEGER NOT NULL DEFAULT 0,
  last_model       TEXT,
  last_thinking    TEXT,
  last_mode        TEXT,
  updated_ms       INTEGER NOT NULL,
  PRIMARY KEY (thread_id, agent)
);

CREATE TABLE thread_turns (
  thread_id      TEXT NOT NULL REFERENCES threads(thread_id) ON DELETE CASCADE,
  turn_no        INTEGER NOT NULL,
  agent          TEXT NOT NULL,
  model          TEXT,
  thinking       TEXT,
  acp_session_id TEXT,
  status         TEXT NOT NULL,
  user_json      TEXT NOT NULL,
  handoff_json   TEXT,
  summary_json   TEXT,
  started_ms     INTEGER NOT NULL,
  finished_ms    INTEGER,
  PRIMARY KEY (thread_id, turn_no)
);

CREATE TABLE thread_events (
  thread_id  TEXT NOT NULL REFERENCES threads(thread_id) ON DELETE CASCADE,
  seq        INTEGER NOT NULL,
  turn_no    INTEGER NOT NULL,
  agent      TEXT NOT NULL,
  model      TEXT,
  kind       INTEGER NOT NULL,
  message    TEXT NOT NULL,
  ts_ms      INTEGER NOT NULL,
  PRIMARY KEY (thread_id, seq)
);
CREATE INDEX idx_thread_events_turn ON thread_events(thread_id, turn_no, seq);

CREATE TABLE model_catalog (
  agent      TEXT PRIMARY KEY,
  json       TEXT NOT NULL,
  updated_ms INTEGER NOT NULL
);
```

---

## 4. Ownership Split (2 Parallel OpenCode Workers)

- **Worker 1 (`threads-backend`)**: owns `service/**` only (including `service/PROTOCOL.md`, `service/Cargo.toml`, `service/src/**`, `service/tests/**`).
- **Worker 2 (`threads-frontend`)**: owns `lua/**`, `plugin/**`, `tests/**` only.
- Neither worker edits the other's directories. Leader reviews diffs, runs `cargo test`, `nvim --headless -u tests/minimal_init.lua -l tests/run.lua`, and `stylua --check`, merges verified branches, and runs end-to-end Rust+Lua integration verification.
