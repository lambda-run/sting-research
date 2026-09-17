use "http"
use "process"
use "time"

class val _ResponseHandlerFactory is HandlerFactory
  """
  Creates a `_ResponseHandler` per HTTP session, carrying the request
  sequence number so the `Agent` can discard stale callbacks, and
  whether the response is an SSE stream whose progress must be
  reported.
  """

  let _agent: Agent
  let _seq: USize
  let _stream: Bool

  new val create(agent: Agent, seq: USize, stream: Bool) =>
    _agent = agent
    _seq = seq
    _stream = stream

  fun apply(session: HTTPSession): HTTPHandler ref^ =>
    _ResponseHandler(_agent, _seq, session, _stream)

class _ResponseHandler is HTTPHandler
  """
  Accumulates one HTTP response and forwards it to the `Agent` exactly
  once — as `http_done` on success or `http_failed` on transport
  failure. Delivery is idempotent via `_done` because the library can
  follow a delivered response with a late `failed(ConnectionClosed)`.

  In stream mode every complete SSE line that advances the stream
  (`Sse.advances`) is reported as `http_progress`, which feeds the
  agent's R7.5 no-progress guard.
  """

  let _agent: Agent
  let _seq: USize
  let _session: HTTPSession
  let _stream: Bool
  var _status: U16 = 0
  let _buf: String ref = String
  var _scanned: USize = 0
  var _done: Bool = false

  new create(
    agent: Agent,
    seq: USize,
    session: HTTPSession,
    stream: Bool)
  =>
    _agent = agent
    _seq = seq
    _session = session
    _stream = stream

  fun ref apply(response: Payload val) =>
    """
    Oneshot (Content-Length) responses arrive complete right here and
    the library never calls `finished()` for them, so deliver
    immediately; chunked responses stream through `chunk()` and end
    with `finished()`.
    """
    _status = response.status
    try
      for piece in response.body()?.values() do _buf.append(piece) end
    end
    if response.transfer_mode is OneshotTransfer then finished() end

  fun ref chunk(data: ByteSeq val) =>
    _buf.append(data)
    if _stream then _report_progress() end

  fun ref _report_progress() =>
    """
    Scan the lines completed by the latest chunk and report once if any
    of them advanced the stream.
    """
    var advanced = false
    while true do
      let nl =
        try _buf.find("\n", _scanned.isize())?.usize() else break end
      let line: String = _buf.substring(_scanned.isize(), nl.isize())
      _scanned = nl + 1
      if Sse.advances(line) then advanced = true end
    end
    if advanced then _agent.http_progress(_seq) end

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
      match \exhaustive\ reason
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
  """
  One-shot backoff timer: re-enters the agent loop via `do_request`.
  """

  let _agent: Agent

  new iso create(agent: Agent) =>
    _agent = agent

  fun ref apply(timer: Timer, count: U64): Bool =>
    _agent.do_request()
    false

class _BashNotify is ProcessNotify
  """
  Collects a child process's stdout and stderr in arrival order and
  reports the merged output to the `Agent` exactly once, prefixed with
  the exit status when the command failed. `_reported` guards against
  the library invoking both `failed` and `dispose`.
  """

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

  fun ref dispose(
    process: ProcessMonitor ref,
    child_exit_status: ProcessExitStatus)
  =>
    match \exhaustive\ child_exit_status
    | let e: Exited if e.exit_code() == 0 => _report(_buf.clone())
    | let e: Exited =>
      _report(
        "exit error: exit status " + e.exit_code().string() + "\n" +
        _buf.clone())
    | let s: Signaled =>
      _report(
        "exit error: signal " + s.signal().string() + "\n" + _buf.clone())
    end

  fun ref _report(out: String) =>
    if not _reported then
      _reported = true
      _agent.tool_result(_id, out)
    end

class _TimeoutNotify is TimerNotify
  """
  One-shot request deadline (wall clock, or the R7.5 no-progress guard):
  tells the agent which request timed out and why.
  """

  let _agent: Agent
  let _seq: USize
  let _reason: String

  new iso create(agent: Agent, seq: USize, reason: String) =>
    _agent = agent
    _seq = seq
    _reason = reason

  fun ref apply(timer: Timer, count: U64): Bool =>
    _agent.timed_out(_seq, _reason)
    false
