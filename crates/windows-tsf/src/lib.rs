//! Windows TSF text input processor (TIP) for ddskk-bridge.
//!
//! It registers itself as a Japanese input profile, routes keys to the
//! DDSKK engine in Emacs (`frontend`), and shows the engine's composition
//! and commits in the document through edit sessions (`tip`).
//!
//! The DLL is loaded into every application that uses the IME, so it must
//! never take the host process down:
//! - `DllMain` only records the module handle.
//! - Every COM method body runs under `tip::guard`, which turns a panic
//!   into `E_UNEXPECTED` instead of unwinding into the host.
//! - `unsafe` stays in the `tip` module, at the Windows boundary.
//!
//! On other systems only the OS-independent `frontend` is built, so that
//! the workspace and its tests still build on Linux.

pub mod frontend;

#[cfg(windows)]
mod tip;
