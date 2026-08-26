defmodule Minagent.Text do
  @moduledoc "Byte-safe text helpers shared across the agent."

  @doc ~S(Cap `s` at `max` bytes, appending "...[truncated]" when cut.)
  @spec truncate(binary(), pos_integer()) :: String.t()
  def truncate(s, max) when byte_size(s) > max,
    do: scrub(binary_part(s, 0, max)) <> "...[truncated]"

  def truncate(s, _max), do: s

  @doc """
  Replace invalid UTF-8 bytes with U+FFFD.

  Jason refuses to encode invalid UTF-8, and the conformance profile expects
  invalid bytes to become U+FFFD, so scrubbing keeps tool output both
  encodable and byte-identical across implementations of the contract.
  """
  @spec scrub(binary()) :: String.t()
  def scrub(bin) do
    case :unicode.characters_to_binary(bin) do
      valid when is_binary(valid) -> valid
      _invalid -> do_scrub(bin, <<>>)
    end
  end

  defp do_scrub(<<>>, acc), do: acc
  defp do_scrub(<<c::utf8, rest::binary>>, acc), do: do_scrub(rest, <<acc::binary, c::utf8>>)
  defp do_scrub(<<_bad, rest::binary>>, acc), do: do_scrub(rest, <<acc::binary, 0xFFFD::utf8>>)
end
