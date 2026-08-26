defmodule Minagent.Compactor do
  @moduledoc """
  F5: deterministic context compaction (UPGRADE.md §3, §7).

  A pure function of the message list, applied before every request once the
  total content bytes exceed the 120_000-byte budget:

    1. truncate the content of every tool message older than the last six
       messages to its first 500 bytes — unconditionally, no early exit (§7)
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

  # step 1: every tool message outside the protected tail keeps 500 bytes
  defp truncate_old_tool_output(messages) do
    cutoff = length(messages) - @protected_tail

    Enum.with_index(messages, fn
      %{"role" => "tool", "content" => content} = message, i
      when i < cutoff and byte_size(content) > 500 ->
        %{message | "content" => Text.scrub(binary_part(content, 0, 500)) <> "...[compacted]"}

      message, _i ->
        message
    end)
  end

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

  defp content_bytes(messages), do: Enum.sum(Enum.map(messages, &byte_size(&1["content"] || "")))
end
