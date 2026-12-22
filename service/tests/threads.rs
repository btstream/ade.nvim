#![cfg(unix)]
//! Integration tests for shared threads (PROTOCOL.md section 22).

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
    fixture("threads_agent.py").to_string_lossy().to_string()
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

fn shutdown(server: &mut TestServer) {
    let mut client = server.connect();
    let hello = client.hello(&server.token(), nvim_ade_server::API_VERSION);
    assert!(hello["result"].is_object(), "hello: {hello}");
    let response = client.request(99, "shutdown", json!({}));
    assert_eq!(response["result"], json!({}), "{response}");
    let code = server.wait_for_exit(Duration::from_secs(15));
    assert_eq!(code, Some(0), "shutdown exits cleanly");
}

struct Server {
    server: TestServer,
    client: Client,
    log: PathBuf,
    work: PathBuf,
    other: PathBuf,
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
        let other = server.dir().join("other");
        std::fs::create_dir_all(&work).expect("work dir");
        std::fs::create_dir_all(&other).expect("other dir");
        let log = server.dir().join("threads-agent.log");
        let mut client = server.connect();
        let hello = client.hello(&server.token(), nvim_ade_server::API_VERSION);
        assert!(hello["result"].is_object(), "hello: {hello}");
        Self {
            server,
            client,
            log,
            work,
            other,
        }
    }

    fn agent_env(&self, name: &str, session: &str, sequence: Value) -> Value {
        json!({
            "PATH": std::env::var("PATH").unwrap_or_default(),
            "HOME": self.server.dir().to_string_lossy(),
            "THREADS_AGENT_LOG": self.log.to_string_lossy(),
            "THREADS_AGENT_NAME": name,
            "THREADS_AGENT_SESSION": session,
            "THREADS_AGENT_SEQUENCE": sequence.to_string(),
        })
    }

    fn attach(&mut self, agent: &str, session: &str, sequence: Value) -> String {
        let env = self.agent_env(agent, session, sequence);
        let attached = self.client.request(
            5,
            "agent.attach",
            json!({
                "key": {
                    "agent": agent,
                    "command": "python3",
                    "args": [agent_script()],
                    "cwd": self.work.to_string_lossy(),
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
            &mut self.client,
            &instance,
            10,
            "initialize",
            json!({"protocolVersion": 1, "clientCapabilities": {}}),
        );
        instance
    }

    fn request(&mut self, id: i64, method: &str, params: Value) -> Value {
        self.client.request(id, method, params)
    }

    fn create_thread(&mut self, id: i64, agent: &str, extra: Value) -> Value {
        self.create_thread_in(id, agent, &self.work.clone(), extra)
    }

    fn create_thread_in(&mut self, id: i64, agent: &str, cwd: &Path, extra: Value) -> Value {
        let mut params = json!({
            "cwd": cwd.to_string_lossy(),
            "agent": agent,
        });
        if let (Value::Object(target), Value::Object(extra)) = (&mut params, extra) {
            for (key, value) in extra {
                target.insert(key, value);
            }
        }
        let response = self.request(id, "thread.create", params);
        assert!(response["result"]["thread"].is_object(), "{response}");
        response["result"].clone()
    }

    fn bind(
        &mut self,
        id: i64,
        thread_id: &str,
        agent: &str,
        instance: &str,
        session: &str,
        reset_sync: Option<bool>,
    ) -> Value {
        let mut params = json!({
            "thread_id": thread_id,
            "agent": agent,
            "instance": instance,
            "acp_session_id": session,
        });
        if let Some(reset) = reset_sync {
            params["reset_sync"] = json!(reset);
        }
        let response = self.request(id, "thread.bind_session", params);
        assert!(response["result"]["binding"].is_object(), "{response}");
        response
    }

    fn select_target(
        &mut self,
        id: i64,
        thread_id: &str,
        agent: &str,
        model: Option<&str>,
        thinking: Option<&str>,
    ) -> Value {
        let mut params = json!({
            "thread_id": thread_id,
            "agent": agent,
        });
        if let Some(model) = model {
            params["model"] = json!(model);
        }
        if let Some(thinking) = thinking {
            params["thinking"] = json!(thinking);
        }
        let response = self.request(id, "thread.select_target", params);
        assert!(response["result"]["thread"].is_object(), "{response}");
        response
    }

    #[allow(clippy::too_many_arguments)]
    fn prepare(
        &mut self,
        id: i64,
        thread_id: &str,
        agent: &str,
        instance: &str,
        session: &str,
        model: Option<&str>,
        thinking: Option<&str>,
        user_text: &str,
        extra: Value,
    ) -> Value {
        let mut params = json!({
            "thread_id": thread_id,
            "agent": agent,
            "instance": instance,
            "acp_session_id": session,
            "user_blocks": [{"type": "text", "text": user_text}],
        });
        if let Some(model) = model {
            params["model"] = json!(model);
        }
        if let Some(thinking) = thinking {
            params["thinking"] = json!(thinking);
        }
        if let (Value::Object(target), Value::Object(extra)) = (&mut params, extra) {
            for (key, value) in extra {
                target.insert(key, value);
            }
        }
        let response = self.request(id, "thread.prepare_turn", params);
        assert!(response["result"].is_object(), "{response}");
        response
    }

    fn send_prompt(
        &mut self,
        id: i64,
        instance: &str,
        session: &str,
        prompt_blocks: Value,
    ) -> Value {
        tunnel_call(
            &mut self.client,
            instance,
            id,
            "session/prompt",
            json!({"sessionId": session, "prompt": prompt_blocks}),
        )
    }

    fn open(&mut self, id: i64, thread_id: &str, after_seq: Option<i64>) -> Value {
        let mut params = json!({"thread_id": thread_id});
        if let Some(after_seq) = after_seq {
            params["after_seq"] = json!(after_seq);
        }
        let response = self.request(id, "thread.open", params);
        assert!(response["result"].is_object(), "{response}");
        response["result"].clone()
    }

    fn list(&mut self, id: i64, params: Value) -> Value {
        let response = self.request(id, "thread.list", params);
        assert!(response["result"].is_object(), "{response}");
        response["result"].clone()
    }

    fn log_events(&self) -> Vec<Value> {
        let Ok(text) = std::fs::read_to_string(&self.log) else {
            return Vec::new();
        };
        text.lines()
            .filter_map(|line| serde_json::from_str(line).ok())
            .collect()
    }

    fn prompts_for(&self, agent: &str) -> Vec<Value> {
        self.log_events()
            .into_iter()
            .filter(|event| event["event"] == "prompt" && event["agent_name"] == agent)
            .collect()
    }

    fn wait_prompt(&self, agent: &str, count: usize) -> Vec<Value> {
        wait_for(
            || {
                let prompts = self.prompts_for(agent);
                (prompts.len() >= count).then_some(prompts)
            },
            &format!("{count} prompt(s) for {agent}"),
        )
    }

    fn list_agents(&mut self, id: i64) -> Vec<Value> {
        self.request(id, "agent.list", json!({}))["result"]["instances"]
            .as_array()
            .cloned()
            .unwrap_or_default()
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

fn handoff_text(prompt_blocks: &Value) -> String {
    prompt_blocks
        .as_array()
        .and_then(|blocks| blocks.first())
        .and_then(|block| block.get("text"))
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string()
}

fn event_messages(open_result: &Value) -> Vec<Value> {
    open_result["events"]
        .as_array()
        .cloned()
        .unwrap_or_default()
}

fn message_contains(events: &[Value], needle: &str) -> bool {
    events.iter().any(|event| {
        event
            .get("message")
            .and_then(Value::as_str)
            .is_some_and(|message| message.contains(needle))
    })
}

/// Runs one completed prompt turn on `instance` and returns the prepared
/// response.
#[allow(clippy::too_many_arguments)]
fn run_turn(
    server: &mut Server,
    thread_id: &str,
    agent: &str,
    instance: &str,
    session: &str,
    model: Option<&str>,
    user_text: &str,
    id_base: i64,
) -> Value {
    server.select_target(id_base, thread_id, agent, model, None);
    server.bind(id_base + 1, thread_id, agent, instance, session, None);
    let prepared = server.prepare(
        id_base + 2,
        thread_id,
        agent,
        instance,
        session,
        model,
        None,
        user_text,
        json!({}),
    );
    let blocks = prepared["result"]["prompt_blocks"].clone();
    let response = server.send_prompt(id_base + 3, instance, session, blocks);
    assert!(
        response.get("result").is_some(),
        "prompt failed: {response}"
    );
    prepared
}

#[test]
fn create_list_rename_and_delete_threads_with_running_guards() {
    let mut server = Server::new("threads-crud");
    let a = server.attach("agentA", "sessA", json!([]));
    let t1 = server.create_thread(1, "agentA", json!({"title": "First"}));
    let thread1 = t1["thread"]["thread_id"].as_str().unwrap().to_string();
    assert_eq!(t1["thread"]["title"], "First");
    assert_eq!(t1["thread"]["active_agent"], "agentA");
    assert_eq!(t1["bindings"].as_array().map(Vec::len), Some(1));
    std::thread::sleep(Duration::from_millis(10));
    let t2 = server.create_thread(2, "agentA", json!({}));
    let thread2 = t2["thread"]["thread_id"].as_str().unwrap().to_string();
    std::thread::sleep(Duration::from_millis(10));
    let t3 = server.create_thread_in(3, "agentA", &server.other.clone(), json!({}));
    let thread3 = t3["thread"]["thread_id"].as_str().unwrap().to_string();

    std::thread::sleep(Duration::from_millis(10));
    let renamed = server.request(
        4,
        "thread.rename",
        json!({"thread_id": thread1, "title": "Renamed"}),
    );
    assert_eq!(renamed["result"]["thread"]["title"], "Renamed");
    assert!(renamed["result"]["thread"]["updated_at"].as_i64().is_some());

    // List is ordered updated_at DESC and supports cwd filter + cursor paging.
    let all = server.list(5, json!({}));
    let ids: Vec<&str> = all["threads"]
        .as_array()
        .unwrap()
        .iter()
        .map(|thread| thread["thread_id"].as_str().unwrap())
        .collect();
    assert_eq!(
        ids,
        vec![thread1.as_str(), thread3.as_str(), thread2.as_str()]
    );

    let filtered = server.list(6, json!({"cwd": server.work.to_string_lossy()}));
    let ids: Vec<&str> = filtered["threads"]
        .as_array()
        .unwrap()
        .iter()
        .map(|thread| thread["thread_id"].as_str().unwrap())
        .collect();
    assert_eq!(ids, vec![thread1.as_str(), thread2.as_str()]);

    let page1 = server.list(7, json!({"limit": 1}));
    let first_id = page1["threads"][0]["thread_id"]
        .as_str()
        .unwrap()
        .to_string();
    let cursor = page1["next_cursor"]
        .as_str()
        .expect("next cursor")
        .to_string();
    let page2 = server.list(8, json!({"limit": 1, "cursor": cursor}));
    let second_id = page2["threads"][0]["thread_id"]
        .as_str()
        .unwrap()
        .to_string();
    assert_ne!(first_id, second_id);
    assert_eq!(page2["threads"][0]["thread_id"], thread3);

    // A running turn guards delete (-32082); force deletes and removes the
    // spillover directory.
    server.bind(9, &thread1, "agentA", &a, "sessA", None);
    let prepared = server.prepare(
        10,
        &thread1,
        "agentA",
        &a,
        "sessA",
        None,
        None,
        "hello",
        json!({}),
    );
    assert_eq!(prepared["result"]["turn_no"], 1);
    let blocked = server.request(11, "thread.delete", json!({"thread_id": thread1}));
    assert_eq!(blocked["error"]["code"], -32082, "{blocked}");

    let dir = server.server.dir().join("threads").join(&thread1);
    std::fs::create_dir_all(&dir).expect("spillover dir");
    std::fs::write(dir.join("transcript.md"), "x").expect("spillover file");
    let forced = server.request(
        12,
        "thread.delete",
        json!({"thread_id": thread1, "force": true}),
    );
    assert_eq!(forced["result"], json!({}), "{forced}");
    assert!(!dir.exists(), "spillover directory is removed");
    let open_deleted = server.request(13, "thread.open", json!({"thread_id": thread1}));
    assert_eq!(open_deleted["error"]["code"], -32080, "{open_deleted}");
    let missing = server.request(14, "thread.delete", json!({"thread_id": thread1}));
    assert_eq!(missing["error"]["code"], -32080, "{missing}");

    let deleted = server.request(15, "thread.delete", json!({"thread_id": thread2}));
    assert_eq!(deleted["result"], json!({}), "{deleted}");
    let remaining = server.list(16, json!({}));
    assert_eq!(remaining["threads"].as_array().map(Vec::len), Some(1));
    assert_eq!(remaining["threads"][0]["thread_id"], thread3);
}

#[test]
fn full_a_to_b_switch_injects_handoff_and_replays_clean_events() {
    let mut server = Server::new("threads-a-b");
    let a = server.attach(
        "agentA",
        "sessA",
        json!([{"echo": true, "reply": "reply from A"}]),
    );
    let b = server.attach(
        "agentB",
        "sessB",
        json!([{"echo": true, "reply": "reply from B"}]),
    );
    let created = server.create_thread(1, "agentA", json!({}));
    let thread_id = created["thread"]["thread_id"].as_str().unwrap().to_string();

    server.bind(2, &thread_id, "agentA", &a, "sessA", None);
    let prepared = server.prepare(
        3,
        &thread_id,
        "agentA",
        &a,
        "sessA",
        Some("model-a"),
        Some("high"),
        "hello turn one",
        json!({}),
    );
    assert_eq!(prepared["result"]["turn_no"], 1);
    assert_eq!(prepared["result"]["handoff"], Value::Null);
    assert_eq!(
        prepared["result"]["prompt_blocks"][0]["text"],
        "hello turn one"
    );
    let response = server.send_prompt(4, &a, "sessA", prepared["result"]["prompt_blocks"].clone());
    assert!(response.get("result").is_some(), "{response}");

    let opened = server.open(5, &thread_id, None);
    assert_eq!(opened["thread"]["turn_seq"], 1);
    assert_eq!(opened["thread"]["running_turn"], Value::Null);
    assert_eq!(
        opened["thread"]["title"], "hello turn one",
        "title auto-derived from Turn 1"
    );
    assert_eq!(opened["bindings"][0]["last_synced_turn"], 1, "{opened}");
    let events_before_switch = event_messages(&opened);
    assert!(events_before_switch.iter().any(|event| {
        event["message"]
            .as_str()
            .is_some_and(|message| message.contains("_ade/thread_turn_start"))
    }));
    assert!(events_before_switch.iter().any(|event| {
        event["message"]
            .as_str()
            .is_some_and(|message| message.contains("hello turn one"))
    }));
    assert!(!message_contains(&events_before_switch, "ECHOED:"));
    let user_chunks = events_before_switch
        .iter()
        .filter(|event| {
            event["message"]
                .as_str()
                .is_some_and(|message| message.contains("user_message_chunk"))
        })
        .count();
    assert_eq!(
        user_chunks, 1,
        "the echoed user chunk is not stored: {events_before_switch:?}"
    );
    let summary_chunk = events_before_switch
        .iter()
        .find(|event| {
            event["message"]
                .as_str()
                .is_some_and(|message| message.contains("agent_message_chunk"))
        })
        .expect("agent chunk event");
    assert_eq!(summary_chunk["agent"], "agentA");
    assert_eq!(summary_chunk["model"], "model-a");

    // Switching target writes no event and reports pending_handoff.
    let selected = server.select_target(6, &thread_id, "agentB", Some("model-b"), Some("low"));
    assert_eq!(selected["result"]["thread"]["active_agent"], "agentB");
    assert_eq!(selected["result"]["thread"]["active_model"], "model-b");
    assert_eq!(selected["result"]["thread"]["active_thinking"], "low");
    assert_eq!(
        selected["result"]["pending_handoff"],
        json!({"from_turn": 1, "to_turn": 1, "turn_count": 1})
    );
    let after_select = server.open(7, &thread_id, None);
    assert_eq!(
        event_messages(&after_select).len(),
        events_before_switch.len(),
        "select_target writes no event"
    );

    server.bind(8, &thread_id, "agentB", &b, "sessB", None);
    let prepared = server.prepare(
        9,
        &thread_id,
        "agentB",
        &b,
        "sessB",
        Some("model-b"),
        Some("low"),
        "continue on B",
        json!({}),
    );
    assert_eq!(prepared["result"]["turn_no"], 2);
    let meta = &prepared["result"]["handoff"];
    assert_eq!(meta["from_turn"], 1);
    assert_eq!(meta["to_turn"], 1);
    assert_eq!(meta["truncated"], false);
    assert_eq!(meta["spill_path"], Value::Null);
    let blocks = &prepared["result"]["prompt_blocks"];
    let handoff = handoff_text(blocks);
    assert!(handoff.contains("<shared_conversation_handoff"));
    assert!(handoff.contains("synced_turns=\"1..1\""));
    assert!(handoff.contains("mode=\"full\""));
    assert!(handoff.contains("hello turn one"));
    assert!(handoff.contains("reply from A"));
    assert_eq!(
        blocks.as_array().unwrap().last().unwrap()["text"],
        "continue on B"
    );
    let response = server.send_prompt(10, &b, "sessB", blocks.clone());
    assert!(response.get("result").is_some(), "{response}");
    let prompts_b = server.wait_prompt("agentB", 1);
    assert!(
        prompts_b[0]["text"]
            .as_str()
            .is_some_and(|text| text.contains("continue on B")),
        "{prompts_b:?}"
    );
    let opened = server.open(11, &thread_id, None);
    assert_eq!(opened["thread"]["turn_seq"], 2);
    assert_eq!(opened["bindings"].as_array().map(Vec::len), Some(2));
    let events = event_messages(&opened);
    assert!(!message_contains(&events, "ECHOED:"));
    assert!(events
        .iter()
        .any(|event| event["turn_no"] == 2 && event["agent"] == "agentB"));
    assert_eq!(
        events.iter().filter(|event| event["turn_no"] == 1).count(),
        events_before_switch.len(),
        "turn 1 events preserved"
    );
    // Both turns carry agent/model attribution.
    assert!(events.iter().any(|event| {
        event["turn_no"] == 1 && event["agent"] == "agentA" && event["model"] == "model-a"
    }));
    assert!(events.iter().any(|event| {
        event["turn_no"] == 2 && event["agent"] == "agentB" && event["model"] == "model-b"
    }));
    // The synthetic user chunk for turn 2 is the clean prompt only.
    let turn2_user_chunks: Vec<&Value> = events
        .iter()
        .filter(|event| {
            event["turn_no"] == 2
                && event["message"]
                    .as_str()
                    .is_some_and(|message| message.contains("user_message_chunk"))
        })
        .collect();
    assert_eq!(turn2_user_chunks.len(), 1, "{turn2_user_chunks:?}");
    assert!(turn2_user_chunks[0]["message"]
        .as_str()
        .is_some_and(|message| message.contains("continue on B")));
    assert!(!turn2_user_chunks[0]["message"]
        .as_str()
        .unwrap()
        .contains("shared_conversation_handoff"));
}

#[test]
fn a_to_b_to_a_delta_and_reset_sync_full_handoffs() {
    let mut server = Server::new("threads-delta");
    let a = server.attach(
        "agentA",
        "sessA-delta",
        json!([{"reply": "A1"}, {"reply": "A2"}]),
    );
    let b = server.attach(
        "agentB",
        "sessB-delta",
        json!([{"reply": "B1"}, {"reply": "B2"}]),
    );

    // Thread 1: A turn 1, B turn 2, then back to A with reset_sync: false.
    let t1 = server.create_thread(1, "agentA", json!({}));
    let thread1 = t1["thread"]["thread_id"].as_str().unwrap().to_string();
    run_turn(
        &mut server,
        &thread1,
        "agentA",
        &a,
        "sessA-delta",
        Some("ma"),
        "turn one A",
        10,
    );

    server.select_target(20, &thread1, "agentB", Some("mb"), None);
    let prepared_b = server.prepare(
        21,
        &thread1,
        "agentB",
        &b,
        "sessB-delta",
        Some("mb"),
        None,
        "turn two B",
        json!({}),
    );
    assert!(handoff_text(&prepared_b["result"]["prompt_blocks"]).contains("turn one A"));
    let response = server.send_prompt(
        22,
        &b,
        "sessB-delta",
        prepared_b["result"]["prompt_blocks"].clone(),
    );
    assert!(response.get("result").is_some(), "{response}");

    let binding = server.bind(23, &thread1, "agentA", &a, "sessA-delta", Some(false));
    assert_eq!(
        binding["result"]["binding"]["last_synced_turn"], 1,
        "identical session without reset_sync preserves sync: {binding}"
    );
    let selected = server.select_target(24, &thread1, "agentA", Some("ma"), None);
    assert_eq!(
        selected["result"]["pending_handoff"],
        json!({"from_turn": 2, "to_turn": 2, "turn_count": 1})
    );
    let prepared = server.prepare(
        25,
        &thread1,
        "agentA",
        &a,
        "sessA-delta",
        Some("ma"),
        None,
        "turn three A",
        json!({}),
    );
    let handoff = handoff_text(&prepared["result"]["prompt_blocks"]);
    assert!(handoff.contains("synced_turns=\"2..2\""), "{handoff}");
    assert!(handoff.contains("mode=\"delta\""), "{handoff}");
    assert!(handoff.contains("turn two B"), "{handoff}");
    assert!(
        !handoff.contains("turn one A"),
        "delta must not include Turn 1: {handoff}"
    );
    let response = server.send_prompt(
        26,
        &a,
        "sessA-delta",
        prepared["result"]["prompt_blocks"].clone(),
    );
    assert!(response.get("result").is_some(), "{response}");

    // Thread 2: A turn 1, B turn 2, then reset_sync: true sends full 1..2.
    let t2 = server.create_thread(30, "agentA", json!({}));
    let thread2 = t2["thread"]["thread_id"].as_str().unwrap().to_string();
    run_turn(
        &mut server,
        &thread2,
        "agentA",
        &a,
        "sessA-delta-2",
        Some("ma"),
        "reset A1",
        31,
    );
    server.select_target(40, &thread2, "agentB", Some("mb"), None);
    let prepared_b = server.prepare(
        41,
        &thread2,
        "agentB",
        &b,
        "sessB-delta-2",
        Some("mb"),
        None,
        "reset B2",
        json!({}),
    );
    let response = server.send_prompt(
        42,
        &b,
        "sessB-delta-2",
        prepared_b["result"]["prompt_blocks"].clone(),
    );
    assert!(response.get("result").is_some(), "{response}");
    let binding = server.bind(43, &thread2, "agentA", &a, "sessA-delta-2", Some(true));
    assert_eq!(binding["result"]["binding"]["last_synced_turn"], 0);
    let prepared = server.prepare(
        44,
        &thread2,
        "agentA",
        &a,
        "sessA-delta-2",
        Some("ma"),
        None,
        "reset A3",
        json!({}),
    );
    let handoff = handoff_text(&prepared["result"]["prompt_blocks"]);
    assert!(handoff.contains("synced_turns=\"1..2\""), "{handoff}");
    assert!(handoff.contains("mode=\"full\""), "{handoff}");
    assert!(handoff.contains("reset A1"), "{handoff}");
    assert!(handoff.contains("reset B2"), "{handoff}");
}

#[test]
fn over_budget_handoff_condenses_and_writes_private_spillover_with_resource_link() {
    let mut server = Server::new("threads-spill");
    let seed_turns: Vec<Value> = (1..=10)
        .map(|index| {
            json!({
                "agent": "agentA",
                "user_blocks": [{"type": "text", "text": format!("seed question {index} {}", "u".repeat(280))}],
                "assistant_text": format!("seed answer {index} {}", "a".repeat(320)),
                "status": "completed",
            })
        })
        .collect();
    let promoted = server.request(
        1,
        "thread.promote",
        json!({
            "cwd": server.work.to_string_lossy(),
            "agent": "agentA",
            "acp_session_id": "promoted-sess",
            "seed_turns": seed_turns,
        }),
    );
    assert!(promoted["result"]["thread"].is_object(), "{promoted}");
    let thread_id = promoted["result"]["thread"]["thread_id"]
        .as_str()
        .unwrap()
        .to_string();
    assert_eq!(promoted["result"]["thread"]["turn_seq"], 10);

    let b = server.attach("agentB", "sessB-spill", json!([]));
    server.select_target(2, &thread_id, "agentB", None, None);
    server.bind(3, &thread_id, "agentB", &b, "sessB-spill", None);
    let prepared = server.prepare(
        4,
        &thread_id,
        "agentB",
        &b,
        "sessB-spill",
        None,
        None,
        "follow up",
        json!({
            "handoff_budget_bytes": 4096,
            "supports_resource_link": true,
        }),
    );
    let meta = &prepared["result"]["handoff"];
    assert_eq!(meta["truncated"], true, "{prepared}");
    assert_eq!(meta["from_turn"], 1);
    assert_eq!(meta["to_turn"], 10);
    let spill_path = meta["spill_path"]
        .as_str()
        .unwrap_or_else(|| panic!("spill path: {meta}"))
        .to_string();
    assert!(meta["bytes"].as_u64().unwrap() <= 4096, "{meta}");
    let blocks = prepared["result"]["prompt_blocks"].as_array().unwrap();
    assert_eq!(blocks.len(), 3, "{blocks:?}");
    let handoff = blocks[0]["text"].as_str().unwrap();
    assert!(handoff.contains("truncated=\"true\""), "{handoff}");
    assert!(
        handoff.contains(&spill_path),
        "handoff mentions spill path: {handoff}"
    );
    assert!(
        handoff.contains("omitted") || handoff.contains("Turns"),
        "{handoff}"
    );
    assert_eq!(blocks[1]["type"], "resource_link");
    assert!(blocks[1]["uri"]
        .as_str()
        .is_some_and(|uri| uri.starts_with("file://") && uri.ends_with(&spill_path)));
    assert_eq!(blocks[1]["mimeType"], "text/markdown");
    assert_eq!(blocks[1]["name"], "conversation-transcript.md");
    assert_eq!(blocks[2]["text"], "follow up");

    let path = PathBuf::from(&spill_path);
    assert!(path.exists(), "transcript exists at {spill_path}");
    let transcript = std::fs::read_to_string(&path).expect("transcript readable");
    assert!(transcript.contains("Turn 1"));
    assert!(transcript.contains("Turn 10"));
    assert!(transcript.contains("seed answer 10"));
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(&path)
            .expect("metadata")
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(mode, 0o600);
    }
    let deleted = server.request(
        5,
        "thread.delete",
        json!({"thread_id": thread_id, "force": true}),
    );
    assert_eq!(deleted["result"], json!({}), "{deleted}");
    assert!(!path.exists(), "delete removes the spillover directory");
}

#[test]
fn immediate_auth_error_rolls_back_and_retry_gets_full_handoff() {
    let mut server = Server::new("threads-rollback");
    let a = server.attach(
        "agentA",
        "sessA-roll",
        json!([{"reply": "turn one answer"}]),
    );
    let b = server.attach(
        "agentB",
        "sessB-roll",
        json!([
            {"echo": false, "reply": false, "error": "-32000:auth required"},
            {"echo": true, "reply": "retry answer"}
        ]),
    );
    let created = server.create_thread(1, "agentA", json!({}));
    let thread_id = created["thread"]["thread_id"].as_str().unwrap().to_string();
    run_turn(
        &mut server,
        &thread_id,
        "agentA",
        &a,
        "sessA-roll",
        None,
        "first turn",
        10,
    );

    server.select_target(20, &thread_id, "agentB", None, None);
    server.bind(21, &thread_id, "agentB", &b, "sessB-roll", None);
    let prepared = server.prepare(
        22,
        &thread_id,
        "agentB",
        &b,
        "sessB-roll",
        None,
        None,
        "will fail",
        json!({}),
    );
    assert_eq!(prepared["result"]["turn_no"], 2);
    assert!(handoff_text(&prepared["result"]["prompt_blocks"]).contains("first turn"));
    let response = server.send_prompt(
        23,
        &b,
        "sessB-roll",
        prepared["result"]["prompt_blocks"].clone(),
    );
    assert_eq!(response["error"]["code"], -32000, "{response}");

    let opened = server.open(24, &thread_id, None);
    assert_eq!(opened["thread"]["turn_seq"], 1, "rollback keeps turn_seq");
    assert_eq!(opened["thread"]["running_turn"], Value::Null);
    let events = event_messages(&opened);
    assert!(events.iter().all(|event| event["turn_no"] == 1));
    let binding_b = opened["bindings"]
        .as_array()
        .unwrap()
        .iter()
        .find(|binding| binding["agent"] == "agentB")
        .expect("binding B");
    assert_eq!(binding_b["last_synced_turn"], 0);

    // Retry gets turn_no 2 again and the full handoff from Turn 1.
    let retry = server.prepare(
        25,
        &thread_id,
        "agentB",
        &b,
        "sessB-roll",
        None,
        None,
        "retry prompt",
        json!({}),
    );
    assert_eq!(retry["result"]["turn_no"], 2, "{retry}");
    let handoff = handoff_text(&retry["result"]["prompt_blocks"]);
    assert!(handoff.contains("synced_turns=\"1..1\""), "{handoff}");
    assert!(handoff.contains("mode=\"full\""), "{handoff}");
    assert!(handoff.contains("first turn"), "{handoff}");
    let response = server.send_prompt(
        26,
        &b,
        "sessB-roll",
        retry["result"]["prompt_blocks"].clone(),
    );
    assert!(response.get("result").is_some(), "{response}");
    let opened = server.open(27, &thread_id, None);
    assert_eq!(opened["thread"]["turn_seq"], 2);
    assert!(event_messages(&opened)
        .iter()
        .any(|event| event["turn_no"] == 2 && event["agent"] == "agentB"));
}

#[test]
fn cancelled_turn_preserves_partial_reply_and_tools_for_next_agent() {
    let mut server = Server::new("threads-cancelled");
    let a = server.attach(
        "agentA",
        "sessA-cancel",
        json!([{"reply": "A complete"}, {"reply": "A after cancelled"}]),
    );
    let b = server.attach(
        "agentB",
        "sessB-cancel",
        json!([{
            "reply": "partial answer",
            "stopReason": "cancelled",
            "updates": [
                {
                    "sessionUpdate": "tool_call",
                    "toolCallId": "edit1",
                    "title": "Edit src/x.rs",
                    "kind": "edit",
                    "status": "in_progress",
                    "locations": [{"path": "src/x.rs"}],
                    "rawInput": {"path": "src/x.rs"},
                },
                {
                    "sessionUpdate": "tool_call_update",
                    "toolCallId": "edit1",
                    "status": "completed",
                    "rawOutput": "wrote src/x.rs",
                    "_meta": {"terminal_exit": {"exit_code": 0}},
                }
            ]
        }]),
    );
    let created = server.create_thread(1, "agentA", json!({}));
    let thread_id = created["thread"]["thread_id"].as_str().unwrap().to_string();
    run_turn(
        &mut server,
        &thread_id,
        "agentA",
        &a,
        "sessA-cancel",
        None,
        "start",
        10,
    );

    server.select_target(20, &thread_id, "agentB", None, None);
    let prepared_b = server.prepare(
        21,
        &thread_id,
        "agentB",
        &b,
        "sessB-cancel",
        None,
        None,
        "do partial work",
        json!({}),
    );
    let response = server.send_prompt(
        22,
        &b,
        "sessB-cancel",
        prepared_b["result"]["prompt_blocks"].clone(),
    );
    assert_eq!(response["result"]["stopReason"], "cancelled", "{response}");
    let opened = server.open(23, &thread_id, None);
    assert_eq!(opened["thread"]["turn_seq"], 2);
    assert_eq!(opened["thread"]["running_turn"], Value::Null);
    let binding_b = opened["bindings"]
        .as_array()
        .unwrap()
        .iter()
        .find(|binding| binding["agent"] == "agentB")
        .expect("binding B");
    assert_eq!(binding_b["last_synced_turn"], 2, "{binding_b}");
    assert!(message_contains(
        &event_messages(&opened),
        "_ade/thread_turn_end"
    ));

    // Switching back to A (delta Turn 2) includes the partial work, tools and
    // the cancelled note.
    let binding_a = server.bind(24, &thread_id, "agentA", &a, "sessA-cancel", Some(false));
    assert_eq!(binding_a["result"]["binding"]["last_synced_turn"], 1);
    let prepared = server.prepare(
        25,
        &thread_id,
        "agentA",
        &a,
        "sessA-cancel",
        None,
        None,
        "continue after cancel",
        json!({}),
    );
    let handoff = handoff_text(&prepared["result"]["prompt_blocks"]);
    assert!(handoff.contains("synced_turns=\"2..2\""), "{handoff}");
    assert!(handoff.contains("partial answer"), "{handoff}");
    assert!(handoff.contains("Edit src/x.rs"), "{handoff}");
    assert!(handoff.contains("src/x.rs"), "{handoff}");
    assert!(handoff.contains("cancelled"), "{handoff}");
    assert!(handoff.contains("exit: 0"), "{handoff}");
    let response = server.send_prompt(
        26,
        &a,
        "sessA-cancel",
        prepared["result"]["prompt_blocks"].clone(),
    );
    assert!(response.get("result").is_some(), "{response}");
}

#[test]
fn prepared_slot_times_out_and_abort_prepared_is_idempotent() {
    let mut server = Server::with_env(
        "threads-slot-timeout",
        &[],
        &[("NVIM_ADE_SERVER_THREAD_SLOT_TIMEOUT_MS", "150")],
    );
    let a = server.attach("agentA", "sessA-slot", json!([]));
    let created = server.create_thread(1, "agentA", json!({}));
    let thread_id = created["thread"]["thread_id"].as_str().unwrap().to_string();
    server.bind(2, &thread_id, "agentA", &a, "sessA-slot", None);
    let prepared = server.prepare(
        3,
        &thread_id,
        "agentA",
        &a,
        "sessA-slot",
        None,
        None,
        "never sent",
        json!({}),
    );
    assert_eq!(prepared["result"]["turn_no"], 1);

    let opened = wait_for(
        || {
            let opened = server.open(4, &thread_id, None);
            (opened["thread"]["running_turn"].is_null() && event_messages(&opened).is_empty())
                .then_some(opened)
        },
        "the prepared slot timeout rollback",
    );
    assert_eq!(event_messages(&opened).len(), 0);
    let retry = server.prepare(
        5,
        &thread_id,
        "agentA",
        &a,
        "sessA-slot",
        None,
        None,
        "fresh try",
        json!({}),
    );
    assert_eq!(retry["result"]["turn_no"], 1, "timed out slot rolled back");

    for id in [6, 7] {
        let aborted = server.request(
            id,
            "thread.abort_prepared",
            json!({"thread_id": thread_id, "turn_no": 1}),
        );
        assert_eq!(aborted["result"], json!({}), "{aborted}");
    }
    let opened = wait_for(
        || {
            let opened = server.open(8, &thread_id, None);
            (opened["thread"]["running_turn"].is_null() && event_messages(&opened).is_empty())
                .then_some(opened)
        },
        "abort_prepared rollback",
    );
    assert_eq!(opened["thread"]["turn_seq"], 0);
}

#[test]
fn promote_seed_turns_then_switch_to_second_agent() {
    let mut server = Server::new("threads-promote");
    let a = server.attach("agentA", "sessA-promote", json!([]));
    let b = server.attach("agentB", "sessB-promote", json!([{"reply": "B3"}]));
    let promoted = server.request(
        1,
        "thread.promote",
        json!({
            "cwd": server.work.to_string_lossy(),
            "agent": "agentA",
            "acp_session_id": "native-sess",
            "instance": a,
            "model": "ma",
            "seed_turns": [
                {
                    "user_blocks": [{"type": "text", "text": "seeded one"}],
                    "assistant_text": "seeded reply one",
                    "status": "completed",
                },
                {
                    "user_blocks": [{"type": "text", "text": "seeded two"}],
                    "assistant_text": "seeded reply two",
                    "status": "completed",
                }
            ],
        }),
    );
    assert!(promoted["result"]["thread"].is_object(), "{promoted}");
    let thread_id = promoted["result"]["thread"]["thread_id"]
        .as_str()
        .unwrap()
        .to_string();
    assert_eq!(promoted["result"]["thread"]["turn_seq"], 2);
    assert_eq!(
        promoted["result"]["thread"]["title"], "seeded one",
        "title derived from first seed turn"
    );
    let binding = &promoted["result"]["bindings"][0];
    assert_eq!(binding["agent"], "agentA");
    assert_eq!(binding["acp_session_id"], "native-sess");
    assert_eq!(binding["last_synced_turn"], 2);

    let opened = server.open(2, &thread_id, None);
    let events = event_messages(&opened);
    assert!(events.iter().any(|event| event["turn_no"] == 1));
    assert!(events.iter().any(|event| event["turn_no"] == 2));
    assert!(message_contains(&events, "seeded one"));
    assert!(message_contains(&events, "seeded reply two"));
    assert!(message_contains(&events, "_ade/thread_turn_end"));

    let selected = server.select_target(3, &thread_id, "agentB", Some("mb"), None);
    assert_eq!(
        selected["result"]["pending_handoff"],
        json!({"from_turn": 1, "to_turn": 2, "turn_count": 2})
    );
    server.bind(4, &thread_id, "agentB", &b, "sessB-promote", None);
    let prepared = server.prepare(
        5,
        &thread_id,
        "agentB",
        &b,
        "sessB-promote",
        Some("mb"),
        None,
        "continue seeded",
        json!({}),
    );
    let handoff = handoff_text(&prepared["result"]["prompt_blocks"]);
    assert!(handoff.contains("synced_turns=\"1..2\""), "{handoff}");
    assert!(handoff.contains("mode=\"full\""), "{handoff}");
    assert!(handoff.contains("seeded one"), "{handoff}");
    assert!(handoff.contains("seeded reply two"), "{handoff}");
    let response = server.send_prompt(
        6,
        &b,
        "sessB-promote",
        prepared["result"]["prompt_blocks"].clone(),
    );
    assert!(response.get("result").is_some(), "{response}");
    let opened = server.open(7, &thread_id, None);
    assert_eq!(opened["thread"]["turn_seq"], 3);
    assert!(event_messages(&opened)
        .iter()
        .any(|event| event["turn_no"] == 3 && event["agent"] == "agentB"));
}

#[test]
fn agent_list_threads_broadcast_excludes_origin_and_persists_across_restart() {
    let mut server = Server::new("threads-broadcast");
    let a = server.attach("agentA", "sessA-bc", json!([{"reply": "turn one reply"}]));
    let b = server.attach("agentB", "sessB-bc", json!([]));
    let t1 = server.create_thread(1, "agentA", json!({}));
    let thread1 = t1["thread"]["thread_id"].as_str().unwrap().to_string();
    let t2 = server.create_thread(2, "agentA", json!({}));
    let thread2 = t2["thread"]["thread_id"].as_str().unwrap().to_string();
    server.bind(3, &thread1, "agentA", &a, "sessA-bc", None);
    server.bind(4, &thread1, "agentB", &b, "sessB-bc", None);
    server.bind(5, &thread2, "agentA", &a, "sessA-bc-2", None);
    let listed = server.list_agents(6);
    let entry_a = listed
        .iter()
        .find(|entry| entry["instance"] == a.as_str())
        .expect("instance A listed");
    let mut expected = vec![thread1.clone(), thread2.clone()];
    expected.sort();
    assert_eq!(entry_a["threads"], json!(expected), "{entry_a}");
    let entry_b = listed
        .iter()
        .find(|entry| entry["instance"] == b.as_str())
        .expect("instance B listed");
    assert_eq!(entry_b["threads"], json!([thread1.clone()]), "{entry_b}");

    // Both connections subscribe to thread1; only the non-origin connection
    // receives thread.event notifications.
    let open_main = server.open(7, &thread1, None);
    assert_eq!(open_main["thread"]["thread_id"], thread1);
    let mut observer = server.server.connect();
    let hello = observer.hello(&server.server.token(), nvim_ade_server::API_VERSION);
    assert!(hello["result"].is_object(), "hello: {hello}");
    let open_observer = observer.request(8, "thread.open", json!({"thread_id": thread1}));
    assert!(open_observer["result"].is_object(), "{open_observer}");

    server.select_target(9, &thread1, "agentA", None, None);
    let prepared = server.prepare(
        10,
        &thread1,
        "agentA",
        &a,
        "sessA-bc",
        None,
        None,
        "broadcast me",
        json!({}),
    );
    let prompt_blocks = prepared["result"]["prompt_blocks"].clone();
    server.client.notify(
        "tunnel.send",
        json!({
            "instance": a,
            "message": {
                "jsonrpc": "2.0",
                "id": 55,
                "method": "session/prompt",
                "params": {"sessionId": "sessA-bc", "prompt": prompt_blocks},
            },
        }),
    );
    let mut origin_events = 0usize;
    let mut prompt_response = None;
    let deadline = Instant::now() + WAIT;
    while Instant::now() < deadline {
        let Some(frame) = server.client.try_recv(Duration::from_millis(50)) else {
            continue;
        };
        if frame["method"] == "thread.event" {
            origin_events += 1;
        }
        if frame["method"] == "tunnel.recv"
            && frame["params"]["message"]["id"] == json!(55)
            && frame["params"]["message"].get("method").is_none()
        {
            prompt_response = Some(frame["params"]["message"].clone());
            break;
        }
    }
    assert!(prompt_response.is_some(), "prompt response received");
    assert_eq!(
        origin_events, 0,
        "the originating connection must not receive duplicated thread.event"
    );

    // The observer receives the thread.event stream (turn start, clean user
    // prompt, agent chunk, turn end).
    let mut observer_events: Vec<Value> = Vec::new();
    let deadline = Instant::now() + WAIT;
    while Instant::now() < deadline {
        let Some(frame) = observer.try_next_notification(Duration::from_millis(150)) else {
            break;
        };
        if frame["method"] == "thread.event" {
            observer_events.push(frame["params"].clone());
        }
        if observer_events.iter().any(|event| {
            event["message"]
                .as_str()
                .is_some_and(|message| message.contains("_ade/thread_turn_end"))
        }) {
            break;
        }
    }
    assert!(
        observer_events.len() >= 3,
        "observer got thread.event broadcast: {observer_events:?}"
    );
    assert!(observer_events
        .iter()
        .all(|event| event["thread_id"] == thread1));
    assert!(observer_events.iter().any(|event| event["message"]
        .as_str()
        .is_some_and(|m| m.contains("_ade/thread_turn_start"))));
    assert!(observer_events.iter().any(|event| event["message"]
        .as_str()
        .is_some_and(|m| m.contains("_ade/thread_turn_end"))));
    assert!(observer_events.iter().any(|event| event["message"]
        .as_str()
        .is_some_and(|m| m.contains("broadcast me"))));
    // Give the origin connection a moment to prove no late duplicate arrives.
    assert!(server
        .client
        .try_next_notification(Duration::from_millis(100))
        .map(|frame| frame["method"] != "thread.event")
        .unwrap_or(true));

    // Wait for the completed turn to be persisted, then restart in place.
    wait_for(
        || {
            let opened = server.open(11, &thread1, None);
            (opened["thread"]["turn_seq"] == 1
                && message_contains(&event_messages(&opened), "_ade/thread_turn_end"))
            .then_some(())
        },
        "turn 1 persisted before restart",
    );
    let dir = server.server.temp_dir();
    shutdown(&mut server.server);
    let restarted = TestServer::start_in_dir(dir, "threads-broadcast-restart", &[], &[]);
    let mut client = restarted.connect();
    let hello = client.hello(&restarted.token(), nvim_ade_server::API_VERSION);
    assert!(hello["result"].is_object(), "hello: {hello}");
    let list = client.request(2, "thread.list", json!({}));
    assert_eq!(list["result"]["threads"].as_array().map(Vec::len), Some(2));
    let opened = client.request(3, "thread.open", json!({"thread_id": thread1}));
    assert_eq!(opened["result"]["thread"]["turn_seq"], 1, "{opened}");
    assert_eq!(opened["result"]["thread"]["title"], "broadcast me");
    assert!(opened["result"]["events"]
        .as_array()
        .is_some_and(|events| events.iter().any(|event| event["agent"] == "agentA")));
    let binding_a = opened["result"]["bindings"]
        .as_array()
        .unwrap()
        .iter()
        .find(|binding| binding["agent"] == "agentA")
        .expect("binding A persisted");
    assert_eq!(binding_a["last_synced_turn"], 1);
    let binding_b = opened["result"]["bindings"]
        .as_array()
        .unwrap()
        .iter()
        .find(|binding| binding["agent"] == "agentB")
        .expect("binding B persisted");
    assert_eq!(binding_b["acp_session_id"], "sessB-bc");
}

#[test]
fn team_leader_session_blocks_thread_agent_switch() {
    let mut server = Server::new("threads-team-guard");
    let leader = server.attach("leader", "leader-session", json!([]));
    let configured = server.request(
        1,
        "team.configure",
        json!({
            "cwd": server.work.to_string_lossy(),
            "config": {
                "max_workers": 1,
                "templates": {},
                "spawn_confirm": {"auto": []},
            },
        }),
    );
    assert!(configured["result"].is_object(), "{configured}");
    let session = tunnel_call(
        &mut server.client,
        &leader,
        11,
        "session/new",
        json!({"cwd": server.work.to_string_lossy(), "mcpServers": []}),
    );
    let session_id = session["result"]["sessionId"]
        .as_str()
        .expect("session id")
        .to_string();
    // An unknown workflow fails after ensure_team created the live team.
    let created_team = server.request(
        2,
        "team.start",
        json!({"instance": leader, "sessionId": session_id, "workflow": "no-such"}),
    );
    assert_eq!(created_team["error"]["code"], -32060, "{created_team}");
    let teams = server.request(3, "team.list", json!({}));
    assert_eq!(
        teams["result"]["teams"].as_array().map(Vec::len),
        Some(1),
        "{teams}"
    );

    let created = server.create_thread(4, "leader", json!({}));
    let thread_id = created["thread"]["thread_id"].as_str().unwrap().to_string();
    server.bind(5, &thread_id, "leader", &leader, &session_id, None);
    let blocked = server.request(
        6,
        "thread.select_target",
        json!({"thread_id": thread_id, "agent": "agentA"}),
    );
    assert_eq!(blocked["error"]["code"], -32085, "{blocked}");
    let teams = server.request(7, "team.list", json!({}));
    if let Some(team_id) = teams["result"]["teams"][0]["id"].as_str() {
        let _ = server.request(8, "team.close", json!({"team": team_id}));
    }
}
#[test]
fn promote_without_seed_turns_imports_the_event_log_session() {
    let mut server = Server::new("threads-promote-log");
    let a = server.attach(
        "agentA",
        "native-log-sess",
        json!([{"reply": "logged answer"}]),
    );
    let session = tunnel_call(
        &mut server.client,
        &a,
        11,
        "session/new",
        json!({"cwd": server.work.to_string_lossy(), "mcpServers": []}),
    );
    assert_eq!(session["result"]["sessionId"], "native-log-sess");
    let prompt = tunnel_call(
        &mut server.client,
        &a,
        12,
        "session/prompt",
        json!({
            "sessionId": "native-log-sess",
            "prompt": [{"type": "text", "text": "logged question"}],
        }),
    );
    assert!(prompt.get("result").is_some(), "{prompt}");
    server.wait_prompt("agentA", 1);

    let promoted = server.request(
        2,
        "thread.promote",
        json!({
            "cwd": server.work.to_string_lossy(),
            "agent": "agentA",
            "acp_session_id": "native-log-sess",
            "instance": a,
            "model": "m-log",
        }),
    );
    assert!(promoted["result"]["thread"].is_object(), "{promoted}");
    let thread_id = promoted["result"]["thread"]["thread_id"]
        .as_str()
        .unwrap()
        .to_string();
    assert_eq!(promoted["result"]["thread"]["turn_seq"], 1, "{promoted}");
    assert_eq!(
        promoted["result"]["bindings"][0]["last_synced_turn"], 1,
        "{promoted}"
    );
    let opened = server.open(3, &thread_id, None);
    let events = event_messages(&opened);
    assert!(message_contains(&events, "logged question"), "{events:?}");
    assert!(message_contains(&events, "logged answer"), "{events:?}");
    assert!(message_contains(&events, "_ade/thread_turn_start"));
    assert!(message_contains(&events, "_ade/thread_turn_end"));
    assert!(events.iter().any(|event| event["model"] == "m-log"));

    let b = server.attach("agentB", "sessB-log", json!([]));
    server.select_target(4, &thread_id, "agentB", None, None);
    let prepared = server.prepare(
        5,
        &thread_id,
        "agentB",
        &b,
        "sessB-log",
        None,
        None,
        "after promote",
        json!({}),
    );
    let handoff = handoff_text(&prepared["result"]["prompt_blocks"]);
    assert!(handoff.contains("logged question"), "{handoff}");
    assert!(handoff.contains("logged answer"), "{handoff}");
    assert!(handoff.contains("mode=\"full\""), "{handoff}");
}
#[test]
fn multi_byte_title_and_percent_encoded_resource_link_path() {
    let mut server = Server::new("threads utf8 你好");
    let a = server.attach("agentA", "sess-utf8", json!([{"reply": "ok"}]));
    let created = server.create_thread(1, "agentA", json!({}));
    let thread_id = created["thread"]["thread_id"].as_str().unwrap().to_string();
    run_turn(
        &mut server,
        &thread_id,
        "agentA",
        &a,
        "sess-utf8",
        None,
        "你好世界",
        10,
    );
    let opened = server.open(20, &thread_id, None);
    assert_eq!(
        opened["thread"]["title"], "你好世界",
        "multi-byte titles keep their final character: {opened}"
    );

    // Over-budget spillover in a state_dir with spaces and non-ASCII bytes
    // yields a percent-encoded file:// resource_link.
    let seed_turns: Vec<Value> = (1..=10)
        .map(|index| {
            json!({
                "user_blocks": [{"type": "text", "text": format!("q{index} {}", "u".repeat(300))}],
                "assistant_text": format!("a{index} {}", "a".repeat(320)),
                "status": "completed",
            })
        })
        .collect();
    let promoted = server.request(
        30,
        "thread.promote",
        json!({
            "cwd": server.work.to_string_lossy(),
            "agent": "agentB",
            "acp_session_id": "spill-utf8",
            "seed_turns": seed_turns,
        }),
    );
    let spill_thread = promoted["result"]["thread"]["thread_id"]
        .as_str()
        .unwrap()
        .to_string();
    let b = server.attach("agentB", "sess-utf8-spill", json!([]));
    server.select_target(31, &spill_thread, "agentB", None, None);
    server.bind(32, &spill_thread, "agentB", &b, "sess-utf8-spill", None);
    let prepared = server.prepare(
        33,
        &spill_thread,
        "agentB",
        &b,
        "sess-utf8-spill",
        None,
        None,
        "follow up",
        json!({"handoff_budget_bytes": 4096, "supports_resource_link": true}),
    );
    let blocks = prepared["result"]["prompt_blocks"].as_array().unwrap();
    let uri = blocks[1]["uri"].as_str().expect("resource link uri");
    assert!(uri.starts_with("file:///"), "{uri}");
    assert!(!uri.contains(' '), "space must be percent-encoded: {uri}");
    assert!(
        !uri.contains("你好"),
        "non-ASCII must be percent-encoded: {uri}"
    );
    assert!(uri.contains("%20"), "encoded space expected: {uri}");
    assert!(
        uri.contains("%E4%BD%A0%E5%A5%BD"),
        "encoded UTF-8 expected: {uri}"
    );
    assert!(!uri.contains('\\'));
}

#[test]
fn session_conflicts_are_rejected_for_bind_session_and_promote() {
    let mut server = Server::new("threads-conflict");
    let a = server.attach("agentA", "sess-conflict", json!([]));
    let cwd = server.work.to_string_lossy().to_string();
    let t1 = server.create_thread(1, "agentA", json!({}));
    let thread1 = t1["thread"]["thread_id"].as_str().unwrap().to_string();
    let t2 = server.create_thread(2, "agentA", json!({}));
    let thread2 = t2["thread"]["thread_id"].as_str().unwrap().to_string();
    server.bind(3, &thread1, "agentA", &a, "sess-conflict", None);
    let conflict = server.request(
        4,
        "thread.bind_session",
        json!({
            "thread_id": thread2,
            "agent": "agentA",
            "instance": a,
            "acp_session_id": "sess-conflict",
        }),
    );
    assert_eq!(conflict["error"]["code"], -32083, "{conflict}");
    server.bind(5, &thread2, "agentA", &a, "sess-other", None);
    let promoted_conflict = server.request(
        6,
        "thread.promote",
        json!({
            "cwd": cwd,
            "agent": "agentA",
            "acp_session_id": "sess-other",
            "instance": a,
            "seed_turns": [],
        }),
    );
    assert_eq!(
        promoted_conflict["error"]["code"], -32083,
        "{promoted_conflict}"
    );
    let promoted_ok = server.request(
        7,
        "thread.promote",
        json!({
            "cwd": cwd,
            "agent": "agentA",
            "acp_session_id": "sess-fresh",
            "instance": a,
            "seed_turns": [],
        }),
    );
    assert!(promoted_ok["result"]["thread"].is_object(), "{promoted_ok}");
}

#[test]
fn delete_failure_keeps_in_memory_thread_intact() {
    use std::os::unix::fs::symlink;
    let mut server = Server::new("threads-delete-fail");
    let a = server.attach("agentA", "sess-del-fail", json!([]));
    let created = server.create_thread(1, "agentA", json!({}));
    let thread_id = created["thread"]["thread_id"].as_str().unwrap().to_string();
    server.bind(2, &thread_id, "agentA", &a, "sess-del-fail", None);
    let outside = server.server.dir().join("outside-threads");
    std::fs::create_dir_all(&outside).expect("outside dir");
    std::fs::write(outside.join("keep"), b"keep").expect("keep file");
    let threads_root = server.server.dir().join("threads");
    if threads_root.exists() {
        std::fs::remove_dir_all(&threads_root).expect("remove prior threads dir");
    }
    symlink(&outside, &threads_root).expect("threads symlink");
    let failed = server.request(3, "thread.delete", json!({"thread_id": thread_id}));
    assert_eq!(failed["error"]["code"], -32086, "{failed}");
    let opened = server.open(4, &thread_id, None);
    assert_eq!(opened["thread"]["thread_id"], thread_id);
    let renamed = server.request(
        5,
        "thread.rename",
        json!({"thread_id": thread_id, "title": "Still alive"}),
    );
    assert_eq!(renamed["result"]["thread"]["title"], "Still alive");
    assert_eq!(
        std::fs::read_to_string(outside.join("keep")).expect("outside"),
        "keep"
    );
    std::fs::remove_file(&threads_root).expect("remove symlink");
    let deleted = server.request(6, "thread.delete", json!({"thread_id": thread_id}));
    assert_eq!(deleted["result"], json!({}), "{deleted}");
}

#[test]
fn abort_prepared_and_force_delete_race_with_in_flight_prepare() {
    let mut server = Server::new("threads-prepare-race");
    let a = server.attach("agentA", "sess-race", json!([]));
    let created = server.create_thread(1, "agentA", json!({}));
    let thread_id = created["thread"]["thread_id"].as_str().unwrap().to_string();
    server.bind(2, &thread_id, "agentA", &a, "sess-race", None);

    let prepare_params = json!({
        "thread_id": thread_id,
        "agent": "agentA",
        "instance": a,
        "acp_session_id": "sess-race",
        "user_blocks": [{"type": "text", "text": "race abort"}],
    });
    server.client.send(&json!({
        "jsonrpc": "2.0", "id": 20, "method": "thread.prepare_turn", "params": prepare_params,
    }));
    server.client.send(&json!({
        "jsonrpc": "2.0",
        "id": 21,
        "method": "thread.abort_prepared",
        "params": {"thread_id": thread_id, "turn_no": 1},
    }));
    let abort_reply = wait_for(|| server.client.take_response(21), "abort reply");
    assert_eq!(abort_reply["result"], json!({}), "{abort_reply}");
    let prepare_reply = wait_for(|| server.client.take_response(20), "prepare reply");
    if prepare_reply.get("error").is_some() {
        assert_eq!(
            prepare_reply["error"]["code"], -32084,
            "aborted in-flight prepare fails with the slot error: {prepare_reply}"
        );
    }
    let opened = wait_for(
        || {
            let opened = server.open(22, &thread_id, None);
            (opened["thread"]["running_turn"].is_null() && event_messages(&opened).is_empty())
                .then_some(opened)
        },
        "in-flight abort rollback",
    );
    assert_eq!(opened["thread"]["turn_seq"], 0);

    // options:
    // force delete racing an in-flight prepare
    let prepare_params = json!({
        "thread_id": thread_id,
        "agent": "agentA",
        "instance": a,
        "acp_session_id": "sess-race",
        "user_blocks": [{"type": "text", "text": "race delete"}],
    });
    server.client.send(&json!({
        "jsonrpc": "2.0", "id": 30, "method": "thread.prepare_turn", "params": prepare_params,
    }));
    server.client.send(&json!({
        "jsonrpc": "2.0",
        "id": 31,
        "method": "thread.delete",
        "params": {"thread_id": thread_id, "force": true},
    }));
    let delete_reply = wait_for(|| server.client.take_response(31), "force delete reply");
    assert_eq!(delete_reply["result"], json!({}), "{delete_reply}");
    let prepare_reply = wait_for(|| server.client.take_response(30), "prepare after delete");
    if prepare_reply.get("error").is_some() {
        assert!(
            [(-32080), (-32084)].contains(&prepare_reply["error"]["code"].as_i64().unwrap_or(0)),
            "prepare fails cleanly when delete wins: {prepare_reply}"
        );
    }
    let gone = server.request(32, "thread.open", json!({"thread_id": thread_id}));
    assert_eq!(gone["error"]["code"], -32080, "{gone}");
}

#[test]
fn restart_rolls_back_orphaned_prepared_turn() {
    let mut server = Server::new("threads-recover-prepared");
    let a = server.attach("agentA", "sess-rec-prepared", json!([]));
    let created = server.create_thread(1, "agentA", json!({}));
    let thread_id = created["thread"]["thread_id"].as_str().unwrap().to_string();
    server.bind(2, &thread_id, "agentA", &a, "sess-rec-prepared", None);
    let prepared = server.prepare(
        3,
        &thread_id,
        "agentA",
        &a,
        "sess-rec-prepared",
        None,
        None,
        "prepared then crashed",
        json!({}),
    );
    assert_eq!(prepared["result"]["turn_no"], 1);
    wait_for(
        || {
            let opened = server.open(4, &thread_id, None);
            (opened["thread"]["running_turn"] == 1).then_some(())
        },
        "prepared turn stored",
    );
    let dir = server.server.temp_dir();
    server.server.kill();
    let restarted = TestServer::start_in_dir(dir, "threads-recover-prepared-2", &[], &[]);
    let mut client = restarted.connect();
    let hello = client.hello(&restarted.token(), nvim_ade_server::API_VERSION);
    assert!(hello["result"].is_object(), "hello: {hello}");
    let opened = client.request(2, "thread.open", json!({"thread_id": thread_id}));
    assert_eq!(
        opened["result"]["thread"]["turn_seq"], 0,
        "orphaned prepared turn rolled back: {opened}"
    );
    assert_eq!(opened["result"]["thread"]["running_turn"], Value::Null);
    assert!(opened["result"]["events"]
        .as_array()
        .is_some_and(Vec::is_empty));
    // The thread is usable again, not wedged with -32082.
    let selected = client.request(
        3,
        "thread.select_target",
        json!({"thread_id": thread_id, "agent": "agentB"}),
    );
    assert!(selected["result"]["thread"].is_object(), "{selected}");
}

#[test]
fn restart_finalizes_orphaned_running_turn_without_advancing_sync() {
    let mut server = Server::new("threads-recover-running");
    let a = server.attach(
        "agentA",
        "sess-rec-running",
        json!([{
            "echo": false,
            "reply": false,
            "updates": [{
                "sessionUpdate": "agent_message_chunk",
                "content": {"type": "text", "text": "partial before crash"},
            }],
            "post_delay_ms": 2000,
        }]),
    );
    let created = server.create_thread(1, "agentA", json!({}));
    let thread_id = created["thread"]["thread_id"].as_str().unwrap().to_string();
    server.bind(2, &thread_id, "agentA", &a, "sess-rec-running", None);
    let prepared = server.prepare(
        3,
        &thread_id,
        "agentA",
        &a,
        "sess-rec-running",
        None,
        None,
        "work before crash",
        json!({}),
    );
    let blocks = prepared["result"]["prompt_blocks"].clone();
    server.client.notify(
        "tunnel.send",
        json!({
            "instance": a,
            "message": {
                "jsonrpc": "2.0",
                "id": 77,
                "method": "session/prompt",
                "params": {"sessionId": "sess-rec-running", "prompt": blocks},
            },
        }),
    );
    let opened = wait_for(
        || {
            let opened = server.open(50, &thread_id, None);
            (message_contains(&event_messages(&opened), "partial before crash")
                && opened["thread"]["running_turn"] == 1)
                .then_some(opened)
        },
        "partial running turn event persisted",
    );
    assert_eq!(opened["bindings"][0]["last_synced_turn"], 0);
    let dir = server.server.temp_dir();
    server.server.kill();
    let restarted = TestServer::start_in_dir(dir, "threads-recover-running-2", &[], &[]);
    let mut client = restarted.connect();
    let hello = client.hello(&restarted.token(), nvim_ade_server::API_VERSION);
    assert!(hello["result"].is_object(), "hello: {hello}");
    let opened = client.request(2, "thread.open", json!({"thread_id": thread_id}));
    assert_eq!(
        opened["result"]["thread"]["turn_seq"], 1,
        "orphaned running turn finalized: {opened}"
    );
    assert_eq!(opened["result"]["thread"]["running_turn"], Value::Null);
    let binding = opened["result"]["bindings"]
        .as_array()
        .unwrap()
        .iter()
        .find(|binding| binding["agent"] == "agentA")
        .expect("binding");
    assert_eq!(
        binding["last_synced_turn"], 0,
        "restart finalization must not advance last_synced_turn"
    );
    let events = event_messages(&opened["result"]);
    assert!(
        message_contains(&events, "partial before crash"),
        "{events:?}"
    );
    assert!(
        message_contains(&events, "_ade/thread_turn_end"),
        "{events:?}"
    );
    assert!(message_contains(&events, "service restarted"), "{events:?}");
    let selected = client.request(
        3,
        "thread.select_target",
        json!({"thread_id": thread_id, "agent": "agentB"}),
    );
    assert_eq!(
        selected["result"]["pending_handoff"],
        json!({"from_turn": 1, "to_turn": 1, "turn_count": 1}),
        "{selected}"
    );
}

#[test]
fn thread_open_after_seq_paginates_events() {
    let mut server = Server::new("threads-after-seq");
    let a = server.attach("agentA", "sess-after", json!([{"reply": "answer"}]));
    let created = server.create_thread(1, "agentA", json!({}));
    let thread_id = created["thread"]["thread_id"].as_str().unwrap().to_string();
    run_turn(
        &mut server,
        &thread_id,
        "agentA",
        &a,
        "sess-after",
        None,
        "question",
        10,
    );
    let full = server.open(20, &thread_id, None);
    let events = event_messages(&full);
    assert!(events.len() >= 4, "{events:?}");
    let after_seq = events[1]["seq"].as_i64().unwrap();
    let page = server.open(21, &thread_id, Some(after_seq));
    let page_events = event_messages(&page);
    assert!(!page_events.is_empty());
    assert!(page_events
        .iter()
        .all(|event| event["seq"].as_i64().unwrap() > after_seq));
    assert_eq!(page["last_seq"], full["last_seq"]);
    let after_last = server.open(22, &thread_id, Some(full["last_seq"].as_i64().unwrap()));
    assert!(event_messages(&after_last).is_empty());
    assert_eq!(after_last["last_seq"], full["last_seq"]);
    let too_large = server.request(
        23,
        "thread.open",
        json!({"thread_id": thread_id, "after_seq": u64::MAX}),
    );
    assert_eq!(too_large["error"]["code"], -32602, "{too_large}");
}
#[test]
fn agent_process_exit_mid_turn_finalizes_error_without_advancing_sync() {
    let mut server = Server::new("threads-agent-crash");
    let a = server.attach(
        "agentA",
        "sess-agent-crash",
        json!([{
            "echo": false,
            "reply": false,
            "updates": [{
                "sessionUpdate": "agent_message_chunk",
                "content": {"type": "text", "text": "partial work before exit"},
            }],
            "exit": true,
        }]),
    );
    let b = server.attach("agentB", "sess-agent-crash-b", json!([]));
    let created = server.create_thread(1, "agentA", json!({}));
    let thread_id = created["thread"]["thread_id"].as_str().unwrap().to_string();
    server.bind(2, &thread_id, "agentA", &a, "sess-agent-crash", None);
    let prepared = server.prepare(
        3,
        &thread_id,
        "agentA",
        &a,
        "sess-agent-crash",
        None,
        None,
        "run then crash",
        json!({}),
    );
    let blocks = prepared["result"]["prompt_blocks"].clone();
    server.client.notify(
        "tunnel.send",
        json!({
            "instance": a,
            "message": {
                "jsonrpc": "2.0",
                "id": 88,
                "method": "session/prompt",
                "params": {"sessionId": "sess-agent-crash", "prompt": blocks},
            },
        }),
    );
    let opened = wait_for(
        || {
            let opened = server.open(10, &thread_id, None);
            (opened["thread"]["running_turn"].is_null()
                && opened["thread"]["turn_seq"] == 1
                && message_contains(&event_messages(&opened), "_ade/thread_turn_end"))
            .then_some(opened)
        },
        "agent exit mid-turn finalization",
    );
    let binding_a = opened["bindings"]
        .as_array()
        .unwrap()
        .iter()
        .find(|binding| binding["agent"] == "agentA")
        .expect("binding A");
    assert_eq!(
        binding_a["last_synced_turn"], 0,
        "agent death must not advance last_synced_turn"
    );
    let events = event_messages(&opened);
    assert!(
        message_contains(&events, "partial work before exit"),
        "{events:?}"
    );
    assert!(
        message_contains(&events, "agent process exited"),
        "{events:?}"
    );

    server.select_target(11, &thread_id, "agentB", None, None);
    server.bind(12, &thread_id, "agentB", &b, "sess-agent-crash-b", None);
    let next = server.prepare(
        13,
        &thread_id,
        "agentB",
        &b,
        "sess-agent-crash-b",
        None,
        None,
        "continue after crash",
        json!({}),
    );
    let handoff = handoff_text(&next["result"]["prompt_blocks"]);
    assert!(handoff.contains("synced_turns=\"1..1\""), "{handoff}");
    assert!(handoff.contains("partial work before exit"), "{handoff}");
    assert!(handoff.contains("agent process exited"), "{handoff}");
}
