//! The taskbar input mode indicator (あ / ア / A).
//!
//! A language bar button with GUID_LBI_INPUTMODE: Windows shows its icon
//! next to the clock while the IME is active (the TIP is registered with
//! GUID_TFCAT_TIPCAP_SYSTRAYSUPPORT). The text service calls
//! [`ModeButton::set_mode`] whenever the mode it knows of may change.
//!
//! Right-clicking it shows [`MENU`]: through TSF (`InitMenu`) where
//! Windows asks for it, else as our own popup menu (`OnClick`); whichever
//! comes first within [`MENU_DEBOUNCE`] wins. The launcher does what the items say
//! (`ddskk_bridge_ipc_client::pipe::command`): the application we run in
//! may be sandboxed, and must not wait for dialogs.

use std::cell::{Cell, RefCell};
use std::time::{Duration, Instant};

use ddskk_bridge_ipc_client::pipe;
use ddskk_bridge_protocol::{InputMode, ModeLabels};
use windows::Win32::Foundation::{E_INVALIDARG, E_POINTER, POINT, RECT};
use windows::Win32::UI::TextServices::{
    GUID_LBI_INPUTMODE, ITfLangBarItem, ITfLangBarItem_Impl, ITfLangBarItemButton,
    ITfLangBarItemButton_Impl, ITfLangBarItemSink, ITfMenu, ITfSource, ITfSource_Impl,
    TF_LANGBARITEMINFO, TF_LBI_CLK_RIGHT, TF_LBI_ICON, TF_LBI_STYLE_BTN_BUTTON, TF_LBI_TEXT,
    TF_LBI_TOOLTIP, TF_LBMENUF_SEPARATOR, TfLBIClick,
};
use windows::Win32::UI::WindowsAndMessaging::{
    ASFW_ANY, AllowSetForegroundWindow, AppendMenuW, CreatePopupMenu, CreateWindowExW, DestroyMenu,
    DestroyWindow, HICON, MB_ICONERROR, MB_OK, MF_SEPARATOR, MF_STRING, MessageBoxW, PostMessageW,
    SetForegroundWindow, TPM_BOTTOMALIGN, TPM_NONOTIFY, TPM_RETURNCMD, TPM_RIGHTBUTTON,
    TrackPopupMenuEx, WINDOW_EX_STYLE, WM_NULL, WS_POPUP,
};
use windows::core::w;
use windows_core::{BSTR, GUID, HSTRING, IUnknown, Interface, Ref, Result, implement};

use super::{ApartmentBound, CLSID_TEXT_SERVICE, guard};

/// The menu: (label, launcher command); `None` is a separator. An
/// item's id is its index + 1.
const MENU: &[Option<(&str, &str)>] = &[
    Some(("Emacs を再起動（設定を読み直す）", pipe::RESTART)),
    Some(("設定ファイルを開く（init.el）", pipe::OPEN_SETTINGS)),
    Some(("設定フォルダを開く", pipe::OPEN_FOLDER)),
    None,
    Some(("個人辞書を取り込む…", pipe::MERGE)),
    None,
    Some(("ログを開く", pipe::OPEN_LOG)),
    Some(("バージョン情報", pipe::VERSION)),
];

/// One right click may reach both `InitMenu` and `OnClick`: show one menu.
const MENU_DEBOUNCE: Duration = Duration::from_millis(1000);

/// How long a menu command waits for the launcher to take it.
const COMMAND_DEADLINE: std::time::Duration = std::time::Duration::from_secs(3);

/// The cookie of our only sink.
const SINK_COOKIE: u32 = 1;

/// What the indicator shows: the user's character for the mode or ours.
/// `None` (no server) is ASCII input.
pub fn label(labels: &ModeLabels, mode: Option<InputMode>) -> &str {
    let (label, default) = match mode {
        Some(InputMode::Hiragana) => (&labels.hiragana, "あ"),
        Some(InputMode::Katakana) => (&labels.katakana, "ア"),
        Some(InputMode::Jisx0208Latin) => (&labels.jisx0208_latin, "Ａ"),
        Some(InputMode::Abbrev) => (&labels.abbrev, "a"),
        Some(InputMode::Latin) | None => (&labels.latin, "A"),
    };
    label.as_deref().unwrap_or(default)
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
    labels: RefCell<ModeLabels>,
    sink: RefCell<Option<ITfLangBarItemSink>>,
    /// When a menu was last shown (see `MENU_DEBOUNCE`).
    menu_shown: Cell<Option<Instant>>,
}

impl ModeButton {
    pub fn new() -> Self {
        ModeButton {
            state: ApartmentBound::new(State {
                mode: Cell::new(None),
                labels: RefCell::new(ModeLabels::default()),
                sink: RefCell::new(None),
                menu_shown: Cell::new(None),
            }),
        }
    }

    /// Show `mode`; tells the taskbar only when it changed.
    pub fn set_mode(&self, mode: Option<InputMode>) {
        if self.state.mode.replace(mode) != mode {
            self.update();
        }
    }

    /// Use the user's characters; tells the taskbar if they changed.
    pub fn set_labels(&self, labels: ModeLabels) {
        let changed = *self.state.labels.borrow() != labels;
        if changed {
            *self.state.labels.borrow_mut() = labels;
            self.update();
        }
    }

    fn update(&self) {
        let sink = self.state.sink.borrow().clone();
        if let Some(sink) = sink {
            // SAFETY: a sink TSF gave us through AdviseSink.
            let _ = unsafe { sink.OnUpdate(TF_LBI_ICON | TF_LBI_TEXT | TF_LBI_TOOLTIP) };
        }
    }

    fn mode(&self) -> Option<InputMode> {
        self.state.mode.get()
    }

    /// Whether to show a menu now (none shown just before).
    fn take_menu_turn(&self) -> bool {
        let recent = self
            .state
            .menu_shown
            .get()
            .is_some_and(|t| t.elapsed() < MENU_DEBOUNCE);
        if !recent {
            self.state.menu_shown.set(Some(Instant::now()));
        }
        !recent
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
    fn OnClick(&self, click: TfLBIClick, pt: &POINT, _area: *const RECT) -> Result<()> {
        // Left click: nothing (mode changes go through C-j / C-l).
        guard(|| {
            if click == TF_LBI_CLK_RIGHT
                && self.take_menu_turn()
                && let Some(id) = popup_menu(pt)
            {
                run_menu_item(id);
            }
            Ok(())
        })
    }

    fn InitMenu(&self, menu: Ref<ITfMenu>) -> Result<()> {
        guard(|| {
            let menu = menu.ok()?;
            if !self.take_menu_turn() {
                return Ok(());
            }
            for (i, item) in MENU.iter().enumerate() {
                let (id, flags, text) = match item {
                    Some((label, _)) => (i as u32 + 1, 0, *label),
                    None => (0, TF_LBMENUF_SEPARATOR, ""),
                };
                let text: Vec<u16> = text.encode_utf16().collect();
                // SAFETY: `text` outlives the call; no submenu is asked for.
                unsafe {
                    menu.AddMenuItem(
                        id,
                        flags,
                        Default::default(),
                        Default::default(),
                        &text,
                        std::ptr::null_mut(),
                    )?;
                }
            }
            Ok(())
        })
    }

    fn OnMenuSelect(&self, id: u32) -> Result<()> {
        guard(|| {
            run_menu_item(id);
            Ok(())
        })
    }

    fn GetIcon(&self) -> Result<HICON> {
        guard(|| super::icon::text_icon(label(&self.state.labels.borrow(), self.mode())))
    }

    fn GetText(&self) -> Result<BSTR> {
        Ok(BSTR::from(label(&self.state.labels.borrow(), self.mode())))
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

/// Show [`MENU`] at `pt` (screen) as a popup menu; the chosen item's id.
fn popup_menu(pt: &POINT) -> Option<u32> {
    // SAFETY: plain Win32 calls on this (UI) thread; the menu and the
    // window are destroyed before returning.
    unsafe {
        let menu = CreatePopupMenu().ok()?;
        for (i, item) in MENU.iter().enumerate() {
            let _ = match item {
                Some((label, _)) => AppendMenuW(menu, MF_STRING, i + 1, &HSTRING::from(*label)),
                None => AppendMenuW(menu, MF_SEPARATOR, 0, None),
            };
        }
        // A popup menu needs a window of this thread in the foreground,
        // or it does not close when clicking elsewhere.
        let owner = CreateWindowExW(
            WINDOW_EX_STYLE(0),
            w!("STATIC"),
            w!(""),
            WS_POPUP,
            0,
            0,
            0,
            0,
            None,
            None,
            None,
            None,
        )
        .ok();
        if let Some(owner) = owner {
            let _ = SetForegroundWindow(owner);
        }
        let id = TrackPopupMenuEx(
            menu,
            (TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON | TPM_BOTTOMALIGN).0,
            pt.x,
            pt.y,
            owner.unwrap_or_default(),
            None,
        );
        if let Some(owner) = owner {
            let _ = PostMessageW(Some(owner), WM_NULL, Default::default(), Default::default());
            let _ = DestroyWindow(owner);
        }
        let _ = DestroyMenu(menu);
        u32::try_from(id.0).ok().filter(|&id| id != 0)
    }
}

/// Have the launcher do menu item `id` (index into [`MENU`] + 1).
fn run_menu_item(id: u32) {
    let Some(Some((_, command))) = (id as usize).checked_sub(1).and_then(|i| MENU.get(i)) else {
        return;
    };
    // The launcher's dialogs and message boxes may come to the front (we
    // have the foreground: the user just clicked).
    // SAFETY: plain call.
    let _ = unsafe { AllowSetForegroundWindow(ASFW_ANY) };
    let sent =
        pipe::default_name().and_then(|name| pipe::command(&name, command, COMMAND_DEADLINE));
    if let Err(e) = sent {
        let text = HSTRING::from(format!(
            "ddskk-bridge-server に頼めませんでした（{e}）。\n\
             サインインし直すか、C:\\Program Files\\ddskk-bridge\\ddskk-bridge-server.exe を起動してください。"
        ));
        // SAFETY: the strings outlive the call.
        unsafe {
            MessageBoxW(
                None,
                &text,
                &HSTRING::from("ddskk-bridge"),
                MB_OK | MB_ICONERROR,
            );
        }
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
    fn menu_items_are_launcher_commands() {
        for (label, command) in MENU.iter().flatten() {
            assert!(!label.is_empty());
            assert!(pipe::COMMANDS.contains(command), "{command}");
        }
    }

    #[test]
    fn labels_follow_the_mode() {
        let labels = ModeLabels {
            katakana: Some("カ".into()),
            ..Default::default()
        };
        assert_eq!(label(&labels, None), "A");
        assert_eq!(label(&labels, Some(InputMode::Latin)), "A");
        assert_eq!(label(&labels, Some(InputMode::Hiragana)), "あ");
        assert_eq!(label(&labels, Some(InputMode::Katakana)), "カ");
    }

    #[test]
    fn mode_icons_can_be_drawn() {
        let labels = ModeLabels::default();
        for mode in [None, Some(InputMode::Hiragana), Some(InputMode::Katakana)] {
            let icon = super::super::icon::text_icon(label(&labels, mode)).unwrap();
            assert!(!icon.is_invalid());
            // SAFETY: we own the icon.
            unsafe { DestroyIcon(icon).unwrap() };
        }
    }
}
