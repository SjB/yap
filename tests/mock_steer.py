import json

from mocklib import serve

# Steering mock: turn 1 calls a slow bash tool (so the frontend can steer
# mid-turn); turn 2 (after the tool result) confirms the steering text reached
# the model and answers.
def respond(reply, body):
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
    elif "edited instruction" in json.dumps(msgs):
        chunks = [
            {"choices": [{"delta": {"content": "edited answer"}}]},
            {"choices": [{"delta": {}, "finish_reason": "stop"}]},
            {"choices": [], "usage": {"prompt_tokens": 10, "completion_tokens": 3}},
        ]
    elif "also check the tests" in json.dumps(msgs):
        chunks = [
            {"choices": [{"delta": {"content": "final answer"}}]},
            {"choices": [{"delta": {}, "finish_reason": "stop"}]},
            {"choices": [], "usage": {"prompt_tokens": 10, "completion_tokens": 3}},
        ]
    else:
        chunks = [
            {"choices": [{"delta": {"content": "STEER MISSING"}}]},
            {"choices": [{"delta": {}, "finish_reason": "stop"}]},
            {"choices": [], "usage": {"prompt_tokens": 10, "completion_tokens": 3}},
        ]
    reply.stream(chunks)


serve(18160, respond, threaded=False, flush=True)
