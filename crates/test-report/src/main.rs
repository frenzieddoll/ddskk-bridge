//! The results of `tests/run-all.sh` and `tests\run-all.ps1`, side by side.
//!
//! `collect` turns the logs of one run into one file, in the same form on
//! every OS; `show` prints one or more of those files as a table, and the
//! cases that did not simply pass; `share` exchanges them through a branch
//! of the remote. What should have run comes from
//! tests/fixtures, so a test that stopped halfway shows as such.

mod logs;
mod share;
mod show;

use std::fs;
use std::path::{Path, PathBuf};
use std::process::ExitCode;

const USAGE: &str = "usage: ddskk-bridge-test-report collect --os NAME --logs DIR --fixtures DIR --out FILE [--info KEY=VALUE]...
       ddskk-bridge-test-report share FILE
       ddskk-bridge-test-report show FILE...";

/// Worst last: several results of one case count as the worst.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Outcome {
    Ok,
    /// Differs, as documented.
    Known,
    /// Cannot be tested there.
    Skip,
    /// Should have run, but nothing was said of it.
    Missing,
    Fail,
}

impl Outcome {
    const ALL: [Outcome; 5] = [
        Outcome::Ok,
        Outcome::Known,
        Outcome::Skip,
        Outcome::Missing,
        Outcome::Fail,
    ];

    fn word(self) -> &'static str {
        match self {
            Outcome::Ok => "ok",
            Outcome::Known => "known",
            Outcome::Skip => "skip",
            Outcome::Missing => "missing",
            Outcome::Fail => "FAIL",
        }
    }

    fn parse(word: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|o| o.word() == word)
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Entry {
    /// What is tested, e.g. `e2e` (one of `show::SUITES`).
    pub suite: String,
    /// Through what, e.g. `cli`, `fcitx5`, `x11-gtk4`, `richedit`.
    pub place: String,
    pub outcome: Outcome,
    pub case: String,
    pub reason: String,
}

/// One run on one OS.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Results {
    /// `os` first, then what `--info` gave.
    pub info: Vec<(String, String)>,
    pub entries: Vec<Entry>,
}

impl Results {
    pub fn info(&self, key: &str) -> &str {
        self.info
            .iter()
            .find(|(k, _)| k == key)
            .map_or("?", |(_, v)| v)
    }

    fn to_text(&self) -> String {
        let clean = |s: &str| s.replace(['\t', '\n', '\r'], " ");
        let mut text = String::new();
        for (key, value) in &self.info {
            text += &format!("# {key}: {}\n", clean(value));
        }
        for e in &self.entries {
            text += &format!(
                "{}\t{}\t{}\t{}\t{}\n",
                e.suite,
                e.place,
                e.outcome.word(),
                clean(&e.case),
                clean(&e.reason)
            );
        }
        text
    }

    fn parse(text: &str) -> Result<Self, String> {
        let mut results = Results::default();
        // Copied between machines: an editor may have added these.
        for line in text.trim_start_matches('\u{feff}').lines() {
            if let Some(info) = line.strip_prefix("# ") {
                let (key, value) = info.split_once(": ").ok_or(format!("bad line: {line}"))?;
                results.info.push((key.into(), value.into()));
            } else if !line.is_empty() {
                let fields: Vec<_> = line.split('\t').collect();
                let [suite, place, outcome, case, reason] = fields[..] else {
                    return Err(format!("bad line: {line}"));
                };
                results.entries.push(Entry {
                    suite: suite.into(),
                    place: place.into(),
                    outcome: Outcome::parse(outcome).ok_or(format!("bad line: {line}"))?,
                    case: case.into(),
                    reason: reason.into(),
                });
            }
        }
        Ok(results)
    }
}

fn read(path: &Path) -> Result<String, String> {
    let bytes = fs::read(path).map_err(|e| format!("cannot read {}: {e}", path.display()))?;
    Ok(String::from_utf8_lossy(&bytes).into_owned())
}

fn collect(mut args: impl Iterator<Item = String>) -> Result<(), String> {
    let (mut os, mut dir, mut fixtures, mut out) = (None, None, None, None);
    let mut info = Vec::new();
    while let Some(arg) = args.next() {
        let value = args.next().ok_or(format!("{arg} needs a value"))?;
        match arg.as_str() {
            "--os" => os = Some(value),
            "--logs" => dir = Some(PathBuf::from(value)),
            "--fixtures" => fixtures = Some(PathBuf::from(value)),
            "--out" => out = Some(PathBuf::from(value)),
            "--info" => {
                let (key, value) = value.split_once('=').ok_or("--info KEY=VALUE")?;
                info.push((key.to_string(), value.to_string()));
            }
            _ => return Err(USAGE.into()),
        }
    }
    let (Some(os), Some(dir), Some(fixtures), Some(out)) = (os, dir, fixtures, out) else {
        return Err(USAGE.into());
    };
    info.insert(0, ("os".to_string(), os));
    let fixtures = logs::Fixtures::read(&fixtures)?;
    let mut names: Vec<String> = fs::read_dir(&dir)
        .map_err(|e| format!("cannot read {}: {e}", dir.display()))?
        .filter_map(|f| f.ok()?.file_name().into_string().ok())
        .filter_map(|name| name.strip_suffix(".result").map(str::to_string))
        .collect();
    names.sort();
    let mut entries = Vec::new();
    for name in names {
        // "EXIT-CODE SECONDS", or "skip WHY".
        let result = read(&dir.join(format!("{name}.result")))?;
        let (code, rest) = result.trim().split_once(' ').unwrap_or((result.trim(), ""));
        let (outcome, reason) = match code {
            "0" => (Outcome::Ok, String::new()),
            "skip" => (Outcome::Skip, rest.to_string()),
            _ => (Outcome::Fail, format!("exit code {code}")),
        };
        entries.push(Entry {
            suite: "run".into(),
            place: name.clone(),
            outcome,
            case: name.clone(),
            reason,
        });
        if outcome != Outcome::Skip {
            let log = read(&dir.join(format!("{name}.log")))?;
            entries.extend(logs::entries(&name, &log, &fixtures));
        }
    }
    let text = Results { info, entries }.to_text();
    if let Some(parent) = out.parent() {
        fs::create_dir_all(parent).map_err(|e| e.to_string())?;
    }
    fs::write(&out, text).map_err(|e| format!("cannot write {}: {e}", out.display()))
}

fn run() -> Result<(), String> {
    let mut args = std::env::args().skip(1);
    match args.next().as_deref() {
        Some("collect") => collect(args),
        Some("share") => match (args.next(), args.next()) {
            (Some(file), None) => share::share(Path::new("."), Path::new(&file)),
            _ => Err(USAGE.into()),
        },
        Some("show") => {
            let runs = args
                .map(|file| {
                    Results::parse(&read(Path::new(&file))?).map_err(|e| format!("{file}: {e}"))
                })
                .collect::<Result<Vec<_>, _>>()?;
            if runs.is_empty() {
                return Err(USAGE.into());
            }
            print!("{}", show::show(&runs));
            Ok(())
        }
        _ => Err(USAGE.into()),
    }
}

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("{e}");
            ExitCode::from(2)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn results_survive_the_file() {
        let results = Results {
            info: vec![("os".into(), "linux".into())],
            entries: vec![Entry {
                suite: "keys".into(),
                place: "x11-gtk4".into(),
                outcome: Outcome::Known,
                case: "<henkan> [ka".into(),
                reason: "the caret".into(),
            }],
        };
        let text = results.to_text();
        assert_eq!(Results::parse(&text), Ok(results));
        // As Windows editors leave it.
        let windows = format!("\u{feff}{}", text.replace('\n', "\r\n"));
        assert_eq!(Results::parse(&windows).unwrap().entries.len(), 1);
    }
}
