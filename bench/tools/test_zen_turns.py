"""Exercise native Zen turn budgets and interactive continuation without a model."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

BINARY = Path(os.environ.get('ZEN_TEST_BINARY', Path(__file__).resolve().parents[1] / 'agent-zen/build/agent-zen'))


class TurnLimitTests(unittest.TestCase):
    def exercise(self, *, tools, flags=(), inputs=None, variables=None, fleet=False):
        requests = []

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_POST(self):
                request = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
                requests.append(request)
                number = len(requests)
                delta = {'role': 'assistant', 'content': 'done'}
                finish = 'stop'
                if number <= tools:
                    delta = {'role': 'assistant', 'tool_calls': [{
                        'index': 0, 'id': f'call_{number}', 'type': 'function',
                        'function': {'name': 'write', 'arguments': json.dumps({'path': 'marker', 'content': str(number)})},
                    }]}
                    finish = 'tool_calls'
                if request.get('stream'):
                    payload = ('data: ' + json.dumps({'choices': [{'index': 0, 'delta': delta, 'finish_reason': finish}]}) + '\n\ndata: [DONE]\n\n').encode()
                else:
                    message = dict(delta)
                    for call in message.get('tool_calls', []):
                        call.pop('index', None)
                    payload = json.dumps({'choices': [{'message': message, 'finish_reason': finish}]}).encode()
                self.send_response(200)
                self.send_header('Content-Type', 'text/event-stream' if request.get('stream') else 'application/json')
                self.send_header('Content-Length', str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

        with tempfile.TemporaryDirectory() as tmp:
            server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
            thread = threading.Thread(target=server.serve_forever)
            thread.start()
            env = dict(os.environ)
            for key in ('OPENAI_API_KEY', 'OPENAI_URL', 'BAI_API_KEY', 'BAI_URL', 'TURNS'):
                env.pop(key, None)
            env.update(OPENROUTER_API_KEY='offline', OPENROUTER_URL=f'http://127.0.0.1:{server.server_port}', ZEN_HTTP2='0')
            env.update(variables or {})
            command = [str(BINARY), '-C', tmp, *flags]
            if fleet:
                command.extend(['--fleet', '2'])
            if inputs is None:
                command.append('write markers')
            try:
                result = subprocess.run(command, input=inputs, env=env, capture_output=True, text=True, timeout=20)
                artifacts = {str(p.relative_to(tmp)): p.read_text() for p in Path(tmp).rglob('*') if p.is_file()}
                return result, requests, artifacts
            finally:
                server.shutdown()
                server.server_close()
                thread.join()

    def test_default_batch_limit_remains_twenty(self):
        result, requests, files = self.exercise(tools=30)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertEqual(len(requests), 20)
        self.assertEqual(files['marker'], '20')
        self.assertIn('turn limit', files['agent.log'])

    def test_cli_can_run_beyond_twenty(self):
        result, requests, _ = self.exercise(tools=21, flags=['--turns', '22'])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(requests), 22)
        self.assertIn('done', result.stdout)

    def test_environment_and_cli_precedence(self):
        for flags, expected in [([], 2), (['--turns', '3'], 3)]:
            with self.subTest(flags=flags):
                result, requests, _ = self.exercise(tools=10, flags=flags, variables={'TURNS': '2'})
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertEqual(len(requests), expected)

    def test_limit_returns_to_prompt_and_continue_retains_history(self):
        result, requests, _ = self.exercise(tools=1, flags=['--turns', '1'], inputs='start\ncontinue\n/quit\n')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(requests), 2)
        self.assertEqual(result.stdout.count('agent-zen> '), 3)
        self.assertIn('turn limit reached (1)', result.stderr)
        self.assertIn('conversation retained', result.stderr)
        messages = requests[1]['messages']
        self.assertEqual(messages[-1]['content'], 'continue')
        self.assertTrue(any(m.get('tool_call_id') == 'call_1' for m in messages))
        self.assertTrue(any(m.get('role') == 'user' and m.get('content') == 'start' for m in messages))

    def test_quit_after_limit_preserves_failure_status(self):
        result, requests, _ = self.exercise(tools=10, flags=['--turns', '1'], inputs='start\n/quit\n')
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertEqual(len(requests), 1)
        self.assertEqual(result.stdout.count('agent-zen> '), 2)

    def test_fleet_inherits_budget(self):
        result, requests, files = self.exercise(tools=10, flags=['--turns', '1'], fleet=True)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertEqual(len(requests), 2)
        self.assertEqual(files['a1/exit'].strip(), '1')
        self.assertEqual(files['a2/exit'].strip(), '1')

    def test_zero_rejected_before_any_request(self):
        for flags, variables in [(['--turns', '0'], {}), ([], {'TURNS': '0'})]:
            with self.subTest(flags=flags):
                result, requests, _ = self.exercise(tools=0, flags=flags, variables=variables)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('--turns must be greater than zero', result.stderr)
                self.assertEqual(requests, [])


if __name__ == '__main__':
    unittest.main()
