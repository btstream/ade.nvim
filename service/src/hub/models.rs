//! Agent model and control catalog (PROTOCOL.md section 23).
//!
//! `models.cached` reads the persistent `model_catalog` table in
//! `threads.sqlite3`; `models.refresh` reuses a live session's controls or
//! probes an agent with a service-originated `session/new`, persists the
//! result and updates the requester. Passive capture from live sessions is
//! applied by the hub whenever the relay reports a controls update.

use std::collections::{HashMap, HashSet};
use std::sync::mpsc::{self, Sender};
use std::sync::Arc;
use std::thread::JoinHandle;
use std::time::Duration;

use serde_json::{json, Map, Value};
use tokio::time::Instant;

use crate::protocol::{
    failure, success, INVALID_PARAMS, METHOD_NOT_FOUND, MODELS_EXITED, MODELS_PROBE_FAILED,
    MODELS_TIMEOUT, MODELS_UNAVAILABLE, SPAWN_FAILED,
};
use crate::relay::{
    has_controls, merge_config_options, merge_modes, InstanceKey, ModelCapture, SessionControls,
};
use crate::thread_store::{self, ThreadStore};

#[cfg(unix)]
use crate::install;

use super::{now_ms, Hub};

const DEFAULT_TIMEOUT_MS: u64 = 30_000;
const MIN_TIMEOUT_MS: u64 = 1_000;
const MAX_TIMEOUT_MS: u64 = 120_000;

/// The model catalog state owned by the hub.
pub(crate) struct Models {
    calls: HashMap<u64, RefreshCall>,
    agents: HashMap<String, RunningAgent>,
    driver: HashMap<(String, u64), ModelsCall>,
    next_call: u64,
    /// In-memory view of `model_catalog`, kept in lockstep with the ordered
    /// background writer so `models.cached` and passive captures never touch
    /// SQLite on the hub task.
    catalog: ModelCatalog,
}

impl Models {
    pub(crate) fn new() -> Self {
        Self {
            calls: HashMap::new(),
            agents: HashMap::new(),
            driver: HashMap::new(),
            next_call: 0,
            catalog: ModelCatalog::new(),
        }
    }

    /// Load the persisted catalog off the reactor thread, then start the
    /// serialized writer thread. Called once when the hub starts.
    pub(crate) async fn init(&mut self, store: Arc<ThreadStore>) {
        let load_store = Arc::clone(&store);
        let rows = match tokio::task::spawn_blocking(move || load_store.get_all_models()).await {
            Ok(Ok(rows)) => rows,
            Ok(Err(error)) => {
                crate::svc_log!("nvim_ade_server: cannot load the model catalog: {error:#}");
                Vec::new()
            }
            Err(error) => {
                crate::svc_log!("nvim_ade_server: model catalog load task failed: {error}");
                Vec::new()
            }
        };
        self.catalog.load_rows(rows);
        self.catalog.start_writer(store);
    }

    /// A running refresh counts as busy for idle exit (PROTOCOL.md 8, 23).
    pub(crate) fn busy(&self) -> bool {
        !self.agents.is_empty()
    }

    /// When the hub must wake to expire the next running refresh.
    pub(crate) fn next_deadline(&self) -> Instant {
        self.agents
            .values()
            .map(|running| running.deadline)
            .min()
            .unwrap_or_else(|| Instant::now() + Duration::from_secs(3600))
    }
}

/// One write queued for the model-catalog writer thread.
enum ModelJob {
    Upsert {
        agent: String,
        json: String,
        updated_ms: i64,
    },
}

/// In-memory model catalog plus its ordered blocking writer.
struct ModelCatalog {
    entries: Map<String, Value>,
    writer: Option<ModelWriter>,
}

impl ModelCatalog {
    fn new() -> Self {
        Self {
            entries: Map::new(),
            writer: None,
        }
    }

    fn load_rows(&mut self, rows: Vec<(String, String)>) {
        for (agent, json) in rows {
            match thread_store::parse_entry(&json) {
                Some(entry) => {
                    self.entries.insert(agent, entry);
                }
                None => {
                    crate::svc_log!(
                        "nvim_ade_server: dropping an unreadable model catalog row for {agent}"
                    );
                }
            }
        }
    }

    fn start_writer(&mut self, store: Arc<ThreadStore>) {
        self.writer = Some(ModelWriter::start(store));
    }

    fn entries(&self) -> Map<String, Value> {
        self.entries.clone()
    }

    fn entry(&self, agent: &str) -> Option<Value> {
        self.entries.get(agent).cloned()
    }

    fn set(&mut self, agent: &str, entry: Value, now_ms: u64) {
        self.entries.insert(agent.to_string(), entry.clone());
        if let Some(writer) = &self.writer {
            writer.upsert(agent, entry.to_string(), now_ms as i64);
        }
    }
}

struct ModelWriter {
    sender: Option<Sender<ModelJob>>,
    handle: Option<JoinHandle<()>>,
}

impl ModelWriter {
    fn start(store: Arc<ThreadStore>) -> Self {
        let (sender, receiver) = mpsc::channel::<ModelJob>();
        let spawned = std::thread::Builder::new()
            .name("ade-model-catalog".to_string())
            .spawn(move || {
                while let Ok(job) = receiver.recv() {
                    match job {
                        ModelJob::Upsert {
                            agent,
                            json,
                            updated_ms,
                        } => {
                            if let Err(error) = store.upsert_model_entry(&agent, &json, updated_ms)
                            {
                                crate::svc_log!(
                                    "nvim_ade_server: cannot persist the model catalog for \
                                     {agent}: {error:#}"
                                );
                            }
                        }
                    }
                }
            });
        match spawned {
            Ok(handle) => Self {
                sender: Some(sender),
                handle: Some(handle),
            },
            Err(error) => {
                crate::svc_log!("nvim_ade_server: cannot start the model catalog writer: {error}");
                Self {
                    sender: None,
                    handle: None,
                }
            }
        }
    }

    fn upsert(&self, agent: &str, json: String, updated_ms: i64) {
        if let Some(sender) = &self.sender {
            let _ = sender.send(ModelJob::Upsert {
                agent: agent.to_string(),
                json,
                updated_ms,
            });
        }
    }
}

impl Drop for ModelWriter {
    fn drop(&mut self) {
        // Closing the channel lets the writer drain every queued write before
        // the service exits (graceful shutdown and idle exit both drop the hub).
        self.sender.take();
        if let Some(handle) = self.handle.take() {
            let _ = handle.join();
        }
    }
}

struct RefreshCall {
    conn: u64,
    id: Value,
    remaining: HashSet<String>,
    results: Map<String, Value>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ProbePhase {
    Initialize,
    SessionNew,
    DeleteSession,
    CloseSession,
}

struct RunningAgent {
    calls: Vec<u64>,
    instance: String,
    temporary: bool,
    deadline: Instant,
    phase: ProbePhase,
    cwd: String,
    probe_session: Option<String>,
    config_options: Option<Value>,
    modes: Option<Value>,
    failure: Option<(i64, String)>,
    can_delete: bool,
    can_close: bool,
}

enum ModelsCall {
    Initialize { agent: String },
    SessionNew { agent: String },
    CleanupDelete { agent: String, session: String },
    CleanupClose { agent: String, session: String },
}

struct AgentRequest {
    key: InstanceKey,
    env: Option<Vec<(String, String)>>,
    #[cfg(unix)]
    launch: Option<install::Launch>,
}

fn temporary_capabilities() -> Value {
    json!({
        "fs": { "readTextFile": false, "writeTextFile": false },
        "terminal": false,
    })
}

impl Hub {
    /// Dispatch `models.*` (PROTOCOL.md 23).
    pub(crate) fn handle_models_method(
        &mut self,
        conn: u64,
        method: &str,
        params: &Value,
        id: &Value,
    ) {
        match method {
            "models.cached" => self.models_cached(conn, id),
            "models.refresh" => self.models_refresh(conn, id, params),
            _ => self.send_to(conn, &failure(id, METHOD_NOT_FOUND, "method not found")),
        }
    }

    /// `models.cached`: answer from the hub's in-memory catalog (never blocks
    /// on SQLite) and encode `agents` as an object even when empty.
    fn models_cached(&mut self, conn: u64, id: &Value) {
        let agents = self.models.catalog.entries();
        self.send_to(conn, &success(id, json!({ "agents": agents })));
    }

    /// `models.refresh` (PROTOCOL.md 23).
    fn models_refresh(&mut self, conn: u64, id: &Value, params: &Value) {
        let (requests, force_probe, timeout) = match parse_refresh(params) {
            Ok(parsed) => parsed,
            Err(message) => {
                self.send_to(conn, &failure(id, INVALID_PARAMS, &message));
                return;
            }
        };
        self.models.next_call += 1;
        let call_id = self.models.next_call;
        if requests.is_empty() {
            self.send_to(conn, &success(id, json!({ "agents": {} })));
            return;
        }
        let call = RefreshCall {
            conn,
            id: id.clone(),
            remaining: requests
                .iter()
                .map(|request| request.key.agent.clone())
                .collect(),
            results: Map::new(),
        };
        self.models.calls.insert(call_id, call);

        for request in &requests {
            let agent = request.key.agent.clone();
            if let Some(running) = self.models.agents.get_mut(&agent) {
                running.calls.push(call_id);
                continue;
            }
            if !force_probe {
                if let Some(controls) = self.live_controls(request) {
                    let now = now_ms();
                    let entry = self.build_entry(
                        &agent,
                        controls.config_options,
                        controls.modes,
                        "live",
                        now,
                    );
                    self.persist_model_entry(&agent, &entry, now);
                    self.notify_model_success(&[call_id], &agent, &entry);
                    self.complete_model_agent(call_id, &agent, json!({ "ok": true }));
                    continue;
                }
            }

            let deadline = Instant::now() + timeout;
            let reusable = self.models_reusable_instance(request);
            let (instance, temporary, phase, can_delete, can_close) = match reusable {
                Some(instance) => {
                    let initialize = self
                        .instances
                        .get(&instance)
                        .and_then(|handle| handle.relay.initialize_result());
                    (
                        instance,
                        false,
                        ProbePhase::SessionNew,
                        initialize.is_some_and(|result| model_capability(result, "delete")),
                        initialize.is_some_and(|result| model_capability(result, "close")),
                    )
                }
                None => match self.spawn_models_instance(request) {
                    Ok(instance) => (instance, true, ProbePhase::Initialize, false, false),
                    Err(message) => {
                        self.fail_models_now(&agent, SPAWN_FAILED, &message, vec![call_id]);
                        continue;
                    }
                },
            };
            let cwd = request.key.cwd.clone();
            self.models.agents.insert(
                agent.clone(),
                RunningAgent {
                    calls: vec![call_id],
                    instance,
                    temporary,
                    deadline,
                    phase,
                    cwd,
                    probe_session: None,
                    config_options: None,
                    modes: None,
                    failure: None,
                    can_delete,
                    can_close,
                },
            );
            let sent = match phase {
                ProbePhase::Initialize => self.send_models_initialize(&agent),
                ProbePhase::SessionNew => self.send_models_new_session(&agent),
                ProbePhase::DeleteSession | ProbePhase::CloseSession => true,
            };
            if !sent {
                self.fail_models_agent(
                    &agent,
                    MODELS_EXITED,
                    "the agent process exited during the model refresh",
                );
            }
        }
    }

    /// A live, non-stopping, listed instance of the same agent, command and
    /// args whose relay has captured session controls.
    fn live_controls(&self, request: &AgentRequest) -> Option<SessionControls> {
        self.instances.values().find_map(|instance| {
            (!instance.stopping
                && instance.exited.get().is_none()
                && !instance.temporary
                && instance.key.agent == request.key.agent
                && instance.key.command == request.key.command
                && instance.key.args == request.key.args)
                .then(|| instance.relay.latest_controls())
                .flatten()
        })
    }

    /// A running initialized instance to probe on, exactly like the session
    /// catalog's reuse rule (any listed or unlisted, non-temporary instance).
    fn models_reusable_instance(&self, request: &AgentRequest) -> Option<String> {
        self.instances.values().find_map(|instance| {
            (!instance.stopping
                && instance.exited.get().is_none()
                && !instance.temporary
                && instance.key.agent == request.key.agent
                && instance.key.command == request.key.command
                && instance.key.args == request.key.args
                && instance.relay.initialize_result().is_some())
            .then(|| instance.id.clone())
        })
    }

    fn spawn_models_instance(&mut self, request: &AgentRequest) -> Result<String, String> {
        #[cfg(unix)]
        {
            self.spawn_catalog(
                request.key.clone(),
                request.env.clone(),
                request.launch.clone(),
            )
        }
        #[cfg(not(unix))]
        {
            self.spawn_catalog(request.key.clone(), request.env.clone())
        }
    }

    fn send_models_initialize(&mut self, agent: &str) -> bool {
        let Some(instance) = self
            .models
            .agents
            .get(agent)
            .map(|running| running.instance.clone())
        else {
            return false;
        };
        let params = json!({
            "protocolVersion": 1,
            "clientCapabilities": temporary_capabilities(),
        });
        self.send_models_service(
            &instance,
            "initialize",
            params,
            ModelsCall::Initialize {
                agent: agent.to_string(),
            },
        )
    }

    fn send_models_new_session(&mut self, agent: &str) -> bool {
        let Some((instance, cwd)) = self
            .models
            .agents
            .get(agent)
            .map(|running| (running.instance.clone(), running.cwd.clone()))
        else {
            return false;
        };
        self.send_models_service(
            &instance,
            "session/new",
            json!({ "cwd": cwd, "mcpServers": [] }),
            ModelsCall::SessionNew {
                agent: agent.to_string(),
            },
        )
    }

    fn send_models_cleanup(&mut self, agent: &str, delete: bool) -> bool {
        let Some((instance, session)) = self.models.agents.get(agent).and_then(|running| {
            running
                .probe_session
                .clone()
                .map(|session| (running.instance.clone(), session))
        }) else {
            return false;
        };
        if delete {
            self.send_models_service(
                &instance,
                "session/delete",
                json!({ "sessionId": session }),
                ModelsCall::CleanupDelete {
                    agent: agent.to_string(),
                    session,
                },
            )
        } else {
            self.send_models_service(
                &instance,
                "session/close",
                json!({ "sessionId": session }),
                ModelsCall::CleanupClose {
                    agent: agent.to_string(),
                    session,
                },
            )
        }
    }

    fn send_models_service(
        &mut self,
        instance: &str,
        method: &str,
        params: Value,
        call: ModelsCall,
    ) -> bool {
        let Some(handle) = self.instances.get_mut(instance) else {
            return false;
        };
        let (agent_id, frame) = handle.relay.service_probe_request(method, params);
        if !handle.control.send_frame(frame) {
            handle.relay.forget_service_request(agent_id);
            return false;
        }
        self.models
            .driver
            .insert((instance.to_string(), agent_id), call);
        true
    }

    /// Handle a response to a model-service request. Returns false when the
    /// id is not a model probe's.
    pub(crate) fn handle_models_service_response(
        &mut self,
        instance: &str,
        agent_id: u64,
        message: &Value,
    ) -> bool {
        let Some(call) = self.models.driver.remove(&(instance.to_string(), agent_id)) else {
            return false;
        };
        match call {
            ModelsCall::Initialize { agent } => {
                self.models_initialize_response(&agent, instance, message)
            }
            ModelsCall::SessionNew { agent } => {
                self.models_session_new_response(&agent, instance, message)
            }
            ModelsCall::CleanupDelete { agent, session } => {
                self.models_cleanup_response(&agent, instance, &session, message)
            }
            ModelsCall::CleanupClose { agent, session } => {
                self.models_cleanup_response(&agent, instance, &session, message)
            }
        }
        true
    }

    fn models_initialize_response(&mut self, agent: &str, instance: &str, message: &Value) {
        if !self
            .models
            .agents
            .get(agent)
            .is_some_and(|running| running.instance == instance)
        {
            return;
        }
        if self.models_deadline_passed(agent) {
            self.fail_models_agent(agent, MODELS_TIMEOUT, "the model catalog refresh timed out");
            return;
        }
        if let Some(error) = message.get("error") {
            let message = agent_error_message(error);
            self.fail_models_agent(agent, MODELS_PROBE_FAILED, &message);
            return;
        }
        let Some(result) = message.get("result") else {
            self.fail_models_agent(agent, MODELS_PROBE_FAILED, "the model probe failed");
            return;
        };
        let can_delete = model_capability(result, "delete");
        let can_close = model_capability(result, "close");
        if let Some(running) = self.models.agents.get_mut(agent) {
            running.can_delete = can_delete;
            running.can_close = can_close;
            running.phase = ProbePhase::SessionNew;
        }
        if !self.send_models_new_session(agent) {
            self.fail_models_agent(
                agent,
                MODELS_EXITED,
                "the agent process exited during the model refresh",
            );
        }
    }

    fn models_session_new_response(&mut self, agent: &str, instance: &str, message: &Value) {
        if !self
            .models
            .agents
            .get(agent)
            .is_some_and(|running| running.instance == instance)
        {
            return;
        }
        if self.models_deadline_passed(agent) {
            self.fail_models_agent(agent, MODELS_TIMEOUT, "the model catalog refresh timed out");
            return;
        }
        if let Some(error) = message.get("error") {
            let message = agent_error_message(error);
            self.fail_models_agent(agent, MODELS_PROBE_FAILED, &message);
            return;
        }
        let Some(result) = message.get("result") else {
            self.fail_models_agent(agent, MODELS_PROBE_FAILED, "the model probe failed");
            return;
        };
        let config_options = result
            .get("configOptions")
            .filter(|value| value.is_array())
            .cloned();
        let modes = result
            .get("modes")
            .filter(|value| !value.is_null())
            .cloned();
        let has_controls = has_controls(&config_options, &modes);
        let failure = (!has_controls).then(|| {
            (
                MODELS_UNAVAILABLE,
                "the agent reported no models or controls".to_string(),
            )
        });
        let session = result
            .get("sessionId")
            .and_then(Value::as_str)
            .map(str::to_string);
        let (can_delete, can_close) = match self.models.agents.get_mut(agent) {
            Some(running) => {
                running.config_options = config_options.clone();
                running.modes = modes.clone();
                running.probe_session = session.clone();
                running.failure = failure.clone();
                (running.can_delete, running.can_close)
            }
            None => return,
        };
        if session.is_some() && can_delete {
            if let Some(running) = self.models.agents.get_mut(agent) {
                running.phase = ProbePhase::DeleteSession;
            }
            if !self.send_models_cleanup(agent, true) {
                self.fail_models_agent(
                    agent,
                    MODELS_EXITED,
                    "the agent process exited during the model refresh",
                );
            }
            return;
        }
        if session.is_some() && can_close {
            if let Some(running) = self.models.agents.get_mut(agent) {
                running.phase = ProbePhase::CloseSession;
            }
            if !self.send_models_cleanup(agent, false) {
                self.fail_models_agent(
                    agent,
                    MODELS_EXITED,
                    "the agent process exited during the model refresh",
                );
            }
            return;
        }
        if let Some((code, message)) = failure {
            self.fail_models_agent(agent, code, &message);
            return;
        }
        self.succeed_models_agent(agent, config_options, modes);
    }

    fn models_cleanup_response(
        &mut self,
        agent: &str,
        instance: &str,
        session: &str,
        message: &Value,
    ) {
        if !self
            .models
            .agents
            .get(agent)
            .is_some_and(|running| running.instance == instance)
        {
            return;
        }
        if self.models_deadline_passed(agent) {
            self.fail_models_agent(agent, MODELS_TIMEOUT, "the model catalog refresh timed out");
            return;
        }
        if message.get("error").is_some() {
            crate::svc_log!(
                "nvim_ade_server: probe cleanup for {agent} ({session}) failed; \
                 continuing with the probe result"
            );
        } else if let Some(handle) = self.instances.get_mut(instance) {
            handle.relay.forget_session(session);
        }
        let (config_options, modes, failure) = match self.models.agents.get(agent) {
            Some(running) => (
                running.config_options.clone(),
                running.modes.clone(),
                running.failure.clone(),
            ),
            None => return,
        };
        if let Some((code, message)) = failure {
            self.fail_models_agent(agent, code, &message);
            return;
        }
        self.succeed_models_agent(agent, config_options, modes);
    }

    fn models_deadline_passed(&self, agent: &str) -> bool {
        self.models
            .agents
            .get(agent)
            .is_some_and(|running| Instant::now() >= running.deadline)
    }

    fn succeed_models_agent(
        &mut self,
        agent: &str,
        config_options: Option<Value>,
        modes: Option<Value>,
    ) {
        let Some(mut running) = self.models.agents.remove(agent) else {
            return;
        };
        self.models_drop_driver(&running.instance, agent);
        if running.temporary {
            self.stop_models_instance(&running.instance);
        }
        let now = now_ms();
        let entry = self.build_entry(agent, config_options, modes, "probe", now);
        self.persist_model_entry(agent, &entry, now);
        self.notify_model_success(&running.calls, agent, &entry);
        for call_id in running.calls.drain(..) {
            self.complete_model_agent(call_id, agent, json!({ "ok": true }));
        }
    }

    fn fail_models_agent(&mut self, agent: &str, code: i64, message: &str) {
        let Some(running) = self.models.agents.remove(agent) else {
            return;
        };
        self.models_drop_driver(&running.instance, agent);
        if running.temporary {
            self.stop_models_instance(&running.instance);
        }
        self.fail_models_now(agent, code, message, running.calls);
    }

    fn fail_models_now(&mut self, agent: &str, code: i64, message: &str, calls: Vec<u64>) {
        self.persist_model_error(agent, code, message);
        self.notify_model_error(&calls, agent, code, message);
        let result = json!({
            "ok": false,
            "error": { "code": code, "message": message },
        });
        for call_id in calls {
            self.complete_model_agent(call_id, agent, result.clone());
        }
    }

    fn models_drop_driver(&mut self, instance: &str, agent: &str) {
        let dropped: Vec<u64> = self
            .models
            .driver
            .iter()
            .filter(|((owner, _), call)| owner == instance && models_call_agent(call) == agent)
            .map(|((_, agent_id), _)| *agent_id)
            .collect();
        for agent_id in dropped {
            self.models.driver.remove(&(instance.to_string(), agent_id));
            if let Some(handle) = self.instances.get_mut(instance) {
                handle.relay.forget_service_request(agent_id);
            }
        }
    }

    fn notify_model_success(&mut self, calls: &[u64], agent: &str, entry: &Value) {
        let notification = json!({
            "jsonrpc": "2.0",
            "method": "models.updated",
            "params": { "agent": agent, "entry": entry },
        });
        self.notify_model_calls(calls, &notification);
    }

    fn notify_model_error(&mut self, calls: &[u64], agent: &str, code: i64, message: &str) {
        let notification = json!({
            "jsonrpc": "2.0",
            "method": "models.updated",
            "params": {
                "agent": agent,
                "error": { "code": code, "message": message },
            },
        });
        self.notify_model_calls(calls, &notification);
    }

    fn notify_model_calls(&mut self, calls: &[u64], notification: &Value) {
        let mut seen = HashSet::new();
        for call_id in calls {
            let Some(call) = self.models.calls.get(call_id) else {
                continue;
            };
            if seen.insert(call.conn) {
                self.send_to(call.conn, notification);
            }
        }
    }

    fn complete_model_agent(&mut self, call_id: u64, agent: &str, result: Value) {
        let Some(call) = self.models.calls.get_mut(&call_id) else {
            return;
        };
        call.remaining.remove(agent);
        call.results.insert(agent.to_string(), result);
        if !call.remaining.is_empty() {
            return;
        }
        let Some(call) = self.models.calls.remove(&call_id) else {
            return;
        };
        self.send_to(
            call.conn,
            &success(&call.id, json!({ "agents": call.results })),
        );
    }

    /// A refresh outlived its requesting connection: it still finishes and
    /// updates the cache, only its notifications and reply are dropped.
    pub(crate) fn models_connection_closed(&mut self, conn: u64) {
        let calls: Vec<u64> = self
            .models
            .calls
            .iter()
            .filter(|(_, call)| call.conn == conn)
            .map(|(id, _)| *id)
            .collect();
        for call_id in calls {
            let Some(call) = self.models.calls.remove(&call_id) else {
                continue;
            };
            for agent in call.remaining {
                if let Some(running) = self.models.agents.get_mut(&agent) {
                    running.calls.retain(|waiting| *waiting != call_id);
                }
            }
        }
    }

    /// An instance exited: a running probe on it fails with -32092.
    pub(crate) fn models_instance_exited(&mut self, instance: &str) {
        let dropped: Vec<u64> = self
            .models
            .driver
            .iter()
            .filter(|((owner, _), _)| owner == instance)
            .map(|((_, agent_id), _)| *agent_id)
            .collect();
        for agent_id in dropped {
            self.models.driver.remove(&(instance.to_string(), agent_id));
            if let Some(handle) = self.instances.get_mut(instance) {
                handle.relay.forget_service_request(agent_id);
            }
        }
        let agents: Vec<String> = self
            .models
            .agents
            .iter()
            .filter(|(_, running)| running.instance == instance)
            .map(|(agent, _)| agent.clone())
            .collect();
        for agent in agents {
            let Some(running) = self.models.agents.remove(&agent) else {
                continue;
            };
            self.fail_models_now(
                &agent,
                MODELS_EXITED,
                "the agent process exited during the model refresh",
                running.calls,
            );
        }
    }

    /// The expiry tick fails refreshes past their deadline with -32091.
    pub(crate) fn expire_models(&mut self) {
        let now = Instant::now();
        let expired: Vec<String> = self
            .models
            .agents
            .iter()
            .filter(|(_, running)| now >= running.deadline)
            .map(|(agent, _)| agent.clone())
            .collect();
        for agent in expired {
            self.fail_models_agent(
                &agent,
                MODELS_TIMEOUT,
                "the model catalog refresh timed out",
            );
        }
    }

    fn stop_models_instance(&mut self, instance: &str) {
        let Some(handle) = self.instances.get_mut(instance) else {
            return;
        };
        if handle.stopping {
            return;
        }
        handle.stopping = true;
        let control = handle.control.clone();
        let timeouts = self.timeouts;
        tokio::spawn(async move {
            control.stop(false, timeouts).await;
        });
    }

    /// Passive capture from a live session response or notification
    /// (PROTOCOL.md 23).
    pub(crate) fn capture_models_passive(&mut self, instance_id: &str, capture: &ModelCapture) {
        let Some(agent) = self
            .instances
            .get(instance_id)
            .filter(|instance| !instance.temporary)
            .map(|instance| instance.key.agent.clone())
        else {
            return;
        };
        self.apply_model_capture(&agent, capture);
    }

    fn apply_model_capture(&mut self, agent: &str, capture: &ModelCapture) {
        let usable = capture
            .config_options
            .as_ref()
            .is_some_and(|value| value.as_array().is_some_and(|items| !items.is_empty()))
            || capture.modes.as_ref().is_some_and(|value| !value.is_null())
            || capture.model_variant.is_some();
        if !usable {
            return;
        }
        let now = now_ms();
        let mut entry = self.build_entry(
            agent,
            capture.config_options.clone(),
            capture.modes.clone(),
            "live",
            now,
        );
        if let Some((model_id, variant_options)) = &capture.model_variant {
            let variants = entry
                .get_mut("model_variants")
                .and_then(Value::as_object_mut);
            if let Some(variants) = variants {
                let existing = variants
                    .get(model_id)
                    .and_then(|variant| variant.get("config_options"));
                let merged = merge_config_options(existing, Some(variant_options.clone()));
                variants.insert(model_id.clone(), json!({ "config_options": merged }));
            }
        }
        self.persist_model_entry(agent, &entry, now);
    }

    fn existing_model_entry(&self, agent: &str) -> Option<Value> {
        self.models.catalog.entry(agent)
    }

    fn build_entry(
        &self,
        agent: &str,
        config_options: Option<Value>,
        modes: Option<Value>,
        source: &str,
        now_ms: u64,
    ) -> Value {
        let existing = self.existing_model_entry(agent);
        let existing_object = existing.as_ref();
        let config_options = merge_config_options(
            existing_object.and_then(|entry| entry.get("config_options")),
            config_options,
        );
        let modes = merge_modes(existing_object.and_then(|entry| entry.get("modes")), modes);
        let variants = existing_object
            .and_then(|entry| entry.get("model_variants"))
            .filter(|value| value.is_object())
            .cloned()
            .unwrap_or_else(|| json!({}));
        json!({
            "agent": agent,
            "config_options": config_options,
            "modes": modes,
            "model_variants": variants,
            "updated_at": now_ms,
            "source": source,
            "error": Value::Null,
        })
    }

    fn persist_model_entry(&mut self, agent: &str, entry: &Value, now_ms: u64) {
        self.models.catalog.set(agent, entry.clone(), now_ms);
    }

    fn persist_model_error(&mut self, agent: &str, code: i64, message: &str) {
        let now = now_ms();
        let mut entry = self.existing_model_entry(agent).unwrap_or_else(|| {
            json!({
                "agent": agent,
                "config_options": [],
                "modes": Value::Null,
                "model_variants": {},
                "updated_at": now,
                "source": "probe",
                "error": Value::Null,
            })
        });
        if let Some(object) = entry.as_object_mut() {
            object.insert(
                "error".to_string(),
                json!({ "code": code, "message": message }),
            );
            object.insert("updated_at".to_string(), json!(now));
        }
        self.persist_model_entry(agent, &entry, now);
    }
}

fn models_call_agent(call: &ModelsCall) -> &str {
    match call {
        ModelsCall::Initialize { agent }
        | ModelsCall::SessionNew { agent }
        | ModelsCall::CleanupDelete { agent, .. }
        | ModelsCall::CleanupClose { agent, .. } => agent,
    }
}

fn parse_refresh(params: &Value) -> Result<(Vec<AgentRequest>, bool, Duration), String> {
    let params = params
        .as_object()
        .ok_or_else(|| "params must be an object".to_string())?;
    let agents = params
        .get("agents")
        .and_then(Value::as_array)
        .ok_or_else(|| "agents must be an array".to_string())?;
    let timeout = parse_timeout(params)?;
    let force_probe = match params.get("force_probe") {
        None | Some(Value::Null) => false,
        Some(Value::Bool(value)) => *value,
        Some(_) => return Err("force_probe must be a boolean".to_string()),
    };
    let mut requests = Vec::with_capacity(agents.len());
    let mut seen = HashSet::new();
    for (index, item) in agents.iter().enumerate() {
        let request = parse_agent_request(item, &format!("agents[{index}]"))?;
        if !seen.insert(request.key.agent.clone()) {
            return Err(format!("duplicate agent id {}", request.key.agent));
        }
        requests.push(request);
    }
    Ok((requests, force_probe, timeout))
}

fn parse_timeout(params: &Map<String, Value>) -> Result<Duration, String> {
    let milliseconds = match params.get("timeout_ms") {
        None | Some(Value::Null) => DEFAULT_TIMEOUT_MS,
        Some(value) => value
            .as_u64()
            .ok_or_else(|| "timeout_ms must be a non-negative integer".to_string())?
            .clamp(MIN_TIMEOUT_MS, MAX_TIMEOUT_MS),
    };
    Ok(Duration::from_millis(milliseconds))
}

fn parse_agent_request(item: &Value, label: &str) -> Result<AgentRequest, String> {
    let object = item
        .as_object()
        .ok_or_else(|| format!("{label} must be an object"))?;
    let agent = required_string(object, "agent", label)?;
    let command = required_string(object, "command", label)?;
    let cwd = required_string(object, "cwd", label)?;
    if !std::path::Path::new(&cwd).is_absolute() {
        return Err(format!("{label}.cwd must be an absolute path"));
    }
    let args = match object.get("args") {
        None | Some(Value::Null) => Vec::new(),
        Some(Value::Array(items)) => items
            .iter()
            .map(|item| {
                item.as_str()
                    .map(str::to_string)
                    .ok_or_else(|| format!("{label}.args must be strings"))
            })
            .collect::<Result<Vec<_>, _>>()?,
        Some(_) => return Err(format!("{label}.args must be an array")),
    };
    let env = crate::relay::parse_env(item).map_err(|error| error.to_string())?;
    #[cfg(unix)]
    let launch = match object.get("launch") {
        Some(value) if !value.is_null() => {
            Some(install::parse_launch(value).map_err(|error| format!("{label}.launch: {error}"))?)
        }
        _ => None,
    };
    Ok(AgentRequest {
        key: InstanceKey {
            agent,
            command,
            args,
            cwd,
            capabilities: temporary_capabilities(),
        },
        env,
        #[cfg(unix)]
        launch,
    })
}

fn required_string(
    object: &Map<String, Value>,
    field: &str,
    label: &str,
) -> Result<String, String> {
    object
        .get(field)
        .and_then(Value::as_str)
        .filter(|value| !value.is_empty())
        .map(str::to_string)
        .ok_or_else(|| format!("{label}.{field} must be a non-empty string"))
}

fn model_capability(result: &Value, name: &str) -> bool {
    result
        .get("agentCapabilities")
        .and_then(|capabilities| capabilities.get("sessionCapabilities"))
        .and_then(|capabilities| capabilities.get(name))
        .is_some_and(|value| !value.is_null() && *value != Value::Bool(false))
}

fn agent_error_message(error: &Value) -> String {
    error
        .get("message")
        .and_then(Value::as_str)
        .filter(|message| !message.is_empty())
        .unwrap_or("the model probe failed")
        .to_string()
}
