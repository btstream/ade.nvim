//! Shared threads hub (PROTOCOL.md section 22).
//!
//! Active thread state, bindings and prepared/active turn slots live in memory
//! in the hub task. Every SQLite read/write and spillover file write goes
//! through an ordered blocking worker thread; results return over an mpsc
//! channel so the hub reactor never blocks on disk I/O.

use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::mpsc::{self, Sender};
use std::sync::Arc;
use std::thread::JoinHandle;
use std::time::Duration;

use serde_json::{json, Map, Value};
use tokio::sync::mpsc::UnboundedSender;
use tokio::time::Instant;

use crate::handoff::{self, HandoffInput, HandoffMeta, TurnSummary};
use crate::protocol::{
    failure, success, INVALID_PARAMS, NOT_ATTACHED, THREAD_INVALID, THREAD_LEADS_TEAM,
    THREAD_RUNNING, THREAD_SESSION_CONFLICT, THREAD_SLOT_MISSING, THREAD_STORAGE_ERROR,
    THREAD_UNKNOWN, UNKNOWN_INSTANCE,
};
use crate::relay::FrontendRequest;
use crate::store::EventKind;
use crate::thread_store::{
    Binding, NewThread, NewThreadEvent, NewTurn, PromotedEvent, PromotedTurn, Thread, ThreadEvents,
    ThreadStore, TurnRecord,
};

use super::{now_ms, Hub};

const DEFAULT_LIST_LIMIT: usize = 200;
const MAX_LIST_LIMIT: usize = 1000;
const OPEN_RESPONSE_CAP: usize = 32 * 1024 * 1024;
const DEFAULT_SLOT_TIMEOUT_MS: u64 = 15_000;

type CreateParams = (
    String,
    String,
    Option<String>,
    Option<String>,
    Option<String>,
    Option<String>,
);
type ListParams = (Option<String>, usize, Option<String>);
type SelectParams = (
    String,
    String,
    Option<String>,
    Option<String>,
    Option<String>,
);
type BindParams = (String, String, String, String, bool);
type PrepareParams = (
    String,
    String,
    String,
    String,
    Option<String>,
    Option<String>,
    Vec<Value>,
    bool,
    usize,
);

/// Default `thread.event` / `thread.updated` subscriptions: one thread per
/// connection (`thread.open` replaces the previous one).
#[derive(Default)]
struct Subscriptions {
    by_conn: HashMap<u64, String>,
}

impl Subscriptions {
    fn subscribe(&mut self, conn: u64, thread_id: &str) {
        self.by_conn.insert(conn, thread_id.to_string());
    }

    fn unsubscribe(&mut self, conn: u64, thread_id: &str) {
        if self.by_conn.get(&conn).is_some_and(|id| id == thread_id) {
            self.by_conn.remove(&conn);
        }
    }

    fn remove_conn(&mut self, conn: u64) {
        self.by_conn.remove(&conn);
    }

    fn remove_thread(&mut self, thread_id: &str) {
        self.by_conn.retain(|_, id| id != thread_id);
    }

    fn subscribers(&self, thread_id: &str, exclude: Option<u64>) -> Vec<u64> {
        self.by_conn
            .iter()
            .filter(|(conn, id)| id.as_str() == thread_id && Some(**conn) != exclude)
            .map(|(conn, _)| *conn)
            .collect()
    }

    fn all_subscribers(&self, thread_id: &str) -> Vec<u64> {
        self.by_conn
            .iter()
            .filter(|(_, id)| id.as_str() == thread_id)
            .map(|(conn, _)| *conn)
            .collect()
    }
}

#[derive(Clone)]
struct PreparedSlot {
    thread_id: String,
    turn_no: i64,
    conn_id: u64,
    agent: String,
    model: Option<String>,
    thinking: Option<String>,
    user_blocks: Vec<Value>,
    handoff: Option<HandoffMeta>,
    expires_at: Instant,
}

struct PreparingState {
    aborted: bool,
}

struct ActiveTurn {
    thread_id: String,
    turn_no: i64,
    conn_id: u64,
    agent: String,
    model: Option<String>,
    acp_session_id: String,
    agent_id: Option<u64>,
    user_blocks: Vec<Value>,
    updates: Vec<Value>,
    agent_events: usize,
}

type ThreadJob = Box<dyn FnOnce(&ThreadStore) -> Option<ThreadResult> + Send + 'static>;

struct ThreadWorker {
    sender: Option<Sender<ThreadJob>>,
    handle: Option<JoinHandle<()>>,
    pending: Arc<AtomicUsize>,
}

impl ThreadWorker {
    fn start(store: Arc<ThreadStore>, result_sender: UnboundedSender<ThreadResult>) -> Self {
        let pending = Arc::new(AtomicUsize::new(0));
        let pending_thread = Arc::clone(&pending);
        let (sender, receiver) = mpsc::channel::<ThreadJob>();
        let spawned = std::thread::Builder::new()
            .name("ade-thread-store".to_string())
            .spawn(move || {
                while let Ok(job) = receiver.recv() {
                    let result = job(&store);
                    pending_thread.fetch_sub(1, Ordering::SeqCst);
                    let _ = match result {
                        Some(result) => result_sender.send(result),
                        None => result_sender.send(ThreadResult::Progress),
                    };
                }
            });
        match spawned {
            Ok(handle) => Self {
                sender: Some(sender),
                handle: Some(handle),
                pending,
            },
            Err(error) => {
                crate::svc_log!("nvim_ade_server: cannot start the thread store worker: {error}");
                Self {
                    sender: None,
                    handle: None,
                    pending,
                }
            }
        }
    }

    fn pending(&self) -> usize {
        self.pending.load(Ordering::SeqCst)
    }
}

impl Drop for ThreadWorker {
    fn drop(&mut self) {
        self.sender.take();
        if let Some(handle) = self.handle.take() {
            let _ = handle.join();
        }
    }
}

/// One result sent back from the thread worker to the hub task.
pub(crate) enum ThreadResult {
    Progress,
    Opened {
        conn: u64,
        id: Value,
        thread_id: String,
        result: Result<ThreadEvents, String>,
    },
    Prepared {
        conn: u64,
        id: Value,
        prepared: PreparedResponse,
    },
    Deleted {
        conn: u64,
        id: Value,
        thread_id: String,
        result: Result<(), String>,
    },
    Promoted {
        conn: u64,
        id: Value,
        thread_id: String,
        result: Result<(), (i64, String)>,
    },
    EventAppended {
        thread_id: String,
        event: Value,
        exclude_conn: Option<u64>,
    },
    PromoteImported {
        conn: u64,
        id: Value,
        request: PromoteRequest,
        result: Result<Vec<ParsedTurn>, (i64, String)>,
    },
}

pub(crate) struct PreparedResponse {
    pub thread_id: String,
    pub instance: String,
    pub acp_session_id: String,
    pub agent: String,
    pub model: Option<String>,
    pub thinking: Option<String>,
    pub user_blocks: Vec<Value>,
    pub turn_no: i64,
    pub result: Result<(Vec<Value>, Option<HandoffMeta>), (i64, String)>,
}

pub(crate) struct PromoteRequest {
    pub cwd: String,
    pub agent: String,
    pub acp_session_id: String,
    pub instance: Option<String>,
    pub title: Option<String>,
    pub model: Option<String>,
}

#[derive(Debug, Clone)]
pub(crate) struct ParsedTurn {
    agent: String,
    model: Option<String>,
    session_id: Option<String>,
    user_blocks: Vec<Value>,
    updates: Vec<Value>,
    status: String,
    error: Option<String>,
    started_ms: i64,
    finished_ms: Option<i64>,
}

/// All in-memory shared-thread state owned by the hub.
pub(crate) struct Threads {
    threads: HashMap<String, Thread>,
    bindings: HashMap<String, Vec<Binding>>,
    /// `(instance, acp_session_id)` -> `(thread_id, agent)` for live bindings.
    live_bindings: HashMap<(String, String), (String, String)>,
    /// `(thread_id, agent)` -> `(instance, acp_session_id)` reverse index.
    live_by_thread: HashMap<(String, String), (String, String)>,
    prepared: HashMap<(String, String), PreparedSlot>,
    preparing: HashMap<(String, i64), PreparingState>,
    active: HashMap<(String, String), ActiveTurn>,
    deleting: HashSet<String>,
    subscriptions: Subscriptions,
    worker: Option<ThreadWorker>,
}

impl Threads {
    pub(crate) fn new() -> Self {
        Self {
            threads: HashMap::new(),
            bindings: HashMap::new(),
            live_bindings: HashMap::new(),
            live_by_thread: HashMap::new(),
            prepared: HashMap::new(),
            preparing: HashMap::new(),
            active: HashMap::new(),
            deleting: HashSet::new(),
            subscriptions: Subscriptions::default(),
            worker: None,
        }
    }

    /// Load persisted threads/bindings off the reactor thread and start the
    /// ordered SQLite worker.
    pub(crate) async fn init(
        &mut self,
        store: Arc<ThreadStore>,
        result_sender: UnboundedSender<ThreadResult>,
    ) {
        let load_store = Arc::clone(&store);
        let now = now_ms() as i64;
        let loaded = tokio::task::spawn_blocking(move || {
            load_store.recover_orphaned_turns(now)?;
            let threads = load_store.get_all_threads()?;
            let bindings = load_store.get_all_bindings()?;
            Ok::<_, anyhow::Error>((threads, bindings))
        })
        .await;
        match loaded {
            Ok(Ok((threads, bindings))) => {
                for thread in threads {
                    self.threads.insert(thread.thread_id.clone(), thread);
                }
                for (thread_id, binding) in bindings {
                    let list = self.bindings.entry(thread_id).or_default();
                    list.push(binding);
                }
                for list in self.bindings.values_mut() {
                    list.sort_by(|left, right| left.agent.cmp(&right.agent));
                }
            }
            Ok(Err(error)) => {
                crate::svc_log!("nvim_ade_server: cannot load shared threads: {error:#}");
            }
            Err(error) => {
                crate::svc_log!("nvim_ade_server: shared thread load task failed: {error}");
            }
        }
        self.worker = Some(ThreadWorker::start(store, result_sender));
    }

    fn enqueue<F>(&mut self, job: F)
    where
        F: FnOnce(&ThreadStore) -> Option<ThreadResult> + Send + 'static,
    {
        let Some(worker) = &self.worker else {
            crate::svc_log!("nvim_ade_server: thread worker is not running; dropping job");
            return;
        };
        let Some(sender) = &worker.sender else {
            return;
        };
        worker.pending.fetch_add(1, Ordering::SeqCst);
        if sender.send(Box::new(job)).is_err() {
            worker.pending.fetch_sub(1, Ordering::SeqCst);
            crate::svc_log!("nvim_ade_server: thread worker is gone; dropping job");
        }
    }

    fn pending(&self) -> usize {
        self.worker.as_ref().map(ThreadWorker::pending).unwrap_or(0)
    }

    pub(crate) fn busy(&self) -> bool {
        !self.active.is_empty()
            || !self.prepared.is_empty()
            || !self.preparing.is_empty()
            || self.pending() > 0
    }

    pub(crate) fn next_deadline(&self) -> Instant {
        self.prepared
            .values()
            .map(|slot| slot.expires_at)
            .min()
            .unwrap_or_else(|| Instant::now() + Duration::from_secs(3600))
    }

    fn thread(&self, thread_id: &str) -> Option<&Thread> {
        self.threads.get(thread_id)
    }

    fn thread_mut(&mut self, thread_id: &str) -> Option<&mut Thread> {
        self.threads.get_mut(thread_id)
    }

    fn put_thread(&mut self, thread: Thread) {
        self.threads.insert(thread.thread_id.clone(), thread);
    }

    fn remove_thread(&mut self, thread_id: &str) -> Option<Thread> {
        self.bindings.remove(thread_id);
        self.threads.remove(thread_id)
    }

    fn bindings(&self, thread_id: &str) -> Vec<Binding> {
        let mut list = self.bindings.get(thread_id).cloned().unwrap_or_default();
        list.sort_by(|left, right| left.agent.cmp(&right.agent));
        list
    }

    fn binding(&self, thread_id: &str, agent: &str) -> Option<Binding> {
        self.bindings
            .get(thread_id)
            .and_then(|list| list.iter().find(|binding| binding.agent == agent).cloned())
    }

    fn put_binding(&mut self, thread_id: &str, binding: Binding) {
        let list = self.bindings.entry(thread_id.to_string()).or_default();
        if let Some(existing) = list
            .iter_mut()
            .find(|existing| existing.agent == binding.agent)
        {
            *existing = binding;
        } else {
            list.push(binding);
        }
        list.sort_by(|left, right| left.agent.cmp(&right.agent));
    }

    fn set_live_binding(&mut self, thread_id: &str, agent: &str, instance: &str, session: &str) {
        let reverse_key = (thread_id.to_string(), agent.to_string());
        if let Some((old_instance, old_session)) = self.live_by_thread.get(&reverse_key).cloned() {
            if old_instance != instance || old_session != session {
                self.live_bindings.remove(&(old_instance, old_session));
            }
        }
        self.live_bindings.insert(
            (instance.to_string(), session.to_string()),
            (thread_id.to_string(), agent.to_string()),
        );
        self.live_by_thread
            .insert(reverse_key, (instance.to_string(), session.to_string()));
    }

    fn remove_thread_from_live(&mut self, thread_id: &str) {
        self.live_bindings
            .retain(|_, (owner, _)| owner != thread_id);
        self.live_by_thread
            .retain(|(owner, _), _| owner != thread_id);
    }

    fn remove_instance_from_live(&mut self, instance_id: &str) {
        self.live_bindings
            .retain(|(owner, _), _| owner != instance_id);
        self.live_by_thread
            .retain(|_, (owner, _)| owner != instance_id);
    }

    fn instance_threads(&self, instance_id: &str) -> Vec<String> {
        let mut set = HashSet::new();
        for ((instance, _), (thread_id, _)) in &self.live_bindings {
            if instance == instance_id {
                set.insert(thread_id.clone());
            }
        }
        for (key, slot) in &self.prepared {
            if key.0 == instance_id {
                set.insert(slot.thread_id.clone());
            }
        }
        for (key, turn) in &self.active {
            if key.0 == instance_id {
                set.insert(turn.thread_id.clone());
            }
        }
        let mut ids: Vec<String> = set.into_iter().collect();
        ids.sort();
        ids
    }
}

fn thread_json(thread: &Thread) -> Value {
    serde_json::to_value(thread).unwrap_or(Value::Null)
}

fn binding_json(binding: &Binding) -> Value {
    serde_json::to_value(binding).unwrap_or(Value::Null)
}

fn slot_timeout_ms() -> u64 {
    std::env::var("NVIM_ADE_SERVER_THREAD_SLOT_TIMEOUT_MS")
        .ok()
        .and_then(|value| value.trim().parse::<u64>().ok())
        .filter(|value| *value > 0)
        .unwrap_or(DEFAULT_SLOT_TIMEOUT_MS)
}

fn optional_string(object: &Map<String, Value>, field: &str) -> Result<Option<String>, String> {
    match object.get(field) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(value)) => Ok(Some(value.clone())),
        Some(_) => Err(format!("{field} must be a string")),
    }
}

fn required_string_field(object: &Map<String, Value>, field: &str) -> Result<String, String> {
    object
        .get(field)
        .and_then(Value::as_str)
        .filter(|value| !value.is_empty())
        .map(str::to_string)
        .ok_or_else(|| format!("{field} must be a non-empty string"))
}

fn optional_bool(object: &Map<String, Value>, field: &str) -> Result<Option<bool>, String> {
    match object.get(field) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::Bool(value)) => Ok(Some(*value)),
        Some(_) => Err(format!("{field} must be a boolean")),
    }
}

fn optional_non_negative(object: &Map<String, Value>, field: &str) -> Result<Option<u64>, String> {
    match object.get(field) {
        None | Some(Value::Null) => Ok(None),
        Some(value) => value
            .as_u64()
            .map(Some)
            .ok_or_else(|| format!("{field} must be a non-negative integer")),
    }
}

fn encode_cursor(updated_at: i64, thread_id: &str) -> String {
    serde_json::to_string(&(updated_at, thread_id)).unwrap_or_default()
}

fn parse_cursor(cursor: &str) -> Result<(i64, String), String> {
    serde_json::from_str::<(i64, String)>(cursor).map_err(|_| "invalid cursor".to_string())
}

fn generate_thread_id(existing: &HashMap<String, Thread>) -> String {
    loop {
        let value: u64 = std::random::random(..);
        let candidate = format!("th_{value:016x}");
        if !existing.contains_key(&candidate) {
            return candidate;
        }
    }
}

fn summary_from_record(record: &TurnRecord) -> TurnSummary {
    if let Some(json) = &record.summary_json {
        if let Ok(summary) = serde_json::from_str::<TurnSummary>(json) {
            return summary;
        }
    }
    let blocks: Vec<Value> = serde_json::from_str(&record.user_json).unwrap_or_default();
    let mut summary = handoff::summarize_turn(
        &record.agent,
        record.model.as_deref(),
        &blocks,
        &[],
        &record.status,
        None,
    );
    if summary.status.is_empty() {
        summary.status = record.status.clone();
    }
    summary
}

fn turn_end_notification(
    session_id: &str,
    thread_id: &str,
    turn_no: i64,
    status: &str,
    error: Option<&str>,
) -> String {
    let mut params = Map::new();
    params.insert("sessionId".to_string(), json!(session_id));
    params.insert("thread_id".to_string(), json!(thread_id));
    params.insert("turn_no".to_string(), json!(turn_no));
    params.insert("status".to_string(), json!(status));
    if let Some(error) = error {
        params.insert("error".to_string(), json!(error));
    }
    json!({
        "jsonrpc": "2.0",
        "method": "_ade/thread_turn_end",
        "params": params,
    })
    .to_string()
}

fn turn_start_notification(
    session_id: &str,
    thread_id: &str,
    turn_no: i64,
    agent: &str,
    model: Option<&str>,
    thinking: Option<&str>,
    handoff: Option<&HandoffMeta>,
) -> String {
    let mut params = Map::new();
    params.insert("sessionId".to_string(), json!(session_id));
    params.insert("thread_id".to_string(), json!(thread_id));
    params.insert("turn_no".to_string(), json!(turn_no));
    params.insert("agent".to_string(), json!(agent));
    if let Some(model) = model {
        params.insert("model".to_string(), json!(model));
    }
    if let Some(thinking) = thinking {
        params.insert("thinking".to_string(), json!(thinking));
    }
    if let Some(handoff) = handoff {
        params.insert("handoff".to_string(), json!(handoff));
    }
    json!({
        "jsonrpc": "2.0",
        "method": "_ade/thread_turn_start",
        "params": params,
    })
    .to_string()
}

fn user_chunk_notification(session_id: &str, turn_no: i64, index: usize, block: &Value) -> String {
    json!({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": {
            "sessionId": session_id,
            "update": {
                "sessionUpdate": "user_message_chunk",
                "messageId": format!("ade-thread-{turn_no}-{index}"),
                "content": block,
            },
        },
    })
    .to_string()
}

fn parse_seed_user_blocks(object: &Map<String, Value>) -> Result<Vec<Value>, (i64, String)> {
    let field = object
        .get("user_blocks")
        .or_else(|| object.get("userBlocks"))
        .or_else(|| object.get("prompt"))
        .or_else(|| object.get("user"));
    match field {
        Some(Value::Array(items)) => Ok(items.clone()),
        Some(Value::String(text)) => Ok(vec![json!({ "type": "text", "text": text })]),
        Some(Value::Null) | None => Ok(Vec::new()),
        Some(_) => Err((
            INVALID_PARAMS,
            "seed turn user_blocks must be blocks or a string".to_string(),
        )),
    }
}

fn parse_seed_updates(object: &Map<String, Value>) -> Vec<Value> {
    let mut updates = Vec::new();
    for field in ["updates", "session_updates", "sessionUpdates", "events"] {
        if let Some(items) = object.get(field).and_then(Value::as_array) {
            for item in items {
                if let Some(update) = item
                    .get("params")
                    .and_then(|params| params.get("update"))
                    .or_else(|| item.get("update"))
                    .filter(|update| update.get("sessionUpdate").is_some())
                {
                    updates.push(update.clone());
                } else if item.get("sessionUpdate").is_some() {
                    updates.push(item.clone());
                } else if item.get("type").is_some() && item.get("text").is_some() {
                    updates.push(json!({
                        "sessionUpdate": "agent_message_chunk",
                        "content": item.clone(),
                    }));
                } else if let Some(text) = item.as_str() {
                    updates.push(json!({
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": text},
                    }));
                }
            }
            break;
        }
    }
    if updates.is_empty() {
        if let Some(text) = object
            .get("assistant_text")
            .or_else(|| object.get("assistantText"))
            .or_else(|| object.get("assistant"))
            .or_else(|| object.get("reply"))
            .and_then(Value::as_str)
        {
            if !text.is_empty() {
                updates.push(json!({
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": text},
                }));
            }
        }
    }
    if let Some(plan) = object.get("plan").and_then(Value::as_array) {
        updates.push(json!({"sessionUpdate": "plan", "entries": plan}));
    }
    updates
}

fn parse_seed_turns(
    seed: &Value,
    default_agent: &str,
    default_model: Option<&str>,
    now: i64,
) -> Result<Vec<ParsedTurn>, (i64, String)> {
    let items = seed
        .as_array()
        .ok_or_else(|| (INVALID_PARAMS, "seed_turns must be an array".to_string()))?;
    let mut turns = Vec::with_capacity(items.len());
    for (index, item) in items.iter().enumerate() {
        let object = item.as_object().ok_or_else(|| {
            (
                INVALID_PARAMS,
                format!("seed_turns[{index}] must be an object"),
            )
        })?;
        let agent = object
            .get("agent")
            .and_then(Value::as_str)
            .filter(|value| !value.is_empty())
            .unwrap_or(default_agent)
            .to_string();
        let model = object
            .get("model")
            .and_then(Value::as_str)
            .map(str::to_string)
            .or_else(|| default_model.map(str::to_string));
        let status = object
            .get("status")
            .and_then(Value::as_str)
            .unwrap_or("completed")
            .to_string();
        let error = object
            .get("error")
            .and_then(Value::as_str)
            .map(str::to_string);
        let user_blocks = parse_seed_user_blocks(object)?;
        let updates = parse_seed_updates(object);
        let started_ms = object
            .get("started_ms")
            .and_then(Value::as_i64)
            .unwrap_or(now + index as i64);
        let finished_ms = object
            .get("finished_ms")
            .and_then(Value::as_i64)
            .or_else(|| object.get("finished_at").and_then(Value::as_i64));
        let session_id = object
            .get("acp_session_id")
            .or_else(|| object.get("sessionId"))
            .and_then(Value::as_str)
            .map(str::to_string);
        turns.push(ParsedTurn {
            agent,
            model,
            session_id,
            user_blocks,
            updates,
            status,
            error,
            started_ms,
            finished_ms,
        });
    }
    Ok(turns)
}

fn parse_replay_turns(
    events: &[crate::store::Event],
    agent: &str,
    model: Option<&str>,
) -> Vec<ParsedTurn> {
    let mut turns: Vec<ParsedTurn> = Vec::new();
    for event in events {
        let value: Value = serde_json::from_str(&event.message).unwrap_or(Value::Null);
        match event.kind {
            EventKind::Synthetic => {
                if let Some(blocks) = value.get("blocks").and_then(Value::as_array) {
                    turns.push(ParsedTurn {
                        agent: agent.to_string(),
                        model: model.map(str::to_string),
                        session_id: event.session_id.clone(),
                        user_blocks: blocks.clone(),
                        updates: Vec::new(),
                        status: "completed".to_string(),
                        error: None,
                        started_ms: event.ts_ms,
                        finished_ms: None,
                    });
                }
            }
            EventKind::AgentNotification => {
                let notification = value;
                if notification.get("method").and_then(Value::as_str) != Some("session/update") {
                    continue;
                }
                let Some(update) = notification
                    .get("params")
                    .and_then(|params| params.get("update"))
                    .filter(|update| {
                        update.get("sessionUpdate").and_then(Value::as_str)
                            != Some("user_message_chunk")
                    })
                else {
                    continue;
                };
                if let Some(last) = turns.last_mut() {
                    last.updates.push(update.clone());
                    last.finished_ms = Some(event.ts_ms);
                }
            }
            _ => {}
        }
    }
    turns
}

struct ThreadEventSpec<'a> {
    thread_id: &'a str,
    turn_no: i64,
    agent: &'a str,
    model: Option<&'a str>,
    kind: i64,
    message: String,
    ts_ms: i64,
    exclude_conn: Option<u64>,
}

impl Hub {
    /// Dispatch `thread.*` requests (PROTOCOL.md 22).
    pub(crate) fn handle_thread_method(
        &mut self,
        conn: u64,
        method: &str,
        params: &Value,
        id: &Value,
    ) {
        match method {
            "thread.create" => self.thread_create(conn, id, params),
            "thread.list" => self.thread_list(conn, id, params),
            "thread.open" => self.thread_open(conn, id, params),
            "thread.close" => self.thread_close(conn, id, params),
            "thread.select_target" => self.thread_select_target(conn, id, params),
            "thread.bind_session" => self.thread_bind_session(conn, id, params),
            "thread.prepare_turn" => self.thread_prepare_turn(conn, id, params),
            "thread.abort_prepared" => self.thread_abort_prepared(conn, id, params),
            "thread.promote" => self.thread_promote(conn, id, params),
            "thread.rename" => self.thread_rename(conn, id, params),
            "thread.delete" => self.thread_delete(conn, id, params),
            _ => self.send_to(
                conn,
                &failure(id, crate::protocol::METHOD_NOT_FOUND, "method not found"),
            ),
        }
    }

    fn thread_create(&mut self, conn: u64, id: &Value, params: &Value) {
        let Some(object) = params.as_object() else {
            self.send_to(
                conn,
                &failure(id, INVALID_PARAMS, "params must be an object"),
            );
            return;
        };
        let parsed = (|| -> Result<CreateParams, (i64, String)> {
            let cwd = required_string_field(object, "cwd")
                .map_err(|message| (INVALID_PARAMS, message))?;
            if !Path::new(&cwd).is_absolute() {
                return Err((THREAD_INVALID, "cwd must be an absolute path".to_string()));
            }
            let agent = required_string_field(object, "agent")
                .map_err(|message| (INVALID_PARAMS, message))?;
            let model = optional_string(object, "model").map_err(|m| (INVALID_PARAMS, m))?;
            let thinking = optional_string(object, "thinking").map_err(|m| (INVALID_PARAMS, m))?;
            let mode = optional_string(object, "mode").map_err(|m| (INVALID_PARAMS, m))?;
            let title = optional_string(object, "title").map_err(|m| (INVALID_PARAMS, m))?;
            Ok((cwd, agent, model, thinking, mode, title))
        })();
        let (cwd, agent, model, thinking, mode, title) = match parsed {
            Ok(parsed) => parsed,
            Err((code, message)) => {
                self.send_to(conn, &failure(id, code, &message));
                return;
            }
        };
        let now = now_ms();
        let thread_id = generate_thread_id(&self.threads.threads);
        let thread = Thread {
            thread_id: thread_id.clone(),
            cwd,
            title,
            active_agent: agent.clone(),
            active_model: model.clone(),
            active_thinking: thinking.clone(),
            active_mode: mode.clone(),
            turn_seq: 0,
            running_turn: None,
            agents_used: vec![agent.clone()],
            created_at: now as i64,
            updated_at: now as i64,
        };
        let mut binding = Binding::empty(&agent, now as i64);
        binding.acp_session_id = None;
        binding.last_synced_turn = 0;
        binding.last_model = model.clone();
        binding.last_thinking = thinking.clone();
        binding.last_mode = mode.clone();
        self.threads.put_thread(thread.clone());
        self.threads.put_binding(&thread_id, binding.clone());
        let new_thread = NewThread {
            thread_id: thread_id.clone(),
            cwd: thread.cwd.clone(),
            title: thread.title.clone(),
            active_agent: thread.active_agent.clone(),
            active_model: thread.active_model.clone(),
            active_thinking: thread.active_thinking.clone(),
            active_mode: thread.active_mode.clone(),
            created_ms: thread.created_at,
            updated_ms: thread.updated_at,
        };
        let binding_for_job = binding.clone();
        self.threads.enqueue(move |store| {
            if let Err(error) = store.create_thread(&new_thread) {
                crate::svc_log!("nvim_ade_server: cannot create thread: {error:#}");
            }
            if let Err(error) = store.upsert_binding(&new_thread.thread_id, &binding_for_job) {
                crate::svc_log!("nvim_ade_server: cannot save thread binding: {error:#}");
            }
            None
        });
        self.send_to(
            conn,
            &success(
                id,
                json!({
                    "thread": thread_json(&thread),
                    "bindings": [binding_json(&binding)],
                }),
            ),
        );
    }

    fn thread_list(&mut self, conn: u64, id: &Value, params: &Value) {
        let parsed = (|| -> Result<ListParams, (i64, String)> {
            let object = params
                .as_object()
                .ok_or_else(|| (INVALID_PARAMS, "params must be an object".to_string()))?;
            let cwd = optional_string(object, "cwd").map_err(|m| (INVALID_PARAMS, m))?;
            let limit = optional_non_negative(object, "limit")
                .map_err(|m| (INVALID_PARAMS, m))?
                .map(|value| value.clamp(1, MAX_LIST_LIMIT as u64) as usize)
                .unwrap_or(DEFAULT_LIST_LIMIT);
            let cursor = optional_string(object, "cursor").map_err(|m| (INVALID_PARAMS, m))?;
            Ok((cwd, limit, cursor))
        })();
        let (cwd, limit, cursor) = match parsed {
            Ok(parsed) => parsed,
            Err((code, message)) => {
                self.send_to(conn, &failure(id, code, &message));
                return;
            }
        };
        let cursor_value = match cursor {
            Some(cursor) => match parse_cursor(&cursor) {
                Ok(value) => Some(value),
                Err(message) => {
                    self.send_to(conn, &failure(id, INVALID_PARAMS, &message));
                    return;
                }
            },
            None => None,
        };
        let mut threads: Vec<Thread> = self
            .threads
            .threads
            .values()
            .filter(|thread| cwd.as_ref().is_none_or(|cwd| thread.cwd == *cwd))
            .cloned()
            .collect();
        threads.sort_by(|left, right| {
            right
                .updated_at
                .cmp(&left.updated_at)
                .then_with(|| right.thread_id.cmp(&left.thread_id))
        });
        if let Some((cursor_ms, cursor_id)) = cursor_value {
            threads.retain(|thread| {
                thread.updated_at < cursor_ms
                    || (thread.updated_at == cursor_ms && thread.thread_id < cursor_id)
            });
        }
        let next_cursor = if threads.len() > limit {
            threads.truncate(limit);
            threads
                .last()
                .map(|thread| encode_cursor(thread.updated_at, &thread.thread_id))
        } else {
            None
        };
        let list: Vec<Value> = threads.iter().map(thread_json).collect();
        let mut result = Map::new();
        result.insert("threads".to_string(), json!(list));
        if let Some(cursor) = next_cursor {
            result.insert("next_cursor".to_string(), json!(cursor));
        }
        self.send_to(conn, &success(id, Value::Object(result)));
    }

    fn thread_open(&mut self, conn: u64, id: &Value, params: &Value) {
        let parsed = (|| -> Result<(String, i64), (i64, String)> {
            let object = params
                .as_object()
                .ok_or_else(|| (INVALID_PARAMS, "params must be an object".to_string()))?;
            let thread_id =
                required_string_field(object, "thread_id").map_err(|m| (INVALID_PARAMS, m))?;
            let after_seq = optional_non_negative(object, "after_seq")
                .map_err(|m| (INVALID_PARAMS, m))?
                .unwrap_or(0);
            let after_seq = i64::try_from(after_seq)
                .map_err(|_| (INVALID_PARAMS, "after_seq is too large".to_string()))?;
            Ok((thread_id, after_seq))
        })();
        let (thread_id, after_seq) = match parsed {
            Ok(parsed) => parsed,
            Err((code, message)) => {
                self.send_to(conn, &failure(id, code, &message));
                return;
            }
        };
        if self.threads.thread(&thread_id).is_none() {
            self.send_to(conn, &failure(id, THREAD_UNKNOWN, "unknown thread"));
            return;
        }
        let conn_id = conn;
        let request_id = id.clone();
        let thread_id_job = thread_id.clone();
        self.threads.enqueue(move |store| {
            let result = store
                .read_events(&thread_id_job, after_seq, OPEN_RESPONSE_CAP)
                .map_err(|error| format!("{error:#}"));
            Some(ThreadResult::Opened {
                conn: conn_id,
                id: request_id,
                thread_id: thread_id_job,
                result,
            })
        });
    }

    fn thread_close(&mut self, conn: u64, id: &Value, params: &Value) {
        let Some(thread_id) = params.get("thread_id").and_then(Value::as_str) else {
            self.send_to(conn, &failure(id, INVALID_PARAMS, "thread_id is required"));
            return;
        };
        if self.threads.thread(thread_id).is_none() {
            self.send_to(conn, &failure(id, THREAD_UNKNOWN, "unknown thread"));
            return;
        }
        self.threads.subscriptions.unsubscribe(conn, thread_id);
        self.send_to(conn, &success(id, json!({})));
    }

    fn thread_select_target(&mut self, conn: u64, id: &Value, params: &Value) {
        let parsed = (|| -> Result<SelectParams, (i64, String)> {
            let object = params
                .as_object()
                .ok_or_else(|| (INVALID_PARAMS, "params must be an object".to_string()))?;
            let thread_id =
                required_string_field(object, "thread_id").map_err(|m| (INVALID_PARAMS, m))?;
            let agent = required_string_field(object, "agent").map_err(|m| (INVALID_PARAMS, m))?;
            let model = optional_string(object, "model").map_err(|m| (INVALID_PARAMS, m))?;
            let thinking = optional_string(object, "thinking").map_err(|m| (INVALID_PARAMS, m))?;
            let mode = optional_string(object, "mode").map_err(|m| (INVALID_PARAMS, m))?;
            Ok((thread_id, agent, model, thinking, mode))
        })();
        let (thread_id, agent, model, thinking, mode) = match parsed {
            Ok(parsed) => parsed,
            Err((code, message)) => {
                self.send_to(conn, &failure(id, code, &message));
                return;
            }
        };
        let Some(thread) = self.threads.thread(&thread_id).cloned() else {
            self.send_to(conn, &failure(id, THREAD_UNKNOWN, "unknown thread"));
            return;
        };
        if self.threads.deleting.contains(&thread_id) {
            self.send_to(
                conn,
                &failure(id, THREAD_INVALID, "thread is being deleted"),
            );
            return;
        }
        if thread.running_turn.is_some() {
            self.send_to(conn, &failure(id, THREAD_RUNNING, "a turn is running"));
            return;
        }
        if self.thread_leads_live_team(&thread_id) {
            self.send_to(
                conn,
                &failure(
                    id,
                    THREAD_LEADS_TEAM,
                    "the active session leads an active team",
                ),
            );
            return;
        }
        let now = now_ms();
        let mut binding = self
            .threads
            .binding(&thread_id, &agent)
            .unwrap_or_else(|| Binding::empty(&agent, now as i64));
        binding.last_model = model.clone();
        binding.last_thinking = thinking.clone();
        binding.last_mode = mode.clone();
        binding.updated_at = now as i64;
        self.threads.put_binding(&thread_id, binding.clone());
        if let Some(thread) = self.threads.thread_mut(&thread_id) {
            thread.active_agent = agent.clone();
            thread.active_model = model.clone();
            thread.active_thinking = thinking.clone();
            thread.active_mode = mode.clone();
            thread.updated_at = thread.updated_at.max(now as i64);
        }
        let updated_thread = self.threads.thread(&thread_id).cloned().unwrap_or(thread);
        let select_job_thread = thread_id.clone();
        let select_agent = agent.clone();
        let select_model = model.clone();
        let select_thinking = thinking.clone();
        let select_mode = mode.clone();
        let binding_job = binding.clone();
        let updated_at_ms = now as i64;
        self.threads.enqueue(move |store| {
            if let Err(error) = store.select_target(
                &select_job_thread,
                &select_agent,
                select_model.as_deref(),
                select_thinking.as_deref(),
                select_mode.as_deref(),
                updated_at_ms,
            ) {
                crate::svc_log!("nvim_ade_server: cannot select thread target: {error:#}");
            }
            if let Err(error) = store.upsert_binding(&select_job_thread, &binding_job) {
                crate::svc_log!("nvim_ade_server: cannot save thread binding: {error:#}");
            }
            None
        });
        let pending_handoff = if binding.last_synced_turn < updated_thread.turn_seq {
            json!({
                "from_turn": binding.last_synced_turn + 1,
                "to_turn": updated_thread.turn_seq,
                "turn_count": updated_thread.turn_seq - binding.last_synced_turn,
            })
        } else {
            Value::Null
        };
        self.send_to(
            conn,
            &success(
                id,
                json!({
                    "thread": thread_json(&updated_thread),
                    "binding": binding_json(&binding),
                    "pending_handoff": pending_handoff,
                }),
            ),
        );
    }

    fn thread_bind_session(&mut self, conn: u64, id: &Value, params: &Value) {
        let parsed = (|| -> Result<BindParams, (i64, String)> {
            let object = params
                .as_object()
                .ok_or_else(|| (INVALID_PARAMS, "params must be an object".to_string()))?;
            let thread_id =
                required_string_field(object, "thread_id").map_err(|m| (INVALID_PARAMS, m))?;
            let agent = required_string_field(object, "agent").map_err(|m| (INVALID_PARAMS, m))?;
            let instance =
                required_string_field(object, "instance").map_err(|m| (INVALID_PARAMS, m))?;
            let acp_session_id =
                required_string_field(object, "acp_session_id").map_err(|m| (INVALID_PARAMS, m))?;
            let reset_sync = optional_bool(object, "reset_sync")
                .map_err(|m| (INVALID_PARAMS, m))?
                .unwrap_or(false);
            Ok((thread_id, agent, instance, acp_session_id, reset_sync))
        })();
        let (thread_id, agent, instance, acp_session_id, reset_sync) = match parsed {
            Ok(parsed) => parsed,
            Err((code, message)) => {
                self.send_to(conn, &failure(id, code, &message));
                return;
            }
        };
        if self.threads.thread(&thread_id).is_none() {
            self.send_to(conn, &failure(id, THREAD_UNKNOWN, "unknown thread"));
            return;
        }
        if self.threads.deleting.contains(&thread_id) {
            self.send_to(
                conn,
                &failure(id, THREAD_INVALID, "thread is being deleted"),
            );
            return;
        }
        if !self.instances.contains_key(&instance) {
            self.send_to(conn, &failure(id, UNKNOWN_INSTANCE, "unknown instance"));
            return;
        }
        let key = (instance.clone(), acp_session_id.clone());
        if let Some((other_thread, _)) = self.threads.live_bindings.get(&key) {
            if other_thread != &thread_id {
                self.send_to(
                    conn,
                    &failure(
                        id,
                        THREAD_SESSION_CONFLICT,
                        "session is already bound to another active thread",
                    ),
                );
                return;
            }
        }
        let now = now_ms() as i64;
        let mut binding = self
            .threads
            .binding(&thread_id, &agent)
            .unwrap_or_else(|| Binding::empty(&agent, now));
        let same_session = binding.acp_session_id.as_deref() == Some(acp_session_id.as_str());
        if !same_session || reset_sync {
            binding.last_synced_turn = 0;
        }
        binding.acp_session_id = Some(acp_session_id.clone());
        binding.updated_at = now;
        self.threads
            .set_live_binding(&thread_id, &agent, &instance, &acp_session_id);
        self.threads.put_binding(&thread_id, binding.clone());
        if let Some(thread) = self.threads.thread_mut(&thread_id) {
            thread.updated_at = thread.updated_at.max(now);
        }
        let thread_id_job = thread_id.clone();
        let binding_job = binding.clone();
        self.threads.enqueue(move |store| {
            if let Err(error) = store.upsert_binding(&thread_id_job, &binding_job) {
                crate::svc_log!("nvim_ade_server: cannot save thread binding: {error:#}");
            }
            None
        });
        self.send_to(
            conn,
            &success(id, json!({ "binding": binding_json(&binding) })),
        );
    }

    fn thread_prepare_turn(&mut self, conn: u64, id: &Value, params: &Value) {
        let parsed = (|| -> Result<PrepareParams, (i64, String)> {
            let object = params
                .as_object()
                .ok_or_else(|| (INVALID_PARAMS, "params must be an object".to_string()))?;
            let thread_id =
                required_string_field(object, "thread_id").map_err(|m| (INVALID_PARAMS, m))?;
            let agent = required_string_field(object, "agent").map_err(|m| (INVALID_PARAMS, m))?;
            let instance =
                required_string_field(object, "instance").map_err(|m| (INVALID_PARAMS, m))?;
            let acp_session_id =
                required_string_field(object, "acp_session_id").map_err(|m| (INVALID_PARAMS, m))?;
            let model = optional_string(object, "model").map_err(|m| (INVALID_PARAMS, m))?;
            let thinking = optional_string(object, "thinking").map_err(|m| (INVALID_PARAMS, m))?;
            let user_blocks_value = object
                .get("user_blocks")
                .ok_or_else(|| (INVALID_PARAMS, "user_blocks is required".to_string()))?;
            let user_blocks = user_blocks_value
                .as_array()
                .filter(|blocks| !blocks.is_empty())
                .cloned()
                .ok_or_else(|| {
                    (
                        INVALID_PARAMS,
                        "user_blocks must be a non-empty array".to_string(),
                    )
                })?;
            if !user_blocks.iter().all(Value::is_object) {
                return Err((
                    INVALID_PARAMS,
                    "user_blocks must contain objects".to_string(),
                ));
            }
            let supports_resource_link = optional_bool(object, "supports_resource_link")
                .map_err(|m| (INVALID_PARAMS, m))?
                .unwrap_or(false);
            let budget_requested = optional_non_negative(object, "handoff_budget_bytes")
                .map_err(|m| (INVALID_PARAMS, m))?
                .map(|value| value as usize);
            let budget = handoff::clamp_budget(budget_requested);
            Ok((
                thread_id,
                agent,
                instance,
                acp_session_id,
                model,
                thinking,
                user_blocks,
                supports_resource_link,
                budget,
            ))
        })();
        let (
            thread_id,
            agent,
            instance,
            acp_session_id,
            model,
            thinking,
            user_blocks,
            supports_resource_link,
            budget,
        ) = match parsed {
            Ok(parsed) => parsed,
            Err((code, message)) => {
                self.send_to(conn, &failure(id, code, &message));
                return;
            }
        };
        let Some(thread) = self.threads.thread(&thread_id).cloned() else {
            self.send_to(conn, &failure(id, THREAD_UNKNOWN, "unknown thread"));
            return;
        };
        if self.threads.deleting.contains(&thread_id) {
            self.send_to(
                conn,
                &failure(id, THREAD_INVALID, "thread is being deleted"),
            );
            return;
        }
        if thread.running_turn.is_some() {
            self.send_to(conn, &failure(id, THREAD_RUNNING, "a turn is running"));
            return;
        }
        let Some(instance_handle) = self.instances.get(&instance) else {
            self.send_to(conn, &failure(id, UNKNOWN_INSTANCE, "unknown instance"));
            return;
        };
        if !instance_handle.attached.contains(&conn) {
            self.send_to(
                conn,
                &failure(id, NOT_ATTACHED, "connection not attached to the instance"),
            );
            return;
        }
        let session_key = (instance.clone(), acp_session_id.clone());
        if let Some((other_thread, _)) = self.threads.live_bindings.get(&session_key) {
            if other_thread != &thread_id {
                self.send_to(
                    conn,
                    &failure(
                        id,
                        THREAD_SESSION_CONFLICT,
                        "session is already bound to another active thread",
                    ),
                );
                return;
            }
        }
        let now = now_ms();
        let mut binding = self
            .threads
            .binding(&thread_id, &agent)
            .unwrap_or_else(|| Binding::empty(&agent, now as i64));
        let session_changed = binding.acp_session_id.as_deref() != Some(acp_session_id.as_str());
        if binding.acp_session_id.is_none() || session_changed {
            if binding.acp_session_id.is_some() && session_changed {
                binding.last_synced_turn = 0;
            }
            binding.acp_session_id = Some(acp_session_id.clone());
            binding.updated_at = now as i64;
            self.threads.put_binding(&thread_id, binding.clone());
            let binding_job = binding.clone();
            let thread_id_job = thread_id.clone();
            self.threads.enqueue(move |store| {
                if let Err(error) = store.upsert_binding(&thread_id_job, &binding_job) {
                    crate::svc_log!("nvim_ade_server: cannot save thread binding: {error:#}");
                }
                None
            });
        }
        self.threads
            .set_live_binding(&thread_id, &agent, &instance, &acp_session_id);
        let turn_no = thread.turn_seq + 1;
        let handoff_range = if binding.last_synced_turn < thread.turn_seq {
            Some((binding.last_synced_turn + 1, thread.turn_seq))
        } else {
            None
        };
        if let Some(thread) = self.threads.thread_mut(&thread_id) {
            thread.running_turn = Some(turn_no);
        }
        self.threads.preparing.insert(
            (thread_id.clone(), turn_no),
            PreparingState { aborted: false },
        );
        let sanitized_user_blocks = handoff::sanitize_user_blocks(&user_blocks);
        let original_user_blocks = user_blocks;
        let conn_job = conn;
        let id_job = id.clone();
        let thread_id_job = thread_id.clone();
        let instance_job = instance.clone();
        let session_job = acp_session_id.clone();
        let agent_job = agent.clone();
        let model_job = model.clone();
        let thinking_job = thinking.clone();
        let sanitized_job = sanitized_user_blocks.clone();
        let started_ms = now as i64;
        self.threads.enqueue(move |store| {
            let outcome = (|| -> Result<(Vec<Value>, Option<HandoffMeta>), (i64, String)> {
                let (prompt_blocks, handoff) = if let Some((from_turn, to_turn)) = handoff_range {
                    let records = store
                        .get_turns_range(&thread_id_job, 1, to_turn)
                        .map_err(|error| (THREAD_STORAGE_ERROR, format!("{error:#}")))?;
                    let turns: Vec<TurnSummary> = records
                        .iter()
                        .filter(|record| record.turn_no >= from_turn && record.turn_no <= to_turn)
                        .map(summary_from_record)
                        .collect();
                    let all_turns: Vec<TurnSummary> =
                        records.iter().map(summary_from_record).collect();
                    let spill_path = store
                        .transcript_path(&thread_id_job)
                        .map_err(|error| (THREAD_STORAGE_ERROR, format!("{error:#}")))?;
                    let spill_path = if all_turns.is_empty() {
                        None
                    } else {
                        spill_path
                    };
                    let writer = |_path: &Path, contents: &str| -> anyhow::Result<()> {
                        store.write_transcript(&thread_id_job, contents)?;
                        Ok(())
                    };
                    let input = HandoffInput {
                        thread_id: thread_id_job.clone(),
                        from_turn,
                        to_turn,
                        turns,
                        all_turns,
                        user_blocks: original_user_blocks.clone(),
                        budget_bytes: budget,
                        supports_resource_link,
                        spill_path,
                        spillover_writer: Some(&writer),
                    };
                    let (blocks, meta) = handoff::compile_handoff(&input)
                        .map_err(|error| (THREAD_STORAGE_ERROR, format!("{error:#}")))?;
                    (blocks, Some(meta))
                } else {
                    (original_user_blocks.clone(), None)
                };
                let handoff_json = handoff
                    .as_ref()
                    .map(serde_json::to_string)
                    .transpose()
                    .map_err(|error| (THREAD_STORAGE_ERROR, format!("{error:#}")))?;
                let user_json = serde_json::to_string(&sanitized_job)
                    .map_err(|error| (THREAD_STORAGE_ERROR, format!("{error:#}")))?;
                store
                    .insert_turn(&NewTurn {
                        thread_id: thread_id_job.clone(),
                        turn_no,
                        agent: agent_job.clone(),
                        model: model_job.clone(),
                        thinking: thinking_job.clone(),
                        acp_session_id: Some(session_job.clone()),
                        status: "running".to_string(),
                        user_json,
                        handoff_json,
                        started_ms,
                    })
                    .map_err(|error| (THREAD_STORAGE_ERROR, format!("{error:#}")))?;
                Ok((prompt_blocks, handoff))
            })();
            Some(ThreadResult::Prepared {
                conn: conn_job,
                id: id_job,
                prepared: PreparedResponse {
                    thread_id: thread_id_job,
                    instance: instance_job,
                    acp_session_id: session_job,
                    agent: agent_job,
                    model: model_job,
                    thinking: thinking_job,
                    user_blocks: sanitized_job,
                    turn_no,
                    result: outcome,
                },
            })
        });
    }

    fn thread_abort_prepared(&mut self, conn: u64, id: &Value, params: &Value) {
        let parsed = (|| -> Result<(String, i64), (i64, String)> {
            let object = params
                .as_object()
                .ok_or_else(|| (INVALID_PARAMS, "params must be an object".to_string()))?;
            let thread_id =
                required_string_field(object, "thread_id").map_err(|m| (INVALID_PARAMS, m))?;
            let turn_no = object
                .get("turn_no")
                .and_then(Value::as_i64)
                .ok_or_else(|| (INVALID_PARAMS, "turn_no must be an integer".to_string()))?;
            Ok((thread_id, turn_no))
        })();
        let (thread_id, turn_no) = match parsed {
            Ok(parsed) => parsed,
            Err((code, message)) => {
                self.send_to(conn, &failure(id, code, &message));
                return;
            }
        };
        if self.threads.thread(&thread_id).is_none() {
            self.send_to(conn, &failure(id, THREAD_UNKNOWN, "unknown thread"));
            return;
        }
        if let Some(state) = self
            .threads
            .preparing
            .get_mut(&(thread_id.clone(), turn_no))
        {
            state.aborted = true;
        }
        let keys: Vec<(String, String)> = self
            .threads
            .prepared
            .iter()
            .filter(|(_, slot)| slot.thread_id == thread_id && slot.turn_no == turn_no)
            .map(|(key, _)| key.clone())
            .collect();
        for key in keys {
            if let Some(slot) = self.threads.prepared.remove(&key) {
                self.rollback_prepared_slot(slot);
            }
        }
        self.send_to(conn, &success(id, json!({})));
    }

    fn thread_promote(&mut self, conn: u64, id: &Value, params: &Value) {
        let parsed = (|| -> Result<PromoteRequest, (i64, String)> {
            let object = params
                .as_object()
                .ok_or_else(|| (INVALID_PARAMS, "params must be an object".to_string()))?;
            let cwd = required_string_field(object, "cwd").map_err(|m| (INVALID_PARAMS, m))?;
            if !Path::new(&cwd).is_absolute() {
                return Err((THREAD_INVALID, "cwd must be an absolute path".to_string()));
            }
            let agent = required_string_field(object, "agent").map_err(|m| (INVALID_PARAMS, m))?;
            let acp_session_id =
                required_string_field(object, "acp_session_id").map_err(|m| (INVALID_PARAMS, m))?;
            let instance = optional_string(object, "instance").map_err(|m| (INVALID_PARAMS, m))?;
            let title = optional_string(object, "title").map_err(|m| (INVALID_PARAMS, m))?;
            let model = optional_string(object, "model").map_err(|m| (INVALID_PARAMS, m))?;
            Ok(PromoteRequest {
                cwd,
                agent,
                acp_session_id,
                instance,
                title,
                model,
            })
        })();
        let request = match parsed {
            Ok(request) => request,
            Err((code, message)) => {
                self.send_to(conn, &failure(id, code, &message));
                return;
            }
        };
        if let Some(instance) = &request.instance {
            if !self.instances.contains_key(instance) {
                self.send_to(conn, &failure(id, UNKNOWN_INSTANCE, "unknown instance"));
                return;
            }
            if self
                .threads
                .live_bindings
                .contains_key(&(instance.clone(), request.acp_session_id.clone()))
            {
                self.send_to(
                    conn,
                    &failure(
                        id,
                        THREAD_SESSION_CONFLICT,
                        "session is already bound to another active thread",
                    ),
                );
                return;
            }
        }
        let seed_field = params
            .get("seed_turns")
            .filter(|value| !value.is_null())
            .cloned();
        if let Some(seed) = seed_field {
            let now = now_ms() as i64;
            let turns = match parse_seed_turns(&seed, &request.agent, request.model.as_deref(), now)
            {
                Ok(turns) => turns,
                Err((code, message)) => {
                    self.send_to(conn, &failure(id, code, &message));
                    return;
                }
            };
            self.start_promote_write(conn, id, request, turns);
            return;
        }
        if let Some(instance_id) = request.instance.clone() {
            let Some(instance) = self.instances.get(&instance_id) else {
                self.send_to(conn, &failure(id, UNKNOWN_INSTANCE, "unknown instance"));
                return;
            };
            let log_key = instance.log_key.clone();
            let recorder = self.recorder.clone();
            let sender = self.thread_result_sender.clone();
            let session = request.acp_session_id.clone();
            let agent = request.agent.clone();
            let model = request.model.clone();
            let request_job = PromoteRequest {
                cwd: request.cwd.clone(),
                agent: request.agent.clone(),
                acp_session_id: request.acp_session_id.clone(),
                instance: request.instance.clone(),
                title: request.title.clone(),
                model: request.model.clone(),
            };
            let conn_job = conn;
            let id_job = id.clone();
            tokio::spawn(async move {
                let result = match recorder.read_session(&log_key, &session, u64::MAX).await {
                    Ok(replay) if replay.events.is_empty() || replay.complete => {
                        Ok(parse_replay_turns(&replay.events, &agent, model.as_deref()))
                    }
                    Ok(_) => Err((THREAD_INVALID, "session log is not complete".to_string())),
                    Err(error) => Err((
                        THREAD_STORAGE_ERROR,
                        format!("cannot read the session log: {error:#}"),
                    )),
                };
                let _ = sender.send(ThreadResult::PromoteImported {
                    conn: conn_job,
                    id: id_job,
                    request: request_job,
                    result,
                });
            });
            return;
        }
        self.start_promote_write(conn, id, request, Vec::new());
    }

    fn start_promote_write(
        &mut self,
        conn: u64,
        id: &Value,
        request: PromoteRequest,
        turns: Vec<ParsedTurn>,
    ) {
        if let Some(instance) = &request.instance {
            if !self.instances.contains_key(instance) {
                self.send_to(conn, &failure(id, UNKNOWN_INSTANCE, "unknown instance"));
                return;
            }
            if self
                .threads
                .live_bindings
                .contains_key(&(instance.clone(), request.acp_session_id.clone()))
            {
                self.send_to(
                    conn,
                    &failure(
                        id,
                        THREAD_SESSION_CONFLICT,
                        "session is already bound to another active thread",
                    ),
                );
                return;
            }
        }
        let now = now_ms() as i64;
        let thread_id = generate_thread_id(&self.threads.threads);
        let title = request.title.clone().or_else(|| {
            turns
                .iter()
                .find_map(|turn| handoff::first_user_text_line(&turn.user_blocks))
        });
        let mut agents_used = vec![request.agent.clone()];
        for turn in &turns {
            if !agents_used.contains(&turn.agent) {
                agents_used.push(turn.agent.clone());
            }
        }
        let turn_seq = turns.len() as i64;
        let last_ms = turns
            .last()
            .map(|turn| turn.finished_ms.unwrap_or(turn.started_ms))
            .unwrap_or(now);
        let updated_at = now.max(last_ms);
        let thread = Thread {
            thread_id: thread_id.clone(),
            cwd: request.cwd.clone(),
            title: title.clone(),
            active_agent: request.agent.clone(),
            active_model: request.model.clone(),
            active_thinking: None,
            active_mode: None,
            turn_seq,
            running_turn: None,
            agents_used,
            created_at: now,
            updated_at,
        };
        let mut binding = Binding::empty(&request.agent, now);
        binding.acp_session_id = Some(request.acp_session_id.clone());
        binding.last_synced_turn = turn_seq;
        binding.last_model = request.model.clone();
        binding.updated_at = now;
        self.threads.put_thread(thread.clone());
        self.threads.put_binding(&thread_id, binding.clone());
        if let Some(instance) = &request.instance {
            self.threads.set_live_binding(
                &thread_id,
                &request.agent,
                instance,
                &request.acp_session_id,
            );
        }
        let new_thread = NewThread {
            thread_id: thread_id.clone(),
            cwd: thread.cwd.clone(),
            title: thread.title.clone(),
            active_agent: thread.active_agent.clone(),
            active_model: thread.active_model.clone(),
            active_thinking: None,
            active_mode: None,
            created_ms: thread.created_at,
            updated_ms: thread.updated_at,
        };
        let session = request.acp_session_id.clone();
        let binding_job = binding.clone();
        let id_job = id.clone();
        let thread_id_result = thread_id.clone();
        self.threads.enqueue(move |store| {
            let outcome = (|| -> Result<(), (i64, String)> {
                let mut promoted_turns: Vec<PromotedTurn> = Vec::with_capacity(turns.len());
                for (index, turn) in turns.into_iter().enumerate() {
                    let turn_no = index as i64 + 1;
                    let sanitized = handoff::sanitize_user_blocks(&turn.user_blocks);
                    let user_json = serde_json::to_string(&sanitized)
                        .map_err(|error| (THREAD_STORAGE_ERROR, format!("{error:#}")))?;
                    let updates: Vec<Value> =
                        turn.updates.iter().map(handoff::sanitize_update).collect();
                    let summary = handoff::summarize_turn(
                        &turn.agent,
                        turn.model.as_deref(),
                        &sanitized,
                        &updates,
                        &turn.status,
                        turn.error.as_deref(),
                    );
                    let summary_json = serde_json::to_string(&summary)
                        .map_err(|error| (THREAD_STORAGE_ERROR, format!("{error:#}")))?;
                    let started = turn.started_ms;
                    let finished = turn.finished_ms.unwrap_or(started);
                    let session_for_turn =
                        turn.session_id.clone().unwrap_or_else(|| session.clone());
                    let mut events = Vec::new();
                    let start = turn_start_notification(
                        &session_for_turn,
                        &new_thread.thread_id,
                        turn_no,
                        &turn.agent,
                        turn.model.as_deref(),
                        None,
                        None,
                    );
                    events.push(PromotedEvent {
                        kind: EventKind::Synthetic.as_i64(),
                        message: start,
                        ts_ms: started,
                    });
                    for (block_index, block) in sanitized.iter().enumerate() {
                        let chunk =
                            user_chunk_notification(&session_for_turn, turn_no, block_index, block);
                        events.push(PromotedEvent {
                            kind: EventKind::Synthetic.as_i64(),
                            message: chunk,
                            ts_ms: started,
                        });
                    }
                    for update in &updates {
                        let notification = json!({
                            "jsonrpc": "2.0",
                            "method": "session/update",
                            "params": {
                                "sessionId": session_for_turn,
                                "update": update,
                            },
                        })
                        .to_string();
                        events.push(PromotedEvent {
                            kind: EventKind::AgentNotification.as_i64(),
                            message: notification,
                            ts_ms: started,
                        });
                    }
                    let end = turn_end_notification(
                        &session_for_turn,
                        &new_thread.thread_id,
                        turn_no,
                        &turn.status,
                        turn.error.as_deref(),
                    );
                    events.push(PromotedEvent {
                        kind: EventKind::Synthetic.as_i64(),
                        message: end,
                        ts_ms: finished,
                    });
                    promoted_turns.push(PromotedTurn {
                        turn_no,
                        agent: turn.agent,
                        model: turn.model,
                        thinking: None,
                        acp_session_id: Some(session_for_turn),
                        status: turn.status,
                        user_json,
                        handoff_json: None,
                        summary_json,
                        started_ms: started,
                        finished_ms: finished,
                        events,
                    });
                }
                store
                    .promote_thread(&new_thread, &binding_job, &promoted_turns)
                    .map_err(|error| (THREAD_STORAGE_ERROR, format!("{error:#}")))?;
                Ok(())
            })();
            Some(ThreadResult::Promoted {
                conn,
                id: id_job,
                thread_id: thread_id_result,
                result: outcome,
            })
        });
    }

    fn thread_rename(&mut self, conn: u64, id: &Value, params: &Value) {
        let parsed = (|| -> Result<(String, String), (i64, String)> {
            let object = params
                .as_object()
                .ok_or_else(|| (INVALID_PARAMS, "params must be an object".to_string()))?;
            let thread_id =
                required_string_field(object, "thread_id").map_err(|m| (INVALID_PARAMS, m))?;
            let title = object
                .get("title")
                .and_then(Value::as_str)
                .ok_or_else(|| (INVALID_PARAMS, "title must be a string".to_string()))?
                .to_string();
            Ok((thread_id, title))
        })();
        let (thread_id, title) = match parsed {
            Ok(parsed) => parsed,
            Err((code, message)) => {
                self.send_to(conn, &failure(id, code, &message));
                return;
            }
        };
        let Some(mut thread) = self.threads.thread(&thread_id).cloned() else {
            self.send_to(conn, &failure(id, THREAD_UNKNOWN, "unknown thread"));
            return;
        };
        if self.threads.deleting.contains(&thread_id) {
            self.send_to(
                conn,
                &failure(id, THREAD_INVALID, "thread is being deleted"),
            );
            return;
        }
        let now = now_ms() as i64;
        thread.title = Some(title.clone());
        thread.updated_at = thread.updated_at.max(now);
        self.threads.put_thread(thread.clone());
        let thread_id_job = thread_id.clone();
        let title_job = title.clone();
        self.threads.enqueue(move |store| {
            if let Err(error) = store.rename_thread(&thread_id_job, Some(&title_job), now) {
                crate::svc_log!("nvim_ade_server: cannot rename thread: {error:#}");
            }
            None
        });
        self.broadcast_thread_updated(&thread_id);
        self.send_to(
            conn,
            &success(id, json!({ "thread": thread_json(&thread) })),
        );
    }

    fn thread_delete(&mut self, conn: u64, id: &Value, params: &Value) {
        let parsed = (|| -> Result<(String, bool), (i64, String)> {
            let object = params
                .as_object()
                .ok_or_else(|| (INVALID_PARAMS, "params must be an object".to_string()))?;
            let thread_id =
                required_string_field(object, "thread_id").map_err(|m| (INVALID_PARAMS, m))?;
            let force = optional_bool(object, "force")
                .map_err(|m| (INVALID_PARAMS, m))?
                .unwrap_or(false);
            Ok((thread_id, force))
        })();
        let (thread_id, force) = match parsed {
            Ok(parsed) => parsed,
            Err((code, message)) => {
                self.send_to(conn, &failure(id, code, &message));
                return;
            }
        };
        let Some(thread) = self.threads.thread(&thread_id).cloned() else {
            self.send_to(conn, &failure(id, THREAD_UNKNOWN, "unknown thread"));
            return;
        };
        if self.threads.deleting.contains(&thread_id) {
            self.send_to(
                conn,
                &failure(id, THREAD_INVALID, "thread is being deleted"),
            );
            return;
        }
        if thread.running_turn.is_some() && !force {
            self.send_to(conn, &failure(id, THREAD_RUNNING, "a turn is running"));
            return;
        }
        self.threads.deleting.insert(thread_id.clone());
        let thread_id_job = thread_id.clone();
        let id_job = id.clone();
        self.threads.enqueue(move |store| {
            let result = store
                .delete_thread(&thread_id_job)
                .map(|_| ())
                .map_err(|error| format!("{error:#}"));
            Some(ThreadResult::Deleted {
                conn,
                id: id_job,
                thread_id: thread_id_job,
                result,
            })
        });
    }

    pub(crate) fn finish_thread_result(&mut self, result: ThreadResult) {
        match result {
            ThreadResult::Progress => {}
            ThreadResult::Opened {
                conn,
                id,
                thread_id,
                result,
            } => match result {
                Ok(page) => {
                    let Some(thread) = self.threads.thread(&thread_id).cloned() else {
                        self.send_to(conn, &failure(&id, THREAD_UNKNOWN, "unknown thread"));
                        return;
                    };
                    let bindings = self.threads.bindings(&thread_id);
                    let (events, truncated_before_turn, last_seq) =
                        trim_open_response(&id, &thread, &bindings, page);
                    self.threads.subscriptions.subscribe(conn, &thread_id);
                    let mut body = Map::new();
                    body.insert("thread".to_string(), thread_json(&thread));
                    body.insert(
                        "bindings".to_string(),
                        json!(bindings.iter().map(binding_json).collect::<Vec<_>>()),
                    );
                    body.insert("events".to_string(), json!(events));
                    body.insert("last_seq".to_string(), json!(last_seq));
                    if let Some(turn) = truncated_before_turn {
                        body.insert("truncated_before_turn".to_string(), json!(turn));
                    }
                    self.send_to(conn, &success(&id, Value::Object(body)));
                }
                Err(error) => {
                    crate::svc_log!("nvim_ade_server: cannot read thread events: {error}");
                    self.send_to(
                        conn,
                        &failure(&id, THREAD_STORAGE_ERROR, "the thread store read failed"),
                    );
                }
            },
            ThreadResult::Prepared { conn, id, prepared } => {
                let preparing = self
                    .threads
                    .preparing
                    .remove(&(prepared.thread_id.clone(), prepared.turn_no));
                let aborted = preparing.as_ref().is_some_and(|state| state.aborted);
                let mut reject: Option<(i64, &str)> = None;
                if aborted {
                    reject = Some((THREAD_SLOT_MISSING, "the prepared turn was aborted"));
                } else if self.threads.deleting.contains(&prepared.thread_id) {
                    reject = Some((THREAD_SLOT_MISSING, "the thread is being deleted"));
                } else if self.threads.thread(&prepared.thread_id).is_none() {
                    reject = Some((THREAD_UNKNOWN, "unknown thread"));
                } else if self
                    .threads
                    .thread(&prepared.thread_id)
                    .is_some_and(|thread| thread.running_turn != Some(prepared.turn_no))
                {
                    reject = Some((
                        THREAD_SLOT_MISSING,
                        "the prepared turn is no longer current",
                    ));
                } else if !self
                    .instances
                    .get(&prepared.instance)
                    .is_some_and(|instance| !instance.stopping && instance.exited.get().is_none())
                {
                    reject = Some((UNKNOWN_INSTANCE, "unknown instance"));
                } else if self
                    .threads
                    .live_bindings
                    .get(&(prepared.instance.clone(), prepared.acp_session_id.clone()))
                    .is_none_or(|(thread_id, agent)| {
                        thread_id != &prepared.thread_id || agent != &prepared.agent
                    })
                {
                    reject = Some((THREAD_SLOT_MISSING, "the session binding changed"));
                }
                if reject.is_none() && !self.conns.contains_key(&conn) {
                    reject = Some((THREAD_SLOT_MISSING, "the requesting connection closed"));
                }
                if let Some((code, message)) = reject {
                    if let Some(thread) = self.threads.thread_mut(&prepared.thread_id) {
                        if thread.running_turn == Some(prepared.turn_no) {
                            thread.running_turn = None;
                        }
                    }
                    let thread_id = prepared.thread_id.clone();
                    let turn_no = prepared.turn_no;
                    self.enqueue_rollback_turn(thread_id.clone(), turn_no);
                    if self.threads.thread(&thread_id).is_some() {
                        self.broadcast_thread_updated(&thread_id);
                    }
                    if self.conns.contains_key(&conn) {
                        self.send_to(conn, &failure(&id, code, message));
                    }
                    return;
                }
                match prepared.result {
                    Ok((prompt_blocks, handoff)) => {
                        let expires_at = Instant::now() + Duration::from_millis(slot_timeout_ms());
                        self.threads.prepared.insert(
                            (prepared.instance.clone(), prepared.acp_session_id.clone()),
                            PreparedSlot {
                                thread_id: prepared.thread_id.clone(),
                                turn_no: prepared.turn_no,
                                conn_id: conn,
                                agent: prepared.agent.clone(),
                                model: prepared.model.clone(),
                                thinking: prepared.thinking.clone(),
                                user_blocks: prepared.user_blocks,
                                handoff: handoff.clone(),
                                expires_at,
                            },
                        );
                        self.send_to(
                            conn,
                            &success(
                                &id,
                                json!({
                                    "turn_no": prepared.turn_no,
                                    "prompt_blocks": prompt_blocks,
                                    "handoff": handoff,
                                }),
                            ),
                        );
                    }
                    Err((code, message)) => {
                        if let Some(thread) = self.threads.thread_mut(&prepared.thread_id) {
                            if thread.running_turn == Some(prepared.turn_no) {
                                thread.running_turn = None;
                            }
                        }
                        let thread_id = prepared.thread_id;
                        let turn_no = prepared.turn_no;
                        self.enqueue_rollback_turn(thread_id.clone(), turn_no);
                        self.broadcast_thread_updated(&thread_id);
                        self.send_to(conn, &failure(&id, code, &message));
                    }
                }
            }
            ThreadResult::Deleted {
                conn,
                id,
                thread_id,
                result,
            } => match result {
                Ok(()) => {
                    let old_thread = self.threads.remove_thread(&thread_id);
                    self.threads.deleting.remove(&thread_id);
                    self.threads.remove_thread_from_live(&thread_id);
                    let prepared_keys: Vec<(String, String)> = self
                        .threads
                        .prepared
                        .iter()
                        .filter(|(_, slot)| slot.thread_id == thread_id)
                        .map(|(key, _)| key.clone())
                        .collect();
                    for key in prepared_keys {
                        self.threads.prepared.remove(&key);
                    }
                    self.threads
                        .preparing
                        .retain(|(owner, _), _| owner != &thread_id);
                    self.threads
                        .active
                        .retain(|_, turn| turn.thread_id != thread_id);
                    if let Some(thread) = &old_thread {
                        self.broadcast_thread_updated_value(thread);
                    }
                    self.threads.subscriptions.remove_thread(&thread_id);
                    self.send_to(conn, &success(&id, json!({})));
                }
                Err(error) => {
                    self.threads.deleting.remove(&thread_id);
                    crate::svc_log!("nvim_ade_server: cannot delete thread: {error}");
                    self.send_to(
                        conn,
                        &failure(&id, THREAD_STORAGE_ERROR, "the thread store delete failed"),
                    );
                }
            },
            ThreadResult::Promoted {
                conn,
                id,
                thread_id,
                result,
            } => match result {
                Ok(()) => {
                    let thread = self.threads.thread(&thread_id).cloned();
                    let bindings = self.threads.bindings(&thread_id);
                    let thread_value = thread.as_ref().map(thread_json).unwrap_or(Value::Null);
                    self.send_to(
                        conn,
                        &success(
                            &id,
                            json!({
                                "thread": thread_value,
                                "bindings": bindings.iter().map(binding_json).collect::<Vec<_>>(),
                            }),
                        ),
                    );
                }
                Err((code, message)) => {
                    self.threads.remove_thread_from_live(&thread_id);
                    self.threads.remove_thread(&thread_id);
                    self.send_to(conn, &failure(&id, code, &message));
                }
            },
            ThreadResult::EventAppended {
                thread_id,
                event,
                exclude_conn,
            } => {
                let subscribers = self
                    .threads
                    .subscriptions
                    .subscribers(&thread_id, exclude_conn);
                let frame = json!({
                    "jsonrpc": "2.0",
                    "method": "thread.event",
                    "params": event,
                });
                for subscriber in subscribers {
                    self.send_to(subscriber, &frame);
                }
            }
            ThreadResult::PromoteImported {
                conn,
                id,
                request,
                result,
            } => match result {
                Ok(turns) => self.start_promote_write(conn, &id, request, turns),
                Err((code, message)) => {
                    self.send_to(conn, &failure(&id, code, &message));
                }
            },
        }
    }

    fn thread_leads_live_team(&self, thread_id: &str) -> bool {
        let bindings = self.threads.bindings(thread_id);
        for team_id in self.teams.team_ids() {
            let Some(team) = self.teams.team(&team_id) else {
                continue;
            };
            if team.suspended || team.closed {
                continue;
            }
            let Some(leader_session) = team.leader_session.as_deref() else {
                continue;
            };
            let Some(leader_instance) = team.leader_instance.as_deref() else {
                continue;
            };
            let live_agent = self
                .instances
                .get(leader_instance)
                .filter(|instance| !instance.stopping)
                .map(|instance| instance.key.agent.as_str());
            if let Some(agent) = live_agent {
                let live_leader = self
                    .threads
                    .live_bindings
                    .get(&(leader_instance.to_string(), leader_session.to_string()))
                    .is_some_and(|(owner, _)| owner == thread_id);
                if live_leader {
                    return true;
                }
                let thread_live = self
                    .threads
                    .live_by_thread
                    .get(&(thread_id.to_string(), agent.to_string()));
                let persisted_match = bindings.iter().any(|binding| {
                    binding.acp_session_id.as_deref() == Some(leader_session)
                        && binding.agent == agent
                });
                if persisted_match
                    && thread_live.is_none_or(|(instance, session)| {
                        instance == leader_instance && session == leader_session
                    })
                {
                    return true;
                }
            }
        }
        false
    }

    fn broadcast_thread_updated(&mut self, thread_id: &str) {
        let Some(thread) = self.threads.thread(thread_id).cloned() else {
            return;
        };
        self.broadcast_thread_updated_value(&thread);
    }

    fn broadcast_thread_updated_value(&mut self, thread: &Thread) {
        let frame = json!({
            "jsonrpc": "2.0",
            "method": "thread.updated",
            "params": { "thread": thread_json(thread) },
        });
        let subscribers = self
            .threads
            .subscriptions
            .all_subscribers(&thread.thread_id);
        for subscriber in subscribers {
            self.send_to(subscriber, &frame);
        }
    }

    fn enqueue_thread_event(&mut self, spec: ThreadEventSpec<'_>) {
        let ThreadEventSpec {
            thread_id,
            turn_no,
            agent,
            model,
            kind,
            message,
            ts_ms,
            exclude_conn,
        } = spec;
        let event = NewThreadEvent {
            thread_id: thread_id.to_string(),
            turn_no,
            agent: agent.to_string(),
            model: model.map(str::to_string),
            kind,
            message: message.clone(),
            ts_ms,
        };
        if let Some(thread) = self.threads.thread_mut(thread_id) {
            thread.updated_at = thread.updated_at.max(ts_ms);
        }
        let thread_id_job = thread_id.to_string();
        self.threads
            .enqueue(move |store| match store.append_event(&event) {
                Ok(seq) => {
                    let mut params = Map::new();
                    params.insert("thread_id".to_string(), json!(thread_id_job));
                    params.insert("seq".to_string(), json!(seq));
                    params.insert("turn_no".to_string(), json!(event.turn_no));
                    params.insert("agent".to_string(), json!(event.agent));
                    if let Some(model) = &event.model {
                        params.insert("model".to_string(), json!(model));
                    }
                    params.insert("kind".to_string(), json!(event.kind));
                    params.insert("message".to_string(), json!(message));
                    Some(ThreadResult::EventAppended {
                        thread_id: event.thread_id,
                        event: Value::Object(params),
                        exclude_conn,
                    })
                }
                Err(error) => {
                    crate::svc_log!("nvim_ade_server: cannot append thread event: {error:#}");
                    None
                }
            });
    }

    fn enqueue_rollback_turn(&mut self, thread_id: String, turn_no: i64) {
        self.threads.enqueue(move |store| {
            if let Err(error) = store.rollback_turn(&thread_id, turn_no) {
                crate::svc_log!("nvim_ade_server: cannot roll back thread turn: {error:#}");
            }
            None
        });
    }

    fn rollback_prepared_slot(&mut self, slot: PreparedSlot) {
        if let Some(thread) = self.threads.thread_mut(&slot.thread_id) {
            if thread.running_turn == Some(slot.turn_no) {
                thread.running_turn = None;
            }
        }
        let thread_id = slot.thread_id.clone();
        self.enqueue_rollback_turn(slot.thread_id, slot.turn_no);
        self.broadcast_thread_updated(&thread_id);
    }

    /// Expire prepared turn slots whose 15 s timer elapsed (timer hook).
    pub(crate) fn threads_expire_prepared(&mut self) {
        let now = Instant::now();
        let expired: Vec<(String, String)> = self
            .threads
            .prepared
            .iter()
            .filter(|(_, slot)| now >= slot.expires_at)
            .map(|(key, _)| key.clone())
            .collect();
        for key in expired {
            if let Some(slot) = self.threads.prepared.remove(&key) {
                self.rollback_prepared_slot(slot);
            }
        }
    }

    /// Connection closed: drop subscriptions and roll back prepared slots
    /// owned by it (active turns keep running to completion).
    pub(crate) fn threads_connection_closed(&mut self, conn: u64) {
        self.threads.subscriptions.remove_conn(conn);
        let keys: Vec<(String, String)> = self
            .threads
            .prepared
            .iter()
            .filter(|(_, slot)| slot.conn_id == conn)
            .map(|(key, _)| key.clone())
            .collect();
        for key in keys {
            if let Some(slot) = self.threads.prepared.remove(&key) {
                self.rollback_prepared_slot(slot);
            }
        }
    }

    /// Instance exited: roll back its prepared slots, finalize active turns as
    /// errors (without advancing `last_synced_turn`), and clear live bindings.
    pub(crate) fn threads_instance_exited(&mut self, instance_id: &str) {
        let prepared_keys: Vec<(String, String)> = self
            .threads
            .prepared
            .iter()
            .filter(|(key, _)| key.0 == instance_id)
            .map(|(key, _)| key.clone())
            .collect();
        for key in prepared_keys {
            if let Some(slot) = self.threads.prepared.remove(&key) {
                self.rollback_prepared_slot(slot);
            }
        }
        let active_keys: Vec<(String, String)> = self
            .threads
            .active
            .iter()
            .filter(|(key, _)| key.0 == instance_id)
            .map(|(key, _)| key.clone())
            .collect();
        for key in active_keys {
            let Some(turn) = self.threads.active.remove(&key) else {
                continue;
            };
            if turn.agent_events == 0 {
                if let Some(thread) = self.threads.thread_mut(&turn.thread_id) {
                    if thread.running_turn == Some(turn.turn_no) {
                        thread.running_turn = None;
                    }
                }
                self.enqueue_rollback_turn(turn.thread_id.clone(), turn.turn_no);
                self.broadcast_thread_updated(&turn.thread_id);
                continue;
            }
            self.finalize_turn(turn, None, Some("agent process exited"), false);
        }
        self.threads.remove_instance_from_live(instance_id);
    }

    /// A matched `session/prompt` request activates its prepared slot.
    pub(crate) fn threads_on_prompt_start(
        &mut self,
        instance_id: &str,
        conn: u64,
        session_id: &str,
        agent_id: u64,
    ) {
        let key = (instance_id.to_string(), session_id.to_string());
        let Some(slot) = self.threads.prepared.get(&key).cloned() else {
            return;
        };
        if slot.conn_id != conn {
            return;
        }
        self.threads.prepared.remove(&key);
        let now = now_ms() as i64;
        if slot.turn_no == 1 {
            if let Some(thread) = self.threads.thread_mut(&slot.thread_id) {
                if thread.title.is_none() {
                    if let Some(title) = handoff::first_user_text_line(&slot.user_blocks) {
                        thread.title = Some(title.clone());
                        let thread_id_job = slot.thread_id.clone();
                        let title_job = title;
                        self.threads.enqueue(move |store| {
                            if let Err(error) =
                                store.rename_thread(&thread_id_job, Some(&title_job), now)
                            {
                                crate::svc_log!(
                                    "nvim_ade_server: cannot auto-title thread: {error:#}"
                                );
                            }
                            None
                        });
                    }
                }
            }
        }
        let active = ActiveTurn {
            thread_id: slot.thread_id.clone(),
            turn_no: slot.turn_no,
            conn_id: conn,
            agent: slot.agent.clone(),
            model: slot.model.clone(),
            acp_session_id: session_id.to_string(),
            agent_id: Some(agent_id),
            user_blocks: slot.user_blocks.clone(),
            updates: Vec::new(),
            agent_events: 0,
        };
        let start_event = turn_start_notification(
            session_id,
            &slot.thread_id,
            slot.turn_no,
            &slot.agent,
            slot.model.as_deref(),
            slot.thinking.as_deref(),
            slot.handoff.as_ref(),
        );
        self.threads.active.insert(key, active);
        self.enqueue_thread_event(ThreadEventSpec {
            thread_id: &slot.thread_id,
            turn_no: slot.turn_no,
            agent: &slot.agent,
            model: slot.model.as_deref(),
            kind: EventKind::Synthetic.as_i64(),
            message: start_event,
            ts_ms: now,
            exclude_conn: Some(conn),
        });
        for (index, block) in slot.user_blocks.iter().enumerate() {
            let chunk = user_chunk_notification(session_id, slot.turn_no, index, block);
            self.enqueue_thread_event(ThreadEventSpec {
                thread_id: &slot.thread_id,
                turn_no: slot.turn_no,
                agent: &slot.agent,
                model: slot.model.as_deref(),
                kind: EventKind::Synthetic.as_i64(),
                message: chunk,
                ts_ms: now,
                exclude_conn: Some(conn),
            });
        }
        if let Some(thread) = self.threads.thread_mut(&slot.thread_id) {
            thread.updated_at = thread.updated_at.max(now);
        }
        self.broadcast_thread_updated(&slot.thread_id);
    }

    /// Agent session/update notification: mirror non-user updates while a
    /// thread turn is active.
    pub(crate) fn threads_on_agent_line(&mut self, instance_id: &str, value: &Value) {
        if value.get("method").and_then(Value::as_str) != Some("session/update") {
            return;
        }
        let Some(session_id) = value
            .get("params")
            .and_then(|params| params.get("sessionId"))
            .and_then(Value::as_str)
        else {
            return;
        };
        let key = (instance_id.to_string(), session_id.to_string());
        let Some(update) = value.get("params").and_then(|params| params.get("update")) else {
            return;
        };
        if update.get("sessionUpdate").and_then(Value::as_str) == Some("user_message_chunk") {
            return;
        }
        let Some(active) = self.threads.active.get_mut(&key) else {
            return;
        };
        let sanitized_update = handoff::sanitize_update(update);
        active.updates.push(sanitized_update.clone());
        active.agent_events += 1;
        let thread_id = active.thread_id.clone();
        let turn_no = active.turn_no;
        let agent = active.agent.clone();
        let model = active.model.clone();
        let conn_id = active.conn_id;
        let mut stored = value.clone();
        if let Some(params) = stored.get_mut("params").and_then(Value::as_object_mut) {
            params.insert("update".to_string(), sanitized_update);
        }
        let now = now_ms() as i64;
        self.enqueue_thread_event(ThreadEventSpec {
            thread_id: &thread_id,
            turn_no,
            agent: &agent,
            model: model.as_deref(),
            kind: EventKind::AgentNotification.as_i64(),
            message: stored.to_string(),
            ts_ms: now,
            exclude_conn: Some(conn_id),
        });
    }

    /// A `session/prompt` response (or error) for an active thread turn.
    pub(crate) fn threads_on_prompt_response(
        &mut self,
        instance_id: &str,
        response: &Value,
        request: &FrontendRequest,
    ) {
        if request.method != "session/prompt" {
            return;
        }
        let active_key = if let Some(session_id) = &request.session_id {
            let key = (instance_id.to_string(), session_id.clone());
            if self
                .threads
                .active
                .get(&key)
                .is_some_and(|turn| turn.agent_id == Some(request.agent_id))
            {
                Some(key)
            } else {
                None
            }
        } else {
            None
        };
        let active_key = active_key.or_else(|| {
            self.threads
                .active
                .iter()
                .find(|((instance, _), turn)| {
                    instance == instance_id && turn.agent_id == Some(request.agent_id)
                })
                .map(|(key, _)| key.clone())
        });
        let Some(active_key) = active_key else {
            return;
        };
        let Some(turn) = self.threads.active.remove(&active_key) else {
            return;
        };
        if let Some(error) = response.get("error") {
            if turn.agent_events == 0 {
                if let Some(thread) = self.threads.thread_mut(&turn.thread_id) {
                    if thread.running_turn == Some(turn.turn_no) {
                        thread.running_turn = None;
                    }
                }
                self.enqueue_rollback_turn(turn.thread_id.clone(), turn.turn_no);
                self.broadcast_thread_updated(&turn.thread_id);
                return;
            }
            let message = error
                .get("message")
                .and_then(Value::as_str)
                .unwrap_or("the agent returned an error")
                .to_string();
            self.finalize_turn(turn, Some("error"), Some(&message), true);
            return;
        }
        let status = response
            .get("result")
            .and_then(|result| result.get("stopReason"))
            .and_then(Value::as_str)
            .map(|reason| {
                if reason == "cancelled" {
                    "cancelled"
                } else {
                    "completed"
                }
            })
            .unwrap_or("completed");
        self.finalize_turn(turn, Some(status), None, true);
    }

    fn finalize_turn(
        &mut self,
        turn: ActiveTurn,
        status: Option<&str>,
        error: Option<&str>,
        sync_binding: bool,
    ) {
        let status = status.unwrap_or("error");
        let now = now_ms() as i64;
        let summary = handoff::summarize_turn(
            &turn.agent,
            turn.model.as_deref(),
            &turn.user_blocks,
            &turn.updates,
            status,
            error,
        );
        let summary_json = serde_json::to_string(&summary).unwrap_or_else(|_| "{}".to_string());
        if let Some(thread) = self.threads.thread_mut(&turn.thread_id) {
            thread.turn_seq = thread.turn_seq.max(turn.turn_no);
            thread.running_turn = None;
            thread.updated_at = thread.updated_at.max(now);
            if !thread.agents_used.contains(&turn.agent) {
                thread.agents_used.push(turn.agent.clone());
            }
        }
        if sync_binding {
            if let Some(mut binding) = self.threads.binding(&turn.thread_id, &turn.agent) {
                binding.last_synced_turn = binding.last_synced_turn.max(turn.turn_no);
                binding.updated_at = binding.updated_at.max(now);
                self.threads.put_binding(&turn.thread_id, binding);
            }
        }
        let end = turn_end_notification(
            &turn.acp_session_id,
            &turn.thread_id,
            turn.turn_no,
            status,
            error,
        );
        self.enqueue_thread_event(ThreadEventSpec {
            thread_id: &turn.thread_id,
            turn_no: turn.turn_no,
            agent: &turn.agent,
            model: turn.model.as_deref(),
            kind: EventKind::Synthetic.as_i64(),
            message: end,
            ts_ms: now,
            exclude_conn: Some(turn.conn_id),
        });
        let thread_id_job = turn.thread_id.clone();
        let turn_no = turn.turn_no;
        let status_job = status.to_string();
        let summary_job = summary_json;
        self.threads.enqueue(move |store| {
            if let Err(error) = store.finish_turn_with_sync(
                &thread_id_job,
                turn_no,
                &status_job,
                Some(&summary_job),
                now,
                sync_binding,
            ) {
                crate::svc_log!("nvim_ade_server: cannot finish thread turn: {error:#}");
            }
            None
        });
        self.broadcast_thread_updated(&turn.thread_id);
    }

    /// Sorted active bound thread ids for one live instance (`agent.list`).
    pub(crate) fn threads_for_instance(&self, instance_id: &str) -> Vec<String> {
        self.threads.instance_threads(instance_id)
    }
}

fn trim_open_response(
    id: &Value,
    thread: &Thread,
    bindings: &[Binding],
    page: ThreadEvents,
) -> (Vec<Value>, Option<i64>, i64) {
    let mut groups: Vec<(i64, Vec<Value>, usize)> = Vec::new();
    for event in page.events {
        let value = serde_json::to_value(&event).unwrap_or(Value::Null);
        let size = serde_json::to_vec(&value)
            .map(|bytes| bytes.len() + 1)
            .unwrap_or(64);
        match groups.last_mut() {
            Some((turn_no, items, total)) if *turn_no == event.turn_no => {
                items.push(value);
                *total += size;
            }
            _ => groups.push((event.turn_no, vec![value], size)),
        }
    }
    let base = serde_json::to_vec(&json!({
        "jsonrpc": "2.0",
        "id": id,
        "result": {
            "thread": thread_json(thread),
            "bindings": bindings.iter().map(binding_json).collect::<Vec<_>>(),
            "events": [],
            "last_seq": page.last_seq,
        },
    }))
    .map(|bytes| bytes.len() + 64)
    .unwrap_or(0);
    let budget = OPEN_RESPONSE_CAP.saturating_sub(base);
    let mut total: usize = groups.iter().map(|(_, _, size)| *size).sum();
    let mut dropped = 0usize;
    while total > budget && groups.len() - dropped > 1 {
        total -= groups[dropped].2;
        dropped += 1;
    }
    let truncated = if dropped > 0 {
        groups.get(dropped).map(|(turn_no, _, _)| *turn_no)
    } else {
        page.truncated_before_turn
    };
    let events = groups
        .into_iter()
        .skip(dropped)
        .flat_map(|(_, items, _)| items)
        .collect();
    (events, truncated, page.last_seq)
}
