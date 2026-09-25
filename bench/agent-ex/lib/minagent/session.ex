defmodule Minagent.Session do
  @moduledoc """
  The conversation loop: send the history, dispatch any tool calls the model
  makes, append their results, repeat — up to 20 turns.
  """

  alias Minagent.{Client, Compactor, Text, Tools}

  @max_turns 20
  @model "stealth/ox-alpha"
  @system_prompt "You are a coding agent. Use the tools to inspect and edit files in the working directory. When the task is done, reply with a short summary and no tool call."

  @doc false
  # the exact system-prompt bytes; public so the offline tests can pin them to bench/spec
  @spec system_prompt() :: String.t()
  def system_prompt, do: @system_prompt

  @doc """
  Run one agent to completion in `cwd`.

  Tool-call log lines go to `device`; with `stream?` each response arrives as
  SSE (the request carries `"stream": true`) but is assembled into the same
  shape, so the rest of the loop is identical. Returns the model's final
  reply, or an error string ("turn limit", "no choices", or a
  "failed: ..."-prefixed transport error).
  """
  @spec run(Path.t(), String.t(), IO.device(), boolean()) ::
          {:ok, String.t()} | {:error, String.t()}
  def run(cwd, prompt, device, stream? \\ false) do
    history = [
      %{"role" => "system", "content" => @system_prompt},
      %{"role" => "user", "content" => prompt}
    ]

    loop(cwd, history, 0, device, stream?)
  end

  defp loop(_cwd, _history, @max_turns, _device, _stream?), do: {:error, "turn limit"}

  defp loop(cwd, history, turn, device, stream?) do
    with {:ok, reply} <- request(history, stream?) do
      case reply["tool_calls"] do
        [_ | _] = calls ->
          history = history ++ [echo(reply) | run_calls(cwd, calls, device)]
          loop(cwd, history, turn + 1, device, stream?)

        _none ->
          {:ok, reply["content"] || ""}
      end
    end
  end

  defp request(history, stream?) do
    request = %{
      "model" => System.get_env("MODEL", @model),
      "messages" => Compactor.compact(history),
      "tools" => Tools.specs()
    }

    # only ever ADD the key: with --stream off the request bytes stay frozen
    request = if stream?, do: Map.put(request, "stream", true), else: request

    case Client.post(Jason.encode!(request), stream?) do
      {:ok, %{"choices" => [%{"message" => reply} | _]}} -> {:ok, reply}
      {:ok, _no_choices} -> {:error, "no choices"}
      {:error, reason} -> {:error, "failed: " <> reason}
    end
  end

  defp run_calls(cwd, calls, device) do
    Enum.map(calls, fn %{"id" => id, "function" => %{"name" => name, "arguments" => args}} ->
      output = cwd |> Tools.dispatch(name, args) |> Text.scrub()
      IO.puts(device, "· #{name}(#{Text.truncate(args, 120)}) -> #{byte_size(output)} bytes")
      %{"role" => "tool", "tool_call_id" => id, "content" => Text.truncate(output, 30_000)}
    end)
  end

  # Echo back only the wire fields the contract defines for an assistant
  # message — role, content, tool_calls — dropping provider extras such as
  # "reasoning" so they never re-enter the request bytes.
  defp echo(reply) do
    message = %{"role" => "assistant", "content" => reply["content"] || ""}

    case reply["tool_calls"] do
      [_ | _] = calls -> Map.put(message, "tool_calls", Enum.map(calls, &echo_call/1))
      _none -> message
    end
  end

  defp echo_call(call) do
    %{
      "id" => call["id"],
      "type" => call["type"] || "function",
      "function" => %{
        "name" => call["function"]["name"],
        "arguments" => call["function"]["arguments"]
      }
    }
  end
end
