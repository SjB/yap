import json

from mocklib import serve


def respond(reply, body):
    messages = body["messages"]
    prompt = json.dumps(messages)
    if any(m.get("role") == "tool" for m in messages):
        chunks = [{"choices": [{"delta": {"content": "unexpected next model step"}, "finish_reason": "stop"}]}]
    elif "restart" in prompt:
        chunks = [{"choices": [{"delta": {"content": "restarted"}, "finish_reason": "stop"}]}]
    else:
        command = "for i in $(seq 1 10); do echo $i; sleep 1; done; echo too-late" if "hard" in prompt else "for i in $(seq 1 3); do echo $i; sleep 1; done; echo finished"
        chunks = [
            {"choices": [{"delta": {"tool_calls": [{"index": 0, "id": "c1", "type": "function",
                "function": {"name": "bash", "arguments": json.dumps({"command": command})}}]}}]},
            {"choices": [{"delta": {}, "finish_reason": "tool_calls"}]},
        ]
    reply.stream(chunks)


serve(18166, respond, flush=True)
