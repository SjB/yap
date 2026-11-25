import json

from mocklib import serve

# Model-switch mock: turn 1 calls a slow bash tool (so the frontend can
# switch models mid-turn); turn 2 (after the tool result) answers with the
# model it was actually asked under, so the test can prove the switch landed.
def respond(reply, body):
    model = body.get("model", "")
    msgs = body["messages"]
    has_tool_result = any(m.get("role") == "tool" for m in msgs)
    if not has_tool_result:
        chunks = [
            {"choices": [{"delta": {"tool_calls": [{"index": 0, "id": "s1", "type": "function",
                "function": {"name": "bash", "arguments": json.dumps({"command":
                    "sleep 1.5; echo tool-done"})}}]}}]},
            {"choices": [{"delta": {}, "finish_reason": "tool_calls"}]},
            {"choices": [], "usage": {"prompt_tokens": 10, "completion_tokens": 3}},
        ]
    else:
        chunks = [
            {"choices": [{"delta": {"content": "answer from " + model}}]},
            {"choices": [{"delta": {}, "finish_reason": "stop"}]},
            {"choices": [], "usage": {"prompt_tokens": 10, "completion_tokens": 3}},
        ]
    reply.stream(chunks)


serve(18170, respond, threaded=False, flush=True)
