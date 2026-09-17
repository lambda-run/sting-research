defmodule MinagentTest do
  use ExUnit.Case

  @budget 120_000
  @marker %{"role" => "user", "content" => "[compacted: earlier turns removed]"}

  # R7.2 budget measure: content bytes + each tool call's name and arguments bytes
  defp csize(msgs) do
    Enum.sum(
      Enum.map(msgs, fn m ->
        byte_size(m["content"] || "") +
          Enum.sum(
            Enum.map(m["tool_calls"] || [], fn tc ->
              byte_size(tc["function"]["name"]) + byte_size(tc["function"]["arguments"])
            end)
          )
      end)
    )
  end

  defp tmp!(ctx) do
    dir = Path.join(System.tmp_dir!(), "minagent_#{ctx.test}_#{System.os_time(:nanosecond)}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  defp edit(dir, args), do: Minagent.Tools.dispatch(dir, "edit", Jason.encode!(args))

  # ---- F6: edit ----

  test "edit replaces a unique string", ctx do
    dir = tmp!(ctx)
    File.write!(Path.join(dir, "f.txt"), "aaa bbb ccc")
    assert edit(dir, %{path: "f.txt", old_string: "bbb", new_string: "XYZ"}) == "edited f.txt"
    assert File.read!(Path.join(dir, "f.txt")) == "aaa XYZ ccc"
  end

  test "edit rejects missing, ambiguous, and absent-file cases", ctx do
    dir = tmp!(ctx)
    File.write!(Path.join(dir, "f.txt"), "x y x")

    assert edit(dir, %{path: "f.txt", old_string: "zzz", new_string: "q"}) ==
             "error: old_string not found"

    assert edit(dir, %{path: "f.txt", old_string: "x", new_string: "q"}) ==
             "error: old_string is not unique (2 matches)"

    assert edit(dir, %{path: "nope.txt", old_string: "x", new_string: "q"}) =~ "error:"
    # untouched on failure
    assert File.read!(Path.join(dir, "f.txt")) == "x y x"
  end

  test "R7.1: file tools reject paths that escape the workdir; bash stays unconfined", ctx do
    dir = tmp!(ctx)
    File.write!(Path.join(dir, "f.txt"), "hello")
    call = fn tool, args -> Minagent.Tools.dispatch(dir, tool, Jason.encode!(args)) end

    for {tool, extra} <- [
          {"read", %{}},
          {"write", %{content: "pwned"}},
          {"edit", %{old_string: "a", new_string: "b"}}
        ],
        bad <- ["../escape.txt", "/tmp/abs-escape.txt", "sub/../../escape.txt"] do
      assert call.(tool, Map.put(extra, :path, bad)) ==
               "error: path escapes working directory: " <> bad
    end

    refute File.exists?(Path.join(Path.dirname(dir), "escape.txt"))
    refute File.exists?("/tmp/abs-escape.txt")

    # legit relative paths still work, including nested ones
    File.mkdir_p!(Path.join(dir, "sub"))
    assert call.("write", %{path: "sub/g.txt", content: "ok"}) == "wrote sub/g.txt"
    assert call.("read", %{path: "sub/g.txt"}) == "ok"

    assert call.("edit", %{path: "f.txt", old_string: "hello", new_string: "hi"}) ==
             "edited f.txt"

    # bash is unconfined by design
    assert call.("bash", %{cmd: "echo -n confined-no"}) == "confined-no"
  end

  # ---- F5: compaction ----

  defp history(sys, u1, groups, tail), do: [sys, u1] ++ List.flatten(groups) ++ tail

  defp fake(n, asst_bytes, tool_bytes) do
    sys = %{"role" => "system", "content" => "sys prompt"}
    u1 = %{"role" => "user", "content" => "the task"}

    groups =
      for i <- 1..n do
        [
          %{
            "role" => "assistant",
            "content" => String.duplicate("a", asst_bytes),
            "tool_calls" => [
              %{
                "id" => "c#{i}",
                "type" => "function",
                "function" => %{"name" => "bash", "arguments" => "{}"}
              }
            ]
          },
          %{
            "role" => "tool",
            "tool_call_id" => "c#{i}",
            "content" => String.duplicate("t", tool_bytes)
          }
        ]
      end

    tail =
      for j <- 1..6,
          do: %{
            "role" => rem(j, 2) |> then(&if(&1 == 0, do: "tool", else: "assistant")),
            "content" => "recent #{j}"
          }

    {sys, u1, groups, tail}
  end

  test "under budget: unchanged" do
    {sys, u1, groups, tail} = fake(3, 100, 100)
    msgs = history(sys, u1, groups, tail)
    assert Minagent.Compactor.compact(msgs) == msgs
  end

  test "step 1 alone: old tool contents truncated, no turns removed" do
    {sys, u1, groups, tail} = fake(30, 50, 5000)
    msgs = history(sys, u1, groups, tail)
    out = Minagent.Compactor.compact(msgs)

    assert csize(out) <= @budget
    assert length(out) == length(msgs)
    assert hd(out) == sys and Enum.at(out, 1) == u1
    assert Enum.take(out, -6) == tail
    refute Enum.any?(out, &(&1 == @marker))

    old_tools = out |> Enum.drop(2) |> Enum.drop(-6) |> Enum.filter(&(&1["role"] == "tool"))

    assert old_tools != [] and
             Enum.all?(old_tools, &String.ends_with?(&1["content"], "...[compacted]"))

    assert Enum.all?(old_tools, &(byte_size(&1["content"]) == 500 + byte_size("...[compacted]")))
  end

  test "step 2: oldest groups removed, one marker, protected messages intact, order preserved" do
    # assistant content is not touched by step 1, so step 2 must kick in
    {sys, u1, groups, tail} = fake(50, 3000, 100)
    msgs = history(sys, u1, groups, tail)
    out = Minagent.Compactor.compact(msgs)

    assert csize(out) <= @budget
    assert hd(out) == sys and Enum.at(out, 1) == u1
    assert Enum.at(out, 2) == @marker
    assert Enum.count(out, &(&1 == @marker)) == 1
    assert Enum.take(out, -6) == tail

    # what survives between marker and tail is an untouched suffix of the original groups
    survivors = out |> Enum.drop(3) |> Enum.drop(-6)
    n_dropped_msgs = length(msgs) - 6 - 2 - length(survivors)
    assert survivors == msgs |> Enum.slice(2 + n_dropped_msgs, length(survivors))
    assert rem(n_dropped_msgs, 2) == 0 and n_dropped_msgs > 0
  end

  test "R7.2: fat tool-call arguments count toward the budget and are truncated per call" do
    {sys, u1, groups, tail} = fake(3, 50, 100)
    fat = String.duplicate("X", 40_000)

    fat_group = [
      %{
        "role" => "assistant",
        "content" => "",
        "tool_calls" => [
          %{
            "id" => "w1",
            "type" => "function",
            "function" => %{"name" => "write", "arguments" => fat}
          },
          %{
            "id" => "w2",
            "type" => "function",
            "function" => %{"name" => "bash", "arguments" => "{\"cmd\":\"ls\"}"}
          }
        ]
      },
      %{"role" => "tool", "tool_call_id" => "w1", "content" => "wrote big.txt"}
    ]

    # 4 fat groups: 160KB lives ONLY in arguments (content stays tiny) -> over budget
    msgs = history(sys, u1, [fat_group, fat_group, fat_group | groups] ++ [fat_group], tail)
    assert csize(msgs) > 120_000
    out = Minagent.Compactor.compact(msgs)

    assert csize(out) <= 120_000
    assert Enum.take(out, -6) == Enum.take(msgs, -6)

    old_calls = out |> Enum.drop(2) |> Enum.drop(-6) |> Enum.flat_map(&(&1["tool_calls"] || []))

    fat_old = Enum.filter(old_calls, &(&1["id"] == "w1"))
    assert fat_old != []

    for call <- fat_old do
      # per-call: truncated to 500B + suffix, name and id untouched
      assert call["function"]["arguments"] == String.duplicate("X", 500) <> "...[compacted]"
      assert call["function"]["name"] == "write"
    end

    # small sibling call in the same message is untouched
    for call <- Enum.filter(old_calls, &(&1["id"] == "w2")) do
      assert call["function"]["arguments"] == "{\"cmd\":\"ls\"}"
    end
  end

  test "compaction is deterministic (pure)" do
    {sys, u1, groups, tail} = fake(50, 3000, 100)
    msgs = history(sys, u1, groups, tail)
    assert Minagent.Compactor.compact(msgs) == Minagent.Compactor.compact(msgs)
    # idempotent on its own output as long as it stays under budget
    out = Minagent.Compactor.compact(msgs)
    assert Minagent.Compactor.compact(out) == out
  end

  # ---- R9: SSE assembly ----

  test "SSE: content stream with CRLF and keepalive comments assembles to the non-stream shape" do
    sse =
      "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\",\"content\":\"Hel\"},\"finish_reason\":null}]}\r\n\r\n" <>
        ": KEEPALIVE\n\n" <>
        "data: {\"choices\":[{\"delta\":{\"content\":\"lo\"},\"finish_reason\":null}]}\n\n" <>
        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" <>
        "data: [DONE]\n\n"

    assert Minagent.SSE.assemble(sse) ==
             {:ok,
              %{
                "choices" => [
                  %{
                    "finish_reason" => "stop",
                    "message" => %{"role" => "assistant", "content" => "Hello"}
                  }
                ]
              }}
  end

  test "SSE: tool call split across chunks is keyed by index, name/arguments concatenated" do
    sse =
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"ba\",\"arguments\":\"\"}}]},\"finish_reason\":null}]}\n\n" <>
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"sh\",\"arguments\":\"{\\\"cmd\\\":\"}}]},\"finish_reason\":null}]}\n\n" <>
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"ls\\\"}\"}}]},\"finish_reason\":null}]}\n\n" <>
        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n" <>
        "data: [DONE]\n\n"

    assert {:ok, %{"choices" => [%{"finish_reason" => "tool_calls", "message" => m}]}} =
             Minagent.SSE.assemble(sse)

    assert m["content"] == nil

    assert m["tool_calls"] == [
             %{
               "id" => "call_1",
               "type" => "function",
               "function" => %{"name" => "bash", "arguments" => "{\"cmd\":\"ls\"}"}
             }
           ]
  end

  test "SSE: truncated streams are decode-class errors" do
    # mid-JSON cut
    assert {:error, "decode: " <> _} =
             Minagent.SSE.assemble("data: {\"choices\":[{\"delta\":{\"content\":\"He")

    # [DONE] arrives but no chunk carried a finish_reason
    assert Minagent.SSE.assemble(
             "data: {\"choices\":[{\"delta\":{\"content\":\"x\"},\"finish_reason\":null}]}\n\ndata: [DONE]\n\n"
           ) == {:error, "decode: stream ended without finish_reason"}

    # stream cut before any finish
    assert Minagent.SSE.assemble("") == {:error, "decode: stream ended without finish_reason"}
  end

  test "SSE: mid-stream error event is returned as an error body" do
    assert Minagent.SSE.assemble("data: {\"error\":{\"code\":429,\"message\":\"slow down\"}}\n\n") ==
             {:ok, %{"error" => %{"code" => 429, "message" => "slow down"}}}
  end

  # ---- wire pins: the spec files are the contract, not the source ----

  test "tools schemas canonically equal bench/spec/tools.json" do
    spec = Path.expand("../../spec/tools.json", __DIR__) |> File.read!() |> Jason.decode!()
    assert Minagent.Tools.specs() == spec
  end

  test "system prompt is byte-identical to bench/spec/system-prompt.txt" do
    assert Minagent.Session.system_prompt() ==
             File.read!(Path.expand("../../spec/system-prompt.txt", __DIR__))
  end

  # ---- dispatch robustness: malformed calls are tool errors, never crashes ----

  test "malformed tool arguments are reported to the model", ctx do
    dir = tmp!(ctx)
    call = fn tool, json -> Minagent.Tools.dispatch(dir, tool, json) end

    assert call.("read", "{not json") =~ "bad arguments:"
    assert call.("read", "[1,2]") == "bad arguments: expected a JSON object"
    assert call.("read", ~s({"path": 5})) =~ "bad arguments: read requires"
    assert call.("write", ~s({"path": "f.txt"})) =~ "bad arguments: write requires"
    assert call.("bash", ~s({"cmd": ["ls"]})) =~ "bad arguments: bash requires"
    assert call.("nope", "{}") == "unknown tool nope"

    # an empty old_string can never match exactly once
    File.write!(Path.join(dir, "f.txt"), "abc")

    assert edit(dir, %{path: "f.txt", old_string: "", new_string: "x"}) ==
             "error: old_string not found"
  end

  # ---- Text: byte-safe truncation and scrubbing ----

  test "truncate caps at max bytes plus the marker; scrub replaces invalid UTF-8" do
    assert Minagent.Text.truncate("short", 30_000) == "short"

    long = Minagent.Text.truncate(String.duplicate("y", 200_000), 30_000)
    assert byte_size(long) == 30_014 and String.ends_with?(long, "...[truncated]")

    assert Minagent.Text.scrub(<<"ok", 0xFF, "!">>) == "ok\uFFFD!"
    assert Minagent.Text.scrub("héllo") == "héllo"
    # a cut through a multibyte character leaves a replacement char, never an invalid string
    assert String.valid?(Minagent.Text.truncate(String.duplicate("é", 10), 3))
  end

  # ---- Client: backoff schedule (R7.3 full jitter, capped at 30s) ----

  test "backoff is full-jitter within [base/2, base] and capped at 30s" do
    for attempt <- 0..12, _ <- 1..20 do
      base = min(Integer.pow(2, attempt), 30) * 1000
      ms = Minagent.Client.backoff_ms(attempt)
      assert ms >= div(base, 2) and ms <= base
    end
  end

  test "SSE: several tool calls interleaved by index come out in index order" do
    sse =
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"b\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\"}}]},\"finish_reason\":null}]}\n\n" <>
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"a\",\"function\":{\"name\":\"bash\",\"arguments\":\"{}\"}}]},\"finish_reason\":null}]}\n\n" <>
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"function\":{\"arguments\":\"\\\"f\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\n" <>
        "data: [DONE]\n\n"

    assert {:ok, %{"choices" => [%{"message" => %{"tool_calls" => calls}}]}} =
             Minagent.SSE.assemble(sse)

    assert Enum.map(calls, & &1["id"]) == ["a", "b"]
    assert Enum.at(calls, 1)["function"] == %{"name" => "read", "arguments" => "{\"path\":\"f\"}"}
  end
end
