(** F5: deterministic context compaction (UPGRADE.md §3 and §7).

    A pure function of the message list — no clock, no API calls — so every
    language's agent produces byte-identical histories from the same input.

    Step 1 always runs: the content of every tool message older than the final
    six list elements is cut to its first 500 bytes plus ["...[compacted]"].
    Step 2 runs only while the total content bytes still exceed {!budget}: the
    oldest assistant+tool turn groups after the first user message are removed,
    replaced by a single ["[compacted: earlier turns removed]"] user message.
    The system message, the first user message, and the final six messages are
    never removed. *)

val budget : int
(** Content-byte budget a request history is compacted toward (120000). *)

val compact : Message.t list -> Message.t list
