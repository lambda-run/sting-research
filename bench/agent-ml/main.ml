(* minimal: an agent is HTTP + tool calling + JSON. OCaml port of minimal-go.
   yojson for JSON, ocurl (libcurl) for HTTP/TLS; the testable core (tool
   dispatch, compaction, message helpers) lives in the [agent] library. *)

open Agent

let default_url = "https://openrouter.ai/api/v1/chat/completions"

let system_prompt =
  "You are a coding agent. Use the tools to inspect and edit files in the \
   working directory. When the task is done, reply with a short summary and no \
   tool call."

let preview s = Util.truncate ~max:120 s

(* ---- http: one reused handle and response buffer ---- *)

let curl =
  lazy
    (Curl.global_init Curl.CURLINIT_GLOBALALL;
     Curl.init ())

let response_buf = Buffer.create 16384

let http_post ~url ~headers ~body =
  let c = Lazy.force curl in
  Curl.reset c;
  Buffer.clear response_buf;
  Curl.set_url c url;
  Curl.set_post c true;
  Curl.set_postfields c body;
  Curl.set_postfieldsize c (String.length body);
  Curl.set_httpheader c headers;
  Curl.set_timeout c 180;
  Curl.set_writefunction c (fun s ->
      Buffer.add_string response_buf s;
      String.length s);
  Curl.perform c;
  let response = Buffer.contents response_buf in
  (* reset, not clear: drop the buffer's capacity, which otherwise stays at
     the largest response ever seen *)
  Buffer.reset response_buf;
  (Curl.get_responsecode c, response)

let backoff attempt = Unix.sleep (min (1 lsl attempt) 30)

(* one round of the retry loop; [Ok] carries the decoded body *)
type attempt_outcome =
  | Done of Yojson.Safe.t
  | Retry of string
  | Fail of string

let attempt_request ~url ~key ~body =
  match
    http_post ~url
      ~headers:
        [ "Authorization: Bearer " ^ key; "Content-Type: application/json" ]
      ~body
  with
  | exception Curl.CurlException (_, _, msg) -> Retry ("curl: " ^ msg)
  | status, raw when status = 429 || status >= 500 ->
      Retry (Printf.sprintf "http %d: %s" status (preview raw))
  | _, raw -> (
      match Yojson.Safe.from_string raw with
      | exception Yojson.Json_error e -> Retry ("decode: " ^ e)
      | decoded -> (
          match Yojson.Safe.Util.member "error" decoded with
          | `Null -> Done decoded
          | err ->
              let code =
                match Yojson.Safe.Util.member "code" err with
                | `Int i -> i
                | _ -> 0
              in
              let text =
                match Yojson.Safe.Util.member "message" err with
                | `String s -> s
                | v -> Yojson.Safe.to_string v
              in
              let described = Printf.sprintf "api %d: %s" code text in
              if code = 429 then Retry described else Fail described))

(* retry transient failures with exponential backoff, per the Go contract:
   attempts 0..retries, sleep min(2^attempt, 30)s between them *)
let request_with_retries ~url ~key ~retries ~body =
  let rec go attempt last_err =
    if attempt > retries then Error (Option.value last_err ~default:"failed")
    else
      match attempt_request ~url ~key ~body with
      | Done decoded -> Ok decoded
      | Fail err -> Error err
      | Retry err ->
          backoff attempt;
          go (attempt + 1) (Some err)
  in
  go 0 None

let report_memory () =
  let rss = ref 0 and pss = ref 0 in
  (try
     Util.read_file "/proc/self/smaps_rollup"
     |> String.split_on_char '\n'
     |> List.iter (fun line ->
         let grab prefix dst =
           let n = String.length prefix in
           if String.length line > n && String.sub line 0 n = prefix then
             Scanf.sscanf
               (String.sub line n (String.length line - n))
               " %d"
               (fun v -> dst := v)
         in
         grab "Rss:" rss;
         grab "Pss:" pss)
   with _ -> ());
  let heap_mb =
    float_of_int (Gc.quick_stat ()).Gc.heap_words *. 8. /. 1048576.
  in
  Printf.eprintf "[mem] RSS=%.1fM PSS=%.1fM heap=%.1fM\n"
    (float_of_int !rss /. 1024.)
    (float_of_int !pss /. 1024.)
    heap_mb

let die msg =
  prerr_endline msg;
  exit 1

(* ---- the loop ---- *)

(* rebuild the assistant message with only the fields we understand, mirroring
   Go's struct round-trip: unknown fields dropped, empty fields omitted *)
let assistant_message ~content ~tool_calls : Message.t =
  let open Yojson.Safe.Util in
  `Assoc
    (("role", `String "assistant")
     :: (if content <> "" then [ ("content", `String content) ] else [])
    @
    match tool_calls with
    | [] -> []
    | tcs ->
        [
          ( "tool_calls",
            `List
              (List.map
                 (fun tc ->
                   let fn = member "function" tc in
                   `Assoc
                     [
                       ("id", member "id" tc);
                       ("type", `String "function");
                       ( "function",
                         `Assoc
                           [
                             ("name", member "name" fn);
                             ("arguments", member "arguments" fn);
                           ] );
                     ])
                 tcs) );
        ])

let run_tool_call ~cwd tc : Message.t =
  let fn = Yojson.Safe.Util.member "function" tc in
  let name = Message.string_member "name" fn in
  let args_json = Message.string_member "arguments" fn in
  let output = Tools.dispatch ~cwd ~name ~args_json in
  Printf.eprintf "\xc2\xb7 %s(%s) -> %d bytes\n%!" name (preview args_json)
    (String.length output);
  `Assoc
    [
      ("role", `String "tool");
      ("tool_call_id", Yojson.Safe.Util.member "id" tc);
      ("content", `String (Util.truncate ~max:30000 output));
    ]

let () =
  (* footprint: shrink the 2MB default minor heap to 256KB and cut major-heap
     slack from 120% to 40% of the live set — the agent spends its life waiting
     on the network, so GC throughput is irrelevant and a small heap keeps RSS
     near the live set *)
  Gc.set { (Gc.get ()) with minor_heap_size = 32 * 1024; space_overhead = 40 };
  let cwd = ref "." and model = ref "stealth/ox-alpha" in
  let max_turns = ref 20 and retries = ref 8 and prompt_words = ref [] in
  Arg.parse
    [
      ("-C", Arg.Set_string cwd, "working directory");
      ("-m", Arg.Set_string model, "model");
      ("-turns", Arg.Set_int max_turns, "max turns");
      ("-retries", Arg.Set_int retries, "retries on 429/5xx");
    ]
    (fun w -> prompt_words := w :: !prompt_words)
    "minagent-ml [-C dir] [-m model] prompt...";
  let key =
    match Sys.getenv_opt "OPENROUTER_API_KEY" with
    | Some k when k <> "" -> k
    | _ -> die "no OPENROUTER_API_KEY"
  in
  let url =
    Option.value (Sys.getenv_opt "OPENROUTER_URL") ~default:default_url
  in
  let prompt = String.concat " " (List.rev !prompt_words) in
  let msgs =
    ref
      [
        Message.make ~role:"system" ~content:system_prompt;
        Message.make ~role:"user" ~content:prompt;
      ]
  in
  for _turn = 1 to !max_turns do
    msgs := Compact.compact !msgs;
    let body =
      Yojson.Safe.to_string
        (`Assoc
           [
             ("model", `String !model);
             ("messages", `List !msgs);
             ("tools", Tools.specs);
           ])
    in
    let reply =
      match request_with_retries ~url ~key ~retries:!retries ~body with
      | Error err -> die ("failed: " ^ err)
      | Ok decoded -> (
          match Yojson.Safe.Util.member "choices" decoded with
          | `List (first :: _) -> Yojson.Safe.Util.member "message" first
          | _ -> die "no choices")
    in
    let content = Message.string_member "content" reply in
    let tool_calls =
      match Yojson.Safe.Util.member "tool_calls" reply with
      | `List tcs -> tcs
      | _ -> []
    in
    msgs := !msgs @ [ assistant_message ~content ~tool_calls ];
    if tool_calls = [] then (
      print_endline content;
      report_memory ();
      exit 0);
    msgs := !msgs @ List.map (run_tool_call ~cwd:!cwd) tool_calls
  done;
  prerr_endline "turn limit";
  report_memory ();
  exit 1
