(** Chat messages, kept as raw Yojson values.

    The wire shape is the contract with the API (and with the other agents in
    the six-way conformance diff), so messages are never converted to a richer
    type — these are accessors and constructors over the JSON itself. *)

type t = Yojson.Safe.t

val string_member : string -> t -> string
(** [string_member key m] is the string at [key], or [""] when absent or not a
    string — missing wire fields read as empty rather than raising, so every
    consumer treats an absent field and an empty one alike. *)

val role : t -> string
val content : t -> string

val make : role:string -> content:string -> t
(** A plain [{role; content}] message. *)

val with_content : t -> string -> t
(** Replace the ["content"] field, preserving every other field and the field
    order. *)

val tool_calls : t -> t list
(** The ["tool_calls"] array, or [[]] when absent. *)

val measure : t -> int
(** The compaction weight of one message (UPGRADE.md §10 R7.2):
    [len content + sum over tool_calls of (len name + len arguments)]. Call ids
    are excluded. *)

val budget_bytes : t list -> int
(** Total {!measure} across messages — the quantity the compaction budget is
    measured in. *)

val map_arguments : (string -> string) -> t -> t
(** Apply [f] to each tool call's [function.arguments] string, preserving every
    other field and the field order. Messages without tool calls are returned
    unchanged. *)
