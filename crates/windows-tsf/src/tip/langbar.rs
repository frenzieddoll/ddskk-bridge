//! The taskbar input mode indicator (あ / ア / A).
//!
//! A language bar button with GUID_LBI_INPUTMODE: Windows shows its icon
//! next to the clock while the IME is active (the TIP is registered with
//! GUID_TFCAT_TIPCAP_SYSTRAYSUPPORT). The text service calls
//! [`ModeButton::set_mode`] whenever the mode it knows of may change.

use std::cell::{Cell, RefCell};

use ddskk_ime_protocol::InputMode;
use windows::Win32::Foundation::{E_INVALIDARG, E_POINTER, POINT, RECT};
use windows::Win32::UI::TextServices::{
    GUID_LBI_INPUTMODE, ITfLangBarItem, ITfLangBarItem_Impl, ITfLangBarItemButton,
    ITfLangBarItemButton_Impl, ITfLangBarItemSink, ITfMenu, ITfSource, ITfSource_Impl,
    TF_LANGBARITEMINFO, TF_LBI_ICON, TF_LBI_STYLE_BTN_BUTTON, TF_LBI_TEXT, TF_LBI_TOOLTIP,
    TfLBIClick,
};
use windows::Win32::UI::WindowsAndMessaging::HICON;
use windows_core::{BSTR, GUID, IUnknown, Interface, Ref, Result, implement};

use super::{ApartmentBound, CLSID_TEXT_SERVICE, guard};

/// The cookie of our only sink.
const SINK_COOKIE: u32 = 1;

/// What the indicator shows. `None` (no server) is ASCII input.
pub fn label(mode: Option<InputMode>) -> &'static str {
    match mode {
        Some(InputMode::Hiragana) => "あ",
        Some(InputMode::Katakana) => "ア",
        Some(InputMode::Jisx0208Latin) => "Ａ",
        Some(InputMode::Abbrev) => "a",
        Some(InputMode::Latin) | None => "A",
    }
}

fn tooltip(mode: Option<InputMode>) -> &'static str {
    match mode {
        Some(InputMode::Hiragana) => "DDSKK: ひらがな",
        Some(InputMode::Katakana) => "DDSKK: カタカナ",
        Some(InputMode::Jisx0208Latin) => "DDSKK: 全角英数",
        Some(InputMode::Abbrev) => "DDSKK: abbrev",
        Some(InputMode::Latin) | None => "DDSKK: 英数",
    }
}

#[implement(ITfLangBarItemButton, ITfSource)]
pub struct ModeButton {
    state: ApartmentBound<State>,
}

struct State {
    mode: Cell<Option<InputMode>>,
    sink: RefCell<Option<ITfLangBarItemSink>>,
}

impl ModeButton {
    pub fn new() -> Self {
        ModeButton {
            state: ApartmentBound::new(State {
                mode: Cell::new(None),
                sink: RefCell::new(None),
            }),
        }
    }

    /// Show `mode`; tells the taskbar only when it changed.
    pub fn set_mode(&self, mode: Option<InputMode>) {
        if self.state.mode.replace(mode) == mode {
            return;
        }
        let sink = self.state.sink.borrow().clone();
        if let Some(sink) = sink {
            // SAFETY: a sink TSF gave us through AdviseSink.
            let _ = unsafe { sink.OnUpdate(TF_LBI_ICON | TF_LBI_TEXT | TF_LBI_TOOLTIP) };
        }
    }

    fn mode(&self) -> Option<InputMode> {
        self.state.mode.get()
    }
}

impl ITfLangBarItem_Impl for ModeButton_Impl {
    fn GetInfo(&self, info: *mut TF_LANGBARITEMINFO) -> Result<()> {
        if info.is_null() {
            return Err(E_POINTER.into());
        }
        let mut description = [0u16; 32];
        for (d, s) in description
            .iter_mut()
            .zip("DDSKK input mode".encode_utf16())
        {
            *d = s;
        }
        // SAFETY: checked non-null; TSF passes a writable struct.
        unsafe {
            *info = TF_LANGBARITEMINFO {
                clsidService: CLSID_TEXT_SERVICE,
                guidItem: GUID_LBI_INPUTMODE,
                dwStyle: TF_LBI_STYLE_BTN_BUTTON,
                ulSort: 0,
                szDescription: description,
            };
        }
        Ok(())
    }

    fn GetStatus(&self) -> Result<u32> {
        Ok(0)
    }

    fn Show(&self, _show: windows_core::BOOL) -> Result<()> {
        Ok(())
    }

    fn GetTooltipString(&self) -> Result<BSTR> {
        Ok(BSTR::from(tooltip(self.mode())))
    }
}

impl ITfLangBarItemButton_Impl for ModeButton_Impl {
    fn OnClick(&self, _click: TfLBIClick, _pt: &POINT, _area: *const RECT) -> Result<()> {
        // Mode changes go through DDSKK keys (C-j / C-l).
        Ok(())
    }

    fn InitMenu(&self, _menu: Ref<ITfMenu>) -> Result<()> {
        Ok(())
    }

    fn OnMenuSelect(&self, _id: u32) -> Result<()> {
        Ok(())
    }

    fn GetIcon(&self) -> Result<HICON> {
        guard(|| super::icon::text_icon(label(self.mode())))
    }

    fn GetText(&self) -> Result<BSTR> {
        Ok(BSTR::from(label(self.mode())))
    }
}

impl ITfSource_Impl for ModeButton_Impl {
    fn AdviseSink(&self, riid: *const GUID, sink: Ref<IUnknown>) -> Result<u32> {
        guard(|| {
            if riid.is_null() {
                return Err(E_POINTER.into());
            }
            // SAFETY: checked non-null.
            if unsafe { *riid } != ITfLangBarItemSink::IID {
                return Err(E_INVALIDARG.into());
            }
            let sink: ITfLangBarItemSink = sink.ok()?.cast()?;
            *self.state.sink.borrow_mut() = Some(sink);
            Ok(SINK_COOKIE)
        })
    }

    fn UnadviseSink(&self, cookie: u32) -> Result<()> {
        if cookie == SINK_COOKIE {
            self.state.sink.borrow_mut().take();
        }
        Ok(())
    }
}

/// The button as the interface TSF adds to the language bar.
pub fn as_item(button: &windows_core::ComObject<ModeButton>) -> ITfLangBarItem {
    let button: ITfLangBarItemButton = button.to_interface();
    button.into()
}

#[cfg(test)]
mod tests {
    use super::*;
    use windows::Win32::UI::WindowsAndMessaging::DestroyIcon;

    #[test]
    fn labels_follow_the_mode() {
        assert_eq!(label(None), "A");
        assert_eq!(label(Some(InputMode::Latin)), "A");
        assert_eq!(label(Some(InputMode::Hiragana)), "あ");
        assert_eq!(label(Some(InputMode::Katakana)), "ア");
    }

    #[test]
    fn mode_icons_can_be_drawn() {
        for mode in [None, Some(InputMode::Hiragana), Some(InputMode::Katakana)] {
            let icon = super::super::icon::text_icon(label(mode)).unwrap();
            assert!(!icon.is_invalid());
            // SAFETY: we own the icon.
            unsafe { DestroyIcon(icon).unwrap() };
        }
    }
}
