(* offline tests for F5 compaction and F6 edit — no network *)
open Lib

let fails = ref 0

let check name cond =
  if cond then Printf.printf "ok   %s\n" name
  else (incr fails; Printf.printf "FAIL %s\n" name)

let msg r c = `Assoc [ ("role", `String r); ("content", `String c) ]
let tmsg id c = `Assoc [ ("role", `String "tool"); ("tool_call_id", `String id); ("content", `String c) ]
let last n l = List.filteri (fun i _ -> i >= List.length l - n) l

(* ---- F5 ---- *)

let () =
  (* under budget: no old tool messages -> unchanged *)
  let small = [ msg "system" "sys"; msg "user" "hi"; msg "assistant" "done" ] in
  check "f5 under-budget unchanged" (compact small = small);

  (* §7: step 1 runs unconditionally, even when total is under budget *)
  let old_tool = tmsg "0" (String.make 5000 'z') in
  let under =
    msg "system" "sys" :: msg "user" "hi" :: msg "assistant" "a" :: old_tool
    :: List.concat (List.init 3 (fun i -> [ msg "assistant" (string_of_int i); tmsg (string_of_int i) "ok" ]))
  in
  let under' = compact under in
  check "f5 §7 step1 unconditional"
    (bytes_of under < budget
     && content (List.nth under' 3) = String.make 500 'z' ^ "...[compacted]"
     && List.length under' = List.length under
     && last 6 under' = last 6 under);

  (* step 1 only: old tool outputs truncated, nothing removed *)
  let big = String.make 20000 'x' in
  let hist =
    msg "system" "sys" :: msg "user" "task"
    :: List.concat (List.init 12 (fun i -> [ msg "assistant" (Printf.sprintf "call %d" i); tmsg (string_of_int i) big ]))
  in
  let out = compact hist in
  check "f5 step1 budget respected" (bytes_of out <= budget);
  check "f5 step1 nothing removed" (List.length out = List.length hist);
  check "f5 step1 system+first-user intact" (List.nth out 0 = msg "system" "sys" && List.nth out 1 = msg "user" "task");
  check "f5 step1 last 6 intact" (last 6 out = last 6 hist);
  check "f5 step1 old tools compacted"
    (List.for_all
       (fun m ->
         role m <> "tool"
         || String.length (content m) <= 514
            && Filename.check_suffix (content m) "...[compacted]")
       (List.filteri (fun i _ -> i < List.length out - 6) out));

  (* step 2: enough old groups that 500-byte stubs still blow the budget *)
  let huge = String.make 30000 'y' in
  let hist2 =
    msg "system" "sys" :: msg "user" "task"
    :: List.concat (List.init 100 (fun i -> [ msg "assistant" (Printf.sprintf "call %03d" i); tmsg (string_of_int i) huge ]))
  in
  let out2 = compact hist2 in
  let marker = msg "user" "[compacted: earlier turns removed]" in
  check "f5 step2 budget respected" (bytes_of out2 <= budget);
  check "f5 step2 system+first-user intact" (List.nth out2 0 = msg "system" "sys" && List.nth out2 1 = msg "user" "task");
  check "f5 step2 last 6 intact" (last 6 out2 = last 6 hist2);
  check "f5 step2 exactly one marker" (List.length (List.filter (( = ) marker) out2) = 1);
  check "f5 step2 marker right after first user" (List.nth out2 2 = marker);
  check "f5 step2 groups removed" (List.length out2 < List.length hist2);
  (let calls =
     List.filter_map (fun m -> if role m = "assistant" then Some (content m) else None) out2
   in
   check "f5 step2 ordering preserved" (calls = List.sort_uniq compare calls && calls <> []));
  check "f5 pure (same input, same output)" (compact hist2 = out2)

(* ---- F6 ---- *)

let () =
  let dir = Filename.temp_file "minml" "" in
  Sys.remove dir; Unix.mkdir dir 0o755;
  write_file (Filename.concat dir "f.txt") "hello world hello";
  check "f6 unique replace" (dispatch dir "edit" {|{"path":"f.txt","old_string":"world","new_string":"there"}|} = "edited f.txt");
  check "f6 file rewritten" (read_file (Filename.concat dir "f.txt") = "hello there hello");
  check "f6 not unique" (dispatch dir "edit" {|{"path":"f.txt","old_string":"hello","new_string":"x"}|} = "error: old_string is not unique (2 matches)");
  check "f6 not found" (dispatch dir "edit" {|{"path":"f.txt","old_string":"absent","new_string":"x"}|} = "error: old_string not found");
  check "f6 file unchanged on error" (read_file (Filename.concat dir "f.txt") = "hello there hello");
  check "f6 missing file" (String.length (dispatch dir "edit" {|{"path":"nope.txt","old_string":"a","new_string":"b"}|}) > 6
                           && String.sub (dispatch dir "edit" {|{"path":"nope.txt","old_string":"a","new_string":"b"}|}) 0 6 = "error:");
  Sys.remove (Filename.concat dir "f.txt"); Unix.rmdir dir

let () = if !fails > 0 then (Printf.printf "%d FAILED\n" !fails; exit 1) else print_endline "all tests passed"
