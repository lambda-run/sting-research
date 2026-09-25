## minagent: a minimal coding agent — the claim that an agent is just HTTP +
## tool calling + JSON, taken literally in Nim. It speaks the OpenRouter
## chat-completions protocol, exposes four tools (bash, read, write, edit), and
## loops until the model answers without a tool call or the turn limit is hit.
##
## The contract lives in bench/spec (tools.json, system-prompt.txt) and
## bench/UPGRADE.md: the loop, retry with capped jittered backoff (R7.3, R7.4),
## deterministic history compaction (F5, R7.2), the edit tool (F6), the
## OPENROUTER_URL hook (§6), SSE streaming and fleet mode (R9). Every
## user-visible string, limit, and request byte below is part of that contract;
## conformance is checked mechanically against captured request bytes.

import std/[json, os, strutils, posix, random, times, httpclient]

# glibc allocator tuning (see main). M_ARENA_MAX caps the number of per-thread
# arenas — glibc otherwise spins up as many as 8×ncores, and a fleet with one
# thread per agent pays a fresh arena's reserved pages for each.
var M_ARENA_MAX {.importc, header: "<malloc.h>", nodecl.}: cint
proc mallopt(param, value: cint): cint {.importc, header: "<malloc.h>".}

# Process-spawning primitives the posix module leaves out. `environ` is the
# live environment block, handed to the child unchanged; pipe2 with O_CLOEXEC
# creates both pipe ends close-on-exec atomically (see runBash).
var environ {.importc, header: "<unistd.h>".}: cstringArray
proc pipe2(fds: var array[2, cint], flags: cint): cint {.
  importc, header: "<unistd.h>".}

const
  defaultEndpoint = "https://openrouter.ai/api/v1/chat/completions"
  systemPrompt* = "You are a coding agent. Use the tools to inspect and edit " &
    "files in the working directory. When the task is done, reply with a " &
    "short summary and no tool call."
  defaultModel = "stealth/ox-alpha"

  maxTurns = 20
  maxRetries = 8            # retries AFTER the first attempt: 9 attempts total
  maxBackoff = 30           # seconds; base delay is min(2^attempt, 30), jittered
  ioTimeoutMs = 180_000

  toolOutputLimit* = 30_000 # bytes of tool output relayed to the model
  logArgLimit = 120         # bytes of tool arguments echoed to the diagnostics log
  truncSuffix* = "...[truncated]"
  maxToolCalls = 64         # sanity bound on a streamed tool_call index

  # Compaction contract (UPGRADE.md §3, §7, R7.2). Every value here is
  # load-bearing for byte-identical cross-language requests.
  budget = 120_000          # max total budget-metric bytes per request
  keepTail = 6              # trailing messages compaction never touches
  toolKeep = 500            # bytes kept from a compacted result or argument string
  marker = "[compacted: earlier turns removed]"
  compactMark = "...[compacted]"

# ---- wire model ----
#
# The echo back to the API is deliberately restricted to role/content/tool_calls
# (plus a tool result's id); these typed records model exactly those fields, so
# provider-only extras are dropped and the request bytes stay canonical.

type
  ToolCall* = object
    id*: string
    kind*: string      # serialized as "type"; always "function"
    name*: string      # function.name
    arguments*: string # function.arguments (raw JSON string)

  Message* = object
    role*: string
    content*: string
    toolCalls*: seq[ToolCall]
    toolCallId*: string

  # How one request attempt was classified.
  Outcome* = enum okReply, retry, fail

  Config* = object
    endpoint*, key*, model*: string
    stream*: bool

# ---- JSON (de)serialization ----

proc toWire(m: Message): JsonNode =
  ## One message as the API expects it. Empty fields are omitted: an absent
  ## key and an empty value are equivalent to the conformance shape check, and
  ## omitting keeps the bytes minimal.
  result = %*{"role": m.role}
  if m.content.len > 0:
    result["content"] = %m.content
  if m.toolCalls.len > 0:
    var calls = newJArray()
    for tc in m.toolCalls:
      calls.add %*{
        "id": tc.id, "type": tc.kind,
        "function": {"name": tc.name, "arguments": tc.arguments}}
    result["tool_calls"] = calls
  if m.toolCallId.len > 0:
    result["tool_call_id"] = %m.toolCallId

proc parseAssistant(msg: JsonNode): Message =
  ## The model's reply, reduced to the wire fields. A tool call keeps whatever
  ## id/type/name the provider sent; content defaults to empty.
  result = Message(role: "assistant", content: msg{"content"}.getStr(""))
  let calls = msg{"tool_calls"}
  if calls == nil or calls.kind != JArray:
    return
  for tc in calls:
    let fn = tc{"function"}
    result.toolCalls.add ToolCall(
      id: tc{"id"}.getStr(""),
      kind: tc{"type"}.getStr("function"),
      name: fn{"name"}.getStr(""),
      arguments: fn{"arguments"}.getStr(""))

proc stringParam(desc: string): JsonNode =
  %*{"type": "string", "description": desc}

proc buildTools*(): JsonNode =
  ## The four tool schemas, byte-for-byte the contract in bench/spec/tools.json.
  ## Built fresh per agent so fleet threads never share a mutable node.
  %*[
    {"type": "function", "function": {
      "name": "bash",
      "description": "Run a shell command in the working directory.",
      "parameters": {"type": "object",
        "properties": {"cmd": stringParam("the command")},
        "required": ["cmd"]}}},
    {"type": "function", "function": {
      "name": "read",
      "description": "Read a file.",
      "parameters": {"type": "object",
        "properties": {"path": stringParam("relative path")},
        "required": ["path"]}}},
    {"type": "function", "function": {
      "name": "write",
      "description": "Write a file, replacing it entirely.",
      "parameters": {"type": "object",
        "properties": {
          "path": stringParam("relative path"),
          "content": stringParam("full contents")},
        "required": ["path", "content"]}}},
    {"type": "function", "function": {
      "name": "edit",
      "description": "Replace an exact string in a file. The old string must appear exactly once.",
      "parameters": {"type": "object",
        "properties": {
          "path": stringParam("relative path"),
          "old_string": stringParam("exact text to replace"),
          "new_string": stringParam("replacement text")},
        "required": ["path", "old_string", "new_string"]}}}]

proc requestBody*(model: string, msgs: seq[Message], tools: JsonNode,
                  stream: bool): string =
  ## The compact request body. Top-level keys are exactly model/messages/tools;
  ## "stream": true is added only under --stream (R9).
  var arr = newJArray()
  for m in msgs:
    arr.add toWire(m)
  var req = %*{"model": model, "messages": arr, "tools": tools}
  if stream:
    req["stream"] = %true
  $req # compact JSON

# ---- small helpers ----

proc truncTo*(s: string, limit: int, suffix: string): string =
  ## First `limit` bytes of s plus `suffix` when it had to cut; s unchanged
  ## otherwise. Byte-exact, since the conformance profile pins these lengths.
  if s.len > limit: s[0 ..< limit] & suffix
  else: s

# ---- tools ----

proc pathEscapes(path: string): bool =
  ## R7.1: the file tools honor their advertised "relative path" contract. A
  ## path escapes when it is absolute or any component is "..". bash is left
  ## unconfined by design (arbitrary execution is its purpose).
  if path.len > 0 and path[0] == '/':
    return true
  for seg in path.split('/'):
    if seg == "..":
      return true
  false

proc runBash(cwd, cmd: string): string =
  ## Runs cmd via `bash -c` in cwd, returning combined stdout+stderr; a nonzero
  ## exit is reported in-band with an "exit error:" prefix so the model sees it.
  ##
  ## Uses posix_spawn rather than fork/exec: glibc spawns via
  ## clone(CLONE_VM|CLONE_VFORK), so a fleet of many threads never inherits an
  ## allocator lock another thread was holding at spawn time (a plain fork under
  ## threads can deadlock the child that way). posix_spawn has no working-dir
  ## step, so the spawned shell cd's into cwd itself before running the command.
  ##
  ## The pipe is created close-on-exec so a child another fleet thread spawns
  ## concurrently cannot inherit this pipe's write end; if it could, this
  ## reader would see no EOF until that unrelated child exited too. The dup2
  ## actions onto fds 1 and 2 clear the flag on the copies the child keeps.
  var fds: array[2, cint]
  if pipe2(fds, O_CLOEXEC) != 0:
    return "error: pipe failed"
  var actions: Tposix_spawn_file_actions
  var attr: Tposix_spawnattr
  discard posix_spawn_file_actions_init(actions)
  discard posix_spawnattr_init(attr)
  discard posix_spawn_file_actions_adddup2(actions, fds[1], 1)
  discard posix_spawn_file_actions_adddup2(actions, fds[1], 2)
  let shell = getEnv("AGENT_SHELL", "bash")
  var argv = allocCStringArray(
    [shell, "-c", "cd \"$1\" || exit 127; exec bash -c \"$2\"", "bash", cwd, cmd])
  var pid: Pid
  let rc = posix_spawnp(pid, shell.cstring, actions, attr, argv, environ)
  discard posix_spawn_file_actions_destroy(actions)
  discard posix_spawnattr_destroy(attr)
  deallocCStringArray(argv)
  discard close(fds[1]) # parent keeps only the read end
  if rc != 0:
    discard close(fds[0])
    return "error: spawn failed"
  var output = ""
  var buf: array[8192, char]
  while true:
    let n = read(fds[0], addr buf[0], buf.len)
    if n < 0 and errno == EINTR:
      continue
    if n <= 0:
      break
    let start = output.len
    output.setLen(start + n)
    copyMem(addr output[start], addr buf[0], n)
  discard close(fds[0])
  var status: cint
  while waitpid(pid, status, 0) < 0 and errno == EINTR:
    discard
  let code = if WIFEXITED(status): WEXITSTATUS(status).int
             else: 128 + WTERMSIG(status).int
  if code != 0:
    return "exit error: exit status " & $code & "\n" & output
  output

proc readTool(cwd, path: string): string =
  if pathEscapes(path):
    return "error: path escapes working directory: " & path
  try:
    readFile(cwd / path)
  except CatchableError as e:
    "error: " & e.msg

proc writeTool(cwd, path, content: string): string =
  if pathEscapes(path):
    return "error: path escapes working directory: " & path
  try:
    writeFile(cwd / path, content)
    "wrote " & path
  except CatchableError as e:
    "error: " & e.msg

proc editTool*(cwd, path, oldStr, newStr: string): string =
  ## F6: replaces the single exact occurrence of oldStr with newStr, requiring
  ## exactly one match so an ambiguous patch is never applied silently.
  if pathEscapes(path):
    return "error: path escapes working directory: " & path
  var content: string
  try:
    content = readFile(cwd / path)
  except CatchableError as e:
    return "error: " & e.msg
  let n = content.count(oldStr)
  if n == 0:
    return "error: old_string not found"
  if n > 1:
    return "error: old_string is not unique (" & $n & " matches)"
  try:
    writeFile(cwd / path, content.replace(oldStr, newStr))
  except CatchableError as e:
    return "error: " & e.msg
  "edited " & path

proc dispatch*(cwd, name, argsJson: string): string =
  ## Runs one tool call and returns the string relayed to the model. Failures
  ## are reported in-band, never raised: the model is expected to adapt.
  let args = try: parseJson(argsJson)
             except CatchableError as e: return "bad arguments: " & e.msg
  case name
  of "bash": runBash(cwd, args{"cmd"}.getStr(""))
  of "read": readTool(cwd, args{"path"}.getStr(""))
  of "write": writeTool(cwd, args{"path"}.getStr(""), args{"content"}.getStr(""))
  of "edit": editTool(cwd, args{"path"}.getStr(""),
                      args{"old_string"}.getStr(""), args{"new_string"}.getStr(""))
  else: "unknown tool " & name

# ---- context compaction (F5) ----

proc msgSize(m: Message): int =
  ## Budget contribution of one message (R7.2): content bytes plus, per tool
  ## call, the bytes of its function name and raw arguments. Arguments must
  ## count — a fat write/edit payload lives in tool_calls, not content, and
  ## would otherwise evade compaction unboundedly.
  result = m.content.len
  for tc in m.toolCalls:
    result += tc.name.len + tc.arguments.len

proc totalSize(msgs: seq[Message]): int =
  for m in msgs:
    result += msgSize(m)

proc compact*(msgs: seq[Message]): seq[Message] =
  ## Pure function bounding the conversation's budget size.
  ##
  ## Step 1 unconditionally shrinks every tool result — and every assistant
  ## tool-call argument (R7.2) — older than the last keepTail messages to its
  ## first toolKeep bytes plus a marker. No budget gate and no early exit (§7):
  ## determinism requires it be a pure function of the message list.
  ##
  ## Step 2, only if still over budget, removes the oldest (assistant, tool*)
  ## turn groups after the first user message, leaving a single marker message
  ## in their place. Never removed: the system message, the first user message,
  ## the last keepTail messages.
  result = msgs # seq assignment copies; the input is never mutated
  for i in 0 ..< max(0, result.len - keepTail):
    if result[i].role == "tool" and result[i].content.len > toolKeep:
      result[i].content = result[i].content[0 ..< toolKeep] & compactMark
    for j in 0 ..< result[i].toolCalls.len:
      if result[i].toolCalls[j].arguments.len > toolKeep:
        result[i].toolCalls[j].arguments =
          result[i].toolCalls[j].arguments[0 ..< toolKeep] & compactMark
  if totalSize(result) <= budget:
    return

  var i = 2 # past the system message and the first user message
  let hasMarker = i < result.len and result[i].content == marker
  if hasMarker:
    inc i
  var dropped = false
  while totalSize(result) > budget and i < result.len - keepTail and
        result[i].role == "assistant":
    var j = i + 1
    while j < result.len and result[j].role == "tool":
      inc j
    if j > result.len - keepTail: # group reaches into the protected tail
      break
    for k in countdown(j - 1, i):
      result.delete(k)
    dropped = true
  if dropped and not hasMarker:
    result.insert(Message(role: "user", content: marker), i)

# ---- SSE streaming (R9) ----

proc assembleSSE*(body: string, msg: var Message): (Outcome, string) =
  ## Accumulates a text/event-stream body into the exact non-streaming Message
  ## shape, so history, compaction, dispatch and every later request byte are
  ## unchanged. Non-data lines (comments, keepalives, blanks) are skipped and
  ## CRLF tolerated; "data: [DONE]" ends the stream. Deltas merge: content
  ## appends, tool calls key by index with name/arguments concatenated. A
  ## stream that ends without a finish_reason — a mid-JSON cut or a bare [DONE]
  ## included — is a decode-class failure the caller retries.
  var content = ""
  var calls: seq[ToolCall]
  var finish = ""
  for raw in body.splitLines():
    let line = raw.strip(leading = false, trailing = true, chars = {'\r'})
    if not line.startsWith("data:"):
      continue
    let payload = line[5 .. ^1].strip()
    if payload == "[DONE]":
      break
    let chunk = try: parseJson(payload)
                except CatchableError: return (retry, "decode: bad SSE payload")
    let err = chunk{"error"}
    if err != nil and err.kind == JObject:
      let code = err{"code"}.getInt()
      return ((if code == 429: retry else: fail), "api error " & $code)
    let choices = chunk{"choices"}
    if choices == nil or choices.kind != JArray or choices.len == 0:
      continue
    let choice = choices[0]
    let fr = choice{"finish_reason"}
    if fr != nil and fr.kind == JString:
      finish = fr.getStr
    let delta = choice{"delta"}
    content &= delta{"content"}.getStr("")
    let deltaCalls = delta{"tool_calls"}
    if deltaCalls != nil and deltaCalls.kind == JArray:
      for d in deltaCalls:
        let idx = d{"index"}.getInt()
        if idx < 0 or idx >= maxToolCalls: # bounds the seq a bad index grows
          return (retry, "decode: bad tool_call index " & $idx)
        while calls.len <= idx:
          calls.add ToolCall(kind: "function")
        if d{"id"}.getStr("").len > 0: calls[idx].id = d{"id"}.getStr
        if d{"type"}.getStr("").len > 0: calls[idx].kind = d{"type"}.getStr
        let fn = d{"function"}
        calls[idx].name &= fn{"name"}.getStr("")
        calls[idx].arguments &= fn{"arguments"}.getStr("")
  if finish.len == 0:
    return (retry, "decode: stream ended without finish_reason")
  msg = Message(role: "assistant", content: content, toolCalls: calls)
  (okReply, "")

# ---- API client ----

proc classifyJson*(raw: string, msg: var Message): (Outcome, string) =
  ## Classifies a non-streaming reply. Undecodable bodies retry; a body-level
  ## api error retries only on 429; anything else is the assistant reply.
  let resp = try: parseJson(raw)
             except CatchableError as e: return (retry, "decode: " & e.msg)
  let err = resp{"error"}
  if err != nil and err.kind == JObject:
    let code = err{"code"}.getInt()
    return ((if code == 429: retry else: fail), "api error " & $code)
  let choices = resp{"choices"}
  if choices == nil or choices.kind != JArray or choices.len == 0:
    return (fail, "no choices")
  msg = parseAssistant(choices[0]{"message"})
  (okReply, "")

proc attempt(cfg: Config, body: string, msg: var Message): (Outcome, string) =
  ## One request attempt over a fresh connection (closed on return, as the
  ## contract's per-request framing expects). Transport errors, HTTP 429/5xx
  ## and decode failures are retryable; a non-429 api error is permanent.
  let headers = newHttpHeaders({
    "Authorization": "Bearer " & cfg.key, "Content-Type": "application/json"})
  let client = newHttpClient(timeout = ioTimeoutMs)
  defer: client.close()
  var resp: Response
  try:
    resp = client.request(cfg.endpoint, HttpPost, body, headers)
  except CatchableError as e:
    return (retry, "network error: " & e.msg)
  let code = resp.code.int
  if code == 429 or code >= 500:
    return (retry, "http " & $code)
  if cfg.stream:
    assembleSSE(resp.body, msg)
  else:
    classifyJson(resp.body, msg)

proc backoffMs*(attemptNo: int, rng: var Rand): int =
  ## R7.3 full jitter: with base = min(2^attempt, maxBackoff) seconds, sleep
  ## base/2 + rand(0..base/2), so a fleet rate-limited together does not retry
  ## in lockstep. rng is per agent, so slots never share a sequence.
  let base = min(1 shl attemptNo, maxBackoff) * 1000
  base div 2 + rng.rand(base div 2)

proc callModel(cfg: Config, body: string, logF: File,
               rng: var Rand): (bool, Message) =
  ## Runs one request with the full retry budget and capped jittered backoff,
  ## logging why each attempt failed. R7.4: no sleep after the final attempt.
  var msg: Message
  for a in 0 .. maxRetries:
    let (outcome, reason) = attempt(cfg, body, msg)
    case outcome
    of okReply:
      return (true, msg)
    of fail:
      logF.writeLine("failed: " & reason)
      return (false, msg)
    of retry:
      if a == maxRetries:
        logF.writeLine("failed: " & reason & " (retries exhausted)")
        return (false, msg)
      logF.writeLine("retry " & $(a + 1) & "/" & $maxRetries & ": " & reason)
      sleep(backoffMs(a, rng))

# ---- the agent loop ----

proc runAgent(cfg: Config, cwd, prompt: string, outF, logF: File): int =
  ## Runs one conversation in cwd. The final answer goes to outF, diagnostics
  ## to logF. Returns 0 when the model finishes, 1 on API failure or turn cap.
  var msgs = @[
    Message(role: "system", content: systemPrompt),
    Message(role: "user", content: prompt)]
  let tools = buildTools()
  # Per-agent jitter seed: wall clock mixed with the thread id, so fleet slots
  # started in the same instant still diverge. initRand rejects a zero seed.
  let now = getTime()
  var rng = initRand((now.toUnix * 1_000_000_000 + now.nanosecond) xor
                     int64(getThreadId()) or 1)

  for _ in 0 ..< maxTurns:
    msgs = compact(msgs)
    let body = requestBody(cfg.model, msgs, tools, cfg.stream)
    let (ok, reply) = callModel(cfg, body, logF, rng)
    if not ok:
      return 1
    msgs.add reply

    if reply.toolCalls.len == 0: # no tool call means the model is done
      outF.writeLine(reply.content)
      return 0
    for tc in reply.toolCalls:
      let output = dispatch(cwd, tc.name, tc.arguments)
      logF.writeLine("· " & tc.name & "(" &
        truncTo(tc.arguments, logArgLimit, truncSuffix) & ") -> " &
        $output.len & " bytes")
      msgs.add Message(role: "tool", toolCallId: tc.id,
                       content: truncTo(output, toolOutputLimit, truncSuffix))
  logF.writeLine("turn limit")
  1

# ---- fleet mode (R9): N agents, one process, one thread each ----

type FleetSlot = object
  cfg: Config    # each slot carries its own inputs, so the thread body
  prompt: string # reads only its argument — never a GC'd global
  dir: string
  code: int

proc writeExit(slot: ptr FleetSlot) =
  try:
    writeFile(slot.dir / "exit", $slot.code & "\n")
  except CatchableError:
    discard

proc fleetThread(slot: ptr FleetSlot) {.thread.} =
  ## One fleet slot: its own workdir and agent.log carry both the answer and
  ## diagnostics; the exit code lands in <dir>/exit. Any failure in one slot —
  ## even a defect, which the thread runtime would otherwise turn into a
  ## whole-process abort — is isolated to that slot (R7.6).
  slot.code = 1
  try:
    createDir(slot.dir)
    let log = open(slot.dir / "agent.log", fmWrite)
    try:
      slot.code = runAgent(slot.cfg, slot.dir, slot.prompt, log, log)
    finally:
      log.close()
  except Exception as e:
    stderr.writeLine(slot.dir & ": " & e.msg)
  writeExit(slot)

proc runFleet(cfg: Config, prompt: string, n: int, dir: string): int =
  ## Starts one thread per slot and waits for all of them. A slot whose thread
  ## cannot be created fails alone: it records exit 1 and is never joined.
  createDir(dir)
  var slots = newSeq[FleetSlot](n)
  var threads = newSeq[Thread[ptr FleetSlot]](n)
  var started = newSeq[bool](n)
  for i in 0 ..< n:
    slots[i] = FleetSlot(cfg: cfg, prompt: prompt, dir: dir / ("a" & $(i + 1)))
  for i in 0 ..< n:
    try:
      createThread(threads[i], fleetThread, addr slots[i])
      started[i] = true
    except CatchableError as e:
      stderr.writeLine(slots[i].dir & ": cannot start thread: " & e.msg)
      slots[i].code = 1
      writeExit(addr slots[i])
  for i in 0 ..< n:
    if started[i]:
      joinThread(threads[i])
  result = 0
  for s in slots:
    if s.code != 0:
      result = 1

# ---- entry point ----

proc usage(reason: string) =
  stderr.writeLine("minagent-nim: " & reason)
  stderr.writeLine("usage: minagent-nim [-C DIR] [-m MODEL] [--stream] PROMPT...")
  stderr.writeLine("       minagent-nim [-m MODEL] [--stream] --fleet N FLEETDIR PROMPT...")
  quit(1)

proc main() =
  # Cap glibc arenas before any worker thread allocates: one shared arena keeps
  # a large fleet's per-thread allocator footprint flat (the lock contention is
  # irrelevant to these short, I/O-bound bursts). Overridable via the standard
  # MALLOC_ARENA_MAX environment variable, which glibc still honors.
  if not existsEnv("MALLOC_ARENA_MAX"):
    discard mallopt(M_ARENA_MAX, 1)

  var cwd = "."
  var model = defaultModel
  var stream = false
  var fleetN = 0
  var rest: seq[string]

  let params = commandLineParams()
  var i = 0
  while i < params.len:
    let flag = params[i]
    if flag in ["-C", "-m", "--fleet"] and i + 1 >= params.len:
      usage(flag & " needs a value")
    case flag
    of "-C":
      inc i; cwd = params[i]
    of "-m":
      inc i; model = params[i]
    of "--stream":
      stream = true
    of "--fleet":
      inc i
      fleetN = try: parseInt(params[i])
               except ValueError: 0
      if fleetN < 1:
        usage("--fleet N must be a positive integer")
    else:
      rest = params[i .. ^1]
      break
    inc i

  let key = getEnv("OPENROUTER_API_KEY")
  if key.len == 0:
    stderr.writeLine("no OPENROUTER_API_KEY")
    quit(1)
  var endpoint = getEnv("OPENROUTER_URL") # §6 conformance hook
  if endpoint.len == 0:
    endpoint = defaultEndpoint

  let cfg = Config(endpoint: endpoint, key: key, model: model, stream: stream)

  if fleetN > 0:
    if rest.len < 2:
      usage("--fleet needs <fleetdir> <prompt>")
    quit(runFleet(cfg, rest[1 .. ^1].join(" "), fleetN, rest[0]))

  if rest.len == 0:
    usage("missing prompt")
  quit(runAgent(cfg, cwd, rest.join(" "), stdout, stderr))

when isMainModule:
  main()
