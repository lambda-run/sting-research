use "pony_test"
use "json"
use "random"
use agent = "../minagent-pony"

actor \nodoc\ Main is TestList
  new create(env: Env) =>
    PonyTest(env, this)

  fun tag tests(test: PonyTest) =>
    """
    Register the Compact and Edit test cases.
    """
    test(_TestCompactUnderBudget)
    test(_TestCompactStep1Unconditional)
    test(_TestCompactStep1)
    test(_TestCompactStep2)
    test(_TestCompactBestEffort)
    test(_TestCompactIdempotent)
    test(_TestCompactMarkerReuse)
    test(_TestCompactArgsCounted)
    test(_TestCompactStep1CallArgs)
    test(_TestCompactArgsIdempotent)
    test(_TestEdit)
    test(_TestPathConfinement)
    test(_TestSseContent)
    test(_TestSseToolCalls)
    test(_TestSseTruncated)
    test(_TestSseError)
    test(_TestSseAdvances)
    test(_TestBackoffJitter)

primitive _Fix
  fun marker(): String => "[compacted: earlier turns removed]"

  fun msg(r: String, c: String): JSONObject =>
    JSONObject.update("role", r).update("content", c)

  fun filler(n: USize): String =>
    let s = String(n)
    while s.size() < n do s.append("x") end
    s.clone()

  fun history(big: USize, big_bytes: USize, small: USize, small_bytes: USize)
    : JSONArray
  =>
    """
    system, first user, then `big` turn groups of (assistant, tool with
    big_bytes output) followed by `small` groups with small_bytes output —
    so the protected last-6 window can be kept cheap.
    """
    var msgs = JSONArray
      .push(msg("system", "sys prompt"))
      .push(msg("user", "the task"))
    var i: USize = 0
    while i < (big + small) do
      msgs = msgs
        .push(msg("assistant", "calling tool " + i.string()))
        .push(
          msg(
            "tool",
            "output " + i.string() + " " +
            filler(if i < big then big_bytes else small_bytes end)))
      i = i + 1
    end
    msgs

  fun call_msg(id: String, name: String, args: String): JSONObject =>
    """
    An assistant message carrying one tool call and null content, the
    shape whose arguments the R7.2 budget measure must count.
    """
    JSONObject
      .update("role", "assistant")
      .update("content", None)
      .update(
        "tool_calls",
        JSONArray.push(
          JSONObject
            .update("id", id)
            .update("type", "function")
            .update(
              "function",
              JSONObject.update("name", name).update("arguments", args))))

  fun arg_of(msgs: JSONArray, i: USize): String =>
    """
    The first tool call's arguments string of message i.
    """
    try
      JSONNav(msgs(i)?)("tool_calls")(USize(0))("function")("arguments")
        .as_string()?
    else
      "<missing>"
    end

  fun measure(msgs: JSONArray): USize =>
    """
    The R7.2 budget measure: content bytes plus per-call name and
    arguments bytes.
    """
    var n: USize = 0
    for m in msgs.values() do
      n = n + (try JSONNav(m)("content").as_string()?.size() else 0 end)
      try
        for call in JSONNav(m)("tool_calls").as_array()?.values() do
          let f = JSONNav(call)("function")
          n = n + (try f("name").as_string()?.size() else 0 end)
          n = n + (try f("arguments").as_string()?.size() else 0 end)
        end
      end
    end
    n

  fun arg_history(big: USize, big_bytes: USize, small: USize): JSONArray =>
    """
    system, first user, then `big` (assistant-with-call, tool "ok")
    groups whose arguments are big_bytes long, followed by `small`
    groups with 10-byte arguments.
    """
    var msgs = JSONArray
      .push(msg("system", "sys prompt"))
      .push(msg("user", "the task"))
    var i: USize = 0
    while i < (big + small) do
      msgs = msgs
        .push(
          call_msg(
            "call_" + i.string(),
            "write",
            filler(if i < big then big_bytes else 10 end)))
        .push(msg("tool", "ok"))
      i = i + 1
    end
    msgs

  fun bytes(msgs: JSONArray): USize =>
    var n: USize = 0
    for m in msgs.values() do
      n = n + (try JSONNav(m)("content").as_string()?.size() else 0 end)
    end
    n

  fun content(msgs: JSONArray, i: USize): String =>
    try JSONNav(msgs(i)?)("content").as_string()? else "<missing>" end

  fun role(msgs: JSONArray, i: USize): String =>
    try JSONNav(msgs(i)?)("role").as_string()? else "<missing>" end

  fun markers(msgs: JSONArray): USize =>
    var n: USize = 0
    for m in msgs.values() do
      if try JSONNav(m)("content").as_string()? == marker() else false end then
        n = n + 1
      end
    end
    n

  fun tail_preserved(h: TestHelper, before: JSONArray, after: JSONArray) =>
    var i: USize = 0
    while i < 6 do
      h.assert_eq[String](
        content(before, (before.size() - 6) + i),
        content(after, (after.size() - 6) + i))
      i = i + 1
    end

class iso _TestCompactUnderBudget is UnitTest
  fun name(): String => "compact/under-budget-unchanged"

  fun apply(h: TestHelper) =>
    // all tool messages sit inside the protected last-6 window, so even
    // the unconditional step 1 has nothing to do
    let msgs = _Fix.history(3, 1000, 0, 0)
    let out = agent.Compact(msgs, 120000)
    h.assert_eq[String](msgs.print(), out.print())

class iso _TestCompactStep1Unconditional is UnitTest
  fun name(): String => "compact/step1-unconditional-under-budget"

  fun apply(h: TestHelper) =>
    // §7: old tool messages are truncated even when the total is far under
    // budget — no budget gate, no early exit
    let msgs = _Fix.history(5, 2000, 0, 0)
    let out = agent.Compact(msgs, 120000)
    h.assert_eq[USize](msgs.size(), out.size())
    h.assert_eq[USize](0, _Fix.markers(out))
    h.assert_eq[USize](514, _Fix.content(out, 3).size()) // idx 3,5 old
    h.assert_eq[USize](514, _Fix.content(out, 5).size())
    _Fix.tail_preserved(h, msgs, out)

class iso _TestCompactStep1 is UnitTest
  fun name(): String => "compact/step1-truncates-old-tools"

  fun apply(h: TestHelper) =>
    // 10 big (2000B) groups + 3 small (10B) groups; the last 6 messages are
    // the small groups. Truncating the 10 old big tools to ~514B lands at
    // ~5.4k, under a 6000 budget: step 2 must not trigger.
    let msgs = _Fix.history(10, 2000, 3, 10)
    let out = agent.Compact(msgs, 6000)
    h.assert_eq[USize](msgs.size(), out.size())
    h.assert_eq[USize](0, _Fix.markers(out))
    h.assert_true(
      _Fix.bytes(out) <= 6000,
      "budget respected, got " + _Fix.bytes(out).string())
    // an old tool message is truncated and marked
    h.assert_true(_Fix.content(out, 3).contains("...[compacted]"))
    h.assert_eq[USize](514, _Fix.content(out, 3).size())
    // assistant messages never truncated
    h.assert_eq[String](_Fix.content(msgs, 2), _Fix.content(out, 2))
    // system + first user + last 6 untouched, ordering preserved
    h.assert_eq[String](_Fix.content(msgs, 0), _Fix.content(out, 0))
    h.assert_eq[String](_Fix.content(msgs, 1), _Fix.content(out, 1))
    _Fix.tail_preserved(h, msgs, out)

class iso _TestCompactStep2 is UnitTest
  fun name(): String => "compact/step2-drops-old-groups"

  fun apply(h: TestHelper) =>
    // Same shape, budget 3000: truncation alone leaves ~5.4k, so the
    // oldest big groups must drop (each removes ~528 bytes).
    let msgs = _Fix.history(10, 2000, 3, 10)
    let out = agent.Compact(msgs, 3000)
    h.assert_true(
      _Fix.bytes(out) <= 3000,
      "budget respected, got " + _Fix.bytes(out).string())
    h.assert_true(out.size() < msgs.size())
    // protected: system, first user; marker inserted exactly once, at 2
    h.assert_eq[String]("system", _Fix.role(out, 0))
    h.assert_eq[String](_Fix.content(msgs, 0), _Fix.content(out, 0))
    h.assert_eq[String]("user", _Fix.role(out, 1))
    h.assert_eq[String](_Fix.content(msgs, 1), _Fix.content(out, 1))
    h.assert_eq[String]("user", _Fix.role(out, 2))
    h.assert_eq[String](_Fix.marker(), _Fix.content(out, 2))
    h.assert_eq[USize](1, _Fix.markers(out))
    // groups drop whole and oldest-first: the first surviving message after
    // the marker is an assistant message
    h.assert_eq[String]("assistant", _Fix.role(out, 3))
    _Fix.tail_preserved(h, msgs, out)

class iso _TestCompactBestEffort is UnitTest
  fun name(): String => "compact/protected-tail-never-removed"

  fun apply(h: TestHelper) =>
    // Budget smaller than the protected messages themselves: compaction
    // stops at the protection boundary rather than violating it.
    let msgs = _Fix.history(10, 2000, 0, 0)
    let out = agent.Compact(msgs, 100)
    h.assert_eq[String](_Fix.content(msgs, 0), _Fix.content(out, 0))
    h.assert_eq[String](_Fix.content(msgs, 1), _Fix.content(out, 1))
    _Fix.tail_preserved(h, msgs, out)

class iso _TestCompactIdempotent is UnitTest
  fun name(): String => "compact/idempotent"

  fun apply(h: TestHelper) =>
    let once = agent.Compact(_Fix.history(10, 2000, 3, 10), 3000)
    let twice = agent.Compact(once, 3000)
    h.assert_eq[String](once.print(), twice.print())

class iso _TestCompactMarkerReuse is UnitTest
  fun name(): String => "compact/marker-reused-not-duplicated"

  fun apply(h: TestHelper) =>
    // compact once (drops groups, inserts the marker), then grow the
    // history and compact again: further groups drop after the existing
    // marker and no second marker appears
    var msgs = agent.Compact(_Fix.history(10, 2000, 3, 10), 3000)
    h.assert_eq[USize](1, _Fix.markers(msgs))
    var i: USize = 0
    while i < 5 do
      msgs = msgs
        .push(_Fix.msg("assistant", "later call " + i.string()))
        .push(_Fix.msg("tool", "later output " + _Fix.filler(2000)))
      i = i + 1
    end
    let out = agent.Compact(msgs, 3000)
    h.assert_eq[USize](1, _Fix.markers(out))
    h.assert_eq[String](_Fix.marker(), _Fix.content(out, 2))
    h.assert_eq[String]("assistant", _Fix.role(out, 3))
    h.assert_true(out.size() < msgs.size(), "further groups dropped")
    _Fix.tail_preserved(h, msgs, out)

class iso _TestCompactArgsCounted is UnitTest
  fun name(): String => "compact/r72-args-counted-in-budget"

  fun apply(h: TestHelper) =>
    // content is tiny; only the tool-call arguments can exceed the
    // budget. If arguments weren't counted, step 2 could never fire.
    let msgs = _Fix.arg_history(10, 2000, 3)
    let out = agent.Compact(msgs, 3000)
    h.assert_true(
      _Fix.measure(out) <= 3000,
      "budget respected, got " + _Fix.measure(out).string())
    h.assert_true(out.size() < msgs.size())
    h.assert_eq[String](_Fix.marker(), _Fix.content(out, 2))
    h.assert_eq[USize](1, _Fix.markers(out))
    _Fix.tail_preserved(h, msgs, out)

class iso _TestCompactStep1CallArgs is UnitTest
  fun name(): String => "compact/r72-step1-truncates-old-call-args"

  fun apply(h: TestHelper) =>
    // 40000-byte arguments truncate to 514 once older than the last 6;
    // small old arguments and everything in the protected tail are
    // untouched, and names/ids are never rewritten.
    let msgs = _Fix.arg_history(10, 40000, 3)
    let out = agent.Compact(msgs, 999999999)
    h.assert_eq[USize](msgs.size(), out.size())
    let old_arg = _Fix.arg_of(out, 2)
    h.assert_eq[USize](514, old_arg.size())
    h.assert_true(old_arg.contains("...[compacted]"))
    // small old arguments (<= 500) untouched
    // (none in this fixture below protect; check id/name survival)
    h.assert_eq[String](
      "call_0",
      try
        JSONNav(out(2)?)("tool_calls")(USize(0))("id").as_string()?
      else
        "<missing>"
      end)
    h.assert_eq[String](
      "write",
      try
        JSONNav(out(2)?)("tool_calls")(USize(0))("function")("name")
          .as_string()?
      else
        "<missing>"
      end)
    // protected tail: the last small-arg assistants are untouched
    _Fix.tail_preserved(h, msgs, out)
    h.assert_eq[USize](10, _Fix.arg_of(out, out.size() - 2).size())

class iso _TestCompactArgsIdempotent is UnitTest
  fun name(): String => "compact/r72-idempotent-with-args"

  fun apply(h: TestHelper) =>
    let once = agent.Compact(_Fix.arg_history(10, 40000, 3), 3000)
    let twice = agent.Compact(once, 3000)
    h.assert_eq[String](once.print(), twice.print())

class iso _TestEdit is UnitTest
  fun name(): String => "edit/exact-single-occurrence"

  fun apply(h: TestHelper) =>
    // unique -> replaced
    match agent.Edit("func Median() { panic }", "panic", "return 0")
    | let s: String => h.assert_eq[String]("func Median() { return 0 }", s)
    else h.fail("unique edit rejected") end
    // absent -> 0
    match agent.Edit("abc", "zzz", "y")
    | USize(0) => None
    else h.fail("absent old_string not reported as 0") end
    // duplicate -> N matches
    match agent.Edit("aba aba", "ab", "x")
    | USize(2) => None
    else h.fail("duplicate old_string not counted") end
    // occurrences counted by a non-overlapping left-to-right scan
    match agent.Edit("aaa", "aa", "b")
    | let s: String => h.assert_eq[String]("ba", s)
    else h.fail("non-overlapping scan changed") end
    // empty old_string -> not found (never loops)
    match agent.Edit("abc", "", "y")
    | USize(0) => None
    else h.fail("empty old_string should be 'not found'") end
    // replacement at string start and end
    match agent.Edit("hello world", "hello", "bye")
    | let s: String => h.assert_eq[String]("bye world", s)
    else h.fail("prefix edit failed") end
    match agent.Edit("hello world", "world", "pony")
    | let s: String => h.assert_eq[String]("hello pony", s)
    else h.fail("suffix edit failed") end

class iso _TestPathConfinement is UnitTest
  fun name(): String => "confine/r71-path-escapes"

  fun apply(h: TestHelper) =>
    // rejected: parent components and absolute paths
    h.assert_true(agent.PathEscapes("../escape"))
    h.assert_true(agent.PathEscapes("/abs"))
    h.assert_true(agent.PathEscapes(".."))
    h.assert_true(agent.PathEscapes("a/../b"))
    h.assert_true(agent.PathEscapes("deep/dir/../../.."))
    h.assert_true(agent.PathEscapes("/etc/passwd"))
    // allowed: ordinary relative paths, including dot-bearing names
    h.assert_false(agent.PathEscapes("stats.go"))
    h.assert_false(agent.PathEscapes("sub/dir/file.txt"))
    h.assert_false(agent.PathEscapes("..foo"))
    h.assert_false(agent.PathEscapes("foo.."))
    h.assert_false(agent.PathEscapes("./here"))
    h.assert_false(agent.PathEscapes(""))

class iso _TestSseContent is UnitTest
  fun name(): String => "sse/r9-content-stream"

  fun apply(h: TestHelper) =>
    // CRLF and LF mixed, a comment, a keepalive, and [DONE]
    let body =
      ": keepalive\r\n\r\n" +
      "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\"," +
      "\"content\":\"Hel\"},\"finish_reason\":null}]}\r\n\r\n" +
      "data: {\"choices\":[{\"delta\":{\"content\":\"lo\"}," +
      "\"finish_reason\":null}]}\n\n" +
      "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" +
      "data: [DONE]\n"
    match \exhaustive\ agent.Sse.assemble(body)
    | let v: JSONValue =>
      let nav = JSONNav(v)("choices")(USize(0))
      h.assert_eq[String](
        "stop",
        try nav("finish_reason").as_string()? else "<none>" end)
      h.assert_eq[String](
        "Hello",
        try nav("message")("content").as_string()? else "<none>" end)
      h.assert_eq[String](
        "assistant",
        try nav("message")("role").as_string()? else "<none>" end)
      h.assert_false(nav("message")("tool_calls").found())
    | let e: agent.DecodeError => h.fail("unexpected: " + e.message)
    end

class iso _TestSseToolCalls is UnitTest
  fun name(): String => "sse/r9-tool-call-deltas"

  fun apply(h: TestHelper) =>
    // two calls interleaved by index; name and arguments split across
    // chunks; id/type arrive once
    let body =
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" +
      "{\"index\":0,\"id\":\"call_a\",\"type\":\"function\"," +
      "\"function\":{\"name\":\"ba\",\"arguments\":\"\"}}]}," +
      "\"finish_reason\":null}]}\n\n" +
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" +
      "{\"index\":1,\"id\":\"call_b\"," +
      "\"function\":{\"name\":\"read\"," +
      "\"arguments\":\"{\\\"path\\\":\"}}]}," +
      "\"finish_reason\":null}]}\n\n" +
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" +
      "{\"index\":0,\"function\":{\"name\":\"sh\"," +
      "\"arguments\":\"{}\"}}]},\"finish_reason\":null}]}\n\n" +
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[" +
      "{\"index\":1,\"function\":{" +
      "\"arguments\":\"\\\"x\\\"}\"}}]}," +
      "\"finish_reason\":null}]}\n\n" +
      "data: {\"choices\":[{\"delta\":{}," +
      "\"finish_reason\":\"tool_calls\"}]}\n\n" +
      "data: [DONE]\n"
    match \exhaustive\ agent.Sse.assemble(body)
    | let v: JSONValue =>
      let m = JSONNav(v)("choices")(USize(0))("message")
      h.assert_eq[USize](
        2, try m("tool_calls").as_array()?.size() else 0 end)
      let c0 = m("tool_calls")(USize(0))
      h.assert_eq[String](
        "call_a", try c0("id").as_string()? else "<none>" end)
      h.assert_eq[String](
        "bash", try c0("function")("name").as_string()? else "<none>" end)
      h.assert_eq[String](
        "{}", try c0("function")("arguments").as_string()? else "<none>" end)
      let c1 = m("tool_calls")(USize(1))
      h.assert_eq[String](
        "call_b", try c1("id").as_string()? else "<none>" end)
      h.assert_eq[String](
        "function", try c1("type").as_string()? else "<none>" end)
      h.assert_eq[String](
        "read", try c1("function")("name").as_string()? else "<none>" end)
      h.assert_eq[String](
        "{\"path\":\"x\"}",
        try c1("function")("arguments").as_string()? else "<none>" end)
      // streamed responses with no content deltas omit the key
      h.assert_false(m("content").found())
    | let e: agent.DecodeError => h.fail("unexpected: " + e.message)
    end

class iso _TestSseTruncated is UnitTest
  fun name(): String => "sse/r9-truncated-stream-is-retryable"

  fun apply(h: TestHelper) =>
    // mid-JSON cut => decode error
    match agent.Sse.assemble(
      "data: {\"choices\":[{\"delta\":{\"content\":\"x")
    | let e: agent.DecodeError =>
      h.assert_true(e.message.at("decode:", 0))
    else
      h.fail("mid-JSON cut not classified as decode error")
    end
    // [DONE] with no finish_reason => decode error
    match agent.Sse.assemble(
      "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}," +
      "\"finish_reason\":null}]}\n\ndata: [DONE]\n")
    | let e: agent.DecodeError =>
      h.assert_eq[String](
        "decode: stream ended without finish_reason", e.message)
    else
      h.fail("finishless stream not classified as decode error")
    end
    // empty stream => decode error
    match agent.Sse.assemble("")
    | let e: agent.DecodeError => None
    else
      h.fail("empty stream not classified as decode error")
    end

class iso _TestSseError is UnitTest
  fun name(): String => "sse/r9-error-event-passthrough"

  fun apply(h: TestHelper) =>
    // a mid-stream error event comes back as-is, classified by the
    // caller exactly like a non-streaming error body
    match \exhaustive\ agent.Sse.assemble(
      "data: {\"error\":{\"message\":\"rate limited\"," +
      "\"code\":429}}\n\n")
    | let v: JSONValue =>
      h.assert_eq[I64](
        429,
        try JSONNav(v)("error")("code").as_i64()? else 0 end)
    | let e: agent.DecodeError => h.fail("unexpected: " + e.message)
    end

class iso _TestSseAdvances is UnitTest
  fun name(): String => "sse/r75-line-advances-stream"

  fun apply(h: TestHelper) =>
    // progress: finish_reason, content, a tool-call delta, an error event
    h.assert_true(
      agent.Sse.advances(
        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}"))
    h.assert_true(
      agent.Sse.advances(
        "data: {\"choices\":[{\"delta\":{\"content\":\"x\"}," +
        "\"finish_reason\":null}]}\r"))
    h.assert_true(
      agent.Sse.advances(
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0," +
        "\"function\":{\"arguments\":\"{\"}}]},\"finish_reason\":null}]}"))
    h.assert_true(
      agent.Sse.advances("data: {\"error\":{\"message\":\"x\",\"code\":500}}"))
    // no progress: keepalive comment, blank line, [DONE], an empty delta
    // with a null finish_reason, an empty tool_calls list, garbage
    h.assert_false(agent.Sse.advances(": keepalive"))
    h.assert_false(agent.Sse.advances(""))
    h.assert_false(agent.Sse.advances("data: [DONE]"))
    h.assert_false(
      agent.Sse.advances(
        "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\"}," +
        "\"finish_reason\":null}]}"))
    h.assert_false(
      agent.Sse.advances(
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[]}," +
        "\"finish_reason\":null}]}"))
    h.assert_false(agent.Sse.advances("data: {\"choices\":[{\"delta\":"))
    h.assert_false(agent.Sse.advances("event: ping"))

class iso _TestBackoffJitter is UnitTest
  fun name(): String => "backoff/r73-full-jitter-bounds"

  fun apply(h: TestHelper) =>
    // base doubles from 1s and caps at 30s (R7.3); the jittered delay
    // stays within [base/2, base] and is never zero
    h.assert_eq[U64](1, agent.Backoff.base_secs(0))
    h.assert_eq[U64](16, agent.Backoff.base_secs(4))
    h.assert_eq[U64](30, agent.Backoff.base_secs(5))
    h.assert_eq[U64](30, agent.Backoff.base_secs(7))
    h.assert_eq[U64](30, agent.Backoff.base_secs(200))
    let rand = Rand(42)
    var attempt: USize = 0
    while attempt < 9 do
      let base_ms = agent.Backoff.base_secs(attempt) * 1000
      var i: USize = 0
      while i < 50 do
        let ms = agent.Backoff.delay_ms(attempt, rand)
        let note: String = "attempt " + attempt.string() + " ms " + ms.string()
        h.assert_true(ms >= (base_ms / 2), note)
        h.assert_true(ms <= base_ms, note)
        h.assert_true(ms > 0)
        i = i + 1
      end
      attempt = attempt + 1
    end
    // two differently seeded generators do not retry in lockstep
    let a = Rand(1, 1)
    let b = Rand(2, 2)
    var differs = false
    var k: USize = 0
    while k < 20 do
      if agent.Backoff.delay_ms(5, a) != agent.Backoff.delay_ms(5, b) then
        differs = true
      end
      k = k + 1
    end
    h.assert_true(differs, "seeds produce identical jitter")
