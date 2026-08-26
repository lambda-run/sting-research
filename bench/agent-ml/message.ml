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

let content_bytes msgs =
  List.fold_left (fun acc m -> acc + String.length (content m)) 0 msgs
