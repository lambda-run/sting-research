type t = Yojson.Safe.t

let string_member key m =
  match Yojson.Safe.Util.member key m with `String s -> s | _ -> ""

let role m = string_member "role" m
let content m = string_member "content" m

let make ~role ~content : t =
  `Assoc [ ("role", `String role); ("content", `String content) ]

let with_content m content : t =
  match m with
  | `Assoc fields ->
      `Assoc
        (List.map
           (fun (k, v) -> (k, if k = "content" then `String content else v))
           fields)
  | m -> m

let tool_calls m =
  match Yojson.Safe.Util.member "tool_calls" m with `List l -> l | _ -> []

let measure m =
  let call_bytes tc =
    let fn = Yojson.Safe.Util.member "function" tc in
    String.length (string_member "name" fn)
    + String.length (string_member "arguments" fn)
  in
  String.length (content m)
  + List.fold_left (fun acc tc -> acc + call_bytes tc) 0 (tool_calls m)

let budget_bytes msgs = List.fold_left (fun acc m -> acc + measure m) 0 msgs

let map_arguments f m =
  let map_fields g = List.map (fun (k, v) -> (k, g k v)) in
  match m with
  | `Assoc fields ->
      `Assoc
        (fields
        |> map_fields (fun k v ->
            match (k, v) with
            | "tool_calls", `List tcs ->
                `List
                  (List.map
                     (function
                       | `Assoc call_fields ->
                           `Assoc
                             (call_fields
                             |> map_fields (fun ck cv ->
                                 match (ck, cv) with
                                 | "function", `Assoc fn_fields ->
                                     `Assoc
                                       (fn_fields
                                       |> map_fields (fun fk fv ->
                                           match (fk, fv) with
                                           | "arguments", `String s ->
                                               `String (f s)
                                           | _ -> fv))
                                 | _ -> cv))
                       | tc -> tc)
                     tcs)
            | _ -> v))
  | m -> m
