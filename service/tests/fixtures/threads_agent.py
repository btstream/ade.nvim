#!/usr/bin/env python3
"""A scriptable ACP agent for shared-thread integration tests (PROTOCOL.md 22).

Environment knobs:

  THREADS_AGENT_LOG         append one JSON event per line
  THREADS_AGENT_NAME        agent label included in log lines (default "agent")
  THREADS_AGENT_SESSION     sessionId returned by session/new (default "session-1")
  THREADS_AGENT_SEQUENCE    JSON array of per-prompt behaviors:
    [{
      "delay_ms": 0,
      "post_delay_ms": 0,        # sleep after updates, before the response
      "echo": true,              # send a user_message_chunk echo first
      "echo_prefix": "ECHOED:",
      "updates": [ ... ],        # raw session/update `update` objects
      "reply": "text",           # one agent_message_chunk (default automatic)
      "reply_chunks": ["a","b"],
      "stopReason": "end_turn",  # "cancelled" etc.
      "error": "code:message",   # JSON-RPC error response instead of result
      "exit": true               # exit process after updates (no response)
    }]
"""

import json
import os
import signal
import sys
import time

LOG = os.environ.get("THREADS_AGENT_LOG")
NAME = os.environ.get("THREADS_AGENT_NAME", "agent")
SESSION_ID = os.environ.get("THREADS_AGENT_SESSION", "session-1")
SEQUENCE = json.loads(os.environ.get("THREADS_AGENT_SEQUENCE", "[]"))
PROMPT_INDEX = [0]


def log(event):
    if not LOG:
        return
    event = dict(event)
    event["agent_name"] = NAME
    event["pid"] = os.getpid()
    with open(LOG, "a", encoding="utf-8") as handle:
        handle.write(json.dumps(event) + "\n")


def on_term(signum, frame):
    log({"event": "terminated"})
    raise SystemExit(0)


signal.signal(signal.SIGTERM, on_term)


def send(message):
    print(json.dumps(message), flush=True)


def result(ident, value):
    send({"jsonrpc": "2.0", "id": ident, "result": value})


def error(ident, code, message):
    send({"jsonrpc": "2.0", "id": ident, "error": {"code": code, "message": message}})


def update(session_id, value):
    send(
        {
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {"sessionId": session_id, "update": value},
        }
    )


def prompt_blocks(params):
    blocks = params.get("prompt")
    return blocks if isinstance(blocks, list) else []


def last_text(blocks):
    text = ""
    for block in blocks:
        if isinstance(block, dict) and block.get("type") == "text":
            text = block.get("text", "")
    return text


def prompt_behavior(index):
    if not SEQUENCE:
        return {}
    if index - 1 < len(SEQUENCE):
        return SEQUENCE[index - 1]
    return SEQUENCE[-1]


def handle(message):
    method = message.get("method")
    ident = message.get("id")
    if method is None:
        return

    if method == "initialize":
        log({"event": "initialize", "params": message.get("params")})
        result(
            ident,
            {
                "protocolVersion": 1,
                "agentCapabilities": {
                    "loadSession": True,
                    "sessionCapabilities": {"delete": {}, "close": {}},
                },
            },
        )
        return

    if method == "session/new":
        log({"event": "session/new", "params": message.get("params")})
        result(ident, {"sessionId": SESSION_ID})
        return

    if method == "session/load":
        log({"event": "session/load", "params": message.get("params")})
        session = message.get("params", {}).get("sessionId", SESSION_ID)
        result(ident, {"sessionId": session})
        return

    if method == "session/resume":
        log({"event": "session/resume", "params": message.get("params")})
        session = message.get("params", {}).get("sessionId", SESSION_ID)
        result(ident, {"sessionId": session})
        return

    if method in ("session/close", "session/delete"):
        log({"event": method, "params": message.get("params")})
        result(ident, {})
        return

    if method == "session/set_config_option":
        log({"event": method, "params": message.get("params")})
        result(ident, {"configOptions": []})
        return

    if method == "session/prompt":
        PROMPT_INDEX[0] += 1
        index = PROMPT_INDEX[0]
        params = message.get("params", {})
        session_id = params.get("sessionId", SESSION_ID)
        blocks = prompt_blocks(params)
        log(
            {
                "event": "prompt",
                "index": index,
                "sessionId": session_id,
                "params": params,
                "blocks": blocks,
                "text": last_text(blocks),
            }
        )
        behavior = prompt_behavior(index)
        delay_ms = behavior.get("delay_ms", 0)
        if delay_ms:
            time.sleep(float(delay_ms) / 1000.0)
        if behavior.get("echo", True):
            prefix = behavior.get("echo_prefix", "ECHOED:")
            update(
                session_id,
                {
                    "sessionUpdate": "user_message_chunk",
                    "messageId": "echo-%d" % index,
                    "content": {"type": "text", "text": prefix + last_text(blocks)},
                },
            )
        for item in behavior.get("updates", []):
            update(session_id, item)
        post_delay_ms = behavior.get("post_delay_ms", 0)
        if post_delay_ms:
            time.sleep(float(post_delay_ms) / 1000.0)
        if behavior.get("exit"):
            sys.exit(0)
        if behavior.get("error"):
            code, text = behavior["error"].split(":", 1)
            error(ident, int(code), text)
            return
        if "reply_chunks" in behavior:
            for chunk in behavior["reply_chunks"]:
                update(
                    session_id,
                    {
                        "sessionUpdate": "agent_message_chunk",
                        "messageId": "agent-%d" % index,
                        "content": {"type": "text", "text": chunk},
                    },
                )
        elif behavior.get("reply", True) is not False:
            reply = behavior.get(
                "reply",
                "agent %s reply %d" % (NAME, index),
            )
            if reply:
                update(
                    session_id,
                    {
                        "sessionUpdate": "agent_message_chunk",
                        "messageId": "agent-%d" % index,
                        "content": {"type": "text", "text": reply},
                    },
                )
        stop_reason = behavior.get("stopReason", "end_turn")
        result(ident, {"stopReason": stop_reason})
        return

    if method == "session/cancel":
        log({"event": "session/cancel", "params": message.get("params")})
        return

    if ident is not None:
        error(ident, -32601, "method not found")


def main():
    try:
        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            try:
                message = json.loads(line)
            except json.JSONDecodeError:
                continue
            handle(message)
    finally:
        log({"event": "exit"})


if __name__ == "__main__":
    main()
