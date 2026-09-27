# Pi feature acceptance contract

Pi 0.87.1 at commit `f07218c4d4bbc12bef056a7058c3dd49dfe41abe` supplies the feature
baseline. These criteria apply to every native implementation individually.
Source presence is not a live pass. A feature becomes verified only when the
stated behavior is exercised and the evidence is retained for that exact build.

Use real OpenRouter endpoints for model-dependent acceptance. Do not restore
embedded fake-model/offline test branches or add a shared agent runtime. Each
language owns its conversation state, transport, tools and interaction features.
Python may orchestrate acceptance and inspect results, but must not supply the
feature being evaluated.

This is an acceptance contract and implementation backlog. It does not claim
that the missing capabilities have been built.

## Acceptance criteria

### Read, write, edit and run commands

Complete one live OpenRouter task that demonstrably invokes read, write, edit and shell; verify resulting files and command output independently.

[Pi definition](https://github.com/earendil-works/pi/blob/f07218c4d4bbc12bef056a7058c3dd49dfe41abe/packages/coding-agent/docs/how-pi-works.md#agent-loop).

### Interactive terminal

Use a terminal session for multiple prompts with shared context; verify multiline input, visible tool progress, cancellation and continued use after a completed task.

[Pi definition](https://github.com/earendil-works/pi/blob/f07218c4d4bbc12bef056a7058c3dd49dfe41abe/packages/coding-agent/docs/usage.md).

### Live answer and command output

During a live request, observe answer text before the response ends and output from a running shell command before it exits.

[Pi definition](https://github.com/earendil-works/pi/blob/f07218c4d4bbc12bef056a7058c3dd49dfe41abe/packages/coding-agent/docs/usage.md#follow-pis-work).

### Save and resume work

Save a live conversation, exit the process, resume it in a new process and complete a follow-up using the saved context; reject corrupt or incompatible session data.

[Pi definition](https://github.com/earendil-works/pi/blob/f07218c4d4bbc12bef056a7058c3dd49dfe41abe/packages/coding-agent/docs/sessions.md#continue-or-switch-sessions).

### Branch earlier work

Resume at an earlier conversation entry, produce a different continuation and verify both branches remain available without overwriting either.

[Pi definition](https://github.com/earendil-works/pi/blob/f07218c4d4bbc12bef056a7058c3dd49dfe41abe/packages/coding-agent/docs/sessions.md#choose-how-to-branch).

### Steer work and queue follow-ups

Submit guidance during an active live run and a separate follow-up; verify steering affects the next eligible turn and follow-up waits until the current run settles.

[Pi definition](https://github.com/earendil-works/pi/blob/f07218c4d4bbc12bef056a7058c3dd49dfe41abe/packages/coding-agent/docs/usage.md#change-direction).

### Summarize long context

Trigger an actual model-generated summary during a long live session, preserve recent complete tool groups and original history, then verify a follow-up can use retained facts.

[Pi definition](https://github.com/earendil-works/pi/blob/f07218c4d4bbc12bef056a7058c3dd49dfe41abe/packages/coding-agent/docs/sessions.md#manage-conversation-context).

### Load project instructions

Place distinct instructions in a parent and project directory, launch from the project and confirm the effective live request includes them in documented order; verify disabling discovery.

[Pi definition](https://github.com/earendil-works/pi/blob/f07218c4d4bbc12bef056a7058c3dd49dfe41abe/packages/coding-agent/docs/configuration.md#context-files).

### Load skills on demand

Discover a skill description, invoke it during a live task and load its full instructions only when selected; verify missing resources produce a useful error.

[Pi definition](https://github.com/earendil-works/pi/blob/f07218c4d4bbc12bef056a7058c3dd49dfe41abe/packages/coding-agent/docs/skills.md).

### Reusable prompt templates

Expand a named prompt template with arguments before a live model call; verify the effective prompt and unknown-template handling.

[Pi definition](https://github.com/earendil-works/pi/blob/f07218c4d4bbc12bef056a7058c3dd49dfe41abe/packages/coding-agent/docs/prompt-templates.md).

### Extend tools and observe events

Load a supported extension that registers a tool and event hook, invoke that tool through OpenRouter and observe its event; verify lifecycle cleanup and failure reporting.

[Pi definition](https://github.com/earendil-works/pi/blob/f07218c4d4bbc12bef056a7058c3dd49dfe41abe/packages/coding-agent/docs/extensions.md). Pi also supports UI customization. The native executable tool/hook format in [RESOURCES.md](RESOURCES.md) does not implement that UI surface or the TypeScript API.

### Customize terminal themes

Load and switch a user theme in the interactive terminal; verify visible changes and useful diagnostics for invalid theme data.

[Pi definition](https://github.com/earendil-works/pi/blob/f07218c4d4bbc12bef056a7058c3dd49dfe41abe/packages/coding-agent/docs/themes.md).

### Install reusable resource packages

Install a pinned package of supported agent resources, discover and use those resources in a live task, then remove it and verify it is no longer discovered.

[Pi definition](https://github.com/earendil-works/pi/blob/f07218c4d4bbc12bef056a7058c3dd49dfe41abe/packages/coding-agent/docs/packages.md). Native acceptance uses SHA-256-pinned local JSON resource bundles, not npm/Git resolution or Pi package.json compatibility; see [RESOURCES.md](RESOURCES.md).

### Switch models within a session

Switch between two configured OpenRouter models within one session; verify the next request changes model while retaining valid conversation history.

[Pi definition](https://github.com/earendil-works/pi/blob/f07218c4d4bbc12bef056a7058c3dd49dfe41abe/packages/coding-agent/docs/usage.md#change-the-model-or-settings).

### Run a task from scripts

Execute a noninteractive prompt against OpenRouter, capture the final answer and independently verify exit status and task outcome.

[Pi definition](https://github.com/earendil-works/pi/blob/f07218c4d4bbc12bef056a7058c3dd49dfe41abe/packages/coding-agent/docs/how-pi-works.md#interfaces).

### Consume structured run events

Consume a live run as JSONL events with clean stdout framing, incremental text/tool lifecycle events and an unambiguous settled outcome.

[Pi definition](https://github.com/earendil-works/pi/blob/f07218c4d4bbc12bef056a7058c3dd49dfe41abe/packages/coding-agent/docs/json.md).

### Control a session through RPC

Use a documented bidirectional protocol to start a live prompt, inspect session state, steer or cancel it and submit another prompt in the same process.

[Pi definition](https://github.com/earendil-works/pi/blob/f07218c4d4bbc12bef056a7058c3dd49dfe41abe/packages/coding-agent/docs/rpc.md).

### Embed through an SDK

Create an agent session from a host program in the implementation language, subscribe to events, submit a live prompt and dispose of resources through a supported public API.

[Pi definition](https://github.com/earendil-works/pi/blob/f07218c4d4bbc12bef056a7058c3dd49dfe41abe/packages/coding-agent/docs/sdk.md).

### Export session history

Export a saved live conversation to a documented portable format and confirm prompts, responses and tool results can be reconstructed without executing the export.

[Pi definition](https://github.com/earendil-works/pi/blob/f07218c4d4bbc12bef056a7058c3dd49dfe41abe/packages/coding-agent/docs/sessions.md#export-or-share-a-session).

## Implementation order

1. Project instructions and a reusable native session object. Preserve the
   current batch behavior when no project resources exist; explicitly document
   which optional resources change requests.
2. Live output, structured events and an interactive command loop. Separate
   final-answer text, diagnostics and machine-readable events.
3. Durable session storage, resume, branches and export. Preserve tool-call/result
   pairing, session identity and model settings; retain old branches and report
   incompatible or corrupt data without overwriting it.
4. Steering, follow-ups, cancellation and model changes. Define when queued input
   becomes visible and preserve consistent session state across interrupted tools.
5. Semantic context summaries. Use a live model request, preserve original history
   and recent complete tool groups, and handle summary failures explicitly.
6. Skills, templates, extensions, themes and package lifecycle. The extension
   boundary and package format must be specified before claiming Pi equivalence.
7. RPC and public SDK. Reuse the native session implementation rather than a
   separate protocol-only implementation of agent behavior.

Run the relevant live acceptance scenarios after each implemented group for each
agent. Pin the source, build, runtime, model, settings and scenario revision.
Capture outcomes, tool effects, session artifacts and usage without credentials.
Do not promote the whole agent when only one feature passed.

## Evidence states

- **Source:** implementation is visible in inspected source; live acceptance is pending.
- **Docs:** capability is documented in the pinned Pi baseline; acceptance is pending.
- **Partial:** only the stated subset is implemented.
- **Missing:** reviewed entry points and lifecycle lack the named capability.
- **Live:** all acceptance conditions have a retained passing live record.

Session logs alone do not establish resume. Network SSE alone does not establish
visible streaming. Deleting old context does not establish summarization. A
compiled tool switch is not an extension API. A startup model flag is not
in-session model switching. File access that lets a model manually read a skill
is not automatic skill discovery and loading.
