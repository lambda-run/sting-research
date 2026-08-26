defmodule Minagent.Compactor do
  @moduledoc """
  F5: deterministic context compaction (UPGRADE.md §3, §7, §10 R7.2).

  A pure function of the message list, applied before every request once the
  budget measure exceeds 120_000 bytes. The measure counts each message's
  content bytes plus, for every tool call it carries, the bytes of the call's
  function name and arguments (R7.2: a fat write/edit payload lives in
  `tool_calls[].arguments` with empty content, and must not evade compaction).
  Arguments count at their current — possibly truncated — length; names are
  always counted and never truncated.

    1. truncate the content of every tool message older than the last six
       messages to its first 500 bytes, and likewise every tool-call
       arguments string longer than 500 bytes on assistant messages older
       than the last six (per call) — unconditionally, no early exit (§7)
    2. if still over budget, drop the oldest (assistant, tool*) turn groups
       after the first user message, replacing all dropped groups with a
       single `[compacted: earlier turns removed]` user message

  The system message, the first user message, and the last six messages are
  never removed. A turn group whose tool results spill into that protected
  tail is kept whole: dropping only its assistant half would orphan the tool
  messages and produce an invalid conversation.
  """

  alias Minagent.Text

  @budget 120_000
  @protected_tail 6
  @marker %{"role" => "user", "content" => "[compacted: earlier turns removed]"}

  @doc "Compact `messages` to fit the budget; identity when already within it."
  @spec compact([map()]) :: [map()]
  def compact(messages) do
    if content_bytes(messages) <= @budget do
      messages
    else
      messages |> truncate_old_tool_output() |> drop_oldest_turns()
    end
  end

  # step 1: outside the protected tail, tool-message content and tool-call
  # arguments each keep 500 bytes
  defp truncate_old_tool_output(messages) do
    cutoff = length(messages) - @protected_tail

    Enum.with_index(messages, fn
      %{"role" => "tool", "content" => content} = message, i
      when i < cutoff and byte_size(content) > 500 ->
        %{message | "content" => keep_500(content)}

      %{"tool_calls" => [_ | _]} = message, i when i < cutoff ->
        Map.update!(message, "tool_calls", fn calls -> Enum.map(calls, &truncate_call/1) end)

      message, _i ->
        message
    end)
  end

  defp truncate_call(%{"function" => %{"arguments" => args}} = call) when byte_size(args) > 500,
    do: put_in(call["function"]["arguments"], keep_500(args))

  defp truncate_call(call), do: call

  defp keep_500(s), do: Text.scrub(binary_part(s, 0, 500)) <> "...[compacted]"

  # step 2: drop oldest (assistant, tool*) groups; one marker replaces all dropped
  defp drop_oldest_turns(messages) do
    with true <- content_bytes(messages) > @budget,
         [system, first_user | rest] when length(rest) > @protected_tail <- messages do
      {middle, tail} = Enum.split(rest, length(rest) - @protected_tail)
      groups = turn_groups(middle)
      # a group whose tool results spill into the protected tail is undroppable
      undroppable = if match?([%{"role" => "tool"} | _], tail), do: 1, else: 0
      floor_bytes = content_bytes([system, first_user, @marker | tail])
      kept = drop_while_over_budget(groups, floor_bytes, undroppable)

      if kept == groups do
        messages
      else
        [system, first_user, @marker | Enum.concat(kept) ++ tail]
      end
    else
      _ -> messages
    end
  end

  defp drop_while_over_budget(groups, floor_bytes, undroppable) do
    over? = floor_bytes + Enum.sum(Enum.map(groups, &content_bytes/1)) > @budget

    if over? and length(groups) > undroppable do
      drop_while_over_budget(tl(groups), floor_bytes, undroppable)
    else
      groups
    end
  end

  # [assistant, tool, tool, assistant, ...] -> [[assistant, tool, tool], [assistant], ...]
  defp turn_groups([]), do: []

  defp turn_groups([message | rest]) do
    {tool_results, rest} = Enum.split_while(rest, &(&1["role"] == "tool"))
    [[message | tool_results] | turn_groups(rest)]
  end

  # R7.2 budget measure: content bytes plus each tool call's name + arguments
  defp content_bytes(messages), do: Enum.sum(Enum.map(messages, &message_bytes/1))

  defp message_bytes(message) do
    byte_size(message["content"] || "") +
      Enum.sum(
        Enum.map(message["tool_calls"] || [], fn %{"function" => function} ->
          byte_size(function["name"] || "") + byte_size(function["arguments"] || "")
        end)
      )
  end
end
