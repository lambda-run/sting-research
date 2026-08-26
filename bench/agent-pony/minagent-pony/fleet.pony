use "files"

actor Fleet
  """
  R9.FLEET: run N agents concurrently in ONE process, workdirs
  <dir>/a1..aN, per-agent `exit` and `agent.log`, the same per-agent
  wire behavior as single mode. Pony's unit of concurrency is the
  actor, so the fleet is simply N more `Agent` actors on the same
  scheduler; this actor only counts completions. Process exit is 1 iff
  any agent failed, and one final [mem] line goes to the real stderr.
  """

  let _env: Env
  var _remaining: USize
  var _failed: Bool = false

  new create(
    env: Env,
    key: String,
    url: String,
    model: String,
    stream: Bool,
    n: USize,
    dir: String,
    prompt: String)
  =>
    _env = env
    _remaining = n
    let auth = FileAuth(env.root)
    var i: USize = 1
    while i <= n do
      let wd = Path.join(dir, "a" + i.string())
      if FilePath(auth, wd).mkdir() then
        let log = _LogFile(FilePath(auth, Path.join(wd, "agent.log")))
        let slot =
          _FleetSlot(this, FilePath(auth, Path.join(wd, "exit")), log)
        Agent(env, key, url, model, wd, prompt, stream, log, log, slot)
      else
        // mirror the reference: mark the slot failed rather than abort
        // the whole fleet
        env.err.print(wd + ": cannot create workdir")
        match CreateFile(FilePath(auth, Path.join(wd, "exit")))
        | let f: File =>
          f.print("1")
          f.dispose()
        end
        slot_done(1)
      end
      i = i + 1
    end

  be slot_done(code: I32) =>
    """
    One agent finished; once all have, set the process exit code.
    """
    if code != 0 then _failed = true end
    _remaining = _remaining - 1
    if _remaining == 0 then
      match MemLine(_env.root)
      | let line: String => _env.err.print(line)
      end
      _env.exitcode(if _failed then 1 else 0 end)
    end

interface tag _Completion
  """
  Where an `Agent` reports its final exit code: the process in single
  mode, a fleet slot in fleet mode.
  """

  be complete(code: I32)

actor _SingleDone is _Completion
  """
  Single-agent completion: the agent's code becomes the process's exit
  code.
  """

  let _env: Env

  new create(env: Env) =>
    _env = env

  be complete(code: I32) =>
    _env.exitcode(code)

actor _LogFile is OutStream
  """
  An `OutStream` over one file, so a fleet agent's answer and
  diagnostics both land in its `agent.log`. Pony's causal message
  ordering guarantees every line sent before the agent completes is
  written before the slot's `dispose` closes the file.
  """

  var _file: (File | None)

  new create(path: FilePath) =>
    _file =
      match CreateFile(path)
      | let f: File => f
      else None end

  be print(data: ByteSeq) =>
    match _file
    | let f: File => f.print(data)
    end

  be write(data: ByteSeq) =>
    match _file
    | let f: File => f.write(data)
    end

  be printv(data: ByteSeqIter) =>
    match _file
    | let f: File => for chunk in data.values() do f.print(chunk) end
    end

  be writev(data: ByteSeqIter) =>
    match _file
    | let f: File => for chunk in data.values() do f.write(chunk) end
    end

  be flush() =>
    match _file
    | let f: File => f.flush()
    end

  be dispose() =>
    match _file
    | let f: File => f.dispose()
    end
    _file = None

actor _FleetSlot is _Completion
  """
  Per-agent completion: records `exit`, closes the agent's log, and
  reports the code to the fleet.
  """

  let _fleet: Fleet
  let _exit_path: FilePath
  let _log: _LogFile

  new create(fleet: Fleet, exit_path: FilePath, log: _LogFile) =>
    _fleet = fleet
    _exit_path = exit_path
    _log = log

  be complete(code: I32) =>
    match CreateFile(_exit_path)
    | let f: File =>
      f.print(code.string())
      f.dispose()
    end
    _log.dispose()
    _fleet.slot_done(code)
