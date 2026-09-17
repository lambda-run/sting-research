(* offline tests for F5 compaction and F6 edit — no network *)
open Agent

let fails = ref 0

let check name cond =
  if cond then Printf.printf "ok   %s\n" name
  else (
    incr fails;
    Printf.printf "FAIL %s\n" name)

let msg r c = Message.make ~role:r ~content:c
let tmsg id c = Message.tool_result ~id ~content:c

let amsg_calls c calls : Message.t =
  Message.assistant
    ~content:(if c = "" then None else Some c)
    ~tool_calls:
      (Some
         (List.map
            (fun (id, name, args) ->
              { Message.id; kind = "function"; fn = { name; arguments = args } })
            calls))

let last n l = List.filteri (fun i _ -> i >= List.length l - n) l
let budget = Compact.budget
let compact = Compact.compact
let bytes_of = Message.budget_bytes

(* ---- F5 ---- *)

let () =
  (* under budget: no old tool messages -> unchanged *)
  let small = [ msg "system" "sys"; msg "user" "hi"; msg "assistant" "done" ] in
  check "f5 under-budget unchanged" (compact small = small);

  (* §7: step 1 runs unconditionally, even when total is under budget *)
  let old_tool = tmsg "0" (String.make 5000 'z') in
  let under =
    msg "system" "sys" :: msg "user" "hi" :: msg "assistant" "a" :: old_tool
    :: List.concat
         (List.init 3 (fun i ->
              [ msg "assistant" (string_of_int i); tmsg (string_of_int i) "ok" ]))
  in
  let under' = compact under in
  check "f5 \xc2\xa77 step1 unconditional"
    (bytes_of under < budget
    && Message.content (List.nth under' 3)
       = String.make 500 'z' ^ "...[compacted]"
    && List.length under' = List.length under
    && last 6 under' = last 6 under);

  (* step 1 only: old tool outputs truncated, nothing removed *)
  let big = String.make 20000 'x' in
  let hist =
    msg "system" "sys" :: msg "user" "task"
    :: List.concat
         (List.init 12 (fun i ->
              [
                msg "assistant" (Printf.sprintf "call %d" i);
                tmsg (string_of_int i) big;
              ]))
  in
  let out = compact hist in
  check "f5 step1 budget respected" (bytes_of out <= budget);
  check "f5 step1 nothing removed" (List.length out = List.length hist);
  check "f5 step1 system+first-user intact"
    (List.nth out 0 = msg "system" "sys" && List.nth out 1 = msg "user" "task");
  check "f5 step1 last 6 intact" (last 6 out = last 6 hist);
  check "f5 step1 old tools compacted"
    (List.for_all
       (fun m ->
         m.Message.role <> "tool"
         || String.length (Message.content m) <= 514
            && Filename.check_suffix (Message.content m) "...[compacted]")
       (List.filteri (fun i _ -> i < List.length out - 6) out));

  (* step 2: enough old groups that 500-byte stubs still blow the budget *)
  let huge = String.make 30000 'y' in
  let hist2 =
    msg "system" "sys" :: msg "user" "task"
    :: List.concat
         (List.init 100 (fun i ->
              [
                msg "assistant" (Printf.sprintf "call %03d" i);
                tmsg (string_of_int i) huge;
              ]))
  in
  let out2 = compact hist2 in
  let marker = msg "user" "[compacted: earlier turns removed]" in
  check "f5 step2 budget respected" (bytes_of out2 <= budget);
  check "f5 step2 system+first-user intact"
    (List.nth out2 0 = msg "system" "sys" && List.nth out2 1 = msg "user" "task");
  check "f5 step2 last 6 intact" (last 6 out2 = last 6 hist2);
  check "f5 step2 exactly one marker"
    (List.length (List.filter (( = ) marker) out2) = 1);
  check "f5 step2 marker right after first user" (List.nth out2 2 = marker);
  check "f5 step2 groups removed" (List.length out2 < List.length hist2);
  (let calls =
     List.filter_map
       (fun m ->
         if m.Message.role = "assistant" then Some (Message.content m) else None)
       out2
   in
   check "f5 step2 ordering preserved"
     (calls = List.sort_uniq compare calls && calls <> []));
  check "f5 pure (same input, same output)" (compact hist2 = out2)

(* ---- R7.2: tool_call arguments in the budget and in step 1 ---- *)

let () =
  let fat = String.make 40000 'w' and small = String.make 100 'r' in
  let m = amsg_calls "" [ ("c1", "write", fat); ("c2", "read", small) ] in
  check "r7.2 measure counts name+arguments per call"
    (Message.measure m = 5 + 40000 + 4 + 100);

  (* old assistant: each oversized arguments string stubbed individually;
     names, ids and the small call untouched *)
  let hist =
    msg "system" "s" :: msg "user" "u" :: m :: tmsg "c1" "wrote"
    :: tmsg "c2" "data"
    :: List.concat
         (List.init 3 (fun i ->
              [ msg "assistant" (string_of_int i); tmsg (string_of_int i) "ok" ]))
  in
  let out = compact hist in
  let expected =
    amsg_calls ""
      [
        ("c1", "write", String.sub fat 0 500 ^ "...[compacted]");
        ("c2", "read", small);
      ]
  in
  check "r7.2 step1 stubs old fat arguments per call" (List.nth out 2 = expected);
  check "r7.2 step1 leaves the rest of the list alone"
    (List.filteri (fun i _ -> i <> 2) out
    = List.filteri (fun i _ -> i <> 2) hist);

  (* fat arguments inside the protected tail: untouched *)
  let tail_hist =
    msg "system" "s" :: msg "user" "u" :: msg "assistant" "a" :: msg "user" "b"
    :: m :: tmsg "c1" "wrote" :: tmsg "c2" "data"
    :: [ msg "assistant" "done" ]
  in
  check "r7.2 tail arguments untouched" (compact tail_hist = tail_hist);

  (* budget counts arguments: args-only weight in the tail forces step 2 even
     though content bytes alone are tiny *)
  let fat_tail =
    List.concat
      (List.init 3 (fun i ->
           [
             amsg_calls "" [ (string_of_int i, "write", String.make 50000 'q') ];
             tmsg (string_of_int i) "wrote";
           ]))
  in
  let hist2 =
    msg "system" "s" :: msg "user" "u"
    :: List.concat
         (List.init 10 (fun i ->
              [ msg "assistant" (string_of_int i); tmsg (string_of_int i) "ok" ]))
    @ fat_tail
  in
  let out2 = compact hist2 in
  check "r7.2 step2 fires on args-only weight"
    (out2
    = msg "system" "s" :: msg "user" "u"
      :: msg "user" "[compacted: earlier turns removed]"
      :: fat_tail)

(* ---- R9: SSE assembly ---- *)

let () =
  let get path j =
    List.fold_left (fun acc k -> Yojson.Safe.Util.member k acc) j path
  in
  let first_choice j =
    match Yojson.Safe.Util.member "choices" j with
    | `List (c :: _) -> c
    | _ -> `Null
  in
  (* comments, CRLF line endings, and split content deltas *)
  let sse =
    ": OPENROUTER PROCESSING\r\n\
     \r\n\
     data: \
     {\"choices\":[{\"delta\":{\"role\":\"assistant\",\"content\":\"Hel\"},\"finish_reason\":null}]}\r\n\
     \r\n\
     data: \
     {\"choices\":[{\"delta\":{\"content\":\"lo\"},\"finish_reason\":null}]}\n\n\
     data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n\
     data: [DONE]\n\n"
  in
  (match Sse.assemble sse with
  | Error e -> check ("sse content stream: " ^ e) false
  | Ok v ->
      let c = first_choice v in
      check "sse content assembled"
        (get [ "message"; "content" ] c = `String "Hello"
        && get [ "message"; "role" ] c = `String "assistant"
        && Yojson.Safe.Util.member "finish_reason" c = `String "stop"
        && get [ "message"; "tool_calls" ] c = `Null));

  (* name and arguments arrive across several deltas, keyed by index *)
  let sse_tc =
    "data: \
     {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"ba\",\"arguments\":\"\"}}]},\"finish_reason\":null}]}\n\n\
     data: \
     {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"sh\",\"arguments\":\"{\\\"cmd\\\":\"}}]},\"finish_reason\":null}]}\n\n\
     data: \
     {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"ls\\\"}\"}}]},\"finish_reason\":null}]}\n\n\
     data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n\
     data: [DONE]\n\n"
  in
  (match Sse.assemble sse_tc with
  | Error e -> check ("sse tool call: " ^ e) false
  | Ok v ->
      let c = first_choice v in
      let tc =
        match get [ "message"; "tool_calls" ] c with
        | `List [ one ] -> one
        | _ -> `Null
      in
      check "sse split tool call assembled"
        (Yojson.Safe.Util.member "finish_reason" c = `String "tool_calls"
        && Yojson.Safe.Util.member "id" tc = `String "call_1"
        && Yojson.Safe.Util.member "type" tc = `String "function"
        && get [ "function"; "name" ] tc = `String "bash"
        && get [ "function"; "arguments" ] tc = `String {|{"cmd":"ls"}|}
        && get [ "message"; "content" ] c = `Null));

  (* mid-stream EOF with a mid-JSON cut: retryable decode failure *)
  let cut =
    "data: \
     {\"choices\":[{\"delta\":{\"content\":\"par\"},\"finish_reason\":null}]}\n\n\
     data: {\"choices\":[{\"delta\":{\"content\":\"tial\"},\"fini"
  in
  check "sse truncated stream is a decode error"
    (match Sse.assemble cut with
    | Error e -> String.starts_with ~prefix:"decode: " e
    | Ok _ -> false);

  (* [DONE] without a finish_reason is the same failure class *)
  let done_only =
    "data: \
     {\"choices\":[{\"delta\":{\"content\":\"x\"},\"finish_reason\":null}]}\n\n\
     data: [DONE]\n\n"
  in
  check "sse [DONE] without finish_reason is a decode error"
    (Sse.assemble done_only = Error "decode: stream ended without finish_reason");

  (* mid-stream error event: classified like a non-streaming error body *)
  check "sse error event returned as error body"
    (match
       Sse.assemble
         "data: {\"error\":{\"message\":\"rate limited\",\"code\":429}}\n\n"
     with
    | Ok v -> get [ "error"; "code" ] v = `Int 429
    | Error _ -> false)

(* ---- F6 ---- *)

let () =
  let dispatch_edit dir args =
    Tools.dispatch ~cwd:dir ~name:"edit" ~args_json:args
  in
  let dir = Filename.temp_file "minml" "" in
  Sys.remove dir;
  Unix.mkdir dir 0o755;
  let file = Filename.concat dir "f.txt" in
  Util.write_file file "hello world hello";
  check "f6 unique replace"
    (dispatch_edit dir
       {|{"path":"f.txt","old_string":"world","new_string":"there"}|}
    = "edited f.txt");
  check "f6 file rewritten" (Util.read_file file = "hello there hello");
  check "f6 not unique"
    (dispatch_edit dir
       {|{"path":"f.txt","old_string":"hello","new_string":"x"}|}
    = "error: old_string is not unique (2 matches)");
  check "f6 not found"
    (dispatch_edit dir
       {|{"path":"f.txt","old_string":"absent","new_string":"x"}|}
    = "error: old_string not found");
  check "f6 file unchanged on error" (Util.read_file file = "hello there hello");
  (* R7.1: file tools confined to the workdir; legit relative paths work
     (covered above), escapes are rejected before the cwd join *)
  let dispatch t args = Tools.dispatch ~cwd:dir ~name:t ~args_json:args in
  check "r7.1 write ../ rejected"
    (dispatch "write" {|{"path":"../sib-escape","content":"corrupted"}|}
    = "error: path escapes working directory: ../sib-escape");
  check "r7.1 no file outside the workdir"
    (not
       (Sys.file_exists (Filename.concat (Filename.dirname dir) "sib-escape")));
  check "r7.1 write /abs rejected"
    (dispatch "write" {|{"path":"/tmp/abs-escape","content":"x"}|}
    = "error: path escapes working directory: /tmp/abs-escape");
  check "r7.1 no absolute file created"
    (not (Sys.file_exists "/tmp/abs-escape"));
  check "r7.1 read ../ rejected"
    (dispatch "read" {|{"path":"../../etc/passwd"}|}
    = "error: path escapes working directory: ../../etc/passwd");
  check "r7.1 edit inner .. rejected"
    (dispatch "edit"
       {|{"path":"sub/../../f.txt","old_string":"a","new_string":"b"}|}
    = "error: path escapes working directory: sub/../../f.txt");
  (let missing =
     dispatch_edit dir {|{"path":"nope.txt","old_string":"a","new_string":"b"}|}
   in
   check "f6 missing file"
     (String.length missing > 6 && String.sub missing 0 6 = "error:"));
  (* the model's arguments are untrusted: every shape yields a result string *)
  check "tools non-object arguments reported"
    (dispatch "read" "[]" = "bad arguments: not a JSON object");
  check "tools unparsable arguments reported"
    (String.starts_with ~prefix:"bad arguments: " (dispatch "read" "{"));
  check "tools unknown tool reported"
    (dispatch "nope" "{}" = "unknown tool nope");
  check "tools read of a directory is an error string"
    (String.starts_with ~prefix:"error: " (dispatch "read" {|{"path":""}|}));
  check "tools write into a missing directory is an error string"
    (String.starts_with ~prefix:"error: "
       (dispatch "write" {|{"path":"no/such/dir/f","content":"x"}|}));
  check "tools write then read round-trips"
    (dispatch "write" {|{"path":"rt.txt","content":"round\ntrip"}|}
     = "wrote rt.txt"
    && dispatch "read" {|{"path":"rt.txt"}|} = "round\ntrip");
  check "tools bash reports a nonzero exit"
    (String.starts_with ~prefix:"exit error: exit status 7\n"
       (dispatch "bash" {|{"cmd":"echo out; exit 7"}|}));
  check "tools bash runs in the workdir"
    (dispatch "bash" {|{"cmd":"cat rt.txt"}|} = "round\ntrip");
  if Unix.getuid () <> 0 then (
    Unix.chmod file 0o444;
    check "f6 unwritable file is an error string"
      (String.starts_with ~prefix:"error: "
         (dispatch_edit dir
            {|{"path":"f.txt","old_string":"there","new_string":"x"}|}));
    Unix.chmod file 0o644);
  Sys.remove (Filename.concat dir "rt.txt");
  Sys.remove file;
  Unix.rmdir dir

(* ---- util: total JSON access, substring search, backoff policy ---- *)

let () =
  check "util member of a non-object is null"
    (Util.member "k" `Null = `Null
    && Util.member "k" (`List [ `Int 1 ]) = `Null
    && Util.member "k" (`Assoc [ ("k", `Int 1) ]) = `Int 1);
  check "util string_member of a non-string is empty"
    (Util.string_member "k" (`String "x") = ""
    && Util.string_member "k" (`Assoc [ ("k", `Int 1) ]) = ""
    && Util.string_member "k" (`Assoc [ ("k", `String "v") ]) = "v");
  check "util occurrences are non-overlapping, leftmost first"
    (Util.occurrences ~sub:"aa" "aaaa" = [ 0; 2 ]
    && Util.occurrences ~sub:"ab" "xabyab" = [ 1; 4 ]
    && Util.occurrences ~sub:"zz" "abc" = []
    && Util.occurrences ~sub:"" "abc" = []
    && Util.occurrences ~sub:"abcd" "abc" = []);
  (* R7.3/R7.4 policy: full jitter over min(2^attempt, 30), attempt-capped so
     a huge retry budget cannot overflow the shift *)
  let rng = Random.State.make [| 42 |] in
  let within attempt lo hi =
    List.for_all
      (fun _ ->
        let d = Util.backoff_delay rng ~attempt in
        d >= lo && d <= hi)
      (List.init 200 Fun.id)
  in
  check "util backoff attempt 0 in [0.5, 1]" (within 0 0.5 1.0);
  check "util backoff attempt 3 in [4, 8]" (within 3 4.0 8.0);
  check "util backoff attempt 5 capped at 30" (within 5 15.0 30.0);
  check "util backoff attempt 100 capped at 30" (within 100 15.0 30.0);
  check "util backoff varies"
    (let a = Util.backoff_delay rng ~attempt:4 in
     List.exists
       (fun _ -> Util.backoff_delay rng ~attempt:4 <> a)
       (List.init 20 Fun.id))

(* ---- R9: SSE chunks of unexpected shape must not crash the assembler ---- *)

let () =
  let odd =
    "data: {\"choices\":[{\"finish_reason\":null}]}\n\n\
     data: \
     {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_9\"}]},\"finish_reason\":null}]}\n\n\
     data: \
     {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}}]},\"finish_reason\":null}]}\n\n\
     data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n\
     data: {\"choices\":[],\"usage\":{\"total_tokens\":1}}\n\n\
     data: [DONE]\n\n"
  in
  check "sse odd-shaped chunks tolerated"
    (match Sse.assemble odd with
    | Ok v -> (
        let c =
          match Yojson.Safe.Util.member "choices" v with
          | `List (c :: _) -> c
          | _ -> `Null
        in
        Util.member "finish_reason" c = `String "tool_calls"
        &&
        match Util.member "tool_calls" (Util.member "message" c) with
        | `List [ tc ] ->
            Util.member "id" tc = `String "call_9"
            && Util.string_member "name" (Util.member "function" tc) = "read"
        | _ -> false)
    | Error _ -> false);
  check "sse non-object payload is a decode error, not a crash"
    (match Sse.assemble "data: [1,2]\n\ndata: [DONE]\n\n" with
    | Error e -> String.starts_with ~prefix:"decode: " e
    | Ok _ -> false)

let () =
  if !fails > 0 then (
    Printf.printf "%d FAILED\n" !fails;
    exit 1)
  else print_endline "all tests passed"
