//! `test`: type each case into an emptied control and compare what the
//! application and the IME show with the expected line.

use std::time::Duration;

use crate::bench::parse_gap;
use crate::cases::{self, Shown};
use crate::host::{self, Control, Step};

/// Ends whatever the previous case left and returns to ASCII input. ESC
/// works as C-g while the IME has state and goes to the application
/// otherwise. Not C-g itself: AutoHotkey setups that turn C-g into ESC
/// may send it with the injected Ctrl still down, which is Ctrl+Esc (the
/// Start menu). `--reset` gives others, for settings with other keys.
const RESET_KEYS: &str = "<escape> <escape> <escape> <escape> C-l";
/// Time for the last key of a case to be handled before looking.
const SETTLE: Duration = Duration::from_millis(300);

pub fn main(mut args: impl Iterator<Item = String>) -> Result<bool, String> {
    let mut files = Vec::new();
    let mut control = Control::Edit;
    let mut gap = Duration::from_millis(30);
    let mut reset_keys = RESET_KEYS.to_string();
    while let Some(arg) = args.next() {
        let mut value = |name: &str| args.next().ok_or(format!("{name} needs a value"));
        match arg.as_str() {
            "--control" => control = Control::parse(&value("--control")?)?,
            "--gap" => gap = parse_gap(&value("--gap")?)?,
            "--reset" => reset_keys = value("--reset")?,
            _ if arg.starts_with("--") => return Err(format!("unknown option {arg}")),
            _ => files.push(arg),
        }
    }
    if files.is_empty() {
        return Err("no case file".into());
    }
    // Inside an AppContainer the files cannot be read; the parent passes
    // their contents.
    let text = match std::env::var(crate::appcontainer::CASES_ENV) {
        Ok(text) => text,
        Err(_) => read_cases(&files)?,
    };
    let cases = cases::parse(&text)?;

    let mut steps = Vec::new();
    for (i, case) in cases.iter().enumerate() {
        for stroke in host::parse_keys(&reset_keys)? {
            steps.push(Step::Key(stroke, gap));
        }
        steps.push(Step::Pause(SETTLE));
        steps.push(Step::Clear);
        steps.push(Step::Snapshot(2 * i));
        // `<kill-emacs>` stops the server between keys; `<restart-emacs>`
        // has the launcher restart it.
        for (n, part) in case.keys.split("<kill-emacs>").enumerate() {
            if n > 0 {
                steps.push(Step::Pause(SETTLE));
                steps.push(Step::KillEmacs);
            }
            for (m, keys) in part.split("<restart-emacs>").enumerate() {
                if m > 0 {
                    steps.push(Step::Pause(SETTLE));
                    steps.push(Step::RestartEmacs);
                }
                for stroke in host::parse_keys(keys)? {
                    steps.push(Step::Key(stroke, gap));
                }
            }
        }
        steps.push(Step::Pause(SETTLE));
        steps.push(Step::Snapshot(2 * i + 1));
    }
    let run = host::run(control, steps)?;

    // What the IME showed at a time: every operation the DLL applied
    // until then.
    let shown_at = |t: i64| {
        let mut shown = Shown::default();
        for (_, effect) in run.trace.ops.iter().filter(|(at, _)| *at <= t) {
            shown.apply(effect);
        }
        shown
    };
    let snapshot = |id: usize| run.snapshots.iter().find(|s| s.0 == id);

    println!("control: {}", control.name());
    let mut failures = 0;
    for (i, case) in cases.iter().enumerate() {
        let (Some(before), Some(after)) = (snapshot(2 * i), snapshot(2 * i + 1)) else {
            println!("FAIL  {}\n  (not run)", case.keys);
            failures += 1;
            continue;
        };
        let reset = shown_at(before.1);
        let actual = shown_at(after.1).describe(&after.2);
        if !reset.is_empty() || !before.2.is_empty() {
            println!("FAIL  {}", case.keys);
            println!(
                "  the previous case was not reset: {}",
                reset.describe(&before.2)
            );
            failures += 1;
        } else if actual == case.expected {
            println!("ok    {}", case.keys);
        } else {
            println!("FAIL  {}", case.keys);
            println!("  expected: {}", case.expected);
            println!("  actual:   {actual}");
            failures += 1;
        }
    }
    let seen = run.trace.keys.len() + run.trace.tests;
    let taken = run.trace.keys.iter().filter(|k| k.taken).count();
    println!("DLL: {seen} key events seen, {taken} taken");
    // In a password field the IME must stay out: nothing may reach Emacs.
    if control == Control::Password && taken > 0 {
        println!("FAIL  the IME took keys in a password field");
        failures += 1;
    }
    println!("{} cases, {failures} failed", cases.len());
    Ok(failures == 0)
}

/// The case files, one after the other.
pub fn read_cases(files: &[String]) -> Result<String, String> {
    let mut text = String::new();
    for file in files {
        text += &std::fs::read_to_string(file).map_err(|e| format!("cannot read {file}: {e}"))?;
        text.push('\n');
    }
    Ok(text)
}
