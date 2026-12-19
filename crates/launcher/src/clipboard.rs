//! The Windows clipboard, for the engine's `paste` (Ctrl+V in a
//! registration). Emacs runs with --batch and does not touch the
//! clipboard: the launcher reads it for the IME, which may be inside an
//! AppContainer.

use std::thread;
use std::time::Duration;

use windows::Win32::Foundation::HGLOBAL;
use windows::Win32::System::DataExchange::{CloseClipboard, GetClipboardData, OpenClipboard};
use windows::Win32::System::Memory::{GlobalLock, GlobalSize, GlobalUnlock};
use windows::Win32::System::Ole::CF_UNICODETEXT;

/// The clipboard's text, or `None` if it has none or cannot be opened.
pub fn text() -> Option<String> {
    // Another program may have it open for a moment.
    let mut opened = false;
    for _ in 0..10 {
        // SAFETY: no owner window; closed below.
        if unsafe { OpenClipboard(None) }.is_ok() {
            opened = true;
            break;
        }
        thread::sleep(Duration::from_millis(10));
    }
    if !opened {
        return None;
    }
    // SAFETY: the clipboard is open; the handle is only used while it is.
    let text = unsafe { read_unicode_text() };
    // SAFETY: opened above.
    let _ = unsafe { CloseClipboard() };
    text
}

/// # Safety
/// The clipboard must be open.
unsafe fn read_unicode_text() -> Option<String> {
    // SAFETY: the clipboard is open (caller).
    let handle = unsafe { GetClipboardData(u32::from(CF_UNICODETEXT.0)) }.ok()?;
    let global = HGLOBAL(handle.0);
    // SAFETY: a CF_UNICODETEXT handle is a global memory object holding
    // UTF-16 text; it is read within its size and unlocked again.
    unsafe {
        let ptr = GlobalLock(global) as *const u16;
        if ptr.is_null() {
            return None;
        }
        let units = GlobalSize(global) / 2;
        let slice = std::slice::from_raw_parts(ptr, units);
        let end = slice.iter().position(|&u| u == 0).unwrap_or(units);
        let text = String::from_utf16_lossy(&slice[..end]);
        let _ = GlobalUnlock(global);
        Some(text)
    }
}
