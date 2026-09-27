"""Check the measurement relay against fragmented SSE and provider errors."""
import http.client
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
from live import Relay, MODEL, memory
import live

class Response:
    def __init__(self, chunks, status=200):
        self.chunks=iter(chunks); self.status=status
    def getheader(self, name, default=None):
        return {'Content-Type':'text/event-stream','Retry-After':'2'}.get(name,default)
    def read1(self, count): return next(self.chunks,b'')

class Connection:
    response=None
    def __init__(self,*a,**kw): pass
    def request(self,*a,**kw): pass
    def getresponse(self): return self.response
    def close(self): pass

class RelayTests(unittest.TestCase):
    def exercise(self,response):
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ,{'OPENROUTER_API_KEY':'test-secret'}), patch('live.http.client.HTTPSConnection',Connection):
            Connection.response=response
            path=Path(tmp)/'requests.jsonl'; relay=Relay(path)
            c=http.client.HTTPConnection('127.0.0.1',relay.server.server_port,timeout=5)
            c.request('POST','/',json.dumps({'model':MODEL,'stream':True,'messages':[]}),{'Content-Type':'application/json'})
            result=c.getresponse()
            self.assertEqual(result.getheader('Transfer-Encoding'),'chunked')
            self.assertEqual(result.getheader('Retry-After'),'2')
            status=result.status; payload=result.read(); c.close(); relay.close()
            text=path.read_text(); self.assertNotIn('test-secret',text)
            return status,payload,json.loads(text)
    def test_agent_memory_excludes_compiler_descendants(self):
        records = {'/proc/100/task/100/children': '101',
                   '/proc/100/smaps_rollup': 'Rss: 10 kB\nPss: 5 kB',
                   '/proc/101/smaps_rollup': 'Rss: 2000 kB\nPss: 1000 kB',
                   '/proc/102/smaps_rollup': 'Rss: 80000 kB\nPss: 70000 kB',
                   '/proc/103/smaps_rollup': 'Rss: 6000 kB\nPss: 4000 kB'}
        with patch('live.descendants', return_value={100,101,102,103}), patch.object(Path, 'read_text', lambda p: records[str(p)]):
            self.assertEqual(memory(100), (88010,75005,1000,74000))

    def test_fragmented_sse_usage_after_finish(self):
        raw=(b'data: {"id":"gen-test","choices":[{"delta":{"tool_calls":[{"index":0}]},"finish_reason":"tool_calls"}]}\n\n'
             b'data: {"choices":[],"usage":{"prompt_tokens":123,"completion_tokens":7,"cost":0}}\n\ndata: [DONE]\n\n')
        status,payload,row=self.exercise(Response([raw[:9],raw[9:151],raw[151:]]))
        self.assertEqual(payload,raw); self.assertEqual(status,200)
        self.assertEqual(row['usage']['prompt_tokens'],123)
        self.assertEqual(row['usage']['completion_tokens'],7)
        self.assertEqual(row['generation_id'],'gen-test')
        self.assertIn('first_delta_seconds',row)
    def test_rate_limit_preserved_and_recorded(self):
        raw=b'{"error":{"code":429,"message":"rate limited"}}'
        status,payload,row=self.exercise(Response([raw],429))
        self.assertEqual(status,429); self.assertEqual(payload,raw)
        self.assertEqual(row['provider_error']['code'],429)
        self.assertEqual(row['retry_after'],'2')
        self.assertNotIn('usage',row)
class JobExitTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.output = Path(directory.name)
        self.agent = object()

    def save_result(self, label, **fields):
        row = {'label': label, 'n': 1, 'verified': 1, 'http_429': 0}
        row.update(fields)
        path = self.output / label / 'result.json'
        path.parent.mkdir(parents=True)
        path.write_text(json.dumps(row))

    def test_failed_run_is_nonzero(self):
        with patch.object(live, 'run', return_value={'verified': 0, 'n': 1, 'http_429': 0}) as run:
            status = live.run_jobs([(self.agent, 1, 'relay', 'solo-zen-1')], self.output)
        self.assertEqual(status, 1)
        run.assert_called_once_with(self.agent, 1, 'relay', 'solo-zen-1', self.output)

    def test_empty_cpu_file_after_timeout_does_not_abort_recording(self):
        path=self.output/'time.txt'
        path.write_text('')
        self.assertEqual(live.cpu_usage(path),{})
        path.write_text('0.25 0.10 2048\n')
        self.assertEqual(live.cpu_usage(path),dict(cpu_user_seconds=.25,
                         cpu_system_seconds=.10,max_process_rss_kib=2048))

    def test_failed_saved_result_is_nonzero(self):
        self.save_result('solo-zen-1', verified=0)
        with patch.object(live, 'run') as run:
            status = live.run_jobs([(self.agent, 1, 'relay', 'solo-zen-1')], self.output)
        self.assertEqual(status, 1)
        run.assert_not_called()

    def test_provider_throttling_still_returns_two(self):
        with patch.object(live, 'run', return_value={'verified': 0, 'n': 1, 'http_429': 1}):
            status = live.run_jobs([(self.agent, 1, 'relay', 'solo-zen-1')], self.output)
        self.assertEqual(status, 2)

    def test_mixed_results_remain_failed_and_finish_remaining_jobs(self):
        jobs = [(self.agent, 1, 'relay', label) for label in ('first', 'second')]
        with patch.object(live, 'run', side_effect=[{'verified': 0}, {'verified': 1}]) as run:
            self.assertEqual(live.run_jobs(jobs, self.output), 1)
            self.assertEqual(run.call_count, 2)

    def test_partial_fleet_is_failed(self):
        with patch.object(live, 'run', return_value={'verified': 11}):
            self.assertEqual(live.run_jobs([(self.agent, 12, 'direct', 'fleet')], self.output), 1)

    def test_cached_throttling_still_returns_two(self):
        self.save_result('cached', verified=0, http_429=1)
        with patch.object(live, 'run') as run:
            self.assertEqual(live.run_jobs([(self.agent, 1, 'direct', 'cached')], self.output), 2)
            run.assert_not_called()

    def test_all_verified_runs_succeed(self):
        with patch.object(live, 'run', return_value={'verified': 1, 'n': 1, 'http_429': 0}):
            status = live.run_jobs([(self.agent, 1, 'relay', 'solo-zen-1')], self.output)
        self.assertEqual(status, 0)
if __name__=='__main__': unittest.main()
