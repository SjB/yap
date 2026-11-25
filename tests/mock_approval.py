import json

from mocklib import serve


def respond(reply, body):
    has_result = any(m.get('role') == 'tool' for m in body['messages'])
    if has_result:
        chunks = [
            {'choices': [{'delta': {'content': 'Denied as requested.'}}]},
            {'choices': [{'delta': {}, 'finish_reason': 'stop'}]},
            {'choices': [], 'usage': {'prompt_tokens': 40, 'completion_tokens': 8}},
        ]
    else:
        chunks = [
            {'choices': [{'delta': {'tool_calls': [{'index': 0, 'id': 'call_approval', 'type': 'function', 'function': {'name': 'bash', 'arguments': json.dumps({'command': 'git push --force origin main'})}}]}}]},
            {'choices': [{'delta': {}, 'finish_reason': 'tool_calls'}]},
            {'choices': [], 'usage': {'prompt_tokens': 40, 'completion_tokens': 8}},
        ]
    reply.stream(chunks)


serve(18162, respond, threaded=False)
