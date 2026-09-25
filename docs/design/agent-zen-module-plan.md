# agent-zen — implementer-ready module plan

> Historical planning artifact. The implementation has now landed under
> `bench/agent-zen/`; where source and this pre-implementation plan differ,
> the source and mechanical conformance suite are authoritative.

Task card: fleet board `task_0004`. SPEC-ONLY wave: no Zen source was written;
this document IS the deliverable. It incorporates scout-conformance's
mechanical PASS definition (`docs/conformance-checklist.md`, task_0005)
and the marshaling evidence from task_0002. Companion inputs listed in §0.

## 0. Inputs consumed

| Input | What was taken |
|---|---|
| `bench/spec/GOAL.md` | contract definition; builder isolation: write ONLY `bench/agent-zen/` + `bench/runs/zen/` |
| `bench/spec/tools.json` | frozen tools array — canonical-compare target |
| `bench/spec/system-prompt.txt` | 157-byte system prompt, copied verbatim WITHOUT trailing newline |
| `bench/spec/UPGRADE.md` §2/§3/§6 | F6 edit semantics+strings · F5 compaction · OPENROUTER_URL hook |
| `bench/spec/UPGRADE.md` R7.1/R7.2/R9 | path confinement · args-in-budget compaction · SSE + fleet parity |
| `bench/agent-go/main.go` | reference implementation: constants, retry classes, echo rules, log formats |
| `bench/conformance/fleetmock.py` | 15-request scripted conversation; script position derived PER CONVERSATION from count of assistant messages in YOUR request body — never assume global sequencing |
| `docs/conformance-checklist.md` | PINS: body keys exactly {model,messages,tools}; V1–V6; profile lens 514/30014; 60 s wall clock; rc==0; self-stop at 20 requests exit-nonzero |
| `~/zenc/src/std/*` | conventions this plan's signatures follow |
| `docs/ffi-callpath-spec.md` (t_0001) | pending --ffi call-path lowering we depend on |

## 1. Shape of the port

Go reference = 707 LOC / one file / GC runtime. Zen std is capability-shaped
(Env root, law 1: alloc ⇒ Alloc param), so the port splits along std seams:

```
bench/agent-zen/src/
  main.zen      entry, flags over env.argv, env glue, agent loop, [mem] line
  wire.zen      wire types + request serialization (std.json writer)
  reply.zen     non-stream/error-body parsing (std.json reader)
  sse.zen       data:-frame assembly into the exact reply shape
  history.zen   compaction — pure functions (F5 + §7 + R7.2)
  tools.zen     dispatch table, safe_join, bash/read/write/edit
  client.zen    retry/backoff fault classification around the https floor
  floors.zen    extern bodiless declarations + marshaling shims (needs t_0001)
```

Global rules every module obeys:

* **Law 1**: any allocating function takes an `Alloc`. Two arena tiers —
  one long-lived per agent (history/retained strings), one short-lived per
  request attempt (body string, Jsons tree, dispatch scratch) dropped each turn.
* **Starred surface** like `std/json`: public fields/functions starred,
  helpers private.
* **In-band errors**: tool failures are STRINGS returned to the model
  (`dispatch` returns `Res<String, AllocError>`, never fails the process);
  API faults classify through `client.zen`; nothing crashes mid-conversation
  (validate.py V2).
* **Determinism**: request bytes are a pure function of `(cfg, msgs, stream)`;
  all JSON escaping goes through ONE writer path (`wire`, via `write_text`).
* **Purity**: comments cite UPGRADE.md/the contract, never sibling languages
  or agent-* paths (purity.sh greps Go/Rust/OCaml/Elixir/Erlang/Pony).

## 2. Module specs

### 2.1 `src/main.zen` — entry, CLI, env glue

```zen
str, String = std.text
Vec         = std.collections
Alloc       = std.mem
Env         = std.env

Error* = IoError | FsError | AllocError | ArgError

Cfg* = {
    endpoint*:  str,     // OPENROUTER_URL verbatim ?? DEFAULT_ENDPOINT (full URL)
    bearer*:    str,     // OPENROUTER_API_KEY
    model*:     str,     // default "stealth/ox-alpha"
    stream*:    bool,    // --stream, default false
    max_turns*: usize,   // -turns 20  == MAX_REQUESTS cap (V6 self-stop)
    retries*:   usize,   // -retries 8
}

DEFAULT_ENDPOINT*: str = "https://openrouter.ai/api/v1/chat/completions"

main       = (env: Env) Res<i32, Error>
run_agent  = (env: Env, a: Alloc, cfg: Cfg, cwd: str, prompt: str,
              log: Console, out: Console) Res<i32, Error>
report     = (env: Env, log: Console) Res<(), IoError>   // "[mem]" line, §5
```

CLI surface — `minagent-zen [-C DIR] PROMPT [--stream] [-turns N] [-retries N]
[--fleet N DIR PROMPT]`, stable binary basename (run.sh memory sampler greps
it). Flags are parsed MANUALLY over `env.argv` (~40 LOC), not `env.args<Opts>`
— `--fleet` eats three tail arguments and a positional prompt follows a value
flag; the typed schema cannot express that.

Startup order mirrors main.go: flags → `env.var("OPENROUTER_API_KEY")`; empty
⇒ stderr `no OPENROUTER_API_KEY`, exit 1 → OPENROUTER_URL taken VERBATIM as
the full endpoint when set (mock answers any path; plain `http://` works —
UPGRADE §6). No hardwired host anywhere.

### 2.2 `src/wire.zen` — types + request bytes

```zen
ToolCall* = {
    id*:      str,
    typ*:     str,        // "type" on the wire
    fn_name*: str,        // "name"
    fn_args*: str,        // "arguments": RAW json text, never re-encoded
}

Message* = {
    role*:    str,
    content*: str,             // "" ⇒ OMITTED on the wire (omitempty)
    calls*:   Vec<ToolCall>,   // "tool_calls", omitted when empty
    call_id*: str,             // "tool_call_id", omitted when ""
}

build_request* = (a: Alloc, cfg: Cfg, ms: Vec<Message>) Res<String, AllocError>

SYSTEM_PROMPT*: str = /* the 157 system-prompt.txt bytes, no trailing newline */
```

Serialization pins (each mechanically diffed):

* Top-level body keys are EXACTLY `{model:"stealth/ox-alpha", messages,
  tools}` when stream is OFF — no temperature/max_tokens/stream keys. With
  `--stream` ON exactly one extra `"stream":true` appears (ssemock asserts
  `stream is True`).
* Message key order mirrors the Go reference (`role,content,tool_calls,
  tool_call_id`) though diff.py canonicalizes via sort_keys; what BINDS us is
  content equality plus the per-turn shape check over sorted NON-EMPTY field
  names: assistant-with-calls echoes `{role, tool_calls}` (empty/null content
  falls in the ignored set); tool results echo `{role, tool_call_id, content}`
  with `tool_call_id` carrying back `call_1`, `call_2`, … verbatim.
* tool_call object carries exactly `{id, type:"function",
  function:{name, arguments}}`, arguments a compact JSON string.
* Before appending a parsed assistant reply: force `role = "assistant"`
  (providers may omit it); reply `"content":null` decodes to "" and is then
  omitted on echo-back.
* All escaping goes through `std.json.json_write.write_text` — one door.
  OPEN QUESTION Q1 (conformance owner): go's encoding/json HTML-escapes
  `<>&`. If captures are compared DECODED (sort_keys dump implies yes), any
  correct escaper passes; if raw bytes ever get compared literally we must
  replicate `\u003c\u003e\u0026` inside write_text's output post-pass. One
  line changes; nothing else moves.
* TOOLS_JSON built ONCE at startup through the same writer in the exact byte
  spelling of bench/spec/tools.json (elements bash, read, write, edit;
  function keys description,name,parameters; properties sorted). Only its
  canonical form must match, but freezing one spelling keeps six-way diffs
  clean without canonicalization at compare time.

### 2.3 `src/history.zen` — compaction (F5 + §7 + R7.2)

```zen
BUDGET*:     usize = 120000
KEEP_TAIL*:  usize = 6
TOOL_KEEP*:  usize = 500
MARKER*:     str  = "[compacted: earlier turns removed]"
TRUNC_MARK*: str  = "...[compacted]"

msg_size*   = (m: Message) usize   // len(content) + Σ(len(fn_name)+len(fn_args))
total_size* = (ms: Vec<Message>) usize
compact*    = (a: Alloc, ms: Vec<Message>) Res<Vec<Message>, AllocError>
```

Pure function of the message list (offline-testable); clones into a fresh Vec
on the caller's arena so the input survives for logging. Verified pin from
cap-go: after scenario `tools`, five aged bash tool messages AND the aged
write ARGUMENT all sit at length exactly **514** = 500 + len(TRUNC_MARK).

1. **Step 1 — UNCONDITIONAL** (spec §7: no budget gate, no early exit): for
   every index `i < len(ms)-6`, truncate TOOL-role content to its first 500
   BYTES + TRUNC_MARK, and truncate every tool_call `fn_args` >500 bytes the
   same way (R7.2). Byte slicing, UTF-8 boundaries NOT respected — matches
   Go `[]byte` semantics the profile was re-baselined on.
2. **Step 2 — only if total_size still > BUDGET**: walk from index 2 (past
   system msg + first user msg), skipping ONE message if it is already MARKER;
   delete (assistant, tool*) groups whose end stays inside `len-KEEP_TAIL`;
   if anything was dropped and no marker existed, insert ONE user MARKER at
   the walk position. Scenario `tools` never reaches step 2 (~3 KB final) —
   tested offline with synthetic oversized histories instead.

`fn_args` truncation keeps the RAW json prefix — never re-encoded — which is
exactly why wire stores arguments as text.

### 2.4 `src/reply.zen` — response/error parsing

```zen
ApiError* = { message*: str, code*: i64 }

Reply* = OkBody(Body) | ErrBody(ApiError)
Body*  = { msg*: Message, finish*: str }   // choices[0].finish_reason

parse_reply* = (tree :: Jsons, id: JsonId) Res<Reply, JsonFault>
parse_body*  = (tree :: Jsons, id: JsonId) Res<Option<Body>>  // 0 choices ⇒ None
```

Reads through `Jsons.field/item/at`: top-level `error{message,code}` first,
then `choices[0].message.{role,content,tool_calls[]}` +
`choices[0].finish_reason`. Pins:

* `"content": null` ⇒ `""`; missing role stays "" (caller forces assistant).
* `tool_calls[i].arguments` kept as decoded TEXT (`Json.Text` payload);
  numbers untouched (std keeps a number's lexeme).
* Body-level error CAN arrive on HTTP 200 → `ErrBody`; this is how V5's
  body-429 enters the SAME retry classifier as HTTP status faults.
* Each attempt parses into a FRESH `Jsons` arena — nothing persists across
  attempts, so the stale-error-across-retries validator bug is structurally
  impossible here.

### 2.5 `src/sse.zen` — streaming assembly (R9.STREAM)

```zen
assemble_sse* = (a: Alloc, buf: str) Res<Option<Body>, ()>
```

With `--stream`: request gains `"stream":true` (wire adds it, position after
messages); response is text/event-stream. The http floor buffers the whole
body before returning (§8), so the assembler sees one complete buffer;
progressive rendering is NOT part of conformance (the freeze binds assembled
shape + retry class). Line discipline mirrors main.go assembleSSE:

* split on `\n`, tolerate `\r` suffixes, skip blanks/comments (`:KEEPALIVE`)
  and event/retry fields silently; `data:` payloads trimmed; `[DONE]` ends.
* each payload parsed by a fresh Reader over one shared scratch arena.
* delta merge: content concatenates; tool_calls accumulate in
  `Vec<(i32, ToolCall)>` keyed by delta `index` — new index creates an entry
  with typ="function"; late non-empty id/type overwrite; fn_name and fn_args
  CONCATENATE across chunks (mock splits "ba"+"sh" and mid-string json args).
* last non-empty finish_reason wins.
* stream ending WITHOUT finish_reason (mid-JSON cut, bare [DONE]) ⇒ decode-
  class failure ⇒ retried with identical backoff.
* a mid-stream `error` object returns ErrBody ⇒ classification downstream is
  byte-identical to non-streaming.

### 2.6 `src/tools.zen` — dispatch + the four tools

```zen
ToolArgs* = {
    cmd*:        str,
    path*:       str,
    content*:    str,
    old_string*: str,
    new_string*: str,
}
decode_args* = (tree :: Jsons, id: JsonId) Res<ToolArgs>  // absent field ⇒ ""

dispatch*   = (env: Env, a: Alloc, cwd: str, name: str, args_json: str)
              Res<String, AllocError>
safe_join*  = (cwd: str, p: str) Res<Option<str>>  // None ⇒ confined refusal

TOOL_OUTPUT_LIMIT*: usize = 30000
LOG_ARG_LIMIT*:     usize = 120
TRUNC_SUFFIX*:      str   = "...[truncated]"
```

Dispatch = match on `name` with arms bash/read/write/edit and a default arm
returning `unknown tool NAME`. Argument decode failure returns
`bad arguments: …` in-band. Every output passes through
`truncate(out, TOOL_OUTPUT_LIMIT)` BEFORE insertion into history — V1 pins a
captured tool message at len==**30014** exactly; the stderr trace prints
args capped at LOG_ARG_LIMIT.

Exact-string pins (validate.py V2 matches lowercase substrings):

| situation | return text |
|---|---|
| abs path or any `/../` component (read/write/edit ONLY) | `error: path escapes working directory: <path>` |
| edit: 0 occurrences | `error: old_string not found` |
| edit: >1 occurrences | `error: old_string is not unique (N matches)` |
| edit success | `edited <path>` |
| write success | `wrote <path>` |
| bash nonzero exit | `exit error: exit status <n>\n<combined output>` |

File tools go through `env.fs.read/write` — no C floor involved. R7.1
confine: reject absolute paths AND any slash-delimited component equal to
".." BEFORE joining (probe_confine + pathescape.py check ../escape, /abs,
and that sibling-fleet files stay untouched); bash stays unconfined by design.
edit counts non-overlapping byte occurrences of old_string, replaces the
FIRST occurrence only (Go Replace(s,old,new,1)), rewrites whole file.
bash delegates to the exec floor (§8).

### 2.7 `src/client.zen` — retry/backoff state machine

```zen
CallFault* = Transport(str)
           | Http(i32, str)     // status + body head
           | Api(i64, str)      // body-level error
           | Decode(str)

call*    = (env: Env, endpoint: str, bearer: str, body: str,
            retries: usize, stream: bool) Res<Option<Body>, CallFault>
backoff* = (env: Env, attempt: usize) ()  // threads.sleep(min(1<<attempt s, 30 s))
```

Attempt loop `attempt ≤ retries`, classes copied from main.go: transport
fault / HTTP 429 or ≥500 / undecodable body / SSE assemble failure /
body-level code-429 ALL retry; any other body-level error fails immediately.
Headers `Authorization: Bearer <key>`, `Content-Type: application/json`.
V3/V4/V5 demand the RETRIED BODY BE BYTE-IDENTICAL — trivially satisfied:
history is untouched between attempts and the body string is rebuilt from the
same immutable Vec (or reused outright). Backoff sleeps 2^attempt seconds
capped at 30 s via `env.threads.sleep`; sleep skipped after the FINAL attempt
(R7.4 hygiene — timing-invisible but free). NOTE for conformance owner (Q2):
checklist M4 mentions "jittered backoff"; UPGRADE R7.3 scoped jitter to
agent-rs only, and main.go uses plain exponential — we follow the reference;
diff.py cannot observe timing either way. Timing honesty: each attempt is one
synchronous floor call bounded by its internal curl timeout (§8).

### 2.8 `src/floors.zen` — extern door (needs t_0001/t_0003 landed)

```zen
// Bodiless declarations, syntax proven in src/ffismoke.zen. Signatures are
// spelled against the VERIFIED marshaling table, NOT guesswork:
//   str lowers to zg_str{u8*,len} BY VALUE, unterminated → floors take
//   (Ptr<u8>, usize) pairs; usize=size_t; i32=int32_t; Ptr<T>=T*.
z_exec_raw  = (cmd_ptr: Ptr<u8>, cmd_len: usize,
               dst: Ptr<u8>, cap: usize, written: Ptr<usize>,
               exit_code: Ptr<i32>) i32
z_https_raw = (url_ptr: Ptr<u8>, url_len: usize,
               bearer_ptr: Ptr<u8>, bearer_len: usize,
               body_ptr: Ptr<u8>, body_len: usize,
               dst: Ptr<u8>, cap: usize, written: Ptr<usize>,
               status: Ptr<i32>) i32
```

All floors answer plain i32 status codes (marshaling table: returning a Zen
Res would force C to assemble a tag union — rejected). Thin wrappers convert
to `Res<…>` and copy captured bytes into the CALLING arena (`Vec.reserve` +
caller-buffered pattern below), so every allocation stays Zen-owned and no
pointer outlives the call. Overflow protocol: floor returns needed length in
`written`, caller regrows and retries once — removes z_free entirely.




## 3. Agent loop (`main.run_agent`)

```
msgs = [system(SYSTEM_PROMPT), user(prompt)]
for turn in 0..max_turns-1:
    msgs  = compact(msgs)                       // pure, §2.3
    body  = build_request(cfg, msgs)
    reply = client.call(...)                    // retries inside
    Transport/Api fault → log "failed: <err>", exit 1
    zero choices        → log "no choices",     exit 1
    force role "assistant"; append reply.msg to msgs
    no tool calls       → println(content) to STDOUT, report(log), exit 0
    for each tc in reply.msg.calls:
        out = dispatch(cwd, tc.fn_name, tc.fn_args)
        log  "· name(<args ≤120b>) -> N bytes"
        append Message{role:"tool", call_id: tc.id,
                       content: truncate(out, TOOL_OUTPUT_LIMIT)}
log "turn limit"; report(log); exit 1
```

STDOUT carries ONLY the final answer; everything else is diagnostics on
STDERR — the two-stream discipline std/env demands. V6: the turn cap makes
the loop self-stop after 20 REQUESTS with nonzero exit even against a mock
that never stops calling tools.

Fleet mode (`--fleet N DIR PROMPT`): N agents in ONE process (see §6), each
slot workdir `<DIR>/aI` (MkdirAll'd), conversation logged whole into
`<aI>/agent.log`, final act writes `"<code>\n"` into `<aI>/exit`. Per-agent
wire behavior byte-identical to single mode; probe_fleet checks a1/exit +
a2/exit exist with rc==0.

## 4. `[mem]` report line

Format scrape-compatible: `[mem] RSS=%.1fM PSS=%.1fM heap=%.1fM threads=%d`
— RSS/PSS parsed from `/proc/self/smaps_rollup` via `env.fs.read` (no new
floor); `heap=` counts bytes handed out by this agent's arena chain (one
counter); `threads=1` solo, live-slot count in fleet mode. Q3 for conformance
owner: harness scrapers key on `RSS=`/`PSS=` — confirm the goroutines→threads
token rename is tolerated before Phase 1 freezes it.

## 5. Memory strategy

* One LONG-LIVED arena per agent: history Vec, every retained message string,
  config copies — never freed mid-run; that IS the retention set.
* One SHORT-LIVED arena per request attempt: body string, Jsons tree, reader
  garbage, dispatch scratch — dropped wholesale each turn.
* Fleet multiplies per-slot arenas; floors share nothing mutable. Compaction
  bounds the retained side while the per-turn arena bounds the transient side;
  together those cover every growth vector scenario `tools` exercises
  (200 KB bash padding ×5 turns hits both).

## 5b. Offline test battery (before any network)

1. compaction fixtures: budget respected; ordering preserved; system+first-
   user+last-6 intact; marker inserted once; aged tool contents AND aged args
   land at len 514 exactly; synthetic over-budget history drives step 2.
2. edit/confinement unit cases: 0/1/N occurrence triage; replace-first-only;
   /abs, ../esc, mid-path .. rejected; normal relative path passes.
3. request-byte snapshot: golden file for build_request over a scripted mini-
   history (canonical tools bytes, system prompt, omission rules).
4. reply/SSE fixtures: mock-shaped success; content:null; body-level error;
   index-keyed chunked tool_calls ("ba"+"sh" style); truncated stream ⇒
   decode-retry class.
5. arg decoding: tools.json-shaped objects; missing fields tolerate "".




## 6. Fleet concurrency carrier — resolved by checklist M7

R9.FLEET demands N agents in ONE PROCESS; M7 adds "(threads ok)" and
probe_fleet requires `--fleet 2 <dir> probe` to produce a1/exit + a2/exit.

* **Primary: `env.threads.spawn`** — thread-per-slot, body = full run_agent
  with its own long-lived arena. Compiler note says spawn currently REFUSES at
  the backend (floor pending upstream). One pthread floor + escaping-closure
  ABI work sits between here and fleet.
* **Fallback rejected**: fork/exec fan-out via an extra floor would satisfy
  probe_fleet's file checks but violates R9.FLEET's letter ("ONE process") —
  only acceptable if the thread floor slips AND the lead signs off on an
  honest `carrier=fork/exec processes` report.

Sequencing answer: single-agent phases need NOTHING from threads; fleet lands
last, gated on the compiler owner. Zero signatures in this plan change with
the carrier choice — the seam is inside main.zen.

## 7. Floor interface contract for task_0006 (builder-floors)

Conformance needs exactly TWO floors: z_http POST wrapper + z_exec for bash;
read/write/edit ride std.fs. The drafts floated earlier assumed const char*
everywhere + malloc'd returns; three corrections, each grounded in the
verified marshaling table:

1. **str ≠ char\*** — a Zen str lowers to the 16-byte fat struct zg_str,
   NOT NUL-terminated. Plain C-string floors are reachable only as
   `(Ptr<u8>, usize)` pairs with copy+terminate INSIDE the floor if needed.
2. **Caller-buffered returns** — dst/cap/written out-params keep every byte
   Zen-owned; overflow answered once with required length; no z_free across
   the boundary.
3. **popen cannot do per-call cwd NOR combined output** — main.go resets Dir
   per command and captures stdout+stderr merged. A naive popen also leaks a
   model-issued `cd` into the NEXT call's cwd (silent wire deviation). Spec:
   pipe()+fork()+child setsid/fchdir(dir)/execv("/bin/bash","-c",cmd),
   dup2(stderr→pipe), read-until-EOF with 10 MB cap, waitpid → exit_code.

Requested revised signatures (C99):

```c
/* bash -c cmd, cwd = dir (-1: inherit), COMBINED output captured */
int z_exec(const char *dir, size_t dir_len,
           const char *cmd, size_t cmd_len,
           char *dst, size_t cap, size_t *written,
           int *exit_code, size_t *needed_len);

/* one-shot HTTPS/HTTP POST, Bearer auth, full-body response */
int z_https_post(const char *url, size_t url_len,
                 const char *bearer, size_t bearer_len,
                 const char *body, size_t body_len,
                 char *dst, size_t cap, size_t *written,
                 int *status, size_t *needed_len);
```

Status discipline both share: 0 ok · ZERR_TOOLONG (needed_len set) · negative
floor fault; exit_code/status remain valid on partial capture so the caller
degrades gracefully instead of dead-ending the conversation. Pooling honesty:
one-shot easy-handles give conn-per-turn; report says `transport=h1 one-shot`
until a shared-multi-handle iteration exists. curl timeout internally 180 s,
but check.sh wall clock is 60 s — floor default timeout should be ≤50 s so a
stalled endpoint consumes retries, not the whole budget.

## 8. Coordination notes

* **t_0001/t_0003 owners** (--ffi call-path): floors.zen compiles ONLY after
  your landing; every other module + all offline suites compile TODAY.
  Sequencing reflected in §9 phases.
* **scout-conformance** — your checklist removed my original Q1–Q3 unknowns
  except two: Q1 HTML-escaping of `<>&` (decoded-compare assumed); Q2 plain-
  exponential vs "jittered backoff" wording in your M4 (reference uses plain
  2^attempt; R7.3 was agent-rs-scoped); Q3 [mem] token rename
  goroutines→threads.
* **builder-floors**: §7 supersedes the malloc-return draft signatures on
  your task_0006 card.

## 9. Phases + LOC budget

Phase 1 (offline green): wire/reply/history/tools(read/write/edit)/main +
compaction/edit/snapshot suites. No ffi dependency.
Phase 2 (wired agent): floors.zen post t_0001/t_0003; client; bash via floor;
full mock conversation via fleetmock; V1–V6 against validate.py; ONE seeded
live run.
Phase 3 (parity): sse suite + --stream; fleet on env.threads.spawn.

LOC alignment with checklist §10 (≈1150 ±200 incl. ~180 test LOC): source
modules land ~800–1000 — entry/env ~120 · wire+tools-serialization ~230 ·
reply+sse ~220 · loop+retry/backoff ~150 · tool execs+confinement ~185 ·
history/F5 ~110 · fleet spawn glue ~80 (deferred) · floors shims ~60.

FOOTPRINT GOAL worth keeping visible: credible beat of agent-c (~900 LOC +
in-binary floor duplication) while staying readable per UPGRADE §1 — prefer
readability over any golf that risks the freeze.
