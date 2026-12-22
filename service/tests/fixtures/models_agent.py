#!/usr/bin/env python3
"""A scriptable ACP agent for the model-catalog tests (PROTOCOL.md 23).

Environment knobs:

  MODELS_AGENT_LOG              append one JSON event per line
  MODELS_AGENT_NO_DELETE        omit sessionCapabilities.delete
  MODELS_AGENT_NO_CLOSE         omit sessionCapabilities.close
  MODELS_AGENT_NO_CONTROLS      answer session/new without controls
  MODELS_AGENT_NEW_ERROR        "code:message" error for every session/new
  MODELS_AGENT_NEW_DELAY        seconds to sleep before answering session/new
  MODELS_AGENT_EXIT_ON_NEW      exit the process when session/new arrives
  MODELS_AGENT_UPDATE_CONFIG    after session/new, send a config_option_update
  MODELS_AGENT_NO_MODES         omit `modes` from session/new
  MODELS_AGENT_PROBE_VARIANT    later sessions report different controls (m2/code)
"""

import json
import os
import signal
import sys
import time

LOG = os.environ.get("MODELS_AGENT_LOG")
NO_DELETE = os.environ.get("MODELS_AGENT_NO_DELETE")
NO_CLOSE = os.environ.get("MODELS_AGENT_NO_CLOSE")
NO_CONTROLS = os.environ.get("MODELS_AGENT_NO_CONTROLS")
NEW_ERROR = os.environ.get("MODELS_AGENT_NEW_ERROR")
NEW_DELAY = float(os.environ.get("MODELS_AGENT_NEW_DELAY", "0"))
EXIT_ON_NEW = os.environ.get("MODELS_AGENT_EXIT_ON_NEW")
UPDATE_CONFIG = os.environ.get("MODELS_AGENT_UPDATE_CONFIG")
NO_MODES = os.environ.get("MODELS_AGENT_NO_MODES")
PROBE_VARIANT = os.environ.get("MODELS_AGENT_PROBE_VARIANT")
SESSION_COUNTER = [0]


def log(event):
    if not LOG:
        return
    event = dict(event)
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


def config_options(current="m1", thinking="low"):
    return [
        {
            "id": "model",
            "name": "Model",
            "category": "model",
            "type": "select",
            "currentValue": current,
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
            "currentValue": thinking,
            "options": [
                {"value": "low", "name": "Low"},
                {"value": "high", "name": "High"},
            ],
        },
    ]


def modes(current="ask"):
    return {
        "currentModeId": current,
        "availableModes": [
            {"id": "ask", "name": "Ask"},
            {"id": "code", "name": "Code"},
        ],
    }


def session_result(ident, session_id, index=1):
    if NO_CONTROLS:
        return {"sessionId": session_id}
    if PROBE_VARIANT and index > 1:
        body = {"sessionId": session_id, "configOptions": config_options("m2", "high")}
        if not NO_MODES:
            body["modes"] = modes("code")
        return body
    body = {"sessionId": session_id, "configOptions": config_options()}
    if not NO_MODES:
        body["modes"] = modes()
    return body


def handle(message):
    method = message.get("method")
    ident = message.get("id")
    if method is None:
        return

    if method == "initialize":
        log({"event": "initialize", "params": message.get("params")})
        capabilities = {"loadSession": True}
        capabilities["sessionCapabilities"] = {
            "delete": None if NO_DELETE else {},
            "close": None if NO_CLOSE else {},
        }
        result(
            ident,
            {"protocolVersion": 1, "agentCapabilities": capabilities},
        )
        return

    if method == "session/new":
        log({"event": "session/new", "params": message.get("params")})
        if EXIT_ON_NEW:
            sys.exit(0)
        if NEW_DELAY:
            time.sleep(NEW_DELAY)
        if NEW_ERROR:
            code, text = NEW_ERROR.split(":", 1)
            error(ident, int(code), text)
            return
        SESSION_COUNTER[0] += 1
        session_id = "model-session-%d" % SESSION_COUNTER[0]
        result(ident, session_result(ident, session_id, SESSION_COUNTER[0]))
        if UPDATE_CONFIG:
            send(
                {
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {
                        "sessionId": session_id,
                        "update": {
                            "sessionUpdate": "config_option_update",
                            "configOptions": config_options("m2", "high"),
                        },
                    },
                }
            )
        return

    if method == "session/load":
        log({"event": "session/load", "params": message.get("params")})
        session_id = message.get("params", {}).get("sessionId", "loaded-session")
        result(ident, session_result(ident, session_id))
        return

    if method == "session/set_config_option":
        log({"event": "session/set_config_option", "params": message.get("params")})
        params = message.get("params", {})
        config_id = params.get("configId")
        value = params.get("value")
        if config_id == "model":
            options = [
                {
                    "id": "model",
                    "name": "Model",
                    "category": "model",
                    "type": "select",
                    "currentValue": value,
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
                    "currentValue": "high",
                    "options": [
                        {"value": "high", "name": "High"},
                    ],
                },
            ]
        else:
            options = config_options("m1", str(value))
        result(ident, {"configOptions": options})
        return

    if method in ("session/close", "session/delete"):
        log({"event": method, "params": message.get("params")})
        result(ident, {})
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
