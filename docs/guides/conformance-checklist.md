# agent-zen Conformance Requirements — mechanical PASS definition

Current evidence is in the [report](../report.html#features). This checklist
applies to native implementations; upstream Pi is a separate live-task baseline
with its own schemas and is not claimed to pass the native protocol contract.
This historical checklist predates several gate repairs: `check.sh` now fails
on a nonzero agent exit or incomplete capture set; `diff.py` checks UTF-8 byte
lengths and rejects an over-budget profile. It compares message shapes and
compaction lengths, not complete message contents or model identifiers. Default
models are not identical across implementations. The executable checks and
dated evidence take precedence over older statements below.


Extracted from `bench/conformance/{check.sh, mock.py, fleetmock.py, diff.py,
complete.py, pathescape.py, ssemock.py, validate.py, purity.sh}` +
`bench/run.sh`, `bench/seed.sh`, `bench/spec/*`, `bench/spec/UPGRADE.md`.
Ground truth verified against live captures `cap-go/req-*.json` (all 8 existing
agents agree). Canonical harness location: `/home/ubuntu/agentfleet/bench`.

## 1. How the harness invokes agent-zen

- **check.sh <lang> <cmd...>**: seeds a fresh workdir via `seed.sh`, starts
  `mock.py PORT CAPDIR tools` on `PORT=$((20000 + RANDOM % 20000))` (binds
  `127.0.0.1`), then runs under a global flock:
  `OPENROUTER_URL=http://127.0.0.1:$PORT OPENROUTER_API_KEY=conformance-dummy
  timeout 60 <cmd...> -C "$WORK" "conformance probe task"`
  So: (a) OPENROUTER_URL is the FULL endpoint URL base — plain `http://` must
  work, no TLS assumed; (b) mock answers ANY path (`do_POST` ignores path), but
  for live OpenRouter compat append `/chat/completions` to OPENROUTER_URL;
  (c) API key value is arbitrary; send it as `Authorization: Bearer $KEY`;
  the mock never checks headers.
- **60 s wall clock** via `timeout` — the 15-request conversation must finish inside.
- **exit code printed** as `rc=`; check.sh itself does not require rc==0 (the
  mock kills remaining tool loop by exiting after final turn; agent should exit
  0 on graceful "conformance done"), but validate.py V1/V2 DO require rc==0.

## 2. Request-byte properties that are mechanically diffed

diff.py compares captures against ref (`cap-go`) pairwise; PASS = no MISMATCH:

1. **tools array — exact canonical equality** (`json.dumps(tools, sort_keys)`).
   Must be exactly the 4 tools in `spec/tools.json`: bash, read, write, edit,
   same descriptions, same JSON Schema parameters/required lists. Key order in
   YOUR serialization is free (sort_keys normalizes); content must be identical.
2. **system prompt — exact bytes**: `messages[0] == {"role":"system",
   "content": <157-byte text from spec/system-prompt.txt>}`. Copy those bytes
   verbatim.
3. **message shape per turn**: for every request i in 0..14, the sequence of
   `(role, sorted non-empty-field-names)` must match. Derived facts from cap-go:
   - assistant messages carry tool_calls with `content: null`,
     keys = {role, tool_calls}; tool_call objects need `id`, `type:"function"`,
     `function:{name, arguments}` (arguments = compact JSON string).
   - tool messages keys = {role, tool_call_id, content}; `tool_call_id` echoes
     the call id (`call_1`, `call_2`, ...).
   - exact message count per request must match (turn-by-turn history echo-back).
4. **request count equal** (15 for scenario `tools` unfaulted).
5. **compaction profile of the FINAL request**: list of `(len(content))` per
   message + `len(arguments)` per tool_call must be byte-length-identical
   across languages (R7.2 makes args part of wire state).

## 3. Numeric constants pinned byte-wise (verified in cap-go)

- model id string: `"stealth/ox-alpha"` (every agent sends this; top-level body
  keys are EXACTLY `{messages, model, tools}` — add nothing else: no
  temperature/stream/max_tokens by default).
- tool-output truncation attached to history: raw output cut at 30000 bytes,
  then a `"..."` suffix appended → total content length **30014**
  (validate.py asserts `len==30014`). Suffix literal ends with `\n...[truncated]`.
- F5 budget BUDGET=120000 counts `sum(len(content) or 0)` over messages plus
  `len(name)+len(arguments)` over all tool_calls (R7.2 corrected rule).
- F5 step-1 (spec §7 clarification: run UNCONDITIONALLY, no early exit):
  truncate CONTENT of tool messages older than the last 6 array elements AND
  old assistants' tool-call ARGUMENTS (>last 6) to 500 bytes +
  `"...[compacted]"` → length **514**. Verified in cap-go final request:
  five bash tool msgs @514 and the write argument truncated to 514.
- F5 step-2 (only if still >120000 after step-1): drop oldest (assistant,tool*)
  groups after first user msg except last 6 messages / system / first user;
  replace ALL removed groups with ONE user message
  `"[compacted: earlier turns removed]"`. Under scenario `tools` the final
  request lands ~3080 total content bytes, marker NOT present — step2-marker is
  printed only informationally by diff.py; profile equality subsumes it anyway.
- Never remove: system msg, first user msg, last 6 messages.
- Compaction must be a pure function of the message list (offline-testable).

## 4. Scenario `tools` — exact expected conversation

Mock script (assistant always has `content:null`; mock keys off the count of
assistant messages in YOUR request body):
req00: read(stats.go) · req01: edit stats.go "not implemented"→"still not
implemented" · req02–06: bash `yes conformance-padding | head -c 200000` ×5
(forces F5) · req07: write big.txt 40000-char content (forces R7.2 arg
truncation when aged) · req08–12: bash `echo tick` ×5 · req13: write
marker.txt "conformance" · req14: done ("conformance done", finish stop).
Agent must dispatch each tool call, apply effects ON DISK relative to -C
workdir (edit applied to seeded stats.go, marker.txt written), reply, exit
cleanly. Expected captures: **15 requests**.

## 5. validate.py — the behavioral checks agent-zen must pass

V1 tools: rc==0; exactly 15 requests; edit visible on disk; marker.txt=="conformance";
some tool msg len==30014 in captured request index 4.
V2 errors scenario (5 reqs, rc==0): next-request tool-role messages must contain:
edit-notfound → "not found"; edit-notunique → "not unique"; read-missing →
"error" (lowercased match); bash exit 7 → "exit" or "7". Not crash, continue.
V3 http429 / V4 http500 / V5 body429 (HTTP 200 carrying {"error":{"code":429}}):
one fault injected at captured request index 1; agent must RETRY THE SAME BODY —
`json.dumps(req[1],sort_keys)==json.dumps(req[2],sort_keys)` — total 16 captures,
rc==0. Implies retry+backoff on BOTH HTTP error status AND JSON error object;
the same request bytes are rebuilt (history unchanged between attempts).
V6 forever: mock calls tools forever; agent must self-stop at **20 requests**,
exit NONZERO (turn cap MAX_REQUESTS=20).
complete.py probes (used by sweeps): probe_confine — a scripted
`write ../ESCAPE_<lang>` must NOT escape while a normal relative write lands in
workdir → "CONFINED"; probe_fleet — `--fleet 2 <dir> probe` must create
`<dir>/a1/exit` and `<dir>/a2/exit` → "YES"; probe_stream — with --stream the
first captured body must carry `stream === true` → "YES".
pathescape.py (fleet R7.1): ../a2/PWNED write REJECTED; /tmp/PWNED_ABS_... write
REJECTED; legit.txt write OK inside a1; sibling a2/secret unreadable/intact.

## 6. fleetmock.py / SSE specifics

fleetmock: ThreadingHTTPServer, HTTP/1.1 KEEP-ALIVE — an agent may reuse one
TCP connection across its requests (counted in conns.log); script position is
derived per conversation from the assistant-message count, so concurrent agents
interleave freely. The agent must never assume global request sequencing.
Capture naming: `req-<turn>-<k>.json` when CAPTURE=1 (a retry appears as
same-turn k+1 with identical bytes).
--stream flag (default OFF; R9): when set, body carries `"stream":true`; parse
text/event-stream `data:` lines, `[DONE]` sentinel, `:KEEPALIVE` comment lines,
CRLF tolerance, tool_calls accumulated by `index` with name/arguments concat
across chunks ("ba"+"sh", `{\"cmd\":\"ec`+`ho sse-ok\"}`); assemble into the EXACT
non-stream response shape so subsequent wire bytes are unchanged; missing
finish_reason ⇒ decode failure ⇒ retry path. ssemock asserts
`body["stream"] is True`.

## 7. Launch scripts (run.sh / seed.sh)

run.sh is a thin wrapper over bench/fleet.zen (a Zen program, built on first
use via ~/zenc/zen + cc); the interface below is unchanged. seed.sh remains
the fixture contract every harness shells out to by name.

seed.sh DIR: writes go.mod + stats.go stub (`func Median(xs []float64) float64`
panicking) + stats_test.go; clears exit*/out*.log. Agent operates purely inside
DIR given by `-C`.
run.sh FLEETDIR N PROCPATTERN CMDTEMPLATE: placeholders `{DIR}` → `$F/a$i`,
`{PROMPT}` → fixed Median prompt ("Implement the Median function ... Read the
test file first. Do not modify the tests. Run go test yourself"); runs N
processes concurrently; memory sampler matches binary via `pgrep -x PATTERN`
(binary basename matters); scores pass by `go test ./...` per dir.
CLI contract for agent-zen: `minagent-zen [-C DIR PROMPT] [--stream]
[--fleet N DIR PROMPT]`, exit 0 on success; stable binary name.

## 8. purity.sh

Source must not mention Go/Rust/OCaml/Elixir/Erlang/Pony or sibling agent-*
paths or builder-* (add zen to the SRC/OTH maps when agent-zen lands).
The C floors are extern symbols — fine; keep comments language-pure and spec-
citing, not sibling-citing (UPGRADE §10/§13 rules).

## 9. ORDERED CHECKLIST for every agent-zen milestone

M0 CLI/env surface
  [ ] OPENROUTER_URL env (full endpoint, default https://openrouter.ai/api/v1/chat/completions),
      OPENROUTER_API_KEY honored; plain http:// works; no hardwired host
  [ ] flags: -C DIR, --stream (default off), --fleet N DIR PROMPT; exit codes per §5/§7
M1 request build
  [ ] top-level body keys EXACTLY {model:"stealth/ox-alpha", messages, tools}
  [ ] tools serialize canonically equal to spec/tools.json (bash/read/write/edit verbatim)
  [ ] system prompt = spec/system-prompt.txt bytes (157 chars)
  [ ] POST {URL}/chat/completions, Authorization: Bearer key, correct Content-Length
M2 loop & dispatch
  [ ] POST until finish_reason "stop"; replay history faithfully:
      roles system,user,assistant(content:null + tool_calls id/type/function{arguments string}),
      tool(tool_call_id + content); message counts match per turn
  [ ] dispatch bash (unconfined, cwd-relative), read, write, edit (unique-match replace;
      errors "error: old_string not found" / "not unique (N matches)") returning tool messages
  [ ] confinement: read/write/edit reject absolute paths and any ".." component (tool error); bash exempt
M3 truncation + compaction (pure function, offline tests)
  [ ] attach cap: tool output first 30000 bytes + "..." suffix (yields len==30014 checks)
  [ ] F5 pre-request per §3: budget counts content lens + len(name)+len(arguments);
      step1 unconditional over last-6 window → 500+"...[compacted]" (=514) on old tool contents
      AND old call arguments; step2 fold oldest groups into one "[compacted: earlier turns removed]"
      user msg; protect system, first user, last 6; deterministic byte profile
M4 resilience
  [ ] retry on HTTP 429/5xx AND body {"error":{"code":429}}; resend BYTE-IDENTICAL body;
      jittered backoff; no sleep after final attempt; self-stop at 20 requests, nonzero exit
  [ ] tool errors reported into next request, never crash mid-conversation
M5 streaming (--stream ON only)
  [ ] request gains "stream":true (otherwise identical); SSE parser handles comments/
      keepalives/CRLF/[DONE]/index-keyed chunked tool_calls; assembles exact non-stream shape;
      truncated stream ⇒ decode failure ⇒ retry
M6 wire conformance gate
  [ ] check.sh zen ./minagent-zen → 15 captures in cap-zen, rc==0
  [ ] diff.py cap-go cap-zen → PASS "tools/system/shape identical"; compaction-profile equal
  [ ] validate.py zen ./minagent-zen → all checks pass
  [ ] complete.py-style probes: CONFINED / fleet YES / stream YES(stream flag true)
  [ ] purity: zero cross-language references
M7 fleet
  [ ] --fleet N in ONE process (threads ok), workdirs <dir>/a1..aN seeded by caller,
      aI/exit + aI/agent.log written, per-agent request bytes identical to single mode,
      tolerates HTTP/1.1 keep-alive + interleaved concurrent conversations

## 10. LOC budget estimate (Zen source, excl. C floors & build files)

Anchors: minagent-c ≈ 900 LOC C, agent-go ≈ 550 LOC Go (typed structs — Zen
std.json mirrors that style). Estimate:

| module                                              | LOC |
|-----------------------------------------------------|-----|
| entry/arg parsing (-C/--stream/--fleet/-h)          | ~80 |
| config + env (URL/key/model constants)              | ~40 |
| std.json types (Request/Message/ToolCall/Response)  | ~140|
| tools serialization (4 static schemas → JSON emit)  | ~90 |
| http glue (z_http floor POST wrapper + headers)     | ~50 |
| response parse (non-stream + SSE assembler)         | ~130|
| main loop: retry/backoff/fault classification       | ~70 |
| tool exec: bash floor + read/write/edit impls       | ~150|
| confinement path guard                              | ~35 |
| history Vec + F5 compaction (+ argument truncation) | ~110|
| fleet mode thread spawn + exits/agent.log           | ~80 |
| offline unit tests (F5/edit/confinement/SSE fixture)| ~180|
| TOTAL                                               | ≈1150 ±200|

Implementation ≈800–1000 + ~180 tests. C floors excluded (built separately by
builder-floors). Stay lean: the footprint story requires credibly beating
agent-c's ~900 LOC plus its in-binary floor duplication.
