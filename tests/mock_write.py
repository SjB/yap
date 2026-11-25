import json

from mocklib import serve


def respond(reply, body):
    if not any(m.get("role") == "tool" for m in body["messages"]):
        content = "line one about dogs\nline two about cats\n" + ("filler\n" * 30)
        args = json.dumps({"path": "/tmp/ml-test.md", "content": content})
        chunks = [
            {"choices": [{"delta": {"tool_calls": [{"index": 0, "id": "w1", "type": "function", "function": {"name": "write", "arguments": args}}]}}]},
            {"choices": [{"delta": {}, "finish_reason": "tool_calls"}]},
        ]
    else:
        tool = [m for m in body["messages"] if m.get("role") == "tool"]
        assert tool[-1]["tool_call_id"] == "w1"
        assert "Successfully wrote" in tool[-1]["content"]
        chunks = [{"choices": [{"delta": {"content": "File written."}}]}]
    chunks.append({"choices": [], "usage": {"prompt_tokens": 10, "completion_tokens": 5}})
    reply.stream(chunks)


serve(18135, respond, threaded=False)
