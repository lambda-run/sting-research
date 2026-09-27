//! Supported native automation API. Lifecycle callbacks run synchronously on
//! the caller's prompt thread; no agent subprocess is used.
use super::{
    async_http, control, json, run_turn, tools, Session, Shared, Store, DEFAULT_MODEL, DEFAULT_URL,
};
use serde_json::Value;
use std::collections::VecDeque;
use std::io::{self, BufRead, Write};
use std::path::PathBuf;
use std::sync::{mpsc, Arc, Mutex};
use std::thread;

/// JSON lifecycle object following bench/spec/AUTOMATION.md.
pub type Event = Value;
struct Sink {
    sequence: u64,
    callback: Box<dyn FnMut(Event) + Send>,
}
#[derive(Clone)]
pub(crate) struct EventContext {
    sink: Arc<Mutex<Sink>>,
    request_id: String,
}
impl EventContext {
    fn new(request_id: &str, callback: impl FnMut(Event) + Send + 'static) -> Self {
        Self {
            sink: Arc::new(Mutex::new(Sink {
                sequence: 0,
                callback: Box::new(callback),
            })),
            request_id: request_id.into(),
        }
    }
    fn for_request(&self, id: &str) -> Self {
        Self {
            sink: self.sink.clone(),
            request_id: id.into(),
        }
    }
    pub(crate) fn emit(&self, kind: &str, mut fields: Value) -> Value {
        let mut sink = self.sink.lock().unwrap();
        sink.sequence += 1;
        fields["type"] = json!(kind);
        fields["seq"] = json!(sink.sequence);
        fields["request_id"] = json!(self.request_id);
        (sink.callback)(fields.clone());
        fields
    }
    pub(crate) fn preview(&self, kind: &str, mut fields: Value) -> Value {
        fields["type"] = json!(kind);
        fields["seq"] = json!(self.sink.lock().unwrap().sequence + 1);
        fields["request_id"] = json!(self.request_id);
        fields
    }
}

fn write_json(out: &Arc<Mutex<io::Stdout>>, frame: &Value) {
    let mut out = out.lock().unwrap();
    if let Err(error) = serde_json::to_writer(&mut *out, frame)
        .map_err(io::Error::other)
        .and_then(|()| out.write_all(b"\n"))
        .and_then(|()| out.flush())
    {
        eprintln!("automation output: {error}");
    }
}
pub(crate) fn stdout_events(id: &str) -> EventContext {
    let output = Arc::new(Mutex::new(io::stdout()));
    EventContext::new(id, move |event| write_json(&output, &event))
}

/// Credentials stay in configuration and are not serialized into state/events.
/// This blocking SDK should be called outside a host Tokio runtime thread (or
/// from the host's spawn_blocking). One mutable session accepts one prompt at a time.
pub struct AgentConfig {
    pub cwd: PathBuf,
    pub model: String,
    pub endpoint: String,
    pub api_key: String,
    pub context_files: bool,
    /// Explicitly execute trusted project/package extension code. Default false.
    pub extensions: bool,
}
impl AgentConfig {
    pub fn new(cwd: impl Into<PathBuf>, api_key: impl Into<String>) -> Self {
        Self {
            cwd: cwd.into(),
            model: DEFAULT_MODEL.into(),
            endpoint: DEFAULT_URL.into(),
            api_key: api_key.into(),
            context_files: true,
            extensions: false,
        }
    }
}

/// Cloneable thread-safe handle for the currently active prompt. Controls are
/// scoped to its token and cannot cancel a later prompt accidentally.
#[derive(Clone)]
pub struct ControlHandle {
    active: Arc<Mutex<Option<Arc<control::TurnControl>>>>,
}
impl ControlHandle {
    pub fn cancel(&self) -> Result<(), String> {
        let active = self.active.lock().unwrap();
        let control = active.as_ref().ok_or("no active turn")?;
        control.cancel();
        Ok(())
    }
    pub fn steer(&self, text: impl Into<String>) -> Result<(), String> {
        let text = text.into();
        if text.trim().is_empty() {
            return Err("steering text is required".into());
        }
        let active = self.active.lock().unwrap();
        active
            .as_ref()
            .ok_or("no active turn")?
            .steer(text)
            .map_err(|_| "active turn has already settled".into())
    }
}

/// Outcome of one submitted prompt, separate from the lifecycle callback.
#[derive(Clone, Debug)]
pub struct TurnOutcome {
    pub status: String,
    pub text: String,
}

/// Native reusable session. `prompt` blocks until completion/cancellation, so
/// `dispose`/Drop cannot race an active call through this safe public API.
pub struct AgentSession {
    shared: Shared,
    session: Session,
    store: Option<Store>,
    events: EventContext,
    control: ControlHandle,
}
impl AgentSession {
    pub fn new(
        config: AgentConfig,
        on_event: impl FnMut(Event) + Send + 'static,
    ) -> Result<Self, String> {
        if config.api_key.is_empty() {
            return Err("API key is required".into());
        }
        if config.model.trim().is_empty() {
            return Err("model is required".into());
        }
        let session = Session::new(&config.cwd, &config.model, config.context_files)?;
        let shared = Shared {
            http: ureq::AgentBuilder::new().build(),
            url: config.endpoint,
            key: config.api_key,
            model: config.model,
            tools: tools(),
            stream: true,
            context_files: config.context_files,
            live: true,
            interactive_http: Some(async_http::Http::new()?),
            control: None,
            events: None,
            extensions: config.extensions,
            extension_run: None,
            theme: super::themes::State::default(),
        };
        Ok(Self::from_parts(
            shared,
            session,
            None,
            EventContext::new("sdk", on_event),
        ))
    }
    fn from_parts(
        shared: Shared,
        session: Session,
        store: Option<Store>,
        events: EventContext,
    ) -> Self {
        Self {
            shared,
            session,
            store,
            events,
            control: ControlHandle {
                active: Arc::new(Mutex::new(None)),
            },
        }
    }
    pub fn control_handle(&self) -> ControlHandle {
        self.control.clone()
    }
    pub fn model(&self) -> &str {
        &self.session.model
    }
    pub fn message_count(&self) -> usize {
        self.session.messages.len()
    }
    pub fn prompt(&mut self, request_id: &str, text: &str) -> Result<TurnOutcome, String> {
        if request_id.trim().is_empty() || text.trim().is_empty() {
            return Err("request_id and prompt text are required".into());
        }
        let token = {
            let mut active = self.control.active.lock().unwrap();
            active
                .get_or_insert_with(|| Arc::new(control::TurnControl::new()))
                .clone()
        };
        let mut shared = self.shared.clone();
        shared.control = Some(token.clone());
        shared.events = Some(self.events.for_request(request_id));
        let code = run_turn(
            &shared,
            &mut self.session,
            text.into(),
            self.store.as_ref(),
            &mut io::sink(),
            &mut io::stderr(),
        );
        token.close();
        *self.control.active.lock().unwrap() = None;
        let status = match code {
            0 => "completed",
            130 => "cancelled",
            _ => "error",
        };
        let text = if code == 0 {
            self.session
                .messages
                .last()
                .and_then(|m| m.content.clone())
                .unwrap_or_default()
        } else {
            String::new()
        };
        Ok(TurnOutcome {
            status: status.into(),
            text,
        })
    }
    /// Explicit consuming disposal. Prompts have finished and no request worker
    /// remains; this drops transport/runtime resources and any session lock.
    pub fn dispose(self) {
        drop(self);
    }
}

impl Drop for AgentSession {
    fn drop(&mut self) {
        if let Some(token) = self.control.active.lock().unwrap().take() {
            token.cancel();
        }
    }
}

enum RpcInput {
    Line(String),
    Eof,
    Error(String),
    Done(AgentSession),
}
struct Job {
    id: String,
    text: String,
}

pub(crate) fn rpc(shared: &Shared, session: Session, store: Option<Store>) -> Result<i32, String> {
    let output = Arc::new(Mutex::new(io::stdout()));
    let event_output = output.clone();
    let events = EventContext::new("rpc", move |event| write_json(&event_output, &event));
    let agent = AgentSession::from_parts(shared.clone(), session, store, events);
    let control = agent.control_handle();
    let mut model = agent.model().to_string();
    let mut settled = Some(agent);
    let (tx, rx) = mpsc::channel();
    let input_tx = tx.clone();
    thread::Builder::new()
        .name("agent-rpc-input".into())
        .spawn(move || {
            for line in io::stdin().lock().lines() {
                match line {
                    Ok(line) => {
                        if input_tx.send(RpcInput::Line(line)).is_err() {
                            return;
                        }
                    }
                    Err(e) => {
                        let _ = input_tx.send(RpcInput::Error(e.to_string()));
                        return;
                    }
                }
            }
            let _ = input_tx.send(RpcInput::Eof);
        })
        .map_err(|e| format!("RPC input thread: {e}"))?;
    let mut queue = VecDeque::<Job>::new();
    let mut worker: Option<thread::JoinHandle<()>> = None;
    let mut draining = false;
    let mut code = 0;
    loop {
        if worker.is_none() {
            if let Some(job) = queue.pop_front() {
                let mut agent = settled.take().unwrap();
                // Publish the token before acknowledging any later control
                // request; a just-spawned worker may not have run yet.
                *agent.control.active.lock().unwrap() = Some(Arc::new(control::TurnControl::new()));
                let worker_tx = tx.clone();
                worker = Some(
                    thread::Builder::new()
                        .name("agent-rpc-turn".into())
                        .spawn(move || {
                            if let Err(error) = agent.prompt(&job.id, &job.text) {
                                eprintln!("RPC prompt: {error}");
                            }
                            let _ = worker_tx.send(RpcInput::Done(agent));
                        })
                        .map_err(|e| format!("RPC worker: {e}"))?,
                );
            } else if draining {
                settled.take().unwrap().dispose();
                return Ok(code);
            }
        }
        match rx.recv().map_err(|e| format!("RPC input: {e}"))? {
            RpcInput::Done(agent) => {
                worker
                    .take()
                    .unwrap()
                    .join()
                    .map_err(|_| "RPC worker failed")?;
                model = agent.model().into();
                settled = Some(agent);
            }
            RpcInput::Eof => draining = true,
            RpcInput::Error(error) => {
                eprintln!("RPC input: {error}");
                code = 1;
                draining = true;
            }
            RpcInput::Line(line) => {
                let frame: Value = match serde_json::from_str(&line) {
                    Ok(frame) => frame,
                    Err(error) => {
                        write_json(
                            &output,
                            &json!({"type":"response", "id":Value::Null, "ok":false, "error":format!("invalid JSON: {error}")}),
                        );
                        continue;
                    }
                };
                let id = frame
                    .get("id")
                    .and_then(Value::as_str)
                    .filter(|s| !s.trim().is_empty());
                let method = frame
                    .get("method")
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty());
                let Some(id) = id else {
                    write_json(
                        &output,
                        &json!({"type":"response", "id":Value::Null,"ok":false,"error":"nonempty string id required"}),
                    );
                    continue;
                };
                let Some(method) = method else {
                    write_json(
                        &output,
                        &json!({"type":"response", "id":id,"ok":false,"error":"method required"}),
                    );
                    continue;
                };
                let mut response = json!({"type":"response","id":id,"ok":true});
                let text = frame
                    .get("text")
                    .and_then(Value::as_str)
                    .filter(|s| !s.trim().is_empty());
                let result: Result<(), String> = if draining {
                    Err("RPC session is draining".into())
                } else {
                    match method {
                        "prompt" | "followup" => match text {
                            Some(text) => {
                                queue.push_back(Job {
                                    id: id.into(),
                                    text: text.into(),
                                });
                                Ok(())
                            }
                            None => Err("text is required".into()),
                        },
                        "steer" => match text {
                            Some(text) => control.steer(text),
                            None => Err("text is required".into()),
                        },
                        "cancel" => control.cancel(),
                        "state" => {
                            response["state"] =
                                json!({"busy":worker.is_some(),"queued":queue.len(),"model":model});
                            Ok(())
                        }
                        "quit" => {
                            draining = true;
                            Ok(())
                        }
                        _ => Err(format!("unknown method: {method}")),
                    }
                };
                if let Err(error) = result {
                    response["ok"] = json!(false);
                    response["error"] = json!(error);
                }
                write_json(&output, &response);
            }
        }
    }
}
