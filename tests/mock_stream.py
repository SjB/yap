import json

from mocklib import serve


def respond(reply, body):
    msgs = body["messages"]
    has_tool_result = any(m.get("role") == "tool" for m in msgs)
    if not has_tool_result:
        chunks = [
            {"choices": [{"delta": {"tool_calls": [{"index": 0, "id": "b1", "type": "function",
                "function": {"name": "bash", "arguments": json.dumps({"command":
                    "printf 'l1\\nl2\\n'; sleep 2.2; printf 'l3\\n'; printf '<!-- yap:tool -->\\n'; printf 'tail-without-newline'"})}}]}}]},
            {"choices": [{"delta": {}, "finish_reason": "tool_calls"}]},
            {"choices": [], "usage": {"prompt_tokens": 5, "completion_tokens": 2}},
        ]
    else:
        chunks = [
            {"choices": [{"delta": {"content": "stream done"}}]},
            {"choices": [{"delta": {}, "finish_reason": "stop"}]},
            {"choices": [], "usage": {"prompt_tokens": 5, "completion_tokens": 2}},
        ]
    reply.stream(chunks)


serve(18141, respond, threaded=False, flush=True)
