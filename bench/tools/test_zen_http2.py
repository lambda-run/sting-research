"""Real TLS/HTTP2 regression: return from connect, reuse two streams, close.

No provider or API key needed. Build agent-zen first; ZEN_TEST_BINARY can select
an ASAN or pre-fix binary. The tiny peer implements only this test's frames.
"""
import json
import os
from pathlib import Path
import socket
import ssl
import subprocess
import tempfile
import threading
import unittest

BINARY = Path(os.environ.get('ZEN_TEST_BINARY', Path(__file__).resolve().parents[1] / 'agent-zen/build/agent-zen'))


def read_exact(conn, count):
    data = b''
    while len(data) < count:
        chunk = conn.recv(count - len(data))
        if not chunk:
            raise EOFError('client closed the connection prematurely')
        data += chunk
    return data


def frame(kind, flags, stream, data=b''):
    return len(data).to_bytes(3, 'big') + bytes([kind, flags]) + stream.to_bytes(4, 'big') + data


class Http2LifetimeTest(unittest.TestCase):
    def test_plain_connection_survives_connect_and_two_turns(self):
        self.exercise(False)

    def test_streamed_tools_survive_frame_boundaries(self):
        self.exercise(True)

    def test_interactive_stream_shows_tool_progress(self):
        self.exercise(True, interactive=True)

    def test_content_reaches_stdout_before_response_finishes(self):
        self.exercise(True, interactive=True, incremental=True)

    def test_progress_appears_while_model_response_is_blocked(self):
        self.exercise(True, interactive=True, heartbeat=True)

    def test_shell_output_appears_before_command_finishes(self):
        self.exercise(True, interactive=True, tool_stream=True)

    def exercise(self, stream, interactive=False, incremental=False, heartbeat=False, tool_stream=False):
        self.assertTrue(BINARY.is_file(), 'build agent-zen first')
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cert, key = root / 'cert.pem', root / 'key.pem'
            subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes',
                            '-keyout', str(key), '-out', str(cert), '-days', '1',
                            '-subj', '/CN=localhost', '-addext', 'subjectAltName=DNS:localhost'],
                           check=True, capture_output=True)
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            ctx.load_cert_chain(cert, key)
            ctx.set_alpn_protocols(['h2'])
            errors, requests, streams = [], [], []
            first_delta_seen = threading.Event()
            progress_seen = threading.Event()
            with socket.socket() as listener:
                listener.bind(('127.0.0.1', 0))
                listener.listen(1)
                listener.settimeout(10)

                def serve():
                    try:
                        raw, _ = listener.accept()
                        raw.settimeout(10)
                        with ctx.wrap_socket(raw, server_side=True) as conn:
                            self.assertEqual(conn.selected_alpn_protocol(), 'h2')
                            self.assertEqual(read_exact(conn, 24), b'PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n')
                            conn.sendall(frame(4, 0, 0))
                            bodies = {}
                            while len(requests) < 2:
                                h = read_exact(conn, 9)
                                n, kind, flags, sid = int.from_bytes(h[:3], 'big'), h[3], h[4], int.from_bytes(h[5:], 'big')
                                data = read_exact(conn, n)
                                if kind == 4 and not flags & 1:
                                    conn.sendall(frame(4, 1, 0))
                                if kind == 0:
                                    bodies[sid] = bodies.get(sid, b'') + data
                                if kind in (0, 1) and flags & 1:
                                    requests.append(json.loads(bodies[sid]))
                                    streams.append(sid)
                                    message = {'role': 'assistant', 'content': 'done'}
                                    if len(requests) == 1:
                                        message = {'role': 'assistant', 'content': None, 'tool_calls': [
                                            {'id': 'call_write', 'type': 'function', 'function': {
                                                'name': 'write', 'arguments': json.dumps({'path': 'marker.txt', 'content': 'persisted'})}}]}
                                    if tool_stream and len(requests) == 1:
                                        message['tool_calls'][0]['function'] = {'name': 'bash', 'arguments': json.dumps({
                                            'cmd': "printf tool-early; i=0; while [ ! -f release-tool ] && [ $i -lt 200 ]; do sleep 0.01; i=$((i+1)); done; [ -f release-tool ] || exit 99; printf persisted > marker.txt"})}
                                    finish = 'tool_calls' if len(requests) == 1 else 'stop'
                                    if stream:
                                        if 'tool_calls' in message:
                                            message['tool_calls'][0]['index'] = 0
                                        payload = ('data: ' + json.dumps({'choices': [{'delta': message, 'finish_reason': finish}]}) + '\n\ndata: [DONE]\n\n').encode()
                                    else:
                                        payload = json.dumps({'choices': [{'message': message, 'finish_reason': finish}]}).encode()
                                    # HPACK indexed :status=200, followed by response body.
                                    conn.sendall(frame(1, 4, sid, b'\x88'))
                                    if heartbeat and len(requests) == 2:
                                        # Empty content is not visible progress and must not reset the timer.
                                        for _ in range(32):
                                            conn.sendall(frame(0, 0, sid, b'data: {"choices":[{"delta":{"content":""}}]}\n\n'))
                                            if progress_seen.wait(.25):
                                                break
                                        if not progress_seen.is_set():
                                            errors.append('empty deltas suppressed progress status')
                                    if incremental and len(requests) == 2:
                                        first = b'data: {"choices":[{"delta":{"content":"first-chunk "},"finish_reason":null}]}\n\n'
                                        conn.sendall(frame(0, 0, sid, first))
                                        if not first_delta_seen.wait(3):
                                            errors.append('stdout did not receive the delta before completion')
                                    # Split inside SSE/JSON text and between closing newlines.
                                    for part in (payload[:7], payload[7:-1]):
                                        conn.sendall(frame(0, 0, sid, part))
                                    conn.sendall(frame(0, 1, sid, payload[-1:]))
                            # Let the client close its live TLS connection itself.
                            while conn.recv(8192):
                                pass
                    except Exception as exc:
                        errors.append(exc)

                thread = threading.Thread(target=serve, daemon=True)
                thread.start()
                env = dict(os.environ, OPENROUTER_API_KEY='local-test',
                           OPENROUTER_URL=f'https://localhost:{listener.getsockname()[1]}/chat',
                           SSL_CERT_FILE=str(cert), ZEN_HTTP2='1')
                for name in ('BAI_API_KEY', 'BAI_URL', 'OPENAI_API_KEY', 'OPENAI_URL', 'HTTP_TRACE'):
                    env.pop(name, None)
                command = [str(BINARY.resolve()), *(['--stream'] if stream else []), '-C', tmp]
                if not interactive:
                    command.append('write a marker')
                if incremental or heartbeat or tool_stream:
                    chunks, diagnostics = [], []
                    proc = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                            stderr=subprocess.PIPE, env=env)
                    def observe_stdout():
                        while True:
                            chunk = os.read(proc.stdout.fileno(), 4096)
                            if not chunk:
                                break
                            chunks.append(chunk)
                            if b'first-chunk' in b''.join(chunks):
                                first_delta_seen.set()
                    def observe_stderr():
                        while True:
                            chunk = os.read(proc.stderr.fileno(), 4096)
                            if not chunk:
                                break
                            diagnostics.append(chunk)
                            combined = b''.join(diagnostics)
                            if b'[progress] waiting for model' in combined:
                                progress_seen.set()
                            if b'tool-early' in combined and b'[tool] bash returned' not in combined:
                                # Match actual output after the tool-start diagnostic, not its JSON argument.
                                if b'\ntool-early' in combined:
                                    (root / 'release-tool').write_text('seen')
                    stderr_reader = threading.Thread(target=observe_stderr)
                    stderr_reader.start()
                    reader = threading.Thread(target=observe_stdout)
                    reader.start()
                    try:
                        proc.stdin.write(b'write a marker\n/quit\n')
                        proc.stdin.close()
                        proc.wait(timeout=20)
                    finally:
                        if proc.poll() is None:
                            proc.kill(); proc.wait()
                        reader.join(5)
                        stderr_reader.join(5)
                    result = subprocess.CompletedProcess(command, proc.returncode,
                        b''.join(chunks).decode(), b''.join(diagnostics).decode())
                    proc.stdout.close(); proc.stderr.close()
                    if incremental:
                        self.assertTrue(first_delta_seen.is_set())
                    if heartbeat:
                        self.assertTrue(progress_seen.is_set())
                    if tool_stream:
                        self.assertTrue((root / "release-tool").exists())
                else:
                    result = subprocess.run(command, input='write a marker\n/quit\n' if interactive else None,
                                            env=env, capture_output=True, text=True, timeout=20)
                thread.join(12)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertFalse(thread.is_alive(), 'peer did not finish')
                self.assertEqual(errors, [])
                self.assertEqual(streams, [1, 3], 'both turns must reuse the same connection')
                self.assertEqual((root / 'marker.txt').read_text(), 'persisted')
                self.assertTrue(any(m['role'] == 'tool' and m.get('tool_call_id') == 'call_write'
                                    for m in requests[1]['messages']))
                if interactive:
                    self.assertIn('streamed to stdout', requests[0]['messages'][0]['content'])
                    self.assertIn('[transport] h2', result.stderr)
                    self.assertIn('[model] turn 1', result.stderr)
                    tool = 'bash' if tool_stream else 'write'
                    self.assertIn(f'[tool] {tool} {{', result.stderr)
                    self.assertIn(f'[tool] {tool} returned', result.stderr)
                    self.assertIn('done', result.stdout)
                else:
                    self.assertIn('[transport] h2', (root / 'agent.log').read_text())
                    self.assertNotIn('[tool]', result.stderr)


if __name__ == '__main__':
    unittest.main()
