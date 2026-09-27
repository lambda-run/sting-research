//! Native conversation state and durable snapshots. No credentials are serialized.
use super::{Msg, SYSTEM_PROMPT};
use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

#[derive(Serialize, Deserialize, Clone)]
#[serde(deny_unknown_fields)]
pub(super) struct Session {
    pub version: u32,
    pub cwd: PathBuf,
    pub model: String,
    pub messages: Vec<Msg>,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub summary: String,
    #[serde(default, skip_serializing_if = "is_zero")]
    pub summary_through: usize,
}

fn is_zero(value: &usize) -> bool {
    *value == 0
}

impl Session {
    pub fn new(cwd: &Path, model: &str, context_files: bool) -> Result<Self, String> {
        let cwd = cwd
            .canonicalize()
            .map_err(|e| format!("working directory: {e}"))?;
        if !cwd.is_dir() {
            return Err("working directory is not a directory".into());
        }
        let mut system = SYSTEM_PROMPT.to_string();
        if context_files {
            let mut ancestors: Vec<_> = cwd.ancestors().collect();
            ancestors.reverse();
            for dir in ancestors {
                let file = dir.join("AGENTS.md");
                match fs::read_to_string(&file) {
                    Ok(text) => {
                        system.push_str(&format!(
                            "\n\nProject instructions from {}:\n{}",
                            file.display(),
                            text
                        ));
                    }
                    Err(e) if e.kind() == io::ErrorKind::NotFound => {}
                    Err(e) => return Err(format!("{}: {e}", file.display())),
                }
            }
        }
        system.push_str(&super::resources::catalog(&cwd)?);
        Ok(Self {
            version: 1,
            cwd,
            model: model.into(),
            summary: String::new(),
            summary_through: 0,
            messages: vec![Msg {
                role: "system".into(),
                content: Some(system),
                ..Msg::default()
            }],
        })
    }

    pub fn load(path: &Path, cwd: &Path) -> Result<Self, String> {
        // Validate the opened inode, not just a prior pathname lookup. Linux
        // O_NOFOLLOW blocks a final-component symlink swapped in after locking;
        // O_NONBLOCK ensures a substituted FIFO cannot stall before validation.
        let mut file = OpenOptions::new()
            .read(true)
            .custom_flags(0x20000 | 0x800)
            .open(path)
            .map_err(|e| format!("session: {e}"))?;
        if !file
            .metadata()
            .map_err(|e| format!("session: {e}"))?
            .is_file()
        {
            return Err("session must be a regular file".into());
        }
        let mut bytes = Vec::new();
        file.read_to_end(&mut bytes)
            .map_err(|e| format!("session: {e}"))?;
        let document: serde_json::Value =
            serde_json::from_slice(&bytes).map_err(|e| format!("invalid session: {e}"))?;
        if document.get("summary").is_some() != document.get("summary_through").is_some() {
            return Err("summary and summary_through must be present together".into());
        }
        // Option<T> treats an explicit JSON null like an absent key. Reject
        // misplaced keys before typed decoding so malformed snapshots cannot
        // silently normalize into a different transcript.
        for msg in document
            .get("messages")
            .and_then(serde_json::Value::as_array)
            .ok_or("session messages must be an array")?
        {
            let role = msg.get("role").and_then(serde_json::Value::as_str);
            if role != Some("tool") && msg.get("tool_call_id").is_some() {
                return Err("tool_call_id is only valid on tool results".into());
            }
            if let Some(calls) = msg.get("tool_calls") {
                if role != Some("assistant") || !calls.is_array() {
                    return Err("tool_calls must be an array on an assistant message".into());
                }
            }
        }
        drop(document);
        let session: Self =
            serde_json::from_slice(&bytes).map_err(|e| format!("invalid session: {e}"))?;
        let expected = cwd
            .canonicalize()
            .map_err(|e| format!("working directory: {e}"))?;
        if session.version != 1 {
            return Err("unsupported session version".into());
        }
        if !expected.is_dir() || !session.cwd.is_absolute() || session.cwd != expected {
            return Err("session working directory does not match -C".into());
        }
        session.validate()?;
        Ok(session)
    }

    pub fn validate(&self) -> Result<(), String> {
        if self.version != 1 || !self.cwd.is_absolute() {
            return Err("invalid session version or working directory".into());
        }
        if self.summary.is_empty() {
            if self.summary_through != 0 {
                return Err("summary_through requires a nonempty summary".into());
            }
        } else if self.summary.trim().is_empty()
            || self.summary_through < 2
            || self.summary_through >= self.messages.len()
            || self.messages[self.summary_through].role != "user"
        {
            return Err("invalid summary metadata or retained-message boundary".into());
        }
        if self.model.trim().is_empty() {
            return Err("session model is empty".into());
        }
        if self.messages.first().map(|m| m.role.as_str()) != Some("system") {
            return Err("session must start with a system message".into());
        }
        let mut pending = HashSet::new();
        let mut seen = HashSet::new();
        for (index, msg) in self.messages.iter().enumerate() {
            if !pending.is_empty() && msg.role != "tool" {
                return Err("session has incomplete tool-call results".into());
            }
            match msg.role.as_str() {
                "system" if index == 0 => {}
                "user" | "assistant" => {}
                "tool" => {
                    let id = msg
                        .tool_call_id
                        .as_ref()
                        .ok_or("tool result lacks tool_call_id")?;
                    if !pending.remove(id) {
                        return Err("session has an unpaired tool result".into());
                    }
                }
                _ => return Err("session has an invalid message role".into()),
            }
            if msg.role != "tool" && msg.tool_call_id.is_some() {
                return Err("tool_call_id is only valid on tool results".into());
            }
            if msg.role != "assistant" && msg.tool_calls.is_some() {
                return Err("tool_calls is only valid on assistant messages".into());
            }
            if msg.role != "assistant" && msg.content.is_none() {
                return Err("session message is missing content".into());
            }
            for call in msg.tool_calls.iter().flatten() {
                if call.id.is_empty()
                    || call.kind != "function"
                    || call.function.name.is_empty()
                    || !seen.insert(call.id.clone())
                {
                    return Err("session contains invalid or duplicate tool calls".into());
                }
                pending.insert(call.id.clone());
            }
        }
        if !pending.is_empty() {
            return Err("session ends with incomplete tool-call results".into());
        }
        Ok(())
    }

    pub fn request_messages(&self) -> Vec<Msg> {
        if self.summary.is_empty() {
            return self.messages.clone();
        }
        let mut messages = vec![
            self.messages[0].clone(),
            Msg {
                role: "user".into(),
                content: Some(format!(
                    "Earlier conversation summary (historical context):\n{}",
                    self.summary
                )),
                ..Msg::default()
            },
        ];
        messages.extend_from_slice(&self.messages[self.summary_through..]);
        messages
    }

    pub fn summary_cut(&self) -> Result<usize, String> {
        let settled = |message: &Msg| {
            message.role == "assistant" && message.tool_calls.as_ref().is_none_or(Vec::is_empty)
        };
        if !self.messages.last().is_some_and(settled) {
            return Err("/compact requires a completed assistant response".into());
        }
        let users: Vec<usize> = self
            .messages
            .iter()
            .enumerate()
            .filter_map(|(index, message)| (message.role == "user").then_some(index))
            .collect();
        let completed = users
            .iter()
            .enumerate()
            .filter(|(n, _)| {
                let end = users.get(n + 1).copied().unwrap_or(self.messages.len());
                end > 0 && settled(&self.messages[end - 1])
            })
            .count();
        if users.len() < 3 || completed < 3 {
            return Err("/compact requires at least three completed user turns".into());
        }
        let cut = users[users.len() - 2];
        if cut < 2 {
            return Err("not enough history to compact".into());
        }
        Ok(cut)
    }

    pub fn branch(&self, index: usize, path: &Path) -> Result<(), String> {
        let endpoint = self
            .messages
            .get(index)
            .ok_or("branch index is outside message history")?;
        if endpoint.role != "assistant"
            || endpoint
                .tool_calls
                .as_ref()
                .is_some_and(|calls| !calls.is_empty())
        {
            return Err(
                "branch index must identify a settled assistant response without tool calls".into(),
            );
        }
        let branch = Self {
            version: self.version,
            cwd: self.cwd.clone(),
            model: self.model.clone(),
            messages: self.messages[..=index].to_vec(),
            summary: String::new(),
            summary_through: 0,
        };
        branch.validate()?;
        let store = Store::open(path, false)?;
        store.save(&branch, false)
    }
}

/// A sidecar advisory lock survives atomic replacement of the snapshot inode.
/// Kept on disk deliberately: deleting a lock file can create two lock owners.
pub(super) struct Store {
    path: PathBuf,
    _lock: File,
}
impl Store {
    pub fn open(path: &Path, existing: bool) -> Result<Self, String> {
        let parent = path
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .unwrap_or(Path::new("."));
        let parent = parent
            .canonicalize()
            .map_err(|e| format!("session directory: {e}"))?;
        let name = path.file_name().ok_or("session path must name a file")?;
        let path = parent.join(name);
        let mut lock_name = name.to_os_string();
        lock_name.push(".lock");
        let lock = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .custom_flags(0x20000) // Linux O_NOFOLLOW
            .open(parent.join(lock_name))
            .map_err(|e| format!("session lock: {e}"))?;
        lock.try_lock()
            .map_err(|e| format!("session is locked: {e}"))?;
        match fs::symlink_metadata(&path) {
            Ok(_) if !existing => return Err("session file already exists; use --resume".into()),
            Ok(meta) if !meta.is_file() => {
                return Err("session must be a regular file, not a symlink".into())
            }
            Ok(_) => {}
            Err(e) if e.kind() == io::ErrorKind::NotFound && !existing => {}
            Err(e) => return Err(format!("session: {e}")),
        }
        Ok(Self { path, _lock: lock })
    }
    pub fn save(&self, session: &Session, replace: bool) -> Result<(), String> {
        snapshot(&self.path, session, replace)
    }
    pub fn path(&self) -> &Path {
        &self.path
    }
}

pub(super) fn snapshot(path: &Path, session: &Session, replace: bool) -> Result<(), String> {
    static SEQUENCE: AtomicU64 = AtomicU64::new(0);
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    let temp = parent.join(format!(
        ".minagent-{}-{}.tmp",
        std::process::id(),
        SEQUENCE.fetch_add(1, Ordering::Relaxed)
    ));
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&temp)
        .map_err(|e| format!("snapshot: {e}"))?;
    let result = (|| -> Result<(), String> {
        serde_json::to_writer_pretty(&mut file, session).map_err(|e| format!("snapshot: {e}"))?;
        file.write_all(b"\n")
            .and_then(|()| file.sync_all())
            .map_err(|e| format!("snapshot: {e}"))?;
        if replace {
            fs::rename(&temp, path).map_err(|e| format!("snapshot: {e}"))?;
        } else {
            // A hard link publishes a complete snapshot without replacing an existing file.
            fs::hard_link(&temp, path)
                .map_err(|e| format!("snapshot (refusing overwrite): {e}"))?;
        }
        File::open(parent)
            .and_then(|f| f.sync_all())
            .map_err(|e| format!("snapshot directory sync: {e}"))?;
        Ok(())
    })();
    let _ = fs::remove_file(temp);
    result
}
