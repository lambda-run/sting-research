(** Chat messages, kept as raw Yojson values.

    The wire shape is the contract with the API (and with the other agents in
    the six-way conformance diff), so messages are never converted to a richer
    type — these are accessors and constructors over the JSON itself. *)

type t = Yojson.Safe.t

val string_member : string -> t -> string
(** [string_member key m] is the string at [key], or [""] when absent or not
    a string — mirroring Go's zero-value decoding. *)

val role : t -> string
val content : t -> string

val make : role:string -> content:string -> t
(** A plain [{role; content}] message. *)

val with_content : t -> string -> t
(** Replace the ["content"] field, preserving every other field and the
    field order. *)

val content_bytes : t list -> int
(** Total [content] bytes across messages — the quantity the compaction
    budget is measured in. *)
