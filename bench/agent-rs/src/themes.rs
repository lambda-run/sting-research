//! Explicit native four-slot true-color themes; never used by automation.
use serde::Deserialize;
use std::path::Path;
use std::sync::{Arc, Mutex};
#[derive(Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Theme {
    pub name: String,
    colors: Colors,
}
#[derive(Clone, Deserialize)]
#[serde(deny_unknown_fields)]
struct Colors {
    accent: String,
    text: String,
    #[serde(rename = "toolTitle")]
    tool_title: String,
    error: String,
}
#[derive(Clone, Default)]
pub struct State(Arc<Mutex<Option<Theme>>>);
pub fn parse(name: &str, text: &str) -> Result<Theme, String> {
    if !super::resources::valid_name(name) {
        return Err("invalid theme name".into());
    }
    let theme: Theme = serde_json::from_str(text).map_err(|e| format!("invalid theme: {e}"))?;
    if theme.name != name {
        return Err("theme name must match its resource filename".into());
    }
    for color in [
        &theme.colors.accent,
        &theme.colors.text,
        &theme.colors.tool_title,
        &theme.colors.error,
    ] {
        if color.len() != 7
            || !color.starts_with('#')
            || !color[1..].bytes().all(|b| b.is_ascii_hexdigit())
        {
            return Err("theme colors require six hexadecimal digits prefixed with #".into());
        }
    }
    Ok(theme)
}
impl State {
    pub fn select(&self, cwd: &Path, name: &str) -> Result<(), String> {
        let theme = if name == "off" {
            None
        } else {
            if !super::resources::valid_name(name) {
                return Err("invalid theme name".into());
            }
            let (text, _) =
                super::resources::find(cwd, "themes", Path::new(&format!("{name}.json")))?;
            Some(parse(name, &text)?)
        };
        *self.0.lock().unwrap() = theme;
        Ok(())
    }
    pub fn paint(&self, slot: &str, text: &str) -> String {
        let guard = self.0.lock().unwrap();
        let Some(theme) = guard.as_ref() else {
            return text.into();
        };
        let color = match slot {
            "text" => &theme.colors.text,
            "toolTitle" => &theme.colors.tool_title,
            "error" => &theme.colors.error,
            _ => &theme.colors.accent,
        };
        let r = u8::from_str_radix(&color[1..3], 16).unwrap();
        let g = u8::from_str_radix(&color[3..5], 16).unwrap();
        let b = u8::from_str_radix(&color[5..7], 16).unwrap();
        format!("\x1b[38;2;{r};{g};{b}m{text}\x1b[0m")
    }
}
