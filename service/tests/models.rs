#![cfg(unix)]
//! Integration tests for the agent model & control catalog (PROTOCOL.md 23).
//!
//! The real service binary talks to `tests/fixtures/models_agent.py`, a
//! scriptable ACP agent that reports controls, configurable session cleanup
//! and controllable failures. Every test uses a private temporary directory.

mod common;

use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use serde_json::{json, Value};

use common::{Client, TestServer};

const WAIT: Duration = Duration::from_secs(20);

fn fixture(name: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests")
        .join("fixtures")
        .join(name)
}

fn agent_script() -> String {
    fixture("models_agent.py").to_string_lossy().to_string()
}

fn merge(base: &mut Value, extra: Value) {
    if let (Value::Object(base), Value::Object(extra)) = (base, extra) {
        for (key, value) in extra {
            base.insert(key, value);
        }
    }
}

fn wait_for<T>(mut probe: impl FnMut() -> Option<T>, what: &str) -> T {
    let deadline = Instant::now() + WAIT;
    loop {
        if let Some(value) = probe() {
            return value;
        }
        if Instant::now() >= deadline {
            panic!("timed out waiting for {what}");
        }
        std::thread::sleep(Duration::from_millis(20));
    }
}

struct Server {
    server: TestServer,
    client: Client,
    log: PathBuf,
    work: PathBuf,
}

impl Server {
    fn new(label: &str) -> Self {
        Self::with_env(label, &[], &[])
    }

    fn with_env(label: &str, args: &[&str], env: &[(&str, &str)]) -> Self {
        let server = if args.is_empty() && env.is_empty() {
            TestServer::start(label)
        } else {
            TestServer::start_with(label, args, env)
        };
        let work = server.dir().join("work");
        std::fs::create_dir_all(&work).expect("work dir");
        let log = server.dir().join("models-agent.log");
        let mut client = server.connect();
        let hello = client.hello(&server.token(), nvim_ade_server::API_VERSION);
        assert!(hello["result"].is_object(), "hello: {hello}");
        Self {
            server,
            client,
            log,
            work,
        }
    }

    fn env(&self, extra: Value) -> Value {
        let mut env = json!({
            "PATH": std::env::var("PATH").unwrap_or_default(),
            "HOME": self.server.dir().to_string_lossy(),
            "MODELS_AGENT_LOG": self.log.to_string_lossy(),
        });
        merge(&mut env, extra);
        env
    }

    fn launch(&self, agent: &str, cwd: &Path, env: Value) -> Value {
        json!({
            "agent": agent,
            "command": "python3",
            "args": [agent_script()],
            "cwd": cwd.to_string_lossy(),
            "env": env,
        })
    }

    fn refresh(
        &mut self,
        id: i64,
        agents: Vec<Value>,
        force_probe: Option<bool>,
        timeout: Option<u64>,
    ) -> Value {
        let mut params = json!({ "agents": agents });
        if let Some(force) = force_probe {
            params["force_probe"] = json!(force);
        }
        if let Some(timeout) = timeout {
            params["timeout_ms"] = json!(timeout);
        }
        self.client.request(id, "models.refresh", params)
    }

    fn cached(&mut self, id: i64) -> Value {
        let response = self.client.request(id, "models.cached", json!({}));
        response.get("result").cloned().unwrap_or(Value::Null)
    }

    fn updated(&mut self) -> Vec<Value> {
        let mut notifications = Vec::new();
        while let Some(frame) = self.client.try_next_notification(Duration::from_millis(20)) {
            if frame["method"] == "models.updated" {
                notifications.push(frame["params"].clone());
            }
        }
        notifications
    }

    fn log_events(&self) -> Vec<Value> {
        let Ok(text) = std::fs::read_to_string(&self.log) else {
            return Vec::new();
        };
        text.lines()
            .filter_map(|line| serde_json::from_str(line).ok())
            .collect()
    }

    fn log_count(&self, event: &str) -> usize {
        self.log_events()
            .iter()
            .filter(|value| value["event"] == event)
            .count()
    }

    fn wait_log(&self, event: &str, count: usize) {
        wait_for(
            || (self.log_count(event) >= count).then_some(()),
            &format!("{count} {event} log lines"),
        );
    }

    fn list(&mut self) -> Vec<Value> {
        self.client
            .request(90, "agent.list", json!({}))
            .get("result")
            .and_then(|result| result.get("instances"))
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default()
    }

    fn attach(&mut self, env: Value) -> String {
        attach_agent(&mut self.client, &self.work, env, "fake")
    }
}

fn tunnel_call(client: &mut Client, instance: &str, id: i64, method: &str, params: Value) -> Value {
    client.notify(
        "tunnel.send",
        json!({
            "instance": instance,
            "message": { "jsonrpc": "2.0", "id": id, "method": method, "params": params },
        }),
    );
    loop {
        let received = client.next_tunnel_recv(Duration::from_secs(20));
        let message = &received["message"];
        if message.get("id") == Some(&json!(id)) && message.get("method").is_none() {
            return message.clone();
        }
    }
}

fn attach_agent(client: &mut Client, work: &Path, env: Value, agent: &str) -> String {
    let attached = client.request(
        5,
        "agent.attach",
        json!({
            "key": {
                "agent": agent,
                "command": "python3",
                "args": [agent_script()],
                "cwd": work.to_string_lossy(),
            },
            "client_capabilities": {},
            "env": env,
        }),
    );
    let instance = attached["result"]["instance"]
        .as_str()
        .unwrap_or_else(|| panic!("attach: {attached}"))
        .to_string();
    tunnel_call(
        client,
        &instance,
        10,
        "initialize",
        json!({"protocolVersion": 1, "clientCapabilities": {}}),
    );
    instance
}

fn shutdown(server: &mut TestServer) {
    let mut client = server.connect();
    let hello = client.hello(&server.token(), nvim_ade_server::API_VERSION);
    assert!(hello["result"].is_object(), "hello: {hello}");
    let response = client.request(99, "shutdown", json!({}));
    assert_eq!(response["result"], json!({}), "{response}");
    let code = server.wait_for_exit(Duration::from_secs(15));
    assert_eq!(code, Some(0), "shutdown exits cleanly");
}

#[test]
fn cached_is_empty_and_refresh_persists_across_a_restart() {
    let mut server = Server::new("models-persist");
    let cached = server.cached(1);
    assert!(cached["agents"].is_object(), "{cached}");
    assert!(
        cached["agents"]
            .as_object()
            .is_some_and(|agents| agents.is_empty()),
        "{cached}"
    );

    let env = server.env(json!({}));
    let response = server.refresh(
        2,
        vec![server.launch("fake", &server.work, env)],
        None,
        None,
    );
    assert_eq!(
        response["result"]["agents"]["fake"]["ok"], true,
        "{response}"
    );
    let updates = server.updated();
    assert_eq!(updates.len(), 1, "{updates:?}");
    assert_eq!(updates[0]["agent"], "fake");
    let entry = &updates[0]["entry"];
    assert_eq!(entry["agent"], "fake");
    assert_eq!(entry["source"], "probe");
    assert_eq!(entry["error"], Value::Null);
    assert!(entry["config_options"].is_array(), "{entry}");
    assert_eq!(entry["config_options"][0]["id"], "model");
    assert_eq!(entry["modes"]["currentModeId"], "ask");
    assert!(entry["model_variants"].is_object(), "{entry}");
    assert!(entry["updated_at"].as_u64().is_some(), "{entry}");

    // The probe creates a session and cleans it up via session/delete.
    server.wait_log("session/new", 1);
    server.wait_log("session/delete", 1);
    assert_eq!(server.log_count("session/close"), 0);
    server.wait_log("exit", 1);

    let cached = server.cached(3);
    assert_eq!(cached["agents"]["fake"]["source"], "probe");
    assert_eq!(cached["agents"]["fake"]["config_options"][0]["id"], "model");

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let db = server.server.dir().join("threads.sqlite3");
        assert!(db.exists(), "threads.sqlite3 lives in the state dir");
        let mode = std::fs::metadata(&db)
            .expect("thread store metadata")
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(mode, 0o600);
    }

    let dir = server.server.temp_dir();
    shutdown(&mut server.server);
    let restarted = TestServer::start_in_dir(dir, "models-persist-restart", &[], &[]);
    let mut client = restarted.connect();
    let hello = client.hello(&restarted.token(), nvim_ade_server::API_VERSION);
    assert!(hello["result"].is_object(), "hello: {hello}");
    let cached = client.request(2, "models.cached", json!({}));
    assert_eq!(cached["result"]["agents"]["fake"]["source"], "probe");
    assert_eq!(
        cached["result"]["agents"]["fake"]["config_options"][0]["currentValue"],
        "m1"
    );
}

#[test]
fn probe_cleanup_uses_close_when_delete_is_not_advertised() {
    let mut server = Server::new("models-close");
    let env = server.env(json!({"MODELS_AGENT_NO_DELETE": "1"}));
    let response = server.refresh(
        2,
        vec![server.launch("fake", &server.work, env)],
        None,
        Some(5000),
    );
    assert_eq!(
        response["result"]["agents"]["fake"]["ok"], true,
        "{response}"
    );
    let updates = server.updated();
    assert_eq!(updates.len(), 1, "{updates:?}");
    assert_eq!(updates[0]["entry"]["source"], "probe");
    server.wait_log("session/delete", 0);
    server.wait_log("session/close", 1);
    assert_eq!(server.log_count("session/delete"), 0);
    server.wait_log("exit", 1);
    assert!(server.list().is_empty());
}

#[test]
fn probe_without_controls_fails_with_unavailable() {
    let mut server = Server::new("models-no-controls");
    let env = server.env(json!({
        "MODELS_AGENT_NO_CONTROLS": "1",
        "MODELS_AGENT_NO_MODES": "1",
    }));
    let response = server.refresh(
        2,
        vec![server.launch("fake", &server.work, env)],
        None,
        Some(5000),
    );
    let result = &response["result"]["agents"]["fake"];
    assert_eq!(result["ok"], false, "{response}");
    assert_eq!(result["error"]["code"], -32093, "{response}");
    let updates = server.updated();
    assert_eq!(updates.len(), 1);
    assert_eq!(updates[0]["error"]["code"], -32093);
    server.wait_log("exit", 1);
}

#[test]
fn probe_session_new_error_fails_with_probe_failed() {
    let mut server = Server::new("models-new-error");
    let env = server.env(json!({"MODELS_AGENT_NEW_ERROR": "401:auth required"}));
    let response = server.refresh(
        2,
        vec![server.launch("fake", &server.work, env)],
        None,
        Some(5000),
    );
    let result = &response["result"]["agents"]["fake"];
    assert_eq!(result["ok"], false, "{response}");
    assert_eq!(result["error"]["code"], -32090, "{response}");
    assert_eq!(result["error"]["message"], "auth required");
    server.wait_log("exit", 1);
}

#[test]
fn refresh_reuses_live_session_controls_and_force_probe_reprobes() {
    let mut server = Server::new("models-live-reuse");
    let env = server.env(json!({}));
    let instance = server.attach(env.clone());
    let created = tunnel_call(
        &mut server.client,
        &instance,
        11,
        "session/new",
        json!({"cwd": server.work.to_string_lossy(), "mcpServers": []}),
    );
    let session_id = created["result"]["sessionId"]
        .as_str()
        .expect("session id")
        .to_string();
    assert!(created["result"].is_object(), "{created}");

    // Passive capture from the live session/new already filled the catalog.
    let cached = server.cached(12);
    assert_eq!(cached["agents"]["fake"]["source"], "live", "{cached}");
    assert_eq!(cached["agents"]["fake"]["modes"]["currentModeId"], "ask");

    let initializations = server.log_count("initialize");
    let new_sessions = server.log_count("session/new");
    let response = server.refresh(
        2,
        vec![server.launch("fake", &server.work, env.clone())],
        None,
        Some(5000),
    );
    assert_eq!(
        response["result"]["agents"]["fake"]["ok"], true,
        "{response}"
    );
    let updates = server.updated();
    assert_eq!(updates.len(), 1, "{updates:?}");
    assert_eq!(updates[0]["entry"]["source"], "live");
    assert_eq!(server.log_count("initialize"), initializations);
    assert_eq!(server.log_count("session/new"), new_sessions);
    assert_eq!(server.log_count("session/delete"), 0);

    // force_probe probes the already-initialized live instance and cleans up.
    let response = server.refresh(
        3,
        vec![server.launch("fake", &server.work, env)],
        Some(true),
        Some(5000),
    );
    assert_eq!(
        response["result"]["agents"]["fake"]["ok"], true,
        "{response}"
    );
    let updates = server.updated();
    assert_eq!(updates.len(), 1, "{updates:?}");
    assert_eq!(updates[0]["entry"]["source"], "probe");
    assert_eq!(server.log_count("initialize"), initializations);
    assert_eq!(server.log_count("session/new"), new_sessions + 1);
    let deletes = server
        .log_events()
        .into_iter()
        .filter(|value| value["event"] == "session/delete")
        .collect::<Vec<_>>();
    assert_eq!(deletes.len(), 1, "{deletes:?}");
    assert_eq!(deletes[0]["params"]["sessionId"], "model-session-2");
    // The live session that was reused for the probe stays alive.
    let alive = server.cached(4);
    assert_eq!(alive["agents"]["fake"]["config_options"][0]["id"], "model");
    let _ = session_id;

    let listed = server.list();
    assert_eq!(listed.len(), 1, "{listed:?}");
    assert_eq!(listed[0]["instance"], instance);
    assert_eq!(listed[0]["stopping"], false);
}

#[test]
fn passive_capture_records_config_updates_and_model_variants() {
    let mut server = Server::new("models-passive");
    let env = server.env(json!({}));
    let instance = server.attach(env);
    let created = tunnel_call(
        &mut server.client,
        &instance,
        11,
        "session/new",
        json!({"cwd": server.work.to_string_lossy(), "mcpServers": []}),
    );
    let session_id = created["result"]["sessionId"]
        .as_str()
        .expect("session id")
        .to_string();
    let cached = server.cached(12);
    let entry = &cached["agents"]["fake"];
    assert_eq!(entry["source"], "live");
    assert_eq!(entry["config_options"][0]["currentValue"], "m1");
    assert_eq!(entry["modes"]["currentModeId"], "ask");

    let changed = tunnel_call(
        &mut server.client,
        &instance,
        13,
        "session/set_config_option",
        json!({"sessionId": session_id, "configId": "model", "value": "m2"}),
    );
    let config_options = changed["result"]["configOptions"].clone();
    assert_eq!(config_options[0]["currentValue"], "m2", "{changed}");

    let cached = server.cached(14);
    let entry = &cached["agents"]["fake"];
    assert_eq!(entry["config_options"][0]["currentValue"], "m2", "{entry}");
    assert_eq!(
        entry["model_variants"]["m2"]["config_options"], config_options,
        "the model variant captures the set_config_option response: {entry}"
    );
    // The active binding's modes stayed intact through the config change.
    assert_eq!(entry["modes"]["currentModeId"], "ask");
}

#[test]
fn passive_capture_accepts_config_option_update_notifications() {
    let mut server = Server::new("models-passive-update");
    let env = server.env(json!({"MODELS_AGENT_UPDATE_CONFIG": "1"}));
    let instance = server.attach(env);
    let _ = tunnel_call(
        &mut server.client,
        &instance,
        11,
        "session/new",
        json!({"cwd": server.work.to_string_lossy(), "mcpServers": []}),
    );
    let deadline = Instant::now() + WAIT;
    let entry = loop {
        let cached = server.cached(12);
        if cached["agents"]["fake"]["config_options"][0]["currentValue"] == "m2" {
            break cached["agents"]["fake"].clone();
        }
        if Instant::now() >= deadline {
            panic!("timed out waiting for the config_option_update capture: {cached}");
        }
        std::thread::sleep(Duration::from_millis(20));
    };
    assert_eq!(entry["source"], "live");
    assert_eq!(entry["config_options"][1]["currentValue"], "high");
}

#[test]
fn concurrent_refreshes_of_one_agent_join() {
    let mut first = Server::new("models-join");
    let env = first.env(json!({"MODELS_AGENT_NEW_DELAY": "0.4"}));
    let launch = first.launch("fake", &first.work, env);
    let params = json!({ "agents": [launch], "timeout_ms": 5000 });

    let mut second = first.server.connect();
    let hello = second.hello(&first.server.token(), nvim_ade_server::API_VERSION);
    assert!(hello["result"].is_object(), "hello: {hello}");

    first.client.send(&json!({
        "jsonrpc": "2.0", "id": 20, "method": "models.refresh", "params": params.clone(),
    }));
    second.send(&json!({
        "jsonrpc": "2.0", "id": 21, "method": "models.refresh", "params": params,
    }));

    let first_notification = first.client.next_notification(WAIT);
    assert_eq!(first_notification["method"], "models.updated");
    assert_eq!(first_notification["params"]["agent"], "fake");
    let first_response = wait_for(|| first.client.take_response(20), "the first refresh reply");
    assert_eq!(
        first_response["result"]["agents"]["fake"]["ok"], true,
        "{first_response}"
    );

    let second_notification = second.next_notification(WAIT);
    assert_eq!(second_notification["method"], "models.updated");
    assert_eq!(second_notification["params"]["agent"], "fake");
    let second_response = wait_for(|| second.take_response(21), "the joining refresh reply");
    assert_eq!(
        second_response["result"]["agents"]["fake"]["ok"], true,
        "{second_response}"
    );

    assert_eq!(first.log_count("initialize"), 1);
    assert_eq!(first.log_count("session/new"), 1);
    assert_eq!(first.log_count("session/delete"), 1);
    first.wait_log("exit", 1);
}

#[test]
fn refresh_timeout_is_reported_and_stops_the_probe() {
    let mut server = Server::new("models-timeout");
    let env = server.env(json!({"MODELS_AGENT_NEW_DELAY": "30"}));
    let started = Instant::now();
    let response = server.refresh(
        2,
        vec![server.launch("fake", &server.work, env)],
        None,
        Some(1000),
    );
    let result = &response["result"]["agents"]["fake"];
    assert_eq!(result["ok"], false, "{response}");
    assert_eq!(result["error"]["code"], -32091, "{response}");
    assert!(
        started.elapsed() < Duration::from_secs(5),
        "the model timer must fire near timeout_ms"
    );
    let updates = server.updated();
    assert_eq!(updates.len(), 1);
    assert_eq!(updates[0]["error"]["code"], -32091);
    server.wait_log("terminated", 1);
    let cached = server.cached(3);
    assert_eq!(cached["agents"]["fake"]["error"]["code"], -32091);
}

#[test]
fn refresh_reports_agent_exit_during_probe() {
    let mut server = Server::new("models-exit");
    let env = server.env(json!({"MODELS_AGENT_EXIT_ON_NEW": "1"}));
    let response = server.refresh(
        2,
        vec![server.launch("fake", &server.work, env)],
        None,
        Some(5000),
    );
    let result = &response["result"]["agents"]["fake"];
    assert_eq!(result["ok"], false, "{response}");
    assert_eq!(result["error"]["code"], -32092, "{response}");
    let updates = server.updated();
    assert_eq!(updates.len(), 1);
    assert_eq!(updates[0]["error"]["code"], -32092);
}

#[test]
fn agent_list_includes_empty_threads_and_null_team() {
    let mut server = Server::new("models-agent-list");
    let env = server.env(json!({}));
    let instance = server.attach(env);
    let listed = server.list();
    assert_eq!(listed.len(), 1, "{listed:?}");
    assert_eq!(listed[0]["instance"], instance);
    assert_eq!(listed[0]["threads"], json!([]), "{listed:?}");
    assert_eq!(listed[0]["team"], Value::Null, "{listed:?}");
}

#[test]
fn models_work_with_the_event_log_disabled_and_validate_params() {
    let mut server = Server::with_env("models-log-off", &["--event-log", "off"], &[]);
    let hello = server
        .client
        .hello(&server.server.token(), nvim_ade_server::API_VERSION);
    let features = hello["result"]["features"]
        .as_array()
        .expect("features array");
    for feature in ["threads", "models"] {
        assert!(
            features.iter().any(|value| value == feature),
            "the {feature} feature must be present without the log: {hello}"
        );
    }
    let env = server.env(json!({}));
    let launch = server.launch("fake", &server.work, env);
    let duplicate = server.refresh(2, vec![launch.clone(), launch.clone()], None, None);
    assert_eq!(duplicate["error"]["code"], -32602, "{duplicate}");
    assert!(
        server.log_events().is_empty(),
        "nothing is spawned for invalid params"
    );

    let response = server.refresh(3, vec![launch], None, Some(5000));
    assert_eq!(
        response["result"]["agents"]["fake"]["ok"], true,
        "{response}"
    );
    let cached = server.cached(4);
    assert_eq!(cached["agents"]["fake"]["source"], "probe");
    server.wait_log("exit", 1);
}

#[test]
fn force_probe_without_cleanup_capabilities_does_not_pollute_live_session_state() {
    let mut server = Server::new("models-probe-invisible");
    let env = server.env(json!({
        "MODELS_AGENT_NO_DELETE": "1",
        "MODELS_AGENT_NO_CLOSE": "1",
        "MODELS_AGENT_PROBE_VARIANT": "1",
    }));
    let instance = server.attach(env.clone());
    let created = tunnel_call(
        &mut server.client,
        &instance,
        11,
        "session/new",
        json!({"cwd": server.work.to_string_lossy(), "mcpServers": []}),
    );
    assert_eq!(created["result"]["sessionId"], "model-session-1");
    let cached = server.cached(12);
    assert_eq!(cached["agents"]["fake"]["source"], "live", "{cached}");
    assert_eq!(
        cached["agents"]["fake"]["config_options"][0]["currentValue"],
        "m1"
    );
    let listed = server.list();
    assert_eq!(listed.len(), 1, "{listed:?}");
    assert_eq!(listed[0]["sessions"], 1, "one live session: {listed:?}");

    // The probe uses the live initialized instance, creates a second session
    // and has no cleanup capability; it must stay invisible to the relay.
    let response = server.refresh(
        2,
        vec![server.launch("fake", &server.work, env.clone())],
        Some(true),
        Some(5000),
    );
    assert_eq!(
        response["result"]["agents"]["fake"]["ok"], true,
        "{response}"
    );
    let updates = server.updated();
    assert_eq!(updates.len(), 1, "{updates:?}");
    let entry = &updates[0]["entry"];
    assert_eq!(entry["source"], "probe");
    assert_eq!(entry["config_options"][0]["currentValue"], "m2", "{entry}");
    assert_eq!(entry["modes"]["currentModeId"], "code", "{entry}");

    let listed = server.list();
    assert_eq!(listed.len(), 1, "{listed:?}");
    assert_eq!(listed[0]["instance"], instance);
    assert_eq!(
        listed[0]["sessions"], 1,
        "the probe session must not leak into relay.sessions: {listed:?}"
    );
    assert_eq!(server.log_count("session/new"), 2);
    assert_eq!(server.log_count("session/delete"), 0);
    assert_eq!(server.log_count("session/close"), 0);

    // A normal refresh reuses the live session's controls (m1/ask), proving
    // the probe did not overwrite relay.controls either.
    let response = server.refresh(
        3,
        vec![server.launch("fake", &server.work, env)],
        None,
        Some(5000),
    );
    assert_eq!(
        response["result"]["agents"]["fake"]["ok"], true,
        "{response}"
    );
    let updates = server.updated();
    assert_eq!(updates.len(), 1, "{updates:?}");
    let entry = &updates[0]["entry"];
    assert_eq!(entry["source"], "live", "{entry}");
    assert_eq!(
        entry["config_options"][0]["currentValue"], "m1",
        "live controls must survive a probe: {entry}"
    );
    assert_eq!(
        entry["modes"]["currentModeId"], "ask",
        "live modes must survive a probe: {entry}"
    );
}

#[test]
fn failed_probes_preserve_cached_controls_and_unavailable_cleans_up() {
    let mut server = Server::new("models-fail-preserve");
    let ok_env = server.env(json!({}));
    let ok = server.refresh(
        2,
        vec![server.launch("fake", &server.work, ok_env)],
        None,
        Some(5000),
    );
    assert_eq!(ok["result"]["agents"]["fake"]["ok"], true, "{ok}");
    let _ = server.updated();
    server.wait_log("exit", 1);
    let baseline = server.cached(3);
    let entry = &baseline["agents"]["fake"];
    assert_eq!(entry["source"], "probe");
    assert_eq!(entry["config_options"][0]["currentValue"], "m1");
    assert_eq!(entry["modes"]["currentModeId"], "ask");
    assert_eq!(server.log_count("session/delete"), 1);

    // -32090: session/new returns an error; cached controls stay.
    let error_env = server.env(json!({"MODELS_AGENT_NEW_ERROR": "401:auth required"}));
    let response = server.refresh(
        4,
        vec![server.launch("fake", &server.work, error_env)],
        None,
        Some(5000),
    );
    let result = &response["result"]["agents"]["fake"];
    assert_eq!(result["error"]["code"], -32090, "{response}");
    let cached = server.cached(5);
    let entry = &cached["agents"]["fake"];
    assert_eq!(entry["config_options"][0]["currentValue"], "m1", "{entry}");
    assert_eq!(entry["modes"]["currentModeId"], "ask", "{entry}");
    assert_eq!(entry["error"]["code"], -32090, "{entry}");

    // -32091: timeout; cached controls stay.
    let slow_env = server.env(json!({"MODELS_AGENT_NEW_DELAY": "30"}));
    let response = server.refresh(
        6,
        vec![server.launch("fake", &server.work, slow_env)],
        None,
        Some(1000),
    );
    let result = &response["result"]["agents"]["fake"];
    assert_eq!(result["error"]["code"], -32091, "{response}");
    let cached = server.cached(7);
    let entry = &cached["agents"]["fake"];
    assert_eq!(entry["config_options"][0]["currentValue"], "m1", "{entry}");
    assert_eq!(entry["modes"]["currentModeId"], "ask", "{entry}");
    assert_eq!(entry["error"]["code"], -32091, "{entry}");
    server.wait_log("terminated", 1);

    // -32093: no controls, but session/new returned a sessionId; cleanup must
    // still run (delete is advertised by default) and cached controls stay.
    let none_env = server.env(json!({
        "MODELS_AGENT_NO_CONTROLS": "1",
        "MODELS_AGENT_NO_MODES": "1",
    }));
    let deletes_before = server.log_count("session/delete");
    let response = server.refresh(
        8,
        vec![server.launch("fake", &server.work, none_env)],
        None,
        Some(5000),
    );
    let result = &response["result"]["agents"]["fake"];
    assert_eq!(result["error"]["code"], -32093, "{response}");
    server.wait_log("session/delete", deletes_before + 1);
    let cached = server.cached(9);
    let entry = &cached["agents"]["fake"];
    assert_eq!(entry["config_options"][0]["currentValue"], "m1", "{entry}");
    assert_eq!(entry["modes"]["currentModeId"], "ask", "{entry}");
    assert_eq!(entry["error"]["code"], -32093, "{entry}");
    assert_eq!(entry["source"], "probe", "{entry}");
}

#[test]
fn refresh_finishes_after_requesting_connection_closes() {
    let mut server = Server::new("models-closed");
    let env = server.env(json!({"MODELS_AGENT_NEW_DELAY": "0.8"}));
    let cwd = server.work.clone();
    let params = json!({
        "agents": [server.launch("fake", &cwd, env)],
        "timeout_ms": 5000,
    });
    server.client.send(&json!({
        "jsonrpc": "2.0", "id": 20, "method": "models.refresh", "params": params,
    }));
    server.wait_log("session/new", 1);
    server.client.disconnect();

    let mut observer = server.server.connect();
    let hello = observer.hello(&server.server.token(), nvim_ade_server::API_VERSION);
    assert!(hello["result"].is_object(), "hello: {hello}");
    let cached = wait_for(
        || {
            observer.send(&json!({
                "jsonrpc": "2.0", "id": 3, "method": "models.cached", "params": {},
            }));
            let response = loop {
                match observer.try_recv(Duration::from_secs(5)) {
                    Some(frame)
                        if frame.get("method").is_none() && frame.get("id") == Some(&json!(3)) =>
                    {
                        break frame;
                    }
                    Some(_) => continue,
                    None => panic!(
                        "models.cached got no response; server stderr:\n{}",
                        server.server.stderr()
                    ),
                }
            };
            let result = response.get("result")?.clone();
            (result["agents"]["fake"]["source"] == "probe").then_some(result)
        },
        "the refresh result after the requester closed",
    );
    assert_eq!(
        cached["agents"]["fake"]["config_options"][0]["currentValue"], "m1",
        "{cached}"
    );
    server.wait_log("session/delete", 1);
    let listed = observer.request(90, "agent.list", json!({}));
    assert!(
        listed["result"]["instances"]
            .as_array()
            .is_some_and(Vec::is_empty),
        "{listed}"
    );
}

#[test]
fn idle_exit_waits_for_a_running_refresh_and_persists_the_result() {
    let mut server = Server::with_env("models-idle", &["--idle-timeout", "0.5"], &[]);
    let env = server.env(json!({"MODELS_AGENT_NEW_DELAY": "1.5"}));
    let cwd = server.work.clone();
    let params = json!({
        "agents": [server.launch("fake", &cwd, env)],
        "timeout_ms": 5000,
    });
    let started = Instant::now();
    server.client.send(&json!({
        "jsonrpc": "2.0", "id": 20, "method": "models.refresh", "params": params,
    }));
    server.wait_log("session/new", 1);
    server.client.disconnect();
    let code = server.server.wait_for_exit(Duration::from_secs(15));
    assert!(
        code.is_some(),
        "the service must idle-exit after the refresh; stderr:\n{}",
        server.server.stderr()
    );
    assert!(
        started.elapsed() >= Duration::from_millis(1500),
        "idle exit must wait for the running refresh (took {:?})",
        started.elapsed()
    );

    let dir = server.server.temp_dir();
    let restarted = TestServer::start_in_dir(dir, "models-idle-restart", &[], &[]);
    let mut client = restarted.connect();
    let hello = client.hello(&restarted.token(), nvim_ade_server::API_VERSION);
    assert!(hello["result"].is_object(), "hello: {hello}");
    let cached = client.request(2, "models.cached", json!({}));
    assert_eq!(
        cached["result"]["agents"]["fake"]["source"], "probe",
        "the refresh finished before idle exit and was flushed: {cached}"
    );
}
