//! Project-scoped Pi-style resources. Parsing never invokes a shell.
use std::collections::BTreeMap;
use std::fs::{self, OpenOptions};
use std::io::Read;
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};

const MAX_FILE: u64 = 1024 * 1024;
pub const CATALOG_MARKER: &str = "Available project skills (.pi/skills; metadata only):";

pub fn valid_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 64
        && name
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
}

/// Shell-like words, limited to grouping and escaping: no expansion/execution.
pub fn words(input: &str) -> Result<Vec<String>, String> {
    let mut out = Vec::new();
    let mut word = String::new();
    let mut quote = None;
    let mut escaped = false;
    let mut started = false;
    for c in input.chars() {
        if escaped {
            word.push(c);
            escaped = false;
            started = true;
            continue;
        }
        if c == '\\' && quote != Some('\'') {
            escaped = true;
            started = true;
            continue;
        }
        if let Some(q) = quote {
            if c == q {
                quote = None;
            } else {
                word.push(c);
            }
            continue;
        }
        if c == '\'' || c == '"' {
            quote = Some(c);
            started = true;
        } else if c.is_whitespace() {
            if started {
                out.push(std::mem::take(&mut word));
                started = false;
            }
        } else {
            word.push(c);
            started = true;
        }
    }
    if escaped || quote.is_some() {
        return Err("unterminated quote or backslash in command arguments".into());
    }
    if started {
        out.push(word);
    }
    Ok(out)
}

pub fn roots(cwd: &Path, kind: &str) -> Result<Vec<PathBuf>, String> {
    let cwd = cwd.canonicalize().map_err(|e| format!("project: {e}"))?;
    let mut bases = vec![cwd.join(".pi")];
    bases.extend(super::packages::roots(&cwd)?);
    let mut result = Vec::new();
    for base in bases {
        let path = base.join(kind);
        match fs::symlink_metadata(&path) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => continue,
            Err(e) => return Err(format!("{}: {e}", path.display())),
            Ok(_) => {}
        }
        let canonical = path.canonicalize().map_err(|e| e.to_string())?;
        if !canonical.starts_with(&base) || !canonical.is_dir() {
            return Err(format!(
                "resource directory escapes its root: {}",
                path.display()
            ));
        }
        result.push(canonical);
    }
    Ok(result)
}
pub fn find(cwd: &Path, kind: &str, relative: &Path) -> Result<(String, PathBuf), String> {
    for root in roots(cwd, kind)? {
        match fs::symlink_metadata(root.join(relative)) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => continue,
            Err(e) => return Err(e.to_string()),
            Ok(_) => return read_resource(&root, relative),
        }
    }
    Err(format!("missing {kind} resource: {}", relative.display()))
}

pub fn read_resource(root: &Path, relative: &Path) -> Result<(String, PathBuf), String> {
    let path = root
        .join(relative)
        .canonicalize()
        .map_err(|e| format!("{}: {e}", root.join(relative).display()))?;
    if !path.starts_with(root) {
        return Err("resource symlink escapes its project resource directory".into());
    }
    let mut file = OpenOptions::new()
        .read(true)
        .custom_flags(0x20000 | 0x800)
        .open(&path)
        .map_err(|e| format!("{}: {e}", path.display()))?;
    let meta = file
        .metadata()
        .map_err(|e| format!("resource metadata: {e}"))?;
    if !meta.is_file() || meta.len() > MAX_FILE {
        return Err("resource must be a regular UTF-8 file no larger than 1 MiB".into());
    }
    let mut bytes = Vec::new();
    (&mut file)
        .take(MAX_FILE + 1)
        .read_to_end(&mut bytes)
        .map_err(|e| format!("resource read: {e}"))?;
    if bytes.len() as u64 > MAX_FILE {
        return Err("resource exceeds 1 MiB".into());
    }
    let text = String::from_utf8(bytes).map_err(|_| "resource is not UTF-8")?;
    Ok((text, path))
}

/// Frontmatter is intentionally limited to top-level scalar fields and indented
/// block scalars. Unsupported structures fail clearly rather than being guessed.
fn frontmatter(text: &str, required: bool) -> Result<(BTreeMap<String, String>, String), String> {
    let normalized = text.replace("\r\n", "\n");
    let Some(rest) = normalized.strip_prefix("---\n") else {
        if required {
            return Err("SKILL.md requires YAML frontmatter with name and description".into());
        }
        return Ok((BTreeMap::new(), normalized));
    };
    let lines: Vec<_> = rest.split('\n').collect();
    let end = lines
        .iter()
        .position(|line| *line == "---" || *line == "...")
        .ok_or("unterminated resource frontmatter")?;
    let mut fields = BTreeMap::new();
    let mut index = 0;
    while index < end {
        let line = lines[index];
        index += 1;
        if line.trim().is_empty() || line.trim_start().starts_with('#') {
            continue;
        }
        if line.starts_with(char::is_whitespace) {
            return Err("unsupported indented frontmatter field".into());
        }
        let (key, value) = line
            .split_once(':')
            .ok_or("frontmatter fields must be key: value")?;
        let key = key.trim();
        if key.is_empty()
            || !key
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
        {
            return Err("invalid frontmatter field name".into());
        }
        let value = value.trim();
        let parsed = if matches!(value, ">" | ">-" | ">+" | "|" | "|-" | "|+") {
            let mut block = Vec::new();
            while index < end
                && (lines[index].starts_with(char::is_whitespace) || lines[index].is_empty())
            {
                block.push(lines[index].trim());
                index += 1;
            }
            block
                .join(if value.starts_with('>') { " " } else { "\n" })
                .trim()
                .to_string()
        } else if value.starts_with('"') {
            serde_json::from_str::<String>(value)
                .map_err(|_| "invalid double-quoted frontmatter scalar")?
        } else if value.starts_with('\'') {
            if !value.ends_with('\'') || value.len() < 2 {
                return Err("invalid single-quoted frontmatter scalar".into());
            }
            value[1..value.len() - 1].replace("''", "'")
        } else {
            if value.starts_with(['[', '{', '&', '*', '!']) {
                return Err("frontmatter supports scalar values only".into());
            }
            value.split(" #").next().unwrap_or("").trim().to_string()
        };
        if fields.insert(key.into(), parsed).is_some() {
            return Err(format!("duplicate frontmatter field: {key}"));
        }
    }
    Ok((fields, lines[end + 1..].join("\n")))
}

pub struct Skill {
    pub name: String,
    pub description: String,
    pub disabled: bool,
    body: String,
    directory: PathBuf,
}

fn load_skill(cwd: &Path, name: &str) -> Result<Skill, String> {
    if !valid_name(name) {
        return Err("skill name must be 1-64 lowercase letters, digits or hyphens".into());
    }
    let (text, path) = find(cwd, "skills", &Path::new(name).join("SKILL.md"))?;
    parse_skill(name, &text, &path)
}
fn parse_skill(name: &str, text: &str, path: &Path) -> Result<Skill, String> {
    let (fields, body) = frontmatter(&text, true)?;
    if fields.get("name").map(String::as_str) != Some(name) {
        return Err(format!(
            "skill frontmatter name must match directory {name}"
        ));
    }
    let description = fields
        .get("description")
        .filter(|s| !s.trim().is_empty())
        .ok_or("skill description is required")?
        .clone();
    let disabled = match fields.get("disable-model-invocation").map(String::as_str) {
        None | Some("false") => false,
        Some("true") => true,
        _ => return Err("disable-model-invocation must be true or false".into()),
    };
    Ok(Skill {
        name: name.into(),
        description,
        disabled,
        body,
        directory: path.parent().unwrap().into(),
    })
}

pub fn skills(cwd: &Path) -> Result<Vec<Skill>, String> {
    let mut result = BTreeMap::new();
    for root in roots(cwd, "skills")? {
        let mut entries: Vec<_> = fs::read_dir(&root)
            .map_err(|e| e.to_string())?
            .collect::<Result<_, _>>()
            .map_err(|e| e.to_string())?;
        entries.sort_by_key(|e| e.file_name());
        for entry in entries {
            let name = entry
                .file_name()
                .into_string()
                .map_err(|_| "skill name is not UTF-8")?;
            if name.starts_with('.') {
                continue;
            }
            let resolved = entry.path().canonicalize().map_err(|e| e.to_string())?;
            if !resolved.starts_with(&root) {
                return Err("skill symlink escapes resource root".into());
            }
            if !resolved.is_dir() {
                continue;
            }
            if !valid_name(&name) {
                return Err(format!("invalid skill name: {name}"));
            }
            if result.contains_key(&name) {
                continue;
            }
            let (text, path) = read_resource(&root, &Path::new(&name).join("SKILL.md"))?;
            result.insert(name.clone(), parse_skill(&name, &text, &path)?);
        }
    }
    Ok(result.into_values().collect())
}

pub fn validate_package(root: &Path, bundle: &super::packages::Bundle) -> Result<(), String> {
    for file in &bundle.files {
        let parts: Vec<_> = file.path.split('/').collect();
        match parts.as_slice() {
            ["prompts", _] => {
                frontmatter(&file.content, false)?;
            }
            ["skills", name, "SKILL.md"] => {
                parse_skill(name, &file.content, &root.join(&file.path))?;
            }
            ["themes", name] => {
                super::themes::parse(name.strip_suffix(".json").unwrap(), &file.content)?;
            }
            _ => {}
        }
    }
    if root.join("extensions").exists() {
        super::extensions::load_roots(&[root.join("extensions")])?;
    }
    Ok(())
}

pub fn catalog(cwd: &Path) -> Result<String, String> {
    let entries = skills(cwd)?;
    let mut text = String::new();
    for skill in entries.iter().filter(|s| !s.disabled) {
        if text.is_empty() {
            text.push_str(&format!("\n\n{CATALOG_MARKER}\n"));
        }
        text.push_str(&format!(
            "- {}: {}\n",
            skill.name,
            skill.description.replace('\n', " ")
        ));
    }
    Ok(text)
}

fn substitute(body: &str, args: &[String]) -> String {
    let mut result = String::new();
    let mut rest = body;
    while let Some(index) = rest.find('$') {
        result.push_str(&rest[..index]);
        rest = &rest[index + 1..];
        if let Some(tail) = rest.strip_prefix("ARGUMENTS") {
            result.push_str(&args.join(" "));
            rest = tail;
        } else if let Some(tail) = rest.strip_prefix('@') {
            result.push_str(&args.join(" "));
            rest = tail;
        } else if rest
            .as_bytes()
            .first()
            .is_some_and(|b| (b'1'..=b'9').contains(b))
        {
            let n = (rest.as_bytes()[0] - b'1') as usize;
            if let Some(arg) = args.get(n) {
                result.push_str(arg);
            }
            rest = &rest[1..];
        } else {
            result.push('$');
        }
    }
    result.push_str(rest);
    result
}

pub fn expand(cwd: &Path, prompt: &str) -> Result<String, String> {
    let trimmed = prompt.trim_start();
    let command = trimmed.split_whitespace().next().unwrap_or("");
    if command == "/template" {
        let words = words(trimmed)?;
        let name = words.get(1).ok_or("usage: /template NAME [ARGS]")?;
        if !valid_name(name) {
            return Err("template name must be 1-64 lowercase letters, digits or hyphens".into());
        }
        let (text, _) = find(cwd, "prompts", Path::new(&format!("{name}.md")))?;
        let (_, body) = frontmatter(&text, false)?;
        Ok(substitute(&body, &words[2..]))
    } else if let Some(name) = command.strip_prefix("/skill:") {
        let skill = load_skill(cwd, name)?;
        let request = trimmed[command.len()..].trim();
        Ok(format!(
            "Skill: {}\nSkill directory: {}\n\n{}\n\nUser request:\n{}",
            skill.name,
            skill.directory.display(),
            skill.body,
            request
        ))
    } else {
        Ok(prompt.into())
    }
}
