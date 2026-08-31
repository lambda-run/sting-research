#!/usr/bin/env python3
"""test_path.py PORT — path-confinement mock for test_offline.zen.
Turn 1: ask the agent to read ../escape (must be refused); turn 2: done.
Kept in Python because std.net.tcp is connect-only: Zen has no
listen/accept floor for a server yet (that capability would belong in
std.net.tcp)."""
import json, sys, os
from http.server import HTTPServer, BaseHTTPRequestHandler
n = 0
class H(BaseHTTPRequestHandler):
    def do_POST(self):
        global n
        body = self.rfile.read(int(self.headers.get('Content-Length', 0)))
        if n == 0:
            msg = {"role": "assistant", "content": None,
                   "tool_calls": [{"id": "c1", "type": "function",
                                   "function": {"name": "read", "arguments": json.dumps({"path": "../escape"})}}]}
        else:
            msg = {"role": "assistant", "content": "done"}
        out = json.dumps({"choices": [{"message": msg, "finish_reason": "tool_calls" if n == 0 else "stop"}]}).encode()
        n += 1
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(out)))
        self.end_headers()
        self.wfile.write(out)
        if n > 1:
            import threading, time
            threading.Thread(target=lambda: (time.sleep(0.5), os._exit(0))).start()
    def log_message(self, *a): pass
HTTPServer(('127.0.0.1', int(sys.argv[1])), H).serve_forever()
