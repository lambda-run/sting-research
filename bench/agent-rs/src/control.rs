//! Native interactive scheduling. Only stdin is read by a background thread;
//! every active agent worker is joined before moving to the next queued job.
use super::{resources, save_session, session, summarize_session, trunc, Session, Shared, Store};
use std::collections::VecDeque;
use std::io::{self, BufRead, IsTerminal, Write};
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::thread;
use std::time::Duration;

pub const CANCELLED: &str = "cancelled by user";
static INTERRUPTED: AtomicBool = AtomicBool::new(false);
extern "C" fn interrupt_handler(_: libc::c_int) {
    INTERRUPTED.store(true, Ordering::Release);
}

struct Pending {
    steering: VecDeque<String>,
    accepting: bool,
}
pub struct TurnControl {
    cancelled: AtomicBool,
    pub notify: tokio::sync::Notify,
    pending: Mutex<Pending>,
}
impl TurnControl {
    pub(super) fn new() -> Self {
        Self {
            cancelled: AtomicBool::new(false),
            notify: tokio::sync::Notify::new(),
            pending: Mutex::new(Pending {
                steering: VecDeque::new(),
                accepting: true,
            }),
        }
    }
    pub fn is_cancelled(&self) -> bool {
        self.cancelled.load(Ordering::Acquire)
    }
    pub(super) fn cancel(&self) {
        self.cancelled.store(true, Ordering::Release);
        self.notify.notify_one();
    }
    pub(super) fn steer(&self, text: String) -> Result<(), String> {
        let mut pending = self.pending.lock().unwrap();
        if !pending.accepting || self.is_cancelled() {
            return Err(text);
        }
        pending.steering.push_back(text);
        Ok(())
    }
    pub fn steering(&self, settle: bool) -> Vec<String> {
        let mut pending = self.pending.lock().unwrap();
        if settle && pending.steering.is_empty() {
            pending.accepting = false;
        }
        pending.steering.drain(..).collect()
    }
    pub(super) fn close(&self) {
        self.pending.lock().unwrap().accepting = false;
    }
}

enum Event {
    Line(String),
    Eof,
    InputError(String),
    Done(Session, i32),
}
struct Active {
    control: Arc<TurnControl>,
    handle: thread::JoinHandle<()>,
    turn: bool,
}

fn input_reader(tx: mpsc::Sender<Event>) {
    let stdin = io::stdin();
    let mut input = stdin.lock();
    let mut prompt = String::new();
    loop {
        let mut line = String::new();
        match input.read_line(&mut line) {
            Ok(0) => {
                if !prompt.is_empty() {
                    let _ = tx.send(Event::Line(prompt));
                }
                let _ = tx.send(Event::Eof);
                return;
            }
            Ok(_) => {}
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) => {
                let _ = tx.send(Event::InputError(e.to_string()));
                return;
            }
        }
        let line = line.trim_end_matches(['\r', '\n']);
        if let Some(line) = line.strip_suffix('\\') {
            prompt.push_str(line);
            prompt.push('\n');
            continue;
        }
        prompt.push_str(line);
        if tx.send(Event::Line(std::mem::take(&mut prompt))).is_err() {
            return;
        }
    }
}

fn is_turn(command: &str) -> bool {
    !command.starts_with('/')
        || command.split_whitespace().next() == Some("/template")
        || command.starts_with("/skill:")
}

/// Process only idle commands here; ordinary prompts use the same native loop
/// as batch and fleet modes. No command executes concurrently with session I/O.
fn idle_command(
    shared: &Shared,
    session: &mut Session,
    store: Option<&Store>,
    prompt: String,
) -> i32 {
    let trimmed = prompt.trim();
    if let Some(name) = trimmed
        .strip_prefix("/theme ")
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        return match shared.theme.select(&session.cwd, name) {
            Ok(()) => {
                eprintln!(
                    "{}",
                    shared.theme.paint("accent", &format!("theme: {name}"))
                );
                0
            }
            Err(e) => {
                eprintln!("{}", shared.theme.paint("error", &e));
                1
            }
        };
    }
    if let Some(model) = trimmed
        .strip_prefix("/model ")
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        session.model = model.into();
        if !save_session(session, store, &mut io::stderr()) {
            return 1;
        }
        eprintln!("model: {model}");
        return 0;
    }
    if let Some(path) = trimmed
        .strip_prefix("/export ")
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        return match session::snapshot(Path::new(path), session, false) {
            Ok(()) => {
                eprintln!("exported session: {path}");
                0
            }
            Err(e) => {
                eprintln!("{e}");
                1
            }
        };
    }
    if trimmed == "/compact" {
        return match summarize_session(shared, session, store) {
            Ok(()) => {
                eprintln!(
                    "Saved semantic summary through message {}; original history retained.",
                    session.summary_through - 1
                );
                0
            }
            Err(e) => {
                eprintln!("{e}");
                if e == CANCELLED {
                    130
                } else {
                    1
                }
            }
        };
    }
    if trimmed == "/history" {
        for (index, message) in session.messages.iter().enumerate() {
            let text = message
                .content
                .as_deref()
                .unwrap_or("")
                .replace(['\n', '\r'], " ");
            eprintln!("{index}: {} {}", message.role, trunc(&text, 100));
        }
        return 0;
    }
    if trimmed == "/skills" {
        return match resources::skills(&session.cwd) {
            Ok(skills) => {
                if skills.is_empty() {
                    eprintln!("No project skills found.");
                }
                for skill in skills {
                    eprintln!(
                        "{}: {}{}",
                        skill.name,
                        skill.description.replace('\n', " "),
                        if skill.disabled { " [manual only]" } else { "" }
                    );
                }
                0
            }
            Err(e) => {
                eprintln!("{e}");
                1
            }
        };
    }
    if trimmed.split_whitespace().next() == Some("/branch") {
        let result = resources::words(trimmed).and_then(|args| {
            if args.len() != 3 {
                return Err("usage: /branch N FILE".into());
            }
            let index = args[1]
                .parse::<usize>()
                .map_err(|_| "branch index must be a nonnegative integer")?;
            session.branch(index, Path::new(&args[2]))?;
            eprintln!("exported branch through message {index}: {}", args[2]);
            Ok(())
        });
        return match result {
            Ok(()) => 0,
            Err(e) => {
                eprintln!("{e}");
                1
            }
        };
    }
    if !is_turn(trimmed) {
        eprintln!("commands: /quit, /exit, /cancel, /steer TEXT, /followup TEXT, /model NAME, /export FILE, /compact, /history, /branch N FILE, /skills, /theme NAME|off, /template NAME [ARGS], /skill:NAME [request]");
        return 1;
    }
    super::run_turn(
        shared,
        session,
        prompt,
        store,
        &mut io::stdout(),
        &mut io::stderr(),
    )
}

pub fn interactive(shared: &Shared, session: Session, store: Option<Store>) -> Result<i32, String> {
    let terminal = io::stdin().is_terminal();
    let store = store.map(Arc::new);
    let mut saved_session = Some(session);
    let (tx, rx) = mpsc::channel();
    let input_tx = tx.clone();
    thread::Builder::new()
        .name("agent-input".into())
        .spawn(move || input_reader(input_tx))
        .map_err(|e| format!("input thread: {e}"))?;
    // The handler only stores an atomic flag. The supervisor performs I/O and
    // cancellation outside signal context. Batch/fleet never install it.
    unsafe {
        libc::signal(libc::SIGINT, interrupt_handler as libc::sighandler_t);
    }
    let mut active: Option<Active> = None;
    let mut queue = VecDeque::<String>::new();
    let mut draining = false;
    let mut last_code = 0;
    if terminal {
        eprint!("{}", shared.theme.paint("accent", "agent> "));
        let _ = io::stderr().flush();
    }
    loop {
        if active.is_none() {
            if let Some(command) = queue.pop_front() {
                if matches!(command.trim(), "/quit" | "/exit") {
                    return Ok(last_code);
                }
                let control = Arc::new(TurnControl::new());
                let mut worker_shared = shared.clone();
                worker_shared.control = Some(control.clone());
                let worker_store = store.clone();
                let mut state = saved_session.take().unwrap();
                let worker_tx = tx.clone();
                let worker_control = control.clone();
                let turn = is_turn(command.trim());
                let handle = thread::Builder::new()
                    .name("agent-turn".into())
                    .spawn(move || {
                        let code = idle_command(
                            &worker_shared,
                            &mut state,
                            worker_store.as_deref(),
                            command,
                        );
                        worker_control.close();
                        let _ = worker_tx.send(Event::Done(state, code));
                    })
                    .map_err(|e| format!("agent worker: {e}"))?;
                active = Some(Active {
                    control,
                    handle,
                    turn,
                });
            } else if draining {
                return Ok(last_code);
            }
        }
        if INTERRUPTED.swap(false, Ordering::AcqRel) {
            if let Some(active) = &active {
                active.control.cancel();
                eprintln!("Cancelling active turn.");
            } else {
                eprintln!("No active turn. Use /quit to exit.");
            }
        }
        let event = match rx.recv_timeout(Duration::from_millis(40)) {
            Ok(event) => event,
            Err(mpsc::RecvTimeoutError::Timeout) => continue,
            Err(_) => {
                draining = true;
                continue;
            }
        };
        match event {
            Event::Done(state, code) => {
                let worker = active.take().ok_or("unexpected worker completion")?;
                worker.handle.join().map_err(|_| "agent worker failed")?;
                saved_session = Some(state);
                if code == 130 {
                    eprintln!("Turn cancelled; conversation retained.");
                    last_code = 0;
                } else {
                    last_code = code;
                }
                if terminal && queue.is_empty() && !draining {
                    eprint!("{}", shared.theme.paint("accent", "agent> "));
                    let _ = io::stderr().flush();
                }
            }
            Event::Eof => draining = true,
            Event::InputError(e) => {
                eprintln!("input: {e}");
                last_code = 1;
                draining = true;
            }
            Event::Line(line) if !draining => {
                let trimmed = line.trim();
                if trimmed.is_empty() {
                    continue;
                }
                if trimmed == "/cancel" {
                    if let Some(active) = &active {
                        active.control.cancel();
                        eprintln!("Cancelling active turn.");
                    } else {
                        eprintln!("No active turn.");
                    }
                    continue;
                }
                if matches!(trimmed, "/quit" | "/exit") {
                    queue.push_back(line);
                    draining = true;
                    continue;
                }
                if let Some(text) = trimmed
                    .strip_prefix("/steer ")
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    if let Some(worker) = &active {
                        if worker.turn {
                            match worker.control.steer(text.into()) {
                                Ok(()) => {
                                    eprintln!("Steering queued for next model boundary.");
                                    continue;
                                }
                                Err(text) => {
                                    queue.push_back(text);
                                    continue;
                                }
                            }
                        }
                    }
                    queue.push_back(text.into());
                    continue;
                }
                if let Some(text) = trimmed
                    .strip_prefix("/followup ")
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    queue.push_back(text.into());
                    eprintln!("Follow-up queued.");
                    continue;
                }
                queue.push_back(line);
            }
            Event::Line(_) => {}
        }
    }
}
