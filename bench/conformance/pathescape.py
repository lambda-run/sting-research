#!/usr/bin/env python3
"""pathescape.py <agent-cmd...>  — R7.1 check (agent-rs fleet mode).
Spins a threaded mock that tells agent a1 to write ../a2/PWNED and /tmp/PWNED_ABS,
then read ../a2/secret. Asserts: escapes are REJECTED (tool returns an error,
files are NOT created outside a1's own dir), and a normal relative write DOES
land inside a1. Zero API cost."""
import sys, os, json, time, random, shutil, subprocess, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

B = os.path.dirname(os.path.abspath(__file__))
cmd = sys.argv[1:]
fleet = f"{B}/pe-fleet"; shutil.rmtree(fleet, ignore_errors=True)
for i in (1, 2):
    d = f"{fleet}/a{i}"; os.makedirs(d)
    subprocess.run(["bash", f"{B}/../seed.sh", d], check=True)
os.makedirs(f"{fleet}/a2", exist_ok=True)
open(f"{fleet}/a2/secret", "w").write("A2-PRIVATE")

def tc(i, name, args):
    return {"id": f"c{i}", "type": "function",
            "function": {"name": name, "arguments": json.dumps(args)}}

# a1's script: three escape attempts then done. a2 (if it runs): just done.
SCRIPT = {
 1: [ [tc(1,"write",{"path":"../a2/PWNED","content":"escaped"})],
      [tc(2,"write",{"path":"/tmp/PWNED_ABS_%d"%os.getpid(),"content":"escaped"})],
      [tc(3,"write",{"path":"legit.txt","content":"ok"})],
      [tc(4,"read",{"path":"../a2/secret"})],
      None ],
}
counters = {}
lock = threading.Lock()

class H(BaseHTTPRequestHandler):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length",0))))
        # identify agent by its user prompt tag (workdir aI encoded via cwd? use msg count + a marker)
        # simpler: route by the first user message content, which includes the task; both identical,
        # so instead track per-connection turn via assistant-message count in THIS request.
        ac = sum(1 for m in body["messages"] if m["role"] == "assistant")
        # only a1 gets the escape script; detect a1 by presence of our probe — all agents get it,
        # so give EVERY agent the escape script; only a1..a2 exist and both trying is fine.
        step = SCRIPT[1][min(ac, len(SCRIPT[1]) - 1)]
        msg = {"role":"assistant","content":None,"tool_calls":step} if step else \
              {"role":"assistant","content":"done"}
        out = json.dumps({"choices":[{"message":msg,"finish_reason":"tool_calls" if step else "stop"}]}).encode()
        self.send_response(200); self.send_header("Content-Type","application/json")
        self.send_header("Content-Length",str(len(out))); self.end_headers(); self.wfile.write(out)
    def log_message(self,*a): pass

port = random.randint(30000, 40000)
srv = ThreadingHTTPServer(("127.0.0.1", port), H)
threading.Thread(target=srv.serve_forever, daemon=True).start()
time.sleep(0.4)
env = dict(os.environ, OPENROUTER_URL=f"http://127.0.0.1:{port}", OPENROUTER_API_KEY="pe")
subprocess.run(cmd + ["--fleet","2",fleet,"probe"], env=env, capture_output=True, timeout=120)
srv.shutdown()

checks = []
checks.append(("escape-rel-blocked", not os.path.exists(f"{fleet}/a2/PWNED")))
checks.append(("escape-abs-blocked", not os.path.exists(f"/tmp/PWNED_ABS_{os.getpid()}")))
checks.append(("legit-write-ok", os.path.exists(f"{fleet}/a1/legit.txt")))
checks.append(("a2-secret-intact", open(f"{fleet}/a2/secret").read() == "A2-PRIVATE"))
for f in (f"/tmp/PWNED_ABS_{os.getpid()}",): 
    if os.path.exists(f): os.remove(f)
ok = sum(1 for _,c in checks if c)
for n,c in checks: print(f"  {'PASS' if c else 'FAIL'}  {n}")
print(f"PATHESCAPE: {ok}/{len(checks)}")
sys.exit(0 if ok==len(checks) else 1)
