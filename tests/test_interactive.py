import contextlib
import io
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from unittest.mock import patch

from agentfleet.runtime import ENGINES, ROOT, Runner, Session


def delta(value, finish=None):
    return ("data: " + json.dumps({"choices": [{"index": 0, "delta": value, "finish_reason": finish}]}, ensure_ascii=False) + "\n\n").encode()


def call(name, args, ident):
    return [delta({"tool_calls": [{"index": 0, "id": ident, "type": "function", "function": {"name": name, "arguments": json.dumps(args)}}]}, "tool_calls"), b"data: [DONE]\n\n"]


@contextlib.contextmanager
def provider(handler):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        def log_message(self, *a):
            pass
        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            result = handler(body)
            if isinstance(result, tuple):
                status, payload = result
                payload = json.dumps(payload).encode()
                self.send_response(status)
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
                return
            if isinstance(result, dict):
                payload = json.dumps(result).encode()
                self.send_response(200)
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
                return
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Connection", "close")
            self.end_headers()
            try:
                for piece in result:
                    if isinstance(piece, float):
                        time.sleep(piece)
                    elif callable(piece):
                        piece()
                    else:
                        self.wfile.write(piece)
                        self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError):
                pass
            self.close_connection = True
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        yield f"http://127.0.0.1:{server.server_port}/chat"
    finally:
        server.shutdown()
        server.server_close()
        thread.join()


class SessionTests(unittest.TestCase):
    def test_resume_branch_export_and_permissions(self):
        with tempfile.TemporaryDirectory() as tmp:
            s = Session(tmp, path=Path(tmp) / "session.json")
            s.append({"role": "system", "content": "system"})
            s.append({"role": "user", "content": "first"})
            branch = s.append({"role": "assistant", "content": "first answer"})
            s.append({"role": "user", "content": "old future"})
            s.branch(branch)
            s.append({"role": "user", "content": "new future"})
            loaded = Session.load(s.path)
            self.assertNotIn("old future", json.dumps(loaded.context()))
            self.assertEqual(len(loaded.nodes), 5)
            self.assertEqual(s.path.stat().st_mode & 0o777, 0o600)
            loaded.export(Path(tmp) / "out.html")
            with self.assertRaises(FileExistsError):
                loaded.export(Path(tmp) / "out.html")

    def test_repair_and_no_mid_tool_branch(self):
        with tempfile.TemporaryDirectory() as tmp:
            s = Session(tmp, path=Path(tmp) / "s.json")
            ident = s.append({"role": "assistant", "content": "", "tool_calls": [{"id": "x", "function": {"name": "bash", "arguments": "{}"}}]})
            s.repair()
            with self.assertRaises(ValueError):
                s.branch(ident)
            self.assertFalse(s.unresolved())

    def test_compaction_preserves_tool_groups_and_original_evidence(self):
        with tempfile.TemporaryDirectory() as tmp:
            s = Session(tmp, path=Path(tmp) / "s.json")
            s.append({"role": "system", "content": "system"})
            for i in range(4):
                s.append({"role": "user", "content": str(i) + "x" * 2000})
                s.append({"role": "assistant", "content": "done"})
            original = len(s.nodes)
            events = []
            def summarize(request):
                self.assertFalse(request["stream"])
                return {"choices": [{"message": {"content": "Earlier tasks completed."}}], "usage": {"total_tokens": 5}}
            with provider(summarize) as url:
                r = Runner(s, events.append, url=url, key="test", context_bytes=100)
                r.compact()
            self.assertEqual(len(s.nodes), original + 1)
            self.assertEqual(s.context()[0]["role"], "system")
            self.assertEqual(s.context()[-1]["content"], "done")
            self.assertFalse(s.unresolved())
            self.assertEqual(events[-1]["type"], "compaction_end")

    def test_sse_multiline_utf8_and_truncation(self):
        with tempfile.TemporaryDirectory() as tmp:
            s = Session(tmp, path=Path(tmp) / "s.json")
            events = []
            r = Runner(s, events.append)
            stream = io.BytesIO(b'data: {"choices":[\r\ndata: {"delta":{"content":"h\xc3\xa9llo"},"finish_reason":null}]}\r\n\r\n' + delta({}, "stop") + b"data: [DONE]\n\n")
            r.response(stream, lambda b: None)
            self.assertEqual(s.context()[-1]["content"], "héllo")
            before = len(s.nodes)
            with self.assertRaises(ValueError):
                r.response(io.BytesIO(delta({"content": "partial"})), lambda b: None)
            self.assertEqual(len(s.nodes), before)


class NativeIntegrationTests(unittest.TestCase):
    def test_all_engines_stream_execute_tools_and_resume(self):
        engines = os.environ.get("TEST_ENGINES", ",".join(ENGINES)).split(",")
        for engine in engines:
            with self.subTest(engine=engine), tempfile.TemporaryDirectory() as tmp:
                cwd = Path(tmp)
                (cwd / "input.txt").write_text("evidence" * 800)
                requests, observed = [], []
                response_done = threading.Event()
                early_text, early_tool = [], []
                def receive(event):
                    observed.append(event)
                    if event["type"] == "text_delta" and "EARLY" in event["delta"]:
                        early_text.append(not response_done.is_set())
                    if event["type"] == "tool_output" and "TOOL_EARLY" in event["delta"]:
                        early_tool.append(not (cwd / "finished").exists())
                def serve(req):
                    requests.append(req)
                    messages = req["messages"]
                    if messages[-1]["role"] == "user" and messages[-1]["content"] == "second task":
                        return [delta({"content": "resumed"}, "stop"), b"data: [DONE]\n\n"]
                    count = sum(m["role"] == "tool" for m in messages)
                    if count == 0:
                        return call("read", {"path": "input.txt"}, "read1")
                    if count == 1:
                        return call("write", {"path": "edited.txt", "content": "before"}, "write1")
                    if count == 2:
                        return call("edit", {"path": "edited.txt", "old_string": "before", "new_string": "after"}, "edit1")
                    if count == 3:
                        return call("bash", {"cmd": "printf TOOL_EARLY; printf TOOL_ERR >&2; sleep 0.5; printf done > finished; test \"$(cat edited.txt)\" = after"}, "bash1")
                    if count == 4:
                        return [delta({"reasoning": "Thinking"}), *[bytes([b]) for b in delta({"content": "EARLY hé"})], .4, response_done.set, delta({"content": "llo"}, "stop"), b'data: {"choices":[],"usage":{"prompt_tokens":10,"completion_tokens":5,"total_tokens":15}}\n\n', b"data: [DONE]\n\n"]
                    raise AssertionError(count)
                session = Session(cwd, engine, "local-test", cwd / "s.json")
                with provider(serve) as url:
                    runner = Runner(session, receive, url=url, key="test")
                    self.assertEqual(runner.run("perform task"), 0, observed[-5:])
                    self.assertEqual([e for e in observed if e["type"] == "error"], [])
                    self.assertEqual(len(session.context()), 11, session.context())
                    self.assertEqual((cwd / "edited.txt").read_text(), "after")
                    self.assertEqual(early_text, [True])
                    self.assertEqual(early_tool, [True])
                    self.assertIn("TOOL_ERR", "".join(e.get("delta", "") for e in observed if e["type"] == "tool_output"))
                    self.assertEqual(len(next(m for m in requests[-1]["messages"] if m.get("tool_call_id") == "read1")["content"]), 6400, [(m["role"], m.get("tool_call_id"), len(m.get("content") or "")) for m in requests[-1]["messages"]])
                    loaded = Session.load(session.path)
                    resumed = Runner(loaded, receive, url=url, key="test")
                    self.assertEqual(resumed.run("second task"), 0)
                    self.assertIn("EARLY héllo", json.dumps(requests[-1], ensure_ascii=False))
                    self.assertTrue(any(e["type"] == "usage" for e in observed))
                print("PASS", engine, "live text, shell stdout/stderr, read/write/edit, full context, resume", flush=True)

    def test_steering_and_follow_up(self):
        with tempfile.TemporaryDirectory() as tmp:
            messages = []
            runner = None
            def receive(e):
                if e["type"] == "tool_start":
                    runner.steer("steering instruction")
                    runner.follow_up("follow-up instruction")
            def serve(req):
                messages.append(req["messages"])
                if len(messages) == 1:
                    return call("bash", {"cmd": "sleep .1"}, "b")
                return [delta({"content": "done"}, "stop"), b"data: [DONE]\n\n"]
            with provider(serve) as url:
                runner = Runner(Session(tmp, "c", path=Path(tmp) / "s.json"), receive, url=url, key="test")
                self.assertEqual(runner.run("first"), 0)
            self.assertEqual(len(messages), 3)
            self.assertEqual(messages[1][-1]["content"], "steering instruction")
            self.assertEqual(messages[2][-1]["content"], "follow-up instruction")

    def test_cancel_kills_tool_tree_and_repairs_session(self):
        with tempfile.TemporaryDirectory() as tmp:
            runner = None
            events = []
            def receive(e):
                events.append(e)
                if e["type"] == "tool_output":
                    runner.cancel()
            def serve(req):
                return call("bash", {"cmd": "printf started; sleep 3; touch escaped"}, "b")
            s = Session(tmp, "c", path=Path(tmp) / "s.json")
            with provider(serve) as url:
                runner = Runner(s, receive, url=url, key="test")
                start = time.monotonic()
                self.assertNotEqual(runner.run("first"), 0)
                self.assertLess(time.monotonic() - start, 2.5)
            self.assertFalse(s.unresolved())
            time.sleep(3)
            self.assertFalse((Path(tmp) / "escaped").exists())

class InterfaceTests(unittest.TestCase):
    def test_terminal_preserves_chunks_and_help(self):
        import pty
        import select
        import signal
        master, slave = pty.openpty()
        output = b""
        def serve(req):
            return [delta({"content": "LONG_FIRST"}), .3, delta({"content": "_SECOND"}, "stop"), b"data: [DONE]\n\n"]
        with tempfile.TemporaryDirectory() as tmp, provider(serve) as url:
            env = dict(os.environ, OPENROUTER_API_KEY="test", OPENROUTER_URL=url, AGENTFLEET_HOME=tmp)
            p = subprocess.Popen([str(ROOT / "bin/agent"), "--no-local-env", "--agent", "c", "-C", tmp], stdin=slave, stdout=slave, stderr=slave, env=env, start_new_session=True)
            os.close(slave)
            def until(token):
                nonlocal output
                end = time.monotonic() + 12
                while token not in output and time.monotonic() < end:
                    if select.select([master], [], [], .1)[0]:
                        output += os.read(master, 65536)
                self.assertIn(token, output)
            try:
                until(b"agent> ")
                os.write(master, b"hello\n")
                until(b"_SECOND")
                self.assertIn(b"LONG_FIRST_SECOND", output)
                until(b"exit 0")
                os.write(master, b"/help \n")
                until(b"/model ID")
                self.assertNotIn(b"unknown command", output)
                os.write(master, b"/quit\n")
                self.assertEqual(p.wait(timeout=5), 0)
            finally:
                if p.poll() is None:
                    os.killpg(p.pid, signal.SIGKILL)
                    p.wait()
                os.close(master)

    def test_rpc_json_framing_and_model_controls(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = dict(os.environ, AGENTFLEET_HOME=tmp)
            commands = [dict(id=1, command="model", text="example/model"), dict(id=2, command="thinking", text="high"), dict(id=3, command="state")]
            result = subprocess.run([str(ROOT / "bin/agent"), "--no-local-env", "--mode", "rpc", "-C", tmp], input="".join(json.dumps(c) + "\n" for c in commands), text=True, capture_output=True, env=env, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)
            rows = [json.loads(line) for line in result.stdout.splitlines()]
            self.assertEqual([r["id"] for r in rows], [1, 2, 3])
            self.assertEqual(rows[-1]["result"]["model"], "example/model")
            self.assertEqual(rows[-1]["result"]["reasoning"], "high")

    def test_repository_key_precedence(self):
        from agentfleet.__main__ import load_local_env
        with tempfile.TemporaryDirectory() as tmp, patch("agentfleet.__main__.ROOT", Path(tmp)), patch.dict(os.environ, {"OPENROUTER_API_KEY": "stale"}):
            (Path(tmp) / ".env.openrouter").write_text("OPENROUTER_API_KEY='configured'\n")
            load_local_env()
            self.assertEqual(os.environ["OPENROUTER_API_KEY"], "configured")

    def test_cancel_during_provider_wait(self):
        with tempfile.TemporaryDirectory() as tmp:
            started = threading.Event()
            events = []
            def serve(req):
                started.set()
                return [b": heartbeat\n\n", 4.0, delta({"content": "late"}, "stop"), b"data: [DONE]\n\n"]
            with provider(serve) as url:
                runner = Runner(Session(tmp, "c", path=Path(tmp) / "s.json"), events.append, url=url, key="test")
                worker = threading.Thread(target=runner.run, args=("work",))
                worker.start()
                self.assertTrue(started.wait(5))
                time.sleep(.15)
                runner.cancel()
                worker.join(timeout=2)
                self.assertFalse(worker.is_alive())
                self.assertFalse(any(e["type"] == "message_end" for e in events))


class RecoveryTests(unittest.TestCase):
    def test_retry_http_error_and_truncated_stream_without_committing_partial(self):
        with tempfile.TemporaryDirectory() as tmp:
            requests, events = [], []
            def serve(req):
                requests.append(req)
                if len(requests) == 1:
                    return (429, {"error": {"code": 429, "message": "retry test"}})
                if len(requests) == 2:
                    return [delta({"content": "partial"})]
                return [delta({"content": "complete"}, "stop"), b"data: [DONE]\n\n"]
            s = Session(tmp, "c", path=Path(tmp) / "s.json")
            with provider(serve) as url:
                runner = Runner(s, events.append, url=url, key="test")
                self.assertEqual(runner.run("work"), 0)
            self.assertEqual(len(requests), 3)
            self.assertEqual([m["content"] for m in s.context() if m["role"] == "assistant"], ["complete"])
            self.assertTrue(any(e["type"] == "retry" and e["status"] == 429 for e in events))

    def test_cancel_before_provider_headers(self):
        with tempfile.TemporaryDirectory() as tmp:
            started = threading.Event()
            def serve(req):
                started.set()
                time.sleep(2)
                return [delta({"content": "late"}, "stop"), b"data: [DONE]\n\n"]
            with provider(serve) as url:
                runner = Runner(Session(tmp, "c", path=Path(tmp) / "s.json"), url=url, key="test")
                worker = threading.Thread(target=runner.run, args=("work",))
                worker.start()
                self.assertTrue(started.wait(5))
                runner.cancel()
                worker.join(timeout=1.5)
                self.assertFalse(worker.is_alive())


if __name__ == "__main__":
    unittest.main()
