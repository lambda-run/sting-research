(* minimal: an agent is HTTP + tool calling + JSON — this is that claim in
   OCaml, against the bench contract (spec/, UPGRADE.md). yojson for JSON,
   ocurl (libcurl) for HTTP/TLS; the testable core (tool dispatch, compaction,
   SSE assembly, message helpers) lives in the [agent] library.

   §12: [--stream] switches the transport to SSE (assembled back into the
   non-streaming response shape, so everything downstream is unchanged);
   [--fleet N <dir> <prompt>] runs N agents concurrently in this one process,
   one OCaml thread each, workdirs <dir>/a1..aN with per-agent exit +
   agent.log. *)

open Agent

let default_url = "https://openrouter.ai/api/v1/chat/completions"

let system_prompt =
  "You are a coding agent. Use the tools to inspect and edit files in the \
   working directory. When the task is done, reply with a short summary and no \
   tool call."

let preview s = Util.truncate ~max:120 s

(* everything shared by all agents in the process *)
type config = {
  url : string;
  key : string;
  model : string;
  max_turns : int;
  retries : int;
  stream : bool;
}

(* ---- http: one handle and response buffer per agent (thread) ---- *)

type http = { handle : Curl.t; buf : Buffer.t }

let http_post { handle = c; buf } ~url ~headers ~body =
  Curl.reset c;
  Curl.set_url c url;
  Curl.set_post c true;
  Curl.set_postfields c body;
  Curl.set_postfieldsize c (String.length body);
  Curl.set_httpheader c headers;
  Curl.set_timeout c 180;
  Curl.set_writefunction c (fun s ->
      Buffer.add_string buf s;
      String.length s);
  Curl.perform c;
  let response = Buffer.contents buf in
  (* reset, not clear: drop the buffer's capacity, which otherwise stays at
     the largest response ever seen *)
  Buffer.reset buf;
  (Curl.get_responsecode c, response)

let backoff attempt = Unix.sleep (min (1 lsl attempt) 30)

(* one round of the retry loop *)
type attempt_outcome =
  | Done of Yojson.Safe.t
  | Retry of string
  | Fail of string

let attempt_request cfg http ~body =
  match
    http_post http ~url:cfg.url
      ~headers:
        [ "Authorization: Bearer " ^ cfg.key; "Content-Type: application/json" ]
      ~body
  with
  | exception Curl.CurlException (_, _, msg) -> Retry ("curl: " ^ msg)
  | status, raw when status = 429 || status >= 500 ->
      Retry (Printf.sprintf "http %d: %s" status (preview raw))
  | _, raw -> (
      let parsed =
        if cfg.stream then Sse.assemble raw
        else
          match Yojson.Safe.from_string raw with
          | exception Yojson.Json_error e -> Error ("decode: " ^ e)
          | decoded -> Ok decoded
      in
      match parsed with
      | Error e -> Retry e
      | Ok decoded -> (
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

(* retry transient failures with exponential backoff, per the agent contract:
   attempts 0..retries, sleep min(2^attempt, 30)s between them *)
let request_with_retries cfg http ~body =
  let rec go attempt last_err =
    if attempt > cfg.retries then
      Error (Option.value last_err ~default:"failed")
    else
      match attempt_request cfg http ~body with
      | Done decoded -> Ok decoded
      | Fail err -> Error err
      | Retry err ->
          backoff attempt;
          go (attempt + 1) (Some err)
  in
  go 0 None

let report_memory log =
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
  Printf.fprintf log "[mem] RSS=%.1fM PSS=%.1fM heap=%.1fM\n%!"
    (float_of_int !rss /. 1024.)
    (float_of_int !pss /. 1024.)
    heap_mb

(* ---- one agent ---- *)

(* rebuild the assistant message with only the wire fields the contract
   names — unknown fields dropped, empty fields omitted — so what we send back
   is exactly what we understood *)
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

let run_tool_call ~cwd ~log tc : Message.t =
  let fn = Yojson.Safe.Util.member "function" tc in
  let name = Message.string_member "name" fn in
  let args_json = Message.string_member "arguments" fn in
  let output = Tools.dispatch ~cwd ~name ~args_json in
  Printf.fprintf log "\xc2\xb7 %s(%s) -> %d bytes\n%!" name (preview args_json)
    (String.length output);
  `Assoc
    [
      ("role", `String "tool");
      ("tool_call_id", Yojson.Safe.Util.member "id" tc);
      ("content", `String (Util.truncate ~max:30000 output));
    ]

(* the agent loop: returns the process (or fleet-slot) exit code. [out] gets
   the final answer, [log] the diagnostics — stdout/stderr in single mode,
   both agent.log in fleet mode. *)
let run_agent cfg ~cwd ~prompt ~out ~log =
  let http = { handle = Curl.init (); buf = Buffer.create 16384 } in
  Fun.protect ~finally:(fun () -> Curl.cleanup http.handle) @@ fun () ->
  let die msg =
    Printf.fprintf log "%s\n%!" msg;
    1
  in
  let msgs =
    ref
      [
        Message.make ~role:"system" ~content:system_prompt;
        Message.make ~role:"user" ~content:prompt;
      ]
  in
  let code = ref None in
  let turn = ref 0 in
  while !code = None && !turn < cfg.max_turns do
    incr turn;
    msgs := Compact.compact !msgs;
    let body =
      Yojson.Safe.to_string
        (`Assoc
           ([
              ("model", `String cfg.model);
              ("messages", `List !msgs);
              ("tools", Tools.specs);
            ]
           @ if cfg.stream then [ ("stream", `Bool true) ] else []))
    in
    match request_with_retries cfg http ~body with
    | Error err -> code := Some (die ("failed: " ^ err))
    | Ok decoded -> (
        match Yojson.Safe.Util.member "choices" decoded with
        | `List (first :: _) -> (
            let reply = Yojson.Safe.Util.member "message" first in
            let content = Message.string_member "content" reply in
            let tool_calls =
              match Yojson.Safe.Util.member "tool_calls" reply with
              | `List tcs -> tcs
              | _ -> []
            in
            msgs := !msgs @ [ assistant_message ~content ~tool_calls ];
            match tool_calls with
            | [] ->
                Printf.fprintf out "%s\n%!" content;
                report_memory log;
                code := Some 0
            | tcs -> msgs := !msgs @ List.map (run_tool_call ~cwd ~log) tcs)
        | _ -> code := Some (die "no choices"))
  done;
  match !code with
  | Some c -> c
  | None ->
      Printf.fprintf log "turn limit\n%!";
      report_memory log;
      1

(* ---- fleet mode (§12): N agents, one thread each, in this process ---- *)

let rec mkdir_p dir =
  if not (Sys.file_exists dir) then (
    mkdir_p (Filename.dirname dir);
    try Unix.mkdir dir 0o755 with Unix.Unix_error (Unix.EEXIST, _, _) -> ())

(* one fleet slot: workdir <dir>/aI, answer and diagnostics to aI/agent.log,
   exit code to aI/exit. Any setup failure marks the slot exit-1 rather than
   taking down the rest of the fleet. *)
let fleet_slot cfg dir prompt i =
  let wd = Filename.concat dir (Printf.sprintf "a%d" i) in
  let code =
    match
      mkdir_p wd;
      open_out (Filename.concat wd "agent.log")
    with
    | exception e ->
        Printf.eprintf "a%d: %s\n%!" i (Printexc.to_string e);
        1
    | log ->
        Fun.protect
          ~finally:(fun () -> close_out_noerr log)
          (fun () ->
            try run_agent cfg ~cwd:wd ~prompt ~out:log ~log
            with e ->
              Printf.fprintf log "fatal: %s\n%!" (Printexc.to_string e);
              1)
  in
  (try Util.write_file (Filename.concat wd "exit") (string_of_int code ^ "\n")
   with Sys_error _ -> ());
  code

let run_fleet cfg n dir prompt =
  let codes = Array.make n 1 in
  let threads =
    List.init n (fun k ->
        Thread.create
          (fun i -> codes.(i - 1) <- fleet_slot cfg dir prompt i)
          (k + 1))
  in
  List.iter Thread.join threads;
  report_memory stderr;
  if Array.for_all (( = ) 0) codes then 0 else 1

(* ---- cli ---- *)

let () =
  (* footprint: shrink the 2MB default minor heap to 256KB and cut major-heap
     slack from 120% to 40% of the live set — the agent spends its life waiting
     on the network, so GC throughput is irrelevant and a small heap keeps RSS
     near the live set *)
  Gc.set { (Gc.get ()) with minor_heap_size = 32 * 1024; space_overhead = 40 };
  let cwd = ref "." and model = ref "stealth/ox-alpha" in
  let max_turns = ref 20 and retries = ref 8 in
  let stream = ref false and fleet = ref 0 and words = ref [] in
  Arg.parse
    [
      ("-C", Arg.Set_string cwd, "working directory");
      ("-m", Arg.Set_string model, "model");
      ("-turns", Arg.Set_int max_turns, "max turns");
      ("-retries", Arg.Set_int retries, "retries on 429/5xx");
      ("--stream", Arg.Set stream, "use SSE streaming transport");
      ( "--fleet",
        Arg.Set_int fleet,
        "N: run N agents concurrently (next arg: fleet dir)" );
    ]
    (fun w -> words := w :: !words)
    "minagent-ml [-C dir] [-m model] [--stream] [--fleet N <dir>] prompt...";
  let key =
    match Sys.getenv_opt "OPENROUTER_API_KEY" with
    | Some k when k <> "" -> k
    | _ ->
        prerr_endline "no OPENROUTER_API_KEY";
        exit 1
  in
  let cfg =
    {
      url = Option.value (Sys.getenv_opt "OPENROUTER_URL") ~default:default_url;
      key;
      model = !model;
      max_turns = !max_turns;
      retries = !retries;
      stream = !stream;
    }
  in
  Curl.global_init Curl.CURLINIT_GLOBALALL;
  let args = List.rev !words in
  exit
    (match (!fleet, args) with
    | 0, _ ->
        run_agent cfg ~cwd:!cwd ~prompt:(String.concat " " args) ~out:stdout
          ~log:stderr
    | n, dir :: prompt_words when n > 0 ->
        run_fleet cfg n dir (String.concat " " prompt_words)
    | _ ->
        prerr_endline "--fleet needs N > 0 and a fleet dir";
        1)
