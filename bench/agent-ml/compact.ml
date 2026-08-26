let budget = 120000
let tail_len = 6
let stub_len = 500
let marker = "[compacted: earlier turns removed]"

let stub s =
  if String.length s > stub_len then String.sub s 0 stub_len ^ "...[compacted]"
  else s

(* step 1 (UPGRADE.md §3, §7, §10 R7.2): unconditionally, for every message
   older than the final [tail_len] elements — no budget gate, no early exit,
   so the result is a deterministic function of the list alone — truncate a
   tool message's content, and each of an assistant message's tool-call
   arguments strings individually (names and call ids are never touched) *)
let truncate_old n i m =
  if i >= n - tail_len then m
  else
    match Message.role m with
    | "tool" ->
        let c = Message.content m in
        if String.length c > stub_len then Message.with_content m (stub c)
        else m
    | "assistant" -> Message.map_arguments stub m
    | _ -> m

(* step 2: drop the oldest assistant+tool turn groups after the first user
   message until under budget. A group is removable only when it lies wholly
   outside the protected tail, so no tool reply is ever orphaned from the
   assistant message that called it. *)
let drop_oldest_groups msgs =
  let arr = Array.of_list msgs in
  let n = Array.length arr in
  let removed = Array.make n false in
  let keep_from = max 0 (n - tail_len) in
  let rec first_user i =
    if i >= n || Message.role arr.(i) = "user" then i else first_user (i + 1)
  in
  let total = ref (Message.budget_bytes msgs) in
  let i = ref (first_user 0 + 1) in
  while !total > budget && !i < keep_from do
    if Message.role arr.(!i) = "assistant" then (
      let j = ref (!i + 1) in
      while !j < n && Message.role arr.(!j) = "tool" do
        incr j
      done;
      if !j <= keep_from then
        for k = !i to !j - 1 do
          removed.(k) <- true;
          total := !total - Message.measure arr.(k)
        done;
      i := !j)
    else incr i
  done;
  (* rebuild, splicing in the marker exactly once, at the first removal site *)
  let first_removal = ref true in
  let rev, _ =
    Array.to_list arr
    |> List.fold_left
         (fun (acc, k) m ->
           let acc =
             if not removed.(k) then m :: acc
             else if !first_removal then (
               first_removal := false;
               Message.make ~role:"user" ~content:marker :: acc)
             else acc
           in
           (acc, k + 1))
         ([], 0)
  in
  List.rev rev

let compact msgs =
  let n = List.length msgs in
  let msgs = List.mapi (truncate_old n) msgs in
  if Message.budget_bytes msgs <= budget then msgs else drop_oldest_groups msgs
