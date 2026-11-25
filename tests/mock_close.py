import json

from mocklib import serve


def respond(reply, body):
    if not any(m.get("role") == "tool" for m in body["messages"]):
        # turn 1: request the close_session tool call
        chunks = [
            {"choices": [{"delta": {"tool_calls": [{"index": 0, "id": "c1", "type": "function", "function": {"name": "close_session", "arguments": "{}"}}]}}]},
            {"choices": [{"delta": {}, "finish_reason": "tool_calls"}]},
        ]
    else:
        tool = [m for m in body["messages"] if m.get("role") == "tool"]
        assert tool[-1]["tool_call_id"] == "c1"
        assert "close requested" in tool[-1]["content"]
        chunks = [{"choices": [{"delta": {"content": "Done. Closing."}}]}]
    chunks.append({"choices": [], "usage": {"prompt_tokens": 10, "completion_tokens": 5}})
    reply.stream(chunks)


serve(18142, respond, threaded=False)
