#!/usr/bin/env python3
# Local SSE mock (scratchpad only): 2-turn conversation over text/event-stream.
# Turn 0: split tool_call bash(echo sse-ok); turn 1: content done. Requires
# "stream": true in the request; captures bodies to argv[2].
import json, sys
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
port, cap = int(sys.argv[1]), sys.argv[2]
n = 0
def ev(obj): return f"data: {json.dumps(obj)}\n\n"
class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def do_POST(self):
        global n
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        open(f"{cap}/sse-req-{n}.json", "w").write(json.dumps(body))
        n += 1
        assert body.get("stream") is True, "stream flag missing"
        turn = sum(1 for m in body["messages"] if m.get("role") == "assistant")
        if turn == 0:
            chunks = (": KEEPALIVE\n\n"
              + ev({"choices":[{"delta":{"role":"assistant","tool_calls":[{"index":0,"id":"call_9","type":"function","function":{"name":"ba","arguments":""}}]},"finish_reason":None}]})
              + ev({"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"name":"sh","arguments":"{\"cmd\":\"ec"}}]},"finish_reason":None}]})
              + ev({"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"ho sse-ok\"}"}}]},"finish_reason":None}]})
              + ev({"choices":[{"delta":{},"finish_reason":"tool_calls"}]})
              + "data: [DONE]\n\n")
        else:
            chunks = (ev({"choices":[{"delta":{"role":"assistant","content":"stream "},"finish_reason":None}]})
              + ev({"choices":[{"delta":{"content":"done"},"finish_reason":None}]})
              + ev({"choices":[{"delta":{},"finish_reason":"stop"}]})
              + "data: [DONE]\n\n")
        out = chunks.encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)
    def log_message(self, *a): pass
ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
