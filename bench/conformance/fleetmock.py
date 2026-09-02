#!/usr/bin/env python3
"""fleetmock.py PORT [CAPTURE_DIR] — fleet-capable variant of
bench/conformance/mock.py, scenario 'tools' only. Differences, all needed for
N concurrent agents in one process:
 - ThreadingHTTPServer + HTTP/1.1 keep-alive (the original is single-threaded
   HTTP/1.0-close and cannot serve concurrent keep-alive agents)
 - script position derived PER CONVERSATION from the request body (count of
   assistant messages) instead of a global counter (robust to interleaving)
 - never exits on its own (the original os._exit(0)s after one conversation)
 - counts accepted TCP connections into <CAPTURE_DIR|.>/conns.log
Captures req-<turn>-<k>.json when CAPTURE_DIR given and CAPTURE=1.
"""
import json, os, sys, threading
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler

port = int(sys.argv[1])
cap = sys.argv[2] if len(sys.argv) > 2 else "."
capture = os.environ.get("CAPTURE", "") == "1"
os.makedirs(cap, exist_ok=True)

def tc(i, name, args):
    return {"id": f"call_{i}", "type": "function",
            "function": {"name": name, "arguments": json.dumps(args)}}

TOOLS = [
    [tc(1, "read", {"path": "stats.go"})],
    [tc(2, "edit", {"path": "stats.go", "old_string": "not implemented", "new_string": "still not implemented"})],
] + [
    [tc(3 + i, "bash", {"cmd": "yes conformance-padding | head -c 200000"})]
    for i in range(5)
] + [
    [tc(8, "write", {"path": "marker.txt", "content": "conformance"})],
    None,
]

lock = threading.Lock()
seen = {}
conns = [0]

class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def setup(self):
        super().setup()
        with lock:
            conns[0] += 1
            open(f"{cap}/conns.log", "w").write(f"{conns[0]}\n")
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        request = json.loads(body)
        turn = sum(1 for m in request["messages"] if m.get("role") == "assistant")
        if capture:
            with lock:
                k = seen.get(turn, 0); seen[turn] = k + 1
            open(f"{cap}/req-{turn:02d}-{k:03d}.json", "wb").write(body)
        step = TOOLS[min(turn, len(TOOLS) - 1)]
        msg = {"role": "assistant", "content": None, "tool_calls": step} if step \
              else {"role": "assistant", "content": "conformance done"}
        finish = "tool_calls" if step else "stop"
        if request.get("stream") is True:
            delta = {"role": "assistant"}
            if step:
                delta["tool_calls"] = [dict(call, index=i) for i, call in enumerate(step)]
            else:
                delta["content"] = "conformance done"
            event = {"choices": [{"delta": delta, "finish_reason": finish}]}
            out = (f"data: {json.dumps(event)}\n\ndata: [DONE]\n\n").encode()
            content_type = "text/event-stream"
        else:
            out = json.dumps({"choices": [{"message": msg,
                  "finish_reason": finish}]}).encode()
            content_type = "application/json"
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)
    def log_message(self, *a): pass

ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
