defmodule Minagent.Tools do
  @moduledoc """
  The four tools and their dispatch.

  `specs/0` must canonically equal `bench/spec/tools.json` — the schemas are
  diffed byte-for-byte across languages by the conformance harness, so no
  wording here may change without a spec change.
  """

  @doc "Tool schemas for the request's `tools` array."
  @spec specs() :: [map()]
  def specs do
    [
      spec("bash", "Run a shell command in the working directory.", [{"cmd", "the command"}]),
      spec("read", "Read a file.", [{"path", "relative path"}]),
      spec("write", "Write a file, replacing it entirely.", [
        {"path", "relative path"},
        {"content", "full contents"}
      ]),
      spec(
        "edit",
        "Replace an exact string in a file. The old string must appear exactly once.",
        [
          {"path", "relative path"},
          {"old_string", "exact text to replace"},
          {"new_string", "replacement text"}
        ]
      )
    ]
  end

  defp spec(name, description, params) do
    %{
      "type" => "function",
      "function" => %{
        "name" => name,
        "description" => description,
        "parameters" => %{
          "type" => "object",
          "required" => Enum.map(params, fn {param, _} -> param end),
          "properties" =>
            Map.new(params, fn {param, doc} ->
              {param, %{"type" => "string", "description" => doc}}
            end)
        }
      }
    }
  end

  @doc """
  Decode `args_json` and run tool `name` in `cwd`.

  Always returns a printable result string — tool failures are reported to the
  model as text, never raised.
  """
  @spec dispatch(Path.t(), String.t(), String.t()) :: String.t()
  def dispatch(cwd, name, args_json) do
    case Jason.decode(args_json) do
      {:ok, args} -> run(name, cwd, args)
      {:error, error} -> "bad arguments: " <> Exception.message(error)
    end
  end

  defp run("bash", cwd, args) do
    {output, exit_status} =
      System.cmd("bash", ["-c", args["cmd"] || ""], cd: cwd, stderr_to_stdout: true)

    case exit_status do
      0 -> output
      _ -> "exit error: exit status #{exit_status}\n" <> output
    end
  rescue
    error -> "error: " <> Exception.message(error)
  end

  defp run("read", cwd, args) do
    confined(cwd, args["path"] || "", fn path ->
      case File.read(path) do
        {:ok, contents} -> contents
        {:error, reason} -> file_error(reason)
      end
    end)
  end

  defp run("write", cwd, args) do
    confined(cwd, args["path"] || "", fn path ->
      case File.write(path, args["content"] || "") do
        :ok -> "wrote " <> args["path"]
        {:error, reason} -> file_error(reason)
      end
    end)
  end

  defp run("edit", cwd, args) do
    old = args["old_string"] || ""
    new = args["new_string"] || ""

    confined(cwd, args["path"] || "", fn path ->
      with {:ok, contents} <- File.read(path),
           {:unique, [_]} <- {:unique, matches(contents, old)},
           :ok <- File.write(path, :binary.replace(contents, old, new)) do
        "edited " <> args["path"]
      else
        {:error, reason} -> file_error(reason)
        {:unique, []} -> "error: old_string not found"
        {:unique, many} -> "error: old_string is not unique (#{length(many)} matches)"
      end
    end)
  end

  defp run(name, _cwd, _args), do: "unknown tool " <> name

  # R7.1: file tools honor their advertised "relative path" contract — reject
  # absolute paths and any ".." component before joining onto cwd, so a model
  # (or a sibling fleet agent's model) cannot reach outside its workdir.
  # bash stays unconfined by design.
  defp confined(cwd, raw, fun) do
    if Path.type(raw) == :relative and ".." not in Path.split(raw) do
      fun.(Path.join(cwd, raw))
    else
      "error: path escapes working directory: " <> raw
    end
  end

  # :binary.matches/2 rejects an empty pattern; treat it as "not found".
  defp matches(_contents, ""), do: []
  defp matches(contents, old), do: :binary.matches(contents, old)

  defp file_error(reason), do: "error: " <> to_string(:file.format_error(reason))
end
