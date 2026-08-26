defmodule Minagent.SSE do
  @moduledoc """
  R9.STREAM (§12): assemble a `text/event-stream` body into the exact map
  shape of a non-streaming response, so everything downstream — history,
  compaction, dispatch, subsequent request bytes — is unchanged. Mirrors
  agent-rs `assemble_sse`.

  SSE comments and blank lines are skipped and CRLF is handled; `data:`
  payload deltas are merged — content appended, tool calls keyed by `index`
  with `name` and `arguments` concatenated across chunks — and `data: [DONE]`
  ends the stream. A stream that ends without a `finish_reason` (including a
  mid-JSON cut, or `[DONE]` with no finish) is a decode-class error, so the
  caller retries it with the same backoff. A mid-stream `error` event is
  returned as the response body, classified like a non-streaming one.
  """

  @empty_call %{
    "id" => "",
    "type" => "function",
    "function" => %{"name" => "", "arguments" => ""}
  }

  @doc "Assemble a complete SSE body into a response map, or a decode-class error."
  @spec assemble(binary()) :: {:ok, map()} | {:error, String.t()}
  def assemble(body) do
    body
    |> String.split(["\r\n", "\n"])
    |> reduce({nil, %{}, nil})
  end

  defp reduce([], acc), do: done(acc)

  defp reduce([line | rest], acc) do
    case data_payload(line) do
      nil ->
        reduce(rest, acc)

      "[DONE]" ->
        done(acc)

      payload ->
        case Jason.decode(payload) do
          {:error, error} -> {:error, "decode: " <> Exception.message(error)}
          # a streamed error event gets the same classification as a
          # non-streaming error body
          {:ok, %{"error" => _} = chunk} -> {:ok, chunk}
          {:ok, chunk} -> reduce(rest, merge(chunk, acc))
        end
    end
  end

  defp data_payload("data:" <> payload), do: String.trim(payload)
  defp data_payload(_line), do: nil

  defp merge(chunk, {content, calls, finish}) do
    choice = List.first(chunk["choices"] || []) || %{}
    delta = choice["delta"] || %{}

    {
      merge_content(content, delta["content"]),
      Enum.reduce(delta["tool_calls"] || [], calls, &merge_call/2),
      choice["finish_reason"] || finish
    }
  end

  defp merge_content(acc, piece) when is_binary(piece), do: (acc || "") <> piece
  defp merge_content(acc, _none), do: acc

  defp merge_call(tc, calls) do
    entry = Map.get(calls, tc["index"] || 0, @empty_call)
    f = tc["function"] || %{}

    function = %{
      "name" => entry["function"]["name"] <> (f["name"] || ""),
      "arguments" => entry["function"]["arguments"] <> (f["arguments"] || "")
    }

    entry =
      entry
      |> Map.put("function", function)
      |> replace_if_binary("id", tc["id"])
      |> replace_if_binary("type", tc["type"])

    Map.put(calls, tc["index"] || 0, entry)
  end

  # id and type are replaced when a chunk carries them, never concatenated
  defp replace_if_binary(map, key, value) when is_binary(value), do: Map.put(map, key, value)
  defp replace_if_binary(map, _key, _value), do: map

  defp done({_content, _calls, nil}), do: {:error, "decode: stream ended without finish_reason"}

  defp done({content, calls, finish}) do
    message = %{"role" => "assistant", "content" => content}

    message =
      if calls == %{} do
        message
      else
        Map.put(message, "tool_calls", calls |> Enum.sort() |> Enum.map(&elem(&1, 1)))
      end

    {:ok, %{"choices" => [%{"finish_reason" => finish, "message" => message}]}}
  end
end
