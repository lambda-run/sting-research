(* pure/testable core: tool dispatch (F6 edit included) and F5 compaction *)

let ( // ) = Filename.concat
let budget = 120000

let trunc_s n s = if String.length s > n then String.sub s 0 n ^ "...[truncated]" else s
let str = function `String s -> s | _ -> ""
let member = Yojson.Safe.Util.member
let role m = str (member "role" m)
let content m = str (member "content" m)

let read_file path =
  (* chunked read: in_channel_length lies (0) for procfs files *)
  let ic = open_in_bin path in
  Fun.protect ~finally:(fun () -> close_in_noerr ic) (fun () ->
      let buf = Buffer.create 4096 and chunk = Bytes.create 65536 in
      let rec slurp () =
        let n = input ic chunk 0 (Bytes.length chunk) in
        if n > 0 then (Buffer.add_subbytes buf chunk 0 n; slurp ())
      in
      slurp (); Buffer.contents buf)

let write_file path content =
  let oc = open_out_bin path in
  Fun.protect ~finally:(fun () -> close_out_noerr oc) (fun () -> output_string oc content)

(* F6: replace an exact, unique occurrence of old_s in cwd/path *)
let edit cwd path old_s new_s =
  match read_file (cwd // path) with
  | exception Sys_error e -> "error: " ^ e
  | s ->
      let m = String.length old_s and hits = ref [] and i = ref 0 in
      while m > 0 && !i + m <= String.length s do
        if String.sub s !i m = old_s then (hits := !i :: !hits; i := !i + m) else incr i
      done;
      (match !hits with
      | [] -> "error: old_string not found"
      | [ p ] ->
          write_file (cwd // path)
            (String.sub s 0 p ^ new_s ^ String.sub s (p + m) (String.length s - p - m));
          "edited " ^ path
      | l -> Printf.sprintf "error: old_string is not unique (%d matches)" (List.length l))

let dispatch cwd name args_json =
  match Yojson.Safe.from_string args_json with
  | exception Yojson.Json_error e -> "bad arguments: " ^ e
  | args -> (
      let arg k = str (member k args) in
      match name with
      | "bash" ->
          (* run under bash with cwd set; capture stdout+stderr combined *)
          let ic =
            Unix.open_process_in
              (Printf.sprintf "cd %s && exec bash -c %s 2>&1" (Filename.quote cwd)
                 (Filename.quote (arg "cmd")))
          in
          let buf = Buffer.create 4096 and chunk = Bytes.create 65536 in
          let rec slurp () =
            let n = input ic chunk 0 (Bytes.length chunk) in
            if n > 0 then (Buffer.add_subbytes buf chunk 0 n; slurp ())
          in
          slurp ();
          let out = Buffer.contents buf in
          (match Unix.close_process_in ic with
          | Unix.WEXITED 0 -> out
          | Unix.WEXITED n -> Printf.sprintf "exit error: exit status %d\n%s" n out
          | Unix.WSIGNALED n | Unix.WSTOPPED n -> Printf.sprintf "exit error: signal %d\n%s" n out)
      | "read" -> ( try read_file (cwd // arg "path") with Sys_error e -> "error: " ^ e)
      | "write" -> (
          try write_file (cwd // arg "path") (arg "content"); "wrote " ^ arg "path"
          with Sys_error e -> "error: " ^ e)
      | "edit" -> edit cwd (arg "path") (arg "old_string") (arg "new_string")
      | _ -> "unknown tool " ^ name)

(* F5: deterministic compaction — pure function of the message list *)
let bytes_of msgs = List.fold_left (fun a m -> a + String.length (content m)) 0 msgs

let with_content m c =
  match m with
  | `Assoc kvs -> `Assoc (List.map (fun (k, v) -> (k, if k = "content" then `String c else v)) kvs)
  | m -> m

let compact msgs =
  let n = List.length msgs in
  (* step 1 (UPGRADE.md §7): unconditionally truncate tool outputs older than
     the last 6 messages — no budget gate, no early exit *)
  let msgs =
    List.mapi
      (fun i m ->
        let c = content m in
        if i < n - 6 && role m = "tool" && String.length c > 500 then
          with_content m (String.sub c 0 500 ^ "...[compacted]")
        else m)
      msgs
  in
  if bytes_of msgs <= budget then msgs
  else begin
      (* step 2: drop oldest assistant+tool groups after the first user
         message, wholly outside the protected last-6 tail *)
      let arr = Array.of_list msgs in
      let removed = Array.make n false in
      let keep_from = max 0 (n - 6) in
      let rec find_user i = if i >= n || role arr.(i) = "user" then i else find_user (i + 1) in
      let total = ref (bytes_of msgs) and i = ref (find_user 0 + 1) in
      while !total > budget && !i < keep_from do
        if role arr.(!i) = "assistant" then begin
          let j = ref (!i + 1) in
          while !j < n && role arr.(!j) = "tool" do incr j done;
          if !j <= keep_from then
            for k = !i to !j - 1 do
              removed.(k) <- true;
              total := !total - String.length (content arr.(k))
            done;
          i := !j
        end
        else incr i
      done;
      let out = ref [] and marked = ref false in
      Array.iteri
        (fun k m ->
          if not removed.(k) then out := m :: !out
          else if not !marked then begin
            marked := true;
            out :=
              `Assoc [ ("role", `String "user"); ("content", `String "[compacted: earlier turns removed]") ]
              :: !out
          end)
        arr;
      List.rev !out
  end
