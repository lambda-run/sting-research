defmodule Minagent.Session do
  @moduledoc """
  The conversation loop: send the history, dispatch any tool calls the model
  makes, append their results, repeat — up to 20 turns.
  """

  alias Minagent.{Client, Compactor, Text, Tools}

  @max_turns 20
  @model "stealth/ox-alpha"
  @system_prompt "You are a coding agent. Use the tools to inspect and edit files in the working directory. When the task is done, reply with a short summary and no tool call."

  @doc """
  Run one agent to completion in `cwd`.

  Tool-call log lines go to `device`; returns the model's final reply, or an
  error string ("turn limit", "no choices", or a "failed: ..."-prefixed
  transport error).
  """
  @spec run(Path.t(), String.t(), IO.device()) :: {:ok, String.t()} | {:error, String.t()}
  def run(cwd, prompt, device) do
    history = [
      %{"role" => "system", "content" => @system_prompt},
      %{"role" => "user", "content" => prompt}
    ]

    loop(cwd, history, 0, device)
  end

  defp loop(_cwd, _history, @max_turns, _device), do: {:error, "turn limit"}

  defp loop(cwd, history, turn, device) do
    with {:ok, reply} <- request(history) do
      case reply["tool_calls"] do
        [_ | _] = calls ->
          loop(cwd, history ++ [echo(reply) | run_calls(cwd, calls, device)], turn + 1, device)

        _none ->
          {:ok, reply["content"] || ""}
      end
    end
  end

  defp request(history) do
    body =
      Jason.encode!(%{
        "model" => @model,
        "messages" => Compactor.compact(history),
        "tools" => Tools.specs()
      })

    case Client.post(body) do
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

  # Echo back only the wire fields the API defines, dropping provider extras
  # such as "reasoning" (the Go reference sheds them via struct decoding).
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
