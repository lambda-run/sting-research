(** Chat messages as typed records.

    The wire model is exactly the fields the contract names — role, content,
    tool_calls, tool_call_id — so deserializing drops unknown fields and
    re-serializing emits only what we understood. [content] distinguishes
    absent/null (None) from present text; optional fields are omitted from the
    wire when [None]. *)

type function_call = { name : string; arguments : string }
type tool_call = { id : string; kind : string; fn : function_call }

type t = {
  role : string;
  content : string option;
  tool_calls : tool_call list option;
  tool_call_id : string option;
}

val yojson_of_t : t -> Yojson.Safe.t

val t_of_yojson : Yojson.Safe.t -> t
(** Lenient on the wire's side: missing optional fields and explicit nulls both
    read as [None]; unknown fields are ignored. Raises on a value that does not
    fit the record at all. *)

val make : role:string -> content:string -> t
(** A plain role+content message. *)

val assistant : content:string option -> tool_calls:tool_call list option -> t
(** The echo-back message: role "assistant" plus exactly the reply's content and
    tool calls. [Some ""] content is normalized to [None]. *)

val tool_result : id:string -> content:string -> t
(** A tool-role message answering the call with [id]. *)

val content : t -> string
(** The content text, [""] when absent. *)

val tool_calls : t -> tool_call list
(** The tool calls, [[]] when absent. *)

val measure : t -> int
(** The compaction weight of one message (UPGRADE.md §10 R7.2):
    [len content + sum over tool_calls of (len name + len arguments)]. Call ids
    are excluded. *)

val budget_bytes : t list -> int
(** Total {!measure} across messages — the quantity the compaction budget is
    measured in. *)
