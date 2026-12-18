//! The text service: activation, focus, key events and the composition.
//!
//! TSF calls it on the application's UI thread (apartment-threaded COM),
//! so the state lives in `Cell`/`RefCell` without locks. The frontend
//! (routing and IPC) is never borrowed across a call into TSF, and IPC
//! never happens inside an edit session, so no document lock is held
//! while waiting for Emacs.

use std::cell::{Cell, RefCell};
use std::rc::Rc;

use ddskk_bridge_protocol::KeyKind;
use windows::Win32::Foundation::{LPARAM, WPARAM};
use windows::Win32::System::LibraryLoader::GetModuleFileNameW;
use windows::Win32::System::Variant::{VT_I4, VariantClear};
use windows::Win32::UI::Input::KeyboardAndMouse::{
    VIRTUAL_KEY, VK_CAPITAL, VK_CONTROL, VK_LWIN, VK_MENU, VK_RWIN, VK_SHIFT,
};
use windows::Win32::UI::TextServices::{
    GUID_COMPARTMENT_EMPTYCONTEXT, GUID_COMPARTMENT_KEYBOARD_DISABLED, ITfCompartmentMgr,
    ITfComposition, ITfCompositionSink, ITfCompositionSink_Impl, ITfContext, ITfDocumentMgr,
    ITfEditSession, ITfKeyEventSink, ITfKeyEventSink_Impl, ITfKeystrokeMgr, ITfLangBarItemMgr,
    ITfSource, ITfTextInputProcessor_Impl, ITfTextInputProcessorEx, ITfTextInputProcessorEx_Impl,
    ITfThreadMgr, ITfThreadMgrEventSink, ITfThreadMgrEventSink_Impl, TF_CONTEXT_EDIT_CONTEXT_FLAGS,
    TF_ES_ASYNCDONTCARE, TF_ES_READWRITE, TF_INVALID_COOKIE,
};
use windows::Win32::UI::WindowsAndMessaging::GetMessageExtraInfo;
use windows_core::{BOOL, ComObject, GUID, IUnknownImpl, Interface, Ref, Result, implement};

use super::connector::ServerConnector;
use super::edit::{ApplyOps, CompositionSlot, OWN_KEY};
use super::keys::key_event;
use super::langbar::{ModeButton, as_item};
use super::panel;
use super::trace;
use super::{ApartmentBound, DllRef, guard};
use ddskk_bridge_frontend::{DocOp, Frontend};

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
    /// Taskbar mode indicator; on the language bar while activated.
    mode_button: ComObject<ModeButton>,
    /// The application ended our composition; the frontend is told at
    /// the next key event (not inside the application's edit session).
    terminated: Cell<bool>,
}

impl TextService {
    pub fn new() -> Self {
        // Created and freed lines let tests count live objects (COM
        // lifetime: ddskk-bridge-tsf-harness lifetime).
        if trace::enabled() {
            trace::record(format_args!("service new {}", trace::now()));
        }
        let exe = host_exe();
        let disabled = disabled_by_default(&exe);
        let mut frontend = Frontend::new(ServerConnector::new(exe));
        frontend.set_disabled_default(disabled);
        TextService {
            state: ApartmentBound::new(State {
                thread_mgr: RefCell::new(None),
                client_id: Cell::new(0),
                thread_mgr_sink_cookie: Cell::new(TF_INVALID_COOKIE),
                frontend: RefCell::new(frontend),
                composition: Rc::new(RefCell::new(None)),
                mode_button: ComObject::new(ModeButton::new()),
                terminated: Cell::new(false),
            }),
            _dll: DllRef::new(),
        }
    }
}

impl Drop for TextService {
    fn drop(&mut self) {
        if trace::enabled() {
            trace::record(format_args!("service drop {}", trace::now()));
        }
    }
}

/// The name of this application's executable, without the directory.
fn host_exe() -> String {
    let mut buf = vec![0u16; 260];
    loop {
        // SAFETY: `None` means the executable of this process.
        let len = unsafe { GetModuleFileNameW(None, &mut buf) } as usize;
        // A full buffer means a cut path, whose end is what we need.
        if len < buf.len() || buf.len() > 0x8000 {
            let path = String::from_utf16_lossy(&buf[..len.min(buf.len())]);
            return path.rsplit(['\\', '/']).next().unwrap_or("").to_owned();
        }
        buf.resize(buf.len() * 2, 0);
    }
}

/// Whether the IME does nothing in `exe` until the launcher knows the
/// user's `ddskk-bridge-disabled-applications`: its default, Emacs, which
/// has DDSKK itself.
fn disabled_by_default(exe: &str) -> bool {
    let name = exe.to_lowercase();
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

    /// Show the mode the frontend knows of in the taskbar.
    /// Also applies the frontend settings of a newly connected server.
    fn sync_mode(&self) {
        let settings = self.frontend().take_settings();
        if let Some(settings) = settings {
            self.state
                .mode_button
                .set_labels(settings.mode_labels.clone().unwrap_or_default());
            let _ = panel::configure(&settings);
        }
        let mode = self.state.frontend.borrow().mode();
        self.state.mode_button.set_mode(mode);
    }

    /// Tell the frontend about a composition the application ended.
    fn flush_terminated(&self) -> Result<()> {
        if self.state.terminated.replace(false) {
            let ops = self.frontend().composition_terminated();
            self.apply(ops, None)?;
        }
        Ok(())
    }

    fn test_key(
        &self,
        context: Ref<ITfContext>,
        wparam: WPARAM,
        lparam: LPARAM,
        kind: KeyKind,
    ) -> Result<BOOL> {
        // SAFETY: plain query of the message being processed.
        if unsafe { GetMessageExtraInfo() }.0 as usize == OWN_KEY {
            // The arrow of `edit::press_left` is for the application; the
            // caret stays where the engine thinks it is.
            return Ok(false.into());
        }
        let t0 = trace::now();
        self.flush_terminated()?;
        // Also for a key the application gets: OnKeyDown does not see it.
        if kind == KeyKind::Down && !is_modifier(wparam) {
            panel::hide_message();
        }
        let key = key_event(wparam, lparam, kind);
        let taken = if kind == KeyKind::Down && keyboard_disabled(context.as_ref()) {
            false
        } else {
            self.frontend().test_key(&key)
        };
        // Testing may have found a server started elsewhere.
        self.sync_mode();
        if trace::enabled() {
            let t1 = trace::now();
            trace::record(format_args!(
                "test {:?} {} {} {t0} {t1}",
                kind,
                wparam.0 & 0xFF,
                u8::from(taken)
            ));
        }
        Ok(taken.into())
    }

    fn key(
        &self,
        context: Ref<ITfContext>,
        wparam: WPARAM,
        lparam: LPARAM,
        kind: KeyKind,
    ) -> Result<BOOL> {
        let t0 = trace::now();
        self.flush_terminated()?;
        if kind == KeyKind::Down && !is_modifier(wparam) {
            panel::hide_message();
        }
        let key = key_event(wparam, lparam, kind);
        // The key-up of a key we took is still ours (the frontend knows).
        if kind == KeyKind::Down && keyboard_disabled(context.as_ref()) {
            return Ok(false.into());
        }
        let outcome = self.frontend().key(key);
        let t1 = trace::now();
        self.sync_mode();
        self.apply(outcome.ops, context.as_ref())?;
        if trace::enabled() {
            // t1: the engine answered (IPC); t2: the edit session is done
            // when TSF ran it synchronously.
            let t2 = trace::now();
            trace::record(format_args!(
                "key {:?} {} {} {t0} {t1} {t2}",
                kind,
                wparam.0 & 0xFF,
                u8::from(outcome.taken)
            ));
        }
        Ok(outcome.taken.into())
    }
}

impl ITfTextInputProcessor_Impl for TextService_Impl {
    fn Activate(&self, thread_mgr: Ref<ITfThreadMgr>, client_id: u32) -> Result<()> {
        ITfTextInputProcessorEx_Impl::ActivateEx(self, thread_mgr, client_id, 0)
    }

    fn Deactivate(&self) -> Result<()> {
        guard(|| {
            if trace::enabled() {
                trace::record(format_args!("deactivate {}", trace::now()));
            }
            // End the composition while the client id is still valid.
            let ops = self.frontend().set_enabled(false);
            let _ = self.apply(ops, None);
            panel::destroy();
            self.state.composition.borrow_mut().take();
            if let Some(thread_mgr) = self.state.thread_mgr.borrow_mut().take() {
                // SAFETY: undoes the advises of ActivateEx.
                unsafe {
                    if let Ok(langbar) = thread_mgr.cast::<ITfLangBarItemMgr>() {
                        let _ = langbar.RemoveItem(&as_item(&self.state.mode_button));
                    }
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
            if trace::enabled() {
                trace::record(format_args!("activate {}", trace::now()));
            }
            // SAFETY: plain query; a failure means no focused document.
            let focused = unsafe { thread_mgr.GetFocus() }.is_ok();
            *self.state.thread_mgr.borrow_mut() = Some(thread_mgr);
            {
                let mut frontend = self.frontend();
                frontend.set_enabled(true);
                frontend.set_focus(focused);
            }
            self.sync_mode();
            if let Ok(langbar) = thread_mgr_ref(&self.state.thread_mgr)?.cast::<ITfLangBarItemMgr>()
            {
                // SAFETY: the item is ours; Deactivate removes it. Without
                // it there is no indicator, which is not worth failing for.
                let _ = unsafe { langbar.AddItem(&as_item(&self.state.mode_button)) };
            }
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
            panel::hide_message();
            let ops = self.frontend().set_focus(!focus.is_null());
            self.sync_mode();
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
    fn OnCompositionTerminated(&self, ec: u32, composition: Ref<ITfComposition>) -> Result<()> {
        guard(|| {
            // We only own one composition at a time; it is gone now.
            self.state.composition.borrow_mut().take();
            panel::hide();
            panel::hide_message();
            self.state.terminated.set(true);
            // The application ends the composition itself, e.g. when the
            // focus moves, before our own cancel arrives. Its text (▽...)
            // would stay in the document; remove it, as losing the focus
            // cancels the composition (ADR-005). `ec` is a write cookie
            // given for exactly this.
            if let Some(composition) = composition.as_ref() {
                // SAFETY: `ec` is valid for the duration of this call.
                unsafe {
                    let range = composition.GetRange()?;
                    range.SetText(ec, 0, &[])?;
                }
            }
            Ok(())
        })
    }
}

/// Whether the key is only a modifier, which does not remove a message.
fn is_modifier(wparam: WPARAM) -> bool {
    let vk = VIRTUAL_KEY(wparam.0 as u16);
    [VK_SHIFT, VK_CONTROL, VK_MENU, VK_LWIN, VK_RWIN, VK_CAPITAL].contains(&vk)
}

/// Whether the application asked text services to leave the keyboard
/// alone in `context`. Chromium-based browsers do so while no editable
/// field has the focus (and in password fields): taking keys there would
/// hide them from the page, e.g. Vimium's `j` never saw its key-up and
/// kept scrolling.
fn keyboard_disabled(context: Option<&ITfContext>) -> bool {
    let Some(compartments) = context.and_then(|c| c.cast::<ITfCompartmentMgr>().ok()) else {
        return false;
    };
    [
        GUID_COMPARTMENT_KEYBOARD_DISABLED,
        GUID_COMPARTMENT_EMPTYCONTEXT,
    ]
    .iter()
    .any(|guid| {
        // SAFETY: plain queries; the VARIANT is ours and cleared here.
        unsafe {
            let Ok(compartment) = compartments.GetCompartment(guid) else {
                return false;
            };
            let Ok(mut value) = compartment.GetValue() else {
                return false;
            };
            let on = value.Anonymous.Anonymous.vt == VT_I4
                && value.Anonymous.Anonymous.Anonymous.lVal != 0;
            let _ = VariantClear(&mut value);
            on
        }
    })
}

fn thread_mgr_ref(cell: &RefCell<Option<ITfThreadMgr>>) -> Result<ITfThreadMgr> {
    cell.borrow()
        .clone()
        .ok_or_else(|| windows::Win32::Foundation::E_UNEXPECTED.into())
}

impl ITfKeyEventSink_Impl for TextService_Impl {
    fn OnSetFocus(&self, _foreground: BOOL) -> Result<()> {
        Ok(())
    }

    // OnTest* only decide; they never change the document.

    fn OnTestKeyDown(
        &self,
        context: Ref<ITfContext>,
        wparam: WPARAM,
        lparam: LPARAM,
    ) -> Result<BOOL> {
        guard(|| self.test_key(context, wparam, lparam, KeyKind::Down))
    }

    fn OnTestKeyUp(
        &self,
        context: Ref<ITfContext>,
        wparam: WPARAM,
        lparam: LPARAM,
    ) -> Result<BOOL> {
        guard(|| self.test_key(context, wparam, lparam, KeyKind::Up))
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
