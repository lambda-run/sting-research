## Offline unit tests — no network. Covers F5 compaction (including R7.2
## tool-call argument truncation and budget accounting), F6 edit, R7.1 path
## confinement, and SSE assembly (including a truncated stream).
## Build: nim c -r --threads:on -d:ssl tests.nim

import std/[os, strutils]
import minagent

var failures = 0
proc check(cond: bool, what: string) =
  if not cond:
    inc failures
    stderr.writeLine("FAIL: " & what)
  else:
    stdout.writeLine("ok: " & what)

# ---- helpers ----

proc userMsg(content: string): Message =
  Message(role: "user", content: content)

proc toolMsg(content: string): Message =
  Message(role: "tool", toolCallId: "call_x", content: content)

proc callMsg(args: string): Message =
  ## Assistant message with one write tool call carrying `args`.
  Message(role: "assistant",
          toolCalls: @[ToolCall(id: "c", kind: "function", name: "write",
                                arguments: args)])

# ---- F6: edit tool ----

block editTests:
  let d = getTempDir() / "minagent-nim-test"
  createDir(d)
  writeFile(d / "f.txt", "aaa bbb ccc bbb\n")

  check(editTool(d, "f.txt", "ccc", "XX") == "edited f.txt", "edit: unique match")
  check(readFile(d / "f.txt") == "aaa bbb XX bbb\n", "edit: content after edit")
  check(editTool(d, "f.txt", "zzz", "y") == "error: old_string not found",
        "edit: not found")
  check(editTool(d, "f.txt", "bbb", "y") ==
        "error: old_string is not unique (2 matches)", "edit: not unique")
  check(editTool(d, "nope.txt", "a", "b").startsWith("error:"),
        "edit: missing file")

# ---- R7.1: path confinement ----

block confineTests:
  let d = getTempDir() / "minagent-nim-test"
  removeFile("/tmp/nim-escape.txt")
  check(dispatch(d, "write",
        """{"path":"../nim-escape.txt","content":"x"}""") ==
        "error: path escapes working directory: ../nim-escape.txt",
        "confine: ../ write rejected")
  check(not fileExists("/tmp/nim-escape.txt"), "confine: nothing written outside")
  check(dispatch(d, "read", """{"path":"/etc/passwd"}""") ==
        "error: path escapes working directory: /etc/passwd",
        "confine: absolute read rejected")
  check(dispatch(d, "read", """{"path":"nested/../f.txt"}""") ==
        "error: path escapes working directory: nested/../f.txt",
        "confine: interior .. rejected")
  # a normal relative path still works
  check(dispatch(d, "read", """{"path":"f.txt"}""").startsWith("aaa"),
        "confine: normal relative path works")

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
    callMsg(bigArgs(40_000)),        # old assistant tool-call arg -> truncated
    toolMsg(bigTool(200_000)),       # old tool result -> truncated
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

block budgetCountsArgs:
  # R7.2: a fat argument that lives in tool_calls (content is empty) still
  # counts toward the budget, so a history of huge arguments compacts.
  # ~10KB argument each so the protected last-6 tail stays under budget on its
  # own; the point is that the args count at all (a huge tool_calls payload
  # would evade compaction if only content were measured).
  var msgs = @[Message(role: "system", content: "sys"), userMsg("first")]
  for k in 0 ..< 20:
    msgs.add callMsg(bigArgs(10_000))   # ~10KB argument each, no content
    msgs.add toolMsg("done")
  let raw = @msgs
  check(compact(raw).len < raw.len or
        compact(raw)[2].toolCalls[0].arguments.len == 514,
        "R7.2: fat arguments are compacted (not ignored)")
  # after compaction, total budget bytes must be under budget
  var total = 0
  for m in compact(raw):
    total += m.content.len
    for tc in m.toolCalls:
      total += tc.name.len + tc.arguments.len
  check(total <= 120_000, "R7.2: budget respected after compaction")

block step2Tests:
  # Force step 2: many old turns whose arguments are individually under 500
  # (so step 1 leaves them) but collectively over budget -> whole groups drop,
  # protected messages survive, exactly one marker inserted.
  var msgs = @[Message(role: "system", content: "sys"), userMsg("FIRST-USER")]
  for k in 0 ..< 400:
    msgs.add callMsg("{\"content\":\"" & "y".repeat(450) & "\"}")  # ~465B arg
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
  var total = 0
  for m in res:
    total += m.content.len
    for tc in m.toolCalls: total += tc.name.len + tc.arguments.len
  check(total <= 120_000, "step2: under budget")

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

block sseTruncated:
  # A stream cut before any finish_reason must be classified as a retryable
  # decode failure (mid-JSON cut here: the last event is incomplete).
  var msg: Message
  let body =
    "data: {\"choices\":[{\"delta\":{\"content\":\"partial\"},\"finish_reason\":null}]}\n\n" &
    "data: {\"choices\":[{\"delta\":{\"content\":\"cut"   # no closing, no finish
  let (oc, _) = assembleSSE(body, msg)
  check(oc == retry, "sse: truncated stream -> retry")

block sseDoneNoFinish:
  var msg: Message
  let body =
    "data: {\"choices\":[{\"delta\":{\"content\":\"x\"},\"finish_reason\":null}]}\n\n" &
    "data: [DONE]\n\n"
  let (oc, _) = assembleSSE(body, msg)
  check(oc == retry, "sse: [DONE] without finish_reason -> retry")

if failures == 0:
  echo "ALL TESTS PASSED"
  quit(0)
else:
  echo failures, " TEST(S) FAILED"
  quit(1)
