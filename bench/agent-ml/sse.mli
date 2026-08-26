(** R9: assemble a text/event-stream response body into the exact non-streaming
    response shape, so history, compaction, dispatch and the next request's
    bytes are unchanged by [--stream].

    [data:] payload deltas are merged — content appended, tool calls keyed by
    delta [index] with [name]/[arguments] concatenated across chunks; SSE
    comments and blank keepalive lines are skipped; CRLF is tolerated;
    [data: [DONE]] ends the stream. A mid-stream [error] event is returned as
    [Ok] with that error body, giving it the same classification as a
    non-streaming one. A stream that ends without a [finish_reason] — including
    a mid-JSON cut and [DONE] with no finish — is a ["decode: ..."] error, which
    the caller retries with the same backoff.

    Mirrors [assemble_sse] in agent-rs, the reference. *)

val assemble : string -> (Yojson.Safe.t, string) result
