//! Usage: sdk_host CWD MODEL PROMPT...
//! OPENROUTER_API_KEY is required; OPENROUTER_URL optionally selects the endpoint.
use minagent_rs::automation::{AgentConfig, AgentSession};
use std::io::Write;

fn main() -> Result<(), String> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.len() < 3 {
        return Err("usage: sdk_host CWD MODEL PROMPT...".into());
    }
    let key = std::env::var("OPENROUTER_API_KEY").map_err(|_| "OPENROUTER_API_KEY required")?;
    let mut config = AgentConfig::new(&args[0], key);
    config.model = args[1].clone();
    config.extensions = std::env::var("AGENT_EXTENSIONS").as_deref() == Ok("1");
    if let Ok(endpoint) = std::env::var("OPENROUTER_URL") {
        config.endpoint = endpoint;
    }
    let mut agent = AgentSession::new(config, |event| {
        let mut stdout = std::io::stdout().lock();
        let _ = serde_json::to_writer(&mut stdout, &event);
        let _ = stdout.write_all(b"\n");
        let _ = stdout.flush();
    })?;
    let outcome = agent.prompt("sdk-host", &args[2..].join(" "))?;
    agent.dispose();
    if outcome.status != "completed" {
        return Err(format!("SDK prompt {}", outcome.status));
    }
    Ok(())
}
