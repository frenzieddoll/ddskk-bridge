//! `test`: type each case into an emptied control and compare what the
//! application and the IME show with the expected line.

use std::time::Duration;

use crate::bench::{control_name, parse_control, parse_gap};
use crate::cases::{self, Shown};
use crate::host::{self, Step};

/// Ends whatever the previous case left and returns to ASCII input. ESC
/// works as C-g while the IME has state and goes to the application
/// otherwise. Not C-g itself: AutoHotkey setups that turn C-g into ESC
/// may send it with the injected Ctrl still down, which is Ctrl+Esc (the
/// Start menu).
const RESET_KEYS: &str = "<escape> <escape> <escape> <escape> C-l";
/// Time for the last key of a case to be handled before looking.
const SETTLE: Duration = Duration::from_millis(300);

pub fn main(mut args: impl Iterator<Item = String>) -> Result<bool, String> {
    let mut file = None;
    let mut richedit = false;
    let mut gap = Duration::from_millis(30);
    while let Some(arg) = args.next() {
        let mut value = |name: &str| args.next().ok_or(format!("{name} needs a value"));
        match arg.as_str() {
            "--control" => richedit = parse_control(&value("--control")?)?,
            "--gap" => gap = parse_gap(&value("--gap")?)?,
            _ if arg.starts_with("--") => return Err(format!("unknown option {arg}")),
            _ if file.is_none() => file = Some(arg),
            _ => return Err(format!("unexpected argument {arg}")),
        }
    }
    let file = file.ok_or("no case file")?;
    let text = std::fs::read_to_string(&file).map_err(|e| format!("cannot read {file}: {e}"))?;
    let cases = cases::parse(&text)?;

    let mut steps = Vec::new();
    for (i, case) in cases.iter().enumerate() {
        for stroke in host::parse_keys(RESET_KEYS)? {
            steps.push(Step::Key(stroke, gap));
        }
        steps.push(Step::Pause(SETTLE));
        steps.push(Step::Clear);
        steps.push(Step::Snapshot(2 * i));
        for stroke in host::parse_keys(&case.keys)? {
            steps.push(Step::Key(stroke, gap));
        }
        steps.push(Step::Pause(SETTLE));
        steps.push(Step::Snapshot(2 * i + 1));
    }
    let run = host::run(richedit, steps)?;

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

    println!("control: {}", control_name(richedit));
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
    println!("{} cases, {failures} failed", cases.len());
    Ok(failures == 0)
}
