// The same agent as minimal/main.go, in Rust. HTTP + tool calling + JSON.
// v2: edit tool (F6) + deterministic context compaction (F5).
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{env, fs, path::Path, process::Command, thread, time::Duration};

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
    function: Fn_,
}

#[derive(Serialize, Deserialize, Clone)]
struct Fn_ {
    name: String,
    arguments: String,
}

fn tool(name: &str, desc: &str, props: Value, req: Value) -> Value {
    json!({"type":"function","function":{"name":name,"description":desc,
        "parameters":{"type":"object","properties":props,"required":req}}})
}

fn tools() -> Value {
    let s = |d: &str| json!({"type":"string","description":d});
    json!([
        tool("bash","Run a shell command in the working directory.",
             json!({"cmd":s("the command")}), json!(["cmd"])),
        tool("read","Read a file.",
             json!({"path":s("relative path")}), json!(["path"])),
        tool("write","Write a file, replacing it entirely.",
             json!({"path":s("relative path"),"content":s("full contents")}), json!(["path","content"])),
        tool("edit","Replace an exact string in a file. The old string must appear exactly once.",
             json!({"path":s("relative path"),"old_string":s("exact text to replace"),"new_string":s("replacement text")}),
             json!(["path","old_string","new_string"])),
    ])
}

// Truncate to at most n bytes without splitting a UTF-8 character.
fn trunc(s: &str, mut n: usize) -> &str {
    if s.len() <= n { return s }
    while !s.is_char_boundary(n) { n -= 1 }
    &s[..n]
}

// Canonical truncation shape: first n bytes (UTF-8 backoff <=3), THEN the marker appended.
fn cap(s: String, n: usize, marker: &str) -> String {
    if s.len() <= n { s } else { format!("{}{marker}", trunc(&s, n)) }
}

fn dispatch(cwd: &Path, name: &str, args_json: &str) -> String {
    let a: Value = match serde_json::from_str(args_json) {
        Ok(v) => v,
        Err(e) => return format!("bad arguments: {e}"),
    };
    let g = |k: &str| a.get(k).and_then(|v| v.as_str()).unwrap_or("").to_string();
    match name {
        "bash" => match Command::new("bash").arg("-c").arg(g("cmd")).current_dir(cwd).output() {
            Ok(o) => {
                let mut s = String::from_utf8_lossy(&o.stdout).into_owned();
                s.push_str(&String::from_utf8_lossy(&o.stderr));
                if !o.status.success() { format!("exit {}\n{s}", o.status) } else { s }
            }
            Err(e) => format!("error: {e}"),
        },
        "read" => fs::read_to_string(cwd.join(g("path"))).unwrap_or_else(|e| format!("error: {e}")),
        "write" => match fs::write(cwd.join(g("path")), g("content")) {
            Ok(_) => format!("wrote {}", g("path")),
            Err(e) => format!("error: {e}"),
        },
        "edit" => match fs::read_to_string(cwd.join(g("path"))) {
            Err(e) => format!("error: {e}"),
            Ok(s) => {
                let old = g("old_string");
                match s.matches(&old).count() {
                    0 => "error: old_string not found".into(),
                    1 => match fs::write(cwd.join(g("path")), s.replacen(&old, &g("new_string"), 1)) {
                        Ok(_) => format!("edited {}", g("path")),
                        Err(e) => format!("error: {e}"),
                    },
                    n => format!("error: old_string is not unique ({n} matches)"),
                }
            }
        },
        _ => format!("unknown tool {name}"),
    }
}

const BUDGET: usize = 120_000;

// F5: deterministic compaction — a pure function of the message list.
// Never touches the system message, the first user message, or the last 6 messages.
fn compact(mut msgs: Vec<Msg>) -> Vec<Msg> {
    let bytes = |ms: &[Msg]| -> usize { ms.iter().map(|m| m.content.as_deref().map_or(0, str::len)).sum() };
    // step 1 (§7): unconditionally truncate ALL tool outputs older than the last 6 messages
    let guard = msgs.len().saturating_sub(6);
    for m in &mut msgs[..guard] {
        if m.role == "tool" {
            if let Some(c) = m.content.take() { m.content = Some(cap(c, 500, "...[compacted]")) }
        }
    }
    // step 2: if still over budget, drop oldest (assistant, tool*) groups after the first user message
    if bytes(&msgs) <= BUDGET { return msgs }
    let start = msgs.iter().position(|m| m.role == "user").map_or(msgs.len(), |i| i + 1);
    let mut removed = false;
    while bytes(&msgs) > BUDGET && msgs.len() > 6 && start < msgs.len() - 6 {
        let mut end = start + 1;
        while end < msgs.len() && msgs[end].role == "tool" { end += 1 }
        if end > msgs.len() - 6 { break }
        msgs.drain(start..end);
        removed = true;
    }
    if removed {
        msgs.insert(start, Msg { role: "user".into(),
            content: Some("[compacted: earlier turns removed]".into()), ..Default::default() });
    }
    msgs
}

fn mem(tag: &str) {
    if let Ok(s) = fs::read_to_string("/proc/self/smaps_rollup") {
        let get = |k: &str| -> f64 {
            s.lines().find(|l| l.starts_with(k))
                .and_then(|l| l.split_whitespace().nth(1))
                .and_then(|v| v.parse::<f64>().ok()).unwrap_or(0.0) / 1024.0
        };
        eprintln!("[mem {tag}] RSS={:.1}M PSS={:.1}M", get("Rss:"), get("Pss:"));
    }
}

fn main() {
    let argv: Vec<String> = env::args().collect();
    let mut cwd = ".".to_string();
    let mut model = "stealth/ox-alpha".to_string();
    let mut prompt = String::new();
    let mut i = 1;
    while i < argv.len() {
        match argv[i].as_str() {
            "-C" => { cwd = argv[i + 1].clone(); i += 2 }
            "-m" => { model = argv[i + 1].clone(); i += 2 }
            _ => { prompt = argv[i..].join(" "); break }
        }
    }
    let cwd = Path::new(&cwd);
    let key = env::var("OPENROUTER_API_KEY").expect("no OPENROUTER_API_KEY");
    let url = env::var("OPENROUTER_URL")
        .unwrap_or_else(|_| "https://openrouter.ai/api/v1/chat/completions".into());

    let mut msgs = vec![
        Msg { role: "system".into(),
              content: Some("You are a coding agent. Use the tools to inspect and edit files in the working directory. When the task is done, reply with a short summary and no tool call.".into()),
              ..Default::default() },
        Msg { role: "user".into(), content: Some(prompt), ..Default::default() },
    ];

    for _turn in 0..20 {
        msgs = compact(msgs);
        let body = json!({"model": model, "messages": msgs, "tools": tools()});
        let mut resp: Option<Value> = None;
        for attempt in 0..9u32 {
            let r = ureq::post(&url)
                .set("Authorization", &format!("Bearer {key}"))
                .set("Content-Type", "application/json")
                .timeout(Duration::from_secs(180))
                .send_json(&body);
            match r {
                Ok(ok) => match ok.into_json::<Value>() {
                    Ok(v) if v["error"]["code"].as_i64() == Some(429) => eprintln!("api 429, retrying"),
                    Ok(v) => { resp = Some(v); break }
                    Err(e) => eprintln!("decode: {e}"),
                },
                Err(ureq::Error::Status(code, r)) if code == 429 || code >= 500 => { let _ = r.into_string(); }
                Err(ureq::Error::Status(code, r)) => {
                    eprintln!("failed: http {code}: {}", trunc(&r.into_string().unwrap_or_default(), 200));
                    std::process::exit(1)
                }
                Err(e) => eprintln!("transport: {e}"),
            }
            thread::sleep(Duration::from_secs((1u64 << attempt.min(5)).min(30)));
        }
        let v = match resp { Some(v) => v, None => { eprintln!("failed: retries exhausted"); std::process::exit(1) } };
        if let Some(e) = v.get("error") { eprintln!("api error: {e}"); std::process::exit(1) }
        if v["choices"][0].get("message").is_none() { eprintln!("no choices"); std::process::exit(1) }
        let m = &v["choices"][0]["message"];
        let calls: Option<Vec<ToolCall>> = serde_json::from_value(m["tool_calls"].clone()).ok();
        msgs.push(Msg {
            role: "assistant".into(),
            content: m["content"].as_str().map(str::to_string),
            tool_calls: calls.clone(),
            tool_call_id: None,
        });
        match calls {
            None => {
                println!("{}", m["content"].as_str().unwrap_or(""));
                mem("final");
                return;
            }
            Some(cs) => for c in cs {
                let out = dispatch(cwd, &c.function.name, &c.function.arguments);
                eprintln!("· {}(...) -> {} bytes", c.function.name, out.len());
                msgs.push(Msg { role: "tool".into(), content: Some(cap(out, 30000, "...[truncated]")),
                                tool_call_id: Some(c.id), ..Default::default() });
            },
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
        Msg { role: role.into(), content: Some(content.into()), ..Default::default() }
    }
    fn bytes(ms: &[Msg]) -> usize {
        ms.iter().map(|m| m.content.as_deref().map_or(0, str::len)).sum()
    }
    fn tail6(ms: &[Msg]) -> Vec<(String, Option<String>)> {
        ms[ms.len() - 6..].iter().map(|m| (m.role.clone(), m.content.clone())).collect()
    }

    #[test]
    fn compact_noop_under_budget() {
        let msgs = vec![m("system", "s"), m("user", "u"), m("tool", &"t".repeat(400)), m("assistant", "done")];
        let out = compact(msgs);
        assert_eq!(out.len(), 4);
        assert_eq!(out[2].content.as_ref().unwrap().len(), 400, "small tool msgs untouched");
        assert_eq!(out[3].content.as_deref(), Some("done"));
    }

    #[test]
    fn compact_step1_is_unconditional() {
        // §7: old tool outputs are truncated even when total is under budget.
        let mut msgs = vec![m("system", "s"), m("user", "u"), m("assistant", "a"),
                            m("tool", &"x".repeat(30_000))];
        for _ in 0..3 { msgs.push(m("assistant", "a")); msgs.push(m("tool", "t")); }
        assert!(bytes(&msgs) <= BUDGET);
        let out = compact(msgs);
        assert_eq!(out.len(), 10);
        assert_eq!(out[3].content.as_ref().unwrap().len(), 500 + "...[compacted]".len());
        assert!(out[3].content.as_ref().unwrap().ends_with("...[compacted]"));
        assert!(!out.iter().any(|m| m.content.as_deref() == Some("[compacted: earlier turns removed]")));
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
        assert!(!out.iter().any(|m| m.content.as_deref() == Some("[compacted: earlier turns removed]")));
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
        assert_eq!(out[2].content.as_deref(), Some("[compacted: earlier turns removed]"));
        let markers = out.iter().filter(|m| m.content.as_deref() == Some("[compacted: earlier turns removed]")).count();
        assert_eq!(markers, 1, "marker inserted once, not per group");
        assert_eq!(tail6(&out), orig_tail, "last 6 messages must be untouched");
        // ordering preserved: surviving groups are the newest, still in order
        let firsts: Vec<&str> = out.iter()
            .filter(|m| m.role == "assistant")
            .map(|m| m.content.as_deref().unwrap().split('-').next().unwrap()).collect();
        let n = firsts.len();
        let expect: Vec<String> = (20 - n..20).map(|i| format!("a{i}")).collect();
        assert_eq!(firsts, expect);
    }

    #[test]
    fn compact_never_removes_protected_messages() {
        // Over budget but only 4 messages: everything is protected, nothing removed.
        let msgs = vec![m("system", "s"), m("user", &"u".repeat(200_000)), m("assistant", "a"), m("tool", "t")];
        let out = compact(msgs);
        assert_eq!(out.len(), 4);
        assert_eq!(out[1].content.as_ref().unwrap().len(), 200_000);
    }

    #[test]
    fn cap_appends_marker_after_n_bytes() {
        // canon: first n bytes kept, marker appended AFTER (30000 + 14 = 30014)
        assert_eq!(cap("x".repeat(30_000), 30_000, "...[truncated]").len(), 30_000);
        assert_eq!(cap("x".repeat(30_001), 30_000, "...[truncated]").len(), 30_014);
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
        let args = |o: &str, n: &str| format!(r#"{{"path":"f.txt","old_string":"{o}","new_string":"{n}"}}"#);
        assert_eq!(dispatch(&d, "edit", &args("zzz", "y")), "error: old_string not found");
        assert_eq!(dispatch(&d, "edit", &args("aaa", "y")), "error: old_string is not unique (2 matches)");
        assert_eq!(dispatch(&d, "edit", &args("bbb", "yy")), "edited f.txt");
        assert_eq!(fs::read_to_string(d.join("f.txt")).unwrap(), "aaa yy aaa");
        assert!(dispatch(&d, "edit", r#"{"path":"nope.txt","old_string":"a","new_string":"b"}"#).starts_with("error: "));
        fs::remove_dir_all(&d).ok();
    }
}
