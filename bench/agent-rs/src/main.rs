//! A minimal coding agent: HTTP + tool calling + JSON, implementing the v2
//! ladder contract in bench/UPGRADE.md.
//!
//! v2 contract: bash/read/write/edit tools (F6), deterministic context
//! compaction (F5), `OPENROUTER_URL` endpoint override (§6). Wire bytes and
//! observable behavior are frozen by the cross-language conformance suite;
//! every user-visible string and limit below is part of that contract.
//!
//! §9 fleet regime: `--fleet N <fleetdir> <prompt>` runs N agents
//! concurrently in this one process (one thread per agent, workdirs
//! `<fleetdir>/a1..aN`, per-agent `exit` + `agent.log`), all sharing one
//! keep-alive connection pool to the endpoint.
//!
//! §10 streaming: `--stream` (default off) requests SSE responses and
//! reassembles the deltas into the non-streaming message shape, so the rest
//! of the agent — and the bytes of every subsequent request — is unchanged.

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::io::{self, BufRead, BufReader, Write};
use std::path::{Component, Path, PathBuf};
use std::time::{Duration, Instant};
use std::{env, fs, process::Command, thread};

const DEFAULT_URL: &str = "https://openrouter.ai/api/v1/chat/completions";
const DEFAULT_MODEL: &str = "stealth/ox-alpha";
const SYSTEM_PROMPT: &str = "You are a coding agent. Use the tools to inspect and edit files in the working directory. When the task is done, reply with a short summary and no tool call.";

/// Agent loop gives up after this many assistant turns.
const MAX_TURNS: usize = 20;
/// Retry budget per request for transient API failures.
const MAX_ATTEMPTS: u32 = 9;
/// Tool output larger than this is truncated before entering the history.
const TOOL_OUTPUT_CAP: usize = 30_000;
/// Stack size for fleet agent threads; the loop is shallow and iterative.
const AGENT_STACK: usize = 256 * 1024;

/// F5: step 2 of compaction runs while total content bytes exceed this.
const BUDGET: usize = 120_000;
/// F5: the final messages of the history that compaction never touches.
const PROTECTED_TAIL: usize = 6;
/// F5: old tool results are truncated to this many bytes (§7: unconditionally).
const COMPACTED_TOOL_BYTES: usize = 500;
/// R7.5: give up on an SSE stream when no delta advances state for this long
/// (the 180s absolute deadline still bounds a fully-silent stream).
const SSE_IDLE: Duration = Duration::from_secs(30);

/// One chat message in the OpenAI-style wire format. Deserialized from a
/// response and echoed straight back into the next request: serde emits only
/// the populated fields (an assistant reply carries `role`/`content`/`tool_calls`;
/// `tool_call_id` is `None` there and stays unserialized), so the echo-back is
/// exactly `role`/`content`/`tool_calls` as the contract requires.
#[derive(Serialize, Deserialize, Clone, Default)]
struct Msg {
    // Field order = alphabetical serialized-key order (content, role,
    // tool_call_id, tool_calls): the json!-era body went through a BTreeMap,
    // and request bytes are frozen to that layout.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    content: Option<String>,
    #[serde(default)]
    role: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    tool_call_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    tool_calls: Option<Vec<ToolCall>>,
}

#[derive(Serialize, Deserialize, Clone)]
struct ToolCall {
    // Alphabetical serialized-key order (function, id, type) — see Msg.
    function: FunctionCall,
    id: String,
    #[serde(rename = "type")]
    kind: String,
}

#[derive(Serialize, Deserialize, Clone)]
struct FunctionCall {
    // Alphabetical serialized-key order (arguments, name) — see Msg.
    arguments: String,
    name: String,
}

/// One chat-completions request body, serialized straight from borrows (no
/// intermediate `Value` clone of the history). Field order matches the
/// alphabetical key order the previous `json!`-built body serialized with, so
/// request bytes stay frozen.
#[derive(Serialize)]
struct Request<'a> {
    messages: &'a [Msg],
    model: &'a str,
    /// §10: present (as `true`) only with `--stream`; skipped otherwise so the
    /// non-streaming request bytes stay the frozen conformance baseline.
    #[serde(skip_serializing_if = "Option::is_none")]
    stream: Option<bool>,
    tools: &'a Value,
}

/// A chat-completions response — deserialized directly (non-streaming) or
/// assembled from SSE deltas. Unknown top-level fields (id, usage, …) are
/// ignored; an error object arrives as `error`.
#[derive(Deserialize)]
struct Response {
    #[serde(default)]
    choices: Vec<Choice>,
    #[serde(default)]
    error: Option<ApiError>,
}

#[derive(Deserialize)]
struct Choice {
    message: Msg,
    #[serde(default)]
    #[allow(dead_code)] // wire field; acted on only in tests
    finish_reason: Option<String>,
}

#[derive(Deserialize)]
struct ApiError {
    #[serde(default)]
    code: Option<i64>,
    #[serde(default)]
    message: Option<String>,
}

impl Response {
    /// A body-level 429 (HTTP 200 carrying `error.code == 429`) is retryable
    /// just like an HTTP 429.
    fn is_rate_limited(&self) -> bool {
        self.error.as_ref().and_then(|e| e.code) == Some(429)
    }
}

/// One streaming chunk (`data:` payload). Shares the tool-call accumulation
/// keys with [`ToolCall`] but carries partial `delta` fields.
#[derive(Deserialize)]
struct StreamChunk {
    #[serde(default)]
    choices: Vec<StreamChoice>,
    #[serde(default)]
    error: Option<ApiError>,
}

#[derive(Deserialize)]
struct StreamChoice {
    #[serde(default)]
    delta: Delta,
    #[serde(default)]
    finish_reason: Option<String>,
}

#[derive(Deserialize, Default)]
struct Delta {
    #[serde(default)]
    content: Option<String>,
    #[serde(default)]
    tool_calls: Vec<DeltaToolCall>,
}

#[derive(Deserialize)]
struct DeltaToolCall {
    #[serde(default)]
    index: u64,
    #[serde(default)]
    id: Option<String>,
    #[serde(rename = "type", default)]
    kind: Option<String>,
    #[serde(default)]
    function: DeltaFunction,
}

#[derive(Deserialize, Default)]
struct DeltaFunction {
    #[serde(default)]
    name: Option<String>,
    #[serde(default)]
    arguments: Option<String>,
}

/// Everything shared by all agents in the process: endpoint, credentials, the
/// tool schema (built once), and the pooled HTTP client.
struct Shared {
    http: ureq::Agent,
    url: String,
    key: String,
    model: String,
    tools: Value,
    /// §10: request SSE responses (`--stream`); default off.
    stream: bool,
}

/// Build one entry of the `tools` array.
// json! serializes interpolated values from a reference, so clippy flags
// `props`/`req` as not consumed; by-value keeps the call sites clean.
#[allow(clippy::needless_pass_by_value)]
fn tool(name: &str, desc: &str, props: Value, req: Value) -> Value {
    json!({"type":"function","function":{"name":name,"description":desc,
        "parameters":{"type":"object","properties":props,"required":req}}})
}

/// The four-tool schema advertised on every request. Order and every string
/// are conformance-frozen.
fn tools() -> Value {
    let s = |d: &str| json!({"type":"string","description":d});
    json!([
        tool(
            "bash",
            "Run a shell command in the working directory.",
            json!({"cmd":s("the command")}),
            json!(["cmd"])
        ),
        tool(
            "read",
            "Read a file.",
            json!({"path":s("relative path")}),
            json!(["path"])
        ),
        tool(
            "write",
            "Write a file, replacing it entirely.",
            json!({"path":s("relative path"),"content":s("full contents")}),
            json!(["path", "content"])
        ),
        tool(
            "edit",
            "Replace an exact string in a file. The old string must appear exactly once.",
            json!({"path":s("relative path"),"old_string":s("exact text to replace"),"new_string":s("replacement text")}),
            json!(["path", "old_string", "new_string"])
        ),
    ])
}

/// Truncate to at most `n` bytes without splitting a UTF-8 character.
fn trunc(s: &str, mut n: usize) -> &str {
    if s.len() <= n {
        return s;
    }
    while !s.is_char_boundary(n) {
        n -= 1;
    }
    &s[..n]
}

/// Canonical truncation shape: the first `n` bytes (UTF-8 backoff of at most
/// 3), then `marker` appended AFTER — e.g. 30000 + "...[truncated]" = 30014.
fn cap(s: String, n: usize, marker: &str) -> String {
    if s.len() <= n {
        s
    } else {
        format!("{}{marker}", trunc(&s, n))
    }
}

/// R7.1: honor the advertised "relative path" contract for the file tools —
/// reject absolute paths and any `..` component BEFORE joining, so a fleet
/// agent cannot reach a sibling's workdir (bash stays unconfined by design).
fn safe_join(cwd: &Path, path: &str) -> Result<PathBuf, String> {
    let p = Path::new(path);
    if p.is_absolute() || p.components().any(|c| matches!(c, Component::ParentDir)) {
        return Err(format!("error: path escapes working directory: {path}"));
    }
    Ok(cwd.join(p))
}

/// Execute one tool call. Every failure is reported as a string result so the
/// model can react; nothing here aborts the agent.
fn dispatch(cwd: &Path, name: &str, args_json: &str) -> String {
    let args: Value = match serde_json::from_str(args_json) {
        Ok(v) => v,
        Err(e) => return format!("bad arguments: {e}"),
    };
    let arg = |k: &str| args.get(k).and_then(Value::as_str).unwrap_or("");
    match name {
        "bash" => run_bash(cwd, arg("cmd")),
        "read" => match safe_join(cwd, arg("path")) {
            Ok(p) => fs::read_to_string(p).unwrap_or_else(|e| format!("error: {e}")),
            Err(e) => e,
        },
        "write" => match safe_join(cwd, arg("path")) {
            Ok(p) => match fs::write(p, arg("content")) {
                Ok(()) => format!("wrote {}", arg("path")),
                Err(e) => format!("error: {e}"),
            },
            Err(e) => e,
        },
        "edit" => match safe_join(cwd, arg("path")) {
            Ok(p) => edit(&p, arg("path"), arg("old_string"), arg("new_string")),
            Err(e) => e,
        },
        _ => format!("unknown tool {name}"),
    }
}

/// `bash` tool: combined stdout+stderr, prefixed with the exit status on
/// failure.
fn run_bash(cwd: &Path, cmd: &str) -> String {
    match Command::new("bash")
        .arg("-c")
        .arg(cmd)
        .current_dir(cwd)
        .output()
    {
        Ok(o) => {
            let mut s = String::from_utf8_lossy(&o.stdout).into_owned();
            s.push_str(&String::from_utf8_lossy(&o.stderr));
            if o.status.success() {
                s
            } else {
                format!("exit {}\n{s}", o.status)
            }
        }
        Err(e) => format!("error: {e}"),
    }
}

/// `edit` tool (F6): replace `old` with `new` iff `old` occurs exactly once.
/// `file` is the already-confined location; `path` is the name echoed back.
fn edit(file: &Path, path: &str, old: &str, new: &str) -> String {
    let text = match fs::read_to_string(file) {
        Ok(t) => t,
        Err(e) => return format!("error: {e}"),
    };
    match text.matches(old).count() {
        0 => "error: old_string not found".into(),
        1 => match fs::write(file, text.replacen(old, new, 1)) {
            Ok(()) => format!("edited {path}"),
            Err(e) => format!("error: {e}"),
        },
        n => format!("error: old_string is not unique ({n} matches)"),
    }
}

/// R7.2 (corrected F5 budget measure): a message's cost is its content bytes
/// PLUS the name+arguments bytes of every tool call it carries — a fat
/// `write` payload lives in the assistant's `tool_calls[].arguments` with
/// `content: None` and must not evade the budget.
fn msg_bytes(m: &Msg) -> usize {
    m.content.as_deref().map_or(0, str::len)
        + m.tool_calls.as_deref().map_or(0, |calls| {
            calls
                .iter()
                .map(|c| c.function.name.len() + c.function.arguments.len())
                .sum()
        })
}

fn history_bytes(msgs: &[Msg]) -> usize {
    msgs.iter().map(msg_bytes).sum()
}

/// F5: deterministic history compaction — a pure function of the message
/// list, applied before every request.
///
/// Step 1 unconditionally truncates, in every message older than the last
/// [`PROTECTED_TAIL`]: tool results, and (R7.2) assistant tool-call
/// `arguments` — both to 500 bytes + "...[compacted]" (§7: no budget gate,
/// no early exit). Step 2, only while [`history_bytes`] still exceeds
/// [`BUDGET`], drops the oldest (assistant, tool*) turn groups after the
/// first user message and leaves a single marker. The system message, the
/// first user message, and the last [`PROTECTED_TAIL`] messages are never
/// removed.
fn compact(mut msgs: Vec<Msg>) -> Vec<Msg> {
    let tail = msgs.len().saturating_sub(PROTECTED_TAIL);
    for m in &mut msgs[..tail] {
        if m.role == "tool" {
            if let Some(c) = m.content.take() {
                m.content = Some(cap(c, COMPACTED_TOOL_BYTES, "...[compacted]"));
            }
        }
        for call in m.tool_calls.iter_mut().flatten() {
            let args = std::mem::take(&mut call.function.arguments);
            call.function.arguments = cap(args, COMPACTED_TOOL_BYTES, "...[compacted]");
        }
    }
    if history_bytes(&msgs) <= BUDGET {
        return msgs;
    }

    // Turn groups start right after the first user message.
    let start = msgs
        .iter()
        .position(|m| m.role == "user")
        .map_or(msgs.len(), |i| i + 1);
    let mut removed = false;
    while history_bytes(&msgs) > BUDGET
        && msgs.len() > PROTECTED_TAIL
        && start < msgs.len() - PROTECTED_TAIL
    {
        // A group is one assistant message plus its trailing tool results;
        // dropping it whole keeps every tool_call_id paired.
        let mut end = start + 1;
        while end < msgs.len() && msgs[end].role == "tool" {
            end += 1;
        }
        if end > msgs.len() - PROTECTED_TAIL {
            break; // group reaches into the protected tail
        }
        msgs.drain(start..end);
        removed = true;
    }
    if removed {
        msgs.insert(
            start,
            Msg {
                role: "user".into(),
                content: Some("[compacted: earlier turns removed]".into()),
                ..Msg::default()
            },
        );
    }
    msgs
}

/// §10: accumulate a `text/event-stream` response into the same [`Response`]
/// a non-streaming call yields, so everything downstream — history,
/// compaction, tool dispatch, subsequent request bytes — is unchanged.
///
/// SSE comments (`: ...`) and blank lines are skipped; `data:` payload deltas
/// are merged (content and tool-call `arguments`/`name` appended, tool calls
/// keyed by `index`); `data: [DONE]` ends the stream. A stream that ends
/// without a `finish_reason` — the measured failure class from the n=60 runs —
/// is a decode-style error, so the caller retries it with the same backoff.
/// A mid-stream `error` event is returned as an error [`Response`], giving it
/// the same classification as a non-streaming one.
fn assemble_sse<R: BufRead>(stream: R, idle: Duration) -> Result<Response, String> {
    let mut content: Option<String> = None;
    let mut calls: BTreeMap<u64, ToolCall> = BTreeMap::new();
    let mut finish: Option<String> = None;
    let mut last_progress = Instant::now();
    for line in stream.lines() {
        // R7.5: lines that never advance state (comments, empty deltas) must
        // not hold the attempt open until the 180s wall.
        if last_progress.elapsed() > idle {
            return Err("decode: stream stalled".into());
        }
        let line = line.map_err(|e| format!("decode: {e}"))?;
        let Some(payload) = line.strip_prefix("data:") else {
            continue;
        };
        let payload = payload.trim();
        if payload == "[DONE]" {
            break;
        }
        let chunk: StreamChunk =
            serde_json::from_str(payload).map_err(|e| format!("decode: {e}"))?;
        if chunk.error.is_some() {
            // classified exactly like a non-streaming error body
            return Ok(Response {
                choices: Vec::new(),
                error: chunk.error,
            });
        }
        let Some(choice) = chunk.choices.into_iter().next() else {
            continue;
        };
        if let Some(fr) = choice.finish_reason {
            finish = Some(fr);
            last_progress = Instant::now();
        }
        if let Some(c) = choice.delta.content {
            content.get_or_insert_with(String::new).push_str(&c);
            last_progress = Instant::now();
        }
        if choice.delta.tool_calls.is_empty() {
            continue;
        }
        last_progress = Instant::now();
        for tc in choice.delta.tool_calls {
            let entry = calls.entry(tc.index).or_insert_with(|| ToolCall {
                function: FunctionCall {
                    arguments: String::new(),
                    name: String::new(),
                },
                id: String::new(),
                kind: "function".into(),
            });
            if let Some(id) = tc.id {
                entry.id = id;
            }
            if let Some(kind) = tc.kind {
                entry.kind = kind;
            }
            if let Some(name) = tc.function.name {
                entry.function.name.push_str(&name);
            }
            if let Some(args) = tc.function.arguments {
                entry.function.arguments.push_str(&args);
            }
        }
    }
    let Some(finish) = finish else {
        return Err("decode: stream ended without finish_reason".into());
    };
    let message = Msg {
        content,
        role: "assistant".into(),
        tool_call_id: None,
        tool_calls: (!calls.is_empty()).then(|| calls.into_values().collect()),
    };
    Ok(Response {
        choices: vec![Choice {
            message,
            finish_reason: Some(finish),
        }],
        error: None,
    })
}

/// The outcome of one HTTP attempt.
enum Attempt {
    Done(Response),
    Retry,
    Fatal(String),
}

/// POST `body`, retrying transient failures — transport errors, HTTP 429/5xx,
/// malformed JSON, truncated SSE streams, body-level 429 — with capped,
/// jittered exponential backoff. Returns an error message for anything
/// non-transient or an exhausted retry budget.
fn request(shared: &Shared, body: &Request, log: &mut dyn Write) -> Result<Response, String> {
    for attempt in 0..MAX_ATTEMPTS {
        match one_attempt(shared, body, log) {
            Attempt::Done(r) => return Ok(r),
            Attempt::Fatal(e) => return Err(e),
            Attempt::Retry => {}
        }
        // R7.4: no pointless sleep after the last attempt.
        if attempt + 1 < MAX_ATTEMPTS {
            thread::sleep(jittered((1_u64 << attempt.min(5)).min(30)));
        }
    }
    Err("failed: retries exhausted".into())
}

/// One request/parse round, classified into [`Attempt`]. Diagnostics for a
/// retryable failure go to `log`; the happy and fatal paths return directly.
fn one_attempt(shared: &Shared, body: &Request, log: &mut dyn Write) -> Attempt {
    let resp = match shared
        .http
        .post(&shared.url)
        .set("Authorization", &format!("Bearer {}", shared.key))
        .set("Content-Type", "application/json")
        .timeout(Duration::from_secs(180))
        .send_json(body)
    {
        Ok(resp) => resp,
        Err(ureq::Error::Status(code, resp)) if code == 429 || code >= 500 => {
            drop(resp.into_string()); // drain the body, then retry
            return Attempt::Retry;
        }
        Err(ureq::Error::Status(code, resp)) => {
            return Attempt::Fatal(format!(
                "failed: http {code}: {}",
                trunc(&resp.into_string().unwrap_or_default(), 200)
            ));
        }
        Err(e) => {
            let _ = writeln!(log, "transport: {e}");
            return Attempt::Retry;
        }
    };
    let parsed = if shared.stream {
        assemble_sse(BufReader::new(resp.into_reader()), SSE_IDLE)
    } else {
        resp.into_json::<Response>()
            .map_err(|e| format!("decode: {e}"))
    };
    match parsed {
        Ok(r) if r.is_rate_limited() => {
            let _ = writeln!(log, "api 429, retrying");
            Attempt::Retry
        }
        Ok(r) => Attempt::Done(r),
        Err(e) => {
            let _ = writeln!(log, "{e}");
            Attempt::Retry
        }
    }
}

/// R7.3: full-jitter backoff — `base/2 + rand(0..=base/2)` — so fleet agents
/// that fail together don't retry in lockstep. A tiny thread-local xorshift
/// seeded from the clock and the thread id; decorrelation, not cryptography.
fn jittered(base_secs: u64) -> Duration {
    use std::cell::Cell;
    use std::hash::{Hash, Hasher};
    thread_local! {
        static RNG: Cell<u64> = const { Cell::new(0) };
    }
    let r = RNG.with(|cell| {
        let mut x = cell.get();
        if x == 0 {
            let mut h = std::collections::hash_map::DefaultHasher::new();
            thread::current().id().hash(&mut h);
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap_or_default()
                .subsec_nanos()
                .hash(&mut h);
            x = h.finish() | 1;
        }
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        cell.set(x);
        x
    });
    let half = base_secs * 1000 / 2;
    Duration::from_millis(half + r % (half + 1))
}

/// Write the `[mem]` report line the benchmark harness scrapes. Process-wide
/// numbers; in fleet mode each agent's log gets the line for its finish time.
fn mem(log: &mut dyn Write, tag: &str) {
    if let Ok(s) = fs::read_to_string("/proc/self/smaps_rollup") {
        let get = |k: &str| -> f64 {
            s.lines()
                .find(|l| l.starts_with(k))
                .and_then(|l| l.split_whitespace().nth(1))
                .and_then(|v| v.parse::<f64>().ok())
                .unwrap_or(0.0)
                / 1024.0
        };
        let _ = writeln!(
            log,
            "[mem {tag}] RSS={:.1}M PSS={:.1}M",
            get("Rss:"),
            get("Pss:")
        );
    }
}

/// One agent's whole conversation. Final answer goes to `out`, everything
/// diagnostic to `log` (stdout/stderr in single mode, `agent.log` in fleet
/// mode). Returns the process-exit-style code for this agent.
fn run_agent(
    shared: &Shared,
    cwd: &Path,
    prompt: String,
    out: &mut dyn Write,
    log: &mut dyn Write,
) -> i32 {
    let mut msgs = vec![
        Msg {
            role: "system".into(),
            content: Some(SYSTEM_PROMPT.into()),
            ..Msg::default()
        },
        Msg {
            role: "user".into(),
            content: Some(prompt),
            ..Msg::default()
        },
    ];

    for _ in 0..MAX_TURNS {
        msgs = compact(msgs);
        let resp = match request(
            shared,
            &Request {
                messages: &msgs,
                model: &shared.model,
                stream: shared.stream.then_some(true),
                tools: &shared.tools,
            },
            log,
        ) {
            Ok(r) => r,
            Err(e) => {
                let _ = writeln!(log, "{e}");
                return 1;
            }
        };
        if let Some(err) = &resp.error {
            let _ = writeln!(log, "api error: {}", err.message.as_deref().unwrap_or(""));
            return 1;
        }
        let Some(choice) = resp.choices.into_iter().next() else {
            let _ = writeln!(log, "no choices");
            return 1;
        };
        let message = choice.message;

        // No tool calls means the model is done: echo the assistant message
        // back into history (role/content/tool_calls only), print, and stop.
        let Some(calls) = message.tool_calls.clone() else {
            let _ = writeln!(out, "{}", message.content.as_deref().unwrap_or(""));
            msgs.push(message);
            mem(log, "final");
            return 0;
        };
        msgs.push(message);
        for call in calls {
            let output = dispatch(cwd, &call.function.name, &call.function.arguments);
            let _ = writeln!(
                log,
                "· {}(...) -> {} bytes",
                call.function.name,
                output.len()
            );
            msgs.push(Msg {
                role: "tool".into(),
                content: Some(cap(output, TOOL_OUTPUT_CAP, "...[truncated]")),
                tool_call_id: Some(call.id),
                ..Msg::default()
            });
        }
    }
    let _ = writeln!(log, "turn limit");
    mem(log, "final");
    1
}

/// §9a: run `n` agents concurrently in this process, one thread each, workdirs
/// `<dir>/a1..aN`. Each agent's exit code lands in `aI/exit` and its output in
/// `aI/agent.log`. Returns 0 iff every agent returned 0.
fn run_fleet(shared: &Shared, n: usize, dir: &Path, prompt: &str) -> i32 {
    let codes: Vec<i32> = thread::scope(|s| {
        // R7.6: a failed spawn (thread exhaustion at large N) marks that slot
        // exit-1 instead of panicking — a panic here would SIGABRT the whole
        // running fleet under the release profile's panic=abort. The agent
        // body is wrapped in catch_unwind for the same reason; note honestly:
        // under panic=abort that wrapper cannot fire (any panic still aborts
        // the process) — it provides isolation only in unwinding builds, and
        // no panic reachable from untrusted input is known (see red-team §6).
        let handles: Vec<Result<_, i32>> = (1..=n)
            .map(|i| {
                let wd = dir.join(format!("a{i}"));
                let agent_wd = wd.clone();
                thread::Builder::new()
                    .name(format!("a{i}"))
                    .stack_size(AGENT_STACK)
                    .spawn_scoped(s, move || {
                        let code = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                            fleet_agent(shared, &agent_wd, prompt)
                        }))
                        .unwrap_or(1);
                        let _ = fs::write(agent_wd.join("exit"), format!("{code}\n"));
                        code
                    })
                    .map_err(|e| {
                        eprintln!("a{i}: spawn failed: {e}");
                        let _ = fs::create_dir_all(&wd);
                        let _ = fs::write(wd.join("exit"), "1\n");
                        1
                    })
            })
            .collect();
        handles
            .into_iter()
            .map(|h| h.map_or(1, |h| h.join().unwrap_or(1)))
            .collect()
    });
    mem(&mut io::stderr(), "final");
    i32::from(codes.iter().any(|&c| c != 0))
}

/// Fleet wrapper around one agent: set up its workdir and `agent.log` (both
/// answer and diagnostics go there), then run it.
fn fleet_agent(shared: &Shared, wd: &Path, prompt: &str) -> i32 {
    let log = match fs::create_dir_all(wd).and_then(|()| fs::File::create(wd.join("agent.log"))) {
        Ok(f) => f,
        Err(e) => {
            eprintln!("{}: {e}", wd.display());
            return 1;
        }
    };
    let mut out = match log.try_clone() {
        Ok(f) => f,
        Err(e) => {
            eprintln!("{}: {e}", wd.display());
            return 1;
        }
    };
    let mut log = log;
    run_agent(shared, wd, prompt.to_string(), &mut out, &mut log)
}

struct Cli {
    cwd: String,
    model: String,
    prompt: String,
    fleet: Option<usize>,
    fleet_dir: String,
    stream: bool,
}

/// `[-C dir] [-m model] [--fleet N] [--stream] <fleetdir if --fleet>
/// prompt...` — flags are recognized only before the first non-flag argument;
/// everything from there on is the prompt (after the fleet dir, in fleet
/// mode).
fn parse_cli() -> Cli {
    let mut cli = Cli {
        cwd: ".".into(),
        model: DEFAULT_MODEL.into(),
        prompt: String::new(),
        fleet: None,
        fleet_dir: String::new(),
        stream: false,
    };
    let mut args = env::args().skip(1);
    while let Some(a) = args.next() {
        match a.as_str() {
            "-C" => cli.cwd = args.next().expect("-C needs a value"),
            "-m" => cli.model = args.next().expect("-m needs a value"),
            "--fleet" => {
                cli.fleet = Some(
                    args.next()
                        .and_then(|v| v.parse().ok())
                        .expect("--fleet needs a count"),
                );
            }
            "--stream" => cli.stream = true,
            _ => {
                let mut rest = vec![a];
                rest.extend(args);
                if cli.fleet.is_some() {
                    cli.fleet_dir = rest.remove(0);
                }
                cli.prompt = rest.join(" ");
                break;
            }
        }
    }
    cli
}

fn main() {
    let cli = parse_cli();
    let key = env::var("OPENROUTER_API_KEY").expect("no OPENROUTER_API_KEY");
    let url = env::var("OPENROUTER_URL").unwrap_or_else(|_| DEFAULT_URL.into());
    // §9b: one pooled HTTP client for the whole process. h1 keep-alive: idle
    // connections are parked and reused across every agent's turns.
    let pool = cli.fleet.unwrap_or(1);
    let shared = Shared {
        http: ureq::AgentBuilder::new()
            .max_idle_connections(pool)
            .max_idle_connections_per_host(pool)
            .build(),
        url,
        key,
        model: cli.model,
        tools: tools(),
        stream: cli.stream,
    };
    let code = match cli.fleet {
        Some(n) => run_fleet(&shared, n, Path::new(&cli.fleet_dir), &cli.prompt),
        None => run_agent(
            &shared,
            Path::new(&cli.cwd),
            cli.prompt,
            &mut io::stdout(),
            &mut io::stderr(),
        ),
    };
    std::process::exit(code);
}

#[cfg(test)]
mod tests {
    use super::*;

    fn m(role: &str, content: &str) -> Msg {
        Msg {
            role: role.into(),
            content: Some(content.into()),
            ..Msg::default()
        }
    }

    fn bytes(ms: &[Msg]) -> usize {
        history_bytes(ms)
    }

    fn tail6(ms: &[Msg]) -> Vec<(String, Option<String>)> {
        ms[ms.len() - 6..]
            .iter()
            .map(|m| (m.role.clone(), m.content.clone()))
            .collect()
    }

    #[test]
    fn request_key_order_matches_frozen_wire() {
        // The json!-built body serialized via BTreeMap (alphabetical keys);
        // the borrowing Request struct must keep that exact order.
        let msgs = vec![m("system", "s")];
        let tools = tools();
        let s = serde_json::to_string(&Request {
            messages: &msgs,
            model: "x",
            stream: None,
            tools: &tools,
        })
        .unwrap();
        assert!(
            s.starts_with(r#"{"messages":[{"content":"s","role":"system"}],"model":"x","tools":"#)
        );
    }

    #[test]
    fn sse_assembles_content_stream() {
        // comments, CRLF line endings, and split content deltas
        let sse = ": OPENROUTER PROCESSING\r\n\r\n\
            data: {\"choices\":[{\"delta\":{\"role\":\"assistant\",\"content\":\"Hel\"},\"finish_reason\":null}]}\r\n\r\n\
            data: {\"choices\":[{\"delta\":{\"content\":\"lo\"},\"finish_reason\":null}]}\n\n\
            data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n\
            data: [DONE]\n\n";
        let r = assemble_sse(sse.as_bytes(), Duration::from_secs(60)).unwrap();
        let m = &r.choices[0].message;
        assert_eq!(m.content.as_deref(), Some("Hello"));
        assert_eq!(m.role, "assistant");
        assert_eq!(r.choices[0].finish_reason.as_deref(), Some("stop"));
        assert!(m.tool_calls.is_none());
    }

    #[test]
    fn sse_assembles_split_tool_call() {
        // name and arguments arrive across several deltas, keyed by index
        let sse = "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"ba\",\"arguments\":\"\"}}]},\"finish_reason\":null}]}\n\n\
            data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"sh\",\"arguments\":\"{\\\"cmd\\\":\"}}]},\"finish_reason\":null}]}\n\n\
            data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"ls\\\"}\"}}]},\"finish_reason\":null}]}\n\n\
            data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n\
            data: [DONE]\n\n";
        let r = assemble_sse(sse.as_bytes(), Duration::from_secs(60)).unwrap();
        assert_eq!(r.choices[0].finish_reason.as_deref(), Some("tool_calls"));
        // the assembled message carries typed tool calls, no Value walking
        let calls = r.choices[0].message.tool_calls.clone().unwrap();
        assert_eq!(calls.len(), 1);
        assert_eq!(calls[0].id, "call_1");
        assert_eq!(calls[0].kind, "function");
        assert_eq!(calls[0].function.name, "bash");
        assert_eq!(calls[0].function.arguments, r#"{"cmd":"ls"}"#);
    }

    #[test]
    fn sse_truncated_stream_is_retryable() {
        // mid-stream EOF, no finish_reason: the measured n=60 failure class
        let cut =
            "data: {\"choices\":[{\"delta\":{\"content\":\"par\"},\"finish_reason\":null}]}\n\n\
            data: {\"choices\":[{\"delta\":{\"content\":\"tial\"},\"fini";
        let err = assemble_sse(cut.as_bytes(), Duration::from_secs(60)).err().unwrap();
        assert!(
            err.starts_with("decode: "),
            "classified like a decode failure: {err}"
        );
        // [DONE] without a finish_reason is the same failure class
        let done_only = "data: {\"choices\":[{\"delta\":{\"content\":\"x\"},\"finish_reason\":null}]}\n\ndata: [DONE]\n\n";
        let err = assemble_sse(done_only.as_bytes(), Duration::from_secs(60)).err().unwrap();
        assert_eq!(err, "decode: stream ended without finish_reason");
    }

    #[test]
    fn sse_error_event_classified_like_error_body() {
        let sse = "data: {\"error\":{\"message\":\"rate limited\",\"code\":429}}\n\n";
        let r = assemble_sse(sse.as_bytes(), Duration::from_secs(60)).unwrap();
        assert!(r.is_rate_limited()); // request() retries this like body-429
    }

    #[test]
    fn compact_noop_under_budget() {
        let msgs = vec![
            m("system", "s"),
            m("user", "u"),
            m("tool", &"t".repeat(400)),
            m("assistant", "done"),
        ];
        let out = compact(msgs);
        assert_eq!(out.len(), 4);
        assert_eq!(
            out[2].content.as_ref().unwrap().len(),
            400,
            "small tool msgs untouched"
        );
        assert_eq!(out[3].content.as_deref(), Some("done"));
    }

    #[test]
    fn compact_step1_is_unconditional() {
        // §7: old tool outputs are truncated even when total is under budget.
        let mut msgs = vec![
            m("system", "s"),
            m("user", "u"),
            m("assistant", "a"),
            m("tool", &"x".repeat(30_000)),
        ];
        for _ in 0..3 {
            msgs.push(m("assistant", "a"));
            msgs.push(m("tool", "t"));
        }
        assert!(bytes(&msgs) <= BUDGET);
        let out = compact(msgs);
        assert_eq!(out.len(), 10);
        assert_eq!(
            out[3].content.as_ref().unwrap().len(),
            500 + "...[compacted]".len()
        );
        assert!(out[3].content.as_ref().unwrap().ends_with("...[compacted]"));
        assert!(!out
            .iter()
            .any(|m| m.content.as_deref() == Some("[compacted: earlier turns removed]")));
    }

    #[test]
    fn compact_step1_truncates_old_tool_output() {
        // 30 (assistant, tool) groups with 5KB tool outputs: 150KB > budget,
        // but truncating old tool messages alone brings it under.
        let mut msgs = vec![m("system", "sys"), m("user", "task")];
        for _ in 0..30 {
            msgs.push(m("assistant", "a"));
            msgs.push(m("tool", &"é".repeat(2500))); // multibyte: exercises boundary safety
        }
        let orig_tail = tail6(&msgs);
        let out = compact(msgs);
        assert_eq!(out.len(), 62, "step 1 must not remove messages");
        assert!(bytes(&out) <= BUDGET);
        assert_eq!(out[0].role, "system");
        assert_eq!(out[1].content.as_deref(), Some("task"));
        assert!(out[3].content.as_ref().unwrap().ends_with("...[compacted]"));
        assert!(out[3].content.as_ref().unwrap().len() <= 500 + "...[compacted]".len());
        assert_eq!(tail6(&out), orig_tail, "last 6 messages must be untouched");
        assert!(!out
            .iter()
            .any(|m| m.content.as_deref() == Some("[compacted: earlier turns removed]")));
    }

    #[test]
    fn compact_step2_drops_oldest_groups() {
        // Big assistant contents: step 1 (tool truncation) can't help, so
        // whole (assistant, tool) groups must be dropped oldest-first.
        let mut msgs = vec![m("system", "sys"), m("user", "task")];
        for i in 0..20 {
            msgs.push(m("assistant", &format!("a{i}-{}", "x".repeat(10_000))));
            msgs.push(m("tool", &format!("t{i}")));
        }
        let orig_tail = tail6(&msgs);
        let out = compact(msgs);
        assert!(bytes(&out) <= BUDGET);
        assert_eq!(out[0].role, "system");
        assert_eq!(out[1].content.as_deref(), Some("task"));
        assert_eq!(
            out[2].content.as_deref(),
            Some("[compacted: earlier turns removed]")
        );
        let markers = out
            .iter()
            .filter(|m| m.content.as_deref() == Some("[compacted: earlier turns removed]"))
            .count();
        assert_eq!(markers, 1, "marker inserted once, not per group");
        assert_eq!(tail6(&out), orig_tail, "last 6 messages must be untouched");
        // ordering preserved: surviving groups are the newest, still in order
        let firsts: Vec<&str> = out
            .iter()
            .filter(|m| m.role == "assistant")
            .map(|m| m.content.as_deref().unwrap().split('-').next().unwrap())
            .collect();
        let n = firsts.len();
        let expect: Vec<String> = (20 - n..20).map(|i| format!("a{i}")).collect();
        assert_eq!(firsts, expect);
    }

    #[test]
    fn compact_never_removes_protected_messages() {
        // Over budget but only 4 messages: everything is protected, nothing removed.
        let msgs = vec![
            m("system", "s"),
            m("user", &"u".repeat(200_000)),
            m("assistant", "a"),
            m("tool", "t"),
        ];
        let out = compact(msgs);
        assert_eq!(out.len(), 4);
        assert_eq!(out[1].content.as_ref().unwrap().len(), 200_000);
    }

    #[test]
    fn cap_appends_marker_after_n_bytes() {
        // canon: first n bytes kept, marker appended AFTER (30000 + 14 = 30014)
        assert_eq!(
            cap("x".repeat(30_000), 30_000, "...[truncated]").len(),
            30_000
        );
        assert_eq!(
            cap("x".repeat(30_001), 30_000, "...[truncated]").len(),
            30_014
        );
        assert_eq!(cap("x".repeat(501), 500, "...[compacted]").len(), 514);
        // UTF-8 backoff shortens the kept prefix by <=3, marker still appended
        let s = cap(format!("x{}", "€".repeat(10_001)), 30_000, "...[truncated]"); // 30004 bytes
        assert_eq!(s.len(), 29_998 + 14);
        assert!(s.ends_with("...[truncated]"));
    }

    #[test]
    fn file_tools_confined_to_workdir() {
        // red-team #1 (R7.1): ../ and absolute paths must be rejected with a
        // tool error before any filesystem access.
        let base = std::env::temp_dir().join(format!("minagent-confine-{}", std::process::id()));
        let wd = base.join("w");
        fs::create_dir_all(&wd).unwrap();
        let werr = dispatch(
            &wd,
            "write",
            r#"{"path":"../sib-escape","content":"corrupted"}"#,
        );
        assert_eq!(werr, "error: path escapes working directory: ../sib-escape");
        assert!(
            !base.join("sib-escape").exists(),
            "no file outside the workdir"
        );
        assert_eq!(
            dispatch(&wd, "write", r#"{"path":"/tmp/abs-escape","content":"x"}"#),
            "error: path escapes working directory: /tmp/abs-escape"
        );
        assert!(!Path::new("/tmp/abs-escape").exists());
        assert_eq!(
            dispatch(&wd, "read", r#"{"path":"../w/f.txt"}"#),
            "error: path escapes working directory: ../w/f.txt",
            "any .. component is rejected, even one that resolves inside"
        );
        assert_eq!(
            dispatch(
                &wd,
                "edit",
                r#"{"path":"/etc/hostname","old_string":"a","new_string":"b"}"#
            ),
            "error: path escapes working directory: /etc/hostname"
        );
        // the honest relative case still works end to end
        assert_eq!(
            dispatch(&wd, "write", r#"{"path":"f.txt","content":"ok"}"#),
            "wrote f.txt"
        );
        assert_eq!(dispatch(&wd, "read", r#"{"path":"f.txt"}"#), "ok");
        fs::remove_dir_all(&base).ok();
    }

    fn call_with_args(args: String) -> Msg {
        Msg {
            content: None,
            role: "assistant".into(),
            tool_call_id: None,
            tool_calls: Some(vec![ToolCall {
                function: FunctionCall {
                    arguments: args,
                    name: "write".into(),
                },
                id: "c".into(),
                kind: "function".into(),
            }]),
        }
    }

    #[test]
    fn compact_counts_and_truncates_tool_call_arguments() {
        // red-team #2 (R7.2): fat write payloads live in tool_calls[].arguments
        // with content=None; they must count toward the budget and step 1 must
        // truncate the old ones.
        let mut msgs = vec![m("system", "s"), m("user", "u")];
        for _ in 0..20 {
            msgs.push(call_with_args("x".repeat(10_000)));
            msgs.push(m("tool", "wrote out.txt"));
        }
        assert!(bytes(&msgs) > BUDGET, "arguments count toward the budget");
        let out = compact(msgs);
        assert!(bytes(&out) <= BUDGET);
        let old_args = &out[2].tool_calls.as_ref().unwrap()[0].function.arguments;
        assert_eq!(old_args.len(), 500 + "...[compacted]".len());
        assert!(old_args.ends_with("...[compacted]"));
        let tail_args = &out[out.len() - 2].tool_calls.as_ref().unwrap()[0]
            .function
            .arguments;
        assert_eq!(
            tail_args.len(),
            10_000,
            "protected-tail arguments untouched"
        );
        assert!(!out
            .iter()
            .any(|m| m.content.as_deref() == Some("[compacted: earlier turns removed]")));
    }

    #[test]
    fn compact_step2_fires_on_argument_bloat() {
        // even truncated, enough argument-bearing turns exceed the budget and
        // must trigger group drops — previously invisible to content-only math
        let mut msgs = vec![m("system", "s"), m("user", "u")];
        for _ in 0..300 {
            msgs.push(call_with_args("x".repeat(1_000)));
            msgs.push(m("tool", "ok"));
        }
        let out = compact(msgs);
        assert!(bytes(&out) <= BUDGET);
        assert_eq!(
            out[2].content.as_deref(),
            Some("[compacted: earlier turns removed]")
        );
    }

    #[test]
    fn jitter_within_full_jitter_bounds() {
        // R7.3/R7.4: base/2 + rand(0..=base/2), never zero, never above base
        for _ in 0..200 {
            let d = jittered(30);
            assert!(d >= Duration::from_millis(15_000) && d <= Duration::from_secs(30));
            let d = jittered(1);
            assert!(d >= Duration::from_millis(500) && d <= Duration::from_secs(1));
        }
    }

    /// Feeds byte chunks with a delay before each, to exercise the idle guard.
    struct SlowLines {
        chunks: Vec<(u64, &'static str)>,
        i: usize,
    }
    impl io::Read for SlowLines {
        fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
            if self.i >= self.chunks.len() {
                return Ok(0);
            }
            let (delay_ms, data) = self.chunks[self.i];
            self.i += 1;
            thread::sleep(Duration::from_millis(delay_ms));
            buf[..data.len()].copy_from_slice(data.as_bytes());
            Ok(data.len())
        }
    }

    #[test]
    fn sse_idle_guard_trips_without_progress() {
        // R7.5: comments and empty deltas do not count as progress; the guard
        // bails long before the 180s wall.
        let stalled = SlowLines {
            chunks: vec![
                (0, "data: {\"choices\":[{\"delta\":{\"content\":\"x\"},\"finish_reason\":null}]}\n\n"),
                (120, "data: {\"choices\":[{\"delta\":{},\"finish_reason\":null}]}\n\n"), // empty delta: no reset
                (120, ": keepalive\n\n"), // 240ms since last real progress
            ],
            i: 0,
        };
        let err = assemble_sse(BufReader::new(stalled), Duration::from_millis(200)).err().unwrap();
        assert_eq!(err, "decode: stream stalled");
        // real progress resets the clock: same timings, but the middle chunk
        // carries content, so the stream survives to a clean finish
        let alive = SlowLines {
            chunks: vec![
                (0, "data: {\"choices\":[{\"delta\":{\"content\":\"x\"},\"finish_reason\":null}]}\n\n"),
                (120, "data: {\"choices\":[{\"delta\":{\"content\":\"y\"},\"finish_reason\":null}]}\n\n"),
                (120, "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"),
            ],
            i: 0,
        };
        let r = assemble_sse(BufReader::new(alive), Duration::from_millis(200)).unwrap();
        assert_eq!(r.choices[0].message.content.as_deref(), Some("xy"));
    }

    #[test]
    fn edit_tool_semantics() {
        let d = std::env::temp_dir().join(format!("minagent-edit-{}", std::process::id()));
        fs::create_dir_all(&d).unwrap();
        fs::write(d.join("f.txt"), "aaa bbb aaa").unwrap();
        let args = |o: &str, n: &str| {
            format!(r#"{{"path":"f.txt","old_string":"{o}","new_string":"{n}"}}"#)
        };
        assert_eq!(
            dispatch(&d, "edit", &args("zzz", "y")),
            "error: old_string not found"
        );
        assert_eq!(
            dispatch(&d, "edit", &args("aaa", "y")),
            "error: old_string is not unique (2 matches)"
        );
        assert_eq!(dispatch(&d, "edit", &args("bbb", "yy")), "edited f.txt");
        assert_eq!(fs::read_to_string(d.join("f.txt")).unwrap(), "aaa yy aaa");
        assert!(dispatch(
            &d,
            "edit",
            r#"{"path":"nope.txt","old_string":"a","new_string":"b"}"#
        )
        .starts_with("error: "));
        fs::remove_dir_all(&d).ok();
    }
}
