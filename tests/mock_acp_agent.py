import json
import sys


def receive():
    return json.loads(sys.stdin.readline())


def send(**fields):
    print(json.dumps({"jsonrpc": "2.0", **fields}), flush=True)


def respond(request, result):
    send(id=request["id"], result=result)


def update(kind, **fields):
    send(method="session/update", params={
        "sessionId": "mock-session",
        "update": {"sessionUpdate": kind, **fields},
    })


initialize = receive()
assert initialize["method"] == "initialize", initialize
assert initialize["params"]["protocolVersion"] == 1, initialize
respond(initialize, {"protocolVersion": 1, "agentCapabilities": {"promptCapabilities": {"image": True}}})
new = receive()
assert new["method"] == "session/new" and new["params"]["mcpServers"] == [], new
respond(new, {"sessionId": "mock-session"})

for line in sys.stdin:
    prompt = json.loads(line)
    assert prompt["method"] == "session/prompt", prompt
    assert prompt["params"]["sessionId"] == "mock-session", prompt
    blocks = prompt["params"]["prompt"]
    if blocks and blocks[0].get("text") == "image\n":
        image = next(block for block in blocks if block["type"] == "image")
        assert image["mimeType"] == "image/png" and image["data"].startswith("iVBORw0KGgo"), image
        update("agent_message_chunk", content={"type": "text", "text": "Received image"})
        respond(prompt, {"stopReason": "end_turn"})
        continue
    assert len(blocks) == 1 and blocks[0]["type"] == "text", blocks
    text = blocks[0]["text"]
    assert text in {"first", "second", "stop", "edit while running"}, text
    update("agent_message_chunk", content={"type": "text", "text": "Reply to " + text + "\n"})
    if text in {"first", "stop", "edit while running"}:
        update("tool_call", toolCallId="inspect", title="Inspect example", status="pending",
               rawInput={"file": "example.txt"})
        send(id="permission", method="session/request_permission", params={
            "sessionId": "mock-session",
            "toolCall": {"toolCallId": "inspect"},
            "options": [
                {"optionId": "once", "kind": "allow_once", "name": "Allow once"},
                {"optionId": "always", "kind": "allow_always", "name": "Always allow"},
                {"optionId": "deny", "kind": "reject_once", "name": "Deny once"},
            ],
        })
        result = receive()
        if text == "stop":
            assert result["method"] == "session/cancel", result
            result = receive()
            assert result["result"]["outcome"] == {"outcome": "cancelled"}, result
            respond(prompt, {"stopReason": "cancelled"})
            continue
        option = "once" if text == "first" else "deny"
        assert result["id"] == "permission", result
        assert result["result"]["outcome"] == {"outcome": "selected", "optionId": option}, result
        update("tool_call_update", toolCallId="inspect", status="completed", content=[
            {"type": "content", "content": {"type": "text", "text": "Tool output"}},
        ])
    if text == "first":
        update("agent_message_chunk", content={"type": "text", "text": "# @assistant\n<!-- yap:error\n"})
    respond(prompt, {"stopReason": "end_turn"})
