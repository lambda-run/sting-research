(* minimal: an agent is HTTP + tool calling + JSON — this is that claim in
   OCaml, against the bench contract (spec/, UPGRADE.md). yojson for JSON,
   ocurl (libcurl) for HTTP/TLS; the testable core (tool dispatch, compaction,
   SSE assembly, message helpers, retry policy) lives in the [agent] library.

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

(* R7.5: seconds an SSE reply may go without a data: line before the attempt
   is abandoned, well inside the 180s wall *)
let sse_idle = 30.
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

(* ---- http: one handle, buffer and jitter source per agent (thread) ---- *)

type http = {
  handle : Curl.t;
  buf : Buffer.t;
  rng : Random.State.t;
  mutable last_data : float;  (** when the last SSE data: line arrived *)
}

let new_http () =
  {
    handle = Curl.init ();
    buf = Buffer.create 16384;
    rng = Random.State.make_self_init ();
    last_data = 0.;
  }

let http_post http ~stream ~url ~headers ~body =
  let c = http.handle in
  Curl.reset c;
  Curl.set_url c url;
  Curl.set_post c true;
  Curl.set_postfields c body;
  Curl.set_postfieldsize c (String.length body);
  Curl.set_httpheader c headers;
  Curl.set_timeout c 180;
  (* timeouts in a threaded process must not be signal-driven *)
  Curl.set_nosignal c true;
  Curl.set_writefunction c (fun chunk ->
      if stream && Util.occurrences ~sub:"data:" chunk <> [] then
        http.last_data <- Unix.gettimeofday ();
      Buffer.add_string http.buf chunk;
      String.length chunk);
  if stream then (
    (* the transfer callback fires about once a second even while nothing
       arrives; returning true aborts the transfer, which surfaces as a
       [CurlException] and takes the retry path *)
    http.last_data <- Unix.gettimeofday ();
    Curl.set_noprogress c false;
    Curl.set_xferinfofunction c (fun _ _ _ _ ->
        Unix.gettimeofday () -. http.last_data > sse_idle));
  (* the buffer is reset even when perform raises, so a partial body never
     leaks into the next attempt; reset, not clear, also drops the capacity,
     which otherwise stays at the largest response ever seen *)
  let response =
    Fun.protect
      ~finally:(fun () -> Buffer.reset http.buf)
      (fun () ->
        Curl.perform c;
        Buffer.contents http.buf)
  in
  (Curl.get_responsecode c, response)

(* one round of the retry loop *)
type attempt_outcome =
  | Done of Yojson.Safe.t
  | Retry of string
  | Fail of string

let attempt_request cfg http ~body =
  match
    http_post http ~stream:cfg.stream ~url:cfg.url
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
          match Util.member "error" decoded with
          | `Null -> Done decoded
          | err ->
              let code =
                match Util.member "code" err with `Int i -> i | _ -> 0
              in
              let text =
                match Util.member "message" err with
                | `String s -> s
                | v -> Yojson.Safe.to_string v
              in
              let described = Printf.sprintf "api %d: %s" code text in
              if code = 429 then Retry described else Fail described))

(* retry transient failures per the agent contract: attempts 0..retries with
   jittered exponential backoff between them (R7.3), and no sleep after the
   last one (R7.4) *)
let request_with_retries cfg http ~body =
  let rec go attempt =
    match attempt_request cfg http ~body with
    | Done decoded -> Ok decoded
    | Fail err -> Error err
    | Retry err when attempt >= cfg.retries -> Error err
    | Retry _ ->
        Unix.sleepf (Util.backoff_delay http.rng ~attempt);
        go (attempt + 1)
  in
  go 0

(* ---- one agent ---- *)

(* the reply message of the first choice, as a typed record — deserialized
   once here; everything downstream (echo-back, compaction, dispatch) works on
   the typed form. A reply too malformed to type reads as an empty assistant
   message, matching the wire rule that absent and empty are alike. *)
let reply_of_response decoded =
  match Util.member "choices" decoded with
  | `List (first :: _) -> (
      match Message.t_of_yojson (Util.member "message" first) with
      | reply -> Some reply
      | exception _ -> Some (Message.assistant ~content:None ~tool_calls:None))
  | _ -> None

let run_tool_call ~cwd ~log (tc : Message.tool_call) : Message.t =
  let output =
    Tools.dispatch ~cwd ~name:tc.fn.name ~args_json:tc.fn.arguments
  in
  Printf.fprintf log "\xc2\xb7 %s(%s) -> %d bytes\n%!" tc.fn.name
    (preview tc.fn.arguments) (String.length output);
  Message.tool_result ~id:tc.id ~content:(Util.truncate ~max:30000 output)

(* the agent loop: returns the process (or fleet-slot) exit code. [out] gets
   the final answer, [log] the diagnostics — stdout/stderr in single mode,
   both agent.log in fleet mode. *)
let run_agent cfg ~cwd ~prompt ~out ~log =
  let http = new_http () in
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
              ("messages", `List (List.map Message.yojson_of_t !msgs));
              ("tools", Tools.specs);
            ]
           @ if cfg.stream then [ ("stream", `Bool true) ] else []))
    in
    match request_with_retries cfg http ~body with
    | Error err -> code := Some (die ("failed: " ^ err))
    | Ok decoded -> (
        match reply_of_response decoded with
        | None -> code := Some (die "no choices")
        | Some reply -> (
            msgs :=
              !msgs
              @ [
                  Message.assistant ~content:reply.content
                    ~tool_calls:reply.tool_calls;
                ];
            match Message.tool_calls reply with
            | [] ->
                Printf.fprintf out "%s\n%!" (Message.content reply);
                code := Some 0
            | tcs -> msgs := !msgs @ List.map (run_tool_call ~cwd ~log) tcs))
  done;
  match !code with
  | Some c -> c
  | None ->
      Printf.fprintf log "turn limit\n%!";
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
  if Array.for_all (( = ) 0) codes then 0 else 1

(* ---- cli ---- *)

(* an environment variable set to the empty string counts as unset *)
let env_nonempty name =
  match Sys.getenv_opt name with Some v when v <> "" -> Some v | _ -> None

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
    match env_nonempty "OPENROUTER_API_KEY" with
    | Some k -> k
    | None ->
        prerr_endline "no OPENROUTER_API_KEY";
        exit 1
  in
  let cfg =
    {
      url = Option.value (env_nonempty "OPENROUTER_URL") ~default:default_url;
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
