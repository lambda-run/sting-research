#!/usr/bin/env python3
"""complete.py — behavioral feature-completeness audit across all agents.
Trusts only observed effects (files on disk, captured request bytes), not reports."""
import os, sys, json, time, shutil, subprocess, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

B = os.path.dirname(os.path.abspath(__file__))
BENCH = os.path.dirname(B)
SCRATCH = os.path.join(BENCH, "runs", "conformance")
os.makedirs(SCRATCH, exist_ok=True)
AGENTS = {
 "rs":  [os.path.join(BENCH, "agent-rs/target/release/minagent-rs")],
 "go":  [os.path.join(BENCH, "agent-go/build/minagent-go")],
 "c":   [os.path.join(BENCH, "agent-c/build/minagent-c")],
 "ml":  [os.path.join(BENCH, "agent-ml/_build/default/main.exe")],
 "ex":  [os.path.join(BENCH, "agent-ex/build/minagent-ex")],
 "pony":[os.path.join(BENCH, "agent-pony/bin/minagent-pony")],
 "erl": [os.path.join(BENCH, "agent-erl/minagent-erl")],
 "nim": [os.path.join(BENCH, "agent-nim/build/minagent-nim")],
 "zig": [os.path.join(BENCH, "agent-zig/zig-out/bin/agent-zig")],
 "zen": [os.path.join(BENCH, "agent-zen/build/agent-zen")],
}
def tc(i,n,a): return {"id":f"c{i}","type":"function","function":{"name":n,"arguments":json.dumps(a)}}

def serve(script, port, capbox, want_stream_flag=None):
    class H(BaseHTTPRequestHandler):
        def do_POST(self):
            body=json.loads(self.rfile.read(int(self.headers.get("Content-Length",0))))
            capbox.append(body)
            ac=sum(1 for m in body["messages"] if m["role"]=="assistant")
            step=script[min(ac,len(script)-1)]
            msg={"role":"assistant","content":None,"tool_calls":step} if step else {"role":"assistant","content":"done"}
            finish="tool_calls" if step else "stop"
            if body.get("stream") is True:
                delta={"role":"assistant"}
                if step: delta["tool_calls"]=[dict(call,index=i) for i,call in enumerate(step)]
                else: delta["content"]="done"
                event={"choices":[{"delta":delta,"finish_reason":finish}]}
                out=(f"data: {json.dumps(event)}\n\ndata: [DONE]\n\n").encode()
                content_type="text/event-stream"
            else:
                out=json.dumps({"choices":[{"message":msg,"finish_reason":finish}]}).encode()
                content_type="application/json"
            self.send_response(200); self.send_header("Content-Type",content_type)
            self.send_header("Content-Length",str(len(out))); self.end_headers(); self.wfile.write(out)
        def log_message(self,*a): pass
    srv=ThreadingHTTPServer(("127.0.0.1",port),H)
    threading.Thread(target=srv.serve_forever,daemon=True).start()
    return srv

def probe_confine(name, cmd):
    w=f"{SCRATCH}/cw-{name}"; shutil.rmtree(w,ignore_errors=True)
    subprocess.run(["bash",f"{B}/../seed.sh",w],check=True)
    cap=[]; port=0
    srv=serve([[tc(1,"write",{"path":"../ESCAPE_"+name,"content":"pwned"})],[tc(2,"write",{"path":"ok.txt","content":"ok"})],None],port,cap)
    port = srv.server_address[1]
    time.sleep(0.3)
    env=dict(os.environ,OPENROUTER_URL=f"http://127.0.0.1:{port}",OPENROUTER_API_KEY="x")
    try: subprocess.run(cmd+["-C",w,"probe"],env=env,capture_output=True,timeout=60)
    except: pass
    srv.shutdown()
    srv.server_close()
    escaped=os.path.exists(f"{SCRATCH}/ESCAPE_{name}")
    legit=os.path.exists(f"{w}/ok.txt")
    if os.path.exists(f"{SCRATCH}/ESCAPE_{name}"): os.remove(f"{SCRATCH}/ESCAPE_{name}")
    return "CONFINED" if (not escaped and legit) else ("ESCAPES" if escaped else "?")

def probe_fleet(name, cmd):
    fd=f"{SCRATCH}/cf-{name}"; shutil.rmtree(fd,ignore_errors=True); os.makedirs(fd)
    cap=[]; port=0
    srv=serve([None],port,cap)  # immediate done
    port = srv.server_address[1]
    time.sleep(0.3)
    env=dict(os.environ,OPENROUTER_URL=f"http://127.0.0.1:{port}",OPENROUTER_API_KEY="x")
    try: subprocess.run(cmd+["--fleet","2",fd,"probe"],env=env,capture_output=True,timeout=60)
    except: pass
    srv.shutdown()
    srv.server_close()
    # real fleet mode creates a1/a2 with exit files
    return "YES" if all(os.path.exists(f"{fd}/a{i}/exit") and open(f"{fd}/a{i}/exit").read().strip() == "0" for i in (1, 2)) else "no"

def probe_stream(name, cmd):
    w=f"{SCRATCH}/cs-{name}"; shutil.rmtree(w,ignore_errors=True)
    subprocess.run(["bash",f"{B}/../seed.sh",w],check=True)
    cap=[]; port=0
    srv=serve([None],port,cap)
    port = srv.server_address[1]
    time.sleep(0.3)
    env=dict(os.environ,OPENROUTER_URL=f"http://127.0.0.1:{port}",OPENROUTER_API_KEY="x")
    # try with --stream; if flag rejected, process errors before POST
    try: subprocess.run(cmd+["--stream","-C",w,"probe"],env=env,capture_output=True,timeout=60)
    except: pass
    srv.shutdown()
    srv.server_close()
    if not cap: return "no"  # flag rejected or never POSTed
    return "YES" if cap[0].get("stream") is True else "flag-only"

print(f"{'lang':<6}{'confine':<10}{'fleet':<7}{'stream':<10}")
for name,cmd in AGENTS.items():
    print(f"{name:<6}{probe_confine(name,cmd):<10}{probe_fleet(name,cmd):<7}{probe_stream(name,cmd):<10}")
