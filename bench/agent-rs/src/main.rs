//! A minimal coding agent: HTTP + tool calling + JSON, a port of agent-go.
//!
//! v2 contract: bash/read/write/edit tools (F6), deterministic context
//! compaction (F5), `OPENROUTER_URL` endpoint override (§6). Wire bytes and
//! observable behavior are frozen by the cross-language conformance suite;
//! every user-visible string and limit below is part of that contract.

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{env, fs, path::Path, process::Command, thread, time::Duration};

const DEFAULT_URL: &str = "https://openrouter.ai/api/v1/chat/completions";
const DEFAULT_MODEL: &str = "stealth/ox-alpha";
const SYSTEM_PROMPT: &str = "You are a coding agent. Use the tools to inspect and edit files in the working directory. When the task is done, reply with a short summary and no tool call.";

/// Agent loop gives up after this many assistant turns.
const MAX_TURNS: usize = 20;
/// Retry budget per request for transient API failures.
const MAX_ATTEMPTS: u32 = 9;
/// Tool output larger than this is truncated before entering the history.
const TOOL_OUTPUT_CAP: usize = 30_000;

/// F5: step 2 of compaction runs while total content bytes exceed this.
const BUDGET: usize = 120_000;
/// F5: the final messages of the history that compaction never touches.
const PROTECTED_TAIL: usize = 6;
/// F5: old tool results are truncated to this many bytes (§7: unconditionally).
const COMPACTED_TOOL_BYTES: usize = 500;

/// One chat message in the OpenAI-style wire format.
#[derive(Serialize, Clone, Default)]
struct Msg {
    role: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    content: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    tool_calls: Option<Vec<ToolCall>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    tool_call_id: Option<String>,
}

#[derive(Serialize, Deserialize, Clone)]
struct ToolCall {
    id: String,
    #[serde(rename = "type")]
    kind: String,
    function: FunctionCall,
}

#[derive(Serialize, Deserialize, Clone)]
struct FunctionCall {
    name: String,
    arguments: String,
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
        "read" => {
            fs::read_to_string(cwd.join(arg("path"))).unwrap_or_else(|e| format!("error: {e}"))
        }
        "write" => match fs::write(cwd.join(arg("path")), arg("content")) {
            Ok(()) => format!("wrote {}", arg("path")),
            Err(e) => format!("error: {e}"),
        },
        "edit" => edit(cwd, arg("path"), arg("old_string"), arg("new_string")),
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
fn edit(cwd: &Path, path: &str, old: &str, new: &str) -> String {
    let file = cwd.join(path);
    let text = match fs::read_to_string(&file) {
        Ok(t) => t,
        Err(e) => return format!("error: {e}"),
    };
    match text.matches(old).count() {
        0 => "error: old_string not found".into(),
        1 => match fs::write(&file, text.replacen(old, new, 1)) {
            Ok(()) => format!("edited {path}"),
            Err(e) => format!("error: {e}"),
        },
        n => format!("error: old_string is not unique ({n} matches)"),
    }
}

/// F5: deterministic history compaction — a pure function of the message
/// list, applied before every request.
///
/// Step 1 unconditionally truncates every tool result older than the last
/// [`PROTECTED_TAIL`] messages (§7: no budget gate, no early exit). Step 2,
/// only while total content bytes still exceed [`BUDGET`], drops the oldest
/// (assistant, tool*) turn groups after the first user message and leaves a
/// single marker. The system message, the first user message, and the last
/// [`PROTECTED_TAIL`] messages are never removed.
fn compact(mut msgs: Vec<Msg>) -> Vec<Msg> {
    let content_bytes = |ms: &[Msg]| -> usize {
        ms.iter()
            .map(|m| m.content.as_deref().map_or(0, str::len))
            .sum()
    };

    let tail = msgs.len().saturating_sub(PROTECTED_TAIL);
    for m in &mut msgs[..tail] {
        if m.role == "tool" {
            if let Some(c) = m.content.take() {
                m.content = Some(cap(c, COMPACTED_TOOL_BYTES, "...[compacted]"));
            }
        }
    }
    if content_bytes(&msgs) <= BUDGET {
        return msgs;
    }

    // Turn groups start right after the first user message.
    let start = msgs
        .iter()
        .position(|m| m.role == "user")
        .map_or(msgs.len(), |i| i + 1);
    let mut removed = false;
    while content_bytes(&msgs) > BUDGET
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

/// POST `body`, retrying transient failures — transport errors, HTTP 429/5xx,
/// malformed JSON, body-level 429 — with capped exponential backoff. Anything
/// non-transient, or an exhausted retry budget, aborts the process.
fn request(url: &str, key: &str, body: &Value) -> Value {
    for attempt in 0..MAX_ATTEMPTS {
        match ureq::post(url)
            .set("Authorization", &format!("Bearer {key}"))
            .set("Content-Type", "application/json")
            .timeout(Duration::from_secs(180))
            .send_json(body)
        {
            Ok(resp) => match resp.into_json::<Value>() {
                Ok(v) if v["error"]["code"].as_i64() == Some(429) => eprintln!("api 429, retrying"),
                Ok(v) => return v,
                Err(e) => eprintln!("decode: {e}"),
            },
            Err(ureq::Error::Status(code, resp)) if code == 429 || code >= 500 => {
                drop(resp.into_string()); // drain the body, then retry
            }
            Err(ureq::Error::Status(code, resp)) => die(format!(
                "failed: http {code}: {}",
                trunc(&resp.into_string().unwrap_or_default(), 200)
            )),
            Err(e) => eprintln!("transport: {e}"),
        }
        thread::sleep(Duration::from_secs((1_u64 << attempt.min(5)).min(30)));
    }
    die("failed: retries exhausted")
}

/// Print the `[mem]` report line the benchmark harness scrapes.
fn mem(tag: &str) {
    if let Ok(s) = fs::read_to_string("/proc/self/smaps_rollup") {
        let get = |k: &str| -> f64 {
            s.lines()
                .find(|l| l.starts_with(k))
                .and_then(|l| l.split_whitespace().nth(1))
                .and_then(|v| v.parse::<f64>().ok())
                .unwrap_or(0.0)
                / 1024.0
        };
        eprintln!(
            "[mem {tag}] RSS={:.1}M PSS={:.1}M",
            get("Rss:"),
            get("Pss:")
        );
    }
}

/// Print `msg` to stderr and exit with status 1.
fn die(msg: impl std::fmt::Display) -> ! {
    eprintln!("{msg}");
    std::process::exit(1)
}

struct Cli {
    cwd: String,
    model: String,
    prompt: String,
}

/// `[-C dir] [-m model] prompt...` — flags are recognized only before the
/// first non-flag argument; everything from there on is the prompt.
fn parse_cli() -> Cli {
    let mut cli = Cli {
        cwd: ".".into(),
        model: DEFAULT_MODEL.into(),
        prompt: String::new(),
    };
    let mut args = env::args().skip(1);
    while let Some(a) = args.next() {
        match a.as_str() {
            "-C" => cli.cwd = args.next().expect("-C needs a value"),
            "-m" => cli.model = args.next().expect("-m needs a value"),
            _ => {
                let mut rest = vec![a];
                rest.extend(args);
                cli.prompt = rest.join(" ");
                break;
            }
        }
    }
    cli
}

fn main() {
    let cli = parse_cli();
    let cwd = Path::new(&cli.cwd);
    let key = env::var("OPENROUTER_API_KEY").expect("no OPENROUTER_API_KEY");
    let url = env::var("OPENROUTER_URL").unwrap_or_else(|_| DEFAULT_URL.into());

    let mut msgs = vec![
        Msg {
            role: "system".into(),
            content: Some(SYSTEM_PROMPT.into()),
            ..Msg::default()
        },
        Msg {
            role: "user".into(),
            content: Some(cli.prompt),
            ..Msg::default()
        },
    ];

    for _ in 0..MAX_TURNS {
        msgs = compact(msgs);
        let body = json!({"model": cli.model, "messages": msgs, "tools": tools()});
        let v = request(&url, &key, &body);
        if let Some(e) = v.get("error") {
            die(format!("api error: {e}"));
        }
        let Some(m) = v["choices"][0].get("message") else {
            die("no choices")
        };

        let calls: Option<Vec<ToolCall>> = serde_json::from_value(m["tool_calls"].clone()).ok();
        msgs.push(Msg {
            role: "assistant".into(),
            content: m["content"].as_str().map(str::to_string),
            tool_calls: calls.clone(),
            tool_call_id: None,
        });

        // No tool calls means the model is done: print its answer and stop.
        let Some(calls) = calls else {
            println!("{}", m["content"].as_str().unwrap_or(""));
            mem("final");
            return;
        };
        for call in calls {
            let out = dispatch(cwd, &call.function.name, &call.function.arguments);
            eprintln!("· {}(...) -> {} bytes", call.function.name, out.len());
            msgs.push(Msg {
                role: "tool".into(),
                content: Some(cap(out, TOOL_OUTPUT_CAP, "...[truncated]")),
                tool_call_id: Some(call.id),
                ..Msg::default()
            });
        }
    }
    eprintln!("turn limit");
    mem("final");
    std::process::exit(1);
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
        ms.iter()
            .map(|m| m.content.as_deref().map_or(0, str::len))
            .sum()
    }

    fn tail6(ms: &[Msg]) -> Vec<(String, Option<String>)> {
        ms[ms.len() - 6..]
            .iter()
            .map(|m| (m.role.clone(), m.content.clone()))
            .collect()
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
