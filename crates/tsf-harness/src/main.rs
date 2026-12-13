//! `ddskk-ime-tsf-harness`: drives the installed DDSKK IME through TSF,
//! the way an application sees it.
//!
//! ```text
//! ddskk-ime-tsf-harness test CASES [--control edit|richedit] [--gap MS]
//! ddskk-ime-tsf-harness bench [--rounds N] [--gap MS] [--control edit|richedit] [KEYS...]
//! ```
//!
//! It opens a window with a text control (EDIT, which uses TSF through
//! CUAS, or RichEdit, which uses TSF itself), makes the installed DDSKK
//! IME its input method (for this process only), and types into itself
//! with SendInput.
//!
//! - `test` types each case of CASES (lines `KEYS<TAB>EXPECTED`, see
//!   tests/fixtures/e2e-cases.txt) into an emptied control and compares
//!   `document: "…"  preedit: "…"[  registration: …][  list: …]` with
//!   EXPECTED, the same line as `ddskk-cli` prints. The document is the
//!   control's text; the rest is what the DLL showed.
//! - `bench` types KEYS (default: the sequence of `ddskk-cli --bench`)
//!   repeatedly and reports latencies.
//!
//! The DLL writes a trace when the process has `DDSKK_IME_TRACE` set (this
//! program sets it): QueryPerformanceCounter times of each key, and every
//! operation it applied to the document. TSF loads the registered DLL
//! itself (not through COM's class table), so the installed DLL must be a
//! build with tracing.
//!
//! The engine is found like in any application (the discovery file under
//! `%LOCALAPPDATA%\ddskk-ime`): tests\run-tsf-test.ps1 and
//! tests\run-tsf-bench.ps1 point LOCALAPPDATA at a temporary directory
//! and start a separate Emacs there, so the user's own dictionary is not
//! touched.
//!
//! Keys go to whichever window has the focus: the window stays on top,
//! and the run stops if another window becomes the foreground window.

// Used on Windows; its tests run everywhere.
#[cfg_attr(not(windows), allow(dead_code))]
mod cases;

#[cfg(windows)]
mod bench;
#[cfg(windows)]
mod host;
#[cfg(windows)]
mod test;

#[cfg(windows)]
fn main() -> std::process::ExitCode {
    let mut args = std::env::args().skip(1);
    let result = match args.next().as_deref() {
        Some("test") => test::main(args),
        Some("bench") => bench::main(args),
        _ => Err(String::new()),
    };
    match result {
        Ok(true) => std::process::ExitCode::SUCCESS,
        Ok(false) => std::process::ExitCode::FAILURE,
        Err(message) => {
            if !message.is_empty() {
                eprintln!("ddskk-ime-tsf-harness: {message}");
            }
            eprintln!(
                "usage: ddskk-ime-tsf-harness test CASES [--control edit|richedit] [--gap MS]\n       \
                 ddskk-ime-tsf-harness bench [--rounds N] [--gap MS] [--control edit|richedit] [KEYS...]"
            );
            std::process::ExitCode::from(2)
        }
    }
}

#[cfg(not(windows))]
fn main() {
    eprintln!("ddskk-ime-tsf-harness runs on Windows only");
    std::process::exit(2);
}
