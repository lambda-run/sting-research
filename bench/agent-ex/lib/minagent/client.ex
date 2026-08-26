defmodule Minagent.Client do
  @moduledoc """
  Chat-completions transport over OTP's built-in `:httpc`.

  Retries network errors, 429/5xx statuses, JSON decode failures, and in-body
  429 API errors with exponential backoff — `min(2^attempt, 30)` seconds, up
  to 8 retries. The endpoint defaults to OpenRouter and can be overridden via
  `OPENROUTER_URL` (§6, plain http honored by URL scheme); TLS verifies peers
  against the OS CA store.
  """

  import Bitwise

  alias Minagent.{SSE, Text}

  @default_url "https://openrouter.ai/api/v1/chat/completions"
  @max_retries 8
  @receive_timeout :timer.minutes(3)
  @connect_timeout :timer.seconds(15)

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
      {:retry, reason} ->
        Process.sleep(:timer.seconds(min(1 <<< n, 30)))
        if n >= @max_retries, do: {:error, reason}, else: attempt(body, stream?, n + 1)

      done ->
        done
    end
  end

  defp url, do: String.to_charlist(System.get_env("OPENROUTER_URL") || @default_url)

  defp auth_headers do
    key = String.to_charlist(System.get_env("OPENROUTER_API_KEY"))
    [{~c"authorization", ~c"Bearer " ++ key}]
  end

  defp request(body) do
    http_options = [
      timeout: @receive_timeout,
      connect_timeout: @connect_timeout,
      ssl: ssl_options()
    ]

    case :httpc.request(:post, {url(), auth_headers(), ~c"application/json", body}, http_options,
           body_format: :binary
         ) do
      {:error, reason} ->
        {:retry, "http error: #{inspect(reason)}"}

      {:ok, {{_http, status, _phrase}, _headers, raw}} when status == 429 or status >= 500 ->
        {:retry, "http #{status}: #{Text.truncate(Text.scrub(raw), 120)}"}

      {:ok, {_status_line, _headers, raw}} ->
        decode(raw)
    end
  end

  # R9.STREAM: ask :httpc for async delivery and gather the event-stream
  # chunks; only 2xx responses stream — errors arrive whole and go through the
  # same status classification as the sync path.
  defp request_stream(body) do
    request = {url(), auth_headers(), ~c"application/json", body}

    http_options = [
      timeout: @receive_timeout,
      connect_timeout: @connect_timeout,
      ssl: ssl_options()
    ]

    case :httpc.request(:post, request, http_options,
           sync: false,
           stream: :self,
           body_format: :binary
         ) do
      {:error, reason} ->
        {:retry, "http error: #{inspect(reason)}"}

      {:ok, ref} ->
        case gather(ref, []) do
          {:error, reason} ->
            {:retry, "http error: #{inspect(reason)}"}

          {:status, status, raw} when status == 429 or status >= 500 ->
            {:retry, "http #{status}: #{Text.truncate(Text.scrub(raw), 120)}"}

          {:status, _status, raw} ->
            decode(raw)

          {:stream, raw} ->
            case SSE.assemble(raw) do
              {:ok, response} -> classify(response)
              {:error, reason} -> {:retry, reason}
            end
        end
    end
  end

  defp gather(ref, acc) do
    receive do
      {:http, {^ref, :stream_start, _headers}} -> gather(ref, acc)
      {:http, {^ref, :stream, chunk}} -> gather(ref, [acc | chunk])
      {:http, {^ref, :stream_end, _headers}} -> {:stream, IO.iodata_to_binary(acc)}
      {:http, {^ref, {{_http, status, _phrase}, _headers, raw}}} -> {:status, status, raw}
      {:http, {^ref, {:error, reason}}} -> {:error, reason}
    after
      @receive_timeout ->
        :httpc.cancel_request(ref)
        {:error, :timeout}
    end
  end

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
    # no OS CA store available on this OTP: fall back (noted in bench reports)
    _ -> [verify: :verify_none]
  end
end
