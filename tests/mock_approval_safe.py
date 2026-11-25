import json

from mocklib import serve


def respond(reply, body):
    has_result = any(m.get('role') == 'tool' for m in body['messages'])
    if has_result:
        chunks = [
            {'choices': [{'delta': {'content': 'Approved and ran.'}}]},
            {'choices': [{'delta': {}, 'finish_reason': 'stop'}]},
            {'choices': [], 'usage': {'prompt_tokens': 40, 'completion_tokens': 8}},
        ]
    else:
        chunks = [
            # The guard sees the git push, but this branch never executes.
            {'choices': [{'delta': {'tool_calls': [{'index': 0, 'id': 'call_approval_safe', 'type': 'function', 'function': {'name': 'bash', 'arguments': json.dumps({'command': 'if false; then git -C /dev/null push; fi; echo approved'})}}]}}]},
            {'choices': [{'delta': {}, 'finish_reason': 'tool_calls'}]},
            {'choices': [], 'usage': {'prompt_tokens': 40, 'completion_tokens': 8}},
        ]
    reply.stream(chunks)


serve(18163, respond, threaded=False)
