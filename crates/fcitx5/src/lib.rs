//! The Rust side of the fcitx5 addon.
//!
//! The addon itself is a little C++ (`addon/`), which fcitx5 loads and
//! which only passes keys in and shows what comes out. Everything else is
//! here, on top of `ddskk_bridge_frontend`:
//! - `keys`: X keysyms to the protocol's key events.
//! - `connector`: finding Emacs, and starting it without waiting for it.
//! - `view`: what the input panel shows, folded from the engine's effects.
//! - `session`: puts these together; the timers live here as well.
//! - `ffi`: the C interface (`addon/ddskk_bridge.h`).
//!
//! fcitx5 serves every application from one thread. Nothing here may wait
//! for long: a slow start of Emacs must not stop typing everywhere.
//!
//! Empty on other systems, so that the workspace still builds there.

#[cfg(target_os = "linux")]
pub mod connector;
#[cfg(target_os = "linux")]
mod ffi;
#[cfg(target_os = "linux")]
pub mod keys;
#[cfg(target_os = "linux")]
pub mod session;
#[cfg(target_os = "linux")]
pub mod view;
