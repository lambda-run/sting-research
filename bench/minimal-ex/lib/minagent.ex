# minimal: an agent is HTTP + tool calling + JSON. BEAM edition of ../minimal-go/main.go.
# v2: edit tool (F6), deterministic context compaction (F5). One dep (jason); transport is OTP :httpc.
defmodule Minagent do
  import Bitwise

  @model "stealth/ox-alpha"
  @max_turns 20
  @retries 8
  @budget 120_000
  @system "You are a coding agent. Use the tools to inspect and edit files in the working directory. When the task is done, reply with a short summary and no tool call."
  @marker %{"role" => "user", "content" => "[compacted: earlier turns removed]"}

  # ---- tools ----

  defp tool(name, desc, params) do
    %{"type" => "function",
      "function" => %{"name" => name, "description" => desc,
        "parameters" => %{"type" => "object", "required" => Enum.map(params, &elem(&1, 0)),
          "properties" => Map.new(params, fn {k, d} -> {k, %{"type" => "string", "description" => d}} end)}}}
  end

  defp tools do
    [tool("bash", "Run a shell command in the working directory.", [{"cmd", "the command"}]),
     tool("read", "Read a file.", [{"path", "relative path"}]),
     tool("write", "Write a file, replacing it entirely.", [{"path", "relative path"}, {"content", "full contents"}]),
     tool("edit", "Replace an exact string in a file. The old string must appear exactly once.",
       [{"path", "relative path"}, {"old_string", "exact text to replace"}, {"new_string", "replacement text"}])]
  end

  def dispatch(cwd, name, args_json) do
    case Jason.decode(args_json) do
      {:error, e} -> "bad arguments: " <> Exception.message(e)
      {:ok, a} -> run_tool(name, cwd, a)
    end
  end

  defp run_tool("bash", cwd, a) do
    {out, status} = System.cmd("bash", ["-c", a["cmd"] || ""], cd: cwd, stderr_to_stdout: true)
    if status == 0, do: out, else: "exit error: exit status #{status}\n" <> out
  rescue
    e -> "error: " <> Exception.message(e)
  end

  defp run_tool("read", cwd, a) do
    case File.read(Path.join(cwd, a["path"] || "")) do
      {:ok, b} -> b
      {:error, e} -> ferr(e)
    end
  end

  defp run_tool("write", cwd, a) do
    case File.write(Path.join(cwd, a["path"] || ""), a["content"] || "") do
      :ok -> "wrote " <> a["path"]
      {:error, e} -> ferr(e)
    end
  end

  defp run_tool("edit", cwd, a) do
    path = Path.join(cwd, a["path"] || "")
    {old, new} = {a["old_string"] || "", a["new_string"] || ""}

    case File.read(path) do
      {:error, e} ->
        ferr(e)

      {:ok, b} ->
        case if(old == "", do: [], else: :binary.matches(b, old)) do
          [] -> "error: old_string not found"
          [_] ->
            case File.write(path, :binary.replace(b, old, new)) do
              :ok -> "edited " <> a["path"]
              {:error, e} -> ferr(e)
            end

          m ->
            "error: old_string is not unique (#{length(m)} matches)"
        end
    end
  end

  defp run_tool(name, _, _), do: "unknown tool " <> name

  defp ferr(e), do: "error: " <> to_string(:file.format_error(e))

  # ---- F5: compaction — pure msgs -> msgs, applied before each request ----

  def compact(msgs) do
    if csize(msgs) <= @budget, do: msgs, else: shrink(trunc_old_tools(msgs))
  end

  defp csize(msgs), do: Enum.sum(Enum.map(msgs, &byte_size(&1["content"] || "")))

  # step 1: tool contents older than the last 6 messages -> first 500 bytes
  defp trunc_old_tools(msgs) do
    old = length(msgs) - 6

    Enum.with_index(msgs, fn
      %{"role" => "tool", "content" => c} = m, i when i < old and byte_size(c) > 500 ->
        %{m | "content" => scrub(binary_part(c, 0, 500)) <> "...[compacted]"}

      m, _ ->
        m
    end)
  end

  # step 2: drop oldest (assistant, tool*) groups; one marker replaces all dropped
  defp shrink(msgs) do
    with true <- csize(msgs) > @budget,
         [sys, u1 | rest] when length(rest) > 6 <- msgs do
      {mid, tail} = Enum.split(rest, length(rest) - 6)
      groups = to_groups(mid)
      # a group whose tool results spill into the protected tail cannot be dropped
      locked = if match?([%{"role" => "tool"} | _], tail), do: 1, else: 0
      kept = drop(groups, csize([sys, u1, @marker | tail]), locked)
      if kept == groups, do: msgs, else: [sys, u1, @marker | List.flatten(kept) ++ tail]
    else
      _ -> msgs
    end
  end

  defp to_groups([]), do: []

  defp to_groups([m | rest]) do
    {ts, rest} = Enum.split_while(rest, &(&1["role"] == "tool"))
    [[m | ts] | to_groups(rest)]
  end

  defp drop(groups, fixed, locked) do
    if length(groups) > locked and fixed + Enum.sum(Enum.map(groups, &csize/1)) > @budget,
      do: drop(tl(groups), fixed, locked),
      else: groups
  end

  # ---- the loop ----

  def main(argv) do
    {:ok, _} = Application.ensure_all_started(:inets)
    {:ok, _} = Application.ensure_all_started(:ssl)

    if System.get_env("OPENROUTER_API_KEY") in [nil, ""] do
      IO.puts(:stderr, "no OPENROUTER_API_KEY")
      System.halt(1)
    end

    case argv do
      ["--fleet", n | rest] when rest != [] -> fleet(String.to_integer(n), rest)
      ["-C", dir | rest] -> single(dir, rest)
      rest -> single(".", rest)
    end
  end

  defp single(cwd, prompt_words) do
    case run(cwd, Enum.join(prompt_words, " "), :stderr) do
      {:ok, content} -> IO.puts(content) && finish(0)
      {:error, reason} -> IO.puts(:stderr, reason) && finish(1)
    end
  end

  # N agents as plain BEAM processes in one VM, each in <fleetdir>/aI
  defp fleet(n, [fleetdir | prompt_words]) do
    prompt = Enum.join(prompt_words, " ")

    results =
      Enum.map(1..n, fn i ->
        dir = Path.join(fleetdir, "a#{i}")
        File.mkdir_p!(dir)

        Task.async(fn ->
          {:ok, dev} = File.open(Path.join(dir, "agent.log"), [:write, :utf8])

          status =
            case run(dir, prompt, dev) do
              {:ok, content} -> IO.puts(dev, content) && 0
              {:error, reason} -> IO.puts(dev, reason) && 1
            end

          File.close(dev)
          File.write!(Path.join(dir, "exit"), "#{status}\n")
          {i, status}
        end)
      end)
      |> Task.await_many(:infinity)

    Enum.each(results, fn {i, s} -> IO.puts(:stderr, "a#{i}: exit #{s}") end)
    finish(if Enum.all?(results, fn {_, s} -> s == 0 end), do: 0, else: 1)
  end

  defp run(cwd, prompt, dev) do
    loop(cwd, [%{"role" => "system", "content" => @system}, %{"role" => "user", "content" => prompt}], 0, dev)
  end

  defp loop(_cwd, _msgs, turn, _dev) when turn >= @max_turns, do: {:error, "turn limit"}

  defp loop(cwd, msgs, turn, dev) do
    case call(Jason.encode!(%{"model" => @model, "messages" => compact(msgs), "tools" => tools()}), 0) do
      {:error, err} ->
        {:error, "failed: " <> err}

      {:ok, %{"choices" => [%{"message" => m} | _]}} ->
        msgs = msgs ++ [clean_msg(m)]

        case m["tool_calls"] do
          tcs when is_list(tcs) and tcs != [] ->
            results =
              Enum.map(tcs, fn %{"id" => id, "function" => %{"name" => name, "arguments" => args}} ->
                out = scrub(dispatch(cwd, name, args))
                IO.puts(dev, "· #{name}(#{trunc_s(args, 120)}) -> #{byte_size(out)} bytes")
                %{"role" => "tool", "tool_call_id" => id, "content" => trunc_s(out, 30000)}
              end)

            loop(cwd, msgs ++ results, turn + 1, dev)

          _ ->
            {:ok, m["content"] || ""}
        end

      {:ok, _} ->
        {:error, "no choices"}
    end
  end

  # keep only the wire fields the API expects back (drops e.g. "reasoning")
  defp clean_msg(m) do
    tcs =
      for tc <- m["tool_calls"] || [] do
        %{"id" => tc["id"], "type" => tc["type"] || "function",
          "function" => %{"name" => tc["function"]["name"], "arguments" => tc["function"]["arguments"]}}
      end

    base = %{"role" => "assistant", "content" => m["content"] || ""}
    if tcs == [], do: base, else: Map.put(base, "tool_calls", tcs)
  end

  # ---- transport + retry ----

  defp call(body, attempt) do
    case do_request(body) do
      {:retry, err} ->
        Process.sleep(min(1 <<< attempt, 30) * 1000)
        if attempt >= @retries, do: {:error, err}, else: call(body, attempt + 1)

      other ->
        other
    end
  end

  defp do_request(body) do
    url = String.to_charlist(System.get_env("OPENROUTER_URL") || "https://openrouter.ai/api/v1/chat/completions")
    headers = [{~c"authorization", ~c"Bearer " ++ String.to_charlist(System.get_env("OPENROUTER_API_KEY"))}]
    http_opts = [timeout: 180_000, connect_timeout: 15_000, ssl: ssl_opts()]

    case :httpc.request(:post, {url, headers, ~c"application/json", body}, http_opts, body_format: :binary) do
      {:error, err} ->
        {:retry, "http error: #{inspect(err)}"}

      {:ok, {{_, status, _}, _hdrs, raw}} when status == 429 or status >= 500 ->
        {:retry, "http #{status}: #{trunc_s(scrub(raw), 120)}"}

      {:ok, {_status, _hdrs, raw}} ->
        case Jason.decode(raw) do
          {:error, e} -> {:retry, "decode: " <> Exception.message(e)}
          {:ok, %{"error" => %{"code" => 429} = err}} -> {:retry, "api 429: #{err["message"]}"}
          {:ok, %{"error" => err}} when is_map(err) -> {:error, "api #{err["code"]}: #{err["message"]}"}
          {:ok, r} -> {:ok, r}
        end
    end
  end

  defp ssl_opts do
    [verify: :verify_peer, cacerts: :public_key.cacerts_get(), depth: 3,
     customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]]
  rescue
    # no CA store available on this OTP: fall back (noted in the report)
    _ -> [verify: :verify_none]
  end

  # ---- small helpers ----

  defp trunc_s(s, n) when byte_size(s) > n, do: scrub(binary_part(s, 0, n)) <> "...[truncated]"
  defp trunc_s(s, _), do: s

  # jason requires valid UTF-8; replace invalid bytes with U+FFFD (as Go's encoder does)
  defp scrub(bin) do
    case :unicode.characters_to_binary(bin) do
      b when is_binary(b) -> b
      _ -> do_scrub(bin, <<>>)
    end
  end

  defp do_scrub(<<>>, acc), do: acc
  defp do_scrub(<<c::utf8, rest::binary>>, acc), do: do_scrub(rest, <<acc::binary, c::utf8>>)
  defp do_scrub(<<_, rest::binary>>, acc), do: do_scrub(rest, <<acc::binary, 0xFFFD::utf8>>)

  defp finish(status) do
    {rss, pss} =
      case File.read("/proc/self/smaps_rollup") do
        {:ok, b} ->
          kb = fn key ->
            case Regex.run(~r/^#{key}:\s+(\d+) kB/m, b) do
              [_, v] -> String.to_integer(v)
              _ -> 0
            end
          end

          {kb.("Rss"), kb.("Pss")}

        _ ->
          {0, 0}
      end

    f1 = fn kb -> :erlang.float_to_binary(kb / 1024, decimals: 1) end
    erl = :erlang.float_to_binary(:erlang.memory(:total) / 1_048_576, decimals: 1)
    IO.puts(:stderr, "[mem] RSS=#{f1.(rss)}M PSS=#{f1.(pss)}M erl_total=#{erl}M procs=#{length(:erlang.processes())}")
    System.halt(status)
  end
end
