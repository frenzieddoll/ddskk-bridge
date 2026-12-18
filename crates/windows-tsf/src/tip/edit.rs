//! Edit sessions: apply [`DocOp`]s to a document.
//!
//! The composition (DDSKK's ▽/▼ text) is a TSF composition: the
//! application shows it as unconfirmed text and keeps it out of undo.
//! Committed text replaces the composition (or is inserted at the
//! selection when there is none) and ends it.

use std::cell::RefCell;
use std::mem::ManuallyDrop;
use std::rc::Rc;

use windows::Win32::Foundation::RECT;
use windows::Win32::UI::Input::KeyboardAndMouse::{
    GetAsyncKeyState, INPUT, INPUT_0, INPUT_KEYBOARD, KEYBD_EVENT_FLAGS, KEYBDINPUT,
    KEYEVENTF_EXTENDEDKEY, KEYEVENTF_KEYUP, MAPVK_VK_TO_VSC, MapVirtualKeyW, SendInput,
    VIRTUAL_KEY, VK_LEFT, VK_LSHIFT, VK_RSHIFT,
};
use windows::Win32::UI::TextServices::{
    INSERT_TEXT_AT_SELECTION_FLAGS, ITfComposition, ITfCompositionSink, ITfContext,
    ITfContextComposition, ITfEditSession, ITfEditSession_Impl, ITfInsertAtSelection, ITfRange,
    TF_AE_END, TF_ANCHOR_END, TF_ANCHOR_START, TF_IAS_QUERYONLY, TF_SELECTION, TF_SELECTIONSTYLE,
    TS_SS_TRANSITORY,
};
use windows_core::{BOOL, Interface, Result, implement};

use super::{ApartmentBound, guard, panel, trace, wide};
use ddskk_bridge_frontend::DocOp;

/// The composition the text service owns, and the context it lives in.
pub struct Composition {
    pub composition: ITfComposition,
    pub context: ITfContext,
}

/// Shared between the text service and its edit sessions.
pub type CompositionSlot = Rc<RefCell<Option<Composition>>>;

#[implement(ITfEditSession)]
pub struct ApplyOps {
    inner: ApartmentBound<Inner>,
}

struct Inner {
    context: ITfContext,
    ops: Vec<DocOp>,
    slot: CompositionSlot,
    sink: ITfCompositionSink,
}

impl ApplyOps {
    /// `context` must be the composition's context if there is one.
    pub fn new(
        context: ITfContext,
        ops: Vec<DocOp>,
        slot: CompositionSlot,
        sink: ITfCompositionSink,
    ) -> Self {
        ApplyOps {
            inner: ApartmentBound::new(Inner {
                context,
                ops,
                slot,
                sink,
            }),
        }
    }
}

impl ITfEditSession_Impl for ApplyOps_Impl {
    fn DoEditSession(&self, ec: u32) -> Result<()> {
        guard(|| {
            let t0 = trace::now();
            let inner = &*self.inner;
            for op in &inner.ops {
                // SAFETY: `ec` is the write cookie TSF passed to this
                // session; it is valid for the duration of this call.
                unsafe { inner.apply(ec, op)? };
                if trace::enabled()
                    && let Ok(json) = serde_json::to_string(&op.to_effect())
                {
                    trace::record(format_args!("op {} {json}", trace::now()));
                }
            }
            if trace::enabled() {
                let t1 = trace::now();
                trace::record(format_args!("edit {} {t0} {t1}", inner.ops.len()));
            }
            // SAFETY: a plain query of the context.
            if unsafe { is_transitory(&inner.context) } {
                let after = inner.ops.iter().map(after_caret).sum();
                press_left(after);
            }
            Ok(())
        })
    }
}

impl Inner {
    unsafe fn apply(&self, ec: u32, op: &DocOp) -> Result<()> {
        match op {
            DocOp::ShowCandidates(list) => {
                // SAFETY: see DoEditSession.
                let anchor = unsafe { self.composition_rect(ec) };
                return panel::show_candidates(list, anchor);
            }
            DocOp::HideCandidates => return panel::hide_candidates(),
            DocOp::ShowRegistration(registration) => {
                // SAFETY: see DoEditSession.
                let anchor = unsafe { self.composition_rect(ec) };
                return panel::show_registration(registration, anchor);
            }
            DocOp::HideRegistration => return panel::hide_registration(),
            DocOp::ShowMessage(text) => {
                // SAFETY: see DoEditSession.
                let anchor = unsafe {
                    self.composition_rect(ec)
                        .or_else(|| self.selection_rect(ec))
                };
                return panel::show_message(text, anchor);
            }
            DocOp::ShowAnnotation(annotation) => {
                // SAFETY: see DoEditSession.
                let anchor = unsafe { self.composition_rect(ec) };
                return panel::show_annotation(annotation, anchor);
            }
            DocOp::HideMessage => {
                panel::hide_message();
                return Ok(());
            }
            _ => {}
        }
        // The slot is never borrowed across a COM call, so a sink called
        // back from TSF can still use it.
        let current = self.slot.borrow_mut().take();
        // SAFETY: see DoEditSession.
        unsafe {
            match op {
                DocOp::Commit { text, cursor } => match current {
                    Some(c) => {
                        let range = c.composition.GetRange()?;
                        range.SetText(ec, 0, &wide(text))?;
                        move_caret(&c.context, ec, &range, *cursor)?;
                        c.composition.EndComposition(ec)?;
                    }
                    None => {
                        let insert: ITfInsertAtSelection = self.context.cast()?;
                        let range = insert.InsertTextAtSelection(
                            ec,
                            INSERT_TEXT_AT_SELECTION_FLAGS(0),
                            &wide(text),
                        )?;
                        move_caret(&self.context, ec, &range, *cursor)?;
                    }
                },
                DocOp::SetPreedit { text, cursor } => {
                    let c = match current {
                        Some(c) => c,
                        None => self.start(ec)?,
                    };
                    let range = c.composition.GetRange()?;
                    range.SetText(ec, 0, &wide(text))?;
                    move_caret(&c.context, ec, &range, Some(*cursor))?;
                    *self.slot.borrow_mut() = Some(c);
                }
                DocOp::EndComposition => {
                    panel::hide();
                    if let Some(c) = current {
                        let range = c.composition.GetRange()?;
                        range.SetText(ec, 0, &[])?;
                        c.composition.EndComposition(ec)?;
                    }
                }
                DocOp::ShowCandidates(_)
                | DocOp::HideCandidates
                | DocOp::ShowRegistration(_)
                | DocOp::HideRegistration
                | DocOp::ShowMessage(_)
                | DocOp::ShowAnnotation(_)
                | DocOp::HideMessage => unreachable!(),
            }
        }
        Ok(())
    }

    /// The composition's position on the screen, if the application
    /// knows it (it may not have laid the text out yet).
    unsafe fn composition_rect(&self, ec: u32) -> Option<RECT> {
        let (composition, context) = {
            let slot = self.slot.borrow();
            let c = slot.as_ref()?;
            (c.composition.clone(), c.context.clone())
        };
        // SAFETY: see DoEditSession.
        unsafe {
            let range = composition.GetRange().ok()?;
            range_rect(&context, ec, &range)
        }
    }

    /// Where the selection is on the screen, for a message while nothing
    /// is composed.
    unsafe fn selection_rect(&self, ec: u32) -> Option<RECT> {
        // SAFETY: see DoEditSession.
        unsafe {
            let insert: ITfInsertAtSelection = self.context.cast().ok()?;
            let range = insert
                .InsertTextAtSelection(ec, TF_IAS_QUERYONLY, &[])
                .ok()?;
            range_rect(&self.context, ec, &range)
        }
    }

    /// Start a composition at the selection.
    unsafe fn start(&self, ec: u32) -> Result<Composition> {
        // SAFETY: see DoEditSession.
        unsafe {
            let insert: ITfInsertAtSelection = self.context.cast()?;
            let range = insert.InsertTextAtSelection(ec, TF_IAS_QUERYONLY, &[])?;
            let compositions: ITfContextComposition = self.context.cast()?;
            let composition = compositions.StartComposition(ec, &range, &self.sink)?;
            Ok(Composition {
                composition,
                context: self.context.clone(),
            })
        }
    }
}

/// The position of `range` on the screen, if the application knows it.
unsafe fn range_rect(context: &ITfContext, ec: u32, range: &ITfRange) -> Option<RECT> {
    // SAFETY: see DoEditSession.
    unsafe {
        let view = context.GetActiveView().ok()?;
        let mut rect = RECT::default();
        let mut clipped = BOOL::default();
        view.GetTextExt(ec, range, &mut rect, &mut clipped).ok()?;
        (rect != RECT::default()).then_some(rect)
    }
}

/// Whether the application knows only IMM32 (an EDIT control...): TSF gives
/// it the committed text, but not where the caret goes.
unsafe fn is_transitory(context: &ITfContext) -> bool {
    // SAFETY: see the caller.
    unsafe { context.GetStatus() }.is_ok_and(|s| s.dwStaticFlags & TS_SS_TRANSITORY != 0)
}

/// Characters a commit leaves after the caret.
fn after_caret(op: &DocOp) -> usize {
    match op {
        DocOp::Commit {
            text,
            cursor: Some(cursor),
        } => {
            let units: Vec<u16> = text.encode_utf16().skip(*cursor as usize).collect();
            String::from_utf16_lossy(&units).chars().count()
        }
        _ => 0,
    }
}

/// Marks the keys of [`press_left`] (`GetMessageExtraInfo`).
pub const OWN_KEY: usize = 0x4444_534B;

/// Press the left arrow `count` times, for [`is_transitory`] documents.
/// Input comes after posted messages, so the application has the text by
/// then. Shift, held for `(`, would select: it is up meanwhile.
fn press_left(count: usize) {
    if count == 0 {
        return;
    }
    let key = |vk: VIRTUAL_KEY, up: bool| {
        let mut flags = KEYBD_EVENT_FLAGS(0);
        if vk == VK_LEFT || vk == VK_RSHIFT {
            flags |= KEYEVENTF_EXTENDEDKEY;
        }
        if up {
            flags |= KEYEVENTF_KEYUP;
        }
        INPUT {
            r#type: INPUT_KEYBOARD,
            Anonymous: INPUT_0 {
                ki: KEYBDINPUT {
                    wVk: vk,
                    // SAFETY: a plain table lookup.
                    wScan: unsafe { MapVirtualKeyW(vk.0.into(), MAPVK_VK_TO_VSC) } as u16,
                    dwFlags: flags,
                    time: 0,
                    dwExtraInfo: OWN_KEY,
                },
            },
        }
    };
    // SAFETY: plain query of the keyboard.
    let held = [VK_LSHIFT, VK_RSHIFT]
        .into_iter()
        .filter(|vk| unsafe { GetAsyncKeyState(vk.0.into()) } < 0)
        .collect::<Vec<_>>();
    let mut inputs: Vec<INPUT> = held.iter().map(|&vk| key(vk, true)).collect();
    for _ in 0..count {
        inputs.extend([key(VK_LEFT, false), key(VK_LEFT, true)]);
    }
    inputs.extend(held.iter().map(|&vk| key(vk, false)));
    // SAFETY: an array of initialized INPUTs and their size.
    unsafe { SendInput(&inputs, size_of::<INPUT>() as i32) };
}

/// Put the caret `cursor` UTF-16 units into `range`, or at its end.
unsafe fn move_caret(
    context: &ITfContext,
    ec: u32,
    range: &ITfRange,
    cursor: Option<u32>,
) -> Result<()> {
    // SAFETY: see DoEditSession.
    unsafe {
        let caret = range.Clone()?;
        if let Some(cursor) = cursor {
            caret.Collapse(ec, TF_ANCHOR_START)?;
            let mut moved = 0;
            caret.ShiftStart(ec, cursor as i32, &mut moved, std::ptr::null())?;
            caret.Collapse(ec, TF_ANCHOR_START)?;
        } else {
            caret.Collapse(ec, TF_ANCHOR_END)?;
        }
        set_caret(context, ec, caret)
    }
}

/// Put the caret at `range` (collapsed).
unsafe fn set_caret(context: &ITfContext, ec: u32, range: ITfRange) -> Result<()> {
    let selection = TF_SELECTION {
        range: ManuallyDrop::new(Some(range)),
        style: TF_SELECTIONSTYLE {
            ase: TF_AE_END,
            fInterimChar: false.into(),
        },
    };
    // SAFETY: see DoEditSession.
    let result = unsafe { context.SetSelection(ec, std::slice::from_ref(&selection)) };
    drop(ManuallyDrop::into_inner(selection.range));
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn characters_after_the_caret() {
        let commit = |text: &str, cursor| DocOp::Commit {
            text: text.into(),
            cursor,
        };
        assert_eq!(after_caret(&commit("漢字「」", Some(3))), 1);
        assert_eq!(after_caret(&commit("「𠮷」", Some(1))), 2);
        assert_eq!(after_caret(&commit("「」", Some(9))), 0);
        assert_eq!(after_caret(&commit("「」", None)), 0);
        assert_eq!(after_caret(&DocOp::EndComposition), 0);
    }
}
