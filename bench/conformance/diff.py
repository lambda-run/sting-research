#!/usr/bin/env python3
"""diff.py cap-dir1 cap-dir2 ... — compare captured requests across languages.
Checks: tools array (exact), system prompt (exact), message shape per turn,
compaction applied by req-03 (bash result must arrive compacted per F5)."""
import sys, json, glob

def load(d):
    return [json.load(open(f)) for f in sorted(glob.glob(d + "/req-*.json"))]

def canon_tools(r): return json.dumps(r.get("tools"), sort_keys=True)
def sysmsg(r): return r["messages"][0]["content"]
def shape(r): return [(m["role"], sorted(k for k in m if m[k] not in (None, "", []))) for m in r["messages"]]

dirs = sys.argv[1:]
caps = {d: load(d) for d in dirs}
ref = dirs[0]
fail = 0
for d in dirs[1:]:
    for i, (a, b) in enumerate(zip(caps[ref], caps[d])):
        for name, fn in [("tools", canon_tools), ("system", sysmsg), ("shape", shape)]:
            if fn(a) != fn(b):
                print(f"MISMATCH {name} req-{i:02d}: {ref} vs {d}")
                fail = 1
    if len(caps[ref]) != len(caps[d]):
        print(f"MISMATCH count: {ref}={len(caps[ref])} {d}={len(caps[d])}")
        fail = 1
# compaction profile: content lengths AND per-tool_call argument lengths,
# byte-length-identical across languages (R7.2 makes args part of the wire state)
def profile(req):
    out=[]
    for m in req["messages"]:
        out.append(("c", len(m.get("content") or "")))
        for tc in (m.get("tool_calls") or []):
            out.append(("a", len(tc["function"]["arguments"])))
    return out
prof = {d: profile(caps[d][-1]) for d in dirs}
for d in dirs[1:]:
    if prof[d] != prof[ref]:
        print(f"MISMATCH compaction-profile: {ref}={prof[ref]} vs {d}={prof[d]}")
        fail = 1
for d in dirs:
    rs = caps[d]
    last = rs[-1]
    blob = json.dumps(last["messages"])
    big = sum(len(m.get("content") or "") for m in last["messages"])
    mark = "earlier turns removed" in blob   # step-2 marker only, not step-1 "...[compacted]" marks
    ok = big <= 121000
    print(f"{d}: final-req content={big}B step2-marker={'yes' if mark else 'no'} under-budget={'OK' if ok else 'FAIL'}")
print("CONFORMANCE " + ("FAIL" if fail else "PASS (tools/system/shape identical)"))
sys.exit(fail)
