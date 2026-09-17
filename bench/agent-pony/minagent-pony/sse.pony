use "json"

class val DecodeError
  """
  A response body that could not be turned into a usable completion —
  malformed JSON, or an SSE stream that ended without a finish_reason.
  The agent classifies it as retryable (UPGRADE.md §12).
  """

  let message: String

  new val create(message': String) =>
    message = message'

primitive Sse
  """
  R9.STREAM: accumulate a `text/event-stream` response body into the
  exact JSON shape a non-streaming response has, so everything
  downstream — history, compaction, tool dispatch, subsequent request
  bytes — is unchanged. Pure, testable offline; the accumulation rules
  are UPGRADE.md §12's.

  SSE comments (`: ...`), event fields, and blank lines are skipped;
  `data:` payload deltas are merged — content appended, tool calls
  keyed by `index` with `name`/`arguments` concatenated across chunks —
  and `data: [DONE]` ends the stream. CRLF line endings are handled. A
  stream that ends without a `finish_reason` (including a mid-JSON cut
  or a [DONE] with no finish) is a `DecodeError`, which the agent
  retries with the same backoff as any decode failure. A mid-stream
  `error` event is returned as-is, giving it the same classification as
  a non-streaming error body.
  """

  fun assemble(body: String): (JSONValue | DecodeError) =>
    """
    Merge every `data:` delta in `body` into one non-streaming-shaped
    response, or a `DecodeError` for a malformed or truncated stream.
    """
    var content = ""
    var saw_content = false
    var finish: (String | None) = None
    let calls = Array[_CallAcc]
    for raw in body.split_by("\n").values() do
      let line = _chomp_cr(raw)
      if not line.at("data:", 0) then continue end
      let payload: String = recover val line.substring(5) .> strip() end
      if payload == "[DONE]" then break end
      match \exhaustive\ JSONParser.parse(payload)
      | let e: JSONParseError =>
        return DecodeError("decode: " + e.message)
      | let chunk: JSONValue =>
        let cnav = JSONNav(chunk)
        if cnav("error").found() then
          // classified exactly like a non-streaming error body
          return chunk
        end
        let choice = cnav("choices")(USize(0))
        try finish = choice("finish_reason").as_string()? end
        try
          content = content + choice("delta")("content").as_string()?
          saw_content = true
        end
        try
          for call in choice("delta")("tool_calls").as_array()?.values() do
            _call_for(calls, JSONNav(call)).merge(JSONNav(call))
          end
        end
      end
    end
    match \exhaustive\ finish
    | None => DecodeError("decode: stream ended without finish_reason")
    | let f: String => _response(f, content, saw_content, calls)
    end

  fun advances(line: String): Bool =>
    """
    R7.5: whether one raw SSE line carries progress — a `data:` payload
    with a finish_reason, content, a tool-call delta, or an error
    object. Comments, keepalives, blank lines, `[DONE]`, empty deltas,
    and unparsable payloads do not count, so a stalled stream that only
    emits keepalives still trips the agent's no-progress guard.
    """
    let text = _chomp_cr(line)
    if not text.at("data:", 0) then return false end
    let payload: String = recover val text.substring(5) .> strip() end
    if payload == "[DONE]" then return false end
    match \exhaustive\ JSONParser.parse(payload)
    | let _: JSONParseError => false
    | let chunk: JSONValue =>
      let cnav = JSONNav(chunk)
      let choice = cnav("choices")(USize(0))
      cnav("error").found() or
        _is_string(choice("finish_reason")) or
        _is_string(choice("delta")("content")) or
        (try choice("delta")("tool_calls").size()? > 0 else false end)
    end

  fun _is_string(nav: JSONNav): Bool =>
    """
    Whether the navigated value is a string — `null` finish_reason and
    content placeholders carry no progress.
    """
    try nav.as_string()?; true else false end

  fun _chomp_cr(line: String): String =>
    """
    Drop one trailing carriage return, for CRLF event streams.
    """
    try
      if line(line.size() - 1)? == '\r' then
        line.trim(0, line.size() - 1)
      else
        line
      end
    else
      line
    end

  fun _call_for(calls: Array[_CallAcc], delta: JSONNav): _CallAcc =>
    """
    The accumulator for this delta's `index`, created on first sight.
    """
    let index = try delta("index").as_i64()?.u64() else 0 end
    for existing in calls.values() do
      if existing.index == index then return existing end
    end
    let fresh = _CallAcc(index)
    calls.push(fresh)
    fresh

  fun _response(
    finish: String,
    content: String,
    saw_content: Bool,
    calls: Array[_CallAcc] box)
    : JSONValue
  =>
    """
    Build the non-streaming response shape from the accumulated parts;
    tool calls are emitted in ascending index order, content only when
    any content delta arrived.
    """
    let ordered = Array[_CallAcc box]
    for c in calls.values() do
      var pos: USize = 0
      while (pos < ordered.size()) and
        (try ordered(pos)?.index <= c.index else false end)
      do
        pos = pos + 1
      end
      try ordered.insert(pos, c)? end
    end
    var message = JSONObject.update("role", "assistant")
    if saw_content then message = message.update("content", content) end
    if ordered.size() > 0 then
      var arr = JSONArray
      for c in ordered.values() do arr = arr.push(c.json()) end
      message = message.update("tool_calls", arr)
    end
    JSONObject.update(
      "choices",
      JSONArray.push(
        JSONObject
          .update("finish_reason", finish)
          .update("message", message)))

class ref _CallAcc
  """
  One tool call accumulated across stream deltas, as a typed value —
  the JSON walking stays at the edges (`merge` in, `json` out) instead
  of threading a tree through the accumulation logic.
  """

  let index: U64
  var id: String = ""
  var typ: String = "function"
  var name: String = ""
  var args: String = ""

  new create(index': U64) =>
    index = index'

  fun ref merge(delta: JSONNav) =>
    """
    Merge one delta: `id`/`type` replace when present, `name` and
    `arguments` concatenate.
    """
    try id = delta("id").as_string()? end
    try typ = delta("type").as_string()? end
    try name = name + delta("function")("name").as_string()? end
    try args = args + delta("function")("arguments").as_string()? end

  fun json(): JSONObject =>
    """
    The assembled call in the non-streaming wire shape.
    """
    JSONObject
      .update("id", id)
      .update("type", typ)
      .update(
        "function",
        JSONObject.update("name", name).update("arguments", args))
