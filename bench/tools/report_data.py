#!/usr/bin/env python3
"""Aggregate retained benchmark evidence for the current report."""
import json, math, statistics, argparse
from pathlib import Path
ROOT=Path(__file__).resolve().parents[2]

def percentile(xs,p):
    if not xs:return None
    ys=sorted(xs); return ys[max(0,math.ceil(len(ys)*p)-1)]

def metric_ranks(solo, metric):
    """Competition ranks among complete, passing sets of at least three trials."""
    eligible={name:r[metric] for name,r in solo.items()
              if r['trials'] >= 3 and r['passes'] == r['trials'] and r.get(metric) is not None}
    return {name:1+sum(other < value for other in eligible.values())
            for name,value in eligible.items()}

def pi_summary(evidence):
    rows=[json.loads(x) for x in (evidence/'live/results.jsonl').read_text().splitlines()]
    requests=[json.loads(x) for p in (evidence/'live').glob('*/requests.jsonl') for x in p.read_text().splitlines()]
    result={'date':'2026-09-26', 'model':'stealth/space-bunny-alpha',
            'upstream':json.loads((ROOT/'bench/baselines/pi/upstream.json').read_text()),
            'tasks':sum(r['n'] for r in rows),'verified':sum(r['verified'] for r in rows),
            'requests':len(requests),'http_errors':sum(r.get('status',599)>=400 for r in requests),
            'usage_responses':sum('usage' in r for r in requests),
            'prompt_tokens':sum((r.get('usage') or {}).get('prompt_tokens',0) or 0 for r in requests),
            'completion_tokens':sum((r.get('usage') or {}).get('completion_tokens',0) or 0 for r in requests),
            'cost':sum((r.get('usage') or {}).get('cost',0) or 0 for r in requests),
            'solo':{}}
    for name in sorted({r['agent'] for r in rows}):
        trials=[r for r in rows if r['agent']==name and r['n']==1 and r['mode']=='relay']
        if not trials: continue
        good=[r for r in trials if r['verified']==1]
        complete_usage=bool(good) and all(r.get('usage_responses') == r['requests'] for r in good)
        request_count=sum(r['requests'] for r in good)
        deltas=[v for r in good for v in r.get('first_delta_seconds',[])]
        result['solo'][name]={'trials':len(trials),'passes':len(good),
            'timeouts':sum(bool(r.get('timeout')) for r in trials),
            'http_errors':sum(r.get('http_errors',0) for r in trials),
            'median_s':statistics.median(r['wall_seconds'] for r in good) if good else None,
            'min_s':min((r['wall_seconds'] for r in good),default=None),
            'max_s':max((r['wall_seconds'] for r in good),default=None),
            'median_cpu_s':statistics.median(r.get('cpu_user_seconds',0)+r.get('cpu_system_seconds',0) for r in good) if good else None,
            'peak_agent_pss_mib':max((r['peak_agent_pss_kib']/1024 for r in good),default=None),
            'peak_tool_pss_mib':max((r['peak_tool_pss_kib']/1024 for r in good),default=None),
            'peak_tree_pss_mib':max((r.get('peak_tree_pss_kib',0)/1024 for r in good),default=None),
            'mean_requests':statistics.mean(r['requests'] for r in good) if good else None,
            'mean_prompt_tokens':statistics.mean(r['prompt_tokens'] for r in good) if complete_usage else None,
            'mean_completion_tokens':statistics.mean(r['completion_tokens'] for r in good) if complete_usage else None,
            'tokens_per_request':sum(r['prompt_tokens']+r['completion_tokens'] for r in good)/request_count
                                 if complete_usage and request_count else None,
            'median_first_delta_s':statistics.median(deltas) if deltas else None,
            'first_delta_samples':len(deltas),
            'mean_tokens':statistics.mean(r['prompt_tokens']+r['completion_tokens'] for r in good)
                          if complete_usage else None}
    result['ranking_status']='withheld'
    result['ranking_scope']='Descriptive observations only. Comparable capabilities, request settings and workload coverage have not been established.'
    result['rankings']={metric:{} for metric in ('median_s','mean_tokens','peak_agent_pss_mib')}
    (evidence/'summary.json').write_text(json.dumps(result,indent=2)+'\n')
    return result

def stream_summary(evidence):
    rows=[json.loads(x) for x in (evidence/'final/results.jsonl').read_text().splitlines()]
    live=[json.loads(x) for x in (evidence/'live/results.jsonl').read_text().splitlines()]
    result={'model':'stealth/space-bunny-alpha','synthetic':{},'live':{},
            'live_tasks':sum(r['n'] for r in live),'live_verified':sum(r['verified'] for r in live),
            'events':100000,'response_bytes':9200098,
            'toolchain_base':'8fcb21cdb93b9736f78c6d464475848734db8e5a'}
    for name in ('zen-before','zen','c'):
        trials=[r for r in rows if r['agent']==name and r['events']==result['events']]
        result['synthetic'][name]={
            'peak_agent_pss_mib':max(r['agent_peak_pss_kib'] for r in trials)/1024,
            'median_cpu_s':statistics.median(r['cpu_s'] for r in trials),
            'trials':len(trials),'passed':sum(r['verified'] for r in trials),
            'artifact_sha256':trials[0]['artifact_sha256']}
    for name in ('zen','c'):
        solo=[r for r in live if r['agent']==name and r['n']==1]
        fleet=next(r for r in live if r['agent']==name and r['n']==12)
        result['live'][name]={
            'solo_median_s':statistics.median(r['wall_seconds'] for r in solo),
            'solo_agent_peak_pss_mib':max(r['peak_agent_pss_kib'] for r in solo)/1024,
            'solo_tools_peak_pss_mib':max(r['peak_tool_pss_kib'] for r in solo)/1024,
            'solo_passes':sum(r['verified'] for r in solo),
            'fleet_passes':fleet['verified'],'fleet_wall_s':fleet['wall_seconds'],
            'fleet_agent_peak_pss_mib':fleet['peak_agent_pss_kib']/1024,
            'fleet_tools_peak_pss_mib':fleet['peak_tool_pss_kib']/1024,
            'artifact_bytes':fleet['artifact_bytes'],'artifact_sha256':fleet['artifact_sha256']}
    (evidence/'summary.json').write_text(json.dumps(result,indent=2)+'\n')
    return result

def main():
    ap=argparse.ArgumentParser();ap.add_argument('--evidence',type=Path,default=ROOT/'docs/evidence/2026-09-24-refresh');args=ap.parse_args()
    evidence=args.evidence.resolve(); live=evidence/'live'
    rows=[json.loads(x) for x in (live/'results.jsonl').read_text().splitlines()]
    requests=[json.loads(x) for p in live.glob('*/requests.jsonl') for x in p.read_text().splitlines()]
    summary={'runs':len(rows),'tasks':sum(r['n'] for r in rows),'verified':sum(r['verified'] for r in rows),
             'requests':len(requests),'usage_responses':sum('usage' in r for r in requests),
             'http_errors':sum(r.get('status',599)>=400 for r in requests),'http_429':sum(r.get('status')==429 for r in requests),
             'prompt_tokens':sum((r.get('usage') or {}).get('prompt_tokens',0) or 0 for r in requests),
             'completion_tokens':sum((r.get('usage') or {}).get('completion_tokens',0) or 0 for r in requests),
             'cached_prompt_tokens':sum(((r.get('usage') or {}).get('prompt_tokens_details') or {}).get('cached_tokens',0) or 0 for r in requests),
             'reasoning_tokens':sum(((r.get('usage') or {}).get('completion_tokens_details') or {}).get('reasoning_tokens',0) or 0 for r in requests),
             'cost':sum((r.get('usage') or {}).get('cost',0) or 0 for r in requests),'solo':{},'fleets':[]}
    delta=[r['first_delta_seconds'] for r in requests if 'first_delta_seconds' in r]
    summary['instrumented_verified']=sum(r['verified'] for r in rows if r['mode']=='relay')
    total_tokens=summary['prompt_tokens']+summary['completion_tokens']
    summary['verified_per_million_tokens']=summary['instrumented_verified']*1_000_000/total_tokens if total_tokens else None
    summary['first_delta_p50_s']=percentile(delta,.5); summary['first_delta_p95_s']=percentile(delta,.95)
    for name in sorted({r['agent'] for r in rows}):
        solo=[r for r in rows if r['agent']==name and r['label'].startswith('solo-')]
        direct=[r for r in rows if r['agent']==name and r['mode']=='direct']
        if not solo:continue
        summary['solo'][name]={'passes':sum(r['verified'] for r in solo),'trials':len(solo),
          'median_s':statistics.median(r['wall_seconds'] for r in solo),'min_s':min(r['wall_seconds'] for r in solo),'max_s':max(r['wall_seconds'] for r in solo),
          'mean_requests':statistics.mean(r['requests'] for r in solo),
          'mean_prompt_tokens':statistics.mean(r['prompt_tokens'] for r in solo),'mean_completion_tokens':statistics.mean(r['completion_tokens'] for r in solo),
          'median_cpu_s':statistics.median(r.get('cpu_user_seconds',0)+r.get('cpu_system_seconds',0) for r in solo),
          'peak_tree_pss_mib':max(r['peak_tree_pss_kib'] for r in solo)/1024,
          'direct_passes':sum(r['verified'] for r in direct),'direct_s':direct[0]['wall_seconds'] if direct else None}
    for r in rows:
        if not r['label'].startswith('fleet-'):continue
        summary['fleets'].append({'agent':r['agent'],'n':r['n'],'passes':r['verified'],'wall_s':r['wall_seconds'],
          'passes_per_minute':60*r['verified']/r['wall_seconds'],'requests':r['requests'],'http_429':r['http_429'],
          'tokens':r['prompt_tokens']+r['completion_tokens'],'peak_tree_pss_mib':r['peak_tree_pss_kib']/1024,
          'cpu_s':r.get('cpu_user_seconds',0)+r.get('cpu_system_seconds',0)})
    offline_profile=evidence/'offline/footprint.txt'
    offline_fleet=evidence/'offline/fleet.json'
    if offline_profile.exists(): summary['offline_footprint']=json.loads(offline_profile.read_text())
    if offline_fleet.exists(): summary['offline_fleet']=json.loads(offline_fleet.read_text())
    if 'offline_fleet' in summary:
        trials=[r for runs in summary['offline_fleet'].values() for r in runs]
        summary['offline_fleet_trials']=len(trials)
        summary['offline_fleet_trials_passed']=sum(r.get('exit')==0 and all(r.get(k)==50 for k in ('slots_ok','markers_ok','edits_ok')) for r in trials)
    zen_transport=ROOT/'docs/evidence/2026-09-24-zen-http2/summary.json'
    if evidence == ROOT/'docs/evidence/2026-09-24-refresh' and zen_transport.exists():
        summary['zen_transport']=json.loads(zen_transport.read_text())
    zen_stream=ROOT/'docs/evidence/2026-09-24-zen-stream/summary.json'
    if evidence == ROOT/'docs/evidence/2026-09-24-refresh' and zen_stream.exists():
        summary['zen_stream']=stream_summary(zen_stream.parent)
    pi_evidence=ROOT/'docs/evidence/2026-09-26-pi-baseline'
    if evidence == ROOT/'docs/evidence/2026-09-24-refresh' and (pi_evidence/'live/results.jsonl').exists():
        summary['pi_baseline']=pi_summary(pi_evidence)
        deployment=pi_evidence/'deployment.json'
        if deployment.exists(): summary['deployment']=json.loads(deployment.read_text())
    (evidence/'summary.json').write_text(json.dumps(summary,indent=2)+'\n')
    from report import render_report
    render_report(summary, evidence)
    print(json.dumps({k:v for k,v in summary.items() if k not in ('solo','fleets','offline_footprint','offline_fleet')},indent=2))
if __name__=='__main__':main()
