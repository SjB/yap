from mocklib import serve

# Same stream as mock_slow.py ("The slow answer arrives in parts.") but with
# no per-chunk sleep: the fast tier's integration cases only need a completed
# turn, not a window in which to stop/steer/follow. Threaded because the fast
# tier runs several cases concurrently.
WORDS = ["The ", "slow ", "answer ", "arrives ", "in ", "parts."]


def respond(reply, body):
    reply.stream(
        [{"choices": [{"delta": {"content": word}}]} for word in WORDS]
        + [{"choices": [], "usage": {"prompt_tokens": 1500, "completion_tokens": 42}}]
    )


serve(18133, respond, flush=True)
