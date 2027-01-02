//! Reads the logs of the test scripts.

use std::collections::HashMap;
use std::path::Path;

use crate::{Entry, Outcome};

/// The cases of tests/fixtures by suite, in order. Those of `features`
/// are written "[feature] keys".
pub struct Fixtures(HashMap<&'static str, Vec<String>>);

const FILES: [(&str, &str); 6] = [
    ("e2e", "e2e-cases.txt"),
    ("stop", "e2e-tsf-cases.txt"),
    ("keys", "keys-cases.txt"),
    ("keys-ime", "keys-tsf-cases.txt"),
    ("password", "e2e-password-cases.txt"),
    ("features", "features-cases.txt"),
];

impl Fixtures {
    pub fn read(dir: &Path) -> Result<Self, String> {
        let mut fixtures = Self(HashMap::new());
        for (suite, file) in FILES {
            fixtures.add(suite, &crate::read(&dir.join(file))?);
        }
        for file in ["routing-sequences.txt", "keys-routing-sequences.txt"] {
            let text = crate::read(&dir.join(file))?;
            let cases = text.lines().filter(|l| !l.is_empty()).map(str::to_string);
            fixtures.0.entry("routing").or_default().extend(cases);
        }
        Ok(fixtures)
    }

    fn add(&mut self, suite: &'static str, text: &str) {
        let cases = self.0.entry(suite).or_default();
        let mut feature = "";
        for line in text.lines().filter(|l| !l.starts_with('#')) {
            if line.starts_with('[') && line.ends_with(']') {
                feature = line;
            } else if let Some((keys, _)) = line.split_once('\t') {
                cases.push(if feature.is_empty() {
                    keys.to_string()
                } else {
                    format!("{feature} {keys}")
                });
            }
        }
    }

    fn has(&self, suite: &str, case: &str) -> bool {
        self.0
            .get(suite)
            .is_some_and(|c| c.iter().any(|c| c == case))
    }

    fn is_feature(&self, line: &str) -> bool {
        line.starts_with('[')
            && self.0.get("features").is_some_and(|c| {
                c.iter()
                    .any(|c| c.strip_prefix(line).is_some_and(|c| c.starts_with(' ')))
            })
    }
}

/// Where a part of a log ran.
struct Section {
    place: String,
    /// The suites whose cases it may say something of.
    suites: &'static [&'static str],
    /// Those of them which should be there completely.
    expected: &'static [&'static str],
}

/// The section a log starts with, or the one a "[heading]" line opens.
fn section(log: &str, heading: Option<&str>) -> Option<Section> {
    let new = |place: String, suites, expected| {
        Some(Section {
            place,
            suites,
            expected,
        })
    };
    let Some(heading) = heading else {
        return match log {
            "cli" | "cli-dump" => {
                const ALL: &[&str] = &["e2e", "keys", "features", "routing"];
                new(log.into(), ALL, ALL)
            }
            _ => new(log.into(), &[], &[]),
        };
    };
    // A control of the 32-bit or the sandboxed window: "edit-x86".
    let variant = log.strip_prefix("tsf").unwrap_or_default();
    match log {
        "fcitx5" => match heading {
            "default" => new("fcitx5".into(), &["e2e"], &["e2e"]),
            "stop" => new("fcitx5".into(), &["stop"], &["stop"]),
            "keys" => new(
                "fcitx5".into(),
                &["keys", "keys-ime"],
                &["keys", "keys-ime"],
            ),
            "password" => new("fcitx5".into(), &["password"], &["password"]),
            _ if heading.starts_with("features") => {
                new("fcitx5".into(), &["features"], &["features"])
            }
            _ => None,
        },
        "desktop" | "tsf" | "tsf-appcontainer" | "tsf-x86" => {
            let (control, settings) = heading.rsplit_once('-')?;
            let place = format!("{control}{variant}");
            match settings {
                // The AppContainer cannot run `stop`.
                "default" if control == "password" => new(place, &["password"], &["password"]),
                "default" if control == "lifetime" => new(place, &[], &[]),
                "default" => new(place, &["e2e", "stop"], &["e2e"]),
                "keys" => new(place, &["keys", "keys-ime"], &["keys"]),
                "features" => new(place, &["features"], &["features"]),
                _ => None,
            }
        }
        _ => None,
    }
}

/// What the log `name` says.
pub fn entries(name: &str, text: &str, fixtures: &Fixtures) -> Vec<Entry> {
    match name {
        "ert" => return ert(text),
        "rust" => return rust(text),
        _ => {}
    }
    let Some(mut now) = section(name, None) else {
        return Vec::new();
    };
    let mut entries = Vec::new();
    let mut feature = "";
    let mut expected: Vec<(String, &str)> = Vec::new();
    let expect = |expected: &mut Vec<(String, &str)>, section: &Section| {
        for suite in section.expected {
            let item = (section.place.clone(), *suite);
            if !expected.contains(&item) {
                expected.push(item);
            }
        }
    };
    expect(&mut expected, &now);
    let mut failed = false;
    for line in text.lines().map(str::trim_end) {
        // What was expected and what came, below a failure.
        if failed && line.starts_with("  ") {
            let entry: &mut Entry = entries.last_mut().expect("the failure");
            entry.reason = format!("{} {}", entry.reason, line.trim()).trim().into();
            continue;
        }
        failed = false;
        if fixtures.is_feature(line) {
            feature = line;
            continue;
        }
        let heading = line.strip_prefix('[').and_then(|l| l.strip_suffix(']'));
        if let Some(next) = heading.and_then(|h| section(name, Some(h))) {
            now = next;
            feature = "";
            expect(&mut expected, &now);
            continue;
        }
        let Some((outcome, said)) = outcome(line) else {
            continue;
        };
        let (said, reason) = match outcome {
            Outcome::Known | Outcome::Skip => said
                .rsplit_once("  (")
                .map_or((said, ""), |(s, r)| (s, r.trim_end_matches(')'))),
            _ => (said, ""),
        };
        let with_feature = format!("{feature} {said}");
        let (suite, case) = if let Some(keys) = said.strip_prefix("routing: ") {
            ("routing", keys)
        } else if let Some(suite) = now.suites.iter().find(|s| fixtures.has(s, &with_feature)) {
            (*suite, with_feature.as_str())
        } else if let Some(suite) = now.suites.iter().find(|s| fixtures.has(s, said)) {
            (*suite, said)
        } else if name == "merge" {
            ("merge", said)
        } else {
            ("own", said)
        };
        entries.push(Entry {
            suite: suite.into(),
            place: now.place.clone(),
            outcome,
            case: case.into(),
            reason: reason.into(),
        });
        failed = outcome == Outcome::Fail;
    }
    for (place, suite) in expected {
        for case in fixtures.0.get(suite).into_iter().flatten() {
            if !entries
                .iter()
                .any(|e| e.suite == suite && e.place == place && e.case == *case)
            {
                entries.push(Entry {
                    suite: suite.into(),
                    place: place.clone(),
                    outcome: Outcome::Missing,
                    case: case.clone(),
                    reason: String::new(),
                });
            }
        }
    }
    entries
}

fn outcome(line: &str) -> Option<(Outcome, &str)> {
    let (word, said) = line.split_once(' ')?;
    let outcome = match word {
        "ok" => Outcome::Ok,
        "FAIL" => Outcome::Fail,
        "known" => Outcome::Known,
        "skip" | "SKIP" => Outcome::Skip,
        _ => return None,
    };
    Some((outcome, said.trim_start()))
}

/// "   passed  12/166  ddskk-bridge-... (0.01 sec)"
fn ert(text: &str) -> Vec<Entry> {
    text.lines()
        .filter_map(|line| {
            let mut words = line.split_whitespace();
            let outcome = match words.next()? {
                "passed" => Outcome::Ok,
                "FAILED" => Outcome::Fail,
                "skipped" => Outcome::Skip,
                _ => return None,
            };
            let (n, all) = words.next()?.split_once('/')?;
            n.parse::<u32>().ok().and(all.parse::<u32>().ok())?;
            Some(entry("ert", "ert", outcome, words.next()?))
        })
        .collect()
}

/// "test module::tests::name ... ok"
fn rust(text: &str) -> Vec<Entry> {
    text.lines()
        .filter_map(|line| {
            let (case, result) = line.strip_prefix("test ")?.rsplit_once(" ... ")?;
            let outcome = match result {
                "ok" => Outcome::Ok,
                "FAILED" => Outcome::Fail,
                _ if result.starts_with("ignored") => Outcome::Skip,
                _ => return None,
            };
            Some(entry("rust", "cargo", outcome, case))
        })
        .collect()
}

fn entry(suite: &str, place: &str, outcome: Outcome, case: &str) -> Entry {
    Entry {
        suite: suite.into(),
        place: place.into(),
        outcome,
        case: case.into(),
        reason: String::new(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixtures() -> Fixtures {
        let mut f = Fixtures(HashMap::new());
        f.add("e2e", "# x\nabc\tr\nC-j a\tr\n");
        f.add("stop", "C-j <kill-emacs>\tr\n");
        f.add("keys", "<henkan> [ka\tr\n");
        f.add(
            "features",
            "[甲]\ninit: x\nC-j a\tr\nabc\tr\n[乙]\nC-j a\tr\n",
        );
        f
    }

    fn of(name: &str, text: &str) -> Vec<(String, String, Outcome, String)> {
        entries(name, text, &fixtures())
            .into_iter()
            .map(|e| (e.suite, e.place, e.outcome, e.case))
            .collect()
    }

    fn item(suite: &str, place: &str, o: Outcome, case: &str) -> (String, String, Outcome, String) {
        (suite.into(), place.into(), o, case.into())
    }

    #[test]
    fn a_cli_log() {
        use Outcome::*;
        let log = "ok    abc\nFAIL  C-j a\n  expected: x\nok    routing: a b\n\
                   ok    <henkan> [ka\n[甲]\nok    C-j a\nok    abc\n[乙]\nFAIL  C-j a\n";
        assert_eq!(
            of("cli", log),
            [
                item("e2e", "cli", Ok, "abc"),
                item("e2e", "cli", Fail, "C-j a"),
                item("routing", "cli", Ok, "a b"),
                item("keys", "cli", Ok, "<henkan> [ka"),
                item("features", "cli", Ok, "[甲] C-j a"),
                item("features", "cli", Ok, "[甲] abc"),
                item("features", "cli", Fail, "[乙] C-j a"),
            ]
        );
    }

    #[test]
    fn failures_say_what_came() {
        let log = "FAIL  abc\n  expected: x\n  actual:   y\nok    C-j a\n  more\n";
        let all = entries("cli", log, &fixtures());
        assert_eq!(all[0].reason, "expected: x actual:   y");
        assert_eq!(all[1].reason, "");
    }

    #[test]
    fn what_did_not_run_is_missing() {
        use Outcome::*;
        let log = "[  0%] Built\n[x11-gtk4-default]\nok    abc\n[x11-gtk4-keys]\n\
                   known <henkan> [ka  (the caret)\nFAIL  x11-gtk4-default (exit code 1)\n";
        assert_eq!(
            of("desktop", log),
            [
                item("e2e", "x11-gtk4", Ok, "abc"),
                item("keys", "x11-gtk4", Known, "<henkan> [ka"),
                item("own", "x11-gtk4", Fail, "x11-gtk4-default (exit code 1)"),
                item("e2e", "x11-gtk4", Missing, "C-j a"),
            ]
        );
    }

    #[test]
    fn the_ime_tests() {
        use Outcome::*;
        let fcitx =
            "[features0]\nok    [甲] C-j a\nok    [甲] abc\n[features1]\nok    [乙] C-j a\n";
        assert!(
            of("fcitx5", fcitx)
                .iter()
                .all(|e| e.0 == "features" && e.2 == Ok)
        );
        let tsf = "[edit-features]\r\nskip  [甲] abc  (the clipboard)\r\ncontrol: edit\r\n[甲]\r\n\
                   ok    C-j a\r\n[乙]\r\nok    C-j a\r\n[lifetime-default]\r\nok    handles\r\n";
        assert_eq!(
            of("tsf-x86", tsf),
            [
                item("features", "edit-x86", Skip, "[甲] abc"),
                item("features", "edit-x86", Ok, "[甲] C-j a"),
                item("features", "edit-x86", Ok, "[乙] C-j a"),
                item("own", "lifetime-x86", Ok, "handles"),
            ]
        );
    }

    #[test]
    fn ert_and_cargo() {
        use Outcome::*;
        assert_eq!(
            of(
                "ert",
                "   passed    1/2  a (0.01 sec)\n  skipped  2/2  b (0.0 sec)\n"
            ),
            [item("ert", "ert", Ok, "a"), item("ert", "ert", Skip, "b")]
        );
        assert_eq!(
            of("rust", "test a::b ... ok\ntest result: ok. 1 passed\n"),
            [item("rust", "cargo", Ok, "a::b")]
        );
    }
}
