from mocklib import serve

# Streams a reply slowly that mixes plain prose with a thinking block, so a
# window watching the end has to keep scrolling to keep up. One chunk (6)
# ends mid-line (no "\n") and the thinking block opens a comment on its own
# line: both move the stream tail without landing on the cursor, which is
# where a non-following window used to lose the end.
def respond(reply, body):
    lines = [("text", "streamed line %d\n" % i) for i in range(1, 6)]
    lines += [
        ("text", "mid-line chunk without a newline"),
        ("thinking", "thinking about the answer\n"),
    ]
    lines += [("text", "streamed line %d\n" % i) for i in range(7, 11)]
    chunks = [
        {"choices": [{"delta": {"reasoning_content" if kind == "thinking" else "content": text}}]}
        for kind, text in lines
    ]
    chunks.append({"choices": [], "usage": {"prompt_tokens": 10, "completion_tokens": 30}})
    reply.stream(chunks, pause=0.1)


serve(18152, respond, threaded=False, flush=True)
