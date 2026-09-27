# Native feature expansion — September 26, 2026

All eleven agents remain in the main comparison. Feature development currently
focuses on Rust, Go, C and Zen; the other language implementations remain visible
with their existing evidence and capability gaps.

This campaign verifies four additional capabilities in each focused native agent:

- **Branches:** inspect indexed history, create a separate snapshot at an earlier
  settled assistant response, resume a different continuation, and preserve the
  original conversation. Existing targets and invalid boundaries are rejected.
- **Prompt templates:** expand project `.pi/prompts/NAME.md` files with quoted
  arguments and `$1`–`$9`, `$@`, `$ARGUMENTS` through `/template NAME [ARGS]`.
- **Project skills:** advertise descriptions without loading instruction bodies
  into context; `/skill:NAME [request]` loads selected instructions. Manual-only
  skills remain callable but stay out of the automatic catalog.
- **Semantic summaries:** `/compact` makes a real, tool-free model request after
  three completed turns. It preserves original messages, keeps the latest two
  turns in subsequent requests, and persists summary metadata for resume.

These features let a user revisit an earlier approach, reuse project workflows
and continue longer conversations. They close specific gaps exposed by Pi's
feature checklist. Each language owns its implementation; the harness observes
and verifies behavior and does not supply a shared agent runtime.

## Results

All four builds passed **42 checks each: 168/168**, across **91 real OpenRouter
requests**. The campaign includes the previous foundation checks plus new feature
checks and local rejection checks on live-created snapshots. This is a bounded
acceptance campaign, not a reliability estimate or performance benchmark.

| Agent | Checks passed | API requests | Executable bytes |
|---|---:|---:|---:|
| Rust | 42/42 | 23 | 1,926,512 |
| Go | 42/42 | 23 | 6,996,231 |
| C | 42/42 | 22 | 60,376 |
| Zen | 42/42 | 23 | 264,328 |

Executable sizes cover these Linux artifacts only. They exclude libraries, shell
and task tools, certificates and Zen's documented coreutils requirements. Go now
requires Go 1.24 or newer to build its rooted resource-file access. Old runtime
and deployment measurements remain tied to their older artifact hashes.

[Summary](summary.json) · [Build manifest hashes](build-manifests.json)

Each agent directory retains results, source/artifact/harness hashes, the harness
revision, requests, timing chunks, stdout/stderr, safe fixtures and session JSON.
Raw `live_text` SSE responses are retained for streaming diagnosis. Request
observation records omit authorization headers; fixtures use generated, non-secret
identifiers. Snapshot messages and summaries reconstruct the accepted workflows.

## Reproduce

Build the four agents using their READMEs, then run from the repository root:

```sh
python3 bench/tools/feature_live.py --extended --agents rust go c zen --output bench/runs/feature-expansion
```

Set `OPENROUTER_API_KEY`; the ignored local `.env.openrouter` overrides an inherited
key when present. The main model ID is `stealth/space-bunny-alpha`; model switching
uses `openai/gpt-4.1-mini`, both through OpenRouter. The first ID is an alias and
does not establish its underlying serving model. The relay forwards requests and
responses unchanged. Prompts/schemas remain native, so these are feature checks,
not measurements of language overhead under matched model behavior.

## Development findings retained

Earlier `2026-09-26-native-resources` and `2026-09-26-native-context` campaigns are
retained rather than replaced. Rust's resource campaign produced an empty visible
answer despite a completed SSE response; the old raw response was not retained,
so its cause is unresolved. Rust now rejects an empty completed response instead
of silently succeeding, and the final campaign captures raw text streams.

An earlier Rust history check expected a space rather than the implementation's
colon after an index; the harness now accepts either documented format. An earlier
Zen conversation check failed when the model refused to repeat a token described
as private. The final fixture correctly identifies its generated value as a
non-secret fixture identifier. The refusal remains in the earlier stdout artifact;
no model response was fabricated or replaced.

## Scope and remaining work

Eleven feature criteria now have live evidence for each focused agent. That does
not establish full Pi compatibility. Branches are independent files, without Pi's
tree UI. Resource discovery is scoped to conventional directories in the current
project; global/package discovery, recursive layouts, reload and the full Pi
prompt-template syntax remain absent. Summaries require an explicit `/compact`;
there is no automatic threshold trigger. Rust and Go retain documented tool-output
caps. Short context scenarios do not establish arbitrary-length reliability.

Interactive chat remains Partial. Active-turn cancellation, steering/followups,
extensions, themes, resource packages, structured run events, session RPC and a
supported embedding SDK still need implementation. Read-only design work identified
that immediate cancellation in Rust and Zen needs native transport/process changes;
adding a command without interrupting the underlying work would not satisfy it.

Agents execute shell commands with host permissions. Session validation and
resource path checks are not an execution sandbox. Provider failures and failures
before snapshot publication preserve the previous summary; a failure after atomic
publication can leave durability uncertain. Saving does not undo tool side effects
or provide exactly-once execution.
