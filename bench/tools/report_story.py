"""The agent selection table: capability, operating cost and deployment burden."""
from html import escape
import json
from pathlib import Path
from report_features import feature_section

ORDER = ('pi','zen','c','rust','go','nim','ocaml','elixir','erlang','pony','zig')
NAMES = {'pi':'Pi','zen':'Zen','c':'C','rust':'Rust','go':'Go','nim':'Nim',
         'ocaml':'OCaml','elixir':'Elixir','erlang':'Erlang','pony':'Pony','zig':'Zig'}
DEPENDENCIES = {
    'pi':'Node.js + 144 locked npm package entries',
    'zen':'OpenSSL; patched toolchain to rebuild',
    'c':'OpenSSL, Jansson, nghttp2',
    'rust':'OS libraries: libc, libgcc',
    'go':'OS library: libc',
    'nim':'OpenSSL, loaded at runtime',
    'ocaml':'libcurl and its dependency chain',
    'elixir':'Erlang/OTP; Elixir and Jason bundled',
    'erlang':'Erlang/OTP',
    'pony':'OpenSSL + OS libraries',
    'zig':'OpenSSL, nghttp2',
}


def size_label(value):
    return f'{value/1024:.1f} KiB' if value < 1048576 else f'{value/1048576:.2f} MiB'


def current_builds(table):
    path=Path(__file__).resolve().parents[2]/'docs/evidence/2026-09-26-resource-builds/inventory.json'
    if not path.exists(): return '<p>Current build inventory is pending.</p>'
    inventory=json.loads(path.read_text())
    rows=[]
    api={'c':'C header + static library; one session per process','go':'Go package; one active submission per client','rust':'Rust library; session + control handle','zen':'Zen source module; buffered SDK events'}
    for name in ('rust','go','c','zen'):
        agent=inventory['agents'][name]
        cli=next(a for a in agent['artifacts'] if a['role']=='cli')
        dependencies=', '.join(cli['dynamic_linking']['direct_needed'])
        rows.append([NAMES[name],size_label(cli['bytes']),dependencies,api[name]])
    return table('Current feature builds · executable bytes only; separately installed libraries and task tools are excluded.',
        ['Agent','CLI artifact','Direct shared-library requirements','Native embedding'],rows)+        '<p>All four run with the host account’s permissions; none provides an OS sandbox. Each also needs certificates, a shell, task tools and a model service. Zen requires the recorded experimental toolchain patch to rebuild. Rust includes its HTTP/TLS crates in the binary; Go uses its standard library. Enabled extensions launch their own executable tools and hooks; their dependencies are additional to this inventory. These are current artifact sizes, not newly measured memory or runtime cost. <a href="evidence/2026-09-26-resource-builds/README.md">Exact hashes, SDK artifacts and dependency inventory</a>.</p>'


def introduction(baseline, deployment, table):
    body='''<header>
<p class="eyebrow">AGENTFLEET / Comparing the software behind AI coding</p>
<h1>Coding agents: features, cost, size and security</h1>
<p class="lede">We built ten small coding agents and compared them with Pi, an existing coding assistant. The questions are feature completeness, runtime cost, agent size, whether it runs by itself, and the dependencies and security boundaries you inherit.</p>
<p>Use the focused native agents for persistent coding sessions, script-controlled jobs or embedding in another program. Native extensions, themes and pinned packages now support reusable workflows. Pi remains the broader interactive product; its UI, TypeScript extensions and npm/Git package ecosystem are not interchangeable with these native formats.</p>
<p>Each agent connects an AI model to files and commands: read code, make changes, run tests. This comparison helps engineers choose the software to build on. The language names identify our implementations, not different AI models.</p>
<p><strong>Feature parity is not established, so this report has no performance rankings.</strong> Pi supplies capabilities our implementations are still missing. Three runs on one Go <code>Median</code> exercise describe resource use on that task; they do not establish which implementation is better.</p>
</header>
<nav aria-label="Report sections"><a href="#features">Feature completeness</a><a href="#runtime-cost">Runtime cost</a><a href="#comparison">Deployment</a><a href="#deployment">Size and dependencies</a><a href="#security">Security</a><a href="#method">Try Zen</a><a href="#engineering">Recorded evidence</a></nav>
<section id="comparison"><h2>2. Size, deployment and security</h2>
<p>With capabilities compared separately above, this table shows the files, runtimes, libraries and execution boundaries you inherit.</p>'''
    if not baseline or not deployment:
        return body+'<p>The comparison requires both benchmark and deployment evidence.</p></section>'
    context=f'''<aside class="benchmark-context" aria-label="Benchmark settings">
<strong>Historical runtime builds: September 26, 2026, before native session features</strong>
<p><strong>Model ID:</strong> <code>{escape(baseline['model'])}</code> · <strong>API gateway:</strong> OpenRouter · <strong>Task:</strong> implement Go Median · <strong>Trials:</strong> 3 per agent</p>
<p><strong>Model identity:</strong> the retained evidence identifies this API alias, not the underlying model or serving provider. <strong>Temperature:</strong> not recorded or standardized by the runner. <strong>Environment:</strong> Linux; this run did not retain a complete OS, CPU or toolchain snapshot.</p>
<p><strong>Build boundary:</strong> runtime and deployment numbers below describe the earlier artifacts. Rust, Go, C and Zen have since gained sessions and interaction features; their new builds have not been rebenchmarked for runtime cost. <a href="evidence/2026-09-26-resources-final/README.md">New feature acceptance evidence</a>.</p>
<p><strong>Performance evidence:</strong> real OpenRouter requests only. Offline correctness checks do not contribute performance scores.</p>
<p><strong>Controls:</strong> same user task, model ID, relay and 240-second deadline. Each agent kept its own system prompt, schemas and request settings; Pi used thinking off. Compiler and provider cache state were not controlled. These results measure complete agent behavior, not isolated language overhead.</p>
</aside>'''
    readiness='''<section id="comparability"><h2>What makes the next comparison fair?</h2>
<p><strong>Compare the same work with the same capabilities enabled.</strong> A core-loop experiment needs matched prompts, tool semantics, context and model settings. A comparison with Pi as a working assistant needs the session, interaction and resource-loading features that workflow uses, implemented and live-verified in each participating agent.</p>
<p>The feature table is the implementation backlog. Missing capabilities remain gaps; lower memory does not compensate for them. Once a shared capability profile passes its acceptance checks, measure task success, runtime cost and full deployment requirements using the same OpenRouter workloads. <a href="benchmark-protocol.md#comparison-eligibility">Comparison eligibility</a> · <a href="../bench/spec/PI_FEATURES.md">Feature acceptance contract</a></p></section>'''
    body=body.replace('<section id="comparison">',feature_section(ORDER,NAMES)+readiness+'<section id="comparison">',1)
    body+='''<p><strong>Two different kinds of software:</strong> the measured native builds were minimal runners, with interactive chat in Zen. The current Rust, Go, C and Zen builds add persistent sessions, controllable jobs and native embedding interfaces. Pi is a TypeScript/Node product with persistent sessions and extension APIs, measured here in ephemeral batch mode. It is a feature reference, not a like-for-like substitute for a stripped executable.</p>
<p><strong>Zen is a systems programming language.</strong> Our agent uses the experimental <a href="../bench/agent-zen/README.md#required-toolchain">zen-holotype toolchain</a>. We maintain this agent and have tuned its implementation; this report is not an independent evaluation of Zen.</p>'''
    rows=[]
    for name in ORDER:
        d=deployment['agents'][name]
        if name=='pi':
            size=size_label(d['installed_npm_bytes'])+' installed npm tree\n+ Node runtime'
            security='Host account permissions; no sandbox; extension code'
        elif name=='zen':
            size=size_label(d['artifact_bytes'])+' binary'
            security='Host account permissions; no sandbox'
        else:
            size=size_label(d['artifact_bytes'])+(' escript' if name in ('elixir','erlang') else ' binary')
            security='Host account permissions; no sandbox'
        if name=='nim': security+='; runtime checks disabled'
        dependencies=f"Node.js + {d['locked_package_entries']} locked npm package entries" if name=='pi' else DEPENDENCIES[name]
        kind='TypeScript / Node\nInteractive product' if name=='pi' else (
            'Zen language\nMinimal runner + chat' if name=='zen' else NAMES[name]+'\nMinimal runner')
        rows.append([NAMES[name],kind,size,d['self_contained'],dependencies,security])
    body+=current_builds(table)
    body+='<details><summary>Earlier deployment inventory: all eleven agents</summary><div class="decision-table">'+table(
        'Historical Linux builds before the session expansion. Deployment inventory matches the earlier measured artifact hashes, not the current feature builds. Pi’s broader features are documented upstream, not all exercised by our benchmark.',
        ['Agent','Language / type','Agent files¹','Self-contained²','Extra requirements','Security boundary'],rows)+'</div>'
    body+='''<p class="table-notes">¹ Binary/escript sizes exclude separately installed dependencies. Pi’s installed npm tree includes its packages and assets but excludes Node. These sizes are labeled by scope; they are not equivalent full deployment totals.<br>
² “Yes, OS only” means no extra language runtime or application libraries. These builds still link OS libraries. Every agent needs a shell, task tools, certificates, and a model service; none is an offline model or a complete sandbox.</p></details>
</section>
<section id="runtime-cost"><h2>3. Runtime cost per coding task</h2>
<p><strong>Memory affects how many jobs fit on a machine. CPU measures compute consumed. Elapsed time measures how long you wait. Model tokens drive API usage.</strong> Separating these makes it easier to see whether overhead comes from the agent, the commands it runs, or its use of the model.</p>'''
    body+=context
    body+=f'<p>Model: <code>{escape(baseline["model"])}</code> via OpenRouter. Pi is shown first as the product baseline; the remaining rows are minimal runners. No rank is assigned across those groups.</p>'
    runtime_rows=[]
    metrics=(('peak_agent_pss_mib',2),('peak_tool_pss_mib',2),('peak_tree_pss_mib',2),
             ('median_cpu_s',2),('median_s',2),('mean_requests',1),
             ('mean_prompt_tokens',0),('mean_completion_tokens',0))
    for name in ORDER:
        r=baseline['solo'][name]
        label=NAMES[name]+('†' if r['passes'] < r['trials'] else '')
        runtime_rows.append([label]+[
            'Unavailable' if r.get(key) is None else f'{r[key]:,.{places}f}'
            for key,places in metrics])
    body+='<div class="runtime-table">'+table(
        'September 26, 2026, before the session expansion · Same coding exercise and model for all 11 agents. Successful runs only. Memory: maximum sampled peak; CPU and elapsed time: median; calls and tokens: mean per task.',
        ['Agent','Agent RAM (MiB)','Tool RAM (MiB)','Whole-job RAM (MiB)',
         'Whole-job CPU (s)','Elapsed (s)','Model calls','Input tokens','Output tokens'],runtime_rows)+'</div>'
    body+='''<dl class="runtime-notes">
<div><dt>Memory: agent vs. tools</dt><dd>Agent RAM is the coding agent itself. Tool RAM covers its child commands, including compilers and tests. Whole-job RAM is their combined peak at the same instant. The separate peaks can occur at different times, so do not add the columns. Memory uses proportional set size (PSS), which apportions shared pages; the common benchmark relay is excluded.</dd></div>
<div><dt>Compute vs. waiting</dt><dd>CPU includes the agent and commands it launches; the evidence does not separate their CPU use. Elapsed time is start to finish, including model and tool waits. CPU seconds measure work across cores and can exceed elapsed seconds.</dd></div>
<div><dt>Model usage vs. dollars</dt><dd>Input and output tokens are summed across all model calls in a task, then averaged across successful tasks. Repeated context counts again when sent. Input and output may have different prices; the retained evidence does not establish a dollar cost. Missing usage is shown as unavailable, never zero.</dd></div>
</dl>
<p class="table-notes">† Nim and Zig each completed two of three runs successfully; other agents completed all three. Their displayed costs exclude failed runs and do not include the cost of recovering from failures. These are observations from one small exercise, not production cost forecasts. <a href="#rankings">Results, failures and detailed evidence</a> · <a href="evidence/2026-09-26-pi-baseline/summary.json">Download measurements</a></p>
<p><strong>Why can tokens and CPU differ so much on the same task?</strong> Prompts, schemas, context sent on each call, model decisions and tool execution can differ. Those are part of agent behavior. The token spread does not isolate prompt quality, and higher CPU does not prove repeated compilation or a reasoning failure. We did not record enough timing detail to attribute a percentage of elapsed time to model latency.</p>
<details><summary>Model-call diagnostics: tokens per request and response latency</summary>'''
    diagnostic_rows=[]
    for name in ORDER:
        r=baseline['solo'][name]
        diagnostic_rows.append([NAMES[name],f"{r['mean_requests']:.1f}" if r.get('mean_requests') is not None else 'Unavailable',
            f"{r['tokens_per_request']:,.0f}" if r.get('tokens_per_request') is not None else 'Unavailable',
            f"{r['median_first_delta_s']:.3f}" if r.get('median_first_delta_s') is not None else 'Unavailable',
            r.get('first_delta_samples',0)])
    body+=table('Successful tasks only. Request-weighted token mean and median latency across observed first deltas.',
        ['Agent','Model requests / task','Input + output tokens / request','First protocol delta (s)','Delta samples'],diagnostic_rows)
    body+='''<p>Tokens per request = total input plus output tokens divided by total model requests in successful tasks. This normalizes call count, but does not control context size, prompt or schema differences. A request is not a tool call; one response can request several tools.</p>
<p>The first recorded delta may be text, reasoning or a tool-call fragment. It is not necessarily the first visible token. Exact executed-tool counts, visible-token TTFT, stream decode throughput and agent-only CPU were not retained and cannot be reconstructed from these summaries. Historical <code>tool_results</code> counts describe accumulated message history; adding them would double-count tool use.</p></details>
<p><a href="benchmark-protocol.md">Next benchmark: live OpenRouter instrumentation and a broader coding evaluation</a>. Planned work is separate from these measured results.</p>
</section>
<section id="deployment"><h2>A small binary can still need a large environment</h2>
<p><strong>Go and Rust bundle their application runtimes.</strong> The measured builds still link normal OS libraries. C, Zen, Zig, Nim, OCaml and Pony need additional shared libraries. Erlang and Elixir need an Erlang/OTP installation. Pi’s npm installation needs Node.</p>
<p>That affects packaging and patching. Linked system libraries must be present and maintained on the target machine. Bundled dependencies usually require rebuilding the application to update them. Pi adds a locked npm package tree; its 160-byte launcher is not its application size.</p>
<p>Model usage, agent memory, compiler/tool memory and the dependencies you deploy are separate costs. The study measures parts of that cost; it does not establish a production hosting bill or savings in engineering time.</p></section>
<section id="security"><h2>Self-contained does not mean isolated</h2>
<p><strong>All eleven can execute commands with the host account’s permissions.</strong> Our file tools reject tested paths outside the working directory, but shell commands are unrestricted. Pi’s working directory and project-trust controls also do not confine tool access. Its extensions can run code with the same permissions; optional extensions were disabled in the benchmark.</p>
<p>Nim’s measured build disables runtime checks for size and speed. Dependency count, language choice and file-path checks are not security ratings. This report inventories execution boundaries and dependencies; it does not audit vulnerabilities or establish which agent is safest. Running untrusted work requires a separate isolation boundary.</p>
<p><a href="evidence/2026-09-26-pi-baseline/deployment.json">Deployment inventory and artifact hashes</a> · <a href="../bench/baselines/pi/README.md">Pi setup and source</a> · <a href="../bench/spec/GOAL.md">Native tool contract</a></p></section>
'''
    return body
