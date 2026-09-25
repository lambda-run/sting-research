#!/usr/bin/env python3
"""Real-provider task checks for the shared host; not a performance benchmark."""
import argparse
import concurrent.futures
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))
from agentfleet import Runner, Session
from agentfleet.runtime import ENGINES
from agentfleet.__main__ import load_local_env

TEST = '''from stats import median
assert median([3, 1, 2]) == 2
assert median([4, 1, 3, 2]) == 2.5
assert median([-9, -1, -3]) == -3
x = [3, 1, 2]
median(x)
assert x == [3, 1, 2]
try:
    median([])
except ValueError:
    pass
else:
    raise AssertionError("empty input must raise ValueError")
print("checks passed")
'''
PROMPT = "Read check.py first. Implement median(values) in stats.py to satisfy the tests. Do not change check.py. Run python3 check.py, fix any failures, then give a short summary."


def check(engine, output):
    events = []
    with tempfile.TemporaryDirectory(prefix="agentfleet-live-") as tmp:
        cwd = Path(tmp)
        (cwd / "check.py").write_text(TEST)
        (cwd / "stats.py").write_text("def median(values):\n    raise NotImplementedError\n")
        session = Session(cwd, engine=engine, path=output / f"{engine}-session.json")
        runner = Runner(session, events.append)
        timer = threading.Timer(150, runner.cancel)
        timer.start()
        start = time.monotonic()
        try:
            code = runner.run(PROMPT)
            verified = subprocess.run([sys.executable, "check.py"], cwd=cwd, capture_output=True, timeout=10).returncode == 0
            unchanged = (cwd / "check.py").read_text() == TEST
        finally:
            timer.cancel()
        row = dict(engine=engine, exit=code, verified=verified, tests_unchanged=unchanged,
                   seconds=round(time.monotonic() - start, 3),
                   text_events=sum(e["type"] == "text_delta" for e in events),
                   tool_output_events=sum(e["type"] == "tool_output" for e in events),
                   model_requests=sum(e["type"] == "turn_start" for e in events),
                   usage=next((e["usage"] for e in reversed(events) if e["type"] == "agent_end"), {}))
        (output / f"{engine}-events.jsonl").write_text("".join(json.dumps(e) + "\n" for e in events))
        print(json.dumps(row), flush=True)
        return row


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--agents", nargs="+", choices=ENGINES, default=list(ENGINES))
    parser.add_argument("--no-local-env", action="store_true")
    args = parser.parse_args()
    if not args.no_local_env:
        load_local_env()
    args.output.mkdir(parents=True, exist_ok=True)
    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
        rows = list(pool.map(lambda name: check(name, args.output), args.agents))
    (args.output / "summary.json").write_text(json.dumps(dict(task="Python median", test_sha256=hashlib.sha256(TEST.encode()).hexdigest(), results=rows), indent=2) + "\n")
    return 0 if all(r["exit"] == 0 and r["verified"] and r["tests_unchanged"] for r in rows) else 1


if __name__ == "__main__":
    sys.exit(main())
