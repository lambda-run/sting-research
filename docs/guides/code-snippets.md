# The edit tool, eight ways

Historical source excerpts, not a current ranking. Upstream Pi was not included;
the [current report](../report.html#rankings) compares all eleven agents.

One function (F6: replace exactly one occurrence) across all languages — a fair dev-UX comparison since correctness is identical.

### Go
```go
func editFile(cwd, path, old, new string) string {
	p, err := safeJoin(cwd, path)
	if err != nil {
		return err.Error()
	}
	b, err := os.ReadFile(p)
	if err != nil {
		return "error: " + err.Error()
	}
	s := string(b)
	switch n := strings.Count(s, old); {
	case n == 0:
		return "error: old_string not found"
	case n > 1:
		return fmt.Sprintf("error: old_string is not unique (%d matches)", n)
	}
	if err := os.WriteFile(p, []byte(strings.Replace(s, old, new, 1)), 0o644); err != nil {
		return "error: " + err.Error()
	}
	return "edited " + path
}
```

### Rust
```rust
fn edit(file: &Path, path: &str, old: &str, new: &str) -> String {
    let text = match fs::read_to_string(file) {
        Ok(t) => t,
        Err(e) => return format!("error: {e}"),
    };
    match text.matches(old).count() {
        0 => "error: old_string not found".into(),
        1 => match fs::write(file, text.replacen(old, new, 1)) {
            Ok(()) => format!("edited {path}"),
            Err(e) => format!("error: {e}"),
        },
        n => format!("error: old_string is not unique ({n} matches)"),
    }
}
    fn edit_tool_semantics() {
        let d = std::env::temp_dir().join(format!("minagent-edit-{}", std::process::id()));
        fs::create_dir_all(&d).unwrap();
        fs::write(d.join("f.txt"), "aaa bbb aaa").unwrap();
        let args = |o: &str, n: &str| {
            format!(r#"{{"path":"f.txt","old_string":"{o}","new_string":"{n}"}}"#)
        };
        assert_eq!(
            dispatch(&d, "edit", &args("zzz", "y")),
            "error: old_string not found"
        );
```

### OCaml
```ocaml
3:type t = Bash | Read | Write | Edit
9:  | "edit" -> Some Edit
56:      spec ~name:"edit"
let edit ~cwd ~path ~old_string ~new_string =
  match Util.read_file (cwd // path) with
  | exception Sys_error e -> "error: " ^ e
  | text -> (
      (* non-overlapping match positions, oldest first *)
      let len = String.length old_string in
      let hits = ref [] and i = ref 0 in
      while len > 0 && !i + len <= String.length text do
        if String.sub text !i len = old_string then (
          hits := !i :: !hits;
          i := !i + len)
        else incr i
      done;
      match !hits with
      | [] -> "error: old_string not found"
      | [ pos ] ->
          Util.write_file (cwd // path)
            (String.sub text 0 pos ^ new_string
            ^ String.sub text (pos + len) (String.length text - pos - len));
          "edited " ^ path
      | many ->
          Printf.sprintf "error: old_string is not unique (%d matches)"
```

### Nim
```nim
proc editTool*(cwd, path, oldStr, newStr: string): string =
  ## F6: replaces the single exact occurrence of oldStr with newStr, requiring
  ## exactly one match so an ambiguous patch is never applied silently.
  if pathEscapes(path):
    return "error: path escapes working directory: " & path
  var content: string
  try:
    content = readFile(cwd / path)
  except CatchableError as e:
    return "error: " & e.msg
  let n = content.count(oldStr)
  if n == 0:
    return "error: old_string not found"
  if n > 1:
    return "error: old_string is not unique (" & $n & " matches)"
  try:
    writeFile(cwd / path, content.replace(oldStr, newStr))
  except CatchableError as e:
    return "error: " & e.msg
  "edited " & path

  of "edit": editTool(cwd, args{"path"}.getStr(""),
                      args{"old_string"}.getStr(""), args{"new_string"}.getStr(""))
  else: "unknown tool " & name

```

### Pony
```pony
primitive Edit
  """
  Exact single-occurrence replacement (UPGRADE.md F6). Pure, so it is
  testable offline; the file plumbing lives in `Agent._run_edit`.
  """

  fun apply(
    content: String,
    old_string: String,
    new_string: String)
    : (String | USize)
  =>
    """
    Return the edited content when `old_string` occurs exactly once in
    `content`, or the occurrence count (0, or N > 1) when the edit is
    rejected. Occurrences are counted by a non-overlapping
    left-to-right scan; an empty `old_string` counts as 0.
    """
    var count: USize = 0
    var first: USize = 0
    if old_string.size() > 0 then
      var offset: ISize = 0
      while true do
        try
          let found = content.find(old_string where offset = offset)?
          if count == 0 then first = found.usize() end
          count = count + 1
          offset = found + old_string.size().isize()
        else
          break
        end
      end
    end
    if count == 1 then
      content.trim(0, first) + new_string +
        content.trim(first + old_string.size())
    else
      count
    end
```

### Elixir
```elixir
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
```

### C
```c
static char *tool_edit(const char *cwd, const char *rel, const char *old, const char *new_) {
	size_t flen, oldlen = strlen(old);
	char *contents = file_read(cwd, rel, &flen);
	if (!contents) return str_fmt("error: %s: %s", rel, strerror(errno));
	int count = 0;
	char *hit = NULL;
	if (oldlen)
		for (char *q = contents; (q = strstr(q, old)); q += oldlen)
			if (!count++) hit = q;
	if (count != 1) {
		free(contents);
		return count ? str_fmt("error: old_string is not unique (%d matches)", count)
			     : strdup("error: old_string not found");
	}
	Buf b = {0};
	buf_append(&b, contents, (size_t)(hit - contents));
	buf_append(&b, new_, strlen(new_));
	buf_append(&b, hit + oldlen, flen - (size_t)(hit - contents) - oldlen);
	free(contents);
	int rc = file_write(cwd, rel, b.p, b.len);
	free(b.p);
	return rc ? str_fmt("error: write %s failed", rel) : str_fmt("edited %s", rel);
}
		out = tool_edit(cwd, path, old ? old : "", new_ ? new_ : "");
	} else {
		out = str_fmt("unknown tool %s", name);
	}
	json_decref(args);
	return out;
}
```

### Erlang
```erlang
edit_file(Cwd, Path, Old, New) ->
    with_safe_path(Path, fun(P) ->
        Full = filename:join(Cwd, P),
        case file:read_file(Full) of
            {error, R} -> <<"error: ", (posix(R))/binary>>;
            {ok, B} ->
                case count_matches(B, Old) of
                    0 -> <<"error: old_string not found">>;
                    1 -> ok = file:write_file(Full, binary:replace(B, Old, New)),
                         <<"edited ", P/binary>>;
                    N -> <<"error: old_string is not unique (",
                           (integer_to_binary(N))/binary, " matches)">>
                end
        end
    end).
```
