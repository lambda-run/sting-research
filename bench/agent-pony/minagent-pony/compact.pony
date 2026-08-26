use "json"

primitive Compact
  """
  Deterministic context compaction (UPGRADE.md F5, §7). A pure function of
  the message list — no API calls, testable offline.

  Step 1 truncates ALL tool messages older than the last 6 messages
  (the final 6 elements of the array) to 500 bytes + "...[compacted]",
  unconditionally — no budget gate, no early exit (§7). Step 2, only if
  still over budget, drops the oldest (assistant, tool*) turn groups after
  the first user message, leaving exactly one user marker message (an
  existing marker is reused, never duplicated). Never removed: the system
  message, the first user message, the last 6 messages.
  """
  fun apply(msgs: JSONArray, budget: USize = 120000): JSONArray =>
    let out = _truncate_old_tools(msgs)
    if _bytes(out) <= budget then return out end
    _drop_old_groups(out, budget)

  fun _marker(): String => "[compacted: earlier turns removed]"

  fun _role(m: JSONValue): String =>
    try JSONNav(m)("role").as_string()? else "" end

  fun _content(m: JSONValue): String =>
    try JSONNav(m)("content").as_string()? else "" end

  fun _bytes(msgs: JSONArray): USize =>
    var n: USize = 0
    for m in msgs.values() do n = n + _content(m).size() end
    n

  fun _truncate_old_tools(msgs: JSONArray): JSONArray =>
    let protect = if msgs.size() > 6 then msgs.size() - 6 else 0 end
    var out = JSONArray
    for (i, m) in msgs.pairs() do
      let c = _content(m)
      out = out.push(
        if (i < protect) and (_role(m) == "tool") and (c.size() > 500) then
          try
            (m as JSONObject)
              .update("content", c.trim(0, 500) + "...[compacted]")
          else m end
        else m end)
    end
    out

  fun _drop_old_groups(msgs: JSONArray, budget: USize): JSONArray =>
    let n = msgs.size()
    let protect = if n > 6 then n - 6 else 0 end
    // a marker from an earlier compaction sits right after the first user
    // message; drop further groups after it, never insert a second
    let already = try _content(msgs(2)?) == _marker() else false end
    let start: USize = if already then 3 else 2 end
    var total = _bytes(msgs)
    var cut = start // messages [start, cut) get dropped
    while (total > budget) and (cut < protect)
      and (_role(try msgs(cut)? else return msgs end) == "assistant")
    do
      var e = cut + 1
      while (e < n) and (_role(try msgs(e)? else "" end) == "tool") do
        e = e + 1
      end
      if e > protect then break end // group reaches into the protected tail
      var i = cut
      while i < e do
        total = total - _content(try msgs(i)? else "" end).size()
        i = i + 1
      end
      cut = e
    end
    if cut == start then return msgs end
    var out = JSONArray
    var i: USize = 0
    while i < start do
      out = out.push(try msgs(i)? else return msgs end)
      i = i + 1
    end
    if not already then
      out = out.push(
        JSONObject.update("role", "user").update("content", _marker()))
    end
    i = cut
    while i < n do
      out = out.push(try msgs(i)? else return msgs end)
      i = i + 1
    end
    out
