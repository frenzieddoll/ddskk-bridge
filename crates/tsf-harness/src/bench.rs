//! `bench`: latency of keys typed through TSF.

use std::time::Duration;

use crate::corvus;
use crate::host::{self, Control, Memory, Step, Tip};

/// Same as `ddskk-cli --bench`.
const BENCH_KEYS: &str = "C-j Kanji SPC RET watasiha Henkan SPC RET wo Siyou SPC RET \
     simasu. KiNi SPC RET naru. Kanji SPC SPC SPC SPC SPC x x RET Ookii SPC RET \
     C-l abc RET";

/// `BENCH_KEYS` for Microsoft IME: the same text, typed as one types it
/// there. `<ime-on>` / `<ime-off>` (the application turns the input
/// method on and off) stand for C-j and C-l; kana is
/// committed with RET instead of being left as typed, and `<up>` steps
/// back through the candidate list as SKK's `x` does.
const MSIME_BENCH_KEYS: &str = "<ime-on> kanji SPC RET watasiha RET henkan SPC RET wo RET siyou SPC RET \
     simasu. RET kini SPC RET naru. RET kanji SPC SPC SPC SPC SPC <up> <up> RET ookii SPC RET \
     <ime-off> abc RET";

pub fn main(mut args: impl Iterator<Item = String>) -> Result<bool, String> {
    let mut rounds = 20usize;
    let mut gap = Duration::from_millis(30);
    let mut control = Control::Edit;
    let mut tip = host::DDSKK_BRIDGE;
    let mut keys = Vec::new();
    while let Some(arg) = args.next() {
        let mut value = |name: &str| args.next().ok_or(format!("{name} needs a value"));
        match arg.as_str() {
            "--rounds" => {
                rounds = value("--rounds")?
                    .parse()
                    .map_err(|e| format!("--rounds: {e}"))?
            }
            "--gap" => gap = parse_gap(&value("--gap")?)?,
            "--control" => control = Control::parse(&value("--control")?)?,
            "--keep-ime" => host::keep_ime(true),
            "--ime" => {
                tip = match value("--ime")?.as_str() {
                    "ddskk" => host::DDSKK_BRIDGE,
                    "corvus" => host::CORVUSSKK,
                    "msime" => host::MSIME,
                    other => return Err(format!("--ime {other}: ddskk, corvus or msime")),
                }
            }
            _ if arg.starts_with("--") => return Err(format!("unknown option {arg}")),
            _ => keys.push(arg),
        }
    }
    let rounds = rounds.max(1);
    let keys = match (keys.is_empty(), tip == host::MSIME) {
        (true, true) => MSIME_BENCH_KEYS.to_string(),
        (true, false) => for_tip(tip, BENCH_KEYS)?,
        (false, _) => for_tip(tip, &keys.join(" "))?,
    };
    let per_round = parse_steps(&keys, Duration::ZERO)?
        .iter()
        .filter(|s| matches!(s, Step::Key(..)))
        .count();
    let mut steps = Vec::new();
    let mut labels = Vec::new();
    let mut vks = Vec::new();
    for round in 0..rounds {
        // The first round loads the dictionaries.
        let wait = if round == 0 {
            Duration::from_millis(300).max(gap)
        } else {
            gap
        };
        for step in parse_steps(&keys, wait)? {
            if let Step::Key(stroke, _) = &step {
                labels.push(stroke.label.clone());
                vks.push(stroke.vk);
            }
            steps.push(step);
        }
        if round == 0 {
            // What the first round typed, to see that the input method
            // converted as meant (there is no trace to check it with).
            steps.push(Step::Pause(Duration::from_millis(500)));
            steps.push(Step::Snapshot(0));
        }
    }
    let run = host::run_with(tip, control, steps)?;
    let ms = host::ms_per_tick();
    let ticks = |t: i64| t as f64 * ms;

    println!(
        "ime: {}  control: {}  rounds: {rounds}  keys per round: {per_round}  gap: {} ms",
        tip.name,
        control.name(),
        gap.as_millis()
    );
    println!("keys: {keys}");
    let trace = &run.trace;
    let outside = trace
        .edits
        .iter()
        .filter(|e| !trace.keys.iter().any(|k| k.t1 <= e.0 && e.1 <= k.t2))
        .count();
    if tip.traced {
        println!(
            "DLL events: {} test, {} key, {} edit sessions ({outside} outside OnKeyDown)",
            trace.tests,
            trace.keys.len(),
            trace.edits.len(),
        );
    } else {
        println!(
            "no trace from {}: keys are timed from outside only",
            tip.name
        );
    }

    let mut first = Stats::default();
    let mut rest = Stats::default();
    for (i, &start) in run.sent.iter().enumerate() {
        let end = run.sent.get(i + 1).copied().unwrap_or(i64::MAX);
        let label = labels[i].clone();
        let stats = if i < per_round { &mut first } else { &mut rest };
        let key = trace
            .keys
            .iter()
            .find(|k| k.down && k.vk == vks[i] && start <= k.t0 && k.t0 < end);
        let redraw = run
            .redraws
            .iter()
            .filter(|p| start <= p.1 && p.1 < end)
            .map(|p| p.1)
            .max();
        if let Some(p) = redraw {
            stats.all.push((label.clone(), ticks(p - start)));
        }
        match key {
            Some(k) if k.taken => {
                stats.deliver.push((label.clone(), ticks(k.t0 - start)));
                stats.engine.push((label.clone(), ticks(k.t1 - k.t0)));
                stats.tsf.push((label.clone(), ticks(k.t2 - k.t1)));
                stats.handled.push((label.clone(), ticks(k.t2 - start)));
                if let Some(p) = redraw.filter(|&p| p >= k.t2) {
                    stats.shown.push((label, ticks(p - start)));
                }
            }
            _ => {
                if let Some(p) = redraw {
                    stats.passed.push((label, ticks(p - start)));
                }
            }
        }
    }
    if let Some((_, _, text)) = run.snapshots.first() {
        println!("text after the first round: {text:?}");
    }
    println!("first round:");
    first.print(tip.traced);
    if rounds > 1 {
        println!("other rounds:");
        rest.print(tip.traced);
    }
    let show = |name: &str, m: Memory| {
        println!(
            "memory {name}: working set {:.1} MB, private {:.1} MB ({} IME DLL loaded)",
            m.working_set, m.private, m.ime_dlls
        )
    };
    show("at start", run.memory_start);
    show("with the window", run.memory_window);
    show(&format!("after activating {}", tip.name), run.memory_active);
    show("at the end", run.memory_end);
    Ok(true)
}

/// KEYS as steps: `<ime-on>` and `<ime-off>` are done by the
/// application (`Step::ImeOpen`), the rest are typed.
fn parse_steps(keys: &str, wait: Duration) -> Result<Vec<Step>, String> {
    let mut steps = Vec::new();
    for token in keys.split_whitespace() {
        match token {
            "<ime-on>" => steps.push(Step::ImeOpen(true, wait)),
            "<ime-off>" => steps.push(Step::ImeOpen(false, wait)),
            _ => steps.extend(
                host::parse_keys(token)?
                    .into_iter()
                    .map(|stroke| Step::Key(stroke, wait)),
            ),
        }
    }
    Ok(steps)
}

/// KEYS as typed with `tip`: DDSKK's C-j and C-l become CorvusSKK's mode
/// keys from its settings.
fn for_tip(tip: Tip, keys: &str) -> Result<String, String> {
    if tip != host::CORVUSSKK {
        return Ok(keys.to_string());
    }
    let mode = corvus::mode_keys()?;
    Ok(keys
        .split_whitespace()
        .map(|k| match k {
            "C-j" => mode.hiragana.clone(),
            "C-l" => mode.ascii.clone(),
            k if k.starts_with('<') || k.starts_with("C-") => k.to_string(),
            k => corvus::double_n(k),
        })
        .collect::<Vec<_>>()
        .join(" "))
}

pub fn parse_gap(ms: &str) -> Result<Duration, String> {
    ms.parse()
        .map(Duration::from_millis)
        .map_err(|e| format!("--gap {ms}: {e}"))
}

#[derive(Default)]
struct Stats {
    /// SendInput to OnKeyDown in the DLL.
    deliver: Vec<(String, f64)>,
    /// OnKeyDown to the engine's answer (routing + IPC + DDSKK).
    engine: Vec<(String, f64)>,
    /// The answer to the end of OnKeyDown (edit session, panel).
    tsf: Vec<(String, f64)>,
    /// SendInput to the end of OnKeyDown.
    handled: Vec<(String, f64)>,
    /// SendInput to the end of the control's redraw.
    shown: Vec<(String, f64)>,
    /// Keys the IME did not take: SendInput to the redraw.
    passed: Vec<(String, f64)>,
    /// Every key: SendInput to the last redraw before the next key. The
    /// only figure for an input method without the trace (CorvusSKK),
    /// and the one to compare.
    all: Vec<(String, f64)>,
}

impl Stats {
    /// Without the trace, only the line for all keys means anything.
    fn print(&self, traced: bool) {
        if !traced {
            println!("  SendInput -> redrawn (all keys): {}", summary(&self.all));
            return;
        }
        for (name, v) in [
            ("SendInput -> OnKeyDown", &self.deliver),
            ("OnKeyDown -> engine answered", &self.engine),
            ("answer -> OnKeyDown returns", &self.tsf),
            ("SendInput -> OnKeyDown returns", &self.handled),
            ("SendInput -> redrawn (taken keys)", &self.shown),
            ("SendInput -> redrawn (keys given to the app)", &self.passed),
            ("SendInput -> redrawn (all keys)", &self.all),
        ] {
            println!("  {name}: {}", summary(v));
        }
    }
}

fn summary(timings: &[(String, f64)]) -> String {
    if timings.is_empty() {
        return "no keys".into();
    }
    let mut ms: Vec<f64> = timings.iter().map(|t| t.1).collect();
    ms.sort_by(f64::total_cmp);
    let pct = |q: f64| ms[((q * ms.len() as f64).ceil() as usize).clamp(1, ms.len()) - 1];
    let (slowest, max) = timings
        .iter()
        .max_by(|a, b| a.1.total_cmp(&b.1))
        .map(|(k, v)| (k, *v))
        .expect("not empty");
    format!(
        "{} keys  p50 {:.2}  p95 {:.2}  p99 {:.2}  max {:.2} ms ({slowest})",
        ms.len(),
        pct(0.50),
        pct(0.95),
        pct(0.99),
        max
    )
}
