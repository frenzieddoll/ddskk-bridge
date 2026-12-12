//! Edit session that inserts text at the selection.

use std::mem::ManuallyDrop;

use windows::Win32::UI::TextServices::{
    INSERT_TEXT_AT_SELECTION_FLAGS, ITfContext, ITfEditSession, ITfEditSession_Impl,
    ITfInsertAtSelection, TF_AE_END, TF_ANCHOR_END, TF_SELECTION, TF_SELECTIONSTYLE,
};
use windows_core::{Interface, Result, implement};

use super::{ApartmentBound, guard};

#[implement(ITfEditSession)]
pub struct InsertText {
    context: ApartmentBound<ITfContext>,
    text: Vec<u16>,
}

impl InsertText {
    pub fn new(context: ITfContext, text: Vec<u16>) -> Self {
        InsertText {
            context: ApartmentBound::new(context),
            text,
        }
    }
}

impl ITfEditSession_Impl for InsertText_Impl {
    fn DoEditSession(&self, ec: u32) -> Result<()> {
        guard(|| {
            let insert: ITfInsertAtSelection = self.context.cast()?;
            // SAFETY: `ec` is the edit cookie TSF passed to this session;
            // it is valid for the duration of this call.
            unsafe {
                let range = insert.InsertTextAtSelection(
                    ec,
                    INSERT_TEXT_AT_SELECTION_FLAGS(0),
                    &self.text,
                )?;
                // Put the caret after the inserted text.
                range.Collapse(ec, TF_ANCHOR_END)?;
                let selection = TF_SELECTION {
                    range: ManuallyDrop::new(Some(range)),
                    style: TF_SELECTIONSTYLE {
                        ase: TF_AE_END,
                        fInterimChar: false.into(),
                    },
                };
                let result = self
                    .context
                    .SetSelection(ec, std::slice::from_ref(&selection));
                drop(ManuallyDrop::into_inner(selection.range));
                result
            }
        })
    }
}
