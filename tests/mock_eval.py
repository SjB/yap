import json

from mocklib import serve

# One-shot eval mock: returns a fixed body and logs the provider request so
# the test can assert tools were not offered.
LOG = "/tmp/yap-eval.log"


def respond(reply, body):
    with open(LOG, "a") as f:
        f.write(json.dumps(body) + "\n")
    reply.stream([{"choices": [{"delta": {"content": "summarized output"}}]}])


serve(18180, respond, threaded=False)
