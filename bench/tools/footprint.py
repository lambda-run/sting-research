#!/usr/bin/env python3
"""Profile every agent from outside the measured process.

The artifact column is intentionally not treated as the deployment size.
`loaded` is the sum of unique regular files used by the measured process:
the artifact, dynamic libraries, interpreters, and runtime modules observed
through strace and /proc maps. Peak RSS comes from the kernel's VmHWM counter;
PSS is sampled from smaps_rollup. Both include the complete process tree.
"""

from __future__ import annotations

import argparse
import ast
import json
import os
from pathlib import Path
import re
import signal
import socket
import subprocess
import tempfile
import threading
import time


BENCH = Path(__file__).resolve().parent.parent
PROMPT = "Create the requested marker"
TOOL_STREAM = (
    'data: {"choices":[{"index":0,"delta":{"role":"assistant",'
    '"tool_calls":[{"index":0,"id":"call_1","type":"function",'
    '"function":{"name":"wr","arguments":"{\\"path\\":\\"marker.txt\\","}}]},'
    '"finish_reason":null}]}\n\n'
    'data: {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,'
    '"function":{"name":"ite","arguments":"\\"content\\":\\"footprint-ok\\"}"}}]},'
    '"finish_reason":null}]}\n\n'
    'data: {"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}\n\n'
    "data: [DONE]\n\n"
).encode()
FINAL_STREAM = (
    'data: {"choices":[{"index":0,"delta":{"role":"assistant",'
    '"content":"OK"},"finish_reason":null}]}\n\n'
    'data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}\n\n'
    "data: [DONE]\n\n"
).encode()
RESPONSES = [TOOL_STREAM, FINAL_STREAM]


class Agent:
    def __init__(
        self,
        name: str,
        artifact: str,
        sources: list[str],
        stream_flag: bool = True,
    ):
        self.name = name
        self.artifact = BENCH / artifact
        self.sources = [BENCH / source for source in sources]
        self.stream_flag = stream_flag

    def command(self, work: Path) -> list[str]:
        binary = str(self.artifact.resolve())
        flags = ["--stream"] if self.stream_flag else []
        return [binary, "-C", str(work), *flags, PROMPT]


AGENTS = [
    Agent("c", "agent-c/build/minagent-c", ["agent-c/main.c"]),
    Agent(
        "zig",
        "agent-zig/zig-out/bin/agent-zig",
        [
            "agent-zig/src/main.zig",
            "agent-zig/src/agent.zig",
            "agent-zig/src/transport.zig",
        ],
        stream_flag=False,
    ),
    Agent("rust", "agent-rs/target/release/minagent-rs", ["agent-rs/src/main.rs"]),
    Agent("go", "agent-go/build/minagent-go", ["agent-go/main.go"]),
    Agent("nim", "agent-nim/build/minagent-nim", ["agent-nim/minagent.nim"]),
    Agent(
        "ocaml",
        "agent-ml/_build/default/main.exe",
        [
            "agent-ml/main.ml",
            "agent-ml/message.ml",
            "agent-ml/message.mli",
            "agent-ml/tools.ml",
            "agent-ml/tools.mli",
            "agent-ml/compact.ml",
            "agent-ml/compact.mli",
            "agent-ml/sse.ml",
            "agent-ml/sse.mli",
            "agent-ml/util.ml",
            "agent-ml/util.mli",
        ],
    ),
    Agent(
        "elixir",
        "agent-ex/build/minagent-ex",
        [
            "agent-ex/lib/minagent.ex",
            "agent-ex/lib/minagent/client.ex",
            "agent-ex/lib/minagent/compactor.ex",
            "agent-ex/lib/minagent/session.ex",
            "agent-ex/lib/minagent/sse.ex",
            "agent-ex/lib/minagent/text.ex",
            "agent-ex/lib/minagent/tools.ex",
        ],
    ),
    Agent("erlang", "agent-erl/minagent-erl", ["agent-erl/minagent-erl"]),
    Agent(
        "pony",
        "agent-pony/bin/minagent-pony",
        [
            "agent-pony/minagent-pony/_completion.pony",
            "agent-pony/minagent-pony/agent.pony",
            "agent-pony/minagent-pony/backoff.pony",
            "agent-pony/minagent-pony/compact.pony",
            "agent-pony/minagent-pony/edit.pony",
            "agent-pony/minagent-pony/fleet.pony",
            "agent-pony/minagent-pony/handlers.pony",
            "agent-pony/minagent-pony/main.pony",
            "agent-pony/minagent-pony/minagent_pony.pony",
            "agent-pony/minagent-pony/path_escapes.pony",
            "agent-pony/minagent-pony/sse.pony",
        ],
    ),
    Agent(
        "zen",
        "agent-zen/build/agent-zen",
        ["agent-zen/src/agent.zen", "agent-zen/src/main.zen"],
    ),
]


class SseServer:
    def __init__(self):
        self.socket = socket.socket()
        self.socket.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.socket.bind(("127.0.0.1", 0))
        self.socket.listen(1)
        self.port = self.socket.getsockname()[1]
        self.error = ""
        self.requests = 0
        self.thread = threading.Thread(target=self.serve, daemon=True)

    def start(self) -> None:
        self.thread.start()

    def serve(self) -> None:
        try:
            for index, response_body in enumerate(RESPONSES):
                conn, _ = self.socket.accept()
                with conn:
                    conn.settimeout(10)
                    request = b""
                    while b"\r\n\r\n" not in request:
                        part = conn.recv(65536)
                        if not part:
                            raise RuntimeError("request ended before its headers")
                        request += part
                    head, body = request.split(b"\r\n\r\n", 1)
                    length = 0
                    for line in head.split(b"\r\n"):
                        if line.lower().startswith(b"content-length:"):
                            length = int(line.split(b":", 1)[1])
                    while len(body) < length:
                        body += conn.recv(65536)
                    if index == 1 and b'"tool_call_id":"call_1"' not in body:
                        raise RuntimeError("second request omitted the tool result")
                    self.requests += 1
                    # Keep the fully initialized agent observable to the sampler.
                    time.sleep(0.15)
                    response = (
                        b"HTTP/1.1 200 OK\r\n"
                        b"Content-Type: text/event-stream\r\n"
                        + f"Content-Length: {len(response_body)}\r\n".encode()
                        + b"Connection: close\r\n\r\n"
                        + response_body
                    )
                    conn.sendall(response)
        except Exception as exc:  # surfaced in the result, never hidden
            self.error = str(exc)
        finally:
            self.socket.close()


def descendants(root: int) -> set[int]:
    found = {root}
    todo = [root]
    while todo:
        pid = todo.pop()
        task = Path(f"/proc/{pid}/task")
        try:
            tids = list(task.iterdir())
        except (FileNotFoundError, PermissionError):
            continue
        for tid in tids:
            try:
                children = (tid / "children").read_text().split()
            except (FileNotFoundError, PermissionError, ProcessLookupError):
                continue
            for child_text in children:
                child = int(child_text)
                if child not in found:
                    found.add(child)
                    todo.append(child)
    return found


def memory_kb(pids: set[int]) -> tuple[int, int]:
    peak_rss = pss = 0
    for pid in pids:
        try:
            status = Path(f"/proc/{pid}/status").read_text().splitlines()
        except (FileNotFoundError, PermissionError, ProcessLookupError):
            continue
        for line in status:
            if line.startswith("VmHWM:"):
                peak_rss += int(line.split()[1])
                break
        try:
            smaps = Path(f"/proc/{pid}/smaps_rollup").read_text().splitlines()
        except (FileNotFoundError, PermissionError, ProcessLookupError):
            continue
        for line in smaps:
            if line.startswith("Pss:"):
                pss += int(line.split()[1])
                break
    return peak_rss, pss


def mapped_files(pids: set[int]) -> set[Path]:
    files: set[Path] = set()
    for pid in pids:
        try:
            lines = Path(f"/proc/{pid}/maps").read_text().splitlines()
        except (FileNotFoundError, PermissionError, ProcessLookupError):
            continue
        for line in lines:
            fields = line.split(maxsplit=5)
            if len(fields) != 6 or not fields[5].startswith("/"):
                continue
            path = fields[5].removesuffix(" (deleted)")
            candidate = Path(path)
            try:
                if candidate.is_file():
                    files.add(candidate.resolve())
            except OSError:
                pass
    return files


def environment(port: int) -> dict[str, str]:
    url = f"http://127.0.0.1:{port}/v1/chat/completions"
    env = os.environ.copy()
    env.update(
        {
            "OPENAI_API_KEY": "footprint-dummy",
            "OPENROUTER_API_KEY": "footprint-dummy",
            "BAI_API_KEY": "footprint-dummy",
            "OPENAI_URL": url,
            "OPENROUTER_URL": url,
            "BAI_URL": url,
            "MODEL": "footprint-model",
            "ZEN_HTTP2": "0",
        }
    )
    return env


def stop_process(proc: subprocess.Popen[bytes]) -> None:
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass


def run_agent(agent: Agent, traced: bool) -> dict[str, object]:
    server = SseServer()
    server.start()
    with tempfile.TemporaryDirectory(prefix=f"footprint-{agent.name}-") as temp:
        root = Path(temp)
        work = root / "work"
        work.mkdir()
        trace = root / "files.trace"
        command = agent.command(work)
        if traced:
            command = [
                "strace",
                "-f",
                "-qq",
                "-e",
                "trace=%file",
                "-o",
                str(trace),
                "--",
                *command,
            ]
        started = time.monotonic()
        proc = subprocess.Popen(
            command,
            cwd=work,
            env=environment(server.port),
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )
        peak_rss = peak_pss = 0
        maps: set[Path] = set()
        timed_out = False
        while proc.poll() is None:
            if time.monotonic() - started > 30:
                timed_out = True
                stop_process(proc)
                break
            pids = descendants(proc.pid)
            if traced:
                # The strace parent is benchmark machinery, not the agent.
                pids.discard(proc.pid)
                maps.update(mapped_files(pids))
            else:
                rss, pss = memory_kb(pids)
                peak_rss = max(peak_rss, rss)
                peak_pss = max(peak_pss, pss)
            time.sleep(0.005)
        output, _ = proc.communicate()
        server.thread.join(timeout=1)
        text = output.decode(errors="replace")
        log = work / "agent.log"
        if log.exists():
            text += "\n" + log.read_text(errors="replace")
        result: dict[str, object] = {
            "rc": proc.returncode,
            "ok": (
                not timed_out
                and proc.returncode == 0
                and "OK" in text
                and server.requests == 2
                and (work / "marker.txt").is_file()
                and (work / "marker.txt").read_text(errors="replace") == "footprint-ok"
            ),
            "rss_kb": peak_rss,
            "pss_kb": peak_pss,
            "error": "timeout" if timed_out else server.error,
        }
        if traced:
            result["files"] = maps | trace_files(trace, work) | {agent.artifact.resolve()}
        return result


QUOTED = re.compile(r'"(?:\\.|[^"\\])*"')


def trace_files(trace: Path, work: Path) -> set[Path]:
    files: set[Path] = set()
    if not trace.exists():
        return files
    for line in trace.read_text(errors="replace").splitlines():
        if re.search(r"= -1(?:\s|$)", line):
            continue
        for token in QUOTED.findall(line):
            try:
                raw = ast.literal_eval(token)
            except (SyntaxError, ValueError):
                continue
            if not isinstance(raw, str) or not raw.startswith("/"):
                continue
            candidate = Path(raw.removesuffix(" (deleted)"))
            try:
                resolved = candidate.resolve()
                if resolved.is_file() and not resolved.is_relative_to(work):
                    files.add(resolved)
            except (OSError, ValueError):
                pass
    return files


def source_lines(agent: Agent) -> int:
    total = 0
    for source in agent.sources:
        total += len(source.read_text(errors="replace").splitlines())
    return total


def measure(agent: Agent, runs: int) -> dict[str, object]:
    if not agent.artifact.is_file() or not os.access(agent.artifact, os.X_OK):
        return {"name": agent.name, "ok": False, "error": "release artifact missing"}
    samples = [run_agent(agent, traced=False) for _ in range(runs)]
    traced = run_agent(agent, traced=True)
    files = traced.pop("files", set())
    assert isinstance(files, set)
    loaded_bytes = 0
    for path in files:
        try:
            loaded_bytes += path.stat().st_size
        except OSError:
            pass
    errors = [str(sample["error"]) for sample in [*samples, traced] if sample["error"]]
    return {
        "name": agent.name,
        "ok": all(bool(sample["ok"]) for sample in [*samples, traced]),
        "artifact_bytes": agent.artifact.stat().st_size,
        "loaded_bytes": loaded_bytes,
        "loaded_files": len(files),
        "loaded_paths": [str(path) for path in sorted(files)],
        "source_lines": source_lines(agent),
        "peak_rss_kb": max(int(sample["rss_kb"]) for sample in samples),
        "peak_pss_kb": max(int(sample["pss_kb"]) for sample in samples),
        "samples": samples,
        "error": "; ".join(errors),
    }


def mib(value: int) -> str:
    return f"{value / (1024 * 1024):.2f}"


def print_table(results: list[dict[str, object]]) -> None:
    measured = [row for row in results if "artifact_bytes" in row]
    cold_order = sorted(measured, key=lambda item: int(item["loaded_bytes"]))
    pss_order = sorted(measured, key=lambda item: int(item["peak_pss_kb"]))
    cold_rank = {str(row["name"]): rank for rank, row in enumerate(cold_order, 1)}
    pss_rank = {str(row["name"]): rank for rank, row in enumerate(pss_order, 1)}
    print(
        "| agent | ok | cold rank | PSS rank | artifact MiB | cold closure MiB "
        "| files | RSS MiB | PSS MiB | source lines |"
    )
    print("|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|")
    ordered = cold_order + [row for row in results if "artifact_bytes" not in row]
    for row in ordered:
        if "artifact_bytes" not in row:
            print(f"| {row['name']} | no | — | — | — | — | — | — | — | — |")
            continue
        name = str(row["name"])
        print(
            f"| {name} | {'yes' if row['ok'] else 'no'} | {cold_rank[name]} | {pss_rank[name]} "
            f"| {mib(int(row['artifact_bytes']))} | {mib(int(row['loaded_bytes']))} "
            f"| {row['loaded_files']} | {int(row['peak_rss_kb']) / 1024:.2f} "
            f"| {int(row['peak_pss_kb']) / 1024:.2f} | {row['source_lines']} |"
        )
    failed = [row for row in results if not row.get("ok")]
    for row in failed:
        print(f"{row['name']}: {row.get('error') or 'workload failed'}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--agent", action="append", help="measure only this agent (repeatable)")
    parser.add_argument("--runs", type=int, default=3, help="untraced memory runs per agent")
    parser.add_argument("--json", action="store_true", help="emit JSON instead of a table")
    args = parser.parse_args()
    selected = AGENTS
    if args.agent:
        names = set(args.agent)
        selected = [agent for agent in AGENTS if agent.name in names]
        unknown = names - {agent.name for agent in selected}
        if unknown:
            parser.error(f"unknown agent(s): {', '.join(sorted(unknown))}")
    if args.runs < 1:
        parser.error("--runs must be positive")
    results = [measure(agent, args.runs) for agent in selected]
    if args.json:
        print(json.dumps(results, indent=2))
    else:
        print_table(results)
    return 0 if all(result.get("ok") for result in results) else 1


if __name__ == "__main__":
    raise SystemExit(main())
