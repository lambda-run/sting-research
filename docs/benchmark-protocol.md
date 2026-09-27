# Next benchmark protocol

Status: proposed follow-up study, not executed. The [current report](report.html)
retains the September 26 observations; its three trials on one task are not
evidence of a stable performance ranking. This protocol separates two questions.

## Comparison eligibility

Define the capability profile before measuring performance. Every participating
agent must implement and pass the live acceptance criteria for the capabilities
that profile requires. A source-audit status or upstream documentation is not a
passing feature test. Pi is subject to the same acceptance scenarios.

For a **core-loop runtime comparison**, match the system prompt, tool definitions
and behavior, initial context, model/request settings, limits and workload. Record
which product services remain active. Current measurements have not established
these controls; disabling Pi persistence alone does not establish equivalence.

For a **Pi workflow comparison**, implement and verify the session and interaction
capabilities used by that workflow in each native language. Use the Pi feature
acceptance contract to track project instructions, persistent context, resume,
branching, steering, summaries and resource/integration support. Document remaining
feature differences; do not turn fewer implemented features into an efficiency win.
Full Pi-parity claims require the full declared checklist, not just the core tools.

Use the same real OpenRouter workload and model settings within each profile.
Measure success and failures before comparing costs. For runtime-isolation claims,
match prompts and schemas as well; for whole-product task outcomes, document any
product-specific prompts and do not attribute differences to language alone.
Passing a capability gate is necessary but does not replace sufficient task
coverage, repeated measurements or uncertainty analysis.

The existing results remain descriptive and unranked. Performance rankings must
not be generated merely because an agent passes three repetitions of one task.
Keep binary-only and installed-package sizes labeled; full deployment comparisons
must count equivalent scopes, including required runtimes and dependencies.

## 1. How much overhead does the runner add?

All published performance measurements must exercise real OpenRouter endpoints.
Instrument the live agent itself to measure its CPU and active phases rather
than replacing the model with a canned reply. Keep the same model, user task,
settings and host controls within each comparison group.

Measure agent-process CPU separately from descendant CPU using lifecycle-aware
accounting that retains exited children. Record timestamped model-wait and tool
spans, agent startup, PSS peaks, bytes/events decoded and visible-output timing.
Declare whether helper processes belong to the agent or a tool. Do not estimate
agent overhead by subtracting unrelated medians or adding overlapping spans.
Provider tokens per elapsed second are not parser decode speed. If parser-active
time is not directly instrumented, leave decode throughput unreported.

For a native-runtime comparison, standardize system prompts and tool schemas
before sending requests to OpenRouter. Validate the contract rather than silently
rewriting requests in the relay. Differences in model decisions will still
remain; this cannot provide the control of a deterministic replay. Do not claim
pure language efficiency from end-to-end task time, even with identical prompts.

Small deterministic correctness checks remain useful for stream fragmentation,
error handling, timeouts and measurement accounting. They produce pass/fail
results, not performance scores. They cannot establish coding quality, endpoint
compatibility, real latency or token efficiency. Historical mock benchmarks stay
archived and excluded from the published performance comparison.

## 2. How effectively does a complete agent finish useful work?

Keep each product's normal instructions and tool semantics in this track. Record
differences rather than presenting it as a language experiment. Keep the minimal
native runners and interactive products in separate comparison groups. Pi is
currently the only measured product; Aider, Claude Code and Goose are candidates,
not evaluated entries. Tool compatibility and model choice must be checked before
any future product is included in a controlled comparison.

Start with ten repetitions per agent **per task**, across at least five frozen
tasks. With eleven agents, that means at least 550 complete-agent trials. Ten is
a starting budget, not a guarantee of statistical power. Freeze the tasks and
success criteria before collecting comparative results.

| Task class | What it should exercise | Independent acceptance check |
|---|---|---|
| Single-file bug fix | Diagnose a failing behavior | Canonical regression tests |
| Multi-file refactor | Navigate references and preserve interfaces | API and integration tests |
| Parser or regex repair | Handle adversarial input and edge cases | Held-out positive and negative cases |
| Test generation | Find defects rather than mirror current code | Fixed mutants plus clean-version tests |
| Repository-level change | Use longer context and edit several files | Frozen end-to-end suite and patch review |

Select and publish immutable task IDs, repository revisions, dependency locks,
container hashes and harness versions. A public dataset slice is preferable to
five undocumented local examples. [SWE-bench Lite](https://www.swebench.com/lite.html)
provides an existing issue-resolution dataset, but its selection excludes gold
patches that edit multiple files; it cannot alone supply the multi-file refactor
case above. [Aider's benchmark description](https://aider.chat/docs/benchmarks.html)
offers a reproducible coding/editing evaluation approach. Neither has been run
in the current study; custom supplements must be labeled separately.

## Controls and retained evidence

- Pin the model ID and serving route where available. Record the resolved model,
  gateway, provider, temperature, seed, reasoning settings, output/context limits,
  tool schemas and system-prompt hashes. Mark unavailable provider information as
  unknown. Temperature zero does not guarantee determinism.
- Record OS/kernel, architecture, CPU, memory, runtimes, toolchains, artifact hashes
  and environment settings from an explicit non-secret allowlist. Never archive
  credentials or unrestricted environment dumps.
- Randomize and interleave agent order within task/repetition blocks. Keep host
  concurrency fixed. Define cold/warm compiler-cache policy, record provider cache
  usage, and separate startup from steady-state measurements.
- Retain every trial, including timeouts and failures. Report task success rates
  and their uncertainty, per-task timing distributions, request-weighted token
  usage, executed tool counts, and costs of failed work separately. Never assign
  missing usage a value of zero.
- Count newly emitted tool-call IDs and actual executions, not accumulated tool
  messages sent again in later prompts. Distinguish model requests from tool calls.
- Record first visible text separately from first protocol delta, and distinguish
  gateway timing from model generation. Keep per-request input, output, cached
  and reasoning token fields with their definitions and coverage.
- Report success and cost per task before any aggregate. Use paired comparisons
  within task blocks and uncertainty intervals; account for repeated trials of
  the same task rather than treating all trials as independent task diversity.
  Avoid an overall winner if differences remain unresolved.

The feature checklist is a separate audit, driven by pinned Pi documentation.
Interactive-session tests are required before changing a feature from “Docs” to
“Tested”; successful batch coding runs do not validate branching, steering or SDK
behavior.
