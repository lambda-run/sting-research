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
  model as text, never raised. Arguments must be a JSON object whose declared
  parameters are all strings (every tool parameter is required by the schema);
  anything else is a "bad arguments" result rather than a crash.
  """
  @spec dispatch(Path.t(), String.t(), String.t()) :: String.t()
  def dispatch(cwd, name, args_json) do
    case Jason.decode(args_json) do
      {:ok, args} when is_map(args) -> run(name, cwd, args)
      {:ok, _not_object} -> "bad arguments: expected a JSON object"
      {:error, error} -> "bad arguments: " <> Exception.message(error)
    end
  rescue
    error -> "error: " <> Exception.message(error)
  end

  defp run("bash", cwd, %{"cmd" => cmd}) when is_binary(cmd) do
    {output, exit_status} =
      System.cmd(System.get_env("AGENT_SHELL", "bash"), ["-c", cmd], cd: cwd, stderr_to_stdout: true)

    case exit_status do
      0 -> output
      _ -> "exit error: exit status #{exit_status}\n" <> output
    end
  end

  defp run("read", cwd, %{"path" => path}) when is_binary(path) do
    confined(cwd, path, fn full ->
      case File.read(full) do
        {:ok, contents} -> contents
        {:error, reason} -> file_error(reason)
      end
    end)
  end

  defp run("write", cwd, %{"path" => path, "content" => content})
       when is_binary(path) and is_binary(content) do
    confined(cwd, path, fn full ->
      case File.write(full, content) do
        :ok -> "wrote " <> path
        {:error, reason} -> file_error(reason)
      end
    end)
  end

  defp run("edit", cwd, %{"path" => path, "old_string" => old, "new_string" => new})
       when is_binary(path) and is_binary(old) and is_binary(new) do
    confined(cwd, path, fn full ->
      with {:ok, contents} <- File.read(full),
           {:unique, [_]} <- {:unique, matches(contents, old)},
           :ok <- File.write(full, :binary.replace(contents, old, new)) do
        "edited " <> path
      else
        {:error, reason} -> file_error(reason)
        {:unique, []} -> "error: old_string not found"
        {:unique, many} -> "error: old_string is not unique (#{length(many)} matches)"
      end
    end)
  end

  defp run(name, _cwd, _args) when name in ~w(bash read write edit),
    do: "bad arguments: " <> name <> " requires all of its parameters as strings"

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
