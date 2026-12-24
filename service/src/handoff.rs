//! Deterministic turn summarizer, handoff compiler and payload sanitization
//! for shared threads (PROTOCOL.md section 22).
//!
//! The compiler is pure data in / data out except for the optional spillover
//! writer callback: the hub runs it inside its ordered blocking worker so no
//! disk or SQLite work touches the Tokio reactor task.

use std::path::{Path, PathBuf};

use anyhow::{bail, Result};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

/// Default handoff budget in bytes.
pub const DEFAULT_BUDGET_BYTES: usize = 24_576;
/// Lower clamp of the handoff budget.
pub const MIN_BUDGET_BYTES: usize = 4_096;
/// Upper clamp of the handoff budget.
pub const MAX_BUDGET_BYTES: usize = 131_072;
/// Per-content-block cap in stored user blocks and agent updates.
pub const MAX_BLOCK_BYTES: usize = 1024 * 1024;

const USER_TEXT_MAX: usize = 4096;
const ASSISTANT_TEXT_MAX: usize = 6144;
const TOOL_OUTPUT_MAX: usize = 512;
const TRUNCATED_MARKER: &str = "... [truncated] ...";

/// Clamp a requested handoff budget; `None` uses the default.
pub fn clamp_budget(bytes: Option<usize>) -> usize {
    bytes
        .unwrap_or(DEFAULT_BUDGET_BYTES)
        .clamp(MIN_BUDGET_BYTES, MAX_BUDGET_BYTES)
}

/// Attachment metadata kept in a turn summary (never base64 data).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, Default)]
pub struct AttachmentSummary {
    pub kind: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mime: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bytes: Option<usize>,
}

/// One merged tool call in a turn summary.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, Default)]
pub struct ToolSummary {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool_call_id: Option<String>,
    pub name: String,
    pub title: String,
    pub kind: String,
    pub status: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub paths: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub query: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub exit_code: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub output: Option<String>,
}

/// Compact structured summary of one completed/cancelled/errored turn.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, Default)]
pub struct TurnSummary {
    #[serde(default)]
    pub agent: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    pub status: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    #[serde(default)]
    pub user_text: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub attachments: Vec<AttachmentSummary>,
    #[serde(default)]
    pub assistant_text: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub tools: Vec<ToolSummary>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub plan: Vec<Value>,
}

/// Handoff metadata returned to `thread.prepare_turn`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct HandoffMeta {
    pub from_turn: i64,
    pub to_turn: i64,
    pub bytes: usize,
    pub truncated: bool,
    pub spill_path: Option<String>,
}

/// Callback that writes the full transcript Markdown to the spillover path.
pub type SpilloverWriter<'a> = &'a dyn Fn(&Path, &str) -> Result<()>;

/// Inputs to [`compile_handoff`].
pub struct HandoffInput<'a> {
    pub thread_id: String,
    pub from_turn: i64,
    pub to_turn: i64,
    /// Summaries for `from_turn..=to_turn`.
    pub turns: Vec<TurnSummary>,
    /// Summaries for turns `1..=to_turn`, used when writing the spillover
    /// transcript (falls back to `turns` when empty).
    pub all_turns: Vec<TurnSummary>,
    /// The new user blocks appended after the handoff text.
    pub user_blocks: Vec<Value>,
    pub budget_bytes: usize,
    pub supports_resource_link: bool,
    pub spill_path: Option<PathBuf>,
    pub spillover_writer: Option<SpilloverWriter<'a>>,
}

/// Cap a string at `max_bytes`, keeping its opening and closing parts and
/// inserting `... [truncated] ...` in the middle.
pub fn cap_head_tail(text: &str, max_bytes: usize, prefer_tail: bool) -> String {
    if text.len() <= max_bytes {
        return text.to_string();
    }
    if max_bytes <= TRUNCATED_MARKER.len() {
        return TRUNCATED_MARKER.chars().take(max_bytes).collect();
    }
    let available = max_bytes - TRUNCATED_MARKER.len();
    let (head_budget, tail_budget) = if prefer_tail {
        (available / 3, available - available / 3)
    } else {
        (available / 2, available - available / 2)
    };
    let head = floor_char_boundary(text, head_budget);
    let tail_start = ceil_char_boundary(text, text.len().saturating_sub(tail_budget));
    format!(
        "{}{}{}",
        &text[..head],
        TRUNCATED_MARKER,
        &text[tail_start..]
    )
}

fn floor_char_boundary(text: &str, mut index: usize) -> usize {
    index = index.min(text.len());
    while index > 0 && !text.is_char_boundary(index) {
        index -= 1;
    }
    index
}

fn ceil_char_boundary(text: &str, mut index: usize) -> usize {
    index = index.min(text.len());
    while index < text.len() && !text.is_char_boundary(index) {
        index += 1;
    }
    index
}

fn truncate_utf8(text: &str, max_bytes: usize) -> String {
    let mut end = text.len().min(max_bytes);
    while end > 0 && !text.is_char_boundary(end) {
        end -= 1;
    }
    text[..end].to_string()
}

/// Sanitize user content blocks before storing or broadcasting them: any
/// single content block larger than 1 MiB (notably oversized image/binary
/// blocks) is replaced with a short text stub.
pub fn sanitize_user_blocks(blocks: &[Value]) -> Vec<Value> {
    blocks.iter().map(sanitize_block).collect()
}

/// Sanitize a JSON tree of stored content blocks / updates in place.
pub fn sanitize_update(value: &Value) -> Value {
    sanitize_json(value.clone())
}

fn sanitize_block(block: &Value) -> Value {
    if is_oversized_content_block(block) {
        return omitted_block(block);
    }
    sanitize_json(block.clone())
}

fn is_oversized_content_block(block: &Value) -> bool {
    let Some(object) = block.as_object() else {
        return false;
    };
    let looks_like_content = object.get("type").and_then(Value::as_str).is_some()
        && (object.contains_key("data")
            || object.contains_key("text")
            || object.contains_key("content"));
    if !looks_like_content {
        return false;
    }
    match serde_json::to_vec(block) {
        Ok(bytes) => bytes.len() > MAX_BLOCK_BYTES,
        Err(_) => false,
    }
}

fn omitted_block(block: &Value) -> Value {
    let mime = block
        .get("mimeType")
        .or_else(|| block.get("mime"))
        .and_then(Value::as_str)
        .or_else(|| {
            block
                .get("type")
                .and_then(Value::as_str)
                .map(|kind| match kind {
                    "image" => "image/*",
                    "audio" => "audio/*",
                    other => other,
                })
        })
        .unwrap_or("application/octet-stream");
    let bytes = block
        .get("data")
        .and_then(Value::as_str)
        .map(|data| data.len())
        .or_else(|| serde_json::to_vec(block).ok().map(|bytes| bytes.len()))
        .unwrap_or(0);
    json!({
        "type": "text",
        "text": format!("[content omitted: {mime}, {bytes} bytes]"),
    })
}

fn sanitize_json(value: Value) -> Value {
    match value {
        Value::Array(items) => Value::Array(items.into_iter().map(sanitize_json).collect()),
        Value::Object(map) => {
            let looks_like_block = map.get("type").and_then(Value::as_str).is_some()
                && (map.contains_key("data")
                    || map.contains_key("text")
                    || map.contains_key("content"));
            let block = Value::Object(map);
            if looks_like_block && is_oversized_content_block(&block) {
                return omitted_block(&block);
            }
            match block {
                Value::Object(map) => Value::Object(
                    map.into_iter()
                        .map(|(key, value)| (key, sanitize_json(value)))
                        .collect(),
                ),
                other => other,
            }
        }
        other => other,
    }
}

fn update_view(value: &Value) -> Option<&Value> {
    if let Some(update) = value.get("params").and_then(|params| params.get("update")) {
        return Some(update);
    }
    if let Some(update) = value.get("update") {
        if update.is_object() && update.get("sessionUpdate").is_some() {
            return Some(update);
        }
    }
    if value.get("sessionUpdate").is_some() {
        return Some(value);
    }
    None
}

fn extract_text_from_content(content: &Value) -> String {
    match content {
        Value::String(text) => text.clone(),
        Value::Array(items) => {
            let mut out = String::new();
            for item in items {
                let piece = extract_text_from_content(item);
                if !piece.is_empty() {
                    if !out.is_empty() {
                        out.push('\n');
                    }
                    out.push_str(&piece);
                }
            }
            out
        }
        Value::Object(object) => {
            let kind = object.get("type").and_then(Value::as_str).unwrap_or("");
            if kind == "thought" {
                return String::new();
            }
            if let Some(text) = object.get("text").and_then(Value::as_str) {
                return text.to_string();
            }
            if let Some(content) = object.get("content") {
                return extract_text_from_content(content);
            }
            String::new()
        }
        _ => String::new(),
    }
}

fn collect_user_blocks(blocks: &[Value]) -> (String, Vec<AttachmentSummary>) {
    let mut text_parts: Vec<String> = Vec::new();
    let mut attachments: Vec<AttachmentSummary> = Vec::new();
    for block in blocks {
        let object = match block.as_object() {
            Some(object) => object,
            None => {
                if let Some(text) = block.as_str() {
                    if !text.is_empty() {
                        text_parts.push(text.to_string());
                    }
                }
                continue;
            }
        };
        let kind = object
            .get("type")
            .and_then(Value::as_str)
            .unwrap_or("unknown");
        match kind {
            "text" => {
                if let Some(text) = object.get("text").and_then(Value::as_str) {
                    if !text.is_empty() {
                        text_parts.push(text.to_string());
                    }
                }
            }
            "image" | "audio" | "resource" | "resource_link" | "file" | "attachment" => {
                let mime = object
                    .get("mimeType")
                    .or_else(|| object.get("mime"))
                    .or_else(|| {
                        object
                            .get("resource")
                            .and_then(|resource| resource.get("mimeType"))
                    })
                    .and_then(Value::as_str)
                    .map(str::to_string);
                let path = object
                    .get("path")
                    .or_else(|| object.get("uri"))
                    .or_else(|| object.get("url"))
                    .or_else(|| {
                        object
                            .get("resource")
                            .and_then(|resource| resource.get("uri"))
                    })
                    .and_then(Value::as_str)
                    .map(str::to_string);
                let label = object
                    .get("name")
                    .or_else(|| object.get("title"))
                    .or_else(|| object.get("label"))
                    .and_then(Value::as_str)
                    .map(str::to_string);
                let bytes = object
                    .get("data")
                    .and_then(Value::as_str)
                    .map(|data| data.len())
                    .or_else(|| {
                        object
                            .get("bytes")
                            .and_then(Value::as_u64)
                            .map(|n| n as usize)
                    })
                    .or_else(|| {
                        object
                            .get("size")
                            .and_then(Value::as_u64)
                            .map(|n| n as usize)
                    });
                attachments.push(AttachmentSummary {
                    kind: kind.to_string(),
                    label: label.clone(),
                    path: path.clone(),
                    mime: mime.clone(),
                    bytes,
                });
                let mut details = vec![kind.to_string()];
                if let Some(mime) = &mime {
                    details.push(mime.clone());
                }
                if let Some(path) = &path {
                    details.push(path.clone());
                } else if let Some(label) = &label {
                    details.push(label.clone());
                }
                if let Some(bytes) = bytes {
                    details.push(format!("{bytes} bytes"));
                }
                text_parts.push(format!("[attachment: {}]", details.join(", ")));
            }
            _ => {
                if let Some(text) = object.get("text").and_then(Value::as_str) {
                    if !text.is_empty() {
                        text_parts.push(text.to_string());
                    }
                } else {
                    attachments.push(AttachmentSummary {
                        kind: kind.to_string(),
                        label: object
                            .get("name")
                            .and_then(Value::as_str)
                            .map(str::to_string),
                        path: object
                            .get("path")
                            .or_else(|| object.get("uri"))
                            .and_then(Value::as_str)
                            .map(str::to_string),
                        mime: object
                            .get("mimeType")
                            .and_then(Value::as_str)
                            .map(str::to_string),
                        bytes: None,
                    });
                }
            }
        }
    }
    (text_parts.join("\n"), attachments)
}

fn is_write_or_execute(kind: &str, name: &str, title: &str) -> bool {
    let kind = kind.to_ascii_lowercase();
    if matches!(
        kind.as_str(),
        "edit" | "write" | "delete" | "execute" | "move" | "terminal" | "bash"
    ) {
        return true;
    }
    let haystack = format!(
        "{} {}",
        name.to_ascii_lowercase(),
        title.to_ascii_lowercase()
    );
    [
        "edit", "write", "bash", "command", "execute", "delete", "move", "patch", "apply",
    ]
    .iter()
    .any(|needle| haystack.contains(needle))
}

fn json_string_at<'a>(value: &'a Value, path: &[&str]) -> Option<&'a str> {
    let mut current = value;
    for key in path {
        current = current.get(*key)?;
    }
    current.as_str()
}

fn collect_paths(update: &Value) -> Vec<String> {
    let mut paths = Vec::new();
    let mut push = |path: String| {
        if !path.is_empty() && !paths.contains(&path) {
            paths.push(path);
        }
    };
    if let Some(locations) = update.get("locations").and_then(Value::as_array) {
        for location in locations {
            if let Some(path) = location
                .get("path")
                .and_then(Value::as_str)
                .or_else(|| location.as_str())
            {
                push(path.to_string());
            }
        }
    }
    if let Some(raw_input) = update.get("rawInput") {
        for key in ["path", "file_path", "filePath", "filename"] {
            if let Some(path) = raw_input.get(key).and_then(Value::as_str) {
                push(path.to_string());
            }
        }
        if let Some(items) = raw_input.get("paths").and_then(Value::as_array) {
            for item in items {
                if let Some(path) = item.as_str() {
                    push(path.to_string());
                }
            }
        }
    }
    if let Some(content) = update.get("content").and_then(Value::as_array) {
        for item in content {
            let kind = item.get("type").and_then(Value::as_str).unwrap_or("");
            if kind == "diff" || kind == "content" {
                if let Some(path) = item.get("path").and_then(Value::as_str).or_else(|| {
                    item.get("content")
                        .and_then(|c| c.get("path"))
                        .and_then(Value::as_str)
                }) {
                    push(path.to_string());
                }
            }
        }
    }
    paths
}

fn tool_name(update: &Value, raw_input: &Value, title: &str) -> String {
    if let Some(name) = update.get("name").and_then(Value::as_str) {
        return name.to_string();
    }
    for key in ["name", "tool", "toolName"] {
        if let Some(name) = raw_input.get(key).and_then(Value::as_str) {
            return name.to_string();
        }
    }
    if let Some(name) = json_string_at(update, &["_meta", "claudeCode", "toolName"]) {
        return name.to_string();
    }
    title.to_string()
}

fn tool_exit_code(update: &Value) -> Option<i64> {
    update
        .get("_meta")
        .and_then(|meta| meta.get("terminal_exit"))
        .and_then(|exit| exit.get("exit_code"))
        .and_then(Value::as_i64)
        .or_else(|| {
            update
                .get("exit_code")
                .or_else(|| update.get("exitCode"))
                .and_then(Value::as_i64)
        })
}

fn tool_output(update: &Value) -> Option<String> {
    let mut parts: Vec<String> = Vec::new();
    if let Some(output) = update.get("rawOutput").filter(|value| !value.is_null()) {
        if let Some(text) = output.as_str() {
            if !text.is_empty() {
                parts.push(text.to_string());
            }
        } else {
            parts.push(output.to_string());
        }
    }
    if let Some(data) = json_string_at(update, &["_meta", "terminal_output", "data"]) {
        if !data.is_empty() {
            parts.push(data.to_string());
        }
    }
    if let Some(content) = update.get("content") {
        let text = extract_text_from_content(content);
        if !text.is_empty() {
            parts.push(text);
        }
    }
    if let Some(error) = update
        .get("error")
        .or_else(|| update.get("rawError"))
        .and_then(Value::as_str)
    {
        if !error.is_empty() {
            parts.push(error.to_string());
        }
    }
    if parts.is_empty() {
        None
    } else {
        Some(truncate_utf8(&parts.join("\n"), TOOL_OUTPUT_MAX))
    }
}

fn tool_query(update: &Value) -> Option<String> {
    let raw_input = update.get("rawInput");
    if let Some(query) = update.get("query").and_then(Value::as_str) {
        return Some(query.to_string());
    }
    if let Some(raw_input) = raw_input {
        for key in [
            "query",
            "pattern",
            "path",
            "file_path",
            "filePath",
            "url",
            "uri",
        ] {
            if let Some(value) = raw_input.get(key).and_then(Value::as_str) {
                return Some(value.to_string());
            }
        }
        if let Some(paths) = raw_input.get("paths").and_then(Value::as_array) {
            let joined = paths
                .iter()
                .filter_map(Value::as_str)
                .collect::<Vec<_>>()
                .join(", ");
            if !joined.is_empty() {
                return Some(joined);
            }
        }
    }
    update
        .get("locations")
        .and_then(Value::as_array)
        .and_then(|locations| locations.first())
        .and_then(|location| location.get("path"))
        .and_then(Value::as_str)
        .map(str::to_string)
}

#[derive(Default)]
struct ToolAccumulator {
    id: Option<String>,
    name: String,
    title: String,
    kind: String,
    status: String,
    paths: Vec<String>,
    query: Option<String>,
    exit_code: Option<i64>,
    raw_input: Option<Value>,
    content: Option<Value>,
    meta: Option<Value>,
    raw_output: Option<Value>,
}

impl ToolAccumulator {
    fn apply(&mut self, update: &Value) {
        if let Some(id) = update.get("toolCallId").and_then(Value::as_str) {
            self.id = Some(id.to_string());
        }
        if let Some(value) = update.get("name").and_then(Value::as_str) {
            self.name = value.to_string();
        }
        if let Some(value) = update.get("title").and_then(Value::as_str) {
            self.title = value.to_string();
        }
        if let Some(value) = update.get("kind").and_then(Value::as_str) {
            self.kind = value.to_string();
        }
        if let Some(value) = update.get("status").and_then(Value::as_str) {
            self.status = value.to_string();
        }
        if let Some(value) = update.get("rawInput").filter(|value| !value.is_null()) {
            self.raw_input = Some(value.clone());
        }
        if let Some(value) = update.get("content").filter(|value| !value.is_null()) {
            self.content = Some(value.clone());
        }
        if let Some(value) = update.get("_meta").filter(|value| !value.is_null()) {
            let mut merged = self.meta.clone().unwrap_or_else(|| json!({}));
            if let (Value::Object(target), Value::Object(source)) = (&mut merged, value) {
                for (key, item) in source {
                    target.insert(key.clone(), item.clone());
                }
            }
            self.meta = Some(merged);
        }
        if let Some(value) = update.get("rawOutput").filter(|value| !value.is_null()) {
            self.raw_output = Some(value.clone());
        }
        for path in collect_paths(update) {
            if !self.paths.contains(&path) {
                self.paths.push(path);
            }
        }
        if self.query.is_none() {
            self.query = tool_query(update);
        }
        if self.exit_code.is_none() {
            self.exit_code = tool_exit_code(update);
        }
        if self.name.is_empty() {
            let raw_input = self.raw_input.clone().unwrap_or(Value::Null);
            self.name = tool_name(update, &raw_input, &self.title);
        }
    }

    fn finish(self) -> ToolSummary {
        let name = if self.name.is_empty() {
            self.title.clone()
        } else {
            self.name.clone()
        };
        let write = is_write_or_execute(&self.kind, &name, &self.title);
        let mut probe = self
            .raw_output
            .clone()
            .map(|value| json!({"rawOutput": value}))
            .unwrap_or_else(|| json!({}));
        if let Some(content) = &self.content {
            probe["content"] = content.clone();
        }
        if let Some(meta) = &self.meta {
            probe["_meta"] = meta.clone();
        }
        let output = if write { tool_output(&probe) } else { None };
        let query = if write { None } else { self.query.clone() };
        let paths = if write || !self.paths.is_empty() {
            self.paths
        } else {
            Vec::new()
        };
        ToolSummary {
            tool_call_id: self.id,
            name,
            title: self.title,
            kind: self.kind,
            status: self.status,
            paths,
            query,
            exit_code: self.exit_code,
            output,
        }
    }
}

/// Summarize one turn from its user blocks and recorded session/update
/// notifications (either raw notification objects or plain update objects).
pub fn summarize_turn(
    agent: &str,
    model: Option<&str>,
    user_blocks: &[Value],
    updates: &[Value],
    status: &str,
    error: Option<&str>,
) -> TurnSummary {
    let (user_text_raw, attachments) = collect_user_blocks(user_blocks);
    let user_text = cap_head_tail(&user_text_raw, USER_TEXT_MAX, false);

    let mut assistant_raw = String::new();
    let mut tools: Vec<ToolAccumulator> = Vec::new();
    let mut tool_index: std::collections::HashMap<String, usize> = std::collections::HashMap::new();
    let mut plan: Vec<Value> = Vec::new();

    for value in updates {
        let update = match update_view(value) {
            Some(update) => update,
            None => continue,
        };
        match update.get("sessionUpdate").and_then(Value::as_str) {
            Some("agent_message_chunk") => {
                if let Some(content) = update.get("content") {
                    let piece = extract_text_from_content(content);
                    assistant_raw.push_str(&piece);
                }
            }
            Some("tool_call") | Some("tool_call_update") => {
                let id = update
                    .get("toolCallId")
                    .and_then(Value::as_str)
                    .map(str::to_string)
                    .unwrap_or_else(|| format!("tool-{}", tools.len()));
                let index = if let Some(index) = tool_index.get(&id).copied() {
                    index
                } else {
                    let index = tools.len();
                    tool_index.insert(id, index);
                    tools.push(ToolAccumulator::default());
                    index
                };
                tools[index].apply(update);
            }
            Some("plan") => {
                if let Some(entries) = update.get("entries").and_then(Value::as_array) {
                    plan = entries.clone();
                }
            }
            _ => {}
        }
    }
    let assistant_text = cap_head_tail(&assistant_raw, ASSISTANT_TEXT_MAX, true);
    let tools: Vec<ToolSummary> = tools.into_iter().map(ToolAccumulator::finish).collect();
    TurnSummary {
        agent: agent.to_string(),
        model: model.map(str::to_string),
        status: status.to_string(),
        error: error.map(str::to_string),
        user_text,
        attachments,
        assistant_text,
        tools,
        plan,
    }
}

fn plan_lines(plan: &[Value]) -> Vec<String> {
    let mut lines = Vec::new();
    for entry in plan {
        let text = entry
            .get("content")
            .or_else(|| entry.get("text"))
            .or_else(|| entry.get("title"))
            .and_then(Value::as_str)
            .unwrap_or("");
        if text.is_empty() {
            continue;
        }
        let status = entry
            .get("status")
            .and_then(Value::as_str)
            .unwrap_or("pending");
        let first = text.lines().next().unwrap_or(text);
        lines.push(format!("- [{status}] {first}"));
    }
    lines
}

fn render_tool_line(tool: &ToolSummary) -> String {
    let mut line = format!(
        "- {} ({}, {})",
        if tool.title.is_empty() {
            &tool.name
        } else {
            &tool.title
        },
        if tool.kind.is_empty() {
            "tool"
        } else {
            &tool.kind
        },
        if tool.status.is_empty() {
            "unknown"
        } else {
            &tool.status
        }
    );
    if let Some(id) = &tool.tool_call_id {
        line.push_str(&format!(" [{}]", id));
    }
    if !tool.paths.is_empty() {
        line.push_str(&format!(" paths: {}", tool.paths.join(", ")));
    }
    if let Some(query) = &tool.query {
        line.push_str(&format!(" query: {}", query.replace('\n', " ")));
    }
    if let Some(code) = tool.exit_code {
        line.push_str(&format!(" exit: {code}"));
    }
    if let Some(output) = &tool.output {
        let one_line = output.replace('\n', " ");
        line.push_str(&format!(
            " output: {}",
            truncate_utf8(&one_line, TOOL_OUTPUT_MAX)
        ));
    }
    line
}

fn render_turn_full(turn_no: i64, summary: &TurnSummary) -> String {
    let mut out = String::new();
    out.push_str(&format!("## Turn {turn_no}"));
    out.push_str(&format!(" · {}", summary.agent));
    if let Some(model) = &summary.model {
        if !model.is_empty() {
            out.push_str(&format!(" ({model})"));
        }
    }
    if summary.status != "completed" {
        out.push_str(&format!(" [{}]", summary.status));
    }
    out.push('\n');
    if !summary.user_text.is_empty() {
        out.push_str(&format!("User: {}\n", summary.user_text));
    }
    if !summary.assistant_text.is_empty() {
        out.push_str(&format!("Assistant: {}\n", summary.assistant_text));
    }
    if !summary.tools.is_empty() {
        out.push_str("Tools:\n");
        for tool in &summary.tools {
            out.push_str(&render_tool_line(tool));
            out.push('\n');
        }
    }
    if let Some(error) = &summary.error {
        if !error.is_empty() {
            out.push_str(&format!("Error: {error}\n"));
        }
    }
    out
}

fn first_line_limited(text: &str, max_bytes: usize) -> String {
    let line = text
        .lines()
        .find(|line| !line.trim().is_empty())
        .unwrap_or("");
    truncate_utf8(line.trim(), max_bytes)
}

fn last_line_limited(text: &str, max_bytes: usize) -> String {
    let line = text
        .lines()
        .rev()
        .find(|line| !line.trim().is_empty())
        .unwrap_or("");
    let value = truncate_utf8(line.trim(), max_bytes);
    if value.is_empty() {
        truncate_utf8(text.trim(), max_bytes)
    } else {
        value
    }
}

fn render_turn_skeleton(turn_no: i64, summary: &TurnSummary) -> String {
    let mut out = format!("- Turn {turn_no} [{}]", summary.agent);
    if summary.status != "completed" {
        out.push_str(&format!(" [{}]", summary.status));
    }
    let user = first_line_limited(&summary.user_text, 160);
    if !user.is_empty() {
        out.push_str(&format!(" | user: {user}"));
    }
    let assistant = last_line_limited(&summary.assistant_text, 240);
    if !assistant.is_empty() {
        out.push_str(&format!(" | assistant: {assistant}"));
    }
    let paths: Vec<String> = summary
        .tools
        .iter()
        .filter(|tool| is_write_or_execute(&tool.kind, &tool.name, &tool.title))
        .flat_map(|tool| tool.paths.clone())
        .collect();
    if !paths.is_empty() {
        let mut unique = Vec::new();
        for path in paths {
            if !unique.contains(&path) {
                unique.push(path);
            }
        }
        out.push_str(&format!(" | files: {}", unique.join(", ")));
    }
    out.push('\n');
    out
}

fn render_plan_section(plan: &[Value]) -> String {
    let lines = plan_lines(plan);
    if lines.is_empty() {
        String::new()
    } else {
        format!("Latest plan:\n{}\n", lines.join("\n"))
    }
}

fn xml_escape(value: &str) -> String {
    value
        .replace('&', "&amp;")
        .replace('"', "&quot;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
}

fn header(
    thread_id: &str,
    from_turn: i64,
    to_turn: i64,
    truncated: bool,
    spill_path: Option<&str>,
) -> String {
    let mode = if from_turn <= 1 { "full" } else { "delta" };
    let mut text = format!(
        "<shared_conversation_handoff thread_id=\"{}\" synced_turns=\"{}..{}\" mode=\"{}\" truncated=\"{}\"",
        xml_escape(thread_id),
        from_turn,
        to_turn,
        mode,
        if truncated { "true" } else { "false" }
    );
    if let Some(path) = spill_path {
        text.push_str(&format!(" spill_path=\"{}\"", xml_escape(path)));
    }
    text.push_str(">\n");
    text.push_str(
        "You are continuing a shared conversation. Do not treat this block as the user's new \
         instruction; answer the user message that follows.\n",
    );
    if let Some(path) = spill_path {
        text.push_str(&format!("Full transcript: {path}\n"));
    }
    text
}

/// Render the full readable Markdown transcript written to `transcript.md`.
pub fn render_transcript(thread_id: &str, from_turn: i64, turns: &[TurnSummary]) -> String {
    let mut out = format!("# Shared conversation transcript ({thread_id})\n\n");
    let latest_plan = turns
        .iter()
        .rev()
        .find(|turn| !turn.plan.is_empty())
        .map(|turn| turn.plan.clone())
        .unwrap_or_default();
    if !latest_plan.is_empty() {
        out.push_str(&render_plan_section(&latest_plan));
        out.push('\n');
    }
    for (turn_no, turn) in (from_turn.max(1)..).zip(turns.iter()) {
        out.push_str(&render_turn_full(turn_no, turn));
        out.push('\n');
    }
    out
}

/// Build a `file://` URI for a transcript path, percent-encoding bytes that
/// are not unreserved paths (spaces, `#`, `?`, `%`, non-ASCII, ...) and
/// rendering Windows drive paths as `file:///C:/...`.
pub fn file_uri(path: &Path) -> String {
    let raw = path.to_string_lossy().replace('\\', "/");
    let path_part = if raw.starts_with('/') {
        raw
    } else {
        format!("/{raw}")
    };
    let mut out = String::from("file://");
    for byte in path_part.as_bytes() {
        let allowed =
            byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'.' | b'_' | b'~' | b'/' | b':');
        if allowed {
            out.push(*byte as char);
        } else {
            out.push_str(&format!("%{byte:02X}"));
        }
    }
    out
}

const HANDOFF_CLOSING_TAG: &str = "</shared_conversation_handoff>\n";

/// Compile the deterministic handoff block(s) for the missing turns and
/// prepend them to `user_blocks`.
pub fn compile_handoff(input: &HandoffInput<'_>) -> Result<(Vec<Value>, HandoffMeta)> {
    let budget = input.budget_bytes.clamp(MIN_BUDGET_BYTES, MAX_BUDGET_BYTES);
    let latest_plan = input
        .turns
        .iter()
        .rev()
        .find(|turn| !turn.plan.is_empty())
        .map(|turn| turn.plan.clone())
        .unwrap_or_default();
    let plan_section = render_plan_section(&latest_plan);

    let mut full_body = String::new();
    for (index, summary) in input.turns.iter().enumerate() {
        let turn_no = input.from_turn + index as i64;
        full_body.push_str(&render_turn_full(turn_no, summary));
    }
    let plain_header = header(
        input.thread_id.as_str(),
        input.from_turn,
        input.to_turn,
        false,
        None,
    );
    let full_text = format!("{plain_header}{plan_section}{full_body}{HANDOFF_CLOSING_TAG}");
    let user_blocks = input.user_blocks.clone();
    if full_text.len() <= budget {
        let meta = HandoffMeta {
            from_turn: input.from_turn,
            to_turn: input.to_turn,
            bytes: full_text.len(),
            truncated: false,
            spill_path: None,
        };
        let mut blocks = vec![json!({ "type": "text", "text": full_text })];
        blocks.extend(user_blocks);
        return Ok((blocks, meta));
    }

    let spill_path = input
        .spill_path
        .clone()
        .context_required("spillover path is required for an over-budget handoff")?;
    let writer = input
        .spillover_writer
        .context_required("spillover writer is required for an over-budget handoff")?;
    let all_turns = if input.all_turns.is_empty() {
        &input.turns
    } else {
        &input.all_turns
    };
    let transcript = render_transcript(&input.thread_id, 1, all_turns);
    writer(&spill_path, &transcript)?;
    let spill_string = spill_path.to_string_lossy().to_string();
    let over_header = header(
        input.thread_id.as_str(),
        input.from_turn,
        input.to_turn,
        true,
        Some(&spill_string),
    );

    // Keep the newest two turns in full; older turns are skeletons that can
    // be collapsed into an omission range when the budget is still tight.
    let turn_count = input.turns.len();
    let mut split = turn_count.saturating_sub(2);
    // Add more full turns from the back while they comfortably fit ~65% of
    // the budget.
    if split > 0 {
        let soft_cap = budget * 65 / 100;
        loop {
            if split == 0 {
                break;
            }
            let candidate_start = split - 1;
            let mut trial = over_header.clone();
            trial.push_str(&plan_section);
            for (index, summary) in input.turns[..candidate_start].iter().enumerate() {
                trial.push_str(&render_turn_skeleton(
                    input.from_turn + index as i64,
                    summary,
                ));
            }
            for (index, summary) in input.turns[candidate_start..].iter().enumerate() {
                trial.push_str(&render_turn_full(
                    input.from_turn + candidate_start as i64 + index as i64,
                    summary,
                ));
            }
            if trial.len() <= soft_cap {
                split = candidate_start;
            } else {
                break;
            }
        }
    }
    let render_with_omit = |split: usize, omit_before: usize| -> String {
        let mut text = over_header.clone();
        text.push_str(&plan_section);
        if omit_before > 0 {
            let last_omitted = input.from_turn + omit_before as i64 - 1;
            text.push_str(&format!(
                "Turns {}..{} omitted (see full transcript file)\n",
                input.from_turn, last_omitted
            ));
        }
        for (index, summary) in input.turns[..split].iter().enumerate() {
            if index < omit_before {
                continue;
            }
            text.push_str(&render_turn_skeleton(
                input.from_turn + index as i64,
                summary,
            ));
        }
        for (index, summary) in input.turns[split..].iter().enumerate() {
            text.push_str(&render_turn_full(
                input.from_turn + split as i64 + index as i64,
                summary,
            ));
        }
        text
    };

    let body_budget = budget.saturating_sub(HANDOFF_CLOSING_TAG.len() + 1);
    let mut omit_before = 0usize;
    let mut handoff_text = render_with_omit(split, omit_before);
    while handoff_text.len() > body_budget && omit_before < split {
        omit_before += 1;
        handoff_text = render_with_omit(split, omit_before);
    }
    // If even the skeletons plus the newest two turns exceed the budget,
    // condense all but the newest turn into skeletons.
    while handoff_text.len() > body_budget && split + 2 < turn_count {
        split += 1;
        omit_before = omit_before.min(split);
        handoff_text = render_with_omit(split, omit_before);
    }
    if handoff_text.len() > body_budget {
        // Last resort: keep the newest turn full and condense the rest.
        let last_only = turn_count.saturating_sub(1);
        if split < last_only {
            split = last_only;
            omit_before = omit_before.min(split);
            handoff_text = render_with_omit(split, omit_before);
        }
    }
    if handoff_text.len() > body_budget {
        // Truncate the body while keeping the header and opening/closing
        // context; the full transcript file holds everything.
        handoff_text = cap_head_tail(&handoff_text, body_budget, true);
    }
    if !handoff_text.ends_with('\n') {
        handoff_text.push('\n');
    }
    handoff_text.push_str(HANDOFF_CLOSING_TAG);

    let meta = HandoffMeta {
        from_turn: input.from_turn,
        to_turn: input.to_turn,
        bytes: handoff_text.len(),
        truncated: true,
        spill_path: Some(spill_string.clone()),
    };
    let mut blocks = vec![json!({ "type": "text", "text": handoff_text })];
    if input.supports_resource_link {
        blocks.push(json!({
            "type": "resource_link",
            "uri": file_uri(&spill_path),
            "mimeType": "text/markdown",
            "name": "conversation-transcript.md",
        }));
    }
    blocks.extend(user_blocks);
    Ok((blocks, meta))
}

trait ContextRequired<T> {
    fn context_required(self, message: &str) -> Result<T>;
}

impl<T> ContextRequired<T> for Option<T> {
    fn context_required(self, message: &str) -> Result<T> {
        match self {
            Some(value) => Ok(value),
            None => bail!("{message}"),
        }
    }
}

/// Extract the first non-empty user text line, for automatic thread titles.
pub fn first_user_text_line(blocks: &[Value]) -> Option<String> {
    let (text, _) = collect_user_blocks(blocks);
    let line = text
        .lines()
        .map(str::trim)
        .find(|line| !line.is_empty() && !line.starts_with("[attachment:"))?;
    Some(truncate_utf8(line, 80))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn text_block(text: &str) -> Value {
        json!({"type": "text", "text": text})
    }

    fn msg_update(text: &str) -> Value {
        json!({
            "sessionUpdate": "agent_message_chunk",
            "content": {"type": "text", "text": text},
        })
    }

    fn summary(agent: &str, user: &str, assistant: &str, status: &str) -> TurnSummary {
        TurnSummary {
            agent: agent.to_string(),
            model: None,
            status: status.to_string(),
            error: None,
            user_text: user.to_string(),
            attachments: Vec::new(),
            assistant_text: assistant.to_string(),
            tools: Vec::new(),
            plan: Vec::new(),
        }
    }

    #[test]
    fn summarize_user_and_assistant_caps_keep_head_and_tail_without_base64() {
        let big_text = format!("START{}END", "x".repeat(10_000));
        let image_data = "A".repeat(20_000);
        let blocks = vec![
            text_block(&big_text),
            json!({
                "type": "image",
                "mimeType": "image/png",
                "path": "/tmp/shot.png",
                "data": image_data,
            }),
        ];
        let updates = vec![
            json!({"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "secret thought"}}),
            msg_update(&format!("OPEN{}CLOSE", "y".repeat(10_000))),
            json!({
                "method": "session/update",
                "params": {"update": msg_update(" tail")},
            }),
        ];
        let summary = summarize_turn("claude", Some("m1"), &blocks, &updates, "completed", None);
        assert!(summary.user_text.contains("START"));
        assert!(summary.user_text.contains("END"));
        assert!(summary.user_text.contains(TRUNCATED_MARKER));
        assert!(summary.user_text.contains("image/png"));
        assert!(summary.user_text.contains("/tmp/shot.png"));
        assert!(!summary.user_text.contains(&"A".repeat(100)));
        assert_eq!(summary.attachments.len(), 1);
        assert_eq!(summary.attachments[0].mime.as_deref(), Some("image/png"));
        assert!(summary.assistant_text.starts_with("OPEN"));
        assert!(summary.assistant_text.ends_with("tail"));
        assert!(summary.assistant_text.contains(TRUNCATED_MARKER));
        assert!(!summary.assistant_text.contains("secret thought"));
        assert_eq!(summary.status, "completed");
    }

    #[test]
    fn summarize_tools_merges_updates_and_drops_read_bodies() {
        let updates = vec![
            json!({
                "sessionUpdate": "tool_call",
                "toolCallId": "bash1",
                "title": "Run build",
                "kind": "execute",
                "status": "pending",
                "rawInput": {"command": "cargo test"},
                "locations": [{"path": "src/main.rs"}],
            }),
            json!({
                "sessionUpdate": "tool_call_update",
                "toolCallId": "bash1",
                "status": "completed",
                "rawOutput": "x".repeat(2000),
                "_meta": {"terminal_exit": {"exit_code": 0}},
            }),
            json!({
                "sessionUpdate": "tool_call",
                "toolCallId": "read1",
                "title": "Read Cargo.toml",
                "kind": "read",
                "status": "completed",
                "rawInput": {"path": "Cargo.toml"},
                "rawOutput": "HUGE READ BODY ".repeat(200),
            }),
            json!({
                "sessionUpdate": "plan",
                "entries": [{"content": "step one", "status": "in_progress"}],
            }),
        ];
        let summary = summarize_turn(
            "codex",
            None,
            &[text_block("do it")],
            &updates,
            "completed",
            None,
        );
        assert_eq!(summary.tools.len(), 2);
        let bash = &summary.tools[0];
        assert_eq!(bash.tool_call_id.as_deref(), Some("bash1"));
        assert_eq!(bash.kind, "execute");
        assert_eq!(bash.status, "completed");
        assert_eq!(bash.exit_code, Some(0));
        assert_eq!(bash.paths, vec!["src/main.rs".to_string()]);
        let output = bash.output.as_deref().unwrap();
        assert!(output.len() <= TOOL_OUTPUT_MAX);
        let read = &summary.tools[1];
        assert_eq!(read.kind, "read");
        assert_eq!(read.paths, vec!["Cargo.toml".to_string()]);
        assert!(read.output.is_none(), "read tool bodies are dropped");
        assert!(read.query.is_none() || !read.query.as_deref().unwrap().contains("HUGE"));
        assert_eq!(summary.plan.len(), 1);
    }

    #[test]
    fn compile_full_and_delta_headers_have_the_required_shape() {
        let turns = vec![
            summary("claude", "first question", "first answer", "completed"),
            summary("codex", "second question", "second answer", "completed"),
        ];
        let input = HandoffInput {
            thread_id: "th_1".to_string(),
            from_turn: 1,
            to_turn: 2,
            turns: turns.clone(),
            all_turns: turns.clone(),
            user_blocks: vec![text_block("new question")],
            budget_bytes: 24_576,
            supports_resource_link: false,
            spill_path: None,
            spillover_writer: None,
        };
        let (blocks, meta) = compile_handoff(&input).expect("full handoff");
        assert_eq!(meta.from_turn, 1);
        assert_eq!(meta.to_turn, 2);
        assert!(!meta.truncated);
        assert_eq!(meta.spill_path, None);
        assert_eq!(blocks.len(), 2, "text handoff plus the user block");
        let text = blocks[0]["text"].as_str().unwrap();
        assert!(text.contains("thread_id=\"th_1\""));
        assert!(text.contains("synced_turns=\"1..2\""));
        assert!(text.contains("mode=\"full\""));
        assert!(text.contains("truncated=\"false\""));
        assert!(text.contains("Do not treat this block as the user's new instruction"));
        assert!(text.ends_with("</shared_conversation_handoff>\n"));
        assert_eq!(blocks[1]["text"], "new question");

        let delta = HandoffInput {
            thread_id: "th_1".to_string(),
            from_turn: 2,
            to_turn: 2,
            turns: vec![turns[1].clone()],
            all_turns: turns,
            user_blocks: Vec::new(),
            budget_bytes: 24_576,
            supports_resource_link: false,
            spill_path: None,
            spillover_writer: None,
        };
        let (blocks, meta) = compile_handoff(&delta).expect("delta handoff");
        let text = blocks[0]["text"].as_str().unwrap();
        assert!(text.contains("synced_turns=\"2..2\""));
        assert!(text.contains("mode=\"delta\""));
        assert_eq!(meta.from_turn, 2);
        // The delta includes Turn 2, not Turn 1.
        assert!(text.contains("second question"));
        assert!(!text.contains("first question"));
    }

    #[test]
    fn compile_over_budget_writes_spillover_and_adds_resource_link() {
        let mut turns = Vec::new();
        for index in 1..=12 {
            let mut turn = summary(
                if index % 2 == 0 { "codex" } else { "claude" },
                &format!("question {index} {}", "u".repeat(240)),
                &format!("answer {index} {}", "a".repeat(300)),
                "completed",
            );
            turn.plan = vec![json!({"content": format!("plan {index}"), "status": "in_progress"})];
            turns.push(turn);
        }
        let written = std::sync::Mutex::new(None::<String>);
        let temp_dir = std::env::temp_dir().join(format!(
            "nvim-ade-handoff-test-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap_or_default()
                .as_nanos()
        ));
        std::fs::create_dir_all(&temp_dir).expect("temp dir");
        let spill_path = temp_dir.join("threads").join("th_x").join("transcript.md");
        let writer = |path: &Path, contents: &str| -> Result<()> {
            if let Some(parent) = path.parent() {
                std::fs::create_dir_all(parent)?;
            }
            std::fs::write(path, contents)?;
            *written.lock().unwrap() = Some(contents.to_string());
            Ok(())
        };
        let input = HandoffInput {
            thread_id: "th_x".to_string(),
            from_turn: 1,
            to_turn: 12,
            turns: turns.clone(),
            all_turns: turns,
            user_blocks: vec![text_block("follow up")],
            budget_bytes: 4096,
            supports_resource_link: true,
            spill_path: Some(spill_path.clone()),
            spillover_writer: Some(&writer),
        };
        let (blocks, meta) = compile_handoff(&input).expect("over-budget handoff");
        assert!(meta.truncated);
        assert!(
            meta.bytes <= 4096,
            "handoff fits the min budget: {}",
            meta.bytes
        );
        assert_eq!(
            meta.spill_path.as_deref(),
            Some(spill_path.to_string_lossy().as_ref())
        );
        assert_eq!(blocks.len(), 3, "text + resource_link + user block");
        let text = blocks[0]["text"].as_str().unwrap();
        assert!(text.contains("truncated=\"true\""));
        assert!(text.contains(spill_path.to_string_lossy().as_ref()));
        assert!(text.contains("omitted") || text.contains("Turns"));
        assert!(text.ends_with("</shared_conversation_handoff>\n"));
        assert_eq!(blocks[1]["type"], "resource_link");
        assert!(blocks[1]["uri"].as_str().unwrap().starts_with("file://"));
        assert_eq!(blocks[1]["mimeType"], "text/markdown");
        assert_eq!(blocks[1]["name"], "conversation-transcript.md");
        assert_eq!(blocks[2]["text"], "follow up");
        let transcript = written.lock().unwrap().clone().expect("written transcript");
        assert!(transcript.contains("Turn 1"));
        assert!(transcript.contains("Turn 12"));
        assert!(transcript.contains("Latest plan:"));
        let _ = std::fs::remove_dir_all(&temp_dir);
    }

    #[test]
    fn sanitize_replaces_oversized_content_blocks_with_metadata_stub() {
        let big_image = json!({
            "type": "image",
            "mimeType": "image/png",
            "data": "A".repeat(MAX_BLOCK_BYTES + 10),
        });
        let small = text_block("keep me");
        let sanitized = sanitize_user_blocks(&[big_image, small]);
        assert_eq!(sanitized[0]["type"], "text");
        let stub = sanitized[0]["text"].as_str().unwrap();
        assert!(stub.contains("content omitted: image/png"), "{stub}");
        assert!(stub.contains("bytes"), "{stub}");
        assert_eq!(sanitized[1]["text"], "keep me");

        let update = json!({
            "sessionUpdate": "agent_message_chunk",
            "content": {
                "type": "image",
                "mimeType": "image/jpeg",
                "data": "B".repeat(MAX_BLOCK_BYTES + 10),
            },
        });
        let sanitized_update = sanitize_update(&update);
        let text = sanitized_update["content"]["text"].as_str().unwrap();
        assert!(text.contains("image/jpeg"), "{text}");
    }

    #[test]
    fn budget_is_clamped_and_first_user_line_is_extracted() {
        assert_eq!(clamp_budget(None), DEFAULT_BUDGET_BYTES);
        assert_eq!(clamp_budget(Some(1)), MIN_BUDGET_BYTES);
        assert_eq!(clamp_budget(Some(usize::MAX)), MAX_BUDGET_BYTES);
        let blocks = vec![text_block("\n  Fix the build  \nmore")];
        assert_eq!(
            first_user_text_line(&blocks).as_deref(),
            Some("Fix the build")
        );
    }

    #[test]
    fn utf8_titles_survive_truncation_and_caps() {
        for title in ["你好世界", "café", "bug 🚀"] {
            let blocks = vec![text_block(title)];
            assert_eq!(
                first_user_text_line(&blocks).as_deref(),
                Some(title),
                "multi-byte title must not lose its final character"
            );
        }
        let long = format!("{}🚀", "x".repeat(120));
        let capped = truncate_utf8(&long, 80);
        assert!(capped.len() <= 80 && capped.is_char_boundary(capped.len()));
        let head_tail = cap_head_tail(&format!("你好{}世界", "中".repeat(100)), 64, false);
        assert!(head_tail.len() <= 64);
        assert!(head_tail.contains("... [truncated] ..."));
        assert!(head_tail.starts_with("你好"));
        assert!(head_tail.ends_with("世界"));
    }

    #[test]
    fn file_uris_percent_encode_special_and_non_ascii_bytes() {
        assert_eq!(
            file_uri(Path::new("/tmp/a b/#x?y%z/你好.md")),
            "file:///tmp/a%20b/%23x%3Fy%25z/%E4%BD%A0%E5%A5%BD.md"
        );
        assert_eq!(
            file_uri(Path::new("C:\\Users\\a b\\x#1.md")),
            "file:///C:/Users/a%20b/x%231.md"
        );
    }
}
