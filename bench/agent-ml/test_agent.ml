(* offline tests for F5 compaction and F6 edit — no network *)
open Agent

let fails = ref 0

let check name cond =
  if cond then Printf.printf "ok   %s\n" name
  else (
    incr fails;
    Printf.printf "FAIL %s\n" name)

let msg r c = Message.make ~role:r ~content:c

let tmsg id c : Message.t =
  `Assoc
    [
      ("role", `String "tool");
      ("tool_call_id", `String id);
      ("content", `String c);
    ]

let amsg_calls c calls : Message.t =
  `Assoc
    (("role", `String "assistant")
     :: (if c <> "" then [ ("content", `String c) ] else [])
    @ [
        ( "tool_calls",
          `List
            (List.map
               (fun (id, name, args) ->
                 `Assoc
                   [
                     ("id", `String id);
                     ("type", `String "function");
                     ( "function",
                       `Assoc
                         [ ("name", `String name); ("arguments", `String args) ]
                     );
                   ])
               calls) );
      ])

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
         Message.role m <> "tool"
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
         if Message.role m = "assistant" then Some (Message.content m) else None)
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
  Sys.remove file;
  Unix.rmdir dir

let () =
  if !fails > 0 then (
    Printf.printf "%d FAILED\n" !fails;
    exit 1)
  else print_endline "all tests passed"
