(* minimal: an agent is HTTP + tool calling + JSON. OCaml port of minimal-go.
   yojson for JSON, ocurl (libcurl) for HTTP/TLS. Core logic lives in lib.ml. *)

open Lib

let trunc s = trunc_s 120 s

(* ---- tool schemas ---- *)

let schema props required : Yojson.Safe.t =
  `Assoc
    [ ("type", `String "object");
      ("properties", `Assoc (List.map (fun (k, d) ->
           (k, `Assoc [ ("type", `String "string"); ("description", `String d) ])) props));
      ("required", `List (List.map (fun r -> `String r) required)) ]

let tool name desc params : Yojson.Safe.t =
  `Assoc
    [ ("type", `String "function");
      ("function", `Assoc [ ("name", `String name); ("description", `String desc); ("parameters", params) ]) ]

let tools : Yojson.Safe.t =
  `List
    [ tool "bash" "Run a shell command in the working directory."
        (schema [ ("cmd", "the command") ] [ "cmd" ]);
      tool "read" "Read a file." (schema [ ("path", "relative path") ] [ "path" ]);
      tool "write" "Write a file, replacing it entirely."
        (schema [ ("path", "relative path"); ("content", "full contents") ] [ "path"; "content" ]);
      tool "edit" "Replace an exact string in a file. The old string must appear exactly once."
        (schema
           [ ("path", "relative path"); ("old_string", "exact text to replace");
             ("new_string", "replacement text") ]
           [ "path"; "old_string"; "new_string" ]) ]

(* ---- http: one reused handle and response buffer ---- *)

exception Break

let curl = lazy (Curl.global_init Curl.CURLINIT_GLOBALALL; Curl.init ())
let resp_buf = Buffer.create 16384

let http_post url headers body =
  let c = Lazy.force curl in
  Curl.reset c;
  Buffer.clear resp_buf;
  Curl.set_url c url;
  Curl.set_post c true;
  Curl.set_postfields c body;
  Curl.set_postfieldsize c (String.length body);
  Curl.set_httpheader c headers;
  Curl.set_timeout c 180;
  Curl.set_writefunction c (fun s -> Buffer.add_string resp_buf s; String.length s);
  Curl.perform c;
  (Curl.get_responsecode c, Buffer.contents resp_buf)

let backoff attempt = Unix.sleep (min (1 lsl attempt) 30)

let report () =
  let rss = ref 0 and pss = ref 0 in
  (try
     read_file "/proc/self/smaps_rollup" |> String.split_on_char '\n'
     |> List.iter (fun ln ->
            let grab pfx r =
              let n = String.length pfx in
              if String.length ln > n && String.sub ln 0 n = pfx then
                Scanf.sscanf (String.sub ln n (String.length ln - n)) " %d" (fun v -> r := v)
            in
            grab "Rss:" rss; grab "Pss:" pss)
   with _ -> ());
  let heap = float_of_int (Gc.quick_stat ()).Gc.heap_words *. 8. /. 1048576. in
  Printf.eprintf "[mem] RSS=%.1fM PSS=%.1fM heap=%.1fM\n"
    (float_of_int !rss /. 1024.) (float_of_int !pss /. 1024.) heap

(* ---- the loop ---- *)

let () =
  let cwd = ref "." and model = ref "stealth/ox-alpha" in
  let max_turns = ref 20 and retries = ref 8 and words = ref [] in
  Arg.parse
    [ ("-C", Arg.Set_string cwd, "working directory"); ("-m", Arg.Set_string model, "model");
      ("-turns", Arg.Set_int max_turns, "max turns");
      ("-retries", Arg.Set_int retries, "retries on 429/5xx") ]
    (fun w -> words := w :: !words)
    "minagent-ml [-C dir] [-m model] prompt...";
  let key = try Sys.getenv "OPENROUTER_API_KEY" with Not_found -> "" in
  if key = "" then (prerr_endline "no OPENROUTER_API_KEY"; exit 1);
  let url =
    try Sys.getenv "OPENROUTER_URL"
    with Not_found -> "https://openrouter.ai/api/v1/chat/completions"
  in
  let msgs =
    ref
      [ `Assoc
          [ ("role", `String "system");
            ("content",
             `String
               "You are a coding agent. Use the tools to inspect and edit files in the \
                working directory. When the task is done, reply with a short summary and \
                no tool call.") ];
        `Assoc [ ("role", `String "user"); ("content", `String (String.concat " " (List.rev !words))) ] ]
  in
  for _turn = 1 to !max_turns do
    msgs := compact !msgs;
    let body =
      Yojson.Safe.to_string
        (`Assoc [ ("model", `String !model); ("messages", `List !msgs); ("tools", tools) ])
    in
    let resp = ref `Null and last_err = ref None in
    (try
       for attempt = 0 to !retries do
         match
           http_post url [ "Authorization: Bearer " ^ key; "Content-Type: application/json" ] body
         with
         | exception Curl.CurlException (_, _, msg) ->
             last_err := Some ("curl: " ^ msg); backoff attempt
         | code, raw when code = 429 || code >= 500 ->
             last_err := Some (Printf.sprintf "http %d: %s" code (trunc raw)); backoff attempt
         | _, raw -> (
             match Yojson.Safe.from_string raw with
             | exception Yojson.Json_error e -> last_err := Some ("decode: " ^ e); backoff attempt
             | j -> (
                 match member "error" j with
                 | `Null -> resp := j; last_err := None; raise Break
                 | e ->
                     let ecode = match member "code" e with `Int i -> i | _ -> 0 in
                     let emsg =
                       match member "message" e with `String s -> s | v -> Yojson.Safe.to_string v
                     in
                     last_err := Some (Printf.sprintf "api %d: %s" ecode emsg);
                     if ecode = 429 then backoff attempt else raise Break))
       done
     with Break -> ());
    (match !last_err with
    | Some e -> Printf.eprintf "failed: %s\n" e; exit 1
    | None -> ());
    let choices = match member "choices" !resp with `List l -> l | _ -> [] in
    if choices = [] then (prerr_endline "no choices"; exit 1);
    let m = member "message" (List.hd choices) in
    let content = str (member "content" m) in
    let tcs = match member "tool_calls" m with `List l -> l | _ -> [] in
    (* rebuild the assistant message with only the fields we understand,
       mirroring Go's struct round-trip (unknown fields dropped, empties omitted) *)
    let amsg =
      `Assoc
        (("role", `String "assistant")
         :: (if content <> "" then [ ("content", `String content) ] else [])
        @
        if tcs = [] then []
        else
          [ ("tool_calls",
             `List
               (List.map
                  (fun tc ->
                    let f = member "function" tc in
                    `Assoc
                      [ ("id", member "id" tc); ("type", `String "function");
                        ("function",
                         `Assoc [ ("name", member "name" f); ("arguments", member "arguments" f) ]) ])
                  tcs)) ])
    in
    msgs := !msgs @ [ amsg ];
    if tcs = [] then (print_endline content; report (); exit 0);
    List.iter
      (fun tc ->
        let f = member "function" tc in
        let out = dispatch !cwd (str (member "name" f)) (str (member "arguments" f)) in
        Printf.eprintf "\xc2\xb7 %s(%s) -> %d bytes\n%!" (str (member "name" f))
          (trunc (str (member "arguments" f))) (String.length out);
        msgs :=
          !msgs
          @ [ `Assoc
                [ ("role", `String "tool"); ("tool_call_id", member "id" tc);
                  ("content", `String (trunc_s 30000 out)) ] ])
      tcs
  done;
  prerr_endline "turn limit";
  report ();
  exit 1
