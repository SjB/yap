from mocklib import serve

# Fork-while-running mock: streams newline-terminated lines slowly so the
# harness flushes each line into the buffer while the turn is still in
# flight (the ProseEscaper holds a partial line until its newline). The
# fork test waits for the first line, then forks before the stream ends.
LINES = [
    "The slow answer\n",
    "arrives in parts.\n",
    "It keeps streaming\n",
    "for a while so a\n",
    "fork can catch it\n",
    "mid-turn reliably.\n",
]


def respond(reply, body):
    reply.stream(
        [{"choices": [{"delta": {"content": line}}]} for line in LINES]
        + [{"choices": [], "usage": {"prompt_tokens": 1500, "completion_tokens": 42}}],
        pause=0.4,
    )


serve(18164, respond, flush=True)
