import json
import time

from mocklib import DONE, frame, serve


def respond(reply, body):
    reply.begin()
    time.sleep(1.5)  # Give Ctrl-C time to arrive before any assistant output.
    try:
        chunk = {"choices": [{"delta": {"content": "late answer"}, "finish_reason": "stop"}]}
        reply.wfile.write(frame(chunk) + DONE)
    except BrokenPipeError:
        pass


serve(18165, respond)
