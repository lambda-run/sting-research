#!/usr/bin/env python3
"""validate.py <lang> <agent-cmd...>
Black-box behavioral validation. Trusts only captured bytes, exit codes and
on-disk state — never builder reports. Scenarios:
  V1 tools     read/edit/bash/write round trip; VERIFY ON DISK: stats.go edited,
               marker.txt written; 30014-byte truncation in capture
  V2 errors    edit-notfound, edit-notunique, read-missing, bash-exit-7 —
               agent must report each failure in the next request and NOT crash
  V3 http429   HTTP 429 mid-conversation -> agent must retry the SAME body
  V4 http500   same for 5xx
  V5 body429   HTTP 200 with {"error":{"code":429}} -> must also retry
  V6 forever   mock never stops calling tools -> agent must stop at 20 requests
               and exit nonzero
"""
import sys, os, json, glob, subprocess, time, random, shutil

lang, cmd = sys.argv[1], sys.argv[2:]
B = os.path.dirname(os.path.abspath(__file__))
results = []

def run(scen, fault="", timeout=120):
    work, cap = f"{B}/vwork-{lang}", f"{B}/vcap-{lang}-{scen}{fault and '-'+fault}"
    shutil.rmtree(work, ignore_errors=True); shutil.rmtree(cap, ignore_errors=True)
    subprocess.run(["bash", f"{B}/../seed.sh", work], check=True)
    port = random.randint(20000, 40000)
    env = dict(os.environ, OPENROUTER_URL=f"http://127.0.0.1:{port}",
               OPENROUTER_API_KEY="validate-dummy", MOCK_FAULT=fault)
    mock = subprocess.Popen(["python3", f"{B}/mock.py", str(port), cap, scen], env=env)
    time.sleep(0.5)
    p = subprocess.run(cmd + ["-C", work, "validation probe"], env=env,
                       capture_output=True, timeout=timeout)
    mock.kill()
    reqs = [json.load(open(f)) for f in sorted(glob.glob(cap + "/req-*.json"))]
    return p.returncode, reqs, work

def check(name, cond, note=""):
    results.append((name, bool(cond), note))

# V1 tools + disk effects
rc, reqs, work = run("tools")
check("V1.rc==0", rc == 0)
check("V1.15-requests", len(reqs) == 15, f"got {len(reqs)}")
sg = open(f"{work}/stats.go").read() if os.path.exists(f"{work}/stats.go") else ""
check("V1.edit-applied-on-disk", "still not implemented" in sg)
mk = open(f"{work}/marker.txt").read() if os.path.exists(f"{work}/marker.txt") else ""
check("V1.write-applied-on-disk", mk == "conformance")
if len(reqs) >= 5:
    tr = [m for m in reqs[4]["messages"] if m["role"] == "tool"]
    check("V1.trunc-30014", any(len(m.get("content") or "") == 30014 for m in tr))

# V2 error paths
rc, reqs, _ = run("errors")
check("V2.rc==0", rc == 0)
check("V2.5-requests", len(reqs) == 5, f"got {len(reqs)}")
def toolmsg(i):
    return (reqs[i]["messages"][-1].get("content") or "") if len(reqs) > i else ""
check("V2.edit-notfound-reported", "not found" in toolmsg(1), toolmsg(1)[:60])
check("V2.edit-notunique-reported", "not unique" in toolmsg(2), toolmsg(2)[:60])
check("V2.read-missing-reported", "error" in toolmsg(3).lower(), toolmsg(3)[:60])
check("V2.bash-exit7-reported", ("exit" in toolmsg(4).lower() or "7" in toolmsg(4)), toolmsg(4)[:60])

# V3-V5 fault injection: one fault at request idx 1, then normal completion
for scen_fault, label in [("http429", "V3"), ("http500", "V4"), ("body429", "V5")]:
    rc, reqs, _ = run("quick" if False else "tools", fault=scen_fault, timeout=180)
    check(f"{label}.{scen_fault}.rc==0", rc == 0)
    check(f"{label}.recovered-all-requests", len(reqs) == 16, f"got {len(reqs)}")
    if len(reqs) >= 3:
        check(f"{label}.retry-same-body",
              json.dumps(reqs[1], sort_keys=True) == json.dumps(reqs[2], sort_keys=True))

# V6 turn cap
rc, reqs, _ = run("forever", timeout=120)
check("V6.rc!=0", rc != 0, f"rc={rc}")
check("V6.stops-at-20", len(reqs) == 20, f"got {len(reqs)}")

ok = sum(1 for _, c, _ in results if c)
for name, c, note in results:
    print(f"  {'PASS' if c else 'FAIL'}  {name}" + (f"   [{note}]" if note and not c else ""))
print(f"VALIDATE {lang}: {ok}/{len(results)}")
sys.exit(0 if ok == len(results) else 1)
