use "json"

primitive Compact
  """
  Deterministic context compaction (UPGRADE.md F5, §7, R7.2). A pure
  function of the message list — no API calls, testable offline.

  The budget measure (R7.2) is, per message, len(content) plus, per
  tool call, len(function.name) + len(function.arguments) — a large
  write/edit payload lives in the assistant's tool-call arguments with
  null content, and must not evade compaction. Call ids and structural
  bytes do not count.

  Step 1 rewrites ALL messages older than the last 6 (the final 6
  elements of the array), unconditionally — no budget gate, no early
  exit (§7): tool-result content over 500 bytes truncates to
  500 bytes + "...[compacted]", and so does each assistant tool-call
  arguments string over 500 bytes (names are never truncated). Step 2,
  only if still over budget, drops the oldest (assistant, tool*) turn
  groups after the first user message, leaving exactly one user marker
  message (an existing marker is reused, never duplicated). Never
  removed: the system message, the first user message, the last 6
  messages.
  """

  fun apply(msgs: JSONArray, budget: USize = 120000): JSONArray =>
    """
    Return the compacted message list; the input is unchanged.
    Idempotent: compacting an already-compacted list at the same budget
    is a no-op.
    """
    let out = _truncate_old(msgs)
    if _bytes(out) <= budget then return out end
    _drop_old_groups(out, budget)

  fun _marker(): String =>
    "[compacted: earlier turns removed]"

  fun _role(m: JSONValue): String =>
    try JSONNav(m)("role").as_string()? else "" end

  fun _content(m: JSONValue): String =>
    try JSONNav(m)("content").as_string()? else "" end

  fun _call_bytes(m: JSONValue): USize =>
    """
    R7.2: the tool-call share of one message's budget measure — per
    call, len(function.name) + len(function.arguments).
    """
    var n: USize = 0
    try
      for call in JSONNav(m)("tool_calls").as_array()?.values() do
        let f = JSONNav(call)("function")
        n = n + (try f("name").as_string()?.size() else 0 end)
        n = n + (try f("arguments").as_string()?.size() else 0 end)
      end
    end
    n

  fun _msg_bytes(m: JSONValue): USize =>
    _content(m).size() + _call_bytes(m)

  fun _bytes(msgs: JSONArray): USize =>
    """
    Total budget measure across all messages; non-string content counts
    as zero.
    """
    var n: USize = 0
    for m in msgs.values() do n = n + _msg_bytes(m) end
    n

  fun _truncate_old(msgs: JSONArray): JSONArray =>
    """
    Step 1: outside the protected tail, truncate oversized tool-result
    content and oversized assistant tool-call arguments.
    """
    let protect = if msgs.size() > 6 then msgs.size() - 6 else 0 end
    var out = JSONArray
    for (i, m) in msgs.pairs() do
      out =
        out.push(
          if i >= protect then
            m
          elseif _role(m) == "tool" then
            _truncate_content(m)
          elseif _role(m) == "assistant" then
            _truncate_call_args(m)
          else
            m
          end)
    end
    out

  fun _truncate_content(m: JSONValue): JSONValue =>
    """
    Truncate one tool message's content when over 500 bytes.
    """
    let c = _content(m)
    if c.size() > 500 then
      try
        (m as JSONObject)
          .update("content", c.trim(0, 500) + "...[compacted]")
      else
        m
      end
    else
      m
    end

  fun _truncate_call_args(m: JSONValue): JSONValue =>
    """
    R7.2: truncate each of one assistant message's tool-call arguments
    strings when over 500 bytes; names and ids are untouched. Untouched
    calls — and messages with nothing to truncate — pass through as the
    original values.
    """
    let calls = try JSONNav(m)("tool_calls").as_array()? else return m end
    var out = JSONArray
    var changed = false
    for call in calls.values() do
      match \exhaustive\ _with_truncated_args(call)
      | let rewritten: JSONObject =>
        changed = true
        out = out.push(rewritten)
      | None =>
        out = out.push(call)
      end
    end
    if not changed then return m end
    try (m as JSONObject).update("tool_calls", out) else m end

  fun _with_truncated_args(call: JSONValue): (JSONObject | None) =>
    """
    The call with its oversized arguments truncated, or None when there
    is nothing to truncate — guards first, so the rewrite itself reads
    straight-line.
    """
    let call_obj = try call as JSONObject else return None end
    let f = try call_obj("function")? as JSONObject else return None end
    let args = try f("arguments")? as String else return None end
    if args.size() <= 500 then return None end
    call_obj.update(
      "function",
      f.update("arguments", args.trim(0, 500) + "...[compacted]"))

  fun _drop_old_groups(msgs: JSONArray, budget: USize): JSONArray =>
    """
    Step 2: drop whole (assistant, tool*) turn groups, oldest first,
    until the total fits the budget or the protected tail is reached.
    A marker from an earlier compaction sits right after the first user
    message; further groups drop after it and no second marker is ever
    inserted.
    """
    let n = msgs.size()
    let protect = if n > 6 then n - 6 else 0 end
    let already = try _content(msgs(2)?) == _marker() else false end
    let start: USize = if already then 3 else 2 end
    var total = _bytes(msgs)
    var cut = start // messages [start, cut) get dropped
    while (total > budget) and (cut < protect) and
      (_role(try msgs(cut)? else return msgs end) == "assistant")
    do
      var group_end = cut + 1
      while (n > group_end) and
        (_role(try msgs(group_end)? else "" end) == "tool")
      do
        group_end = group_end + 1
      end
      if group_end > protect then
        // the group reaches into the protected tail
        break
      end
      var i = cut
      while i < group_end do
        total = total - _msg_bytes(try msgs(i)? else "" end)
        i = i + 1
      end
      cut = group_end
    end
    if cut == start then return msgs end
    var out = JSONArray
    var i: USize = 0
    while i < start do
      out = out.push(try msgs(i)? else return msgs end)
      i = i + 1
    end
    if not already then
      out =
        out.push(
          JSONObject.update("role", "user").update("content", _marker()))
    end
    i = cut
    while i < n do
      out = out.push(try msgs(i)? else return msgs end)
      i = i + 1
    end
    out
