let budget = 120000
let tail_len = 6
let stub_len = 500
let marker = "[compacted: earlier turns removed]"

let stub s =
  if String.length s > stub_len then String.sub s 0 stub_len ^ "...[compacted]"
  else s

let stub_arguments (tc : Message.tool_call) =
  { tc with fn = { tc.fn with arguments = stub tc.fn.arguments } }

(* step 1 (UPGRADE.md §3, §7, §10 R7.2): unconditionally, for every message
   older than the final [tail_len] elements — no budget gate, no early exit,
   so the result is a deterministic function of the list alone — truncate a
   tool message's content, and each of an assistant message's tool-call
   arguments strings individually (names and call ids are never touched) *)
let truncate_old n i (m : Message.t) =
  if i >= n - tail_len then m
  else
    match m.role with
    | "tool" -> { m with content = Option.map stub m.content }
    | "assistant" ->
        {
          m with
          tool_calls = Option.map (List.map stub_arguments) m.tool_calls;
        }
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
    if i >= n || arr.(i).Message.role = "user" then i else first_user (i + 1)
  in
  let total = ref (Message.budget_bytes msgs) in
  let i = ref (first_user 0 + 1) in
  while !total > budget && !i < keep_from do
    if arr.(!i).Message.role = "assistant" then (
      let j = ref (!i + 1) in
      while !j < n && arr.(!j).Message.role = "tool" do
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
  let keep k m =
    if not removed.(k) then Some m
    else if !first_removal then (
      first_removal := false;
      Some (Message.make ~role:"user" ~content:marker))
    else None
  in
  Array.to_list arr |> List.mapi keep |> List.filter_map Fun.id

let compact msgs =
  let n = List.length msgs in
  let msgs = List.mapi (truncate_old n) msgs in
  if Message.budget_bytes msgs <= budget then msgs else drop_oldest_groups msgs
