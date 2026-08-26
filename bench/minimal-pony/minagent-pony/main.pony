// minagent-pony: the minimal-go contract, ported to Pony (v2: UPGRADE.md).
// HTTP/1.1 + TLS via ponylang/http + ponylang/ssl, JSON via the stdlib "json"
// package, tools via stdlib "process"/"files". Go's sequential loop becomes an
// actor state machine: do_request -> http_done -> tools -> next_turn.
use "backpressure"
use "files"
use "http"
use "json"
use "net"
use "process"
use "ssl/net"
use "time"

actor Main
  new create(env: Env) =>
    var cwd = "."
    var model = "stealth/ox-alpha"
    let prompt = Array[String]
    var i: USize = 1
    try
      while i < env.args.size() do
        let a = env.args(i)?
        if (a == "-C") and ((i + 1) < env.args.size()) then
          cwd = env.args(i + 1)?
          i = i + 2
        elseif (a == "-m") and ((i + 1) < env.args.size()) then
          model = env.args(i + 1)?
          i = i + 2
        else
          prompt.push(a)
          i = i + 1
        end
      end
    end

    var key: String = ""
    var url: String = "https://openrouter.ai/api/v1/chat/completions"
    for v in env.vars.values() do
      if v.at("OPENROUTER_API_KEY=", 0) then key = v.substring(19) end
      if v.at("OPENROUTER_URL=", 0) then url = v.substring(15) end // §6
    end
    if key == "" then
      env.err.print("no OPENROUTER_API_KEY")
      env.exitcode(1)
    elseif prompt.size() == 0 then
      env.err.print("usage: minagent-pony [-C dir] [-m model] <prompt...>")
      env.exitcode(1)
    else
      Agent(env, key, url, model, cwd, " ".join(prompt.values()))
    end

actor Agent
  let _env: Env
  let _key: String
  let _url: String
  let _model: String
  let _cwd: String
  let _timers: Timers = Timers
  let _tools: JSONArray
  var _msgs: JSONArray
  var _turn: USize = 0
  let _max_turns: USize = 20
  var _attempt: USize = 0
  let _max_retries: USize = 8
  // sequence number so a stale HTTP callback (e.g. late keepalive close)
  // can't be mistaken for the in-flight request
  var _seq: USize = 0
  // tool calls left to run this turn, executed one at a time
  embed _pending: Array[(String, String, String)] = _pending.create()
  var _cur_name: String = ""
  var _cur_args: String = ""

  new create(env: Env, key: String, url: String, model: String, cwd: String,
    prompt: String)
  =>
    _env = env
    _key = key
    _url = url
    _model = model
    _cwd = cwd
    _tools = _make_tools()
    _msgs = JSONArray
      .push(JSONObject
        .update("role", "system")
        .update("content",
          "You are a coding agent. Use the tools to inspect and edit files " +
          "in the working directory. When the task is done, reply with a " +
          "short summary and no tool call."))
      .push(JSONObject
        .update("role", "user")
        .update("content", prompt))
    next_turn()

  // ---- tools schema (every param is a required string) ----

  fun tag _tool(name: String, desc: String,
    params: Array[(String, String)] box): JSONObject
  =>
    var props = JSONObject
    var req = JSONArray
    for (pn, pd) in params.values() do
      props = props.update(pn,
        JSONObject.update("type", "string").update("description", pd))
      req = req.push(pn)
    end
    JSONObject
      .update("type", "function")
      .update("function", JSONObject
        .update("name", name)
        .update("description", desc)
        .update("parameters", JSONObject
          .update("type", "object")
          .update("properties", props)
          .update("required", req)))

  fun tag _make_tools(): JSONArray =>
    JSONArray
      .push(_tool("bash", "Run a shell command in the working directory.",
        [("cmd", "the command")]))
      .push(_tool("read", "Read a file.",
        [("path", "relative path")]))
      .push(_tool("write", "Write a file, replacing it entirely.",
        [("path", "relative path"); ("content", "full contents")]))
      .push(_tool("edit",
        "Replace an exact string in a file. The old string must appear " +
        "exactly once.",
        [("path", "relative path"); ("old_string", "exact text to replace")
         ("new_string", "replacement text")]))

  // ---- the loop ----

  be next_turn() =>
    if _turn >= _max_turns then
      _env.err.print("turn limit")
      _env.exitcode(1)
      _report_mem()
      _shutdown()
      return
    end
    _turn = _turn + 1
    _attempt = 0
    do_request()

  be do_request() =>
    _msgs = Compact(_msgs)
    _seq = _seq + 1
    let body: String val = JSONObject
      .update("model", _model)
      .update("messages", _msgs)
      .update("tools", _tools)
      .print()
    try
      let url = URL.valid(_url)?
      let sslctx: (SSLContext | None) =
        try
          recover
            SSLContext
              .> set_client_verify(true)
              .> set_authority(FilePath(FileAuth(_env.root),
                "/etc/ssl/certs/ca-certificates.crt"))?
          end
        else
          None
        end
      let client = HTTPClient(TCPConnectAuth(_env.root),
        _ResponseHandlerFactory(this, _seq),
        consume sslctx where pipeline = false)
      let req = Payload.request("POST", url)
      req("Authorization") = "Bearer " + _key
      req("Content-Type") = "application/json"
      req.add_chunk(body)
      client(consume req)?
    else
      _retry("request setup failed")
    end

  be http_failed(seq: USize, reason: String) =>
    if seq == _seq then _retry(reason) end

  be http_done(seq: USize, status: U16, body: String) =>
    if seq != _seq then return end
    if (status == 429) or (status >= 500) then
      _retry("http " + status.string() + ": " + _trunc(body, 120))
      return
    end
    match JSONParser.parse(body)
    | let e: JSONParseError =>
      _retry("decode: " + e.message)
    | let v: JSONValue =>
      let nav = JSONNav(v)
      if nav("error").found() then
        let msg = try nav("error")("message").as_string()? else "" end
        let code = try nav("error")("code").as_i64()? else 0 end
        if code == 429 then
          _retry("api 429: " + msg)
        else
          _env.err.print("failed: api " + code.string() + ": " + msg)
          _env.exitcode(1)
          _shutdown()
        end
        return
      end
      let mnav = nav("choices")(USize(0))("message")
      let message =
        try
          mnav.as_object()?
        else
          _env.err.print("no choices")
          _env.exitcode(1)
          _shutdown()
          return
        end
      _msgs = _msgs.push(message)
      let tcs = try mnav("tool_calls").as_array()? else JSONArray end
      if tcs.size() == 0 then
        _env.out.print(try mnav("content").as_string()? else "" end)
        _report_mem()
        _shutdown()
        return
      end
      for tc in tcs.values() do
        let tn = JSONNav(tc)
        _pending.push((
          try tn("id").as_string()? else "" end,
          try tn("function")("name").as_string()? else "" end,
          try tn("function")("arguments").as_string()? else "{}" end))
      end
      _run_next_tool()
    end

  // ---- tool dispatch, one at a time ----

  fun ref _run_next_tool() =>
    if _pending.size() == 0 then
      next_turn()
      return
    end
    (let id, let name, let args) = try _pending.shift()? else return end
    _cur_name = name
    _cur_args = args
    let a =
      match JSONParser.parse(args)
      | let v: JSONValue => JSONNav(v)
      | let e: JSONParseError =>
        tool_result(id, "bad arguments: " + e.message)
        return
      end
    let arg = {(k: String)(a): String => try a(k).as_string()? else "" end }
    match name
    | "bash" => _run_bash(id, arg("cmd"))
    | "read" =>
      tool_result(id,
        match _get(arg("path"))
        | let s: String => s
        else "error: cannot open " + arg("path") end)
    | "write" =>
      tool_result(id,
        if _put(arg("path"), arg("content")) then "wrote " + arg("path")
        else "error: cannot write " + arg("path") end)
    | "edit" => _run_edit(id, arg("path"), arg("old_string"),
        arg("new_string"))
    else
      tool_result(id, "unknown tool " + name)
    end

  fun ref _run_bash(id: String, cmd: String) =>
    match StartProcess(
      StartProcessAuth(_env.root),
      ApplyReleaseBackpressureAuth(_env.root),
      _BashNotify(this, id),
      FilePath(FileAuth(_env.root), "/bin/bash"),
      recover val ["/bin/bash"; "-c"; cmd] end,
      _env.vars,
      FilePath(FileAuth(_env.root), _cwd))
    | let pm: ProcessMonitor => pm.done_writing()
    | let e: ProcessError => tool_result(id, "exit error: " + e.string())
    end

  fun ref _run_edit(id: String, path: String, old: String, nw: String) =>
    let content =
      match _get(path)
      | let s: String => s
      else
        tool_result(id, "error: cannot open " + path)
        return
      end
    tool_result(id,
      match Edit(content, old, nw)
      | let edited: String =>
        if _put(path, edited) then "edited " + path
        else "error: cannot write " + path end
      | USize(0) => "error: old_string not found"
      | let n: USize =>
        "error: old_string is not unique (" + n.string() + " matches)"
      end)

  fun ref _get(path: String): (String | None) =>
    match OpenFile(FilePath(FileAuth(_env.root), Path.join(_cwd, path)))
    | let f: File =>
      let s: String = f.read_string(f.size())
      f.dispose()
      s
    else
      None
    end

  fun ref _put(path: String, content: String): Bool =>
    match CreateFile(FilePath(FileAuth(_env.root), Path.join(_cwd, path)))
    | let f: File =>
      let ok = f.set_length(0) and f.write(content) and f.flush()
      f.dispose()
      ok
    else
      false
    end

  be tool_result(id: String, out: String) =>
    _env.err.print("· " + _cur_name + "(" + _trunc(_cur_args, 120) +
      ") -> " + out.size().string() + " bytes")
    _msgs = _msgs.push(JSONObject
      .update("role", "tool")
      .update("tool_call_id", id)
      .update("content", _trunc(out, 30000)))
    _run_next_tool()

  // ---- retry with exponential backoff capped at 30s ----

  fun ref _retry(reason: String) =>
    if _attempt >= _max_retries then
      _env.err.print("failed: " + reason)
      _env.exitcode(1)
      _shutdown()
      return
    end
    let secs = (U64(1) << _attempt.u64()).min(30)
    _attempt = _attempt + 1
    _timers(Timer(_RetryNotify(this), secs * 1_000_000_000))

  fun ref _shutdown() =>
    _timers.dispose()

  fun tag _trunc(s: String, n: USize): String =>
    if s.size() > n then s.trim(0, n) + "...[truncated]" else s end

  fun ref _report_mem() =>
    try
      // procfs files stat as size 0, so read a fixed chunk (not via _get)
      let f = OpenFile(FilePath(FileAuth(_env.root),
        "/proc/self/smaps_rollup")) as File
      let text: String = f.read_string(65536)
      f.dispose()
      var rss = ""
      var pss = ""
      for line in text.split_by("\n").values() do
        if line.at("Rss:", 0) then rss = line.clone() .> strip() end
        if line.at("Pss:", 0) then pss = line.clone() .> strip() end
      end
      _env.err.print("[mem] " + rss + " | " + pss)
    end

class val _ResponseHandlerFactory is HandlerFactory
  let _agent: Agent
  let _seq: USize

  new val create(agent: Agent, seq: USize) =>
    _agent = agent
    _seq = seq

  fun apply(session: HTTPSession): HTTPHandler ref^ =>
    _ResponseHandler(_agent, _seq, session)

class _ResponseHandler is HTTPHandler
  let _agent: Agent
  let _seq: USize
  let _session: HTTPSession
  var _status: U16 = 0
  let _buf: String ref = String
  var _done: Bool = false

  new create(agent: Agent, seq: USize, session: HTTPSession) =>
    _agent = agent
    _seq = seq
    _session = session

  fun ref apply(response: Payload val) =>
    _status = response.status
    // Oneshot (content-length) responses arrive complete right here and
    // the library never calls finished() for them; chunked ones stream
    // through chunk() and end with finished().
    try
      for piece in response.body()?.values() do _buf.append(piece) end
    end
    if response.transfer_mode is OneshotTransfer then finished() end

  fun ref chunk(data: ByteSeq val) =>
    _buf.append(data)

  fun ref finished() =>
    if not _done then
      _done = true
      _agent.http_done(_seq, _status, _buf.clone())
    end
    _session.dispose()

  fun ref cancelled() =>
    _fail("cancelled")

  fun ref failed(reason: HTTPFailureReason) =>
    _fail(
      match reason
      | AuthFailed => "auth failed"
      | ConnectFailed => "connect failed"
      | ConnectionClosed => "connection closed"
      end)
    _session.dispose()

  fun ref _fail(reason: String) =>
    if not _done then
      _done = true
      _agent.http_failed(_seq, reason)
    end

class _RetryNotify is TimerNotify
  let _agent: Agent

  new iso create(agent: Agent) =>
    _agent = agent

  fun ref apply(timer: Timer, count: U64): Bool =>
    _agent.do_request()
    false

class _BashNotify is ProcessNotify
  let _agent: Agent
  let _id: String
  let _buf: String ref = String
  var _reported: Bool = false

  new iso create(agent: Agent, id: String) =>
    _agent = agent
    _id = id

  fun ref stdout(process: ProcessMonitor ref, data: Array[U8] iso) =>
    _buf.append(consume data)

  fun ref stderr(process: ProcessMonitor ref, data: Array[U8] iso) =>
    _buf.append(consume data)

  fun ref failed(process: ProcessMonitor ref, err: ProcessError) =>
    _report("exit error: " + err.string())

  fun ref dispose(process: ProcessMonitor ref,
    child_exit_status: ProcessExitStatus)
  =>
    match child_exit_status
    | let e: Exited if e.exit_code() == 0 => _report(_buf.clone())
    | let e: Exited =>
      _report("exit error: exit status " + e.exit_code().string() + "\n" +
        _buf.clone())
    | let s: Signaled =>
      _report("exit error: signal " + s.signal().string() + "\n" +
        _buf.clone())
    end

  fun ref _report(out: String) =>
    if not _reported then
      _reported = true
      _agent.tool_result(_id, out)
    end
