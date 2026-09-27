"""Exercise the installed upstream CLI against a local streaming provider."""
import json
import os
import subprocess
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

from live import MODEL, command
from pi_baseline import PiBaseline
from report_data import pi_summary


class PiBaselineTests(unittest.TestCase):
    def test_report_excludes_failed_task_timings_but_counts_failures(self):
        with tempfile.TemporaryDirectory() as tmp:
            evidence = Path(tmp)
            (evidence / 'live').mkdir()
            rows = [dict(agent='pi', n=1, mode='relay', verified=1, wall_seconds=10,
                         peak_agent_pss_kib=2048, peak_tool_pss_kib=1024,
                         requests=2, prompt_tokens=100, completion_tokens=20),
                    dict(agent='pi', n=1, mode='relay', verified=0, wall_seconds=.1)]
            (evidence / 'live/results.jsonl').write_text('\n'.join(json.dumps(r) for r in rows))
            summary = pi_summary(evidence)
            self.assertEqual(summary['tasks'], 2)
            self.assertEqual(summary['verified'], 1)
            self.assertEqual(summary['solo']['pi']['trials'], 2)
            self.assertEqual(summary['solo']['pi']['median_s'], 10)
            self.assertEqual(summary['solo']['pi']['peak_agent_pss_mib'], 2)

    def test_fleet_is_not_emulated(self):
        with self.assertRaises(ValueError):
            command(PiBaseline(), Path('/tmp'), 4)

    @unittest.skipUnless(PiBaseline.artifact.exists(), 'Install pinned Pi with npm ci first')
    def test_real_cli_streams_executes_tools_and_isolates_configuration(self):
        requests = []
        actions = [('read', {'path': 'input.txt'}),
                   ('write', {'path': 'output.txt', 'content': 'pi-baseline-ok'}),
                   ('bash', {'command': 'cat output.txt'})]

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args): pass

            def do_POST(self):
                request = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
                requests.append(request)
                i = len(requests) - 1
                if i < len(actions):
                    name, arguments = actions[i]
                    delta = {'role': 'assistant', 'tool_calls': [
                        {'index': 0, 'id': f'call_{i}', 'type': 'function',
                         'function': {'name': name, 'arguments': json.dumps(arguments)}}]}
                    finish = 'tool_calls'
                else:
                    delta = {'role': 'assistant', 'content': 'Verified'}
                    finish = 'stop'
                events = [{'id': f'test-{i}', 'choices': [{'index': 0, 'delta': delta, 'finish_reason': None}]},
                          {'choices': [{'index': 0, 'delta': {}, 'finish_reason': finish}],
                           'usage': {'prompt_tokens': 20, 'completion_tokens': 5}}]
                payload = ''.join('data: '+json.dumps(e)+'\n\n' for e in events)+'data: [DONE]\n\n'
                raw = payload.encode()
                self.send_response(200)
                self.send_header('Content-Type', 'text/event-stream')
                self.send_header('Content-Length', str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

        server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            with tempfile.TemporaryDirectory() as tmp:
                directory = Path(tmp)
                work = directory / 'work'
                work.mkdir()
                (work / 'input.txt').write_text('input-marker')
                (work / 'AGENTS.md').write_text('MUST-NOT-LOAD-THIS-CONTEXT')
                env = dict(os.environ, OPENROUTER_API_KEY='local-test-secret',
                           OPENROUTER_URL=f'http://127.0.0.1:{server.server_port}/v1/chat/completions')
                agent = PiBaseline()
                agent.prepare(directory, env, MODEL)
                config = (directory / 'pi-config/models.json').read_text()
                self.assertNotIn('local-test-secret', config)
                result = subprocess.run(agent.command(MODEL, 'Read input, write output, then check it.'),
                                        cwd=work, env=env, capture_output=True, text=True, timeout=30)
                self.assertEqual(result.returncode, 0, result.stdout+result.stderr)
                self.assertEqual((work / 'output.txt').read_text(), 'pi-baseline-ok')
                self.assertEqual(len(requests), 4)
                self.assertTrue(all(r['stream'] and r['model'] == MODEL for r in requests))
                self.assertEqual({t['function']['name'] for t in requests[0]['tools']},
                                 {'read', 'write', 'edit', 'bash'})
                self.assertNotIn('MUST-NOT-LOAD-THIS-CONTEXT', json.dumps(requests))
                results = [m for m in requests[-1]['messages'] if m['role'] == 'tool']
                self.assertEqual(len(results), 3)
                self.assertIn('input-marker', json.dumps(results[0]))
                self.assertIn('pi-baseline-ok', json.dumps(results[-1]))
                self.assertEqual(agent.provenance()['version'], '0.87.1')
        finally:
            server.shutdown()
            server.server_close()


if __name__ == '__main__':
    unittest.main()
