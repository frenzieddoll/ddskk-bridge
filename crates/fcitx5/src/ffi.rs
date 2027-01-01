//! The C interface, `addon/ddskk_bridge.h`. A panic must not unwind into
//! fcitx5: [`guard`] turns one into "nothing happened".

use std::ffi::{CStr, CString, OsStr, c_char, c_void};
use std::os::unix::ffi::OsStrExt;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::ptr;

use crate::keys;
use crate::session::{Outcome, Session};

const TAKEN: u32 = 1;
const CHANGED: u32 = 2;

pub struct Handle {
    session: Session,
    /// What the pointers of the last `DdskkView` or `DdskkCommit` point to.
    strings: Vec<CString>,
    keys: Vec<*const c_char>,
    items: Vec<*const c_char>,
}

#[repr(C)]
pub struct DdskkView {
    preedit: *const c_char,
    preedit_cursor: usize,
    prompt: *const c_char,
    input: *const c_char,
    input_cursor: usize,
    help: *const c_char,
    message: *const c_char,
    mode: *const c_char,
    candidates: usize,
    candidate_keys: *const *const c_char,
    candidate_items: *const *const c_char,
    rest: u32,
    more: bool,
}

#[repr(C)]
pub struct DdskkPanel {
    font: *const c_char,
    font_percent: u32,
    foreground: *const c_char,
    background: *const c_char,
    key_foreground: *const c_char,
    key_background: *const c_char,
}

#[repr(C)]
pub struct DdskkCommit {
    text: *const c_char,
    cursor: i64,
}

fn guard<T>(fallback: T, body: impl FnOnce() -> T) -> T {
    catch_unwind(AssertUnwindSafe(body)).unwrap_or(fallback)
}

/// # Safety
/// `handle` comes from `ddskk_new`, is not freed, and is used by one
/// thread at a time.
unsafe fn session<'a>(handle: *mut Handle) -> &'a mut Handle {
    // SAFETY: as the caller promises.
    unsafe { &mut *handle }
}

fn flags(outcome: Outcome) -> u32 {
    (u32::from(outcome.taken) * TAKEN) | (u32::from(outcome.changed) * CHANGED)
}

impl Handle {
    /// A C string that lives until the next call to [`Handle::forget`].
    fn keep(&mut self, text: &str) -> *const c_char {
        let text: Vec<u8> = text.bytes().filter(|b| *b != 0).collect();
        // The characters do not move when the vector grows.
        self.strings.push(CString::new(text).unwrap_or_default());
        self.strings.last().map_or(ptr::null(), |s| s.as_ptr())
    }

    /// As [`Handle::keep`]; null for `None`.
    fn keep_some(&mut self, text: Option<&String>) -> *const c_char {
        text.map_or(ptr::null(), |text| self.keep(text))
    }

    fn forget(&mut self) {
        self.keys.clear();
        self.items.clear();
        self.strings.clear();
    }
}

/// # Safety
/// `launcher` is a C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ddskk_new(launcher: *const c_char) -> *mut Handle {
    guard(ptr::null_mut(), || {
        // SAFETY: as the caller promises.
        let launcher = OsStr::from_bytes(unsafe { CStr::from_ptr(launcher) }.to_bytes());
        Box::into_raw(Box::new(Handle {
            session: Session::new(launcher.into()),
            strings: Vec::new(),
            keys: Vec::new(),
            items: Vec::new(),
        }))
    })
}

/// # Safety
/// See [`session`]; the handle is gone afterwards.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ddskk_free(handle: *mut Handle) {
    if !handle.is_null() {
        // SAFETY: made by `Box::into_raw` in `ddskk_new`.
        guard((), || drop(unsafe { Box::from_raw(handle) }));
    }
}

/// # Safety
/// See [`session`]. `read` can be called with `data` until the handle is
/// freed; it returns a C string that stays until it is called again.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ddskk_set_clipboard(
    handle: *mut Handle,
    read: extern "C" fn(*mut c_void) -> *const c_char,
    data: *mut c_void,
) {
    guard((), || {
        // SAFETY: as the caller promises.
        unsafe { session(handle) }.session.set_clipboard(move || {
            // SAFETY: as the caller promises.
            unsafe { CStr::from_ptr(read(data)) }
                .to_string_lossy()
                .into_owned()
        });
    });
}

/// # Safety
/// See [`session`]; `command` is a C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ddskk_menu(handle: *mut Handle, command: *const c_char) {
    guard((), || {
        // SAFETY: as the caller promises.
        let (h, command) = unsafe { (session(handle), CStr::from_ptr(command)) };
        h.session.menu(&command.to_string_lossy());
    });
}

/// # Safety
/// See [`session`]; `program` is a C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ddskk_focus_in(handle: *mut Handle, program: *const c_char) {
    guard((), || {
        // SAFETY: as the caller promises.
        let (h, program) = unsafe { (session(handle), CStr::from_ptr(program)) };
        h.session.focus_in(&program.to_string_lossy());
    });
}

/// # Safety
/// See [`session`].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ddskk_focus_out(handle: *mut Handle) {
    // SAFETY: as the caller promises.
    guard((), || unsafe { session(handle) }.session.focus_out());
}

/// # Safety
/// See [`session`].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ddskk_reset(handle: *mut Handle) {
    // SAFETY: as the caller promises.
    guard((), || unsafe { session(handle) }.session.reset());
}

/// # Safety
/// See [`session`].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ddskk_key(
    handle: *mut Handle,
    sym: u32,
    unicode: u32,
    states: u32,
    release: bool,
) -> u32 {
    guard(0, || {
        let key = keys::key_event(sym, unicode, states, release);
        // SAFETY: as the caller promises.
        flags(unsafe { session(handle) }.session.key(key))
    })
}

/// # Safety
/// See [`session`].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ddskk_select(handle: *mut Handle, index: usize) -> u32 {
    guard(0, || {
        // SAFETY: as the caller promises.
        flags(unsafe { session(handle) }.session.select(index))
    })
}

/// # Safety
/// See [`session`].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ddskk_next_tick_ms(handle: *mut Handle) -> i64 {
    guard(-1, || {
        // SAFETY: as the caller promises.
        let next = unsafe { session(handle) }.session.next_tick();
        next.map_or(-1, |t| i64::try_from(t.as_millis()).unwrap_or(-1))
    })
}

/// # Safety
/// See [`session`].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ddskk_tick(handle: *mut Handle) -> u32 {
    guard(0, || {
        // SAFETY: as the caller promises.
        u32::from(unsafe { session(handle) }.session.tick()) * CHANGED
    })
}

/// # Safety
/// See [`session`]; `out` can be written to.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ddskk_take_panel(handle: *mut Handle, out: *mut DdskkPanel) -> bool {
    guard(false, || {
        // SAFETY: as the caller promises.
        let h = unsafe { session(handle) };
        let Some(look) = h.session.take_look() else {
            return false;
        };
        h.forget();
        let panel = DdskkPanel {
            font: h.keep_some(look.font.as_ref()),
            font_percent: look.font_percent.unwrap_or(0),
            foreground: h.keep_some(look.colors.foreground.as_ref()),
            background: h.keep_some(look.colors.background.as_ref()),
            key_foreground: h.keep_some(look.colors.key_foreground.as_ref()),
            key_background: h.keep_some(look.colors.key_background.as_ref()),
        };
        // SAFETY: as the caller promises.
        unsafe { out.write(panel) };
        true
    })
}

/// # Safety
/// See [`session`]; `out` can be written to.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ddskk_take_commit(handle: *mut Handle, out: *mut DdskkCommit) -> bool {
    guard(false, || {
        // SAFETY: as the caller promises.
        let h = unsafe { session(handle) };
        let Some(commit) = h.session.view.commits.pop_front() else {
            return false;
        };
        h.forget();
        let commit = DdskkCommit {
            text: h.keep(&commit.text),
            cursor: commit
                .cursor
                .and_then(|c| i64::try_from(c).ok())
                .unwrap_or(-1),
        };
        // SAFETY: as the caller promises.
        unsafe { out.write(commit) };
        true
    })
}

/// # Safety
/// See [`session`]; `out` can be written to.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ddskk_view(handle: *mut Handle, out: *mut DdskkView) -> bool {
    guard(false, || {
        // SAFETY: as the caller promises.
        let h = unsafe { session(handle) };
        h.forget();
        let mut view = DdskkView {
            preedit: ptr::null(),
            preedit_cursor: 0,
            prompt: ptr::null(),
            input: ptr::null(),
            input_cursor: 0,
            help: ptr::null(),
            message: ptr::null(),
            mode: ptr::null(),
            candidates: 0,
            candidate_keys: ptr::null(),
            candidate_items: ptr::null(),
            rest: 0,
            more: false,
        };
        if let Some(line) = h.session.view.preedit.clone() {
            view.preedit = h.keep(&line.text);
            view.preedit_cursor = line.cursor;
        }
        if let Some((m, cursor)) = h.session.view.minibuffer.clone() {
            view.prompt = h.keep(&m.prompt);
            view.input = h.keep(&m.text);
            view.input_cursor = cursor;
            if let Some(help) = m.help {
                view.help = h.keep(&help);
            }
        }
        if let Some(message) = h.session.view.message.clone() {
            view.message = h.keep(&message);
        }
        let mode = h.session.mode_label().to_owned();
        view.mode = h.keep(&mode);
        if let Some(list) = h.session.view.candidates.clone() {
            for (key, item) in list.keys.iter().zip(&list.items) {
                let (key, item) = (h.keep(key), h.keep(item));
                h.keys.push(key);
                h.items.push(item);
            }
            view.candidates = h.items.len();
            view.candidate_keys = h.keys.as_ptr();
            view.candidate_items = h.items.as_ptr();
            view.rest = list.rest;
            view.more = list.more;
        }
        // SAFETY: as the caller promises.
        unsafe { out.write(view) };
        true
    })
}
