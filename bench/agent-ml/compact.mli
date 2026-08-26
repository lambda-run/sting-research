(** F5: deterministic context compaction (UPGRADE.md §3, §7 and §10 R7.2).

    A pure function of the message list — no clock, no API calls — so every
    language's agent produces byte-identical histories from the same input.

    Step 1 always runs on every message older than the final six list elements:
    a tool message's content is cut to its first 500 bytes plus
    ["...[compacted]"], and so is each of an assistant message's tool-call
    arguments strings, individually (call names and ids are never touched). Step
    2 runs only while {!Message.budget_bytes} still exceeds {!budget}: the
    oldest assistant+tool turn groups after the first user message are removed,
    replaced by a single ["[compacted: earlier turns removed]"] user message.
    The system message, the first user message, and the final six messages are
    never removed. *)

val budget : int
(** Byte budget ({!Message.budget_bytes}) a request history is compacted toward
    (120000). *)

val compact : Message.t list -> Message.t list
