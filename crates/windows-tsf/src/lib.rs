//! Windows TSF text input processor (TIP) for ddskk-ime.
//!
//! Phase 4 is a minimal TIP: it registers itself as a Japanese input
//! profile, receives keys, and inserts a fixed string through an edit
//! session when the test key (Ctrl+J) is pressed. It does not talk to
//! Emacs yet.
//!
//! The DLL is loaded into every application that uses the IME, so it must
//! never take the host process down:
//! - `DllMain` only records the module handle.
//! - Every COM method body runs under `tip::guard`, which turns a panic
//!   into `E_UNEXPECTED` instead of unwinding into the host.
//! - `unsafe` stays in the `tip` module, at the Windows boundary.
//!
//! On other systems the crate builds as an empty library, so that the
//! workspace (and the OS-independent `key` module's tests) still build on
//! Linux.

pub mod key;

#[cfg(windows)]
mod tip;
