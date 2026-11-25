from mocklib import serve

WORDS = ["The ", "slow ", "answer ", "arrives ", "in ", "parts."]


def respond(reply, body):
    reply.stream(
        [{"choices": [{"delta": {"content": word}}]} for word in WORDS]
        + [{"choices": [], "usage": {"prompt_tokens": 1500, "completion_tokens": 42}}],
        pause=0.4,
    )


# Threading: many tests share this mock in the parallel batch; a
# single-threaded HTTPServer serializes the 2.4s streams and starves
# multi-turn tests past their waits.
serve(18132, respond, flush=True)
