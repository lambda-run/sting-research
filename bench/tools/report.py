#!/usr/bin/env python3
"""Generate a current-results report for readers evaluating the agents."""
import os
from html import escape
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
NAMES = {'c':'C','elixir':'Elixir','erlang':'Erlang','go':'Go','nim':'Nim',
         'ocaml':'OCaml','pony':'Pony','rust':'Rust','zen':'Zen','zig':'Zig','pi':'Pi (upstream)'}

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

def pi_baseline_section(baseline):
    body='''<section id="pi-baseline"><h2>Upstream Pi: the reference baseline</h2>
<p>We use the original <a href="https://pi.dev/">pi.dev coding agent</a>, from
<a href="https://github.com/earendil-works/pi">earendil-works/pi</a>, as the product
and benchmark reference. The historical Go port mentioned in early notes is a
different implementation. The pinned package is <strong>Pi 0.87.1</strong>, source
commit <code>f07218c4d4bbc12bef056a7058c3dd49dfe41abe</code>.</p>
<p>Why add it? Comparing ten minimal implementations tells us about their relative
costs. Comparing with upstream Pi gives us an actual reference for useful agent
behavior and the resources that behavior needs. This keeps future improvements
grounded in a working coding agent.</p>'''
    if baseline:
        body+=f'''<p>{baseline['verified']}/{baseline['tasks']} attempts both completed successfully and passed the independent tests. The two failed attempts produced code that passed the tests, but their agent runs did not finish successfully.
The relay recorded {baseline['requests']} requests, {baseline['http_errors']} HTTP/relay errors,
and usage in {baseline['usage_responses']} responses. Pi is included in the
<a href="#rankings">separate product baseline</a> and <a href="#features">feature matrix</a>.
These runs are separate from the September 24 historical sweep and its totals.</p>'''
        body+=f'<p>Observed model usage: {baseline["prompt_tokens"]+baseline["completion_tokens"]:,} tokens and ${baseline["cost"]:.2f} reported cost. Reported cost applies only to these requests and is not a price guarantee.</p>'
    else:
        body+='<p>The pinned baseline is available; live comparison results have not been recorded.</p>'
    body+='''<p>This compares complete agents: Pi retains its own system prompt,
tool schemas and implementations. The fixture, user request, model ID, relay,
240-second deadline and independent verification are shared. Pi runs in ephemeral
print/JSON mode with four coding tools and isolated settings; optional resources
and telemetry are disabled. Thinking is off, and its custom model entry uses an
8,192-token output limit and 128,000-token context setting. Native agents retain
their existing request settings. Differences are not measurements of language
overhead alone. Three runs on one small fixture do not establish a general ranking.</p>
<p>Node startup is included in Pi task time. Agent PSS includes its Node runtime;
tool PSS covers child processes such as the Go compiler. The CLI file size excludes
Node and package dependencies and is not compared with native executable sizes.
Pi is a solo baseline; multiple Pi processes would not be equivalent to the native
implementations’ in-process fleets.</p>'''
    body+=table('Feature targets from upstream Pi documentation; the coding benchmark does not test these interaction features.',
                ['Capability','Upstream Pi reference','Current native agents'],[
                    ['Interactive coding','Terminal UI','Rust, Go, C and Zen: partial chat workflow'],
                    ['Saved sessions and branching','Persistent session tree','Rust, Go, C and Zen: sessions and file-based branches'],
                    ['Steering and follow-up messages','Supported during a task','Rust, Go, C and Zen: live verified, with active HTTP/shell cancellation'],
                    ['Context compaction','Model-generated summaries','Rust, Go, C and Zen: explicit model summaries; deterministic fallback trimming'],
                    ['Embedding and automation','Print/JSON, RPC and SDK','Rust, Go, C and Zen: native JSON/RPC/SDK; not Pi API compatible']])
    body+='''<p><a href="../bench/baselines/pi/README.md">Pinned source, setup and benchmark settings</a> ·
<a href="evidence/2026-09-26-pi-baseline/README.md">Comparison evidence and reproduction</a> ·
<a href="https://pi.dev/">Upstream feature documentation</a></p></section>'''
    return body

def rankings_section(baseline):
    body='<section id="rankings"><h2>Recorded results, without rankings</h2>'
    if not baseline:
        return body+'<p>The comparison has not been measured yet.</p></section>'
    solo=baseline['solo']
    native_order=sorted(name for name in solo if name!='pi')
    def value(row,key,digits=2):
        return '—' if row.get(key) is None else f'{row[key]:,.{digits}f}'
    body+='''<p>These are programs using the same AI model, not eleven different AI models. The language names identify our implementations; Pi is the existing coding assistant. Results are from September 26, 2026.</p>
<p><strong>How to read this:</strong> “Passed” counts completed attempts that passed our independent tests. Time is elapsed time per attempt. Tokens are units of text sent to or generated by the model; fewer tokens can reduce usage, but they are not a dollar cost. These results are not a general quality score.</p>
<p><strong>No numbered rankings are published for these runs.</strong> The agents do not offer equivalent capabilities, request settings were not matched, and three repetitions on one task do not establish reliable performance differences. The results document what happened; they do not identify a better implementation.</p>
<details><summary>Comparison limits</summary><p>Rows are alphabetical within the native group. Timing and resource
statistics describe successful trials only. Pi, C and Zen were measured first;
the other eight agents were added in a later batch the same day. Provider load
and caching can differ between batches. Pi keeps its own instructions and tools; this is a comparison of complete agents, not just programming languages.</p></details>'''
    failed=[f"{NAMES[name]}: {r['passes']}/{r['trials']} passed, {r.get('timeouts',0)} timed out"
            +(f", {r['http_errors']} HTTP/relay errors" if r.get('http_errors') else '')
            for name,r in solo.items() if r['passes'] < r['trials']]
    if failed:
        body+='<p class="callout">Failed trials retained: '+escape('; '.join(failed))+'. The per-task deadline is 240 seconds.</p>'
    body+='<h3>Minimal headless runners</h3><p>Zen has an additional chat interface; all ten were measured in batch mode here.</p>'
    body+=table('Native runners, alphabetical. Three trials per agent; ranges show variation, not confidence intervals.',
        ['Agent','Passed','Median time (range), seconds','Model calls/task','Tokens/task'],[
        [NAMES[name],f"{solo[name]['passes']}/{solo[name]['trials']}",
         f"{value(solo[name],'median_s')} ({value(solo[name],'min_s')}–{value(solo[name],'max_s')})",
         value(solo[name],'mean_requests',1),value(solo[name],'mean_tokens',0)]
        for name in native_order])
    body+='<p class="muted">Each range shows the fastest and slowest successful attempt. Failed trials remain recorded separately.</p>'
    body+='<details><summary>Compare server memory and CPU use within the minimal-runner group</summary><p>Agent memory is the memory used by the program running the assistant. Command memory covers processes it launches, such as the compiler. Whole-job memory measures them together. MiB is a unit of memory; PSS is the measurement method, which divides shared memory between processes.</p>'
    body+=table('Peak memory in MiB, measured as PSS. Each peak is sampled independently, so columns need not add up. CPU includes the commands the agent launches.',
        ['Agent','Agent memory','Command memory','Whole-job memory','Whole-job CPU, seconds'],[
        [NAMES[name],value(solo[name],'peak_agent_pss_mib'),
         value(solo[name],'peak_tool_pss_mib'),value(solo[name],'peak_tree_pss_mib'),value(solo[name],'median_cpu_s')]
        for name in native_order])
    body+='''<p>The external relay is excluded. These are relay measurements, not native HTTPS footprint estimates. CPU includes child commands and does not isolate the agent runtime.</p></details>
<h3>Interactive product baseline</h3><p>Pi is the only product in this group measured so far. Aider, Claude Code and Goose have not been evaluated here, so this is a reference measurement without product ranks. Pi’s terminal UI and persistent-session workflow were not exercised by the batch task.</p>'''
    if 'pi' in solo:
        r=solo['pi']
        body+=table('Pi measured in ephemeral print/JSON mode; agent memory includes Node.',
            ['Product','Passed','Median time (range), seconds','Tokens/task','Agent RAM (MiB)','Whole-job CPU (s)'],
            [[NAMES['pi'],f"{r['passes']}/{r['trials']}",f"{value(r,'median_s')} ({value(r,'min_s')}–{value(r,'max_s')})",
              value(r,'mean_tokens',0),value(r,'peak_agent_pss_mib'),value(r,'median_cpu_s')]])
    body+='''
<p><a href="evidence/2026-09-26-pi-baseline/summary.json">Machine-readable observations</a> ·
<a href="evidence/2026-09-26-pi-baseline/README.md">Method and evidence</a></p></section>'''
    return body

def render_report(s, evidence):
    zen=s.get('zen_transport')
    stream=s.get('zen_stream')
    evidence_url=escape(os.path.relpath(evidence,ROOT/'docs'),quote=True)
    total=s['prompt_tokens']+s['completion_tokens']
    baseline=s.get('pi_baseline')
    from report_story import introduction
    body=introduction(baseline, s.get('deployment'), table)
    history_start=len(body)
    body+=rankings_section(baseline)
    body+='''<section id="results"><h2>Historical native-agent sweep: September 24</h2>
<ul><li><strong>The basic coding loop works in all ten languages.</strong> Each agent read tests, edited a file, and ran commands against a real model.</li>
<li><strong>There is no defensible overall winner yet.</strong> Three solo trials on one task cannot separate implementation performance from model decisions, caching, and provider load.</li>
<li><strong>Tool memory can dwarf agent memory.</strong> Separating the processes showed Zen and C using similar solo agent memory, while their compiler subprocesses used roughly 100 MiB.</li>
<li><strong>Completeness is uneven.</strong> Within the ten native agents, all receive network streams and Zen provides interactive chat. Pi supplied the target for later native session work. Later native work added file-based branching; steering remains missing. Shared fleet scheduling remains missing.</li></ul>
<h3>The coding task</h3>
<p>Implement a <code>Median</code> function in Go, read the tests first, leave them unchanged, and run them. Every implementation solves the same Go fixture, regardless of the language the agent itself uses. We independently tested each generated solution in a fresh module. All ten agents also passed a separate direct HTTPS run.</p>
'''
    body+='<details><summary>Original ten-agent task measurements (September 24)</summary>'
    body+=table('Historical September 24 sweep: three runs per native agent; streaming through an observation relay to real OpenRouter. Pi was not measured in this sweep.',
      ['Agent','Passed','Median time (range), s','Requests/task','Input / output tokens¹'],
      [[NAMES[a],f"{r['passes']}/{r['trials']}",f"{r['median_s']:.2f} ({r['min_s']:.2f}–{r['max_s']:.2f})",f"{r['mean_requests']:.1f}",f"{r['mean_prompt_tokens']:,.0f} / {r['mean_completion_tokens']:,.0f}"] for a,r in s['solo'].items()])
    body+='''<p class="muted">¹ Mean tokens per task. Model decisions, prompt caching and provider load affect timing and token use. Use the September 26 observations for the comparison that includes Pi.</p></details>'''
    if zen and not stream:
        body+=f'''<h3>Zen with persistent HTTP/2</h3>
<p>The patched Zen toolchain fixes a TLS connection ownership bug. All {zen['verified']}/{zen['tasks']} additional direct HTTPS tasks passed: three per transport and twelve in an HTTP/2 fleet. Native transport selection was checked in every session log.</p>
<p>Solo median: <strong>{zen['h2']['median_s']:.2f} s with HTTP/2</strong> versus {zen['h1']['median_s']:.2f} s with HTTP/1.1. The twelve-task HTTP/2 fleet completed in {zen['fleet']['wall_s']:.2f} s. Model-chosen sequences varied from five to seven turns. Three alternating trials per transport, with some overlapping local compilation, do not establish a reliable speedup; these direct runs have no recorded token or cost totals and are separate from the standardized sweep above.</p>
<p><a href="../bench/agent-zen/README.md">Required toolchain patch and regression test</a> · <a href="evidence/2026-09-24-zen-http2/summary.json">Transport measurements</a></p>'''
    body+='</section>'
    body+=pi_baseline_section(s.get('pi_baseline'))
    body+='''<section id="fleets"><h2>Concurrent tasks: September 24</h2><p>Pi has no equivalent in-process fleet mode and is not ranked in this study. Each fleet runs independent tasks inside one agent process. Every fleet-capable implementation was tested at four concurrent tasks; Go, Rust and Zen were also tested at twelve. Zig has no fleet mode. All tasks in these live batches passed.</p><details><summary>Concurrent task measurements</summary>'''
    body+=table('One run per agent and concurrency level; every task independently verified.',
      ['Agent','Concurrent tasks','Passed','Batch time, s','Passes/min','Model tokens'],
      [[NAMES[r['agent']],r['n'],f"{r['passes']}/{r['n']}",f"{r['wall_s']:.2f}",f"{r['passes_per_minute']:.1f}",f"{r['tokens']:,}"] for r in s['fleets']])
    body+=f'''<p>No HTTP errors or rate-limit responses were observed in the {s['requests']} instrumented requests. These short batches do not establish sustained provider capacity or overload recovery.</p></details></section>
<section id="resources"><h2>Historical resource studies</h2><p>The unranked native-runner observations and separate Pi baseline appear above. Live measurements include the agent and its tool processes, including the Go compiler. All performance tables here use live OpenRouter calls. PSS measures physical memory with shared pages divided among processes.</p>'''
    if stream:
        body+='<h3>Zen versus C: agent memory measured separately</h3><p>Zen now reuses HTTP/2 frame buffers and TLS I/O counters, releases temporary SSE events, and passes borrowed byte chunks directly to its decoder. Both agents use SSE streaming.</p>'
        body+=table('Fresh native-TLS coding runs: three solo trials and one twelve-task fleet per agent. Memory is PSS in MiB; each peak is measured independently.',
          ['Agent','Solo agent peak','Solo tool peak','12-task agent peak','Solo median, s','12-task batch, s'],
          [[NAMES[a],f"{r['solo_agent_peak_pss_mib']:.2f}",f"{r['solo_tools_peak_pss_mib']:.2f}",f"{r['fleet_agent_peak_pss_mib']:.2f}",f"{r['solo_median_s']:.2f}",f"{r['fleet_wall_s']:.2f}"] for a,r in stream['live'].items()])
        body+=f'<p>All {stream["live_verified"]}/{stream["live_tasks"]} additional tasks passed. Zen’s own solo footprint is alongside C; compiler/tool processes explain the roughly 100 MiB whole-task peaks. These native-transport checks are separate from the standardized sweep and its token totals. Model choices and overlapping local checks limit timing conclusions.</p>'
        body+='<p>These live runs do not isolate parser CPU or prove a language-level performance advantage. <a href="evidence/2026-09-24-zen-stream/README.md">Dated measurement procedure</a>.</p>'
    body+='<details><summary>All-agent resource measurements before the Zen optimization</summary>'
    body+=table('Standardized all-agent sweep, before the Zen streaming optimization. Live solo: median CPU and maximum sampled process-tree PSS across three trials. Live OpenRouter measurements only.',
      ['Agent','Live CPU, s','Live peak PSS, MiB'],
      [[NAMES[a],f"{r['median_cpu_s']:.2f}",f"{r['peak_tree_pss_mib']:.2f}"] for a,r in s['solo'].items()])
    body+='<p class="muted">Live traffic passes through a separate HTTPS relay, whose resources are excluded. Executable size excludes runtime dependencies. Short memory peaks can be missed; these are not native TLS memory estimates.</p></details><details><summary>Live fleet resources</summary>'
    body+=table('Live fleets: CPU seconds and sampled memory include tool subprocesses.',
      ['Agent','Tasks','CPU, s','Peak tree PSS, MiB','API requests'],
      [[NAMES[r['agent']],r['n'],f"{r['cpu_s']:.2f}",f"{r['peak_tree_pss_mib']:.2f}",r['requests']] for r in s['fleets']])
    body+='</details><p>Historical synthetic measurements remain in the dated evidence archive and do not appear in performance tables or rankings. Offline checks are retained only as correctness checks for parsing, tools and measurement code.</p></section>'
    body+='''<section id="lessons"><h2>What we changed and learned</h2>
<p>The most useful improvements came from tracing the whole task: transport, stream decoding, terminal output, tool subprocesses, and the next model turn.</p>'''
    lessons=[
      ['Compare against the original agent', 'Pinned upstream Pi as a product baseline and used its documented features as the checklist.', 'A working product baseline exposes the cost and capability differences that comparing minimal native loops alone cannot show. Pi keeps its own behavior; this is a complete-agent comparison.'],
      ['Measure the agent separately from its tools', 'Added separate agent and tool process memory measurements.', 'Whole-task peaks alone made small agents look expensive. Report both costs so readers can distinguish agent overhead from the work it launches.'],
      ['Fix transport ownership in the standard library', 'Fixed Zen’s HTTP/2 TLS ownership bug upstream in the Zen toolchain and added regression coverage.', 'The earlier crash was a transport defect. Native HTTPS checks passed with the patched toolchain; rebuilding against that toolchain matters.'],
      ['Keep streaming allocations bounded', 'Reused HTTP/2 buffers and TLS counters, passed borrowed byte chunks, and released temporary SSE events.', 'The implementation change reduces avoidable allocation. Its live memory observations are shown above; they do not isolate parser CPU or establish a general speedup.'],
      ['Make progress visible end to end', 'Rust, Go, C and Zen now forward answer text and shell output live.', 'Receiving SSE is only one part of streaming. A user needs to see progress while the model or a command is still running. Each selected native build has separate live acceptance evidence; the other languages have not received this feature work.'],
      ['Let longer tasks continue', 'Added Zen --turns N and retained interactive context when a turn budget is reached.', 'The default 20 turns can be insufficient. Users can enter continue at the prompt; explicit --session and --resume flags now retain conversations across process restarts.']
    ]
    if not stream:
        lessons=[row for row in lessons if row[0] not in ('Measure the agent separately from its tools', 'Keep streaming allocations bounded')]
    if not zen:
        lessons=[row for row in lessons if row[0] != 'Fix transport ownership in the standard library']
    body+=table('Engineering changes and the lessons behind them.', ['Lesson','What we did','What it means'], lessons)
    body+='''<p>The next evaluation needs varied repository tasks, longer sessions, and repeated runs. Success on a small fixture establishes that the tools connect correctly; it does not establish reliable diagnosis, good edits, or successful completion of a difficult bug fix.</p></section>'''
    historical=body[history_start:]
    body=body[:history_start]
    body+='''<section id="method"><h2>Try Zen on a codebase</h2>
<p>To use the interactive agent, follow the <a href="../bench/agent-zen/README.md">Zen setup guide</a> to build it with the required toolchain and configure your OpenRouter key. Then launch it against a working tree you want it to edit:</p>
<pre><code>./zen-agent -C /path/to/your/repository --turns 100</code></pre>
<p>Enter a task. Answers and shell output appear live. If the turn budget is reached, enter <code>continue</code>; use <code>/quit</code> to exit. Add <code>--session /path/to/session.json</code> to save work; restart with <code>--resume /path/to/session.json</code> and the same working directory.</p>
<details><summary>How to reproduce the measurements</summary><h3>How we measured</h3>
<ul><li>Agents were rebuilt and unit-tested. Every task began from a fresh fixture; canonical tests were checked for changes and rerun independently.</li>
<li>Solo comparisons use three repeats; each live fleet size uses one run. Toolchains and Go build caches were already installed and warm.</li>
<li>The relay forwards unmodified request bodies and response payloads. Direct HTTPS checks separately exercised native transports. Zen and Zig used HTTP/1.1 for the standardized sweep.</li>
<li>Timing excludes setup, builds and independent verification. Memory was sampled every 50 ms. Some direct checks and early fleet runs overlapped separate probes.</li></ul>
'''
    body+=f'<p>The historical September 24 sweep recorded <strong>{s["requests"]} API requests, {total:,} model tokens, and ${s["cost"]:.2f} reported model cost</strong>. Tokens and cost cover {s["instrumented_verified"]} instrumented tasks; ten direct HTTPS checks are additional. The September 26 observations have separate totals in the Pi baseline section. Reported zero cost is specific to these runs and is not a price guarantee.</p>'
    body+=f'<p>OpenRouter supplied usage for all {s["usage_responses"]} observed requests: {s["prompt_tokens"]:,} input tokens and {s["completion_tokens"]:,} output tokens, including {s["cached_prompt_tokens"]:,} cached input tokens. Time to the first content, reasoning or tool-call delta was {s["first_delta_p50_s"]:.2f} s at the median and {s["first_delta_p95_s"]:.2f} s at p95. This measures the first protocol delta, which may not contain visible answer text.</p>'
    body+='''<p>With <code>OPENROUTER_API_KEY</code> set in your environment, run from the repository root:</p>
<pre><code>npm ci --prefix bench/baselines/pi --ignore-scripts --no-audit --no-fund
python3 bench/tools/live.py --output bench/runs/all-eleven --stage solo --repeats 3
python3 bench/tools/reassess.py gates --output bench/runs/my-gates</code></pre>'''
    body+='<p>Solo and direct runs include Pi by default; fleet runs cover only native implementations with fleet support. The conformance gates apply to the ten native agents. Use <code>--agents zen</code> to select a single implementation. See the <a href="../bench/baselines/pi/README.md">Pi setup guide</a> for its pinned runtime and CLI test.</p>'
    body+=f'<p><a href="{evidence_url}/README.md">Full procedure and raw evidence</a> · <a href="{evidence_url}/summary.json">Machine-readable metrics</a> · <a href="../bench/README.md">Benchmark commands</a> · <a href="../README.md">Source and repository guide</a></p></details></section>'
    body+='<section id="engineering"><h2>Technical evidence and earlier experiments</h2><p>The source, measurement settings, feature checks and older experiments are retained here for engineering review.</p><details><summary>Open the technical report and historical measurements</summary>'+historical+'</details></section>'
    css='''*{box-sizing:border-box}:root{color-scheme:light dark;--bg:#f5f7f9;--paper:#fff;--ink:#182330;--muted:#52616f;--line:#d5dce2;--accent:#176d65}@media(prefers-color-scheme:dark){:root{--bg:#10171d;--paper:#19232c;--ink:#e5edf2;--muted:#b0bdc8;--line:#35424e;--accent:#7bd0bc}}body{margin:0;background:var(--bg);color:var(--ink);font:16px/1.6 system-ui,sans-serif}main{max-width:1120px;margin:auto;padding:32px 24px 70px}h1{font-size:clamp(30px,4vw,46px);line-height:1.15;letter-spacing:-.03em}h2{margin-top:42px;line-height:1.25}a{color:var(--accent)}.eyebrow,.muted,caption{color:var(--muted)}.eyebrow{font-size:14px}.lede{font-size:19px;max-width:70ch}nav{display:flex;flex-wrap:wrap;gap:12px 24px;border-block:1px solid var(--line);padding:16px 0}.cards{display:grid;grid-template-columns:repeat(auto-fit,minmax(170px,1fr));gap:14px;margin:24px 0}.cards>div{padding:18px;border:1px solid var(--line);border-radius:8px;background:var(--paper)}.cards strong{display:block;font-size:28px;font-variant-numeric:tabular-nums}.table-wrap{overflow-x:auto;margin:20px 0}table{width:100%;border-collapse:collapse;font-size:14px;background:var(--paper)}caption{text-align:left;padding-bottom:10px}th,td{border:1px solid var(--line);padding:10px 12px;text-align:left;vertical-align:top}td{font-variant-numeric:tabular-nums}tbody th{min-width:5em}details{margin:16px 0;border:1px solid var(--line);padding:16px;border-radius:8px}summary{cursor:pointer;font-weight:650}.callout{padding:16px 20px;border-left:4px solid var(--accent);background:var(--paper)}pre{overflow:auto;padding:16px;background:var(--paper);border:1px solid var(--line)}code{font-family:ui-monospace,monospace;font-size:.9em}li{margin:8px 0}@media print{nav{display:none}body{background:white;color:black}}'''
    css+='''header{max-width:850px;padding:36px 0 28px}header h1{max-width:17ch;font-size:clamp(38px,5.5vw,64px);line-height:1.06}header .lede{max-width:65ch;font-size:21px;line-height:1.5}p{max-width:85ch}.actions{display:flex;align-items:center;flex-wrap:wrap;gap:22px;margin-top:26px}.button{display:inline-block;background:var(--accent);color:var(--paper);padding:11px 18px;border-radius:5px;text-decoration:none;font-weight:650}.workflow{counter-reset:step;display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:18px;list-style:none;padding:0;margin:26px 0}.workflow li{counter-increment:step;border-top:2px solid var(--accent);padding-top:14px}.workflow li:before{content:counter(step,decimal-leading-zero);display:block;color:var(--muted);font-size:13px;margin-bottom:10px}.workflow strong,.workflow span{display:block}.workflow span{font-size:15px;color:var(--muted);margin-top:7px}.callout h3,.example h3{margin-top:0}.example{border:1px solid var(--line);border-radius:6px;padding:20px 24px;background:var(--paper);margin:24px 0}.findings{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:24px}.findings article{border-top:1px solid var(--line);padding-top:12px}.findings h3{line-height:1.3}.findings p{font-size:15px}section{scroll-margin-top:20px}summary:focus-visible,a:focus-visible{outline:3px solid var(--accent);outline-offset:4px}#engineering{border-top:1px solid var(--line);margin-top:36px}@media(max-width:700px){.workflow{grid-template-columns:repeat(2,minmax(0,1fr))}.findings{grid-template-columns:1fr}header{padding-top:8px}main{padding-inline:18px}header .lede{font-size:19px}}@media print{details{display:block}details>summary{display:none}details>*{display:block!important}}'''
    css+='''main{max-width:1480px}header{max-width:1080px;padding:10px 0 14px}header h1{max-width:28ch;font-size:clamp(34px,4vw,52px);margin-block:20px}header .lede{font-size:19px}.decision-table table{min-width:1080px;font-size:13px}.decision-table td{white-space:pre-line;padding:10px;line-height:1.45}.decision-table th{padding:10px}.decision-table tbody th{position:sticky;left:0;background:var(--paper);min-width:64px}.decision-table td:nth-child(2){min-width:175px;max-width:220px}.decision-table td:nth-child(3){min-width:140px}.table-notes{font-size:13px;color:var(--muted);max-width:115ch;line-height:1.65}.table-notes br{display:block;margin-bottom:6px}#comparison h2{margin-top:24px}'''
    css+='''.runtime-table table{min-width:980px;font-size:14px}.runtime-table td,.runtime-table thead th{text-align:right}.runtime-table th:first-child{text-align:left}.runtime-table tbody th{position:sticky;left:0;background:var(--paper)}.runtime-table th:nth-child(5),.runtime-table td:nth-child(5),.runtime-table th:nth-child(7),.runtime-table td:nth-child(7){border-left:3px solid var(--line)}.runtime-notes{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:24px;font-size:14px}.runtime-notes dt{font-weight:650;margin-bottom:6px}.runtime-notes dd{margin:0;color:var(--muted)}@media(max-width:700px){.runtime-notes{grid-template-columns:1fr;gap:16px}}'''
    css+=''' .benchmark-context{margin:22px 0;padding:16px 20px;border-left:4px solid var(--accent);background:var(--paper);font-size:14px}.benchmark-context p{max-width:120ch;margin:8px 0}.feature-table{max-height:75vh}.feature-table table{min-width:1330px;font-size:13px}.feature-table thead th{position:sticky;top:0;z-index:2;background:var(--paper)}.feature-table thead th:first-child{left:0;z-index:3}.feature-table th,.feature-table td{padding:9px 8px}.feature-table td{text-align:center}.feature-table tbody th{position:sticky;left:0;z-index:1;background:var(--paper);min-width:220px;max-width:260px}.feature-table thead th:first-child{text-align:left}.feature-table thead th{text-align:center}.feature-table td:nth-child(2),.feature-table th:nth-child(2){border-right:3px solid var(--line)}.status-live,.status-tested{font-weight:650;color:var(--accent)}.status-missing,.status-unchecked{color:var(--muted)}.status-partial{font-weight:650}.decision-table tbody tr:first-child>* ,.runtime-table tbody tr:first-child>*{border-bottom:3px solid var(--line)}#features dd{margin-bottom:12px}.table-wrap:focus-visible{outline:3px solid var(--accent);outline-offset:4px}'''
    page=f'<!doctype html>\n<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Agentfleet — features, runtime cost, size and security</title><style>{css}</style></head><body><main>{body}</main></body></html>\n'
    (ROOT/'docs/report.html').write_text(page)

if __name__=='__main__':
    from report_data import main
    main()
