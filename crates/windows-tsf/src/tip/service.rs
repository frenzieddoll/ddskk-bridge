//! The text service: activation, focus, key events and the composition.
//!
//! TSF calls it on the application's UI thread (apartment-threaded COM),
//! so the state lives in `Cell`/`RefCell` without locks. The frontend
//! (routing and IPC) is never borrowed across a call into TSF, and IPC
//! never happens inside an edit session, so no document lock is held
//! while waiting for Emacs.

use std::cell::{Cell, RefCell};
use std::rc::Rc;

use ddskk_ime_protocol::KeyKind;
use windows::Win32::Foundation::{LPARAM, WPARAM};
use windows::Win32::System::LibraryLoader::GetModuleFileNameW;
use windows::Win32::UI::TextServices::{
    ITfComposition, ITfCompositionSink, ITfCompositionSink_Impl, ITfContext, ITfDocumentMgr,
    ITfEditSession, ITfKeyEventSink, ITfKeyEventSink_Impl, ITfKeystrokeMgr, ITfSource,
    ITfTextInputProcessor_Impl, ITfTextInputProcessorEx, ITfTextInputProcessorEx_Impl,
    ITfThreadMgr, ITfThreadMgrEventSink, ITfThreadMgrEventSink_Impl, TF_CONTEXT_EDIT_CONTEXT_FLAGS,
    TF_ES_ASYNCDONTCARE, TF_ES_READWRITE, TF_INVALID_COOKIE,
};
use windows_core::{BOOL, GUID, IUnknownImpl, Interface, Ref, Result, implement};

use super::connector::ServerConnector;
use super::edit::{ApplyOps, CompositionSlot};
use super::keys::key_event;
use super::{ApartmentBound, DllRef, guard};
use crate::frontend::{DocOp, Frontend};

#[implement(
    ITfTextInputProcessorEx,
    ITfKeyEventSink,
    ITfThreadMgrEventSink,
    ITfCompositionSink
)]
pub struct TextService {
    state: ApartmentBound<State>,
    _dll: DllRef,
}

struct State {
    /// Set between ActivateEx and Deactivate.
    thread_mgr: RefCell<Option<ITfThreadMgr>>,
    client_id: Cell<u32>,
    thread_mgr_sink_cookie: Cell<u32>,
    frontend: RefCell<Frontend<ServerConnector>>,
    composition: CompositionSlot,
    /// The application ended our composition; the frontend is told at
    /// the next key event (not inside the application's edit session).
    terminated: Cell<bool>,
}

impl TextService {
    pub fn new() -> Self {
        TextService {
            state: ApartmentBound::new(State {
                thread_mgr: RefCell::new(None),
                client_id: Cell::new(0),
                thread_mgr_sink_cookie: Cell::new(TF_INVALID_COOKIE),
                frontend: RefCell::new(Frontend::new(ServerConnector::new())),
                composition: Rc::new(RefCell::new(None)),
                terminated: Cell::new(false),
            }),
            _dll: DllRef::new(),
        }
    }
}

/// IME keys must not reach Emacs's own windows through the IME: Emacs
/// has DDSKK itself.
fn host_is_emacs() -> bool {
    let mut buf = [0u16; 260];
    // SAFETY: `None` means the executable of this process.
    let len = unsafe { GetModuleFileNameW(None, &mut buf) } as usize;
    let path = String::from_utf16_lossy(&buf[..len.min(buf.len())]).to_lowercase();
    let name = path.rsplit(['\\', '/']).next().unwrap_or("");
    name.starts_with("emacs") && name.ends_with(".exe")
}

impl TextService_Impl {
    fn frontend(&self) -> std::cell::RefMut<'_, Frontend<ServerConnector>> {
        self.state.frontend.borrow_mut()
    }

    /// Apply `ops` in an edit session: on the composition's context if
    /// there is a composition, otherwise on `key_context`.
    fn apply(&self, ops: Vec<DocOp>, key_context: Option<&ITfContext>) -> Result<()> {
        if ops.is_empty() {
            return Ok(());
        }
        let composition_context = self
            .state
            .composition
            .borrow()
            .as_ref()
            .map(|c| c.context.clone());
        let Some(context) = composition_context.or_else(|| key_context.cloned()) else {
            return Ok(());
        };
        let sink: ITfCompositionSink = self.to_interface();
        let session: ITfEditSession = ApplyOps::new(
            context.clone(),
            ops,
            Rc::clone(&self.state.composition),
            sink,
        )
        .into();
        let flags = TF_CONTEXT_EDIT_CONTEXT_FLAGS(TF_ES_ASYNCDONTCARE.0 | TF_ES_READWRITE.0);
        // SAFETY: `context` is a live context; the client id is ours.
        let hr =
            unsafe { context.RequestEditSession(self.state.client_id.get(), &session, flags)? };
        hr.ok()
    }

    /// Tell the frontend about a composition the application ended.
    fn flush_terminated(&self) -> Result<()> {
        if self.state.terminated.replace(false) {
            let ops = self.frontend().composition_terminated();
            self.apply(ops, None)?;
        }
        Ok(())
    }

    fn test_key(&self, wparam: WPARAM, lparam: LPARAM, kind: KeyKind) -> Result<BOOL> {
        self.flush_terminated()?;
        let key = key_event(wparam, lparam, kind);
        Ok(self.frontend().test_key(&key).into())
    }

    fn key(
        &self,
        context: Ref<ITfContext>,
        wparam: WPARAM,
        lparam: LPARAM,
        kind: KeyKind,
    ) -> Result<BOOL> {
        self.flush_terminated()?;
        let key = key_event(wparam, lparam, kind);
        let outcome = self.frontend().key(key);
        self.apply(outcome.ops, context.as_ref())?;
        Ok(outcome.taken.into())
    }
}

impl ITfTextInputProcessor_Impl for TextService_Impl {
    fn Activate(&self, thread_mgr: Ref<ITfThreadMgr>, client_id: u32) -> Result<()> {
        ITfTextInputProcessorEx_Impl::ActivateEx(self, thread_mgr, client_id, 0)
    }

    fn Deactivate(&self) -> Result<()> {
        guard(|| {
            // End the composition while the client id is still valid.
            let ops = self.frontend().set_enabled(false);
            let _ = self.apply(ops, None);
            self.state.composition.borrow_mut().take();
            if let Some(thread_mgr) = self.state.thread_mgr.borrow_mut().take() {
                // SAFETY: undoes the advises of ActivateEx.
                unsafe {
                    if let Ok(keystrokes) = thread_mgr.cast::<ITfKeystrokeMgr>() {
                        let _ = keystrokes.UnadviseKeyEventSink(self.state.client_id.get());
                    }
                    let cookie = self.state.thread_mgr_sink_cookie.replace(TF_INVALID_COOKIE);
                    if cookie != TF_INVALID_COOKIE
                        && let Ok(source) = thread_mgr.cast::<ITfSource>()
                    {
                        let _ = source.UnadviseSink(cookie);
                    }
                }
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
            let source: ITfSource = thread_mgr.cast()?;
            let key_sink: ITfKeyEventSink = self.to_interface();
            let focus_sink: ITfThreadMgrEventSink = self.to_interface();
            // SAFETY: the sinks are this object; Deactivate unadvises them.
            unsafe {
                keystrokes.AdviseKeyEventSink(client_id, &key_sink, true)?;
                let cookie = source.AdviseSink(&ITfThreadMgrEventSink::IID, &focus_sink)?;
                self.state.thread_mgr_sink_cookie.set(cookie);
            }
            self.state.client_id.set(client_id);
            // SAFETY: plain query; a failure means no focused document.
            let focused = unsafe { thread_mgr.GetFocus() }.is_ok();
            *self.state.thread_mgr.borrow_mut() = Some(thread_mgr);
            let mut frontend = self.frontend();
            frontend.set_enabled(!host_is_emacs());
            frontend.set_focus(focused);
            Ok(())
        })
    }
}

impl ITfThreadMgrEventSink_Impl for TextService_Impl {
    fn OnInitDocumentMgr(&self, _: Ref<ITfDocumentMgr>) -> Result<()> {
        Ok(())
    }

    fn OnUninitDocumentMgr(&self, _: Ref<ITfDocumentMgr>) -> Result<()> {
        Ok(())
    }

    fn OnSetFocus(&self, focus: Ref<ITfDocumentMgr>, _previous: Ref<ITfDocumentMgr>) -> Result<()> {
        guard(|| {
            let ops = self.frontend().set_focus(!focus.is_null());
            self.apply(ops, None)
        })
    }

    fn OnPushContext(&self, _: Ref<ITfContext>) -> Result<()> {
        Ok(())
    }

    fn OnPopContext(&self, _: Ref<ITfContext>) -> Result<()> {
        Ok(())
    }
}

impl ITfCompositionSink_Impl for TextService_Impl {
    fn OnCompositionTerminated(&self, _ec: u32, _composition: Ref<ITfComposition>) -> Result<()> {
        guard(|| {
            // We only own one composition at a time; it is gone now.
            self.state.composition.borrow_mut().take();
            self.state.terminated.set(true);
            Ok(())
        })
    }
}

impl ITfKeyEventSink_Impl for TextService_Impl {
    fn OnSetFocus(&self, _foreground: BOOL) -> Result<()> {
        Ok(())
    }

    // OnTest* only decide; they never change the document.

    fn OnTestKeyDown(&self, _: Ref<ITfContext>, wparam: WPARAM, lparam: LPARAM) -> Result<BOOL> {
        guard(|| self.test_key(wparam, lparam, KeyKind::Down))
    }

    fn OnTestKeyUp(&self, _: Ref<ITfContext>, wparam: WPARAM, lparam: LPARAM) -> Result<BOOL> {
        guard(|| self.test_key(wparam, lparam, KeyKind::Up))
    }

    fn OnKeyDown(&self, context: Ref<ITfContext>, wparam: WPARAM, lparam: LPARAM) -> Result<BOOL> {
        guard(|| self.key(context, wparam, lparam, KeyKind::Down))
    }

    fn OnKeyUp(&self, context: Ref<ITfContext>, wparam: WPARAM, lparam: LPARAM) -> Result<BOOL> {
        guard(|| self.key(context, wparam, lparam, KeyKind::Up))
    }

    fn OnPreservedKey(&self, _: Ref<ITfContext>, _guid: *const GUID) -> Result<BOOL> {
        Ok(false.into())
    }
}
