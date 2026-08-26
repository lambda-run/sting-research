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
