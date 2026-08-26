defmodule Minagent do
  @moduledoc """
  minimal: an agent is HTTP + tool calling + JSON.

  An OTP escript implementing the bench contract (`bench/spec/` +
  `UPGRADE.md`): bash/read/write/edit tools (F6), deterministic context
  compaction (F5), `OPENROUTER_URL` override (§6), SSE streaming (§12).

  Two modes:

      minagent-ex [-C DIR] PROMPT...            one agent; DIR defaults to "."
      minagent-ex --fleet N FLEETDIR PROMPT...  N concurrent agents in one VM,
                                                working in FLEETDIR/a1..aN

  `--stream` (either mode, default off) receives responses as SSE (§12).

  Exit status is 0 when every agent finished with a plain reply, 1 otherwise.
  A `[mem] RSS=..M PSS=..M ...` line is printed to stderr before exit.
  """

  alias Minagent.Session

  @doc "escript entry point."
  @spec main([String.t()]) :: no_return()
  def main(argv) do
    {:ok, _} = Application.ensure_all_started(:inets)
    {:ok, _} = Application.ensure_all_started(:ssl)

    if System.get_env("OPENROUTER_API_KEY") in [nil, ""] do
      IO.puts(:stderr, "no OPENROUTER_API_KEY")
      System.halt(1)
    end

    {stream?, argv} = take_stream_flag(argv)

    case argv do
      ["--fleet", n | [_ | _] = rest] -> fleet(String.to_integer(n), rest, stream?)
      ["-C", dir | prompt] -> single(dir, prompt, stream?)
      prompt -> single(".", prompt, stream?)
    end
  end

  # R9.STREAM: --stream (default off) may appear anywhere before the prompt
  defp take_stream_flag(argv) do
    if "--stream" in argv, do: {true, List.delete(argv, "--stream")}, else: {false, argv}
  end

  defp single(cwd, prompt_words, stream?) do
    case Session.run(cwd, Enum.join(prompt_words, " "), :stderr, stream?) do
      {:ok, content} ->
        IO.puts(content)
        finish(0)

      {:error, reason} ->
        IO.puts(:stderr, reason)
        finish(1)
    end
  end

  # N agents as plain BEAM processes in one VM, each in <fleetdir>/aI.
  defp fleet(n, [fleetdir | prompt_words], stream?) do
    prompt = Enum.join(prompt_words, " ")

    results =
      1..n
      |> Enum.map(&Task.async(fn -> run_fleet_member(fleetdir, &1, prompt, stream?) end))
      |> Task.await_many(:infinity)

    Enum.each(results, fn {i, status} -> IO.puts(:stderr, "a#{i}: exit #{status}") end)
    finish(if(Enum.all?(results, &match?({_, 0}, &1)), do: 0, else: 1))
  end

  defp run_fleet_member(fleetdir, i, prompt, stream?) do
    dir = Path.join(fleetdir, "a#{i}")
    File.mkdir_p!(dir)
    {:ok, log} = File.open(Path.join(dir, "agent.log"), [:write, :utf8])

    status =
      case Session.run(dir, prompt, log, stream?) do
        {:ok, content} ->
          IO.puts(log, content)
          0

        {:error, reason} ->
          IO.puts(log, reason)
          1
      end

    File.close(log)
    File.write!(Path.join(dir, "exit"), "#{status}\n")
    {i, status}
  end

  # Print the [mem] line (RSS/PSS from the kernel, plus BEAM totals) and halt.
  defp finish(status) do
    smaps =
      case File.read("/proc/self/smaps_rollup") do
        {:ok, contents} -> contents
        {:error, _} -> ""
      end

    mb = fn kb -> :erlang.float_to_binary(kb / 1024, decimals: 1) end
    erl = :erlang.float_to_binary(:erlang.memory(:total) / 1_048_576, decimals: 1)

    IO.puts(
      :stderr,
      "[mem] RSS=#{mb.(smaps_kb(smaps, "Rss"))}M PSS=#{mb.(smaps_kb(smaps, "Pss"))}M " <>
        "erl_total=#{erl}M procs=#{length(:erlang.processes())}"
    )

    System.halt(status)
  end

  defp smaps_kb(smaps, field) do
    case Regex.run(~r/^#{field}:\s+(\d+) kB/m, smaps) do
      [_, kb] -> String.to_integer(kb)
      nil -> 0
    end
  end
end
