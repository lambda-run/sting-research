let ( // ) = Filename.concat

type t = Bash | Read | Write | Edit

let of_name = function
  | "bash" -> Some Bash
  | "read" -> Some Read
  | "write" -> Some Write
  | "edit" -> Some Edit
  | _ -> None

(* ---- request schemas (spec/tools.json is the canonical form) ---- *)

let schema ~props ~required : Yojson.Safe.t =
  `Assoc
    [
      ("type", `String "object");
      ( "properties",
        `Assoc
          (List.map
             (fun (name, desc) ->
               ( name,
                 `Assoc
                   [ ("type", `String "string"); ("description", `String desc) ]
               ))
             props) );
      ("required", `List (List.map (fun r -> `String r) required));
    ]

let spec ~name ~desc ~params : Yojson.Safe.t =
  `Assoc
    [
      ("type", `String "function");
      ( "function",
        `Assoc
          [
            ("name", `String name);
            ("description", `String desc);
            ("parameters", params);
          ] );
    ]

let specs : Yojson.Safe.t =
  `List
    [
      spec ~name:"bash" ~desc:"Run a shell command in the working directory."
        ~params:(schema ~props:[ ("cmd", "the command") ] ~required:[ "cmd" ]);
      spec ~name:"read" ~desc:"Read a file."
        ~params:
          (schema ~props:[ ("path", "relative path") ] ~required:[ "path" ]);
      spec ~name:"write" ~desc:"Write a file, replacing it entirely."
        ~params:
          (schema
             ~props:[ ("path", "relative path"); ("content", "full contents") ]
             ~required:[ "path"; "content" ]);
      spec ~name:"edit"
        ~desc:
          "Replace an exact string in a file. The old string must appear \
           exactly once."
        ~params:
          (schema
             ~props:
               [
                 ("path", "relative path");
                 ("old_string", "exact text to replace");
                 ("new_string", "replacement text");
               ]
             ~required:[ "path"; "old_string"; "new_string" ]);
    ]

(* ---- execution ---- *)

(* R7.1: confine the file tools to the workdir — "relative path" is the
   advertised contract, so absolute paths and any ".." component are rejected
   with a tool error before the cwd join. bash stays unconfined by design. *)
let confined path k =
  let has_parent_component =
    List.exists (( = ) "..") (String.split_on_char '/' path)
  in
  if Filename.is_relative path && not has_parent_component then k path
  else "error: path escapes working directory: " ^ path

let run_bash ~cwd cmd =
  (* run under bash with cwd set; capture stdout and stderr combined *)
  let shell = Option.value (Sys.getenv_opt "AGENT_SHELL") ~default:"bash" in
  let ic =
    Unix.open_process_in
      (Printf.sprintf "cd %s && exec %s -c %s 2>&1" (Filename.quote cwd)
         (Filename.quote shell) (Filename.quote cmd))
  in
  let buf = Buffer.create 4096 and chunk = Bytes.create 65536 in
  let rec slurp () =
    let n = input ic chunk 0 (Bytes.length chunk) in
    if n > 0 then (
      Buffer.add_subbytes buf chunk 0 n;
      slurp ())
  in
  slurp ();
  let out = Buffer.contents buf in
  match Unix.close_process_in ic with
  | Unix.WEXITED 0 -> out
  | Unix.WEXITED n -> Printf.sprintf "exit error: exit status %d\n%s" n out
  | Unix.WSIGNALED n | Unix.WSTOPPED n ->
      Printf.sprintf "exit error: signal %d\n%s" n out

let edit ~cwd ~path ~old_string ~new_string =
  let text = Util.read_file (cwd // path) in
  match Util.occurrences ~sub:old_string text with
  | [] -> "error: old_string not found"
  | [ pos ] ->
      let len = String.length old_string in
      Util.write_file (cwd // path)
        (String.sub text 0 pos ^ new_string
        ^ String.sub text (pos + len) (String.length text - pos - len));
      "edited " ^ path
  | many ->
      Printf.sprintf "error: old_string is not unique (%d matches)"
        (List.length many)

(* every failure a tool can hit — a missing or unreadable file, a directory
   where a file was expected, a fork that fails — is reported as a result
   string rather than escaping into the agent loop *)
let dispatch ~cwd ~name ~args_json =
  match Yojson.Safe.from_string args_json with
  | exception Yojson.Json_error e -> "bad arguments: " ^ e
  | `Assoc _ as args -> (
      let arg key = Util.string_member key args in
      try
        match of_name name with
        | Some Bash -> run_bash ~cwd (arg "cmd")
        | Some Read ->
            confined (arg "path") (fun path -> Util.read_file (cwd // path))
        | Some Write ->
            confined (arg "path") (fun path ->
                Util.write_file (cwd // path) (arg "content");
                "wrote " ^ path)
        | Some Edit ->
            confined (arg "path") (fun path ->
                edit ~cwd ~path ~old_string:(arg "old_string")
                  ~new_string:(arg "new_string"))
        | None -> "unknown tool " ^ name
      with
      | Sys_error e -> "error: " ^ e
      | Unix.Unix_error (err, fn, _) ->
          Printf.sprintf "error: %s: %s" fn (Unix.error_message err))
  | _ -> "bad arguments: not a JSON object"
