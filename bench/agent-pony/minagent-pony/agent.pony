use "backpressure"
use "files"
use "http"
use "json"
use "net"
use "process"
use "random"
use "ssl/net"
use "time"

actor Agent
  """
  The agent loop as an actor state machine.

  One turn is: `next_turn` -> `do_request` (POST the conversation) ->
  `http_done` (parse the response) -> either print the final answer and
  stop, or run the requested tool calls one at a time -> `next_turn`.
  Transport and tool callbacks arrive through the classes in
  handlers.pony, which forward into the behaviors below.

  Retries: transport failures, HTTP 429/5xx, undecodable bodies,
  API-level 429s, and timed-out requests back off exponentially with
  full jitter (`Backoff`: 1s, 2s, 4s, ... capped at 30s, each halved
  and dithered) up to `_max_retries` times per turn; the final failure
  is reported without a sleep (R7.4).

  Every request is bounded by a `_wall_secs` deadline, and in `--stream`
  mode additionally by an `_idle_secs` no-progress guard (R7.5) that the
  response handler re-arms on every SSE line that advances the stream.
  Either firing abandons the connection and retries.

  A request sequence number (`_seq`) guards against stale callbacks:
  the number is retired as soon as a request settles or is abandoned,
  so a late event from an old connection (a keepalive close racing a
  retry, a timed-out session, a deadline that fired as the response
  landed) is ignored rather than mistaken for the in-flight request.
  """

  let _env: Env
  let _key: String
  let _url: String
  let _model: String
  let _cwd: String
  let _stream: Bool
  let _out: OutStream
  let _err: OutStream
  let _notify: _Completion
  let _timers: Timers = Timers
  let _rand: Rand
  let _tools: JSONArray
  var _msgs: JSONArray
  var _turn: USize = 0
  let _max_turns: USize = 20
  var _attempt: USize = 0
  let _max_retries: USize = 8
  let _wall_secs: U64 = 180
  let _idle_secs: U64 = 30
  var _seq: USize = 0
  var _client: (HTTPClient | None) = None
  var _wall: (Timer tag | None) = None
  var _idle: (Timer tag | None) = None
  embed _pending: Array[(String, String, String)] = _pending.create()
  var _cur_name: String = ""
  var _cur_args: String = ""

  new create(
    env: Env,
    key: String,
    url: String,
    model: String,
    cwd: String,
    prompt: String,
    stream: Bool,
    out: OutStream,
    err: OutStream,
    notify: _Completion)
  =>
    """
    Seed the conversation with the canonical system message (byte-frozen
    by bench/spec/system-prompt.txt) and the user's prompt, then start
    the first turn. `out`/`err`/`notify` abstract the destination:
    stdout/stderr and the process exit code in single mode, the agent's
    log file and fleet slot in fleet mode.
    """
    _env = env
    _key = key
    _url = url
    _model = model
    _cwd = cwd
    _stream = stream
    _out = out
    _err = err
    _notify = notify
    // seeded per actor, so fleet agents jitter independently (R7.3)
    _rand = Rand(Time.nanos(), (digestof this).u64())
    _tools = _make_tools()
    _msgs = JSONArray
      .push(
        JSONObject
          .update("role", "system")
          .update(
            "content",
            "You are a coding agent. Use the tools to inspect and edit " +
            "files in the working directory. When the task is done, reply " +
            "with a short summary and no tool call."))
      .push(
        JSONObject
          .update("role", "user")
          .update("content", prompt))
    next_turn()

  be next_turn() =>
    """
    Begin a turn: enforce the turn limit, reset the retry counter, and
    fire the request.
    """
    if _turn >= _max_turns then
      _err.print("turn limit")
      _notify.complete(1)
      _shutdown()
      return
    end
    _turn = _turn + 1
    _attempt = 0
    do_request()

  be do_request() =>
    """
    Compact the history (F5) and POST it. Also the retry entry point:
    `_RetryNotify` re-invokes this after a backoff, so compaction stays
    idempotent across attempts. A fresh `HTTPClient` per attempt keeps
    connection state out of the retry logic; the previous one, if any,
    is already disposed.
    """
    _msgs = Compact(_msgs)
    _abandon()
    var request = JSONObject
      .update("model", _model)
      .update("messages", _msgs)
      .update("tools", _tools)
    if _stream then request = request.update("stream", true) end
    let body: String val = request.print()
    try
      let url = URL.valid(_url)?
      let sslctx: (SSLContext | None) =
        try
          recover
            SSLContext
              .> set_client_verify(true)
              .> set_authority(
                FilePath(
                  FileAuth(_env.root),
                  "/etc/ssl/certs/ca-certificates.crt"))?
          end
        else
          None
        end
      let client =
        HTTPClient(
          TCPConnectAuth(_env.root),
          _ResponseHandlerFactory(this, _seq, _stream),
          consume sslctx
          where pipeline = false)
      let req = Payload.request("POST", url)
      req("Authorization") = "Bearer " + _key
      req("Content-Type") = "application/json"
      req.add_chunk(body)
      client(consume req)?
      _client = client
      _wall =
        _arm(
          _wall_secs,
          "timeout: no response within " + _wall_secs.string() + "s")
      if _stream then _arm_idle() end
    else
      _retry("request setup failed")
    end

  be http_progress(seq: USize) =>
    """
    The in-flight stream advanced (R7.5): push the no-progress deadline
    out again.
    """
    if (seq == _seq) and _stream then _arm_idle() end

  be timed_out(seq: USize, reason: String) =>
    """
    The wall or no-progress deadline passed with the request still in
    flight: abandon the connection and retry.
    """
    if seq != _seq then return end
    _abandon()
    _retry(reason)

  be http_failed(seq: USize, reason: String) =>
    """
    A transport-level failure from the response handler; retryable.
    """
    if seq != _seq then return end
    _settle()
    _retry(reason)

  be http_done(seq: USize, status: U16, body: String) =>
    """
    A complete response body. Retry on 429/5xx, undecodable JSON, and
    API-level 429; exit on other API errors; otherwise append the
    assistant message and either finish (no tool calls) or start
    executing the requested tools.
    """
    if seq != _seq then return end
    _settle()
    if (status == 429) or (status >= 500) then
      _retry("http " + status.string() + ": " + _trunc(body, 120))
      return
    end
    let parsed: (JSONValue | DecodeError) =
      if _stream then
        Sse.assemble(body)
      else
        match \exhaustive\ JSONParser.parse(body)
        | let v: JSONValue => v
        | let e: JSONParseError => DecodeError("decode: " + e.message)
        end
      end
    match \exhaustive\ parsed
    | let e: DecodeError =>
      _retry(e.message)
    | let v: JSONValue =>
      let nav = JSONNav(v)
      if nav("error").found() then
        let msg = try nav("error")("message").as_string()? else "" end
        let code = try nav("error")("code").as_i64()? else 0 end
        if code == 429 then
          _retry("api 429: " + msg)
        else
          _err.print("failed: api " + code.string() + ": " + msg)
          _notify.complete(1)
          _shutdown()
        end
        return
      end
      let mnav = nav("choices")(USize(0))("message")
      let message =
        try
          mnav.as_object()?
        else
          _err.print("no choices")
          _notify.complete(1)
          _shutdown()
          return
        end
      _msgs = _msgs.push(message)
      let calls = try mnav("tool_calls").as_array()? else JSONArray end
      if calls.size() == 0 then
        _out.print(try mnav("content").as_string()? else "" end)
        _notify.complete(0)
        _shutdown()
        return
      end
      for call in calls.values() do
        let cnav = JSONNav(call)
        _pending.push(
          (
            try cnav("id").as_string()? else "" end,
            try cnav("function")("name").as_string()? else "" end,
            try cnav("function")("arguments").as_string()? else "{}" end))
      end
      _run_next_tool()
    end

  be tool_result(id: String, out: String) =>
    """
    Record one tool's output: log a trace line to stderr, append the
    tool message (output truncated to 30000 bytes), and move on to the
    next pending call — or the next turn when none remain.
    """
    _err.print(
      "· " + _cur_name + "(" + _trunc(_cur_args, 120) + ") -> " +
      out.size().string() + " bytes")
    _msgs =
      _msgs.push(
        JSONObject
          .update("role", "tool")
          .update("tool_call_id", id)
          .update("content", _trunc(out, 30000)))
    _run_next_tool()

  fun tag _tool(
    name: String,
    desc: String,
    params: Array[(String, String)] box)
    : JSONObject
  =>
    """
    Build one tool schema from (name, description) parameter pairs.
    Every parameter is a required string — true for all four tools.
    """
    var props = JSONObject
    var required = JSONArray
    for (pname, pdesc) in params.values() do
      props =
        props.update(
          pname,
          JSONObject.update("type", "string").update("description", pdesc))
      required = required.push(pname)
    end
    JSONObject
      .update("type", "function")
      .update(
        "function",
        JSONObject
          .update("name", name)
          .update("description", desc)
          .update(
            "parameters",
            JSONObject
              .update("type", "object")
              .update("properties", props)
              .update("required", required)))

  fun tag _make_tools(): JSONArray =>
    """
    The four tool schemas, byte-canonical with bench/spec/tools.json.
    """
    JSONArray
      .push(
        _tool(
          "bash",
          "Run a shell command in the working directory.",
          [("cmd", "the command")]))
      .push(_tool("read", "Read a file.", [("path", "relative path")]))
      .push(
        _tool(
          "write",
          "Write a file, replacing it entirely.",
          [ ("path", "relative path")
            ("content", "full contents") ]))
      .push(
        _tool(
          "edit",
          "Replace an exact string in a file. The old string must appear " +
          "exactly once.",
          [ ("path", "relative path")
            ("old_string", "exact text to replace")
            ("new_string", "replacement text") ]))

  fun ref _run_next_tool() =>
    """
    Pop and dispatch the next pending tool call. read/write/edit run
    synchronously here; bash completes asynchronously through
    `_BashNotify`, which calls back into `tool_result`.
    """
    if _pending.size() == 0 then
      next_turn()
      return
    end
    (let id, let name, let args) = try _pending.shift()? else return end
    _cur_name = name
    _cur_args = args
    let nav =
      match \exhaustive\ JSONParser.parse(args)
      | let v: JSONValue => JSONNav(v)
      | let e: JSONParseError =>
        tool_result(id, "bad arguments: " + e.message)
        return
      end
    let arg =
      {(k: String)(nav): String =>
        try nav(k).as_string()? else "" end}
    match name
    | "bash" => _run_bash(id, arg("cmd"))
    | "read" => _run_read(id, arg("path"))
    | "write" => _run_write(id, arg("path"), arg("content"))
    | "edit" =>
      _run_edit(id, arg("path"), arg("old_string"), arg("new_string"))
    else
      tool_result(id, "unknown tool " + name)
    end

  fun _run_bash(id: String, cmd: String) =>
    """
    Spawn `/bin/bash -c <cmd>` in the working directory with this
    process's environment. Output (stdout and stderr, in arrival order)
    comes back through `_BashNotify`.
    """
    var shell: String = "/bin/bash"
    for v in _env.vars.values() do
      if v.at("AGENT_SHELL=", 0) then shell = v.substring(12) end
    end
    match \exhaustive\ StartProcess(
      StartProcessAuth(_env.root),
      ApplyReleaseBackpressureAuth(_env.root),
      _BashNotify(this, id),
      FilePath(FileAuth(_env.root), shell),
      recover val [shell; "-c"; cmd] end,
      _env.vars,
      FilePath(FileAuth(_env.root), _cwd))
    | let monitor: ProcessMonitor => monitor.done_writing()
    | let e: ProcessError => tool_result(id, "exit error: " + e.string())
    end

  fun _run_read(id: String, path: String) =>
    """
    The read tool: return the file's contents, confined to the working
    directory (R7.1).
    """
    if PathEscapes(path) then
      tool_result(id, "error: path escapes working directory: " + path)
      return
    end
    tool_result(
      id,
      match _get(path)
      | let s: String => s
      else "error: cannot open " + path end)

  fun _run_write(id: String, path: String, content: String) =>
    """
    The write tool: replace the file's contents entirely, confined to
    the working directory (R7.1).
    """
    if PathEscapes(path) then
      tool_result(id, "error: path escapes working directory: " + path)
      return
    end
    tool_result(
      id,
      if _put(path, content) then "wrote " + path
      else "error: cannot write " + path end)

  fun _run_edit(
    id: String,
    path: String,
    old_string: String,
    new_string: String)
  =>
    """
    The edit tool (F6): apply the pure `Edit` splice to the file's
    contents, confined to the working directory (R7.1), and report
    success or the spec-mandated error strings.
    """
    if PathEscapes(path) then
      tool_result(id, "error: path escapes working directory: " + path)
      return
    end
    let content =
      match _get(path)
      | let s: String => s
      else
        tool_result(id, "error: cannot open " + path)
        return
      end
    tool_result(
      id,
      match \exhaustive\ Edit(content, old_string, new_string)
      | let edited: String =>
        if _put(path, edited) then "edited " + path
        else "error: cannot write " + path end
      | USize(0) => "error: old_string not found"
      | let n: USize =>
        "error: old_string is not unique (" + n.string() + " matches)"
      end)

  fun _get(path: String): (String | None) =>
    """
    Read a file relative to the working directory, or None on failure.
    """
    match OpenFile(FilePath(FileAuth(_env.root), Path.join(_cwd, path)))
    | let f: File =>
      let s: String = f.read_string(f.size())
      f.dispose()
      s
    else
      None
    end

  fun _put(path: String, content: String): Bool =>
    """
    Replace a file's contents relative to the working directory.
    """
    match CreateFile(FilePath(FileAuth(_env.root), Path.join(_cwd, path)))
    | let f: File =>
      let ok = f.set_length(0) and f.write(content) and f.flush()
      f.dispose()
      ok
    else
      false
    end

  fun ref _retry(reason: String) =>
    """
    Schedule a retry after a jittered exponential backoff (`Backoff`),
    or give up with exit code 1 — without sleeping (R7.4) — once the
    retry budget is spent.
    """
    if _attempt >= _max_retries then
      _err.print("failed: " + reason)
      _notify.complete(1)
      _shutdown()
      return
    end
    let ms = Backoff.delay_ms(_attempt, _rand)
    _attempt = _attempt + 1
    _timers(Timer(_RetryNotify(this), ms * 1_000_000))

  fun ref _arm(secs: U64, reason: String): Timer tag =>
    """
    Start a one-shot deadline for the in-flight request and return its
    handle for cancellation.
    """
    let timer = Timer(_TimeoutNotify(this, _seq, reason), secs * 1_000_000_000)
    let handle: Timer tag = timer
    _timers(consume timer)
    handle

  fun ref _arm_idle() =>
    """
    (Re)start the R7.5 no-progress deadline.
    """
    match _idle
    | let t: Timer tag => _timers.cancel(t)
    end
    _idle = _arm(_idle_secs, "timeout: stream stalled")

  fun ref _settle() =>
    """
    Retire the in-flight request: bump `_seq` so any of its late
    callbacks (handler events, a deadline already fired) are ignored,
    cancel its deadlines, and forget its client, whose session the
    response handler closes itself.
    """
    _seq = _seq + 1
    match _wall
    | let t: Timer tag => _timers.cancel(t)
    end
    match _idle
    | let t: Timer tag => _timers.cancel(t)
    end
    _wall = None
    _idle = None
    _client = None

  fun ref _abandon() =>
    """
    Close the in-flight request's connection, then retire it.
    """
    match _client
    | let c: HTTPClient => c.dispose()
    end
    _settle()

  fun ref _shutdown() =>
    """
    Release the timer wheel and any open connection so the runtime can
    quiesce and exit.
    """
    _abandon()
    _timers.dispose()

  fun tag _trunc(s: String, n: USize): String =>
    """
    Truncate to n bytes with the canonical "...[truncated]" suffix.
    """
    if s.size() > n then s.trim(0, n) + "...[truncated]" else s end
