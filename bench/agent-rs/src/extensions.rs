//! Trusted executable extensions: one bounded native child invocation per hook/tool.
use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::BTreeSet;
use std::ffi::CString;
use std::fs;
use std::io::{Read, Write};
use std::os::fd::{AsRawFd, FromRawFd};
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::os::unix::process::CommandExt;
use std::path::{Component, Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::{Duration, Instant};

const LIMIT: usize = 1024 * 1024;
const EVENTS: &[&str] = &["turn_start", "tool_start", "tool_end", "turn_end"];
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Manifest {
    version: u32,
    name: String,
    command: Vec<String>,
    tools: Vec<Tool>,
    events: Vec<String>,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Tool {
    name: String,
    description: String,
    parameters: Value,
}
pub struct Extension {
    manifest: Manifest,
    directory: PathBuf,
    executable: fs::File,
}
fn schema(value: &Value, depth: usize) -> Result<(), String> {
    if depth > 32 {
        return Err("extension schema exceeds nesting limit".into());
    }
    let object = value
        .as_object()
        .ok_or("extension schema must be an object")?;
    if let Some(kind) = object.get("type") {
        let valid = |v: &Value| {
            v.as_str().is_some_and(|s| {
                matches!(
                    s,
                    "object" | "array" | "string" | "integer" | "number" | "boolean" | "null"
                )
            })
        };
        if !valid(kind)
            && !kind
                .as_array()
                .is_some_and(|a| !a.is_empty() && a.iter().all(valid))
        {
            return Err("invalid extension schema type".into());
        }
    }
    if let Some(props) = object.get("properties") {
        for prop in props
            .as_object()
            .ok_or("schema properties must be an object")?
            .values()
        {
            schema(prop, depth + 1)?;
        }
    }
    if let Some(required) = object.get("required") {
        let required = required
            .as_array()
            .ok_or("schema required must be an array")?;
        let mut seen = BTreeSet::new();
        for name in required {
            let name = name
                .as_str()
                .ok_or("schema required names must be strings")?;
            if !seen.insert(name)
                || !object
                    .get("properties")
                    .and_then(Value::as_object)
                    .is_some_and(|p| p.contains_key(name))
            {
                return Err("schema required has duplicate or undefined property".into());
            }
        }
    }
    for key in ["description", "title", "$ref", "pattern", "format"] {
        if object.get(key).is_some_and(|v| !v.is_string()) {
            return Err(format!("schema {key} must be a string"));
        }
    }
    if let Some(items) = object.get("items") {
        schema(items, depth + 1)?;
    }
    if let Some(extra) = object.get("additionalProperties") {
        if !extra.is_boolean() {
            schema(extra, depth + 1)?;
        }
    }
    for key in ["anyOf", "oneOf", "allOf"] {
        if let Some(list) = object.get(key) {
            let list = list
                .as_array()
                .filter(|a| !a.is_empty())
                .ok_or("schema alternatives must be a nonempty array")?;
            for item in list {
                schema(item, depth + 1)?;
            }
        }
    }
    if object
        .get("enum")
        .is_some_and(|v| !v.as_array().is_some_and(|a| !a.is_empty()))
    {
        return Err("schema enum must be nonempty array".into());
    }
    Ok(())
}
pub fn load_roots(roots: &[PathBuf]) -> Result<Vec<Extension>, String> {
    let mut result = Vec::new();
    let mut names = BTreeSet::new();
    let mut tools = BTreeSet::from([
        "bash".to_string(),
        "read".into(),
        "write".into(),
        "edit".into(),
    ]);
    for root in roots {
        let root = root.canonicalize().map_err(|e| e.to_string())?;
        let mut paths = Vec::new();
        for entry in fs::read_dir(&root).map_err(|e| e.to_string())? {
            let path = entry.map_err(|e| e.to_string())?.path();
            if path.extension().is_some_and(|x| x == "json") {
                paths.push(path);
            }
        }
        paths.sort();
        for path in paths {
            if result.len() >= 32 {
                return Err("project exceeds 32 extensions".into());
            }
            let name = path
                .file_stem()
                .and_then(|s| s.to_str())
                .ok_or("extension name is not UTF-8")?;
            let (text, path) =
                super::resources::read_resource(&root, Path::new(path.file_name().unwrap()))?;
            let manifest: Manifest = serde_json::from_str(&text)
                .map_err(|e| format!("invalid extension {name}: {e}"))?;
            if manifest.version != 1
                || !super::resources::valid_name(name)
                || manifest.name != name
                || !names.insert(name.to_string())
            {
                return Err("unsupported, duplicate or mismatched extension name/version".into());
            }
            if manifest.command.is_empty() || manifest.command.iter().any(|s| s.contains('\0')) {
                return Err("extension command requires literal argv".into());
            }
            let relative = Path::new(&manifest.command[0]);
            if relative.is_absolute()
                || relative.components().any(|p| {
                    matches!(
                        p,
                        Component::ParentDir | Component::RootDir | Component::Prefix(_)
                    )
                })
            {
                return Err(
                    "extension command must be contained relative to manifest directory".into(),
                );
            }
            let directory = path.parent().unwrap().to_path_buf();
            let executable = open_executable(&directory, relative)?;
            let mut events = BTreeSet::new();
            for event in &manifest.events {
                if !EVENTS.contains(&event.as_str()) || !events.insert(event) {
                    return Err(format!("unknown or duplicate extension event: {event}"));
                }
            }
            for tool in &manifest.tools {
                if tool.name.is_empty()
                    || tool.name.len() > 64
                    || !tool
                        .name
                        .bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
                    || !tools.insert(tool.name.clone())
                {
                    return Err(format!(
                        "invalid, duplicate or built-in extension tool: {}",
                        tool.name
                    ));
                }
                if tools.len() > 36 {
                    return Err("project exceeds 32 extension tools".into());
                }
                if tool.description.trim().is_empty()
                    || tool.parameters.get("type").and_then(Value::as_str) != Some("object")
                {
                    return Err(
                        "extension tools require description and object parameter schema".into(),
                    );
                }
                schema(&tool.parameters, 0)?;
            }
            result.push(Extension {
                manifest,
                directory,
                executable,
            });
        }
    }
    Ok(result)
}
// Pin every executable by descriptor before initialization. openat with
// O_NOFOLLOW on each component prevents later symlink/path substitution from
// redirecting execution outside the manifest directory.
fn open_executable(directory: &Path, relative: &Path) -> Result<fs::File, String> {
    use std::os::unix::ffi::OsStrExt;
    if !directory.is_absolute() {
        return Err("extension directory must be canonical absolute path".into());
    }
    let mut current = fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC)
        .open("/")
        .map_err(|e| format!("extension directory: {e}"))?;
    for component in directory.components() {
        if let Component::Normal(name) = component {
            let name = CString::new(name.as_bytes()).map_err(|_| "invalid extension directory")?;
            let fd = unsafe {
                libc::openat(
                    current.as_raw_fd(),
                    name.as_ptr(),
                    libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
                )
            };
            if fd < 0 {
                return Err(format!(
                    "extension directory traversal: {}",
                    std::io::Error::last_os_error()
                ));
            }
            current = unsafe { fs::File::from_raw_fd(fd) };
        }
    }
    let parts: Vec<_> = relative
        .components()
        .filter_map(|part| match part {
            Component::Normal(name) => Some(name),
            _ => None,
        })
        .collect();
    if parts.is_empty() {
        return Err("extension command must identify an executable file".into());
    }
    for (index, part) in parts.iter().enumerate() {
        let name = CString::new(part.as_bytes()).map_err(|_| "invalid extension command path")?;
        let flags = libc::O_RDONLY
            | libc::O_NOFOLLOW
            | libc::O_CLOEXEC
            | libc::O_NONBLOCK
            | if index + 1 < parts.len() {
                libc::O_DIRECTORY
            } else {
                0
            };
        let fd = unsafe { libc::openat(current.as_raw_fd(), name.as_ptr(), flags) };
        if fd < 0 {
            return Err(format!(
                "extension executable (links are rejected): {}",
                std::io::Error::last_os_error()
            ));
        }
        current = unsafe { fs::File::from_raw_fd(fd) };
    }
    validate_executable(&current)?;
    Ok(current)
}
fn validate_executable(file: &fs::File) -> Result<(), String> {
    let meta = file
        .metadata()
        .map_err(|e| format!("extension executable: {e}"))?;
    if !meta.is_file() || meta.len() > LIMIT as u64 || meta.permissions().mode() & 0o111 == 0 {
        return Err("extension executable must be regular, executable and at most 1 MiB".into());
    }
    Ok(())
}
struct Process(Child);
impl Drop for Process {
    fn drop(&mut self) {
        unsafe {
            libc::kill(-(self.0.id() as i32), libc::SIGKILL);
        }
        let _ = self.0.wait();
    }
}
fn nonblock(fd: i32) -> Result<(), String> {
    let flags = unsafe { libc::fcntl(fd, libc::F_GETFL) };
    if flags < 0 || unsafe { libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK) } < 0 {
        return Err(std::io::Error::last_os_error().to_string());
    }
    Ok(())
}
fn drain(reader: &mut impl Read, data: &mut Vec<u8>) -> Result<bool, String> {
    let mut buf = [0; 8192];
    loop {
        match reader.read(&mut buf) {
            Ok(0) => return Ok(true),
            Ok(n) => {
                if data.len() + n > LIMIT {
                    return Err("extension output exceeds 1 MiB".into());
                }
                data.extend_from_slice(&buf[..n]);
            }
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => return Ok(false),
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(format!("extension output: {e}")),
        }
    }
}
fn invoke(
    extension: &Extension,
    cwd: &Path,
    args: &[&str],
    input: &[u8],
    control: Option<&super::control::TurnControl>,
) -> Result<String, String> {
    if control.is_some_and(|c| c.is_cancelled()) {
        return Err(super::control::CANCELLED.into());
    }
    validate_executable(&extension.executable)?;
    let executable_fd = extension.executable.as_raw_fd();
    let mut command = Command::new(format!("/proc/self/fd/{executable_fd}"));
    // Scripts need the pinned descriptor inherited by their interpreter. Only
    // the child clears CLOEXEC; the parent keeps all resource descriptors private.
    unsafe {
        command.pre_exec(move || {
            let flags = libc::fcntl(executable_fd, libc::F_GETFD);
            if flags < 0 || libc::fcntl(executable_fd, libc::F_SETFD, flags & !libc::FD_CLOEXEC) < 0
            {
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        });
    }
    command
        .args(&extension.manifest.command[1..])
        .args(args)
        .current_dir(cwd)
        .env("AGENT_EXTENSION_DIR", &extension.directory)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .process_group(0);
    let mut child = Process(command.spawn().map_err(|e| {
        format!(
            "extension {} {}: {e}",
            extension.manifest.name,
            args.join(" ")
        )
    })?);
    let mut stdin = child.0.stdin.take();
    let mut stdout = child.0.stdout.take().unwrap();
    let mut stderr = child.0.stderr.take().unwrap();
    nonblock(stdin.as_ref().unwrap().as_raw_fd())?;
    nonblock(stdout.as_raw_fd())?;
    nonblock(stderr.as_raw_fd())?;
    let mut written = 0;
    let mut out = Vec::new();
    let mut err = Vec::new();
    let started = Instant::now();
    let mut status = None;
    let result = (|| loop {
        if control.is_some_and(|c| c.is_cancelled()) {
            return Err(super::control::CANCELLED.into());
        }
        if started.elapsed() >= Duration::from_secs(30) {
            return Err("extension invocation timeout: exceeded 30 seconds".into());
        }
        if status.is_none() {
            status = child.0.try_wait().map_err(|e| e.to_string())?;
            if status.is_some() {
                // A leader may exit while descendants retain pipes or plan later
                // side effects. Kill its remaining group immediately, before drain.
                unsafe {
                    libc::kill(-(child.0.id() as i32), libc::SIGKILL);
                }
                stdin.take();
            }
        }
        if let Some(writer) = stdin.as_mut() {
            if written < input.len() {
                match writer.write(&input[written..]) {
                    Ok(n) => written += n,
                    Err(e)
                        if e.kind() == std::io::ErrorKind::WouldBlock
                            || e.kind() == std::io::ErrorKind::Interrupted => {}
                    Err(e) => return Err(format!("extension stdin: {e}")),
                }
            }
            if written == input.len() {
                stdin.take();
            }
        }
        let done_out = drain(&mut stdout, &mut out)?;
        let done_err = drain(&mut stderr, &mut err)?;
        if out.len() + err.len() > LIMIT {
            return Err("extension combined output exceeds 1 MiB".into());
        }
        if let Some(status) = status {
            if done_out && done_err {
                if status.success() {
                    return Ok(String::from_utf8_lossy(&out).into_owned());
                }
                return Err(format!(
                    "extension {} {} exited {status}",
                    extension.manifest.name,
                    args.join(" ")
                ));
            }
        }
        std::thread::sleep(Duration::from_millis(10));
    })();
    // Terminate/reap before diagnostics: a blocked stderr consumer must not
    // leave an active invocation or its descendants alive after failure.
    drop(child);
    if !err.is_empty() {
        eprint!("{}", String::from_utf8_lossy(&err));
    }
    if result.is_err() && !out.is_empty() {
        eprint!("{}", String::from_utf8_lossy(&out));
    }
    result
}
pub struct Runtime {
    extensions: Vec<Extension>,
    initialized: usize,
    pub failed: AtomicBool,
    sequence: AtomicU64,
}
impl Runtime {
    pub fn load(cwd: &Path) -> Result<Self, String> {
        Ok(Self {
            extensions: load_roots(&super::resources::roots(cwd, "extensions")?)?,
            initialized: 0,
            failed: AtomicBool::new(false),
            sequence: AtomicU64::new(0),
        })
    }
    pub fn start(
        &mut self,
        cwd: &Path,
        control: Option<&super::control::TurnControl>,
    ) -> Result<(), String> {
        for extension in &self.extensions {
            let text = invoke(extension, cwd, &["init"], b"", control)?;
            self.initialized += 1;
            if !text.is_empty() {
                eprint!("{text}");
            }
        }
        Ok(())
    }
    pub fn tools(&self, mut tools: Value) -> Value {
        for extension in &self.extensions {
            for tool in &extension.manifest.tools {
                tools.as_array_mut().unwrap().push(json!({"type":"function","function":{"name":tool.name,"description":tool.description,"parameters":tool.parameters}}));
            }
        }
        tools
    }
    pub fn frame(&self, kind: &str, mut fields: Value, request_id: &str) -> Value {
        fields["type"] = json!(kind);
        fields["seq"] = json!(self.sequence.fetch_add(1, Ordering::Relaxed) + 1);
        fields["request_id"] = json!(request_id);
        fields
    }
    pub fn event(
        &self,
        cwd: &Path,
        kind: &str,
        payload: &Value,
        control: Option<&super::control::TurnControl>,
    ) -> Result<(), String> {
        let bytes = serde_json::to_vec(payload).map_err(|e| e.to_string())?;
        for extension in &self.extensions[..self.initialized] {
            if extension.manifest.events.iter().any(|s| s == kind) {
                match invoke(extension, cwd, &["event", kind], &bytes, control) {
                    Ok(text) => {
                        if !text.is_empty() {
                            eprint!("{text}");
                        }
                    }
                    Err(e) => {
                        self.failed.store(true, Ordering::Release);
                        return Err(format!("extension hook {kind}: {e}"));
                    }
                }
            }
        }
        Ok(())
    }
    pub fn dispatch(
        &self,
        cwd: &Path,
        name: &str,
        input: &str,
        control: Option<&super::control::TurnControl>,
    ) -> Option<String> {
        for extension in &self.extensions[..self.initialized] {
            if extension.manifest.tools.iter().any(|t| t.name == name) {
                return Some(match serde_json::from_str::<Value>(input) {
                    Err(e) => format!("extension tool invalid JSON: {e}"),
                    Ok(_) => {
                        match invoke(extension, cwd, &["tool", name], input.as_bytes(), control) {
                            Ok(s) => s,
                            Err(e) => {
                                eprintln!("extension tool {name}: {e}");
                                format!("error: {e}")
                            }
                        }
                    }
                });
            }
        }
        None
    }
    pub fn shutdown(&self, cwd: &Path) -> Result<(), String> {
        let mut failures = Vec::new();
        for extension in self.extensions[..self.initialized].iter().rev() {
            match invoke(extension, cwd, &["shutdown"], b"", None) {
                Ok(text) => {
                    if !text.is_empty() {
                        eprint!("{text}");
                    }
                }
                Err(e) => failures.push(e),
            }
        }
        if failures.is_empty() {
            Ok(())
        } else {
            Err(format!("extension cleanup failed: {}", failures.join("; ")))
        }
    }
}
