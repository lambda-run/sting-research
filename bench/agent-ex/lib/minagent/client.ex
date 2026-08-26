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

  alias Minagent.Text

  @default_url "https://openrouter.ai/api/v1/chat/completions"
  @max_retries 8
  @receive_timeout :timer.minutes(3)
  @connect_timeout :timer.seconds(15)

  @doc "POST `body` (an encoded request) and decode the response, retrying transient failures."
  @spec post(binary()) :: {:ok, map()} | {:error, String.t()}
  def post(body), do: post(body, 0)

  defp post(body, attempt) do
    case request(body) do
      {:retry, reason} ->
        Process.sleep(:timer.seconds(min(1 <<< attempt, 30)))
        if attempt >= @max_retries, do: {:error, reason}, else: post(body, attempt + 1)

      done ->
        done
    end
  end

  defp request(body) do
    url = String.to_charlist(System.get_env("OPENROUTER_URL") || @default_url)
    key = String.to_charlist(System.get_env("OPENROUTER_API_KEY"))
    headers = [{~c"authorization", ~c"Bearer " ++ key}]

    http_options = [
      timeout: @receive_timeout,
      connect_timeout: @connect_timeout,
      ssl: ssl_options()
    ]

    case :httpc.request(:post, {url, headers, ~c"application/json", body}, http_options,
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

  defp decode(raw) do
    case Jason.decode(raw) do
      {:error, error} ->
        {:retry, "decode: " <> Exception.message(error)}

      {:ok, %{"error" => %{"code" => 429} = error}} ->
        {:retry, "api 429: #{error["message"]}"}

      {:ok, %{"error" => error}} when is_map(error) ->
        {:error, "api #{error["code"]}: #{error["message"]}"}

      {:ok, response} ->
        {:ok, response}
    end
  end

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
