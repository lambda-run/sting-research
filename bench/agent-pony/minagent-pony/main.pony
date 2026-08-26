actor Main
  """
  CLI entry point. Parses `-C <dir>` (working directory), `-m <model>`,
  and the remaining words as the prompt; reads `OPENROUTER_API_KEY` and
  the §6 `OPENROUTER_URL` override from the environment; then hands off
  to `Agent`. Exits 1 with a message on stderr when the key or prompt is
  missing.
  """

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
      if v.at("OPENROUTER_URL=", 0) then url = v.substring(15) end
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
