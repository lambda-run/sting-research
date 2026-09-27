"""Rank comparable successful measurements without hiding missing evidence."""
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

import live
from report import NAMES, rankings_section
from report_data import metric_ranks, pi_summary


class RankingTests(unittest.TestCase):
    def test_ties_share_rank_and_incomplete_or_failing_sets_are_excluded(self):
        solo={name:dict(trials=trials,passes=passes,median_s=value)
              for name,trials,passes,value in [
                  ('c',3,3,1),('zen',3,3,1),('pi',3,3,2),
                  ('rust',3,2,.1),('go',2,2,.1),('nim',3,3,None)]}
        self.assertEqual(metric_ranks(solo,'median_s'),{'c':1,'zen':1,'pi':3})

    def test_summary_and_html_include_all_eleven_agents(self):
        with tempfile.TemporaryDirectory() as tmp:
            evidence=Path(tmp)
            (evidence/'live').mkdir()
            rows=[]
            for index,name in enumerate(NAMES):
                for repeat in range(3):
                    rows.append(dict(agent=name,n=1,mode='relay',verified=1,
                        wall_seconds=index+1+repeat,peak_agent_pss_kib=1024*(index+1),
                        peak_tool_pss_kib=2048,peak_tree_pss_kib=3072,
                        cpu_user_seconds=.2,cpu_system_seconds=.1,
                        requests=2,usage_responses=2,prompt_tokens=100*(11-index),completion_tokens=20,
                        first_delta_seconds=[.4,.8]))
            (evidence/'live/results.jsonl').write_text('\n'.join(json.dumps(r) for r in rows))
            summary=pi_summary(evidence)
            self.assertEqual(summary['tasks'],33)
            self.assertEqual(summary['verified'],33)
            self.assertEqual(set(summary['solo']),set(NAMES))
            self.assertEqual(summary['ranking_status'],'withheld')
            self.assertTrue(all(not ranks for ranks in summary['rankings'].values()))
            self.assertNotIn('pi',summary['rankings']['median_s'])
            self.assertNotIn('pi',summary['rankings']['mean_tokens'])
            self.assertEqual(summary['solo']['pi']['mean_prompt_tokens'],100)
            self.assertEqual(summary['solo']['pi']['mean_completion_tokens'],20)
            self.assertEqual(summary['solo']['pi']['mean_tokens'],120)
            self.assertEqual(summary['solo']['pi']['tokens_per_request'],60)
            self.assertAlmostEqual(summary['solo']['pi']['median_first_delta_s'],.6)
            self.assertEqual(summary['solo']['pi']['first_delta_samples'],6)
            html=rankings_section(summary)
            for name in NAMES.values():
                self.assertIn(name,html)
            self.assertIn('not a general quality score',html)
            self.assertNotIn('Time order',html)
            self.assertNotIn('Memory order',html)
            # Normalize by total requests, not by averaging per-task ratios.
            rows[-1]['requests']=4
            rows[-1]['usage_responses']=4
            (evidence/'live/results.jsonl').write_text('\n'.join(json.dumps(r) for r in rows))
            summary=pi_summary(evidence)
            self.assertEqual(summary['solo']['pi']['tokens_per_request'],45)
            # Missing usage cannot look like zero-cost token efficiency.
            rows[-1]['usage_responses']=1
            (evidence/'live/results.jsonl').write_text('\n'.join(json.dumps(r) for r in rows))
            summary=pi_summary(evidence)
            self.assertIsNone(summary['solo']['pi']['mean_tokens'])
            self.assertIsNone(summary['solo']['pi']['mean_prompt_tokens'])
            self.assertIsNone(summary['solo']['pi']['mean_completion_tokens'])
            self.assertIsNone(summary['solo']['pi']['tokens_per_request'])
            self.assertNotIn('pi',summary['rankings']['mean_tokens'])
            self.assertEqual(summary['solo']['pi']['median_s'],12)
            # A recovered timeout has no usable timing or memory samples.
            rows[0]=dict(agent='c',n=1,mode='relay',verified=0,timeout=True,wall_seconds=None)
            (evidence/'live/results.jsonl').write_text('\n'.join(json.dumps(r) for r in rows))
            summary=pi_summary(evidence)
            self.assertEqual(summary['solo']['c']['timeouts'],1)
            self.assertNotIn('c',summary['rankings']['median_s'])
            self.assertIn('C: 2/3 passed, 1 timed out',rankings_section(summary))


class BenchmarkDefaultsTests(unittest.TestCase):
    def jobs_for(self,stage):
        with tempfile.TemporaryDirectory() as tmp, \
             patch.object(sys,'argv',['live.py','--output',tmp,'--stage',stage]), \
             patch.dict(os.environ,{'OPENROUTER_API_KEY':'mock-only'}), \
             patch.object(Path,'exists',return_value=True), \
             patch.object(live,'run_jobs',return_value=0) as run_jobs:
            self.assertEqual(live.main(),0)
            return run_jobs.call_args.args[0]

    def test_solo_defaults_to_all_eleven(self):
        jobs=self.jobs_for('solo')
        self.assertEqual(len(jobs),33)
        self.assertEqual({a.name for a,n,mode,label in jobs},set(NAMES))

    def test_direct_defaults_to_all_eleven(self):
        self.assertEqual(len(self.jobs_for('direct')),11)

    def test_fleets_remain_native_and_exclude_zig(self):
        jobs=self.jobs_for('fleet')
        self.assertEqual({a.name for a,n,mode,label in jobs},set(NAMES)-{'pi','zig'})
        self.assertTrue(all(n in (4,12) for a,n,mode,label in jobs))


if __name__=='__main__':
    unittest.main()
