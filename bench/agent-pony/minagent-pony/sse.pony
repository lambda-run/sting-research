use "json"

class val DecodeError
  """
  A response body that could not be turned into a usable completion —
  malformed JSON, or an SSE stream that ended without a finish_reason.
  The agent classifies it as retryable, like the reference.
  """

  let message: String

  new val create(message': String) =>
    message = message'

primitive Sse
  """
  R9.STREAM: accumulate a `text/event-stream` response body into the
  exact JSON shape a non-streaming response has, so everything
  downstream — history, compaction, tool dispatch, subsequent request
  bytes — is unchanged. Pure, testable offline; reference semantics
  from agent-rs `assemble_sse`.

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
    // one accumulating call: (index, id, type, name, arguments)
    let calls = Array[(U64, String, String, String, String)]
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
            _merge_call(calls, call)
          end
        end
      end
    end
    match \exhaustive\ finish
    | None => DecodeError("decode: stream ended without finish_reason")
    | let f: String => _response(f, content, saw_content, calls)
    end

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

  fun _merge_call(
    calls: Array[(U64, String, String, String, String)],
    call: JSONValue)
  =>
    """
    Merge one tool-call delta into the accumulator: `id`/`type` replace
    when present, `name`/`arguments` concatenate, entries keyed by
    `index`.
    """
    let nav = JSONNav(call)
    let index = try nav("index").as_i64()?.u64() else 0 end
    let id' = try nav("id").as_string()? else "" end
    let type' = try nav("type").as_string()? else "" end
    let name' = try nav("function")("name").as_string()? else "" end
    let args' = try nav("function")("arguments").as_string()? else "" end
    var i: USize = 0
    while i < calls.size() do
      try
        (let idx, let id0, let type0, let name0, let args0) = calls(i)?
        if idx == index then
          calls(i)? = (
            index,
            if id'.size() > 0 then id' else id0 end,
            if type'.size() > 0 then type' else type0 end,
            name0 + name',
            args0 + args')
          return
        end
      end
      i = i + 1
    end
    calls.push(
      (
        index,
        id',
        if type'.size() > 0 then type' else "function" end,
        name',
        args'))

  fun _response(
    finish: String,
    content: String,
    saw_content: Bool,
    calls: Array[(U64, String, String, String, String)] box)
    : JSONValue
  =>
    """
    Build the non-streaming response shape from the accumulated parts;
    tool calls are emitted in index order, content only when any
    content delta arrived.
    """
    // index order, like the reference's BTreeMap (tiny n)
    let ordered = Array[(U64, String, String, String, String)]
    for c in calls.values() do
      var pos: USize = 0
      while (pos < ordered.size()) and
        (try ordered(pos)?._1 <= c._1 else false end)
      do
        pos = pos + 1
      end
      try ordered.insert(pos, c)? end
    end
    var message = JSONObject.update("role", "assistant")
    if saw_content then message = message.update("content", content) end
    if ordered.size() > 0 then
      var arr = JSONArray
      for (_, id', type', name', args') in ordered.values() do
        arr =
          arr.push(
            JSONObject
              .update("id", id')
              .update("type", type')
              .update(
                "function",
                JSONObject
                  .update("name", name')
                  .update("arguments", args')))
      end
      message = message.update("tool_calls", arr)
    end
    JSONObject.update(
      "choices",
      JSONArray.push(
        JSONObject
          .update("finish_reason", finish)
          .update("message", message)))
