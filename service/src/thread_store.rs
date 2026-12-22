//! Persistent store for cross-agent shared threads and the agent model
//! catalog (PROTOCOL.md sections 22 and 23).
//!
//! `<state_dir>/threads.sqlite3` is independent of the runtime event log: it
//! survives service restarts and is never cleared with the event log. The
//! schema is fixed by the approved design (`user_version = 1`) and consists of
//! five tables: `threads`, `thread_bindings`, `thread_turns`, `thread_events`
//! and `model_catalog`.
//!
//! Like [`crate::store::Store`], every method blocks on a
//! `Mutex<Connection>` and on file I/O; the hub reaches it through its
//! background model-catalog writer so it never blocks the reactor task.
//! Corrupt
//! databases are quarantined (`<path>.corrupt-<unix-seconds>`) and recreated,
//! never panicked on. Symlinks at the database or spillover paths are
//! refused.

use std::fs::{self, OpenOptions};
use std::io::{ErrorKind, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, MutexGuard};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use anyhow::{bail, Context, Result};
use rusqlite::types::Value as SqlValue;
use rusqlite::{
    params, params_from_iter, Connection, ErrorCode, OptionalExtension, TransactionBehavior,
};
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// Schema version stored in SQLite's `user_version` (design §3).
pub const SCHEMA_VERSION: i64 = 1;

/// How long a writer waits for another process holding the database lock.
const BUSY_TIMEOUT: Duration = Duration::from_secs(5);

/// A shared conversation thread (PROTOCOL.md 22 data shape).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Thread {
    pub thread_id: String,
    pub cwd: String,
    pub title: Option<String>,
    pub active_agent: String,
    pub active_model: Option<String>,
    pub active_thinking: Option<String>,
    pub active_mode: Option<String>,
    pub turn_seq: i64,
    pub running_turn: Option<i64>,
    pub agents_used: Vec<String>,
    pub created_at: i64,
    pub updated_at: i64,
}

/// What [`ThreadStore::create_thread`] needs to insert a new thread.
#[derive(Debug, Clone, PartialEq)]
pub struct NewThread {
    pub thread_id: String,
    pub cwd: String,
    pub title: Option<String>,
    pub active_agent: String,
    pub active_model: Option<String>,
    pub active_thinking: Option<String>,
    pub active_mode: Option<String>,
    pub created_ms: i64,
    pub updated_ms: i64,
}

/// One agent binding of a thread (PROTOCOL.md 22 data shape).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Binding {
    pub agent: String,
    pub acp_session_id: Option<String>,
    pub last_synced_turn: i64,
    pub last_model: Option<String>,
    pub last_thinking: Option<String>,
    pub last_mode: Option<String>,
    pub updated_at: i64,
}

impl Binding {
    /// A fresh binding for `agent`, with nothing synced yet.
    pub fn empty(agent: &str, updated_at: i64) -> Self {
        Self {
            agent: agent.to_string(),
            acp_session_id: None,
            last_synced_turn: 0,
            last_model: None,
            last_thinking: None,
            last_mode: None,
            updated_at,
        }
    }
}

/// A turn about to be inserted by [`ThreadStore::insert_turn`].
#[derive(Debug, Clone, PartialEq)]
pub struct NewTurn {
    pub thread_id: String,
    pub turn_no: i64,
    pub agent: String,
    pub model: Option<String>,
    pub thinking: Option<String>,
    pub acp_session_id: Option<String>,
    pub status: String,
    pub user_json: String,
    pub handoff_json: Option<String>,
    pub started_ms: i64,
}

/// One stored turn, as read by [`ThreadStore::get_turns_range`].
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TurnRecord {
    pub thread_id: String,
    pub turn_no: i64,
    pub agent: String,
    pub model: Option<String>,
    pub thinking: Option<String>,
    pub acp_session_id: Option<String>,
    pub status: String,
    pub user_json: String,
    pub handoff_json: Option<String>,
    pub summary_json: Option<String>,
    pub started_ms: i64,
    pub finished_ms: Option<i64>,
}

/// An event about to be appended to a thread.
#[derive(Debug, Clone, PartialEq)]
pub struct NewThreadEvent {
    pub thread_id: String,
    pub turn_no: i64,
    pub agent: String,
    pub model: Option<String>,
    pub kind: i64,
    pub message: String,
    pub ts_ms: i64,
}

/// One event to insert as part of an atomic `promote_thread` transaction.
#[derive(Debug, Clone, PartialEq)]
pub struct PromotedEvent {
    pub kind: i64,
    pub message: String,
    pub ts_ms: i64,
}

/// One fully built turn to insert as part of an atomic `promote_thread`
/// transaction.
#[derive(Debug, Clone, PartialEq)]
pub struct PromotedTurn {
    pub turn_no: i64,
    pub agent: String,
    pub model: Option<String>,
    pub thinking: Option<String>,
    pub acp_session_id: Option<String>,
    pub status: String,
    pub user_json: String,
    pub handoff_json: Option<String>,
    pub summary_json: String,
    pub started_ms: i64,
    pub finished_ms: i64,
    pub events: Vec<PromotedEvent>,
}

/// One stored thread event (PROTOCOL.md 22 event shape).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ThreadEvent {
    pub seq: i64,
    pub turn_no: i64,
    pub agent: String,
    pub model: Option<String>,
    pub kind: i64,
    pub message: String,
}

/// The events read by [`ThreadStore::read_events`].
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ThreadEvents {
    pub events: Vec<ThreadEvent>,
    /// Highest `seq` currently stored for the thread (0 when none).
    pub last_seq: i64,
    /// Set when whole earliest turns were omitted to respect the byte cap:
    /// the turn number of the first retained turn.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub truncated_before_turn: Option<i64>,
}

/// SQLite-backed shared thread and model catalog store.
pub struct ThreadStore {
    conn: Mutex<Connection>,
    path: Option<PathBuf>,
    threads_root: Option<PathBuf>,
}

impl std::fmt::Debug for ThreadStore {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("ThreadStore")
            .field("path", &self.path)
            .field("threads_root", &self.threads_root)
            .finish_non_exhaustive()
    }
}

const THREAD_COLUMNS: &str = "thread_id, cwd, title, active_agent, active_model, \
     active_thinking, active_mode, turn_seq, \
     (SELECT MAX(t.turn_no) FROM thread_turns t WHERE t.thread_id = threads.thread_id \
        AND t.status NOT IN ('completed', 'cancelled', 'error', 'rolled_back')) AS running_turn, \
     agents_used, created_ms, updated_ms";

impl ThreadStore {
    /// Open (or create) the thread store at `path`.
    ///
    /// Creates the parent directory with 0700 when it is new, the file with
    /// 0600, enables WAL and foreign keys, and creates the schema when needed.
    /// A corrupt or unsupported database is moved aside and recreated.
    pub fn open(path: &Path) -> Result<Self> {
        match fs::symlink_metadata(path) {
            Ok(metadata) if metadata.file_type().is_symlink() => {
                bail!("thread store path {} is a symlink", path.display());
            }
            Ok(metadata) if !metadata.is_file() => {
                bail!("thread store path {} is not a regular file", path.display());
            }
            Ok(_) => {}
            Err(error) if error.kind() == ErrorKind::NotFound => {}
            Err(error) => {
                return Err(error)
                    .with_context(|| format!("reading metadata of {}", path.display()))
            }
        }
        if let Some(parent) = path.parent() {
            if !parent.as_os_str().is_empty() {
                create_private_dir(parent)?;
            }
        }
        reject_sidecar_symlinks(path)?;
        create_private_file(path)?;

        let mut quarantined = false;
        loop {
            match Self::open_validated(path) {
                Ok(store) => return Ok(store),
                Err(failure) if !quarantined && failure.is_corruption() => {
                    quarantine(path, &failure.detail())?;
                    quarantined = true;
                    create_private_file(path)?;
                }
                Err(failure) => return Err(failure.error),
            }
        }
    }

    /// An empty in-memory store, used by unit tests and as a fallback.
    pub fn open_in_memory() -> Result<Self> {
        let conn = Connection::open_in_memory().context("opening in-memory thread store")?;
        configure(&conn).context("configuring in-memory thread store")?;
        create_schema(&conn).context("creating the thread store schema")?;
        conn.pragma_update(None, "user_version", SCHEMA_VERSION)
            .context("recording the thread store schema version")?;
        Ok(Self {
            conn: Mutex::new(conn),
            path: None,
            threads_root: None,
        })
    }

    /// Path of the database file; `None` for an in-memory store.
    pub fn path(&self) -> Option<&Path> {
        self.path.as_deref()
    }

    // -- model catalog (PROTOCOL.md 23) ------------------------------------

    /// Every model catalog row as `(agent, json)`, ordered by agent.
    pub fn get_all_models(&self) -> Result<Vec<(String, String)>> {
        let conn = self.lock()?;
        let mut statement = conn
            .prepare("SELECT agent, json FROM model_catalog ORDER BY agent")
            .context("preparing the model catalog read")?;
        let rows = statement
            .query_map([], |row| Ok((row.get(0)?, row.get(1)?)))
            .context("reading the model catalog")?;
        rows.collect::<std::result::Result<Vec<_>, _>>()
            .context("collecting the model catalog")
    }

    /// One stored agent controls entry as JSON text.
    pub fn get_model_entry(&self, agent: &str) -> Result<Option<String>> {
        self.lock()?
            .prepare_cached("SELECT json FROM model_catalog WHERE agent = ?1")
            .context("preparing the model entry lookup")?
            .query_row(params![agent], |row| row.get(0))
            .optional()
            .context("reading a model catalog entry")
    }

    /// Insert or replace one agent controls entry.
    pub fn upsert_model_entry(&self, agent: &str, json: &str, updated_ms: i64) -> Result<()> {
        self.lock()?
            .prepare_cached(
                "INSERT INTO model_catalog (agent, json, updated_ms) VALUES (?1, ?2, ?3) \
                 ON CONFLICT (agent) DO UPDATE SET json = excluded.json, \
                 updated_ms = excluded.updated_ms",
            )
            .context("preparing the model entry upsert")?
            .execute(params![agent, json, updated_ms])
            .context("writing a model catalog entry")?;
        Ok(())
    }

    // -- threads ------------------------------------------------------------

    /// Insert one thread and return it. The active agent starts `agents_used`.
    pub fn create_thread(&self, thread: &NewThread) -> Result<Thread> {
        validate_thread_id(&thread.thread_id)?;
        let now = thread.updated_ms;
        let agents = serde_json::to_string(&vec![thread.active_agent.clone()])
            .context("encoding the initial agents_used")?;
        let conn = self.lock()?;
        conn.prepare_cached(
            "INSERT INTO threads (thread_id, cwd, title, active_agent, active_model, \
             active_thinking, active_mode, turn_seq, agents_used, created_ms, updated_ms) \
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 0, ?8, ?9, ?10)",
        )
        .context("preparing the thread insert")?
        .execute(params![
            thread.thread_id,
            thread.cwd,
            thread.title,
            thread.active_agent,
            thread.active_model,
            thread.active_thinking,
            thread.active_mode,
            agents,
            thread.created_ms,
            now,
        ])
        .context("inserting a thread")?;
        drop(conn);
        self.get_thread(&thread.thread_id)?
            .context("a just-created thread is missing")
    }

    /// One thread, or `None` when it does not exist. `running_turn` is derived
    /// from the non-terminal turn rows.
    pub fn get_thread(&self, thread_id: &str) -> Result<Option<Thread>> {
        let conn = self.lock()?;
        let sql = format!("SELECT {THREAD_COLUMNS} FROM threads WHERE thread_id = ?1");
        let thread = conn
            .prepare_cached(&sql)
            .context("preparing the thread lookup")?
            .query_row(params![thread_id], row_to_thread)
            .optional()
            .context("reading a thread")?;
        Ok(thread)
    }

    /// Every stored thread, ordered by `updated_at DESC, thread_id DESC`.
    pub fn get_all_threads(&self) -> Result<Vec<Thread>> {
        let sql = format!(
            "SELECT {THREAD_COLUMNS} FROM threads ORDER BY updated_ms DESC, thread_id DESC"
        );
        let conn = self.lock()?;
        let mut statement = conn
            .prepare(&sql)
            .context("preparing the full thread load")?;
        let rows = statement
            .query_map([], row_to_thread)
            .context("loading threads")?;
        rows.collect::<std::result::Result<Vec<_>, _>>()
            .context("collecting threads")
    }

    /// Every stored binding as `(thread_id, binding)`, ordered by thread and
    /// agent.
    pub fn get_all_bindings(&self) -> Result<Vec<(String, Binding)>> {
        let conn = self.lock()?;
        let mut statement = conn
            .prepare(
                "SELECT thread_id, agent, acp_session_id, last_synced_turn, last_model, \
                 last_thinking, last_mode, updated_ms FROM thread_bindings \
                 ORDER BY thread_id, agent",
            )
            .context("preparing the full binding load")?;
        let rows = statement
            .query_map([], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    Binding {
                        agent: row.get(1)?,
                        acp_session_id: row.get(2)?,
                        last_synced_turn: row.get(3)?,
                        last_model: row.get(4)?,
                        last_thinking: row.get(5)?,
                        last_mode: row.get(6)?,
                        updated_at: row.get(7)?,
                    },
                ))
            })
            .context("loading bindings")?;
        rows.collect::<std::result::Result<Vec<_>, _>>()
            .context("collecting bindings")
    }

    /// List threads ordered by `updated_at DESC`, optionally filtered by `cwd`.
    /// Returns the page and an opaque cursor for the next page.
    pub fn list_threads(
        &self,
        cwd: Option<&str>,
        limit: usize,
        cursor: Option<&str>,
    ) -> Result<(Vec<Thread>, Option<String>)> {
        let limit = limit.clamp(1, 1000);
        let (cursor_ms, cursor_id) = match cursor {
            Some(cursor) => parse_cursor(cursor)?,
            None => (None, None),
        };
        let mut sql = format!("SELECT {THREAD_COLUMNS} FROM threads");
        let mut clauses: Vec<String> = Vec::new();
        let mut values: Vec<SqlValue> = Vec::new();
        if let Some(cwd) = cwd {
            clauses.push("cwd = ?".to_string());
            values.push(SqlValue::Text(cwd.to_string()));
        }
        if let (Some(ms), Some(id)) = (cursor_ms, cursor_id) {
            clauses.push("(updated_ms < ? OR (updated_ms = ? AND thread_id < ?))".to_string());
            values.push(SqlValue::Integer(ms));
            values.push(SqlValue::Integer(ms));
            values.push(SqlValue::Text(id));
        }
        if !clauses.is_empty() {
            sql.push_str(" WHERE ");
            sql.push_str(&clauses.join(" AND "));
        }
        sql.push_str(" ORDER BY updated_ms DESC, thread_id DESC LIMIT ?");
        values.push(SqlValue::Integer((limit + 1) as i64));

        let conn = self.lock()?;
        let mut statement = conn.prepare(&sql).context("preparing the thread list")?;
        let rows = statement
            .query_map(params_from_iter(values.iter()), row_to_thread)
            .context("listing threads")?;
        let mut threads = Vec::new();
        for row in rows {
            threads.push(row.context("reading a listed thread")?);
        }
        let next_cursor = if threads.len() > limit {
            threads.truncate(limit);
            threads
                .last()
                .map(|thread| encode_cursor(thread.updated_at, &thread.thread_id))
        } else {
            None
        };
        Ok((threads, next_cursor))
    }

    /// Rename a thread; `None` clears the title.
    pub fn rename_thread(
        &self,
        thread_id: &str,
        title: Option<&str>,
        updated_ms: i64,
    ) -> Result<Thread> {
        let conn = self.lock()?;
        let changed = conn
            .prepare_cached(
                "UPDATE threads SET title = ?2, updated_ms = MAX(updated_ms, ?3) \
                 WHERE thread_id = ?1",
            )
            .context("preparing the thread rename")?
            .execute(params![thread_id, title, updated_ms])
            .context("renaming a thread")?;
        drop(conn);
        if changed == 0 {
            bail!("unknown thread {thread_id}");
        }
        self.get_thread(thread_id)?
            .context("a renamed thread disappeared")
    }

    /// Delete a thread and every row that belongs to it, then remove its
    /// spillover directory if present. Returns whether the row existed.
    pub fn delete_thread(&self, thread_id: &str) -> Result<bool> {
        validate_thread_id(thread_id)?;
        if let Some(root) = &self.threads_root {
            check_spillover_root(root)?;
            check_thread_dir(root, thread_id)?;
        }
        let mut conn = self.lock()?;
        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .context("starting the thread delete")?;
        let changed = tx
            .prepare_cached("DELETE FROM threads WHERE thread_id = ?1")
            .context("preparing the thread delete")?
            .execute(params![thread_id])
            .context("deleting a thread")?;
        tx.commit().context("committing the thread delete")?;
        drop(conn);
        if let Some(root) = &self.threads_root {
            remove_thread_dir(root, thread_id)?;
        }
        Ok(changed > 0)
    }

    // -- bindings -----------------------------------------------------------

    /// Insert or update one `(thread, agent)` binding.
    pub fn upsert_binding(&self, thread_id: &str, binding: &Binding) -> Result<Binding> {
        let mut conn = self.lock()?;
        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .context("starting the binding upsert")?;
        let exists: Option<i64> = tx
            .query_row(
                "SELECT 1 FROM threads WHERE thread_id = ?1",
                params![thread_id],
                |row| row.get(0),
            )
            .optional()
            .context("checking the thread of a binding")?;
        if exists.is_none() {
            bail!("unknown thread {thread_id}");
        }
        tx.prepare_cached(
            "INSERT INTO thread_bindings (thread_id, agent, acp_session_id, last_synced_turn, \
             last_model, last_thinking, last_mode, updated_ms) \
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8) \
             ON CONFLICT (thread_id, agent) DO UPDATE SET \
             acp_session_id = excluded.acp_session_id, \
             last_synced_turn = excluded.last_synced_turn, \
             last_model = excluded.last_model, \
             last_thinking = excluded.last_thinking, \
             last_mode = excluded.last_mode, \
             updated_ms = excluded.updated_ms",
        )
        .context("preparing the binding upsert")?
        .execute(params![
            thread_id,
            binding.agent,
            binding.acp_session_id,
            binding.last_synced_turn,
            binding.last_model,
            binding.last_thinking,
            binding.last_mode,
            binding.updated_at,
        ])
        .context("writing a binding")?;
        tx.prepare_cached(
            "UPDATE threads SET updated_ms = CASE WHEN updated_ms < ?2 THEN ?2 ELSE updated_ms END \
             WHERE thread_id = ?1",
        )
        .context("preparing the binding thread touch")?
        .execute(params![thread_id, binding.updated_at])
        .context("touching the thread of a binding")?;
        tx.commit().context("committing the binding upsert")?;
        Ok(binding.clone())
    }

    /// Every binding of a thread, ordered by agent.
    pub fn get_bindings(&self, thread_id: &str) -> Result<Vec<Binding>> {
        let conn = self.lock()?;
        let mut statement = conn
            .prepare(
                "SELECT agent, acp_session_id, last_synced_turn, last_model, last_thinking, \
                 last_mode, updated_ms FROM thread_bindings WHERE thread_id = ?1 ORDER BY agent",
            )
            .context("preparing the binding list")?;
        let rows = statement
            .query_map(params![thread_id], |row| {
                Ok(Binding {
                    agent: row.get(0)?,
                    acp_session_id: row.get(1)?,
                    last_synced_turn: row.get(2)?,
                    last_model: row.get(3)?,
                    last_thinking: row.get(4)?,
                    last_mode: row.get(5)?,
                    updated_at: row.get(6)?,
                })
            })
            .context("listing bindings")?;
        rows.collect::<std::result::Result<Vec<_>, _>>()
            .context("collecting bindings")
    }

    /// Update the active target metadata of a thread without writing a switch
    /// event. The provided options replace the stored values (`None` clears).
    pub fn select_target(
        &self,
        thread_id: &str,
        agent: &str,
        model: Option<&str>,
        thinking: Option<&str>,
        mode: Option<&str>,
        updated_ms: i64,
    ) -> Result<Thread> {
        let conn = self.lock()?;
        let changed = conn
            .prepare_cached(
                "UPDATE threads SET active_agent = ?2, active_model = ?3, \
                 active_thinking = ?4, active_mode = ?5, \
                 updated_ms = CASE WHEN updated_ms < ?6 THEN ?6 ELSE updated_ms END \
                 WHERE thread_id = ?1",
            )
            .context("preparing the target selection")?
            .execute(params![thread_id, agent, model, thinking, mode, updated_ms])
            .context("selecting a thread target")?;
        drop(conn);
        if changed == 0 {
            bail!("unknown thread {thread_id}");
        }
        self.get_thread(thread_id)?
            .context("a thread disappeared after selecting its target")
    }

    // -- turns --------------------------------------------------------------

    /// Insert one turn row, touch the thread and add the turn's agent to
    /// `agents_used`.
    pub fn insert_turn(&self, turn: &NewTurn) -> Result<()> {
        let mut conn = self.lock()?;
        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .context("starting the turn insert")?;
        tx.prepare_cached(
            "INSERT INTO thread_turns (thread_id, turn_no, agent, model, thinking, \
             acp_session_id, status, user_json, handoff_json, summary_json, started_ms, \
             finished_ms) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, NULL, ?10, NULL)",
        )
        .context("preparing the turn insert")?
        .execute(params![
            turn.thread_id,
            turn.turn_no,
            turn.agent,
            turn.model,
            turn.thinking,
            turn.acp_session_id,
            turn.status,
            turn.user_json,
            turn.handoff_json,
            turn.started_ms,
        ])
        .context("inserting a turn")?;
        let agents_json: Option<String> = tx
            .query_row(
                "SELECT agents_used FROM threads WHERE thread_id = ?1",
                params![turn.thread_id],
                |row| row.get(0),
            )
            .optional()
            .context("reading the thread agents")?;
        let Some(agents_json) = agents_json else {
            bail!("unknown thread {}", turn.thread_id);
        };
        let mut agents: Vec<String> = serde_json::from_str(&agents_json).unwrap_or_default();
        if !agents.iter().any(|agent| agent == &turn.agent) {
            agents.push(turn.agent.clone());
        }
        let agents_json = serde_json::to_string(&agents).context("encoding agents_used")?;
        tx.prepare_cached(
            "UPDATE threads SET agents_used = ?2, \
             updated_ms = CASE WHEN updated_ms < ?3 THEN ?3 ELSE updated_ms END \
             WHERE thread_id = ?1",
        )
        .context("preparing the turn thread update")?
        .execute(params![turn.thread_id, agents_json, turn.started_ms])
        .context("updating the thread for a turn")?;
        tx.commit().context("committing the turn insert")?;
        Ok(())
    }

    /// Finalize a turn. A `completed` turn advances the used agent binding's
    /// `last_synced_turn`; every finalized turn advances `threads.turn_seq`.
    pub fn finish_turn(
        &self,
        thread_id: &str,
        turn_no: i64,
        status: &str,
        summary_json: Option<&str>,
        finished_ms: i64,
    ) -> Result<()> {
        self.finish_turn_with_sync(
            thread_id,
            turn_no,
            status,
            summary_json,
            finished_ms,
            status == "completed",
        )
    }

    /// Like [`Self::finish_turn`], with an explicit choice whether the used
    /// agent binding's `last_synced_turn` advances (a successful/cancelled or
    /// mid-turn error response from a live agent does; an instance exit does
    /// not).
    pub fn finish_turn_with_sync(
        &self,
        thread_id: &str,
        turn_no: i64,
        status: &str,
        summary_json: Option<&str>,
        finished_ms: i64,
        sync_binding: bool,
    ) -> Result<()> {
        let mut conn = self.lock()?;
        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .context("starting the turn finish")?;
        let agent: Option<String> = tx
            .query_row(
                "SELECT agent FROM thread_turns WHERE thread_id = ?1 AND turn_no = ?2",
                params![thread_id, turn_no],
                |row| row.get(0),
            )
            .optional()
            .context("reading the turn to finish")?;
        let Some(agent) = agent else {
            bail!("unknown turn {turn_no} of thread {thread_id}");
        };
        tx.prepare_cached(
            "UPDATE thread_turns SET status = ?3, summary_json = ?4, finished_ms = ?5 \
             WHERE thread_id = ?1 AND turn_no = ?2",
        )
        .context("preparing the turn update")?
        .execute(params![
            thread_id,
            turn_no,
            status,
            summary_json,
            finished_ms
        ])
        .context("finishing a turn")?;
        tx.prepare_cached(
            "UPDATE threads SET turn_seq = CASE WHEN turn_seq < ?2 THEN ?2 ELSE turn_seq END, \
             updated_ms = CASE WHEN updated_ms < ?3 THEN ?3 ELSE updated_ms END \
             WHERE thread_id = ?1",
        )
        .context("preparing the thread turn_seq update")?
        .execute(params![thread_id, turn_no, finished_ms])
        .context("updating the thread turn_seq")?;
        if sync_binding {
            tx.prepare_cached(
                "UPDATE thread_bindings SET \
                 last_synced_turn = CASE WHEN last_synced_turn < ?2 THEN ?2 ELSE last_synced_turn END, \
                 updated_ms = CASE WHEN updated_ms < ?3 THEN ?3 ELSE updated_ms END \
                 WHERE thread_id = ?1 AND agent = ?4",
            )
            .context("preparing the synced turn update")?
            .execute(params![thread_id, turn_no, finished_ms, agent])
            .context("advancing the binding's synced turn")?;
        }
        tx.commit().context("committing the turn finish")?;
        Ok(())
    }

    /// Roll back an empty turn: delete its row and any events it recorded,
    /// leaving `turn_seq`, `last_synced_turn` and `running_turn` unchanged.
    pub fn rollback_turn(&self, thread_id: &str, turn_no: i64) -> Result<()> {
        let mut conn = self.lock()?;
        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .context("starting the turn rollback")?;
        tx.prepare_cached("DELETE FROM thread_events WHERE thread_id = ?1 AND turn_no = ?2")
            .context("preparing the turn event rollback")?
            .execute(params![thread_id, turn_no])
            .context("rolling back the turn events")?;
        tx.prepare_cached("DELETE FROM thread_turns WHERE thread_id = ?1 AND turn_no = ?2")
            .context("preparing the turn row rollback")?
            .execute(params![thread_id, turn_no])
            .context("rolling back the turn row")?;
        tx.commit().context("committing the turn rollback")?;
        Ok(())
    }

    /// Turns `from_turn..=to_turn` in ascending order.
    pub fn get_turns_range(
        &self,
        thread_id: &str,
        from_turn: i64,
        to_turn: i64,
    ) -> Result<Vec<TurnRecord>> {
        if from_turn > to_turn {
            return Ok(Vec::new());
        }
        let conn = self.lock()?;
        let mut statement = conn
            .prepare(
                "SELECT thread_id, turn_no, agent, model, thinking, acp_session_id, status, \
                 user_json, handoff_json, summary_json, started_ms, finished_ms \
                 FROM thread_turns WHERE thread_id = ?1 AND turn_no >= ?2 AND turn_no <= ?3 \
                 ORDER BY turn_no ASC",
            )
            .context("preparing the turn range read")?;
        let rows = statement
            .query_map(params![thread_id, from_turn, to_turn], |row| {
                Ok(TurnRecord {
                    thread_id: row.get(0)?,
                    turn_no: row.get(1)?,
                    agent: row.get(2)?,
                    model: row.get(3)?,
                    thinking: row.get(4)?,
                    acp_session_id: row.get(5)?,
                    status: row.get(6)?,
                    user_json: row.get(7)?,
                    handoff_json: row.get(8)?,
                    summary_json: row.get(9)?,
                    started_ms: row.get(10)?,
                    finished_ms: row.get(11)?,
                })
            })
            .context("reading a turn range")?;
        rows.collect::<std::result::Result<Vec<_>, _>>()
            .context("collecting turns")
    }

    /// Atomically create a promoted thread, all its imported turns/events and
    /// its initial binding in one SQLite transaction. A mid-loop failure leaves
    /// no half-promoted thread behind.
    pub fn promote_thread(
        &self,
        thread: &NewThread,
        binding: &Binding,
        turns: &[PromotedTurn],
    ) -> Result<()> {
        validate_thread_id(&thread.thread_id)?;
        let mut conn = self.lock()?;
        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .context("starting the promote transaction")?;
        let mut agents_used = vec![thread.active_agent.clone()];
        for turn in turns {
            if !agents_used.iter().any(|agent| agent == &turn.agent) {
                agents_used.push(turn.agent.clone());
            }
        }
        let agents_json =
            serde_json::to_string(&agents_used).context("encoding promoted agents_used")?;
        let final_turn = turns.iter().map(|turn| turn.turn_no).max().unwrap_or(0);
        let mut updated_ms = thread.updated_ms;
        for turn in turns {
            updated_ms = updated_ms.max(turn.started_ms).max(turn.finished_ms);
            for event in &turn.events {
                updated_ms = updated_ms.max(event.ts_ms);
            }
        }
        tx.prepare_cached(
            "INSERT INTO threads (thread_id, cwd, title, active_agent, active_model, \
             active_thinking, active_mode, turn_seq, agents_used, created_ms, updated_ms) \
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)",
        )
        .context("preparing the promoted thread insert")?
        .execute(params![
            thread.thread_id,
            thread.cwd,
            thread.title,
            thread.active_agent,
            thread.active_model,
            thread.active_thinking,
            thread.active_mode,
            final_turn,
            agents_json,
            thread.created_ms,
            updated_ms,
        ])
        .context("inserting the promoted thread")?;
        let mut seq = 0i64;
        for turn in turns {
            tx.prepare_cached(
                "INSERT INTO thread_turns (thread_id, turn_no, agent, model, thinking, \
                 acp_session_id, status, user_json, handoff_json, summary_json, started_ms, \
                 finished_ms) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)",
            )
            .context("preparing the promoted turn insert")?
            .execute(params![
                thread.thread_id,
                turn.turn_no,
                turn.agent,
                turn.model,
                turn.thinking,
                turn.acp_session_id,
                turn.status,
                turn.user_json,
                turn.handoff_json,
                turn.summary_json,
                turn.started_ms,
                turn.finished_ms,
            ])
            .context("inserting a promoted turn")?;
            for event in &turn.events {
                seq += 1;
                tx.prepare_cached(
                    "INSERT INTO thread_events (thread_id, seq, turn_no, agent, model, kind, \
                     message, ts_ms) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
                )
                .context("preparing the promoted event insert")?
                .execute(params![
                    thread.thread_id,
                    seq,
                    turn.turn_no,
                    turn.agent,
                    turn.model,
                    event.kind,
                    event.message,
                    event.ts_ms,
                ])
                .context("inserting a promoted event")?;
            }
        }
        tx.prepare_cached(
            "INSERT INTO thread_bindings (thread_id, agent, acp_session_id, last_synced_turn, \
             last_model, last_thinking, last_mode, updated_ms) \
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8) \
             ON CONFLICT (thread_id, agent) DO UPDATE SET \
             acp_session_id = excluded.acp_session_id, \
             last_synced_turn = excluded.last_synced_turn, \
             last_model = excluded.last_model, \
             last_thinking = excluded.last_thinking, \
             last_mode = excluded.last_mode, \
             updated_ms = excluded.updated_ms",
        )
        .context("preparing the promoted binding insert")?
        .execute(params![
            thread.thread_id,
            binding.agent,
            binding.acp_session_id,
            binding.last_synced_turn,
            binding.last_model,
            binding.last_thinking,
            binding.last_mode,
            binding.updated_at,
        ])
        .context("inserting the promoted binding")?;
        tx.commit().context("committing the promote transaction")?;
        Ok(())
    }

    /// Clean up turns orphaned by a service crash/restart before the hub
    /// exposes them: prepared/empty turns are rolled back (no turn_seq
    /// advance); running turns with recorded agent events are finalized as
    /// `error` without advancing `last_synced_turn`.
    pub fn recover_orphaned_turns(&self, now_ms: i64) -> Result<()> {
        let mut conn = self.lock()?;
        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .context("starting orphaned-turn recovery")?;
        type OrphanRow = (
            String,
            i64,
            String,
            Option<String>,
            String,
            String,
            Option<String>,
        );
        let incomplete: Vec<OrphanRow> = {
            let mut statement = tx
                .prepare(
                    "SELECT thread_id, turn_no, agent, model, status, user_json, acp_session_id \
                     FROM thread_turns WHERE status IN ('prepared', 'running')",
                )
                .context("preparing the orphaned-turn read")?;
            let rows = statement
                .query_map([], |row| {
                    Ok((
                        row.get(0)?,
                        row.get(1)?,
                        row.get(2)?,
                        row.get(3)?,
                        row.get(4)?,
                        row.get(5)?,
                        row.get(6)?,
                    ))
                })
                .context("reading orphaned turns")?;
            rows.collect::<std::result::Result<Vec<_>, _>>()
                .context("collecting orphaned turns")?
        };
        for (thread_id, turn_no, agent, model, status, user_json, acp_session_id) in incomplete {
            let agent_events: i64 = tx
                .query_row(
                    "SELECT COUNT(*) FROM thread_events \
                     WHERE thread_id = ?1 AND turn_no = ?2 AND kind = ?3",
                    params![
                        thread_id,
                        turn_no,
                        crate::store::EventKind::AgentNotification.as_i64()
                    ],
                    |row| row.get(0),
                )
                .context("counting orphaned turn agent events")?;
            if status == "prepared" || agent_events == 0 {
                tx.prepare_cached(
                    "DELETE FROM thread_events WHERE thread_id = ?1 AND turn_no = ?2",
                )
                .context("preparing orphaned event rollback")?
                .execute(params![thread_id, turn_no])
                .context("rolling back orphaned events")?;
                tx.prepare_cached("DELETE FROM thread_turns WHERE thread_id = ?1 AND turn_no = ?2")
                    .context("preparing orphaned turn rollback")?
                    .execute(params![thread_id, turn_no])
                    .context("rolling back an orphaned turn")?;
                continue;
            }
            let updates: Vec<Value> = {
                let mut statement = tx
                    .prepare(
                        "SELECT message FROM thread_events \
                         WHERE thread_id = ?1 AND turn_no = ?2 AND kind = ?3 ORDER BY seq ASC",
                    )
                    .context("preparing orphaned update read")?;
                let rows = statement
                    .query_map(
                        params![
                            thread_id,
                            turn_no,
                            crate::store::EventKind::AgentNotification.as_i64()
                        ],
                        |row| row.get::<_, String>(0),
                    )
                    .context("reading orphaned updates")?;
                let mut updates = Vec::new();
                for row in rows {
                    let message = row.context("reading orphaned update")?;
                    let value: Value = serde_json::from_str(&message).unwrap_or(Value::Null);
                    if value.get("method").and_then(Value::as_str) != Some("session/update") {
                        continue;
                    }
                    if let Some(update) = value
                        .get("params")
                        .and_then(|params| params.get("update"))
                        .filter(|update| {
                            update.get("sessionUpdate").and_then(Value::as_str)
                                != Some("user_message_chunk")
                        })
                    {
                        updates.push(update.clone());
                    }
                }
                updates
            };
            let user_blocks: Vec<Value> = serde_json::from_str(&user_json).unwrap_or_default();
            let summary = crate::handoff::summarize_turn(
                &agent,
                model.as_deref(),
                &user_blocks,
                &updates,
                "error",
                Some("service restarted while turn was running"),
            );
            let summary_json =
                serde_json::to_string(&summary).context("encoding recovered turn summary")?;
            tx.prepare_cached(
                "UPDATE thread_turns SET status = 'error', summary_json = ?3, finished_ms = ?4 \
                 WHERE thread_id = ?1 AND turn_no = ?2",
            )
            .context("preparing orphaned turn finalize")?
            .execute(params![thread_id, turn_no, summary_json, now_ms])
            .context("finalizing an orphaned turn")?;
            tx.prepare_cached(
                "UPDATE threads SET turn_seq = CASE WHEN turn_seq < ?2 THEN ?2 ELSE turn_seq END, \
                 updated_ms = CASE WHEN updated_ms < ?3 THEN ?3 ELSE updated_ms END \
                 WHERE thread_id = ?1",
            )
            .context("preparing orphaned thread update")?
            .execute(params![thread_id, turn_no, now_ms])
            .context("updating an orphaned turn's thread")?;
            let next_seq: i64 = tx
                .query_row(
                    "SELECT COALESCE(MAX(seq), 0) + 1 FROM thread_events WHERE thread_id = ?1",
                    params![thread_id],
                    |row| row.get(0),
                )
                .context("allocating the recovered turn end event")?;
            let mut end_params = serde_json::Map::new();
            if let Some(session_id) = &acp_session_id {
                end_params.insert("sessionId".to_string(), serde_json::json!(session_id));
            }
            end_params.insert("thread_id".to_string(), serde_json::json!(thread_id));
            end_params.insert("turn_no".to_string(), serde_json::json!(turn_no));
            end_params.insert("status".to_string(), serde_json::json!("error"));
            end_params.insert(
                "error".to_string(),
                serde_json::json!("service restarted while turn was running"),
            );
            let message = serde_json::json!({
                "jsonrpc": "2.0",
                "method": "_ade/thread_turn_end",
                "params": end_params,
            })
            .to_string();
            tx.prepare_cached(
                "INSERT INTO thread_events (thread_id, seq, turn_no, agent, model, kind, message, \
                 ts_ms) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
            )
            .context("preparing the recovered turn end event")?
            .execute(params![
                thread_id,
                next_seq,
                turn_no,
                agent,
                model,
                crate::store::EventKind::Synthetic.as_i64(),
                message,
                now_ms,
            ])
            .context("inserting the recovered turn end event")?;
        }
        tx.commit().context("committing orphaned-turn recovery")?;
        Ok(())
    }

    // -- events -------------------------------------------------------------

    /// Append one thread event with the next per-thread `seq`; returns the seq.
    pub fn append_event(&self, event: &NewThreadEvent) -> Result<i64> {
        let mut conn = self.lock()?;
        let tx = conn
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .context("starting the thread event append")?;
        let next: i64 = tx
            .query_row(
                "SELECT COALESCE(MAX(seq), 0) + 1 FROM thread_events WHERE thread_id = ?1",
                params![event.thread_id],
                |row| row.get(0),
            )
            .context("allocating the thread event seq")?;
        tx.prepare_cached(
            "INSERT INTO thread_events (thread_id, seq, turn_no, agent, model, kind, message, \
             ts_ms) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
        )
        .context("preparing the thread event insert")?
        .execute(params![
            event.thread_id,
            next,
            event.turn_no,
            event.agent,
            event.model,
            event.kind,
            event.message,
            event.ts_ms,
        ])
        .context("inserting a thread event")?;
        tx.prepare_cached(
            "UPDATE threads SET updated_ms = CASE WHEN updated_ms < ?2 THEN ?2 ELSE updated_ms END \
             WHERE thread_id = ?1",
        )
        .context("preparing the thread event touch")?
        .execute(params![event.thread_id, event.ts_ms])
        .context("touching the thread for an event")?;
        tx.commit().context("committing the thread event append")?;
        Ok(next)
    }

    /// Read events after `after_seq`, trimmed by whole earliest turns when the
    /// messages exceed `max_bytes` (0 means no byte cap).
    pub fn read_events(
        &self,
        thread_id: &str,
        after_seq: i64,
        max_bytes: usize,
    ) -> Result<ThreadEvents> {
        let conn = self.lock()?;
        let last_seq: i64 = conn
            .query_row(
                "SELECT COALESCE(MAX(seq), 0) FROM thread_events WHERE thread_id = ?1",
                params![thread_id],
                |row| row.get(0),
            )
            .context("reading the thread's last seq")?;
        let mut statement = conn
            .prepare_cached(
                "SELECT seq, turn_no, agent, model, kind, message FROM thread_events \
                 WHERE thread_id = ?1 AND seq > ?2 ORDER BY seq ASC",
            )
            .context("preparing the thread event read")?;
        let rows = statement
            .query_map(params![thread_id, after_seq], |row| {
                Ok(ThreadEvent {
                    seq: row.get(0)?,
                    turn_no: row.get(1)?,
                    agent: row.get(2)?,
                    model: row.get(3)?,
                    kind: row.get(4)?,
                    message: row.get(5)?,
                })
            })
            .context("reading thread events")?;
        let mut events = rows
            .collect::<std::result::Result<Vec<_>, _>>()
            .context("collecting thread events")?
            .into_iter()
            .collect::<Vec<_>>();

        let mut truncated_before_turn = None;
        if max_bytes > 0 {
            let total: usize = events.iter().map(|event| event.message.len()).sum();
            if total > max_bytes {
                let mut groups: Vec<(i64, Vec<ThreadEvent>)> = Vec::new();
                for event in events {
                    match groups.last_mut() {
                        Some((turn_no, group)) if *turn_no == event.turn_no => group.push(event),
                        _ => groups.push((event.turn_no, vec![event])),
                    }
                }
                let mut remaining = total;
                let mut drop_count = 0;
                while remaining > max_bytes && groups.len() - drop_count > 1 {
                    remaining -= groups[drop_count]
                        .1
                        .iter()
                        .map(|event| event.message.len())
                        .sum::<usize>();
                    drop_count += 1;
                }
                if drop_count > 0 {
                    truncated_before_turn = groups.get(drop_count).map(|(turn, _)| *turn);
                    groups.drain(..drop_count);
                }
                events = groups.into_iter().flat_map(|(_, group)| group).collect();
            }
        }
        Ok(ThreadEvents {
            events,
            last_seq,
            truncated_before_turn,
        })
    }

    // -- spillover transcript ----------------------------------------------

    /// Path of one thread's spillover transcript, when the store is on disk.
    /// Rejects ids that could escape `<state_dir>/threads/`.
    pub fn transcript_path(&self, thread_id: &str) -> Result<Option<PathBuf>> {
        validate_thread_id(thread_id)?;
        Ok(self
            .threads_root
            .as_ref()
            .map(|root| root.join(thread_id).join("transcript.md")))
    }

    /// Atomically write `<state_dir>/threads/<thread_id>/transcript.md` with
    /// mode 0600. Symlinks at the target or temp path are refused.
    pub fn write_transcript(&self, thread_id: &str, contents: &str) -> Result<PathBuf> {
        let root = self
            .threads_root
            .as_ref()
            .context("an in-memory thread store has no spillover directory")?;
        write_transcript_at(root, thread_id, contents)
    }

    fn lock(&self) -> Result<MutexGuard<'_, Connection>> {
        self.conn
            .lock()
            .map_err(|_| anyhow::anyhow!("thread store mutex is poisoned"))
    }

    fn open_validated(path: &Path) -> std::result::Result<Self, Failure> {
        let conn = Connection::open(path)
            .context("opening the thread store")
            .map_err(Failure::other)?;
        configure(&conn).map_err(Failure::classify)?;
        let version: i64 = conn
            .query_row("PRAGMA user_version", [], |row| row.get(0))
            .context("reading the thread store schema version")
            .map_err(Failure::classify)?;
        if version != 0 && version != SCHEMA_VERSION {
            return Err(Failure::corrupt(format!(
                "thread store schema version {version} is not supported (expected {SCHEMA_VERSION})"
            )));
        }
        create_schema(&conn).map_err(Failure::classify)?;
        if version < SCHEMA_VERSION {
            conn.pragma_update(None, "user_version", SCHEMA_VERSION)
                .context("recording the thread store schema version")
                .map_err(Failure::other)?;
        }
        set_private_mode(path).map_err(Failure::other)?;
        let threads_root = path
            .parent()
            .filter(|parent| !parent.as_os_str().is_empty())
            .map(|parent| parent.join("threads"));
        Ok(Self {
            conn: Mutex::new(conn),
            path: Some(path.to_path_buf()),
            threads_root,
        })
    }
}

fn row_to_thread(row: &rusqlite::Row<'_>) -> rusqlite::Result<Thread> {
    let agents_json: String = row.get(9)?;
    let agents_used: Vec<String> = serde_json::from_str(&agents_json).map_err(|error| {
        rusqlite::Error::FromSqlConversionFailure(9, rusqlite::types::Type::Text, Box::new(error))
    })?;
    Ok(Thread {
        thread_id: row.get(0)?,
        cwd: row.get(1)?,
        title: row.get(2)?,
        active_agent: row.get(3)?,
        active_model: row.get(4)?,
        active_thinking: row.get(5)?,
        active_mode: row.get(6)?,
        turn_seq: row.get(7)?,
        running_turn: row.get(8)?,
        agents_used,
        created_at: row.get(10)?,
        updated_at: row.get(11)?,
    })
}

fn encode_cursor(updated_at: i64, thread_id: &str) -> String {
    serde_json::to_string(&(updated_at, thread_id)).unwrap_or_default()
}

fn parse_cursor(cursor: &str) -> Result<(Option<i64>, Option<String>)> {
    let (updated_at, thread_id): (i64, String) =
        serde_json::from_str(cursor).context("invalid thread list cursor")?;
    Ok((Some(updated_at), Some(thread_id)))
}

/// Reject thread ids that are not a single safe path component.
pub fn validate_thread_id(thread_id: &str) -> Result<()> {
    if thread_id.is_empty()
        || thread_id == "."
        || thread_id == ".."
        || thread_id.contains('/')
        || thread_id.contains('\\')
        || thread_id.contains('\0')
    {
        bail!("invalid thread id {thread_id:?}");
    }
    Ok(())
}

fn check_spillover_root(root: &Path) -> Result<()> {
    match fs::symlink_metadata(root) {
        Ok(metadata) if metadata.file_type().is_symlink() => {
            bail!("thread spillover directory {} is a symlink", root.display());
        }
        Ok(metadata) if !metadata.is_dir() => {
            bail!(
                "thread spillover path {} is not a directory",
                root.display()
            );
        }
        Ok(_) => Ok(()),
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(()),
        Err(error) => Err(error).with_context(|| format!("reading metadata of {}", root.display())),
    }
}

fn check_thread_dir(root: &Path, thread_id: &str) -> Result<()> {
    let dir = root.join(thread_id);
    match fs::symlink_metadata(&dir) {
        Ok(metadata) if metadata.file_type().is_symlink() => {
            bail!("thread spillover directory {} is a symlink", dir.display());
        }
        Ok(metadata) if !metadata.is_dir() => {
            bail!("thread spillover path {} is not a directory", dir.display());
        }
        Ok(_) => Ok(()),
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(()),
        Err(error) => Err(error).with_context(|| format!("reading metadata of {}", dir.display())),
    }
}

fn remove_thread_dir(root: &Path, thread_id: &str) -> Result<()> {
    validate_thread_id(thread_id)?;
    check_spillover_root(root)?;
    check_thread_dir(root, thread_id)?;
    let dir = root.join(thread_id);
    match fs::symlink_metadata(&dir) {
        Ok(metadata) if metadata.file_type().is_symlink() => {
            bail!("thread spillover directory {} is a symlink", dir.display());
        }
        Ok(metadata) if metadata.is_dir() => {
            fs::remove_dir_all(&dir)
                .with_context(|| format!("removing spillover directory {}", dir.display()))?;
        }
        Ok(_) => {
            bail!("thread spillover path {} is not a directory", dir.display());
        }
        Err(error) if error.kind() == ErrorKind::NotFound => {}
        Err(error) => {
            return Err(error).with_context(|| format!("reading metadata of {}", dir.display()))
        }
    }
    Ok(())
}

static TRANSCRIPT_TMP_COUNTER: AtomicU64 = AtomicU64::new(0);

/// Atomic transcript writer used by [`ThreadStore::write_transcript`].
pub fn write_transcript_at(
    threads_root: &Path,
    thread_id: &str,
    contents: &str,
) -> Result<PathBuf> {
    validate_thread_id(thread_id)?;
    prepare_private_dir(threads_root)?;
    let dir = threads_root.join(thread_id);
    match fs::symlink_metadata(&dir) {
        Ok(metadata) if metadata.file_type().is_symlink() => {
            bail!("thread spillover directory {} is a symlink", dir.display());
        }
        Ok(metadata) if !metadata.is_dir() => {
            bail!("thread spillover path {} is not a directory", dir.display());
        }
        Ok(_) => {}
        Err(error) if error.kind() == ErrorKind::NotFound => {
            fs::create_dir(&dir).with_context(|| {
                format!("creating thread spillover directory {}", dir.display())
            })?;
            tighten(&dir, 0o700)?;
        }
        Err(error) => {
            return Err(error).with_context(|| format!("reading metadata of {}", dir.display()))
        }
    }
    let target = dir.join("transcript.md");
    match fs::symlink_metadata(&target) {
        Ok(metadata) if metadata.file_type().is_symlink() => {
            bail!("thread transcript {} is a symlink", target.display());
        }
        Ok(metadata) if !metadata.is_file() => {
            bail!(
                "thread transcript {} is not a regular file",
                target.display()
            );
        }
        Ok(_) => {}
        Err(error) if error.kind() == ErrorKind::NotFound => {}
        Err(error) => {
            return Err(error).with_context(|| format!("reading metadata of {}", target.display()))
        }
    }

    let unique = TRANSCRIPT_TMP_COUNTER.fetch_add(1, Ordering::Relaxed);
    let temp = dir.join(format!(
        ".transcript.md.tmp-{}-{unique}",
        std::process::id()
    ));
    match fs::symlink_metadata(&temp) {
        Ok(_) => bail!("thread transcript temp path {} exists", temp.display()),
        Err(error) if error.kind() == ErrorKind::NotFound => {}
        Err(error) => {
            return Err(error).with_context(|| format!("reading metadata of {}", temp.display()))
        }
    }
    let mut options = OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let mut file = options
        .open(&temp)
        .with_context(|| format!("creating {}", temp.display()))?;
    let write_result = (|| -> Result<()> {
        tighten(&temp, 0o600)?;
        file.write_all(contents.as_bytes())
            .with_context(|| format!("writing {}", temp.display()))?;
        file.sync_all()
            .with_context(|| format!("syncing {}", temp.display()))?;
        Ok(())
    })();
    drop(file);
    if let Err(error) = write_result {
        let _ = fs::remove_file(&temp);
        return Err(error);
    }
    if let Err(error) = fs::rename(&temp, &target) {
        let _ = fs::remove_file(&temp);
        return Err(error)
            .with_context(|| format!("renaming {} to {}", temp.display(), target.display()));
    }
    tighten(&target, 0o600)?;
    Ok(target)
}

/// Ensure a directory exists, tightening it to 0700 when this call creates it.
fn prepare_private_dir(dir: &Path) -> Result<()> {
    match fs::symlink_metadata(dir) {
        Ok(metadata) if metadata.file_type().is_symlink() => {
            bail!("thread state directory {} is a symlink", dir.display());
        }
        Ok(metadata) if metadata.is_dir() => return Ok(()),
        Ok(_) => bail!("thread state path {} is not a directory", dir.display()),
        Err(error) if error.kind() == ErrorKind::NotFound => {}
        Err(error) => {
            return Err(error).with_context(|| format!("reading metadata of {}", dir.display()))
        }
    }
    let existed = dir.exists();
    fs::create_dir_all(dir)
        .with_context(|| format!("creating thread directory {}", dir.display()))?;
    if !existed {
        tighten(dir, 0o700)?;
    }
    Ok(())
}

/// Create `dir` (and parents) with permission 0700 when it is created.
fn create_private_dir(dir: &Path) -> Result<()> {
    match fs::symlink_metadata(dir) {
        Ok(metadata) if metadata.file_type().is_symlink() => {
            bail!("thread store directory {} is a symlink", dir.display());
        }
        Ok(metadata) if metadata.is_dir() => return Ok(()),
        Ok(_) => bail!(
            "thread store directory {} is not a directory",
            dir.display()
        ),
        Err(error) if error.kind() == ErrorKind::NotFound => {}
        Err(error) => {
            return Err(error).with_context(|| {
                format!(
                    "reading metadata of thread store directory {}",
                    dir.display()
                )
            })
        }
    }
    fs::create_dir_all(dir)
        .with_context(|| format!("creating thread store directory {}", dir.display()))?;
    tighten(dir, 0o700).with_context(|| format!("setting permissions on {}", dir.display()))?;
    Ok(())
}

/// Create the database file with permission 0600 if it does not exist.
///
/// `OpenOptionsExt::mode(0o600)` applies at creation (unix), so there is no
/// window where the database or its WAL files are readable by other users.
fn create_private_file(path: &Path) -> Result<()> {
    let mut options = OpenOptions::new();
    options.read(true).write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    match options.open(path) {
        Ok(file) => {
            tighten(path, 0o600)
                .with_context(|| format!("setting permissions on {}", path.display()))?;
            drop(file);
            Ok(())
        }
        Err(error) if error.kind() == ErrorKind::AlreadyExists => set_private_mode(path),
        Err(error) => {
            Err(error).with_context(|| format!("creating the thread store {}", path.display()))
        }
    }
}

fn reject_sidecar_symlinks(path: &Path) -> Result<()> {
    for suffix in ["-wal", "-shm"] {
        let sidecar = sidecar_path(path, suffix);
        match fs::symlink_metadata(&sidecar) {
            Ok(metadata) if metadata.file_type().is_symlink() => {
                bail!("thread store sidecar {} is a symlink", sidecar.display());
            }
            Ok(metadata) if !metadata.is_file() => {
                bail!(
                    "thread store sidecar {} is not a regular file",
                    sidecar.display()
                );
            }
            Ok(_) => {}
            Err(error) if error.kind() == ErrorKind::NotFound => {}
            Err(error) => {
                return Err(error)
                    .with_context(|| format!("reading metadata of {}", sidecar.display()))
            }
        }
    }
    Ok(())
}

fn set_private_mode(path: &Path) -> Result<()> {
    tighten(path, 0o600)?;
    reject_sidecar_symlinks(path)?;
    for suffix in ["-wal", "-shm"] {
        let sidecar = sidecar_path(path, suffix);
        match fs::symlink_metadata(&sidecar) {
            Ok(_) => tighten(&sidecar, 0o600)?,
            Err(error) if error.kind() == ErrorKind::NotFound => {}
            Err(error) => {
                return Err(error)
                    .with_context(|| format!("reading metadata of {}", sidecar.display()))
            }
        }
    }
    Ok(())
}

fn tighten(path: &Path, mode: u32) -> Result<()> {
    match fs::symlink_metadata(path) {
        Ok(metadata) if metadata.file_type().is_symlink() => {
            bail!("path {} is a symlink", path.display());
        }
        _ => {}
    }
    if current_mode(path)? == Some(mode) {
        return Ok(());
    }
    set_mode(path, mode)
}

#[cfg(unix)]
fn current_mode(path: &Path) -> Result<Option<u32>> {
    use std::os::unix::fs::PermissionsExt;
    match fs::symlink_metadata(path) {
        Ok(metadata) => {
            if metadata.file_type().is_symlink() {
                bail!("path {} is a symlink", path.display());
            }
            Ok(Some(metadata.permissions().mode() & 0o777))
        }
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(None),
        Err(error) => {
            Err(error).with_context(|| format!("reading permissions of {}", path.display()))
        }
    }
}

#[cfg(not(unix))]
fn current_mode(_path: &Path) -> Result<Option<u32>> {
    Ok(None)
}

fn sidecar_path(path: &Path, suffix: &str) -> PathBuf {
    let mut name = path.as_os_str().to_owned();
    name.push(suffix);
    PathBuf::from(name)
}

#[cfg(unix)]
fn set_mode(path: &Path, mode: u32) -> Result<()> {
    use std::os::unix::fs::PermissionsExt;
    fs::set_permissions(path, fs::Permissions::from_mode(mode))
        .with_context(|| format!("chmod {:o} {}", mode, path.display()))
}

#[cfg(not(unix))]
fn set_mode(_path: &Path, _mode: u32) -> Result<()> {
    Ok(())
}

fn configure(conn: &Connection) -> Result<()> {
    conn.busy_timeout(BUSY_TIMEOUT)
        .context("setting the SQLite busy timeout")?;
    let _: String = conn
        .query_row("PRAGMA journal_mode = WAL", [], |row| row.get(0))
        .context("enabling WAL")?;
    conn.pragma_update(None, "synchronous", "NORMAL")
        .context("setting synchronous=NORMAL")?;
    conn.pragma_update(None, "foreign_keys", "ON")
        .context("enabling foreign keys")?;
    Ok(())
}

fn create_schema(conn: &Connection) -> Result<()> {
    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS threads (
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
         CREATE INDEX IF NOT EXISTS idx_threads_cwd_updated
             ON threads(cwd, updated_ms DESC);
         CREATE INDEX IF NOT EXISTS idx_threads_updated
             ON threads(updated_ms DESC);
         CREATE TABLE IF NOT EXISTS thread_bindings (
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
         CREATE TABLE IF NOT EXISTS thread_turns (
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
         CREATE TABLE IF NOT EXISTS thread_events (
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
         CREATE INDEX IF NOT EXISTS idx_thread_events_turn
             ON thread_events(thread_id, turn_no, seq);
         CREATE TABLE IF NOT EXISTS model_catalog (
             agent      TEXT PRIMARY KEY,
             json       TEXT NOT NULL,
             updated_ms INTEGER NOT NULL
         );",
    )
    .context("creating thread store tables")
}

/// Open failure with enough context to decide whether to quarantine.
struct Failure {
    error: anyhow::Error,
    corruption: bool,
}

impl Failure {
    fn other(error: anyhow::Error) -> Self {
        Self {
            error,
            corruption: false,
        }
    }

    fn corrupt(detail: impl Into<String>) -> Self {
        Self {
            error: anyhow::anyhow!("{}", detail.into()),
            corruption: true,
        }
    }

    fn classify(error: anyhow::Error) -> Self {
        if is_corruption_error(&error) {
            Self {
                error,
                corruption: true,
            }
        } else {
            Self::other(error)
        }
    }

    fn is_corruption(&self) -> bool {
        self.corruption
    }

    fn detail(&self) -> String {
        format!("{:#}", self.error)
    }
}

fn is_corruption_error(error: &anyhow::Error) -> bool {
    let Some(rusqlite::Error::SqliteFailure(code, _)) = error
        .chain()
        .find_map(|cause| cause.downcast_ref::<rusqlite::Error>())
    else {
        return false;
    };
    matches!(
        code.code,
        ErrorCode::NotADatabase | ErrorCode::DatabaseCorrupt
    )
}

fn quarantine(path: &Path, detail: &str) -> Result<()> {
    let stamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs())
        .unwrap_or_default();
    let name = path
        .file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_else(|| "threads.sqlite3".to_string());
    let mut target = path.with_file_name(format!("{name}.corrupt-{stamp}"));
    for attempt in 1..1000 {
        if matches!(
            fs::symlink_metadata(&target),
            Err(error) if error.kind() == ErrorKind::NotFound
        ) {
            break;
        }
        target = path.with_file_name(format!("{name}.corrupt-{stamp}-{attempt}"));
    }
    if !matches!(
        fs::symlink_metadata(&target),
        Err(error) if error.kind() == ErrorKind::NotFound
    ) {
        return Err(anyhow::anyhow!(
            "cannot find a free quarantine path for {}",
            path.display()
        ));
    }
    fs::rename(path, &target).with_context(|| {
        format!(
            "moving the corrupt thread store {} to {}",
            path.display(),
            target.display()
        )
    })?;
    crate::svc_log!(
        "nvim_ade_server: warning: thread store {} was corrupted ({detail}); \
         moved it to {} and started a new one",
        path.display(),
        target.display()
    );
    for suffix in ["-wal", "-shm"] {
        let sidecar = sidecar_path(path, suffix);
        match fs::remove_file(&sidecar) {
            Ok(()) => {}
            Err(error) if error.kind() == ErrorKind::NotFound => {}
            Err(error) => {
                return Err(error)
                    .with_context(|| format!("removing stale sidecar {}", sidecar.display()))
            }
        }
    }
    Ok(())
}

/// Parse a JSON model entry into an object, dropping unreadable rows.
pub fn parse_entry(json: &str) -> Option<Value> {
    serde_json::from_str::<Value>(json)
        .ok()
        .filter(Value::is_object)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::sync::atomic::AtomicU32;

    static DIR_COUNTER: AtomicU32 = AtomicU32::new(0);

    struct TestDir {
        path: PathBuf,
    }

    impl TestDir {
        fn new(label: &str) -> Self {
            let unique = DIR_COUNTER.fetch_add(1, Ordering::Relaxed);
            let path = std::env::temp_dir().join(format!(
                "nvim-ade-thread-store-{label}-{}-{unique}",
                std::process::id()
            ));
            fs::create_dir_all(&path).expect("create test dir");
            Self { path }
        }

        fn path(&self) -> &Path {
            &self.path
        }
    }

    impl Drop for TestDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.path);
        }
    }

    fn new_thread(id: &str, cwd: &str, agent: &str, ms: i64) -> NewThread {
        NewThread {
            thread_id: id.to_string(),
            cwd: cwd.to_string(),
            title: None,
            active_agent: agent.to_string(),
            active_model: None,
            active_thinking: None,
            active_mode: None,
            created_ms: ms,
            updated_ms: ms,
        }
    }

    fn turn(thread: &str, turn_no: i64, agent: &str, ms: i64) -> NewTurn {
        NewTurn {
            thread_id: thread.to_string(),
            turn_no,
            agent: agent.to_string(),
            model: None,
            thinking: None,
            acp_session_id: Some(format!("ses_{turn_no}")),
            status: "running".to_string(),
            user_json: r#"[{"type":"text","text":"hi"}]"#.to_string(),
            handoff_json: None,
            started_ms: ms,
        }
    }

    fn event(thread: &str, turn_no: i64, message: &str, ms: i64) -> NewThreadEvent {
        NewThreadEvent {
            thread_id: thread.to_string(),
            turn_no,
            agent: "claude".to_string(),
            model: None,
            kind: 1,
            message: message.to_string(),
            ts_ms: ms,
        }
    }

    #[test]
    fn open_creates_the_exact_schema_wal_and_foreign_keys() {
        let dir = TestDir::new("schema");
        let path = dir.path().join("threads.sqlite3");
        let store = ThreadStore::open(&path).expect("open");
        assert_eq!(store.path(), Some(path.as_path()));
        let conn = store.lock().expect("lock");
        let version: i64 = conn
            .query_row("PRAGMA user_version", [], |row| row.get(0))
            .expect("version");
        assert_eq!(version, SCHEMA_VERSION);
        let journal: String = conn
            .query_row("PRAGMA journal_mode", [], |row| row.get(0))
            .expect("journal mode");
        assert_eq!(journal.to_ascii_lowercase(), "wal");
        let foreign_keys: i64 = conn
            .query_row("PRAGMA foreign_keys", [], |row| row.get(0))
            .expect("foreign keys");
        assert_eq!(foreign_keys, 1);
        let mut statement = conn
            .prepare("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name")
            .expect("tables");
        let mut tables: Vec<String> = statement
            .query_map([], |row| row.get(0))
            .expect("query")
            .collect::<std::result::Result<Vec<_>, _>>()
            .expect("collect");
        tables.retain(|name| !name.starts_with("sqlite_"));
        assert_eq!(
            tables,
            vec![
                "model_catalog",
                "thread_bindings",
                "thread_events",
                "thread_turns",
                "threads",
            ]
        );
        drop(statement);
        drop(conn);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = fs::metadata(&path).expect("metadata").permissions().mode() & 0o777;
            assert_eq!(mode, 0o600);
        }
    }

    #[test]
    fn create_get_rename_and_list_threads_with_pagination() {
        let store = ThreadStore::open_in_memory().expect("open");
        store
            .create_thread(&new_thread("th_a", "/p/a", "claude", 100))
            .expect("create a");
        store
            .create_thread(&new_thread("th_b", "/p/a", "codex", 200))
            .expect("create b");
        store
            .create_thread(&new_thread("th_c", "/p/b", "claude", 200))
            .expect("create c");

        let a = store.get_thread("th_a").expect("get").expect("a");
        assert_eq!(a.active_agent, "claude");
        assert_eq!(a.agents_used, vec!["claude".to_string()]);
        assert_eq!(a.version_fields(), (100, 100));
        assert_eq!(a.running_turn, None);
        assert!(store.get_thread("missing").expect("get").is_none());

        let renamed = store
            .rename_thread("th_a", Some("First"), 300)
            .expect("rename");
        assert_eq!(renamed.title.as_deref(), Some("First"));
        assert_eq!(renamed.updated_at, 300);
        let cleared = store.rename_thread("th_a", None, 310).expect("clear");
        assert_eq!(cleared.title, None);
        assert!(store.rename_thread("missing", Some("x"), 1).is_err());

        // Ordering is updated_at DESC, thread_id DESC for ties.
        let (all, next) = store.list_threads(None, 2, None).expect("list");
        assert_eq!(
            all.iter()
                .map(|thread| thread.thread_id.as_str())
                .collect::<Vec<_>>(),
            vec!["th_a", "th_c"]
        );
        assert!(next.is_some());
        let (second, more) = store
            .list_threads(None, 2, next.as_deref())
            .expect("list next");
        assert_eq!(
            second
                .iter()
                .map(|thread| thread.thread_id.as_str())
                .collect::<Vec<_>>(),
            vec!["th_b"]
        );
        assert!(more.is_none());

        let (filtered, more) = store
            .list_threads(Some("/p/a"), 10, None)
            .expect("filtered");
        assert_eq!(
            filtered
                .iter()
                .map(|thread| thread.thread_id.as_str())
                .collect::<Vec<_>>(),
            vec!["th_a", "th_b"]
        );
        assert!(more.is_none());
    }

    #[test]
    fn bindings_select_target_turns_and_cascade_delete() {
        let dir = TestDir::new("crud");
        let store = ThreadStore::open(&dir.path().join("threads.sqlite3")).expect("open");
        let thread = store
            .create_thread(&new_thread("th_1", "/p", "claude", 100))
            .expect("create");

        let mut binding = Binding::empty("claude", 110);
        binding.acp_session_id = Some("ses_1".to_string());
        binding.last_model = Some("m1".to_string());
        store
            .upsert_binding("th_1", &binding)
            .expect("upsert binding");
        let bindings = store.get_bindings("th_1").expect("bindings");
        assert_eq!(bindings, vec![binding.clone()]);
        binding.acp_session_id = Some("ses_2".to_string());
        binding.last_synced_turn = 1;
        store
            .upsert_binding("th_1", &binding)
            .expect("update binding");
        assert_eq!(
            store.get_bindings("th_1").expect("bindings"),
            vec![binding.clone()]
        );
        assert!(store
            .upsert_binding("missing", &Binding::empty("x", 1))
            .is_err());

        let selected = store
            .select_target("th_1", "codex", Some("m2"), Some("high"), Some("plan"), 120)
            .expect("select");
        assert_eq!(selected.active_agent, "codex");
        assert_eq!(selected.active_model.as_deref(), Some("m2"));
        assert_eq!(selected.active_thinking.as_deref(), Some("high"));
        assert_eq!(selected.active_mode.as_deref(), Some("plan"));
        let selected = store
            .select_target("th_1", "claude", None, None, None, 130)
            .expect("select clear");
        assert_eq!(selected.active_model, None);
        assert_eq!(selected.active_thinking, None);
        assert_eq!(selected.active_mode, None);

        store
            .insert_turn(&turn("th_1", 1, "claude", 140))
            .expect("turn 1");
        let running = store.get_thread("th_1").expect("get").expect("thread");
        assert_eq!(running.running_turn, Some(1));
        assert_eq!(running.agents_used, vec!["claude"]);
        // A second agent's turn adds it to agents_used.
        store
            .insert_turn(&turn("th_1", 2, "codex", 150))
            .expect("turn 2");
        let running = store.get_thread("th_1").expect("get").expect("thread");
        assert_eq!(running.running_turn, Some(2));
        assert_eq!(running.agents_used, vec!["claude", "codex"]);

        // Rollback removes the row and its events without advancing turn_seq.
        store
            .append_event(&event("th_1", 1, "one", 145))
            .expect("event");
        store.rollback_turn("th_1", 1).expect("rollback");
        assert!(store
            .get_turns_range("th_1", 1, 2)
            .expect("range")
            .iter()
            .all(|t| t.turn_no != 1));
        let after_rollback = store.get_thread("th_1").expect("get").expect("thread");
        assert_eq!(after_rollback.turn_seq, 0);
        assert_eq!(after_rollback.running_turn, Some(2));

        store
            .finish_turn("th_1", 2, "completed", Some("{\"ok\":true}"), 160)
            .expect("finish");
        let finished = store.get_thread("th_1").expect("get").expect("thread");
        assert_eq!(finished.turn_seq, 2);
        assert_eq!(finished.running_turn, None);
        assert_eq!(finished.updated_at, 160);
        let bindings = store.get_bindings("th_1").expect("bindings");
        assert_eq!(
            bindings[0].last_synced_turn, 1,
            "claude did not finish turn 2"
        );
        let turns = store.get_turns_range("th_1", 1, 2).expect("range");
        assert_eq!(turns.len(), 1);
        assert_eq!(turns[0].turn_no, 2);
        assert_eq!(turns[0].status, "completed");
        assert_eq!(turns[0].summary_json.as_deref(), Some("{\"ok\":true}"));
        assert_eq!(turns[0].finished_ms, Some(160));
        assert!(store
            .get_turns_range("th_1", 2, 1)
            .expect("range")
            .is_empty());

        // A successful turn of the bound agent advances last_synced_turn.
        store
            .insert_turn(&turn("th_1", 3, "claude", 170))
            .expect("turn 3");
        store
            .finish_turn("th_1", 3, "completed", None, 180)
            .expect("finish 3");
        let bindings = store.get_bindings("th_1").expect("bindings");
        assert_eq!(bindings[0].last_synced_turn, 3);

        // Spillover directory is removed with the thread.
        let transcript = store
            .write_transcript("th_1", "# transcript")
            .expect("transcript");
        assert!(transcript.exists());
        assert!(store.delete_thread("th_1").expect("delete"));
        assert!(!transcript.exists());
        assert!(!dir.path().join("threads").join("th_1").exists());
        assert!(store.get_bindings("th_1").expect("bindings").is_empty());
        assert!(store
            .get_turns_range("th_1", 1, 10)
            .expect("range")
            .is_empty());
        assert!(store
            .read_events("th_1", 0, 0)
            .expect("events")
            .events
            .is_empty());
        assert!(!store.delete_thread("th_1").expect("delete again"));

        // Explicit foreign-key enforcement: bindings of a missing thread fail.
        assert!(store
            .upsert_binding("th_missing", &Binding::empty("x", 1))
            .is_err());
        // The old thread object remains usable for assertions.
        assert_eq!(thread.thread_id, "th_1");
    }

    #[test]
    fn events_append_after_seq_and_trim_whole_earliest_turns() {
        let store = ThreadStore::open_in_memory().expect("open");
        store
            .create_thread(&new_thread("th_e", "/p", "claude", 1))
            .expect("create");
        store
            .insert_turn(&turn("th_e", 1, "claude", 10))
            .expect("turn1");
        store
            .insert_turn(&turn("th_e", 2, "claude", 20))
            .expect("turn2");
        store
            .insert_turn(&turn("th_e", 3, "claude", 30))
            .expect("turn3");
        let s1 = store
            .append_event(&event("th_e", 1, "aaaa", 11))
            .expect("e1");
        let s2 = store
            .append_event(&event("th_e", 1, "bbbb", 12))
            .expect("e2");
        let s3 = store
            .append_event(&event("th_e", 2, "cccc", 21))
            .expect("e3");
        let s4 = store
            .append_event(&event("th_e", 3, "dddd", 31))
            .expect("e4");
        assert_eq!((s1, s2, s3, s4), (1, 2, 3, 4));

        let all = store.read_events("th_e", 0, 0).expect("read");
        assert_eq!(all.events.len(), 4);
        assert_eq!(all.last_seq, 4);
        assert_eq!(all.truncated_before_turn, None);

        let page = store.read_events("th_e", 2, 0).expect("after");
        assert_eq!(
            page.events.iter().map(|e| e.seq).collect::<Vec<_>>(),
            vec![3, 4]
        );
        assert_eq!(page.last_seq, 4);

        // 8 bytes fit turns 1 and 2; turn 3 still goes first when the cap hits.
        let trimmed = store.read_events("th_e", 0, 8).expect("trimmed");
        assert_eq!(
            trimmed.events.iter().map(|e| e.seq).collect::<Vec<_>>(),
            vec![3, 4]
        );
        assert_eq!(trimmed.truncated_before_turn, Some(2));

        // A cap smaller than a single turn keeps the latest whole turn.
        let tiny = store.read_events("th_e", 0, 1).expect("tiny");
        assert_eq!(tiny.events.len(), 1);
        assert_eq!(tiny.events[0].seq, 4);
        assert_eq!(tiny.truncated_before_turn, Some(3));
    }

    #[test]
    fn model_catalog_crud_round_trips() {
        let store = ThreadStore::open_in_memory().expect("open");
        assert!(store.get_all_models().expect("all").is_empty());
        assert!(store.get_model_entry("claude").expect("get").is_none());
        let entry = serde_json::json!({
            "agent": "claude",
            "config_options": [{"id": "model"}],
            "modes": null,
            "model_variants": {},
            "updated_at": 10,
            "source": "probe",
            "error": null,
        })
        .to_string();
        store
            .upsert_model_entry("claude", &entry, 10)
            .expect("upsert");
        store
            .upsert_model_entry("codex", "{}", 11)
            .expect("upsert second");
        let all = store.get_all_models().expect("all");
        assert_eq!(all.len(), 2);
        assert_eq!(all[0].0, "claude");
        assert_eq!(
            store.get_model_entry("claude").expect("get"),
            Some(entry.clone())
        );

        let updated = r#"{"agent":"claude","config_options":[],"updated_at":20}"#;
        store
            .upsert_model_entry("claude", updated, 20)
            .expect("update");
        assert_eq!(
            store.get_model_entry("claude").expect("get"),
            Some(updated.to_string())
        );
    }

    #[test]
    fn state_survives_a_restart_and_events_are_not_cleared() {
        let dir = TestDir::new("restart");
        let path = dir.path().join("threads.sqlite3");
        {
            let store = ThreadStore::open(&path).expect("open");
            store
                .create_thread(&new_thread("th_p", "/p", "claude", 100))
                .expect("create");
            store
                .insert_turn(&turn("th_p", 1, "claude", 110))
                .expect("turn");
            store
                .finish_turn("th_p", 1, "completed", Some("{}"), 120)
                .expect("finish");
            store
                .append_event(&event("th_p", 1, "persisted", 115))
                .expect("event");
            let mut binding = Binding::empty("claude", 120);
            binding.acp_session_id = Some("ses_p".to_string());
            binding.last_synced_turn = 1;
            store.upsert_binding("th_p", &binding).expect("binding");
            store
                .upsert_model_entry("claude", r#"{"agent":"claude"}"#, 130)
                .expect("model");
        }
        let reopened = ThreadStore::open(&path).expect("reopen");
        let thread = reopened.get_thread("th_p").expect("get").expect("thread");
        assert_eq!(thread.turn_seq, 1);
        assert_eq!(thread.running_turn, None);
        assert_eq!(thread.title, None);
        let bindings = reopened.get_bindings("th_p").expect("bindings");
        assert_eq!(bindings.len(), 1);
        assert_eq!(bindings[0].last_synced_turn, 1);
        let events = reopened.read_events("th_p", 0, 0).expect("events");
        assert_eq!(events.events.len(), 1);
        assert_eq!(events.events[0].message, "persisted");
        assert_eq!(
            reopened.get_model_entry("claude").expect("model"),
            Some(r#"{"agent":"claude"}"#.to_string())
        );
    }

    #[test]
    fn a_corrupt_database_is_quarantined_and_recreated() {
        let dir = TestDir::new("corrupt");
        let path = dir.path().join("threads.sqlite3");
        fs::write(&path, b"not a sqlite database at all").expect("write garbage");
        let store = ThreadStore::open(&path).expect("open after corruption");
        store
            .create_thread(&new_thread("th_new", "/p", "claude", 1))
            .expect("usable after quarantine");
        let entries: Vec<String> = fs::read_dir(dir.path())
            .expect("read dir")
            .filter_map(Result::ok)
            .map(|entry| entry.file_name().to_string_lossy().into_owned())
            .collect();
        assert!(
            entries
                .iter()
                .any(|name| name.starts_with("threads.sqlite3.corrupt-")),
            "expected a quarantine file, got {entries:?}"
        );
        assert!(store.get_thread("th_new").expect("get").is_some());
    }

    #[cfg(unix)]
    #[test]
    fn symlinks_are_refused_for_the_database_and_transcript() {
        use std::os::unix::fs::symlink;
        let dir = TestDir::new("symlink");
        let real = dir.path().join("real.sqlite3");
        fs::write(&real, b"").expect("real file");
        let link = dir.path().join("threads.sqlite3");
        symlink(&real, &link).expect("link");
        let error = ThreadStore::open(&link).expect_err("symlink refused");
        assert!(format!("{error:#}").contains("symlink"), "{error:#}");

        let store = ThreadStore::open(&dir.path().join("db.sqlite3")).expect("open");
        store
            .create_thread(&new_thread("th_s", "/p", "claude", 1))
            .expect("create");
        let transcript_dir = dir.path().join("threads").join("th_s");
        fs::create_dir_all(&transcript_dir).expect("dir");
        let outside = dir.path().join("outside.md");
        fs::write(&outside, b"secret").expect("outside");
        symlink(&outside, transcript_dir.join("transcript.md")).expect("link transcript");
        let error = store
            .write_transcript("th_s", "new")
            .expect_err("transcript symlink refused");
        assert!(format!("{error:#}").contains("symlink"), "{error:#}");
        assert_eq!(fs::read_to_string(&outside).expect("outside"), "secret");
    }

    #[test]
    fn transcript_is_written_atomically_with_private_permissions() {
        let dir = TestDir::new("transcript");
        let store = ThreadStore::open(&dir.path().join("threads.sqlite3")).expect("open");
        store
            .create_thread(&new_thread("th_t", "/p", "claude", 1))
            .expect("create");
        let path = store
            .write_transcript("th_t", "first version")
            .expect("write");
        assert_eq!(
            path,
            dir.path()
                .join("threads")
                .join("th_t")
                .join("transcript.md")
        );
        assert_eq!(fs::read_to_string(&path).expect("read"), "first version");
        assert_eq!(
            store
                .transcript_path("th_t")
                .expect("valid thread id")
                .as_deref(),
            Some(path.as_path())
        );
        for invalid in ["", ".", "..", "../escape", "a/b", "a\\b", "a\0b"] {
            assert!(
                store.transcript_path(invalid).is_err(),
                "thread id {invalid:?} must be rejected"
            );
        }
        // Rewriting replaces the old contents and leaves no temp file behind.
        store
            .write_transcript("th_t", "second version")
            .expect("rewrite");
        assert_eq!(fs::read_to_string(&path).expect("read"), "second version");
        let leftovers: Vec<_> = fs::read_dir(path.parent().expect("parent"))
            .expect("read dir")
            .filter_map(Result::ok)
            .map(|entry| entry.file_name().to_string_lossy().into_owned())
            .filter(|name| name.starts_with(".transcript.md.tmp"))
            .collect();
        assert!(leftovers.is_empty(), "temp files left: {leftovers:?}");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = fs::metadata(&path).expect("metadata").permissions().mode() & 0o777;
            assert_eq!(mode, 0o600);
            let dir_mode = fs::metadata(path.parent().expect("parent"))
                .expect("metadata")
                .permissions()
                .mode()
                & 0o777;
            assert_eq!(dir_mode, 0o700);
        }
        assert!(store.write_transcript("../escape", "bad").is_err());
    }

    #[cfg(unix)]
    #[test]
    fn symlinks_are_refused_for_the_state_dir_sidecars_and_threads_root() {
        use std::os::unix::fs::symlink;

        // A symlinked state directory (database parent) is rejected.
        let dir = TestDir::new("state-symlink");
        let outside = dir.path().join("outside");
        fs::create_dir_all(&outside).expect("outside dir");
        let state_link = dir.path().join("state");
        symlink(&outside, &state_link).expect("state symlink");
        let error = ThreadStore::open(&state_link.join("threads.sqlite3"))
            .expect_err("state dir symlink refused");
        assert!(format!("{error:#}").contains("symlink"), "{error:#}");
        assert!(
            !outside.join("threads.sqlite3").exists(),
            "nothing was written through the symlink"
        );

        // Both WAL sidecars reject symlinks at open.
        for suffix in ["-wal", "-shm"] {
            let dir = TestDir::new("sidecar-symlink");
            let path = dir.path().join("threads.sqlite3");
            {
                let _store = ThreadStore::open(&path).expect("initial open");
            }
            let sidecar = sidecar_path(&path, suffix);
            if sidecar.exists() {
                fs::remove_file(&sidecar).expect("remove sidecar");
            }
            let outside_file = dir.path().join("outside");
            fs::write(&outside_file, b"secret").expect("outside file");
            symlink(&outside_file, &sidecar).expect("sidecar symlink");
            let error = ThreadStore::open(&path).expect_err("sidecar symlink refused");
            assert!(format!("{error:#}").contains("symlink"), "{error:#}");
            assert_eq!(
                fs::read_to_string(&outside_file).expect("outside"),
                "secret",
                "the symlink target is untouched"
            );
        }

        // A symlinked `threads/` root is rejected by delete and transcript.
        let dir = TestDir::new("threads-root-symlink");
        let path = dir.path().join("threads.sqlite3");
        let store = ThreadStore::open(&path).expect("open");
        store
            .create_thread(&new_thread("th_r", "/p", "claude", 1))
            .expect("create");
        let outside_dir = dir.path().join("outside-threads");
        fs::create_dir_all(&outside_dir).expect("outside dir");
        fs::write(outside_dir.join("keep"), b"keep").expect("keep file");
        symlink(&outside_dir, dir.path().join("threads")).expect("threads symlink");
        let error = store
            .delete_thread("th_r")
            .expect_err("threads root symlink refused");
        assert!(format!("{error:#}").contains("symlink"), "{error:#}");
        assert!(
            store.get_thread("th_r").expect("get").is_some(),
            "the row survives a refused spillover delete"
        );
        assert!(outside_dir.join("keep").exists());
        let error = store
            .write_transcript("th_r", "text")
            .expect_err("threads root symlink refused");
        assert!(format!("{error:#}").contains("symlink"), "{error:#}");
    }

    #[test]
    fn an_unsupported_user_version_is_quarantined() {
        let dir = TestDir::new("bad-version");
        let path = dir.path().join("threads.sqlite3");
        {
            let conn = Connection::open(&path).expect("create sqlite");
            conn.pragma_update(None, "user_version", 99)
                .expect("set unsupported version");
        }
        let store = ThreadStore::open(&path).expect("quarantines and recreates");
        store
            .create_thread(&new_thread("th_v", "/p", "claude", 1))
            .expect("usable after quarantine");
        let version: i64 = store
            .lock()
            .expect("lock")
            .query_row("PRAGMA user_version", [], |row| row.get(0))
            .expect("version");
        assert_eq!(version, SCHEMA_VERSION);
        let entries: Vec<String> = fs::read_dir(dir.path())
            .expect("read dir")
            .filter_map(Result::ok)
            .map(|entry| entry.file_name().to_string_lossy().into_owned())
            .collect();
        assert!(
            entries
                .iter()
                .any(|name| name.starts_with("threads.sqlite3.corrupt-")),
            "expected a quarantine file, got {entries:?}"
        );
    }

    #[test]
    fn orphaned_turn_recovery_rolls_back_empty_and_finalizes_running_without_sync() {
        let store = ThreadStore::open_in_memory().expect("open");
        store
            .create_thread(&new_thread("th_rec", "/p", "claude", 1))
            .expect("create");
        let mut binding = Binding::empty("claude", 1);
        binding.acp_session_id = Some("ses_rec".to_string());
        binding.last_synced_turn = 0;
        store.upsert_binding("th_rec", &binding).expect("binding");
        store
            .insert_turn(&turn("th_rec", 1, "claude", 10))
            .expect("turn 1");
        let mut turn2 = turn("th_rec", 2, "claude", 20);
        turn2.status = "running".to_string();
        store.insert_turn(&turn2).expect("turn 2");
        store
            .append_event(&NewThreadEvent {
                thread_id: "th_rec".to_string(),
                turn_no: 2,
                agent: "claude".to_string(),
                model: None,
                kind: crate::store::EventKind::AgentNotification.as_i64(),
                message: json!({
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {
                        "sessionId": "ses_rec",
                        "update": {
                            "sessionUpdate": "agent_message_chunk",
                            "content": {"type": "text", "text": "partial"},
                        },
                    },
                })
                .to_string(),
                ts_ms: 25,
            })
            .expect("event");
        store.recover_orphaned_turns(500).expect("recover");
        let thread = store.get_thread("th_rec").expect("get").expect("thread");
        assert_eq!(thread.turn_seq, 2);
        assert_eq!(thread.running_turn, None);
        let turns = store.get_turns_range("th_rec", 1, 2).expect("turns");
        assert_eq!(turns.len(), 1, "empty turn 1 rolled back");
        assert_eq!(turns[0].turn_no, 2);
        assert_eq!(turns[0].status, "error");
        let summary = turns[0].summary_json.as_deref().unwrap_or("");
        assert!(summary.contains("service restarted while turn was running"));
        assert!(summary.contains("partial"));
        let bindings = store.get_bindings("th_rec").expect("bindings");
        assert_eq!(
            bindings[0].last_synced_turn, 0,
            "recovery must not advance last_synced_turn"
        );
        let events = store.read_events("th_rec", 0, 0).expect("events");
        assert!(events
            .events
            .iter()
            .any(|event| event.message.contains("_ade/thread_turn_end")));
    }

    #[test]
    fn promote_thread_is_atomic_on_failure() {
        let store = ThreadStore::open_in_memory().expect("open");
        let thread = new_thread("th_promote_atomic", "/p", "claude", 1);
        let binding = Binding::empty("claude", 1);
        let make_turn = |turn_no: i64| PromotedTurn {
            turn_no,
            agent: "claude".to_string(),
            model: None,
            thinking: None,
            acp_session_id: Some("ses_p".to_string()),
            status: "completed".to_string(),
            user_json: "[]".to_string(),
            handoff_json: None,
            summary_json: "{}".to_string(),
            started_ms: 10,
            finished_ms: 20,
            events: vec![PromotedEvent {
                kind: 5,
                message: "{}".to_string(),
                ts_ms: 10,
            }],
        };
        let duplicate = vec![make_turn(1), make_turn(1)];
        assert!(store.promote_thread(&thread, &binding, &duplicate).is_err());
        assert!(
            store
                .get_thread("th_promote_atomic")
                .expect("get")
                .is_none(),
            "the failed promote transaction leaves no thread row"
        );
        assert!(store
            .get_bindings("th_promote_atomic")
            .expect("bindings")
            .is_empty());
        assert!(store
            .read_events("th_promote_atomic", 0, 0)
            .expect("events")
            .events
            .is_empty());
        let valid = vec![PromotedEvent {
            kind: 5,
            message: "{}".to_string(),
            ts_ms: 10,
        }];
        let one = vec![PromotedTurn {
            events: valid,
            ..make_turn(1)
        }];
        store
            .promote_thread(&thread, &binding, &one)
            .expect("valid promote");
        let loaded = store
            .get_thread("th_promote_atomic")
            .expect("get")
            .expect("thread");
        assert_eq!(loaded.turn_seq, 1);
    }

    impl Thread {
        /// Test helper for the created/updated pair.
        fn version_fields(&self) -> (i64, i64) {
            (self.created_at, self.updated_at)
        }
    }
}
