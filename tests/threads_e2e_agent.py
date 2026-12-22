#!/usr/bin/env python3
"""Scriptable ACP agent for the live Rust+Lua shared-thread E2E test.

Based on `service/tests/fixtures/threads_agent.py`, extended with model and
mode controls so the same fixture also satisfies `models.refresh` probes.

Environment knobs:
  THREADS_AGENT_LOG       append one JSON event per line
  THREADS_AGENT_NAME      agent label used in logs and replies (default "agent")
  THREADS_AGENT_SESSION   session id prefix (default "session-1")
"""

import json
import os
import signal
import sys

LOG = os.environ.get("THREADS_AGENT_LOG")
NAME = os.environ.get("THREADS_AGENT_NAME", "agent")
SESSION_PREFIX = os.environ.get("THREADS_AGENT_SESSION", NAME + "-session")
PROMPT_INDEX = [0]
SESSION_INDEX = [0]
CURRENT = {"model": "m1", "thinking": "low", "mode": "build"}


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


def config_options():
    return [
        {
            "id": "model",
            "name": "Model",
            "category": "model",
            "type": "select",
            "currentValue": CURRENT["model"],
            "options": [
                {"value": "m1", "name": "Model One"},
                {"value": "m2", "name": "Model Two"},
            ],
        },
        {
            "id": "thinking",
            "name": "Thinking",
            "category": "thought_level",
            "type": "select",
            "currentValue": CURRENT["thinking"],
            "options": [
                {"value": "low", "name": "Low"},
                {"value": "high", "name": "High"},
            ],
        },
    ]


def modes():
    return {
        "currentModeId": CURRENT["mode"],
        "availableModes": [
            {"id": "build", "name": "Build"},
            {"id": "plan", "name": "Plan"},
        ],
    }


def session_controls():
    return {"configOptions": config_options(), "modes": modes()}


def prompt_blocks(params):
    blocks = params.get("prompt")
    return blocks if isinstance(blocks, list) else []


def last_text(blocks):
    text = ""
    for block in blocks:
        if isinstance(block, dict) and block.get("type") == "text":
            text = block.get("text", "")
    return text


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
                    "sessionCapabilities": {
                        "resume": {},
                        "delete": {},
                        "close": {},
                    },
                },
            },
        )
        return

    if method == "session/new":
        SESSION_INDEX[0] += 1
        session_id = "%s-%d" % (SESSION_PREFIX, SESSION_INDEX[0])
        CURRENT["model"] = "m1"
        CURRENT["thinking"] = "low"
        CURRENT["mode"] = "build"
        log({"event": "session/new", "params": message.get("params"), "sessionId": session_id})
        body = {"sessionId": session_id}
        body.update(session_controls())
        result(ident, body)
        return

    if method == "session/load":
        log({"event": "session/load", "params": message.get("params")})
        session = message.get("params", {}).get("sessionId", SESSION_PREFIX + "-1")
        body = {"sessionId": session}
        body.update(session_controls())
        result(ident, body)
        return

    if method == "session/resume":
        log({"event": "session/resume", "params": message.get("params")})
        session = message.get("params", {}).get("sessionId", SESSION_PREFIX + "-1")
        body = {"sessionId": session}
        body.update(session_controls())
        result(ident, body)
        return

    if method in ("session/close", "session/delete"):
        log({"event": method, "params": message.get("params")})
        result(ident, {})
        return

    if method == "session/set_config_option":
        params = message.get("params", {})
        config_id = params.get("configId")
        value = params.get("value")
        if config_id == "model" and value is not None:
            CURRENT["model"] = str(value)
        elif config_id == "thinking" and value is not None:
            CURRENT["thinking"] = str(value)
        elif config_id == "mode" and value is not None:
            CURRENT["mode"] = str(value)
        log({"event": method, "params": params})
        result(ident, session_controls())
        return

    if method == "session/set_mode":
        params = message.get("params", {})
        if params.get("modeId") is not None:
            CURRENT["mode"] = str(params.get("modeId"))
        log({"event": method, "params": params})
        result(ident, session_controls())
        return

    if method == "session/prompt":
        PROMPT_INDEX[0] += 1
        index = PROMPT_INDEX[0]
        params = message.get("params", {})
        session_id = params.get("sessionId", SESSION_PREFIX + "-1")
        blocks = prompt_blocks(params)
        text = last_text(blocks)
        log(
            {
                "event": "prompt",
                "index": index,
                "sessionId": session_id,
                "params": params,
                "blocks": blocks,
                "text": text,
            }
        )
        # Echo the clean user prompt like a real ACP agent does. The front end
        # must suppress this live echo on handoff turns.
        update(
            session_id,
            {
                "sessionUpdate": "user_message_chunk",
                "messageId": "echo-%d" % index,
                "content": {"type": "text", "text": text},
            },
        )
        reply = "%s reply %d" % (NAME, index)
        update(
            session_id,
            {
                "sessionUpdate": "agent_message_chunk",
                "messageId": "agent-%d" % index,
                "content": {"type": "text", "text": reply},
            },
        )
        result(ident, {"stopReason": "end_turn"})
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
