## Offline unit tests — no network. Covers the request body and tool schemas
## against bench/spec, F5 compaction (including R7.2 tool-call argument
## truncation and budget accounting), F6 edit, R7.1 path confinement, the bash
## tool, reply classification, R7.3 backoff bounds, and SSE assembly
## (including a truncated stream).
## Build: nim c -r --threads:on -d:ssl tests.nim

import std/[os, json, random, strutils, algorithm]
import minagent

var failures = 0
proc check(cond: bool, what: string) =
  if not cond:
    inc failures
    stderr.writeLine("FAIL: " & what)
  else:
    stdout.writeLine("ok: " & what)

# ---- helpers ----

let specDir = currentSourcePath().parentDir / ".." / "spec"
let tmp = getTempDir() / "minagent-nim-test"

proc userMsg(content: string): Message =
  Message(role: "user", content: content)

proc toolMsg(content: string): Message =
  Message(role: "tool", toolCallId: "call_x", content: content)

proc callMsg(args: string): Message =
  ## Assistant message with one write tool call carrying `args`.
  Message(role: "assistant",
          toolCalls: @[ToolCall(id: "c", kind: "function", name: "write",
                                arguments: args)])

proc canon(n: JsonNode): string =
  ## Key-order-insensitive rendering, the way the conformance diff compares.
  case n.kind
  of JObject:
    var keys: seq[string]
    for k, _ in n: keys.add k
    keys.sort()
    var parts: seq[string]
    for k in keys: parts.add(escapeJson(k) & ":" & canon(n[k]))
    "{" & parts.join(",") & "}"
  of JArray:
    var parts: seq[string]
    for e in n: parts.add canon(e)
    "[" & parts.join(",") & "]"
  else: $n

proc budgetBytes(msgs: seq[Message]): int =
  for m in msgs:
    result += m.content.len
    for tc in m.toolCalls:
      result += tc.name.len + tc.arguments.len

# ---- request body against the spec ----

block wireTests:
  check(systemPrompt == readFile(specDir / "system-prompt.txt"),
        "wire: system prompt is the spec bytes")
  check(canon(buildTools()) == canon(parseJson(readFile(specDir / "tools.json"))),
        "wire: tools array canonically equals spec/tools.json")
  let msgs = @[Message(role: "system", content: systemPrompt), userMsg("hi"),
               callMsg("{}"), toolMsg("r")]
  let body = parseJson(requestBody("stealth/ox-alpha", msgs, buildTools(), false))
  var keys: seq[string]
  for k, _ in body: keys.add k
  keys.sort()
  check(keys == @["messages", "model", "tools"], "wire: top-level keys exact")
  check(body["model"].getStr == "stealth/ox-alpha", "wire: model id")
  check(body["messages"].len == 4, "wire: every message echoed")
  let asst = body["messages"][2]
  check(not asst.hasKey("content") and asst["tool_calls"][0]["function"]["arguments"].getStr == "{}",
        "wire: assistant tool call without content")
  let tool = body["messages"][3]
  check(tool["tool_call_id"].getStr == "call_x" and tool["content"].getStr == "r",
        "wire: tool message carries id and content")
  let streamed = parseJson(requestBody("m", msgs, buildTools(), true))
  check(streamed["stream"].getBool and streamed.len == 4,
        "wire: --stream adds only stream:true")

block truncTests:
  check(truncTo("abc", 3, "...") == "abc", "trunc: at limit unchanged")
  let cut = truncTo("y".repeat(200_000), toolOutputLimit, truncSuffix)
  check(cut.len == 30014 and cut.endsWith(truncSuffix), "trunc: tool output -> 30014")

# ---- F6: edit tool ----

block editTests:
  createDir(tmp)
  writeFile(tmp / "f.txt", "aaa bbb ccc bbb\n")

  check(editTool(tmp, "f.txt", "ccc", "XX") == "edited f.txt", "edit: unique match")
  check(readFile(tmp / "f.txt") == "aaa bbb XX bbb\n", "edit: content after edit")
  check(editTool(tmp, "f.txt", "zzz", "y") == "error: old_string not found",
        "edit: not found")
  check(editTool(tmp, "f.txt", "bbb", "y") ==
        "error: old_string is not unique (2 matches)", "edit: not unique")
  check(editTool(tmp, "nope.txt", "a", "b").startsWith("error:"),
        "edit: missing file")

# ---- R7.1: path confinement ----

block confineTests:
  let escape = getTempDir() / "nim-escape.txt"
  removeFile(escape)
  check(dispatch(tmp, "write",
        """{"path":"../nim-escape.txt","content":"x"}""") ==
        "error: path escapes working directory: ../nim-escape.txt",
        "confine: ../ write rejected")
  check(not fileExists(escape), "confine: nothing written outside")
  check(dispatch(tmp, "read", """{"path":"/etc/passwd"}""") ==
        "error: path escapes working directory: /etc/passwd",
        "confine: absolute read rejected")
  check(dispatch(tmp, "read", """{"path":"nested/../f.txt"}""") ==
        "error: path escapes working directory: nested/../f.txt",
        "confine: interior .. rejected")
  check(dispatch(tmp, "edit", """{"path":"..","old_string":"a","new_string":"b"}""") ==
        "error: path escapes working directory: ..",
        "confine: bare .. rejected for edit")
  # a normal relative path still works, and a dotted name is not ".."
  check(dispatch(tmp, "read", """{"path":"f.txt"}""").startsWith("aaa"),
        "confine: normal relative path works")
  check(dispatch(tmp, "write", """{"path":"..x/../f.txt","content":"x"}""").startsWith("error: path escapes"),
        "confine: .. inside a longer path rejected")
  check(dispatch(tmp, "write", """{"path":"...","content":"dots"}""") == "wrote ...",
        "confine: a '...' name is a plain file, not an escape")

# ---- dispatch and the bash tool ----

block dispatchTests:
  check(dispatch(tmp, "bash", """{"cmd":"printf hi; printf err >&2"}""") == "hierr",
        "bash: stdout and stderr captured in order")
  check(dispatch(tmp, "bash", """{"cmd":"pwd"}""").strip() == tmp.expandFilename,
        "bash: runs in the working directory")
  check(dispatch(tmp, "bash", """{"cmd":"echo out; exit 7"}""") ==
        "exit error: exit status 7\nout\n", "bash: nonzero exit reported in-band")
  check(dispatch(tmp, "bash", """{"cmd":"kill -9 $$"}""").startsWith("exit error: exit status 137"),
        "bash: signal death reported as 128+signal")
  check(dispatch(tmp, "bash", """{"cmd":"head -c 100000 /dev/zero | tr '\\0' z"}""").len == 100_000,
        "bash: large output fully read")
  check(dispatch("/nonexistent-dir-minagent", "bash", """{"cmd":"true"}""").startsWith("exit error: exit status 127"),
        "bash: missing workdir is an error, not a spawn in the parent's cwd")
  check(dispatch(tmp, "nope", "{}") == "unknown tool nope", "dispatch: unknown tool")
  check(dispatch(tmp, "read", "{not json").startsWith("bad arguments:"),
        "dispatch: malformed arguments reported")
  check(dispatch(tmp, "read", """{"path":"missing.txt"}""").startsWith("error:"),
        "dispatch: missing file reported")

# ---- reply classification ----

block classifyTests:
  var msg: Message
  check(classifyJson("""{"choices":[{"message":{"role":"assistant","content":"done"}}]}""", msg)[0] == okReply and
        msg.content == "done" and msg.toolCalls.len == 0, "classify: plain reply")
  check(classifyJson("""{"choices":[{"message":{"content":null,"tool_calls":[{"id":"c1","type":"function","function":{"name":"read","arguments":"{\"path\":\"a\"}"}}]}}]}""", msg)[0] == okReply and
        msg.toolCalls.len == 1 and msg.toolCalls[0].id == "c1" and
        msg.toolCalls[0].arguments == """{"path":"a"}""", "classify: tool call parsed")
  check(classifyJson("""{"error":{"code":429,"message":"slow down"}}""", msg)[0] == retry,
        "classify: body 429 retries")
  check(classifyJson("""{"error":{"code":400,"message":"bad"}}""", msg)[0] == fail,
        "classify: other api error is permanent")
  check(classifyJson("""{"choices":[]}""", msg)[0] == fail, "classify: no choices fails")
  check(classifyJson("<html>", msg)[0] == retry, "classify: undecodable body retries")

block backoffTests:
  var rng = initRand(42)
  for a in 0 .. 8:
    let base = min(1 shl a, 30) * 1000
    var lo = int.high
    var hi = 0
    for _ in 0 ..< 200:
      let ms = backoffMs(a, rng)
      lo = min(lo, ms); hi = max(hi, ms)
    check(lo >= base div 2 and hi <= base, "backoff: attempt " & $a & " in [base/2, base]")
  check(backoffMs(8, rng) <= 30_000, "backoff: capped at 30s")

# ---- F5: compaction ----

proc bigTool(n: int): string = "T".repeat(n)
proc bigArgs(n: int): string = "{\"content\":\"" & "X".repeat(n) & "\"}"

block step1Tests:
  # A history whose only oversize is one old tool result and one old tool-call
  # argument. Step 1 must shrink both to 500 + "...[compacted]" = 514, even
  # though there is only one such of each and (here) we are already over budget
  # via the raw sizes — the point is the unconditional per-message truncation.
  var msgs = @[
    Message(role: "system", content: "sys"),
    userMsg("first"),
    callMsg(bigArgs(40_000)),  # old assistant tool-call arg -> truncated
    toolMsg(bigTool(200_000)), # old tool result -> truncated
  ]
  # pad the tail so the two big messages are older than the last keepTail(6)
  for k in 0 ..< 6:
    msgs.add callMsg("{\"cmd\":\"echo\"}")
    msgs.add toolMsg("tick")
  let res = compact(msgs)
  check(res.len == msgs.len, "step1: no messages dropped")
  check(res[2].toolCalls[0].arguments.len == 514, "step1: arg -> 514 bytes")
  check(res[2].toolCalls[0].arguments.endsWith("...[compacted]"),
        "step1: arg marker")
  check(res[3].content.len == 514, "step1: tool result -> 514 bytes")
  check(res[3].content.endsWith("...[compacted]"), "step1: result marker")
  # protected tail untouched
  check(res[^1].content == "tick", "step1: tail preserved")
  # input not mutated (pure function)
  check(msgs[3].content.len == 200_000, "step1: input not mutated")
  check(compact(res) == res, "step1: idempotent")

block step1Unconditional:
  # §7: an old oversize tool result is truncated even when the history is
  # comfortably under budget.
  var msgs = @[Message(role: "system", content: "sys"), userMsg("first"),
               callMsg("{}"), toolMsg(bigTool(1000))]
  for k in 0 ..< 3:
    msgs.add callMsg("{}")
    msgs.add toolMsg("t")
  check(budgetBytes(msgs) < 120_000 and compact(msgs)[3].content.len == 514,
        "step1: truncates under budget too")

block budgetCountsArgs:
  # R7.2: a fat argument that lives in tool_calls (content is empty) still
  # counts toward the budget, so a history of huge arguments compacts.
  # ~10KB argument each so the protected last-6 tail stays under budget on its
  # own; the point is that the args count at all (a huge tool_calls payload
  # would evade compaction if only content were measured).
  var msgs = @[Message(role: "system", content: "sys"), userMsg("first")]
  for k in 0 ..< 20:
    msgs.add callMsg(bigArgs(10_000)) # ~10KB argument each, no content
    msgs.add toolMsg("done")
  let raw = @msgs
  check(compact(raw).len < raw.len or
        compact(raw)[2].toolCalls[0].arguments.len == 514,
        "R7.2: fat arguments are compacted (not ignored)")
  check(budgetBytes(compact(raw)) <= 120_000, "R7.2: budget respected after compaction")

block step2Tests:
  # Force step 2: many old turns whose arguments are individually under 500
  # (so step 1 leaves them) but collectively over budget -> whole groups drop,
  # protected messages survive, exactly one marker inserted.
  var msgs = @[Message(role: "system", content: "sys"), userMsg("FIRST-USER")]
  for k in 0 ..< 400:
    msgs.add callMsg("{\"content\":\"" & "y".repeat(450) & "\"}") # ~465B arg
    msgs.add toolMsg("r")
  # distinct protected tail
  msgs.add userMsg("TAIL")
  let res = compact(msgs)
  check(res[0].content == "sys", "step2: system preserved")
  check(res[1].content == "FIRST-USER", "step2: first user preserved")
  check(res[^1].content == "TAIL", "step2: tail preserved")
  check(res.len < msgs.len, "step2: groups dropped")
  var markers = 0
  for m in res:
    if m.content == "[compacted: earlier turns removed]": inc markers
  check(markers == 1, "step2: exactly one marker")
  check(res[2].content == "[compacted: earlier turns removed]",
        "step2: marker at index 2")
  check(res[3].role == "assistant", "step2: whole groups removed, never a split")
  check(budgetBytes(res) <= 120_000, "step2: under budget")
  # a later compaction of an already-marked history keeps a single marker
  var again = res
  for k in 0 ..< 400:
    again.add callMsg("{\"content\":\"" & "y".repeat(450) & "\"}")
    again.add toolMsg("r")
  let res2 = compact(again)
  markers = 0
  for m in res2:
    if m.content == "[compacted: earlier turns removed]": inc markers
  check(markers == 1 and res2[2].content == "[compacted: earlier turns removed]",
        "step2: marker not duplicated on re-compaction")

block underBudgetNoop:
  var msgs = @[Message(role: "system", content: "sys"), userMsg("hi"),
               callMsg("{\"cmd\":\"ls\"}"), toolMsg("small")]
  check(compact(msgs) == msgs, "small history: unchanged")

# ---- SSE assembly ----

proc sse(events: varargs[string]): string =
  for e in events: result.add "data: " & e & "\n\n"

block sseOk:
  var msg: Message
  let body =
    ": keepalive\n\n" &
    sse("""{"choices":[{"delta":{"role":"assistant","tool_calls":[{"index":0,"id":"call_9","type":"function","function":{"name":"ba","arguments":""}}]},"finish_reason":null}]}""",
        """{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"name":"sh","arguments":"{\"cmd\":\"ec"}}]},"finish_reason":null}]}""",
        """{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"ho ok\"}"}}]},"finish_reason":null}]}""",
        """{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}""") &
    "data: [DONE]\n\n"
  let (oc, _) = assembleSSE(body, msg)
  check(oc == okReply, "sse: ok outcome")
  check(msg.toolCalls.len == 1, "sse: one tool call")
  check(msg.toolCalls[0].id == "call_9" and msg.toolCalls[0].kind == "function",
        "sse: id and type kept")
  check(msg.toolCalls[0].name == "bash", "sse: name concatenated")
  check(msg.toolCalls[0].arguments == """{"cmd":"echo ok"}""",
        "sse: arguments concatenated")

block sseContent:
  var msg: Message
  let body = sse(
    """{"choices":[{"delta":{"role":"assistant","content":"stream "},"finish_reason":null}]}""",
    """{"choices":[{"delta":{"content":"done"},"finish_reason":null}]}""",
    """{"choices":[{"delta":{},"finish_reason":"stop"}]}""") & "data: [DONE]\n\n"
  let (oc, _) = assembleSSE(body, msg)
  check(oc == okReply and msg.content == "stream done", "sse: content assembled")

block sseCrlfAndIndexes:
  var msg: Message
  let crlfEvent = sse(
    """{"choices":[{"delta":{"tool_calls":[{"index":1,"id":"b","function":{"name":"read","arguments":"{}"}}]},"finish_reason":null}]}""")
  let body = crlfEvent.replace("\n", "\r\n") &
    ": KEEPALIVE\r\n\r\n" &
    sse("""{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"bash","arguments":"{}"}}]},"finish_reason":"tool_calls"}]}""") &
    "data: [DONE]\r\n\r\n"
  let (oc, _) = assembleSSE(body, msg)
  check(oc == okReply and msg.toolCalls.len == 2 and msg.toolCalls[0].id == "a" and
        msg.toolCalls[1].id == "b", "sse: CRLF tolerated, out-of-order indexes placed")

block sseErrors:
  var msg: Message
  check(assembleSSE(sse("""{"error":{"code":429}}"""), msg)[0] == retry,
        "sse: error 429 event retries")
  check(assembleSSE(sse("""{"error":{"code":401}}"""), msg)[0] == fail,
        "sse: other error event is permanent")
  check(assembleSSE(sse("""{"choices":[{"delta":{"tool_calls":[{"index":1000000000,"function":{"name":"x"}}]},"finish_reason":"tool_calls"}]}"""), msg)[0] == retry,
        "sse: absurd tool_call index rejected")

block sseTruncated:
  # A stream cut before any finish_reason must be classified as a retryable
  # decode failure (mid-JSON cut here: the last event is incomplete).
  var msg: Message
  let body =
    "data: {\"choices\":[{\"delta\":{\"content\":\"partial\"},\"finish_reason\":null}]}\n\n" &
    "data: {\"choices\":[{\"delta\":{\"content\":\"cut" # no closing, no finish
  let (oc, _) = assembleSSE(body, msg)
  check(oc == retry, "sse: truncated stream -> retry")

block sseDoneNoFinish:
  var msg: Message
  let body =
    "data: {\"choices\":[{\"delta\":{\"content\":\"x\"},\"finish_reason\":null}]}\n\n" &
    "data: [DONE]\n\n"
  let (oc, _) = assembleSSE(body, msg)
  check(oc == retry, "sse: [DONE] without finish_reason -> retry")

removeDir(tmp)
if failures == 0:
  echo "ALL TESTS PASSED"
  quit(0)
else:
  echo failures, " TEST(S) FAILED"
  quit(1)
