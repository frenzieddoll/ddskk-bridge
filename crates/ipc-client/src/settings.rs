//! The settings an application's IME needs when Emacs is not running, kept
//! in `settings.json` from the last time it was: the keys (one of them
//! starts Emacs), the looks, and the applications without the IME.
//!
//! The launcher writes the file. On Windows it also answers applications
//! from it; the fcitx5 addon reads it itself.

use std::path::{Path, PathBuf};

use ddskk_bridge_protocol::{AppSettings, ConfigStatus, FrontendSettings};
use regex::RegexBuilder;
use serde::{Deserialize, Serialize};

#[derive(Debug, Default, Serialize, Deserialize)]
pub struct Saved {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    frontend: Option<FrontendSettings>,
    #[serde(default)]
    disabled_applications: Vec<String>,
    /// What was wrong with the settings, for the user.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub errors: Vec<String>,
}

impl Saved {
    /// What to keep of Emacs's answer; `None` if it has no settings (an
    /// older ddskk-server.el).
    pub fn from_config(config: &ConfigStatus) -> Option<Saved> {
        Some(Saved {
            disabled_applications: config.disabled_applications.clone()?,
            frontend: config.frontend.clone(),
            errors: config.errors.clone(),
        })
    }

    /// The file on Linux, where the log's directory is gone after logging
    /// out: `$XDG_STATE_HOME/ddskk-bridge/settings.json`.
    #[cfg(target_os = "linux")]
    pub fn default_file() -> Option<PathBuf> {
        let base = std::env::var_os("XDG_STATE_HOME")
            .map(PathBuf::from)
            .filter(|dir| dir.is_absolute())
            .or_else(|| Some(Path::new(&std::env::var_os("HOME")?).join(".local/state")))?;
        Some(base.join("ddskk-bridge").join("settings.json"))
    }

    /// The file on Windows, next to the log.
    pub fn file(log: &Path) -> PathBuf {
        log.with_file_name("settings.json")
    }

    pub fn load(file: &Path) -> Option<Saved> {
        serde_json::from_str(&std::fs::read_to_string(file).ok()?).ok()
    }

    pub fn save(&self, file: &Path) -> Result<(), String> {
        let text = serde_json::to_string(self).map_err(|e| e.to_string())?;
        if let Some(dir) = file.parent() {
            std::fs::create_dir_all(dir).map_err(|e| format!("{}: {e}", dir.display()))?;
        }
        // Replaced whole: a client may be asking for it right now.
        let new = file.with_extension("json.new");
        std::fs::write(&new, text)
            .and_then(|()| std::fs::rename(&new, file))
            .map_err(|e| format!("{}: {e}", file.display()))
    }

    /// The answer for the application whose executable is `exe`.
    pub fn for_application(self, exe: &str) -> AppSettings {
        AppSettings {
            disabled: Some(self.disabled_applications.iter().any(|p| matches(p, exe))),
            frontend: self.frontend,
        }
    }
}

/// Whether `pattern` matches in `name`, ignoring case. Emacs checked and
/// translated the pattern (`ddskk-bridge-frontend-translate-regexp`); one
/// that is wrong all the same matches nothing.
fn matches(pattern: &str, name: &str) -> bool {
    RegexBuilder::new(pattern)
        .case_insensitive(true)
        .build()
        .is_ok_and(|r| r.is_match(name))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The same table as the ERT test: Emacs and we must agree.
    #[test]
    fn matches_like_emacs() {
        let table = include_str!("../../../tests/fixtures/application-regexps.txt");
        let mut count = 0;
        for line in table
            .lines()
            .filter(|l| !l.is_empty() && !l.starts_with('#'))
        {
            let [_, pattern, name, expected] = line.split('\t').collect::<Vec<_>>()[..] else {
                panic!("bad line {line:?}");
            };
            assert!(RegexBuilder::new(pattern).build().is_ok(), "{line}");
            assert_eq!(matches(pattern, name), expected == "t", "{line}");
            count += 1;
        }
        assert!(count > 20);
    }

    #[test]
    fn answers_per_application() {
        let saved = || Saved {
            frontend: Some(FrontendSettings::default()),
            disabled_applications: vec![r"\Aemacs".into(), "(".into()],
            errors: Vec::new(),
        };
        assert_eq!(saved().for_application("Emacs.exe").disabled, Some(true));
        let other = saved().for_application("notepad.exe");
        assert_eq!(other.disabled, Some(false));
        assert!(other.frontend.is_some());
    }
}
