//! The text service: activation and key events.
//!
//! TSF calls it on the application's UI thread (apartment-threaded COM),
//! so the state lives in `Cell`/`RefCell` without locks.

use std::cell::{Cell, RefCell};

use windows::Win32::Foundation::{LPARAM, WPARAM};
use windows::Win32::UI::Input::KeyboardAndMouse::{GetKeyState, VK_CONTROL, VK_MENU, VK_SHIFT};
use windows::Win32::UI::TextServices::{
    ITfContext, ITfEditSession, ITfKeyEventSink, ITfKeyEventSink_Impl, ITfKeystrokeMgr,
    ITfTextInputProcessor_Impl, ITfTextInputProcessorEx, ITfTextInputProcessorEx_Impl,
    ITfThreadMgr, TF_CONTEXT_EDIT_CONTEXT_FLAGS, TF_ES_ASYNCDONTCARE, TF_ES_READWRITE,
};
use windows_core::{BOOL, GUID, IUnknownImpl, Interface, Ref, Result, implement};

use super::edit::InsertText;
use super::{ApartmentBound, DllRef, guard, wide};
use crate::key::{KeyUpTracker, Modifiers, TEST_TEXT, is_test_key};

#[implement(ITfTextInputProcessorEx, ITfKeyEventSink)]
pub struct TextService {
    state: ApartmentBound<State>,
    _dll: DllRef,
}

struct State {
    /// Set between ActivateEx and Deactivate.
    thread_mgr: RefCell<Option<ITfThreadMgr>>,
    client_id: Cell<u32>,
    key_up: RefCell<KeyUpTracker>,
}

impl TextService {
    pub fn new() -> Self {
        TextService {
            state: ApartmentBound::new(State {
                thread_mgr: RefCell::new(None),
                client_id: Cell::new(0),
                key_up: RefCell::new(KeyUpTracker::default()),
            }),
            _dll: DllRef::new(),
        }
    }

    /// Insert `text` at the selection of `context` through an edit session.
    fn insert(&self, context: &ITfContext, text: &str) -> Result<()> {
        let session: ITfEditSession = InsertText::new(context.clone(), wide(text)).into();
        let flags = TF_CONTEXT_EDIT_CONTEXT_FLAGS(TF_ES_ASYNCDONTCARE.0 | TF_ES_READWRITE.0);
        // SAFETY: `context` is a live context handed to us by TSF.
        let hr =
            unsafe { context.RequestEditSession(self.state.client_id.get(), &session, flags)? };
        hr.ok()
    }
}

fn key_down(vk: i32) -> bool {
    // SAFETY: GetKeyState has no preconditions.
    unsafe { GetKeyState(vk) < 0 }
}

fn modifiers() -> Modifiers {
    Modifiers {
        ctrl: key_down(VK_CONTROL.0.into()),
        shift: key_down(VK_SHIFT.0.into()),
        alt: key_down(VK_MENU.0.into()),
    }
}

fn virtual_key(wparam: WPARAM) -> u16 {
    // Virtual-key codes fit in the low 16 bits (in practice 8).
    (wparam.0 & 0xFFFF) as u16
}

impl ITfTextInputProcessor_Impl for TextService_Impl {
    fn Activate(&self, thread_mgr: Ref<ITfThreadMgr>, client_id: u32) -> Result<()> {
        ITfTextInputProcessorEx_Impl::ActivateEx(self, thread_mgr, client_id, 0)
    }

    fn Deactivate(&self) -> Result<()> {
        guard(|| {
            self.state.key_up.borrow_mut().reset();
            if let Some(thread_mgr) = self.state.thread_mgr.borrow_mut().take() {
                let keystrokes: ITfKeystrokeMgr = thread_mgr.cast()?;
                // SAFETY: undoes the AdviseKeyEventSink of ActivateEx.
                let _ = unsafe { keystrokes.UnadviseKeyEventSink(self.state.client_id.get()) };
            }
            self.state.client_id.set(0);
            Ok(())
        })
    }
}

impl ITfTextInputProcessorEx_Impl for TextService_Impl {
    fn ActivateEx(&self, thread_mgr: Ref<ITfThreadMgr>, client_id: u32, _flags: u32) -> Result<()> {
        guard(|| {
            let thread_mgr = thread_mgr.ok()?.clone();
            let keystrokes: ITfKeystrokeMgr = thread_mgr.cast()?;
            let sink: ITfKeyEventSink = self.to_interface();
            // SAFETY: sink is this object; it is unadvised in Deactivate.
            unsafe { keystrokes.AdviseKeyEventSink(client_id, &sink, true)? };
            self.state.client_id.set(client_id);
            *self.state.thread_mgr.borrow_mut() = Some(thread_mgr);
            Ok(())
        })
    }
}

impl ITfKeyEventSink_Impl for TextService_Impl {
    fn OnSetFocus(&self, _foreground: BOOL) -> Result<()> {
        guard(|| {
            self.state.key_up.borrow_mut().reset();
            Ok(())
        })
    }

    // OnTest* only decide; they never change the document.

    fn OnTestKeyDown(&self, _context: Ref<ITfContext>, wparam: WPARAM, _: LPARAM) -> Result<BOOL> {
        guard(|| Ok(is_test_key(virtual_key(wparam), modifiers()).into()))
    }

    fn OnTestKeyUp(&self, _context: Ref<ITfContext>, wparam: WPARAM, _: LPARAM) -> Result<BOOL> {
        guard(|| {
            Ok(self
                .state
                .key_up
                .borrow()
                .wants_up(virtual_key(wparam))
                .into())
        })
    }

    fn OnKeyDown(&self, context: Ref<ITfContext>, wparam: WPARAM, _: LPARAM) -> Result<BOOL> {
        guard(|| {
            let vk = virtual_key(wparam);
            if !is_test_key(vk, modifiers()) {
                return Ok(false.into());
            }
            self.insert(context.ok()?, TEST_TEXT)?;
            self.state.key_up.borrow_mut().took_down(vk);
            Ok(true.into())
        })
    }

    fn OnKeyUp(&self, _context: Ref<ITfContext>, wparam: WPARAM, _: LPARAM) -> Result<BOOL> {
        guard(|| {
            Ok(self
                .state
                .key_up
                .borrow_mut()
                .take_up(virtual_key(wparam))
                .into())
        })
    }

    fn OnPreservedKey(&self, _context: Ref<ITfContext>, _guid: *const GUID) -> Result<BOOL> {
        Ok(false.into())
    }
}
