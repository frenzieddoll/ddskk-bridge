//! Timing trace for latency measurements (tests\run-tsf-bench.ps1).
//!
//! Off unless the host process has `DDSKK_BRIDGE_TRACE` set to a file path
//! when the DLL first looks (only the benchmark host sets it). Each line
//! is an event with QueryPerformanceCounter values, which are comparable
//! across processes, so the host can line them up with the keys it sent
//! and with its own repaints. Lines are written after the measured span.

use std::fs::File;
use std::io::Write;
use std::sync::{Mutex, OnceLock};

use windows::Win32::System::Performance::QueryPerformanceCounter;

static FILE: OnceLock<Option<Mutex<File>>> = OnceLock::new();

fn file() -> Option<&'static Mutex<File>> {
    FILE.get_or_init(|| {
        let path = std::env::var_os("DDSKK_BRIDGE_TRACE")?;
        File::create(path).ok().map(Mutex::new)
    })
    .as_ref()
}

/// Whether tracing is on.
pub fn enabled() -> bool {
    file().is_some()
}

/// The current QueryPerformanceCounter value (0 when tracing is off).
pub fn now() -> i64 {
    if !enabled() {
        return 0;
    }
    let mut t = 0;
    // SAFETY: writes the counter into `t`; cannot fail on XP and later.
    let _ = unsafe { QueryPerformanceCounter(&mut t) };
    t
}

/// Append one event line.
pub fn record(line: std::fmt::Arguments) {
    if let Some(file) = file()
        && let Ok(mut file) = file.lock()
    {
        let _ = writeln!(file, "{line}");
    }
}
