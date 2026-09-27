//! Pinned resource bundles, installed without running lifecycle scripts.
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;
use std::ffi::CString;
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Write};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

const MAX_BUNDLE: u64 = 8 * 1024 * 1024;
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Bundle {
    schema_version: u32,
    pub name: String,
    pub version: String,
    pub files: Vec<Entry>,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Entry {
    pub path: String,
    pub content: String,
    #[serde(default)]
    pub executable: bool,
}

pub fn bounded_read(path: &Path, limit: u64) -> Result<Vec<u8>, String> {
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .map_err(|e| format!("{}: {e}", path.display()))?;
    let meta = file.metadata().map_err(|e| e.to_string())?;
    if !meta.is_file() || meta.len() > limit {
        return Err(format!(
            "{} must be a regular file at most {limit} bytes",
            path.display()
        ));
    }
    let mut bytes = Vec::new();
    file.take(limit + 1)
        .read_to_end(&mut bytes)
        .map_err(|e| e.to_string())?;
    if bytes.len() as u64 > limit {
        return Err("resource exceeds size limit".into());
    }
    Ok(bytes)
}
fn sha256(bytes: &[u8]) -> String {
    ring::digest::digest(&ring::digest::SHA256, bytes)
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}
fn name_file(value: &str, suffix: &str) -> bool {
    value
        .strip_suffix(suffix)
        .is_some_and(super::resources::valid_name)
}
fn allowed_path(path: &str, executable: bool) -> bool {
    if path.contains('\\') || path.contains('\0') {
        return false;
    }
    let parts: Vec<_> = path.split('/').collect();
    if parts
        .iter()
        .any(|s| s.is_empty() || *s == "." || *s == "..")
    {
        return false;
    }
    match parts.as_slice() {
        ["prompts", name] => !executable && name_file(name, ".md"),
        ["skills", name, "SKILL.md"] => !executable && super::resources::valid_name(name),
        ["themes", name] | ["extensions", name] => !executable && name_file(name, ".json"),
        ["extensions", "bin", name] => super::resources::valid_name(name),
        _ => false,
    }
}
fn parse(bytes: &[u8]) -> Result<Bundle, String> {
    let bundle: Bundle =
        serde_json::from_slice(bytes).map_err(|e| format!("invalid bundle: {e}"))?;
    if bundle.schema_version != 1 || !super::resources::valid_name(&bundle.name) {
        return Err("unsupported bundle schema or invalid package name".into());
    }
    if bundle.version.is_empty()
        || bundle.version.len() > 64
        || !bundle
            .version
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'-')
    {
        return Err("package version must be 1-64 safe ASCII characters".into());
    }
    if bundle.files.len() > 64 {
        return Err("package exceeds 64 files".into());
    }
    let mut names = BTreeSet::new();
    for file in &bundle.files {
        if !allowed_path(&file.path, file.executable) || !names.insert(&file.path) {
            return Err(format!("invalid or duplicate package path: {}", file.path));
        }
        if file.content.len() > 1024 * 1024 {
            return Err(format!("package file exceeds 1 MiB: {}", file.path));
        }
    }
    Ok(bundle)
}
fn ensure_dir(path: &Path, create: bool) -> Result<(), String> {
    match fs::symlink_metadata(path) {
        Ok(meta) if meta.is_dir() && !meta.file_type().is_symlink() => Ok(()),
        Ok(_) => Err(format!(
            "package path must be a directory, not a link: {}",
            path.display()
        )),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound && create => {
            match fs::create_dir(path) {
                Ok(()) => fs::set_permissions(path, fs::Permissions::from_mode(0o700))
                    .map_err(|e| e.to_string()),
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => ensure_dir(path, false),
                Err(e) => Err(e.to_string()),
            }
        }
        Err(e) => Err(format!("{}: {e}", path.display())),
    }
}
fn base(cwd: &Path, create: bool) -> Result<Option<PathBuf>, String> {
    let root = cwd.canonicalize().map_err(|e| format!("project: {e}"))?;
    for path in [root.join(".pi"), root.join(".pi/packages")] {
        if !create
            && fs::symlink_metadata(&path).is_err_and(|e| e.kind() == std::io::ErrorKind::NotFound)
        {
            return Ok(None);
        }
        ensure_dir(&path, create)?;
    }
    Ok(Some(root.join(".pi/packages")))
}
fn lock(root: &Path) -> Result<File, String> {
    let file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(root.join(".lock"))
        .map_err(|e| format!("package lock: {e}"))?;
    if !file.metadata().map_err(|e| e.to_string())?.is_file() {
        return Err("package lock is not a regular file".into());
    }
    file.try_lock()
        .map_err(|e| format!("packages are in use: {e}"))?;
    Ok(file)
}
fn write_new(path: &Path, bytes: &[u8], executable: bool) -> Result<(), String> {
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(if executable { 0o700 } else { 0o600 })
        .custom_flags(libc::O_NOFOLLOW)
        .open(path)
        .map_err(|e| format!("{}: {e}", path.display()))?;
    file.write_all(bytes)
        .and_then(|()| file.sync_all())
        .map_err(|e| e.to_string())
}
fn publish(from: &Path, to: &Path) -> Result<(), String> {
    let from = CString::new(from.as_os_str().as_bytes()).map_err(|_| "invalid staging path")?;
    let to = CString::new(to.as_os_str().as_bytes()).map_err(|_| "invalid package path")?;
    if unsafe {
        libc::renameat2(
            libc::AT_FDCWD,
            from.as_ptr(),
            libc::AT_FDCWD,
            to.as_ptr(),
            libc::RENAME_NOREPLACE,
        )
    } == -1
    {
        return Err(format!(
            "package publish (refusing overwrite): {}",
            std::io::Error::last_os_error()
        ));
    }
    Ok(())
}
fn staging(root: &Path, kind: &str) -> Result<PathBuf, String> {
    static SEQUENCE: AtomicU64 = AtomicU64::new(0);
    for _ in 0..100 {
        let path = root.join(format!(
            ".{kind}-{}-{}",
            std::process::id(),
            SEQUENCE.fetch_add(1, Ordering::Relaxed)
        ));
        match fs::create_dir(&path) {
            Ok(()) => {
                fs::set_permissions(&path, fs::Permissions::from_mode(0o700))
                    .map_err(|e| e.to_string())?;
                return Ok(path);
            }
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
            Err(e) => return Err(e.to_string()),
        }
    }
    Err("cannot create package staging directory".into())
}
fn actual_paths(
    dir: &Path,
    root: &Path,
    paths: &mut BTreeSet<String>,
    dirs: &mut BTreeSet<String>,
) -> Result<(), String> {
    for entry in fs::read_dir(dir).map_err(|e| e.to_string())? {
        let entry = entry.map_err(|e| e.to_string())?;
        let meta = fs::symlink_metadata(entry.path()).map_err(|e| e.to_string())?;
        let path = entry.path();
        let relative = path
            .strip_prefix(root)
            .unwrap()
            .to_str()
            .ok_or("package path is not UTF-8")?
            .to_string();
        if paths.len() + dirs.len() >= 256 || Path::new(&relative).components().count() > 4 {
            return Err("installed package tree exceeds native resource bounds".into());
        }
        if meta.file_type().is_symlink() {
            return Err(format!("package contains a symlink: {relative}"));
        }
        if meta.is_dir() {
            dirs.insert(relative);
            actual_paths(&path, root, paths, dirs)?;
        } else if meta.is_file() {
            paths.insert(relative);
        } else {
            return Err("package contains a special file".into());
        }
    }
    Ok(())
}
fn verify(root: &Path) -> Result<(Bundle, String), String> {
    ensure_dir(root, false)?;
    let bytes = bounded_read(&root.join(".bundle.json"), MAX_BUNDLE)?;
    let pin = String::from_utf8(bounded_read(&root.join(".sha256"), 128)?)
        .map_err(|_| "invalid stored package pin")?;
    let pin = pin.trim().to_string();
    if pin.len() != 64 || pin != sha256(&bytes) {
        return Err("stored bundle SHA256 does not match its pin".into());
    }
    let bundle = parse(&bytes)?;
    if root.file_name().and_then(|s| s.to_str()) != Some(bundle.name.as_str()) {
        return Err("installed package name does not match metadata".into());
    }
    let mut expected = BTreeSet::from([".bundle.json".into(), ".sha256".into()]);
    let mut expected_dirs = BTreeSet::new();
    for file in &bundle.files {
        expected.insert(file.path.clone());
        let mut parent = Path::new(&file.path).parent();
        while let Some(path) = parent.filter(|p| !p.as_os_str().is_empty()) {
            expected_dirs.insert(path.to_str().unwrap().to_string());
            parent = path.parent();
        }
    }
    let mut paths = BTreeSet::new();
    let mut dirs = BTreeSet::new();
    actual_paths(root, root, &mut paths, &mut dirs)?;
    if paths != expected || dirs != expected_dirs {
        return Err("installed package contains missing or unexpected files/directories".into());
    }
    for file in &bundle.files {
        let path = root.join(&file.path);
        if bounded_read(&path, 1024 * 1024)? != file.content.as_bytes() {
            return Err(format!(
                "installed package file was modified: {}",
                file.path
            ));
        }
        let mode = fs::symlink_metadata(&path)
            .map_err(|e| e.to_string())?
            .permissions()
            .mode()
            & 0o777;
        if mode != if file.executable { 0o700 } else { 0o600 } {
            return Err(format!(
                "installed package permissions changed: {}",
                file.path
            ));
        }
    }
    Ok((bundle, pin))
}

pub fn roots(cwd: &Path) -> Result<Vec<PathBuf>, String> {
    let Some(root) = base(cwd, false)? else {
        return Ok(Vec::new());
    };
    let mut paths = Vec::new();
    for entry in fs::read_dir(&root).map_err(|e| e.to_string())? {
        let entry = entry.map_err(|e| e.to_string())?;
        let name = entry
            .file_name()
            .into_string()
            .map_err(|_| "package name is not UTF-8")?;
        if name.starts_with('.') {
            continue;
        }
        if !super::resources::valid_name(&name) {
            return Err(format!("invalid installed package name: {name}"));
        }
        verify(&entry.path())?;
        paths.push(entry.path());
    }
    paths.sort();
    Ok(paths)
}
pub fn list(cwd: &Path) -> Result<(), String> {
    let Some(root) = base(cwd, false)? else {
        return Ok(());
    };
    let _lock = lock(&root)?;
    for path in roots(cwd)? {
        let (bundle, pin) = verify(&path)?;
        println!("{}\t{}\t{}", bundle.name, bundle.version, pin);
    }
    Ok(())
}
pub fn install(cwd: &Path, path: &Path, pin: &str) -> Result<(), String> {
    if pin.len() != 64 || !pin.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err("--sha256 requires exactly 64 hexadecimal digits".into());
    }
    let bytes = bounded_read(path, MAX_BUNDLE)?;
    if sha256(&bytes) != pin.to_ascii_lowercase() {
        return Err("bundle SHA256 mismatch".into());
    }
    let bundle = parse(&bytes)?;
    let root = base(cwd, true)?.unwrap();
    let _lock = lock(&root)?;
    if fs::symlink_metadata(root.join(&bundle.name)).is_ok() {
        return Err("package already installed; remove explicitly before installing".into());
    }
    let stage = staging(&root, "stage")?;
    let result = (|| {
        for file in &bundle.files {
            let target = stage.join(&file.path);
            let mut dir = stage.clone();
            for component in Path::new(&file.path).parent().unwrap().components() {
                dir.push(component);
                ensure_dir(&dir, true)?;
            }
            write_new(&target, file.content.as_bytes(), file.executable)?;
        }
        write_new(&stage.join(".bundle.json"), &bytes, false)?;
        write_new(
            &stage.join(".sha256"),
            format!("{}\n", sha256(&bytes)).as_bytes(),
            false,
        )?;
        super::resources::validate_package(&stage, &bundle)?;
        sync_tree(&stage)?;
        publish(&stage, &root.join(&bundle.name))?;
        File::open(&root)
            .and_then(|f| f.sync_all())
            .map_err(|e| format!("package published; directory durability uncertain: {e}"))?;
        println!(
            "Installed {} {} {}",
            bundle.name,
            bundle.version,
            pin.to_ascii_lowercase()
        );
        Ok(())
    })();
    if stage.exists() {
        let _ = fs::remove_dir_all(&stage);
    }
    result
}
pub fn remove(cwd: &Path, name: &str) -> Result<(), String> {
    if !super::resources::valid_name(name) {
        return Err("invalid package name".into());
    }
    let root = base(cwd, false)?.ok_or("package is not installed")?;
    let _lock = lock(&root)?;
    let path = root.join(name);
    verify(&path)?;
    let tomb = staging(&root, "remove")?;
    fs::remove_dir(&tomb).map_err(|e| e.to_string())?;
    publish(&path, &tomb)?;
    fs::remove_dir_all(&tomb).map_err(|e| format!("package unlinked but cleanup failed: {e}"))?;
    File::open(&root)
        .and_then(|f| f.sync_all())
        .map_err(|e| format!("package removed; directory durability uncertain: {e}"))?;
    println!("Removed {name}");
    Ok(())
}

fn sync_tree(root: &Path) -> Result<(), String> {
    for entry in fs::read_dir(root).map_err(|e| e.to_string())? {
        let entry = entry.map_err(|e| e.to_string())?;
        if entry.file_type().map_err(|e| e.to_string())?.is_dir() {
            sync_tree(&entry.path())?;
        }
    }
    File::open(root)
        .and_then(|f| f.sync_all())
        .map_err(|e| format!("staged package fsync: {e}"))
}
