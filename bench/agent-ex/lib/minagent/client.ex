defmodule Minagent.Client do
  @moduledoc """
  Chat-completions transport over OTP's built-in `:httpc`.

  Retries network errors, 429/5xx statuses, JSON decode failures, and in-body
  429 API errors — up to 8 retries with full-jitter exponential backoff
  (R7.3): with `base = min(2^attempt, 30)` seconds the sleep is
  `base/2 + rand(0..base/2)`, drawn from the calling process's own `:rand`
  state so fleet agents that hit a 429 together do not retry in lockstep.
  No sleep follows the final attempt (R7.4).

  The endpoint defaults to OpenRouter and can be overridden via
  `OPENROUTER_URL` (§6, plain http honored by URL scheme); TLS verifies peers
  against the OS CA store.
  """

  import Bitwise

  alias Minagent.{SSE, Text}

  @default_url "https://openrouter.ai/api/v1/chat/completions"
  @max_retries 8
  @max_backoff_s 30
  @receive_timeout :timer.minutes(3)
  @connect_timeout :timer.seconds(15)
  # R7.5: a stream that delivers no chunk for this long is abandoned, on top
  # of the overall @receive_timeout wall clock
  @stream_idle_timeout :timer.seconds(30)

  @doc """
  POST `body` (an encoded request) and decode the response, retrying transient
  failures. With `stream?`, the response is received as `text/event-stream`
  via `:httpc`'s async delivery and assembled by `Minagent.SSE`; a truncated
  stream is a decode-class failure and retries like any other.
  """
  @spec post(binary(), boolean()) :: {:ok, map()} | {:error, String.t()}
  def post(body, stream? \\ false), do: attempt(body, stream?, 0)

  defp attempt(body, stream?, n) do
    result = if stream?, do: request_stream(body), else: request(body)

    case result do
      {:retry, reason} when n >= @max_retries ->
        {:error, reason}

      {:retry, _reason} ->
        Process.sleep(backoff_ms(n))
        attempt(body, stream?, n + 1)

      done ->
        done
    end
  end

  @doc false
  # full jitter over base = min(2^attempt, 30) seconds; public for tests only
  @spec backoff_ms(non_neg_integer()) :: pos_integer()
  def backoff_ms(attempt) do
    half = :timer.seconds(min(1 <<< attempt, @max_backoff_s)) |> div(2)
    half + :rand.uniform(half + 1) - 1
  end

  defp url, do: String.to_charlist(System.get_env("OPENROUTER_URL") || @default_url)

  defp request_tuple(body) do
    key = String.to_charlist(System.get_env("OPENROUTER_API_KEY"))
    {url(), [{~c"authorization", ~c"Bearer " ++ key}], ~c"application/json", body}
  end

  defp http_options do
    [timeout: @receive_timeout, connect_timeout: @connect_timeout, ssl: ssl_options()]
  end

  defp request(body) do
    case :httpc.request(:post, request_tuple(body), http_options(), body_format: :binary) do
      {:error, reason} -> {:retry, "http error: #{inspect(reason)}"}
      {:ok, {{_http, status, _phrase}, _headers, raw}} -> classify_status(status, raw)
    end
  end

  # R9.STREAM: ask :httpc for async delivery and gather the chunks. Only 2xx
  # responses stream — errors arrive whole and go through the same status
  # classification as the sync path. A 2xx that is not an event stream (a
  # provider returning a JSON error body with HTTP 200) is decoded as one.
  defp request_stream(body) do
    options = [sync: false, stream: :self, body_format: :binary]

    with {:ok, ref} <- :httpc.request(:post, request_tuple(body), http_options(), options),
         {:ok, headers, raw} <- gather(ref) do
      if event_stream?(headers), do: assemble(raw), else: decode(raw)
    else
      {:error, reason} -> {:retry, "http error: #{inspect(reason)}"}
      {:status, status, raw} -> classify_status(status, raw)
    end
  end

  defp gather(ref) do
    deadline = System.monotonic_time(:millisecond) + @receive_timeout
    gather(ref, nil, [], deadline)
  end

  # R7.5: each chunk must arrive within the idle timeout, and the whole
  # stream within the wall deadline; either lapse cancels the request.
  defp gather(ref, headers, acc, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    receive do
      {:http, {^ref, :stream_start, headers}} -> gather(ref, headers, acc, deadline)
      {:http, {^ref, :stream, chunk}} -> gather(ref, headers, [acc | chunk], deadline)
      {:http, {^ref, :stream_end, _trailers}} -> {:ok, headers, IO.iodata_to_binary(acc)}
      {:http, {^ref, {{_http, status, _phrase}, _headers, raw}}} -> {:status, status, raw}
      {:http, {^ref, {:error, reason}}} -> {:error, reason}
    after
      max(min(remaining, @stream_idle_timeout), 0) ->
        :httpc.cancel_request(ref)
        flush(ref)
        {:error, if(remaining > 0, do: :stream_idle, else: :timeout)}
    end
  end

  # drop any delivery that raced the cancellation so it cannot linger in the
  # agent's mailbox for the rest of the run
  defp flush(ref) do
    receive do
      {:http, {^ref, _}} -> flush(ref)
    after
      0 -> :ok
    end
  end

  defp event_stream?(headers) do
    Enum.any?(headers, fn {name, value} ->
      :string.lowercase(name) == ~c"content-type" and
        List.starts_with?(:string.lowercase(value), ~c"text/event-stream")
    end)
  end

  defp assemble(raw) do
    case SSE.assemble(raw) do
      {:ok, response} -> classify(response)
      {:error, reason} -> {:retry, reason}
    end
  end

  defp classify_status(status, raw) when status == 429 or status >= 500,
    do: {:retry, "http #{status}: #{Text.truncate(Text.scrub(raw), 120)}"}

  defp classify_status(_status, raw), do: decode(raw)

  defp decode(raw) do
    case Jason.decode(raw) do
      {:error, error} -> {:retry, "decode: " <> Exception.message(error)}
      {:ok, response} -> classify(response)
    end
  end

  defp classify(%{"error" => %{"code" => 429} = error}),
    do: {:retry, "api 429: #{error["message"]}"}

  defp classify(%{"error" => error}) when is_map(error),
    do: {:error, "api #{error["code"]}: #{error["message"]}"}

  defp classify(response), do: {:ok, response}

  defp ssl_options do
    [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      depth: 3,
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]
  rescue
    # no OS CA store available on this OTP: say so rather than silently
    # downgrading, then fall back so the run can still complete
    _ ->
      IO.puts(:stderr, "warning: no OS CA store found; TLS peer verification disabled")
      [verify: :verify_none]
  end
end
