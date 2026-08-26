open Ppx_yojson_conv_lib.Yojson_conv.Primitives

type function_call = {
  name : string; [@default ""]
  arguments : string; [@default ""]
}
[@@deriving yojson] [@@yojson.allow_extra_fields]

type tool_call = {
  id : string; [@default ""]
  kind : string; [@key "type"] [@default "function"]
  fn : function_call; [@key "function"]
}
[@@deriving yojson] [@@yojson.allow_extra_fields]

type t = {
  role : string;
  content : string option; [@default None] [@yojson_drop_if Option.is_none]
  tool_calls : tool_call list option;
      [@default None] [@yojson_drop_if Option.is_none]
  tool_call_id : string option; [@default None] [@yojson_drop_if Option.is_none]
}
[@@deriving yojson] [@@yojson.allow_extra_fields]

let make ~role ~content =
  { role; content = Some content; tool_calls = None; tool_call_id = None }

let assistant ~content ~tool_calls =
  {
    role = "assistant";
    (* an empty content string is omitted from the wire, like an absent one *)
    content = (match content with Some "" -> None | c -> c);
    tool_calls;
    tool_call_id = None;
  }

let tool_result ~id ~content =
  {
    role = "tool";
    content = Some content;
    tool_calls = None;
    tool_call_id = Some id;
  }

let content m = Option.value m.content ~default:""
let tool_calls m = Option.value m.tool_calls ~default:[]

let measure m =
  let call_bytes acc tc =
    acc + String.length tc.fn.name + String.length tc.fn.arguments
  in
  String.length (content m) + List.fold_left call_bytes 0 (tool_calls m)

let budget_bytes msgs = List.fold_left (fun acc m -> acc + measure m) 0 msgs
