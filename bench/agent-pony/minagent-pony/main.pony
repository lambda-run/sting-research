actor Main
  """
  CLI entry point. Parses `-C <dir>` (working directory), `-m <model>`,
  `--stream` (R9 SSE mode, default off), `--fleet N <fleetdir>` (R9
  fleet mode), and the remaining words as the prompt; reads
  `OPENROUTER_API_KEY` and the §6 `OPENROUTER_URL` override from the
  environment; then hands off to one `Agent` or a `Fleet`. Exits 1 with
  a message on stderr when the key or prompt is missing, when a flag
  lacks its value, or when the fleet size is not a positive integer.
  """

  new create(env: Env) =>
    var cwd = "."
    var model = "stealth/ox-alpha"
    var stream = false
    var fleet_n: USize = 0
    var usage_error = false
    let prompt = Array[String]
    var i: USize = 1
    try
      while i < env.args.size() do
        let a = env.args(i)?
        if (a == "-C") or (a == "-m") or (a == "--fleet") then
          let value = try env.args(i + 1)? else usage_error = true; "" end
          match a
          | "-C" => cwd = value
          | "-m" => model = value
          else
            fleet_n = try value.usize()? else 0 end
            if fleet_n == 0 then usage_error = true end
          end
          i = i + 2
        elseif a == "--stream" then
          stream = true
          i = i + 1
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
      if v.at("OPENROUTER_URL=", 0) then url = v.substring(15) end
    end

    if key == "" then
      env.err.print("no OPENROUTER_API_KEY")
      env.exitcode(1)
    elseif usage_error or (prompt.size() == 0) or
      ((fleet_n > 0) and (prompt.size() < 2))
    then
      env.err.print(
        "usage: minagent-pony [-C dir] [-m model] [--stream] " +
        "[--fleet N <fleetdir>] <prompt...>")
      env.exitcode(1)
    elseif fleet_n > 0 then
      let fleetdir = try prompt.shift()? else "" end
      Fleet(
        env,
        key,
        url,
        model,
        stream,
        fleet_n,
        fleetdir,
        " ".join(prompt.values()))
    else
      Agent(
        env,
        key,
        url,
        model,
        cwd,
        " ".join(prompt.values()),
        stream,
        env.out,
        env.err,
        _SingleDone(env))
    end
