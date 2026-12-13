//! `lifetime`: the COM lifetime of the text service, and what is left
//! behind when an application switches input methods or exits.
//!
//! 1. Switching: in one window, switch between DDSKK Bridge and another
//!    Japanese input method the user has (Microsoft IME) `--cycles` times, each time in the middle of a
//!    conversion (▽かんじ), and every other time let COM unload unused
//!    DLLs (`CoFreeUnusedLibrariesEx`, as applications do). The
//!    composition must be gone after each switch, typing must still work
//!    at the end, and nothing may pile up: text service objects (the
//!    DLL's trace), the Emacs server's connections and contexts (`stats`),
//!    and the process's handles and GDI / USER objects.
//! 2. Exiting: run this program again (`lifetime-child`) for each state
//!    the IME can be in (composing, candidate list, registration) and each
//!    way an application ends (closing its window, or ExitProcess with the
//!    IME still active). The child must exit cleanly (no crash in the DLL),
//!    and the Emacs server must be back to where it was: same process, no
//!    connection or context left over.
//!
//! The Emacs server is the test server of tests\run-tsf-test.ps1 (its
//! discovery file); `stats` needs its token.

use std::time::{Duration, Instant};

use ddskk_bridge_ipc_client::discovery;
use ddskk_bridge_protocol::ServerStats;

use crate::bench::parse_gap;
use crate::host::{self, Control, Memory, Step};

/// Time for a key or a profile switch to be handled before looking.
const SETTLE: Duration = Duration::from_millis(300);
/// How long the server may take to notice a closed connection.
const RELEASE_WAIT: Duration = Duration::from_secs(5);
/// Growth tolerated over all cycles: Windows caches some objects on
/// first use (fonts, the candidate window class), so a few are fine; a
/// leak grows with the number of cycles.
const HANDLE_SLACK: i64 = 30;
const GUI_SLACK: i64 = 10;

/// The states an application may exit in: keys to get there.
const STATES: [(&str, &str); 3] = [
    ("composing", "C-j Kanji"),
    ("candidate list", "C-j Kanji SPC SPC SPC SPC SPC"),
    ("registration", "C-j Hoge SPC SPC"),
];

pub fn main(mut args: impl Iterator<Item = String>) -> Result<bool, String> {
    let mut cycles = 20;
    let mut gap = Duration::from_millis(30);
    let mut control = Control::Edit;
    while let Some(arg) = args.next() {
        let mut value = |name: &str| args.next().ok_or(format!("{name} needs a value"));
        match arg.as_str() {
            "--cycles" => {
                cycles = value("--cycles")?
                    .parse()
                    .map_err(|_| "--cycles: a number".to_string())?
            }
            "--gap" => gap = parse_gap(&value("--gap")?)?,
            "--control" => control = Control::parse(&value("--control")?)?,
            _ => return Err(format!("unknown option {arg}")),
        }
    }
    let mut failures = 0;
    failures += switching(control, cycles, gap)?;
    failures += exiting(control, gap)?;
    println!("lifetime: {failures} failed");
    Ok(failures == 0)
}

fn keys(steps: &mut Vec<Step>, keys: &str, gap: Duration) -> Result<(), String> {
    for stroke in host::parse_keys(keys)? {
        steps.push(Step::Key(stroke, gap));
    }
    Ok(())
}

fn check(ok: bool, what: &str, detail: impl FnOnce() -> String) -> usize {
    if ok {
        println!("ok    {what}");
        0
    } else {
        println!("FAIL  {what}\n  {}", detail());
        1
    }
}

fn describe(m: &Memory) -> String {
    format!(
        "{} handles, {} GDI, {} USER objects, private {:.1} MB, {} IME DLL(s) loaded",
        m.handles, m.gdi, m.user, m.private, m.ime_dlls
    )
}

/// Part 1: switch input methods in one window.
fn switching(control: Control, cycles: usize, gap: Duration) -> Result<usize, String> {
    // Snapshot ids: 0..cycles after each switch away; FINAL at the end.
    const FINAL: usize = 1_000_000;
    const BEFORE: usize = FINAL + 1;
    const AFTER: usize = FINAL + 2;
    let mut steps = vec![
        // Start from another input method, so that the baseline has no
        // IME connection.
        Step::Profile(false),
        Step::Pause(SETTLE),
        Step::Stats(BEFORE),
        Step::Measure(BEFORE),
    ];
    for i in 0..cycles {
        steps.push(Step::Profile(true));
        steps.push(Step::Pause(SETTLE));
        keys(&mut steps, "C-j Kanji", gap)?;
        steps.push(Step::Pause(SETTLE));
        steps.push(Step::Profile(false));
        steps.push(Step::Pause(SETTLE));
        steps.push(Step::Snapshot(i));
        steps.push(Step::Clear);
        if i % 2 == 1 {
            steps.push(Step::FreeLibraries(i));
        }
    }
    steps.push(Step::Pause(SETTLE));
    steps.push(Step::Stats(AFTER));
    steps.push(Step::Measure(AFTER));
    // Still works, also after the DLL was unloaded.
    steps.push(Step::Profile(true));
    steps.push(Step::Pause(SETTLE));
    keys(&mut steps, "C-j Kanji SPC RET C-l", gap)?;
    steps.push(Step::Pause(SETTLE));
    steps.push(Step::Snapshot(FINAL));
    let run = host::run(control, steps)?;

    println!(
        "switching input methods, {cycles} times ({}):",
        control.name()
    );
    let snapshot = |id: usize| {
        run.snapshots
            .iter()
            .find(|s| s.0 == id)
            .map(|s| s.2.clone())
    };
    let mut failures = 0;
    let left: Vec<String> = (0..cycles)
        .filter_map(|i| {
            snapshot(i)
                .filter(|t| !t.is_empty())
                .map(|t| format!("{i}: {t:?}"))
        })
        .collect();
    failures += check(
        left.is_empty() && (0..cycles).all(|i| snapshot(i).is_some()),
        "switching away ends the composition",
        || format!("left in the document: {left:?}"),
    );
    let final_text = snapshot(FINAL).unwrap_or_default();
    failures += check(
        final_text == "漢字",
        "typing works after the switches",
        || format!("document: {final_text:?}, expected \"漢字\""),
    );

    let measure = |id: usize| run.measures.iter().find(|m| m.0 == id).map(|m| m.1);
    let unloaded = run
        .measures
        .iter()
        .filter(|(id, m)| *id < FINAL && m.ime_dlls == 0)
        .count();
    println!(
        "      the DLL was unloaded after {unloaded} of {} CoFreeUnusedLibrariesEx",
        cycles / 2
    );
    let t = &run.trace;
    println!(
        "      text services: {} created, {} freed; {} activations, {} deactivations",
        t.services_new, t.services_dropped, t.activations, t.deactivations
    );
    // TSF keeps one object per thread across switches; the last one may
    // outlive the run's end.
    failures += check(
        t.services_new >= 1
            && t.services_new - t.services_dropped <= 1
            && t.activations == t.deactivations
            && t.activations > cycles,
        "text service objects are freed, activations and deactivations pair up",
        || {
            format!(
                "{} created, {} freed; {} activations, {} deactivations",
                t.services_new, t.services_dropped, t.activations, t.deactivations
            )
        },
    );
    let stat = |id: usize| run.stats.iter().find(|s| s.0 == id).and_then(|s| s.1);
    let (before, after) = (stat(BEFORE), stat(AFTER));
    failures += check(
        before.is_some() && before == after,
        "the server keeps no connection or context",
        || format!("before: {before:?}, after: {after:?}"),
    );
    if let (Some(b), Some(a)) = (measure(BEFORE), measure(AFTER)) {
        println!("      before: {}", describe(&b));
        println!("      after:  {}", describe(&a));
        let grew = |x: u32, y: u32| i64::from(y) - i64::from(x);
        failures += check(
            grew(b.handles, a.handles) <= HANDLE_SLACK
                && grew(b.gdi, a.gdi) <= GUI_SLACK
                && grew(b.user, a.user) <= GUI_SLACK,
            "handles and GDI / USER objects do not pile up",
            || "see before / after".into(),
        );
    } else {
        failures += check(false, "measured the process", || "no measurement".into());
    }
    Ok(failures)
}

/// Part 2: applications that exit while the IME has state.
fn exiting(control: Control, gap: Duration) -> Result<usize, String> {
    println!("applications exiting ({}):", control.name());
    let exe = std::env::current_exe().map_err(|e| format!("this executable: {e}"))?;
    let server_pid = || {
        discovery::default_path()
            .and_then(|p| discovery::ServerInfo::read(&p))
            .map(|i| i.pid)
    };
    let pid = server_pid();
    let baseline = host::server_stats();
    if pid.is_none() || baseline.is_none() {
        return Err("no Emacs server to test against (run through tests\\run-tsf-test.ps1)".into());
    }
    let mut failures = 0;
    for (state, _) in STATES {
        for how in ["close", "exit"] {
            let what = format!(
                "{} while {state}",
                if how == "close" {
                    "closing the window"
                } else {
                    "ExitProcess"
                }
            );
            let status = std::process::Command::new(&exe)
                .args(["lifetime-child", state, how, "--control"])
                .arg(control_arg(control))
                .args(["--gap", &gap.as_millis().to_string()])
                .status()
                .map_err(|e| format!("cannot run {}: {e}", exe.display()))?;
            let stats = wait_for(baseline, host::server_stats);
            failures += check(
                status.success(),
                &format!("{what}: the application exits cleanly"),
                || {
                    format!(
                        "exit status {status} (0x{:08X})",
                        status.code().unwrap_or(0) as u32
                    )
                },
            );
            failures += check(
                stats == baseline && server_pid() == pid,
                &format!("{what}: the server is unharmed and keeps nothing"),
                || {
                    format!(
                        "server pid {:?} (was {pid:?}), stats {stats:?} (were {baseline:?})",
                        server_pid()
                    )
                },
            );
        }
    }
    // A context that ended mid-registration must not disturb the next
    // one. In another process: the DLL keeps writing the trace of this
    // process's first window.
    let status = std::process::Command::new(&exe)
        .args(["lifetime-child", "check", "-", "--control"])
        .arg(control_arg(control))
        .args(["--gap", &gap.as_millis().to_string()])
        .status()
        .map_err(|e| format!("cannot run {}: {e}", exe.display()))?;
    failures += check(status.success(), "typing works after the exits", || {
        format!("exit status {status}")
    });
    Ok(failures)
}

/// Poll `get` until it returns `want`, at most `RELEASE_WAIT`.
fn wait_for(
    want: Option<ServerStats>,
    get: impl Fn() -> Option<ServerStats>,
) -> Option<ServerStats> {
    let start = Instant::now();
    loop {
        let got = get();
        if got == want || start.elapsed() > RELEASE_WAIT {
            return got;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
}

fn control_arg(control: Control) -> &'static str {
    match control {
        Control::Edit => "edit",
        Control::RichEdit => "richedit",
        Control::Password => "password",
    }
}

/// `lifetime-child STATE close|exit [--control C] [--gap MS]`: get the IME
/// into STATE, then end like an application does. `lifetime-child check -`
/// types a conversion and checks the result.
pub fn child(mut args: impl Iterator<Item = String>) -> Result<bool, String> {
    let state = args.next().ok_or("lifetime-child needs a state")?;
    let how = args.next().ok_or("lifetime-child needs close or exit")?;
    let mut gap = Duration::from_millis(30);
    let mut control = Control::Edit;
    while let Some(arg) = args.next() {
        let mut value = |name: &str| args.next().ok_or(format!("{name} needs a value"));
        match arg.as_str() {
            "--gap" => gap = parse_gap(&value("--gap")?)?,
            "--control" => control = Control::parse(&value("--control")?)?,
            _ => return Err(format!("unknown option {arg}")),
        }
    }
    if state == "check" {
        let mut steps = vec![Step::Pause(SETTLE)];
        keys(&mut steps, "C-j Kanji SPC RET C-l", gap)?;
        steps.push(Step::Pause(SETTLE));
        steps.push(Step::Snapshot(0));
        let run = host::run(control, steps)?;
        let text = run
            .snapshots
            .first()
            .map(|s| s.2.clone())
            .unwrap_or_default();
        if text != "漢字" {
            let mut shown = crate::cases::Shown::default();
            for (_, effect) in &run.trace.ops {
                shown.apply(effect);
            }
            eprintln!(
                "expected document \"漢字\"; {} ({} keys seen, {} taken)",
                shown.describe(&text),
                run.trace.keys.len(),
                run.trace.keys.iter().filter(|k| k.taken).count()
            );
        }
        return Ok(text == "漢字");
    }
    let (_, state_keys) = STATES
        .iter()
        .find(|(name, _)| *name == state)
        .ok_or(format!("unknown state {state}"))?;
    let mut steps = vec![Step::Pause(SETTLE)];
    keys(&mut steps, state_keys, gap)?;
    steps.push(Step::Pause(SETTLE));
    steps.push(match how.as_str() {
        "close" => Step::Close,
        "exit" => Step::Exit,
        _ => return Err(format!("{how}: close or exit")),
    });
    host::run(control, steps)?;
    Ok(true)
}
