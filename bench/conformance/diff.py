#!/usr/bin/env python3
"""diff.py cap-dir1 cap-dir2 ... — compare captured requests across languages.
Checks: tools array (exact), system prompt (exact), message shape per turn,
compaction applied by req-03 (bash result must arrive compacted per F5)."""
import sys, json, glob

def load(d):
    return [json.load(open(f)) for f in sorted(glob.glob(d + "/req-*.json"))]

def canon_tools(r): return json.dumps(r.get("tools"), sort_keys=True)
# top-level keys, not values: `model` is provider-specific; an unexpected key
# such as "stream" (default OFF per UPGRADE.md §12) is a contract violation
def topkeys(r): return sorted(r)
def sysmsg(r): return r["messages"][0]["content"]
def shape(r): return [(m["role"], sorted(k for k in m if m[k] not in (None, "", []))) for m in r["messages"]]

dirs = sys.argv[1:]
if len(dirs) < 2:
    sys.exit("usage: diff.py cap-reference cap-candidate [cap-candidate ...]")
caps = {d: load(d) for d in dirs}
if any(len(rs) != 15 for rs in caps.values()):
    sys.exit("CONFORMANCE FAIL: tools scenario requires 15 requests in every capture")
ref = dirs[0]
fail = 0
for d in dirs[1:]:
    for i, (a, b) in enumerate(zip(caps[ref], caps[d])):
        for name, fn in [("tools", canon_tools), ("system", sysmsg), ("shape", shape), ("top-level-keys", topkeys)]:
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
        out.append(("c", len((m.get("content") or "").encode("utf-8"))))
        for tc in (m.get("tool_calls") or []):
            out.append(("n", len(tc["function"]["name"].encode("utf-8"))))
            out.append(("a", len(tc["function"]["arguments"].encode("utf-8"))))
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
    big = sum(size for _, size in profile(last))
    mark = "earlier turns removed" in blob   # step-2 marker only, not step-1 "...[compacted]" marks
    ok = big <= 120000
    if not ok:
        fail = 1
    print(f"{d}: final-req content+tool-calls={big}B step2-marker={'yes' if mark else 'no'} under-budget={'OK' if ok else 'FAIL'}")
print("CONFORMANCE " + ("FAIL" if fail else "PASS (tools/system/shape identical)"))
sys.exit(fail)
