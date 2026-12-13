//! `ddskk-ime-tsf-bench`: key latency through TSF, from the key sent to
//! the text drawn in an application.
//!
//! ```text
//! ddskk-ime-tsf-bench [--rounds N] [--gap MS] [--control edit|richedit] [KEYS...]
//! ```
//!
//! It opens a window with a text control, makes the installed DDSKK IME
//! its input method (for this process), and types KEYS (default: the same
//! everyday sequence as `ddskk-cli --bench`) into itself with SendInput.
//! TSF loads the registered DLL itself (not through COM's class table),
//! so the installed DLL must be a build with tracing.
//! The DLL writes when it got each key, when the engine answered and when
//! the edit session ended (`DDSKK_IME_TRACE`); the window records when the
//! control repainted. All are QueryPerformanceCounter values.
//!
//! The engine is found like in any application (the discovery file under
//! `%LOCALAPPDATA%\ddskk-ime`): tests\run-tsf-bench.ps1 points
//! LOCALAPPDATA at a temporary directory and starts a separate Emacs
//! there, so the user's own dictionary is not touched.
//!
//! Keys go to whichever window has the focus: the window stays on top,
//! and the run stops if another window becomes the foreground window.

#[cfg(windows)]
mod windows_main;

#[cfg(windows)]
fn main() -> std::process::ExitCode {
    windows_main::main()
}

#[cfg(not(windows))]
fn main() {
    eprintln!("ddskk-ime-tsf-bench runs on Windows only");
    std::process::exit(2);
}
