(** Small file, string, JSON and timing helpers shared across the agent. *)

val read_file : string -> string
(** Read a whole file. Works on procfs files, whose reported length is 0. Raises
    [Sys_error] if the file cannot be opened. *)

val write_file : string -> string -> unit
(** [write_file path content] replaces [path] with [content]. Raises [Sys_error]
    on failure. *)

val truncate : max:int -> string -> string
(** Cap a string at [max] bytes, appending ["...[truncated]"] when cut. *)

val occurrences : sub:string -> string -> int list
(** Start offsets of the non-overlapping occurrences of [sub] in the string,
    leftmost first. An empty [sub] has no occurrences. *)

val member : string -> Yojson.Safe.t -> Yojson.Safe.t
(** The value at [key] in a JSON object, [`Null] when the key is absent or the
    value is not an object at all. Total, unlike [Yojson.Safe.Util.member],
    which raises on a non-object — wire data is never trusted to have the shape
    we expect. *)

val string_member : string -> Yojson.Safe.t -> string
(** The string at [key], or [""] when absent or not a string — missing wire
    fields read as empty rather than raising. *)

val backoff_delay : Random.State.t -> attempt:int -> float
(** Seconds to wait after failed attempt number [attempt] (from 0), per
    UPGRADE.md §10 R7.3: full jitter over a capped exponential base,
    [base/2 + rand(0..base/2)] with [base = min(2^attempt, 30)], so agents that
    fail together do not retry in lockstep. [rng] should be per agent. *)
