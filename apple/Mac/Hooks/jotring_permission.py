"""Claude Code PermissionRequest hook. No output delegates to the normal prompt."""
import json
from pathlib import Path
import socket
import sys

ENDPOINT = Path.home() / "Library/Application Support/Jotring/AgentHook/endpoint.json"


def decision(event, endpoint=ENDPOINT):
    if event.get("hook_event_name") != "PermissionRequest":
        return None
    tool, inputs, cwd = (event.get(k) for k in ("tool_name", "tool_input", "cwd"))
    if not isinstance(tool, str) or not isinstance(inputs, dict) or not isinstance(cwd, str):
        return None
    config = json.loads(endpoint.read_text())
    message = json.dumps({
        "token": config["token"],
        "tool": tool,
        "cwd": cwd,
        "input": json.dumps(inputs, indent=2, ensure_ascii=True),
    }).encode() + b"\n"
    if len(message) > 65536:
        return None
    with socket.create_connection(("127.0.0.1", config["port"]), timeout=1) as client:
        client.settimeout(42)
        client.sendall(message)
        with client.makefile("rb") as response:
            answer = response.readline(16)
    if answer in (b"allow\n", b"deny\n"):
        return {"hookSpecificOutput": {"hookEventName": "PermissionRequest",
                                       "decision": {"behavior": answer.strip().decode()}}}
    return None


if __name__ == "__main__":
    try:
        raw = sys.stdin.buffer.read(65537)
        if len(raw) <= 65536:
            result = decision(json.loads(raw))
            if result is not None:
                print(json.dumps(result))
    except (OSError, ValueError, KeyError, AttributeError, TypeError, OverflowError):
        pass
