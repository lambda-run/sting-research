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

  Exit status is 0 when every agent finished with a plain reply, 1 otherwise
  (including usage errors and a missing `OPENROUTER_API_KEY`).
  """

  alias Minagent.Session

  @usage "usage: minagent-ex [--stream] [-C DIR] PROMPT... | --fleet N FLEETDIR PROMPT..."

  @doc "escript entry point."
  @spec main([String.t()]) :: no_return()
  def main(argv) do
    {:ok, _} = Application.ensure_all_started(:inets)
    {:ok, _} = Application.ensure_all_started(:ssl)

    if System.get_env("OPENROUTER_API_KEY") in [nil, ""], do: fail("no OPENROUTER_API_KEY")

    {stream?, argv} = take_stream_flag(argv)

    case argv do
      ["--fleet", n, fleetdir | prompt] -> fleet(fleet_size(n), fleetdir, prompt, stream?)
      ["--fleet" | _] -> fail(@usage)
      ["-C", dir | prompt] -> single(dir, prompt, stream?)
      prompt -> single(".", prompt, stream?)
    end
  end

  # R9.STREAM: --stream (default off) may appear anywhere before the prompt
  defp take_stream_flag(argv) do
    if "--stream" in argv, do: {true, List.delete(argv, "--stream")}, else: {false, argv}
  end

  defp fleet_size(n) do
    case Integer.parse(n) do
      {size, ""} when size >= 1 -> size
      _ -> fail("--fleet N must be a positive integer, got #{inspect(n)}")
    end
  end

  defp single(cwd, prompt_words, stream?) do
    case Session.run(cwd, Enum.join(prompt_words, " "), :stderr, stream?) do
      {:ok, content} ->
        IO.puts(content)
        finish(0)

      {:error, reason} ->
        fail(reason)
    end
  end

  # N agents as plain BEAM processes in one VM, each in <fleetdir>/aI.
  defp fleet(n, fleetdir, prompt_words, stream?) do
    prompt = Enum.join(prompt_words, " ")

    results =
      1..n
      |> Enum.map(&Task.async(fn -> run_fleet_member(fleetdir, &1, prompt, stream?) end))
      |> Task.await_many(:infinity)

    Enum.each(results, fn {i, status} -> IO.puts(:stderr, "a#{i}: exit #{status}") end)
    finish(if(Enum.all?(results, &match?({_, 0}, &1)), do: 0, else: 1))
  end

  # R7.6: one member's crash must not take the others down. The task is
  # linked to the caller, so anything that escapes here would end the whole
  # fleet; instead the member reports exit 1 and the rest carry on.
  defp run_fleet_member(fleetdir, i, prompt, stream?) do
    dir = Path.join(fleetdir, "a#{i}")

    status =
      try do
        File.mkdir_p!(dir)

        File.open!(
          Path.join(dir, "agent.log"),
          [:write, :utf8],
          &run_logged(dir, prompt, &1, stream?)
        )
      catch
        kind, reason ->
          IO.puts(:stderr, "a#{i}: crashed: " <> Exception.format(kind, reason, __STACKTRACE__))
          1
      end

    File.write(Path.join(dir, "exit"), "#{status}\n")
    {i, status}
  end

  defp run_logged(dir, prompt, log, stream?) do
    case Session.run(dir, prompt, log, stream?) do
      {:ok, content} ->
        IO.puts(log, content)
        0

      {:error, reason} ->
        IO.puts(log, reason)
        1
    end
  end

  defp fail(message) do
    IO.puts(:stderr, message)
    finish(1)
  end

  defp finish(status), do: System.halt(status)
end
