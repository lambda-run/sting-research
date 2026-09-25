#!/usr/bin/env python3
"""Generate a current-results report for readers evaluating the agents."""
import os
from html import escape
from pathlib import Path
from statistics import median

ROOT = Path(__file__).resolve().parents[2]
NAMES = {'c':'C','elixir':'Elixir','erlang':'Erlang','go':'Go','nim':'Nim',
         'ocaml':'OCaml','pony':'Pony','rust':'Rust','zen':'Zen','zig':'Zig'}

def table(caption, headings, rows):
    head=''.join('<th scope="col">'+escape(h)+'</th>' for h in headings)
    body=[]
    for row in rows:
        cells=[]
        for i,value in enumerate(row):
            tag='th' if i==0 else 'td'
            scope=' scope="row"' if i==0 else ''
            cells.append(f'<{tag}{scope}>{escape(str(value))}</{tag}>')
        body.append('<tr>'+''.join(cells)+'</tr>')
    body=''.join(body)
    return f'<div class="table-wrap"><table><caption>{escape(caption)}</caption><thead><tr>{head}</tr></thead><tbody>{body}</tbody></table></div>'

def render_report(s, evidence):
    zen=s.get('zen_transport')
    stream=s.get('zen_stream')
    evidence_url=escape(os.path.relpath(evidence,ROOT/'docs'),quote=True)
    profiles={r['name']:r for r in s.get('offline_footprint',[])}
    total=s['prompt_tokens']+s['completion_tokens']
    body=f'''<header><p class="eyebrow">agentfleet · Measurements: September 24, 2026 · Native features: September 25, 2026</p>
<h1>A small coding agent, implemented ten ways</h1>
<p class="lede">How much machinery does a useful coding agent need? We built independent implementations in ten languages to study the cost of the agent itself, the behavior they share, and what it takes to make them useful on a real codebase.</p>
<p>All ten can complete our small coding task with a real model. Zen now offers an interactive terminal with live answers and shell output. The measurements show a small native agent can be economical; they do not yet establish how well these agents handle substantial engineering work.</p></header>
<nav aria-label="Report sections"><a href="#purpose">Why this repo</a><a href="#results">Results</a><a href="#fleets">Concurrent tasks</a><a href="#resources">Memory &amp; CPU</a><a href="#lessons">What we learned</a><a href="#features">Features &amp; gaps</a><a href="#method">Try &amp; reproduce</a></nav>
<section id="purpose"><h2>Why build this?</h2>
<p>Pi-style coding agents inspired the project: a model, a small set of tools, and a loop that lets the model inspect a repository and act on it. We want to understand which costs come from that loop, which come from the language and transport, and which come from the tools it launches. Pi is the inspiration; we have not benchmarked against Pi or established feature parity.</p>
<p>Each language owns its model connection, tool execution, and context handling. The model chooses actions and writes code; the agent program sends requests, executes those actions, and returns their results. Keeping one implementation per language makes those implementation choices visible.</p>
<p>The repository contains ten native agents, a shared read/write/edit/shell contract, a behavioral test suite, and a measurement harness that independently checks generated solutions. Python runs the tests and generates this report; it does not run the agent loop. A “fleet” here means several independent tasks inside one agent process.</p></section>
<div class="cards"><div><strong>10</strong>Native implementations</div><div><strong>{s['verified']}/{s['tasks']}</strong>Verified passes in the main sweep</div><div><strong>9 / 10</strong>Support concurrent tasks</div><div><strong>1 / 10</strong>Has interactive terminal chat</div></div>
<p class="muted">The main sweep repeats one small task with Space Bunny Alpha through OpenRouter. The feature counts describe the current source; the September 24 measurements have not been rerun for every subsequent change.</p>
<section id="results"><h2>What the results establish</h2>
<ul><li><strong>The basic coding loop works in all ten languages.</strong> Each agent read tests, edited a file, and ran commands against a real model.</li>
<li><strong>There is no defensible overall winner yet.</strong> Three solo trials on one task cannot separate implementation performance from model decisions, caching, and provider load.</li>
<li><strong>Tool memory can dwarf agent memory.</strong> Separating the processes showed Zen and C using similar solo agent memory, while their compiler subprocesses used roughly 100 MiB.</li>
<li><strong>Completeness is uneven.</strong> All ten receive network streams; only Zen currently provides interactive chat with live answer and shell output. Durable sessions and shared fleet scheduling remain missing.</li></ul>
<h3>The coding task</h3>
<p>Implement a <code>Median</code> function in Go, read the tests first, leave them unchanged, and run them. Every implementation solves the same Go fixture, regardless of the language the agent itself uses. We independently tested each generated solution in a fresh module. All ten agents also passed a separate direct HTTPS run.</p>
'''
    body+=table('Three fresh runs per agent; streaming through an observation relay to real OpenRouter.',
      ['Agent','Passed','Median time (range), s','Requests/task','Input / output tokens¹'],
      [[NAMES[a],f"{r['passes']}/{r['trials']}",f"{r['median_s']:.2f} ({r['min_s']:.2f}–{r['max_s']:.2f})",f"{r['mean_requests']:.1f}",f"{r['mean_prompt_tokens']:,.0f} / {r['mean_completion_tokens']:,.0f}"] for a,r in s['solo'].items()])
    body+='''<p class="muted">¹ Mean tokens per task. Model decisions, prompt caching and provider load affect timing and token use. Three runs are too few to establish an implementation ranking.</p>'''
    if zen and not stream:
        body+=f'''<h3>Zen with persistent HTTP/2</h3>
<p>The patched Zen toolchain fixes a TLS connection ownership bug. All {zen['verified']}/{zen['tasks']} additional direct HTTPS tasks passed: three per transport and twelve in an HTTP/2 fleet. Native transport selection was checked in every session log.</p>
<p>Solo median: <strong>{zen['h2']['median_s']:.2f} s with HTTP/2</strong> versus {zen['h1']['median_s']:.2f} s with HTTP/1.1. The twelve-task HTTP/2 fleet completed in {zen['fleet']['wall_s']:.2f} s. Model-chosen sequences varied from five to seven turns. Three alternating trials per transport, with some overlapping local compilation, do not establish a reliable speedup; these direct runs have no recorded token or cost totals and are separate from the standardized sweep above.</p>
<p><a href="../bench/agent-zen/README.md">Required toolchain patch and regression test</a> · <a href="evidence/2026-09-24-zen-http2/summary.json">Transport measurements</a></p>'''
    body+='''</section>
<section id="fleets"><h2>Concurrent tasks</h2><p>Each fleet runs independent tasks inside one agent process. Every fleet-capable implementation was tested at four concurrent tasks; Go, Rust and Zen were also tested at twelve. Zig has no fleet mode. All tasks in these live batches passed.</p><details><summary>Concurrent task measurements</summary>'''
    body+=table('One run per agent and concurrency level; every task independently verified.',
      ['Agent','Concurrent tasks','Passed','Batch time, s','Passes/min','Model tokens'],
      [[NAMES[r['agent']],r['n'],f"{r['passes']}/{r['n']}",f"{r['wall_s']:.2f}",f"{r['passes_per_minute']:.1f}",f"{r['tokens']:,}"] for r in s['fleets']])
    body+=f'''<p>No HTTP errors or rate-limit responses were observed in the {s['requests']} instrumented requests. These short batches do not establish sustained provider capacity or overload recovery.</p></details></section>
<section id="resources"><h2>Resource use</h2><p>Live measurements include the agent and its tool processes, including the Go compiler. The separate local baseline uses scripted responses to measure the smaller agent workload. PSS measures physical memory with shared pages divided among processes.</p>'''
    if stream:
        body+='<h3>Zen versus C: agent memory measured separately</h3><p>Zen now reuses HTTP/2 frame buffers and TLS I/O counters, releases temporary SSE events, and passes borrowed byte chunks directly to its decoder. Both agents use SSE streaming.</p>'
        body+=table('Fresh native-TLS coding runs: three solo trials and one twelve-task fleet per agent. Memory is PSS in MiB; each peak is measured independently.',
          ['Agent','Solo agent peak','Solo tool peak','12-task agent peak','Solo median, s','12-task batch, s'],
          [[NAMES[a],f"{r['solo_agent_peak_pss_mib']:.2f}",f"{r['solo_tools_peak_pss_mib']:.2f}",f"{r['fleet_agent_peak_pss_mib']:.2f}",f"{r['solo_median_s']:.2f}",f"{r['fleet_wall_s']:.2f}"] for a,r in stream['live'].items()])
        body+=f'<p>All {stream["live_verified"]}/{stream["live_tasks"]} additional tasks passed. Zen’s own solo footprint is alongside C; compiler/tool processes explain the roughly 100 MiB whole-task peaks. These native-transport checks are separate from the standardized sweep and its token totals. Model choices and overlapping local checks limit timing conclusions.</p>'
        body+=table('Controlled 9.2 MB HTTP/2 SSE response, 100,000 reasoning deltas and a fixed final answer. Maximum sampled agent PSS and median CPU over three trials; no tool processes.',
          ['Implementation','Agent peak PSS, MiB','CPU, s'],
          [[{'zen-before':'Zen before optimization','zen':'Zen optimized','c':'C'}[a],f"{r['peak_agent_pss_mib']:.2f}",f"{r['median_cpu_s']:.2f}"] for a,r in stream['synthetic'].items()])
        body+='<p>Zen is alongside C on memory and CPU in this controlled stream. Its twelve-task agent memory remains higher than C’s. C shares one TLS context while Zen creates one per connection; sharing contexts is a candidate improvement, not a proven explanation of the gap. Zen uses synchronous stream callbacks and one thread per fleet task. It does not multiplex active requests on a shared HTTP/2 connection.</p><p><a href="../bench/agent-zen/README.md">Build with the toolchain fixes</a> · <a href="evidence/2026-09-24-zen-stream/README.md">Reproduce these measurements</a> · <a href="evidence/2026-09-24-zen-stream/summary.json">Raw metrics summary</a></p>'
    body+='<details><summary>All-agent resource measurements before the Zen optimization</summary>'
    body+=table('Standardized all-agent sweep, before the Zen streaming optimization. Live solo: median CPU and maximum sampled process-tree PSS across three trials. Local baseline: maximum of three samples.',
      ['Agent','Live CPU, s','Live peak PSS, MiB','Local baseline PSS, MiB','Executable, MiB'],
      [[NAMES[a],f"{r['median_cpu_s']:.2f}",f"{r['peak_tree_pss_mib']:.2f}",f"{profiles[a]['peak_pss_kb']/1024:.3f}" if a in profiles else '—',f"{profiles[a]['artifact_bytes']/1048576:.3f}" if a in profiles else '—'] for a,r in s['solo'].items()])
    body+='<p class="muted">Live traffic passes through a separate HTTPS relay, whose resources are excluded. Executable size excludes runtime dependencies. Short memory peaks can be missed; these are not native TLS memory estimates.</p></details><details><summary>Fleet resources and local 50-task stress test</summary>'
    body+=table('Live fleets: CPU seconds and sampled memory include tool subprocesses.',
      ['Agent','Tasks','CPU, s','Peak tree PSS, MiB','API requests'],
      [[NAMES[r['agent']],r['n'],f"{r['cpu_s']:.2f}",f"{r['peak_tree_pss_mib']:.2f}",r['requests']] for r in s['fleets']])
    offline=[]
    for a,runs in s.get('offline_fleet',{}).items():
        good=[r for r in runs if 'wall_s' in r]
        passed=sum(r.get('exit')==0 and all(r.get(k)==50 for k in ('slots_ok','markers_ok','edits_ok')) for r in runs)
        offline.append([NAMES[a],f'{passed}/{len(runs)}',f"{median(r['wall_s'] for r in good):.2f}" if good else '—',f"{max(r['max_rss_kib'] for r in good)/1024:.2f}" if good else '—'])
    body+=table('Local mock, 50 tasks per batch, three repetitions. No model calls or compilation workload.',
      ['Agent','Batches passed','Median completed time, s','Max process RSS, MiB'],offline)
    body+='<p>One Erlang batch timed out at 180 seconds; its partial results were not retained. Elixir and Erlang showed wide timing variation. Completed-run medians exclude timeouts. Maximum process RSS differs from simultaneous process-tree PSS.</p></details></section>'
    body+='''<section id="lessons"><h2>What we changed and learned</h2>
<p>The most useful improvements came from tracing the whole task: transport, stream decoding, terminal output, tool subprocesses, and the next model turn.</p>'''
    lessons=[
      ['Measure the agent separately from its tools', 'Added separate agent and tool process memory measurements.', 'Whole-task peaks alone made small agents look expensive. Report both costs so readers can distinguish agent overhead from the work it launches.'],
      ['Fix transport ownership in the standard library', 'Fixed Zen’s HTTP/2 TLS ownership bug upstream in the Zen toolchain and added regression coverage.', 'The earlier crash was a transport defect. Native HTTPS checks passed with the patched toolchain; rebuilding against that toolchain matters.'],
      ['Keep streaming allocations bounded', 'Reused HTTP/2 buffers and TLS counters, passed borrowed byte chunks, and released temporary SSE events.', 'The controlled before/after measurements above show lower peak memory and CPU. This measures one fixed stream, not every workload.'],
      ['Make progress visible end to end', 'Zen now forwards answer text and shell output live, flushes output, and reports long waits.', 'Receiving SSE is only one part of streaming. A user needs to see progress while the model or a command is still running. This terminal behavior is not yet implemented across all languages.'],
      ['Let longer tasks continue', 'Added Zen --turns N and retained interactive context when a turn budget is reached.', 'The default 20 turns can be insufficient. Users can enter continue at the prompt; restarting the process still loses the session.']
    ]
    if not stream:
        lessons=[row for row in lessons if row[0] not in ('Measure the agent separately from its tools', 'Keep streaming allocations bounded')]
    if not zen:
        lessons=[row for row in lessons if row[0] != 'Fix transport ownership in the standard library']
    body+=table('Engineering changes and the lessons behind them.', ['Lesson','What we did','What it means'], lessons)
    body+='''<p>The next evaluation needs varied repository tasks, longer sessions, and repeated runs. Success on a small fixture establishes that the tools connect correctly; it does not establish reliable diagnosis, good edits, or successful completion of a difficult bug fix.</p></section>'''
    body+='''<section id="features"><h2>Features and gaps</h2>
<p>All ten pass the 22-check behavioral suite. That verifies the minimal contract, not full production readiness.</p>'''
    body+='<p>Each language is an independent native implementation. The matrix shows current native capabilities; the table below it explains their limits.</p>'
    body+=table('Native feature coverage. Live terminal output refers to interactive mode, not merely receiving SSE over the network.',
      ['Agent','Network SSE','Interactive chat','Live answer text','Live shell output','Native fleets'],[
      [NAMES[name], 'Yes', 'Yes' if name == 'zen' else 'No',
       'Yes' if name == 'zen' else 'No', 'Yes' if name == 'zen' else 'No',
       'No' if name == 'zig' else 'Yes']
      for name in ['c','elixir','erlang','go','nim','ocaml','pony','rust','zen','zig']])
    body+=table('What is implemented and what you still need to account for.',
      ['Capability','Status','Practical limit'],[
      ['Read, write, edit, shell commands','All ten pass','Editing requires a unique exact string; no fuzzy patches.'],
      ['Streaming','All ten pass in the tested HTTP/1.1 configuration','Zen HTTP/2 also passes with the required toolchain patch; unpatched toolchains need ZEN_HTTP2=0.' if zen else 'Zen crashes with HTTP/2 enabled (exit 139). Use ZEN_HTTP2=0.'],
      ['Interactive terminal','Zen streams answers and shell output, with periodic wait status','Default 20 model turns; --turns N raises the limit. Interactive sessions retain context and accept another prompt at the limit; batch tasks return failure.'],
      ['Retry/backoff','Injected HTTP 429, 500 and body-429 recovery pass','No sustained live-overload or recovery-time study.'],
      ['Context management','Deterministic trimming passes','No semantic summarization; long coding tasks were not evaluated.'],
      ['File path restrictions','Tested escape attempts rejected','Shell commands are unrestricted. This is not a sandbox.'],
      ['Concurrent agent tasks','Nine implementations support fleets','Zig has no fleet mode and always enables streaming.'],
      ['Shared admission, adaptive rate control, fairness','Missing','Independent agent loops do not manage a shared provider budget.'],
      ['Saved sessions, branching, steering, JSON/RPC interface','Missing in the native agents','Pi-style interaction features still need to be implemented in each language.'],
      ['Checkpoint and restart recovery','Missing','A process restart loses active session state.']])
    body+='''<p class="callout"><strong>Before relying on this for production:</strong> investigate the Erlang stress-test timeout and add shared scheduling and restart recovery. A larger, varied coding-task suite is needed to assess real engineering usefulness.</p></section>
<section id="method"><h2>Try it and reproduce the results</h2>
<p>To use the interactive agent, follow the <a href="../bench/agent-zen/README.md">Zen setup guide</a> to build it with the required toolchain and configure your OpenRouter key. Then launch it against a working tree you want it to edit:</p>
<pre><code>./zen-agent -C /path/to/your/repository --turns 100</code></pre>
<p>Enter a task. Answers and shell output appear live. If the turn budget is reached, enter <code>continue</code>; use <code>/quit</code> to exit. Sessions currently live only in memory.</p>
<h3>How we measured</h3>
<ul><li>Agents were rebuilt and unit-tested. Every task began from a fresh fixture; canonical tests were checked for changes and rerun independently.</li>
<li>Solo comparisons use three repeats; each live fleet size uses one run. Toolchains and Go build caches were already installed and warm.</li>
<li>The relay forwards unmodified request bodies and response payloads. Direct HTTPS checks separately exercised native transports. Zen and Zig used HTTP/1.1 for the standardized sweep.</li>
<li>Timing excludes setup, builds and independent verification. Memory was sampled every 50 ms. Some direct checks and early fleet runs overlapped separate probes.</li></ul>
'''
    body+=f'<p>The main sweep recorded <strong>{s["requests"]} API requests, {total:,} model tokens, and ${s["cost"]:.2f} reported model cost</strong>. Tokens and cost cover {s["instrumented_verified"]} instrumented tasks; ten direct HTTPS checks are additional. Reported zero cost is specific to these runs and is not a price guarantee.</p>'
    body+=f'<p>OpenRouter supplied usage for all {s["usage_responses"]} observed requests: {s["prompt_tokens"]:,} input tokens and {s["completion_tokens"]:,} output tokens, including {s["cached_prompt_tokens"]:,} cached input tokens. Time to the first content, reasoning or tool-call delta was {s["first_delta_p50_s"]:.2f} s at the median and {s["first_delta_p95_s"]:.2f} s at p95. This measures the first protocol delta, which may not contain visible answer text.</p>'
    body+='''<p>With <code>OPENROUTER_API_KEY</code> set in your environment, run from the repository root:</p>
<pre><code>python3 bench/tools/live.py --output bench/runs/my-check --stage solo --agents zen
python3 bench/tools/reassess.py gates --output bench/runs/my-gates</code></pre>'''
    body+=f'<p><a href="{evidence_url}/README.md">Full procedure and raw evidence</a> · <a href="{evidence_url}/summary.json">Machine-readable metrics</a> · <a href="../bench/README.md">Benchmark commands</a> · <a href="../README.md">Source and repository guide</a></p></section>'
    css='''*{box-sizing:border-box}:root{color-scheme:light dark;--bg:#f5f7f9;--paper:#fff;--ink:#182330;--muted:#52616f;--line:#d5dce2;--accent:#176d65}@media(prefers-color-scheme:dark){:root{--bg:#10171d;--paper:#19232c;--ink:#e5edf2;--muted:#b0bdc8;--line:#35424e;--accent:#7bd0bc}}body{margin:0;background:var(--bg);color:var(--ink);font:16px/1.6 system-ui,sans-serif}main{max-width:1120px;margin:auto;padding:32px 24px 70px}h1{font-size:clamp(30px,4vw,46px);line-height:1.15;letter-spacing:-.03em}h2{margin-top:42px;line-height:1.25}a{color:var(--accent)}.eyebrow,.muted,caption{color:var(--muted)}.eyebrow{font-size:14px}.lede{font-size:19px;max-width:70ch}nav{display:flex;flex-wrap:wrap;gap:12px 24px;border-block:1px solid var(--line);padding:16px 0}.cards{display:grid;grid-template-columns:repeat(auto-fit,minmax(170px,1fr));gap:14px;margin:24px 0}.cards>div{padding:18px;border:1px solid var(--line);border-radius:8px;background:var(--paper)}.cards strong{display:block;font-size:28px;font-variant-numeric:tabular-nums}.table-wrap{overflow-x:auto;margin:20px 0}table{width:100%;border-collapse:collapse;font-size:14px;background:var(--paper)}caption{text-align:left;padding-bottom:10px}th,td{border:1px solid var(--line);padding:10px 12px;text-align:left;vertical-align:top}td{font-variant-numeric:tabular-nums}tbody th{min-width:5em}details{margin:16px 0;border:1px solid var(--line);padding:16px;border-radius:8px}summary{cursor:pointer;font-weight:650}.callout{padding:16px 20px;border-left:4px solid var(--accent);background:var(--paper)}pre{overflow:auto;padding:16px;background:var(--paper);border:1px solid var(--line)}code{font-family:ui-monospace,monospace;font-size:.9em}li{margin:8px 0}@media print{nav{display:none}body{background:white;color:black}}'''
    page=f'<!doctype html>\n<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>agentfleet — motivation, results, and lessons</title><style>{css}</style></head><body><main>{body}</main></body></html>\n'
    (ROOT/'docs/report.html').write_text(page)

if __name__=='__main__':
    from report_data import main
    main()
