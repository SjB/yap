import json
import os

from mocklib import serve


def respond(reply, request):
    assert reply.path == "/v1/models", reply.path
    assert reply.headers["Authorization"] == "Bearer " + os.environ["MOONSHOT_API_KEY"]
    payload = json.dumps({"data": [{"id": "m2"}, {"id": "m1"}]}).encode()
    reply.begin(content_type="application/json", length=len(payload))
    reply.wfile.write(payload)


serve(18137, respond, methods=("GET",), threaded=False)
