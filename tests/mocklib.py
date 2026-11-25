"""The skeleton the mock provider servers in this directory share.

Each `tests/mock_*.py` is a tiny OpenAI-ish provider: it answers the agent's
POST with a stream of SSE frames (`data: <json>\\n\\n`, then `data: [DONE]`), or
-- for `yap models` -- with a JSON body. Only the port, the response and the
pacing differ between them, so that scaffolding lives here once and each mock
keeps just what makes it different::

    import json
    from mocklib import serve

    def respond(reply, body):
        if any(m.get("role") == "tool" for m in body["messages"]):
            reply.stream([{"choices": [{"delta": {"content": "done"}}]}])
        else:
            reply.stream([{"choices": [{"delta": {"tool_calls": [...]}}]}])

    serve(18142, respond, threaded=False)

`reply` is the `Exchange`: the request's `path` and `headers`, the raw `wfile`,
`begin()` for a hand-written response, and `stream()` for the SSE case. A mock
that streams on a timer passes `pause=` instead of sleeping itself; one that
serves something other than a POST (`mock_models`) names its method.

Frame writes are unbuffered -- CPython's `BaseHTTPRequestHandler` hands the
handler a `_SocketWriter` -- so `flush=True` changes nothing on the wire; the
streaming mocks keep it because they have always flushed per frame.
"""

import json
import time
from http.server import BaseHTTPRequestHandler, HTTPServer, ThreadingHTTPServer

DONE = b"data: [DONE]\n\n"


def frame(payload):
    """One SSE frame: the JSON payload behind a `data: ` line."""
    return b"data: " + json.dumps(payload).encode() + b"\n\n"


class Exchange:
    """The response side of one request, as a mock's responder sees it."""

    def __init__(self, handler, flush):
        self.wfile = handler.wfile
        self.path = handler.path
        self.headers = handler.headers
        self._handler = handler
        self._flush = flush

    def begin(self, status=200, content_type="text/event-stream", length=None):
        """Send the status line and headers; the caller writes the body."""
        self._handler.send_response(status)
        self._handler.send_header("Content-Type", content_type)
        if length is not None:
            self._handler.send_header("Content-Length", str(length))
        self._handler.end_headers()

    def stream(self, chunks, pause=0.0):
        """Open an event stream, write `chunks`, then the `[DONE]` frame.

        `pause` delays the stream between frames (after one frame, before the
        next), so the last frame is still followed by `[DONE]` immediately.
        `chunks` may be any iterable, a generator included.
        """
        self.begin()
        for i, payload in enumerate(chunks):
            if i and pause:
                time.sleep(pause)
            self.wfile.write(frame(payload))
            if self._flush:
                self.wfile.flush()
        self.wfile.write(DONE)


class _Handler(BaseHTTPRequestHandler):
    """Reads the request and hands it to the server's responder."""

    def _dispatch(self):
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length) if length else b""
        self.server.respond(Exchange(self, self.server.flush), json.loads(raw) if raw else None)

    def log_message(self, *args):
        """Drop the per-request log line: the suite has output of its own."""


def serve(port, respond, methods=("POST",), threaded=True, flush=False):
    """Serve `respond(reply, body)` on 127.0.0.1:port until the process dies.

    `body` is a POST's parsed JSON, None for a GET. `methods` names the HTTP
    methods the mock answers: a conversation arrives over POST, and only
    `yap models` GETs its list. Leaving a method out keeps the base handler's
    501, which is what the agent's provider probing gets from every mock today.

    `threaded` picks ThreadingHTTPServer for the mocks several cases stream
    from at once; single-threaded HTTPServer serializes requests, which some
    mocks rely on.
    """
    handler = type("MockHandler", (_Handler,), {"do_" + m: _Handler._dispatch for m in methods})
    server_class = ThreadingHTTPServer if threaded else HTTPServer
    server = server_class(("127.0.0.1", port), handler)
    server.respond = respond
    server.flush = flush
    server.serve_forever()
