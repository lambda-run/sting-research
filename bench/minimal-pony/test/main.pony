// Offline tests for the pure v2 features (UPGRADE.md): F5 Compact, F6 Edit.
// No network. Build: corral run -- ponyc -Dopenssl_3.0.x test -o bin
use "pony_test"
use "json"
use agent = "../minagent-pony"

actor Main is TestList
  new create(env: Env) => PonyTest(env, this)

  fun tag tests(test: PonyTest) =>
    test(_TestCompactUnderBudget)
    test(_TestCompactStep1Unconditional)
    test(_TestCompactStep1)
    test(_TestCompactStep2)
    test(_TestCompactBestEffort)
    test(_TestCompactIdempotent)
    test(_TestCompactMarkerReuse)
    test(_TestEdit)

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
        .push(msg("tool", "output " + i.string() + " " +
          filler(if i < big then big_bytes else small_bytes end)))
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
    h.assert_true(_Fix.bytes(out) <= 6000, "budget respected, got " +
      _Fix.bytes(out).string())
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
    h.assert_true(_Fix.bytes(out) <= 3000, "budget respected, got " +
      _Fix.bytes(out).string())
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
    // occurrences counted by non-overlapping scan (same as Go strings.Count)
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
