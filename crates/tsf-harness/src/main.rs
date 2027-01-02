//! `ddskk-bridge-tsf-harness`: drives the installed DDSKK Bridge through TSF,
//! the way an application sees it.
//!
//! ```text
//! ddskk-bridge-tsf-harness [--appcontainer] test CASES... [--control edit|richedit|password] [--gap MS] [--reset KEYS] [--features [--only TEXT]]
//! ddskk-bridge-tsf-harness [--appcontainer] bench [--rounds N] [--gap MS] [--control edit|richedit|password] [--ime ddskk|corvus|msime] [--keep-ime] [KEYS...]
//! ddskk-bridge-tsf-harness lifetime [--cycles N] [--gap MS] [--control edit|richedit]
//! ```
//!
//! It opens a window with a text control (EDIT, which uses TSF through
//! CUAS, RichEdit, which uses TSF itself, or a password EDIT), makes the installed DDSKK
//! IME its input method (for this process only), and types into itself
//! with SendInput.
//!
//! - `test` types each case of CASES (lines `KEYS<TAB>EXPECTED`, see
//!   tests/fixtures/e2e-cases.txt) into an emptied control and compares
//!   `document: "…"  preedit: "…"[  registration: …][  list: …]` with
//!   EXPECTED, the same line as `ddskk-cli` prints. The document is the
//!   control's text; the rest is what the DLL showed. `--reset` gives the
//!   keys typed before each case to return to ASCII input, for settings
//!   that change them. With `--features`, CASES is
//!   tests/fixtures/features-cases.txt: each case has settings and a
//!   dictionary, written into HOME, and an Emacs of its own.
//! - `bench` types KEYS (default: the sequence of `ddskk-cli --bench`)
//!   repeatedly and reports latencies. With `--ime corvus` it types
//!   through CorvusSKK instead, for comparison: its mode keys are read
//!   from CorvusSKK's settings, and keys are timed only from outside
//!   (SendInput to the redraw), as CorvusSKK writes no trace. With
//!   `--ime msime` it types the same text through Microsoft IME, with
//!   keys of its own (it does not convert like SKK). Switching this
//!   process to Microsoft IME does not take; select it yourself and pass
//!   `--keep-ime`, which leaves the input method as it is.
//! - `lifetime` switches input methods and exits applications while the
//!   IME has state, and checks that nothing is left behind (see
//!   `lifetime`).
//!
//! The DLL writes a trace when the process has `DDSKK_BRIDGE_TRACE` set (this
//! program sets it): QueryPerformanceCounter times of each key, and every
//! operation it applied to the document. TSF loads the registered DLL
//! itself (not through COM's class table), so the installed DLL must be a
//! build with tracing.
//!
//! The engine is found like in any application (the discovery file under
//! `%LOCALAPPDATA%\ddskk-bridge`): tests\run-tsf-test.ps1 and
//! tests\run-tsf-bench.ps1 point LOCALAPPDATA at a temporary directory
//! and start a separate Emacs there, so the user's own dictionary is not
//! touched.
//!
//! With `--appcontainer` it runs itself again inside an AppContainer
//! without capabilities, as a sandboxed application.
//!
//! Keys go to whichever window has the focus: the window stays on top,
//! and the run stops if another window becomes the foreground window.

// Used on Windows; its tests run everywhere.
#[cfg_attr(not(windows), allow(dead_code))]
mod cases;

// Used on Windows; its tests run everywhere.
#[cfg_attr(not(windows), allow(dead_code))]
mod corvus;

#[cfg(windows)]
mod appcontainer;
#[cfg(windows)]
mod bench;
#[cfg(windows)]
mod host;
#[cfg(windows)]
mod lifetime;
#[cfg(windows)]
mod test;

#[cfg(windows)]
fn main() -> std::process::ExitCode {
    let mut args = std::env::args().skip(1).peekable();
    if args.peek().map(String::as_str) == Some("--appcontainer") {
        args.next();
        return match appcontainer::run(args.collect()) {
            Ok(code) => std::process::ExitCode::from(u8::try_from(code).unwrap_or(1)),
            Err(message) => {
                eprintln!("ddskk-bridge-tsf-harness: {message}");
                std::process::ExitCode::FAILURE
            }
        };
    }
    let result = match args.next().as_deref() {
        Some("test") => test::main(args),
        Some("bench") => bench::main(args),
        Some("lifetime") => lifetime::main(args),
        Some("lifetime-child") => lifetime::child(args),
        _ => Err(String::new()),
    };
    match result {
        Ok(true) => std::process::ExitCode::SUCCESS,
        Ok(false) => std::process::ExitCode::FAILURE,
        Err(message) => {
            if !message.is_empty() {
                eprintln!("ddskk-bridge-tsf-harness: {message}");
            }
            eprintln!(
                "usage: ddskk-bridge-tsf-harness [--appcontainer] test CASES... [--control edit|richedit|password] [--gap MS] [--reset KEYS] [--features [--only TEXT]]\n       \
                 ddskk-bridge-tsf-harness [--appcontainer] bench [--rounds N] [--gap MS] [--control edit|richedit|password] [--ime ddskk|corvus|msime] [--keep-ime] [KEYS...]\n       \
                 ddskk-bridge-tsf-harness lifetime [--cycles N] [--gap MS] [--control edit|richedit]"
            );
            std::process::ExitCode::from(2)
        }
    }
}

#[cfg(not(windows))]
fn main() {
    eprintln!("ddskk-bridge-tsf-harness runs on Windows only");
    std::process::exit(2);
}
