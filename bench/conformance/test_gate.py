"""Regression tests for false-green measurement gates; no model calls."""
import json
from pathlib import Path
import subprocess
import tempfile
import unittest

B = Path(__file__).resolve().parent


class GateTests(unittest.TestCase):
    def compare(self, reference, candidate):
        with tempfile.TemporaryDirectory() as tmp:
            dirs = [Path(tmp) / name for name in ('ref', 'candidate')]
            for directory, requests in zip(dirs, (reference, candidate)):
                directory.mkdir()
                for i, request in enumerate(requests):
                    (directory / f'req-{i:02}.json').write_text(json.dumps(request))
            return subprocess.run(['python3', str(B / 'diff.py'), *map(str, dirs)],
                                  capture_output=True, text=True)

    def requests(self, content='hello', argument='{}'):
        return [{'model': 'test', 'tools': [], 'messages': [
            {'role': 'system', 'content': 'system'},
            {'role': 'assistant', 'content': content, 'tool_calls': [
                {'function': {'name': 'write', 'arguments': argument}}]},
        ]} for _ in range(15)]

    def test_matching_complete_capture(self):
        self.assertEqual(self.compare(self.requests(), self.requests()).returncode, 0)

    def test_empty_and_incomplete_captures_fail(self):
        for count in (0, 1, 14):
            with self.subTest(count=count):
                result = self.compare(self.requests()[:count], self.requests()[:count])
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('CONFORMANCE FAIL', result.stderr)

    def test_utf8_byte_difference_is_visible(self):
        self.assertNotEqual(self.compare(self.requests('a'), self.requests('é')).returncode, 0)

    def test_tool_arguments_count_toward_budget(self):
        requests = self.requests(argument='x' * 120001)
        self.assertNotEqual(self.compare(requests, requests).returncode, 0)

    def test_agent_failure_propagates(self):
        result = subprocess.run(['bash', str(B / 'check.sh'), 'gate-selftest', '/bin/false'],
                                capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)

    def test_no_requests_is_not_success(self):
        result = subprocess.run(['bash', str(B / 'check.sh'), 'gate-selftest', '/bin/true'],
                                capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)


if __name__ == '__main__':
    unittest.main()
