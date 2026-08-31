#!/usr/bin/env python3
"""mem_probe.py — memory-compare harness.

    mem_probe.py                          run every agent in ROSTER against the
                                          conformance mock, appending one JSON
                                          line per agent to results.jsonl
    mem_probe.py <name> <work> <cap> -- <agent cmd...>
                                          run one agent, print one JSON line

Per agent: seeds <work> via bench/seed.sh, starts bench/conformance/mock.py
(tools scenario: 15 requests, incl. 5x200 KB bash outputs that force F5
compaction and a 40 KB tool-call argument) on a free port, runs the agent
with OPENROUTER_URL pointed at the mock, and while it runs samples
/proc/<pid> VmHWM (the kernel's exact peak-RSS high-water mark; only
grows, so 20 ms sampling cannot undershoot) and /proc/<pid>/smaps_rollup
Pss every 20 ms. Only the agent's own PID is measured (tool-call children
like `bash yes` are excluded). `ok` means rc=0, stdout contains
"conformance done", and marker.txt was written — i.e. full conformance.
"""
import json, os, socket, subprocess, sys, threading, time

BENCH = "/home/ubuntu/agentfleet/bench"
MC = f"{BENCH}/memory-compare"

# name -> argv template; {WORK} is the agent's workdir. This is the
# per-agent CLI contract, kept in one place.
ROSTER = [
    ("c",    [f"{BENCH}/agent-c/minagent-c",           "-C", "{WORK}", "conformance probe task"]),
    ("rs",   [f"{BENCH}/agent-rs/target/release/minagent-rs", "-C", "{WORK}", "conformance probe task"]),
    ("go",   [f"{BENCH}/agent-go/minagent2",           "-C", "{WORK}", "conformance probe task"]),
    ("nim",  [f"{BENCH}/agent-nim/minagent-nim",       "-C", "{WORK}", "conformance probe task"]),
    ("ml",   [f"{BENCH}/agent-ml/minagent-ml",         "-C", "{WORK}", "conformance probe task"]),
    ("ex",   [f"{BENCH}/agent-ex/minagent-ex",         "-C", "{WORK}", "conformance probe task"]),
    ("erl",  [f"{BENCH}/agent-erl/minagent-erl",       "-C", "{WORK}", "conformance probe task"]),
    ("pony", [f"{BENCH}/agent-pony/bin/minagent-pony", "-C", "{WORK}", "conformance probe task"]),
    ("zen",  [f"{BENCH}/agent-zen/build/agent-zen",    "{WORK}", "conformance probe task"]),
]


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def read_kb(path, key):
    try:
        with open(path) as f:
            for line in f:
                if line.startswith(key):
                    return int(line.split()[1])
    except (FileNotFoundError, ProcessLookupError, IndexError, ValueError):
        pass
    return None


def probe(name, work, cap, cmd):
    subprocess.run(["bash", f"{BENCH}/seed.sh", work], check=True)
    port = free_port()
    mock = subprocess.Popen(
        ["python3", f"{BENCH}/conformance/mock.py", str(port), cap, "tools"],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    env = dict(os.environ,
               OPENROUTER_URL=f"http://127.0.0.1:{port}",
               OPENROUTER_API_KEY="conformance-dummy")
    t0 = time.monotonic()
    proc = subprocess.Popen(cmd, cwd=work, env=env,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    peak_hwm = peak_pss = 0
    stop = False

    def sample():
        nonlocal peak_hwm, peak_pss
        while not stop:
            h = read_kb(f"/proc/{proc.pid}/status", "VmHWM:")
            if h:
                peak_hwm = max(peak_hwm, h)
            p = read_kb(f"/proc/{proc.pid}/smaps_rollup", "Pss:")
            if p:
                peak_pss = max(peak_pss, p)
            time.sleep(0.02)

    th = threading.Thread(target=sample, daemon=True)
    th.start()
    try:
        out, _ = proc.communicate(timeout=90)
        rc = proc.returncode
    except subprocess.TimeoutExpired:
        proc.kill()
        out, _ = proc.communicate()
        rc = -9
    stop = True
    th.join(timeout=1)
    wall = time.monotonic() - t0
    mock.terminate()
    try:
        mock.wait(timeout=3)
    except subprocess.TimeoutExpired:
        mock.kill()

    ok = (rc == 0 and b"conformance done" in out
          and os.path.exists(os.path.join(work, "marker.txt")))
    nreq = len([f for f in os.listdir(cap) if f.startswith("req-")]) \
        if os.path.isdir(cap) else 0
    with open(f"{cap}/agent-out.log", "wb") as f:
        f.write(out or b"")
    return {
        "name": name, "rc": rc, "ok": ok, "requests": nreq,
        "peak_rss_mb": round(peak_hwm / 1024, 2),
        "peak_pss_mb": round(peak_pss / 1024, 2),
        "wall_s": round(wall, 2)}


def main():
    if len(sys.argv) > 1:
        name, work, cap = sys.argv[1], sys.argv[2], sys.argv[3]
        cmd = sys.argv[5:] if sys.argv[4] == "--" else sys.argv[4:]
        print(json.dumps(probe(name, work, cap, cmd)))
        return
    # full roster: fresh results.jsonl, one line per agent
    os.makedirs(f"{MC}/work", exist_ok=True)
    os.makedirs(f"{MC}/cap", exist_ok=True)
    with open(f"{MC}/results.jsonl", "w") as results:
        for name, tmpl in ROSTER:
            work, cap = f"{MC}/work/{name}", f"{MC}/cap/{name}"
            subprocess.run(["rm", "-rf", work, cap], check=True)
            os.makedirs(work)
            os.makedirs(cap)
            cmd = [w.replace("{WORK}", work) for w in tmpl]
            line = json.dumps(probe(name, work, cap, cmd))
            results.write(line + "\n")
            results.flush()
            print(line)
    print("== done ==")


if __name__ == "__main__":
    main()
