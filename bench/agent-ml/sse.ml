(* accumulating state for one tool call, keyed by the delta [index] *)
type call = {
  mutable id : string;
  mutable kind : string;
  name : Buffer.t;
  args : Buffer.t;
}

exception Stop
exception Bad of string

let assemble raw =
  let content = Buffer.create 256 in
  let has_content = ref false in
  let calls : (int, call) Hashtbl.t = Hashtbl.create 4 in
  let finish = ref None in
  let error_body = ref None in
  let feed_call tc =
    let index =
      match Yojson.Safe.Util.member "index" tc with `Int i -> i | _ -> 0
    in
    let entry =
      match Hashtbl.find_opt calls index with
      | Some e -> e
      | None ->
          let e =
            {
              id = "";
              kind = "function";
              name = Buffer.create 16;
              args = Buffer.create 64;
            }
          in
          Hashtbl.add calls index e;
          e
    in
    (match Yojson.Safe.Util.member "id" tc with
    | `String s -> entry.id <- s
    | _ -> ());
    (match Yojson.Safe.Util.member "type" tc with
    | `String s -> entry.kind <- s
    | _ -> ());
    let fn = Yojson.Safe.Util.member "function" tc in
    (match Yojson.Safe.Util.member "name" fn with
    | `String s -> Buffer.add_string entry.name s
    | _ -> ());
    match Yojson.Safe.Util.member "arguments" fn with
    | `String s -> Buffer.add_string entry.args s
    | _ -> ()
  in
  let feed_line line =
    (* CRLF-tolerant; only data: lines matter — SSE comments (": ...") and
       blank keepalive lines are skipped *)
    let line =
      if String.length line > 0 && line.[String.length line - 1] = '\r' then
        String.sub line 0 (String.length line - 1)
      else line
    in
    match
      if String.starts_with ~prefix:"data:" line then
        Some (String.trim (String.sub line 5 (String.length line - 5)))
      else None
    with
    | None -> ()
    | Some "[DONE]" -> raise Stop
    | Some payload -> (
        match Yojson.Safe.from_string payload with
        | exception Yojson.Json_error e -> raise (Bad ("decode: " ^ e))
        | chunk when Yojson.Safe.Util.member "error" chunk <> `Null ->
            (* classified exactly like a non-streaming error body *)
            error_body := Some chunk;
            raise Stop
        | chunk -> (
            let choice =
              match Yojson.Safe.Util.member "choices" chunk with
              | `List (c :: _) -> c
              | _ -> `Null
            in
            (match Yojson.Safe.Util.member "finish_reason" choice with
            | `String f -> finish := Some f
            | _ -> ());
            let delta = Yojson.Safe.Util.member "delta" choice in
            (match Yojson.Safe.Util.member "content" delta with
            | `String c ->
                has_content := true;
                Buffer.add_string content c
            | _ -> ());
            match Yojson.Safe.Util.member "tool_calls" delta with
            | `List tcs -> List.iter feed_call tcs
            | _ -> ()))
  in
  let finalize () =
    match !error_body with
    | Some body -> Ok body
    | None -> (
        match !finish with
        | None -> Error "decode: stream ended without finish_reason"
        | Some finish ->
            let tool_calls =
              Hashtbl.fold (fun k v acc -> (k, v) :: acc) calls []
              |> List.sort (fun (a, _) (b, _) -> compare a b)
              |> List.map (fun (_, c) ->
                  `Assoc
                    [
                      ("id", `String c.id);
                      ("type", `String c.kind);
                      ( "function",
                        `Assoc
                          [
                            ("name", `String (Buffer.contents c.name));
                            ("arguments", `String (Buffer.contents c.args));
                          ] );
                    ])
            in
            let message =
              `Assoc
                (("role", `String "assistant")
                 ::
                 (if !has_content then
                    [ ("content", `String (Buffer.contents content)) ]
                  else [])
                @
                if tool_calls = [] then []
                else [ ("tool_calls", `List tool_calls) ])
            in
            Ok
              (`Assoc
                 [
                   ( "choices",
                     `List
                       [
                         `Assoc
                           [
                             ("finish_reason", `String finish);
                             ("message", message);
                           ];
                       ] );
                 ]))
  in
  match List.iter feed_line (String.split_on_char '\n' raw) with
  | exception Bad e -> Error e
  | exception Stop -> finalize ()
  | () -> finalize ()
