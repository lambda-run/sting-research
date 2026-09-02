#!/usr/bin/env python3
"""mock.py PORT CAPTURE_DIR [scenario]
Plays the model's side of the conversation from a script; captures every
request body verbatim as req-NN.json. Scenarios:
  tools   (default)  turn1: call read(stats.go); turn2: call edit; turn3: call
                     bash(big output ~200KB via yes|head) to force F5 compaction
                     on the NEXT request; turn4: call write; turn5: done.
  quick              turn1: done immediately (schema capture only).
"""
import sys, json, os
from http.server import HTTPServer, BaseHTTPRequestHandler

port, cap = int(sys.argv[1]), sys.argv[2]
scen = sys.argv[3] if len(sys.argv) > 3 else "tools"
os.makedirs(cap, exist_ok=True)
n = 0

def tc(i, name, args):
    return {"id": f"call_{i}", "type": "function",
            "function": {"name": name, "arguments": json.dumps(args)}}

TOOLS = [
    [tc(1, "read", {"path": "stats.go"})],
    [tc(2, "edit", {"path": "stats.go", "old_string": "not implemented", "new_string": "still not implemented"})],
] + [
    [tc(3 + i, "bash", {"cmd": "yes conformance-padding | head -c 200000"})]
    for i in range(5)  # 5 x 30KB retained tool output > 120KB budget -> F5 must fire
]  # 5 x 30KB retained tool output > 120KB budget -> F5 must fire
BIGARG = "X" * 40000  # a fat tool-call ARGUMENT (lives in assistant msg, content=None)
TOOLS = TOOLS + [
    [tc(8, "write", {"path": "big.txt", "content": BIGARG})],  # 40KB argument...
] + [
    # ...then enough small turns that the big-arg assistant msg ages PAST the
    # protected last-6 window, so R7.2 step-1 argument truncation actually fires
    [tc(9 + i, "bash", {"cmd": "echo tick"})] for i in range(5)
] + [
    [tc(20, "write", {"path": "marker.txt", "content": "conformance"})],
    None,
]
QUICK = [None]

# error-path validation: each tool failure mode; agent must report and continue
ERRORS = [
    [tc(1, "edit", {"path": "stats.go", "old_string": "NO_SUCH_TEXT_ANYWHERE", "new_string": "x"})],
    [tc(2, "edit", {"path": "stats.go", "old_string": "float64", "new_string": "x"})],  # not unique
    [tc(3, "read", {"path": "no/such/file.txt"})],
    [tc(4, "bash", {"cmd": "exit 7"})],
    None,
]
# turn cap: never stop calling tools; agent must quit after 20 requests
FOREVER = [[tc(100 + i, "bash", {"cmd": "echo hi"})] for i in range(50)]
script = {"tools": TOOLS, "quick": QUICK, "errors": ERRORS, "forever": FOREVER}[scen]

FAULT = os.environ.get("MOCK_FAULT", "")   # "", "http429", "http500", "body429"
faulted = [False]

class H(BaseHTTPRequestHandler):
    def do_POST(self):
        global n
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        request = json.loads(body)
        open(f"{cap}/req-{n:02d}.json", "wb").write(body)
        # inject one fault on the SECOND request, then behave normally
        if FAULT and n == 1 and not faulted[0]:
            faulted[0] = True
            open(f"{cap}/req-{n:02d}.json", "wb").write(body)  # keep capture
            n += 1
            if FAULT == "http429":
                out = b'{"error":{"message":"rate limited","code":429}}'
                self.send_response(429)
            elif FAULT == "http500":
                out = b'{"error":{"message":"upstream error","code":500}}'
                self.send_response(500)
            else:  # body429: HTTP 200 carrying an error object
                out = b'{"error":{"message":"rate limited (pool)","code":429}}'
                self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(out)))
            self.end_headers()
            self.wfile.write(out)
            return
        step = script[min(n - (1 if faulted[0] else 0), len(script) - 1)]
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
            out = json.dumps({"choices": [{"message": msg, "finish_reason": finish}]}).encode()
            content_type = "application/json"
        n += 1
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)
        if not step:  # conversation over: exit after final response flushes
            import threading, time
            threading.Thread(target=lambda: (time.sleep(0.5), os._exit(0))).start()
    def log_message(self, *a): pass

HTTPServer(("127.0.0.1", port), H).serve_forever()
