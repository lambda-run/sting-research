(** Small file and string helpers shared across the agent. *)

val read_file : string -> string
(** Read a whole file. Works on procfs files, whose reported length is 0. Raises
    [Sys_error] if the file cannot be opened. *)

val write_file : string -> string -> unit
(** [write_file path content] replaces [path] with [content]. Raises [Sys_error]
    on failure. *)

val truncate : max:int -> string -> string
(** Cap a string at [max] bytes, appending ["...[truncated]"] when cut. *)

val string_member : string -> Yojson.Safe.t -> string
(** The string at [key] in a JSON object, or [""] when absent or not a string —
    missing wire fields read as empty rather than raising. *)
