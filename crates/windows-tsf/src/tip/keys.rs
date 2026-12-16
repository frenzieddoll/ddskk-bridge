//! Windows key events to protocol [`KeyEvent`]s.

use ddskk_bridge_protocol::{KeyEvent, KeyKind, Modifier, NamedKey};
use ddskk_bridge_routing::{HENKAN_SYMBOL, MODIFIER_SYMBOL, MUHENKAN_SYMBOL};
use windows::Win32::Foundation::{LPARAM, WPARAM};
use windows::Win32::UI::Input::KeyboardAndMouse::{
    GetKeyboardLayout, GetKeyboardState, ToUnicodeEx, VIRTUAL_KEY, VK_BACK, VK_CAPITAL, VK_CONTROL,
    VK_CONVERT, VK_DELETE, VK_DOWN, VK_END, VK_ESCAPE, VK_F1, VK_F24, VK_HOME, VK_INSERT,
    VK_LCONTROL, VK_LEFT, VK_LMENU, VK_LSHIFT, VK_LWIN, VK_MENU, VK_NEXT, VK_NONCONVERT,
    VK_NUMLOCK, VK_PRIOR, VK_RCONTROL, VK_RETURN, VK_RIGHT, VK_RMENU, VK_RSHIFT, VK_RWIN,
    VK_SCROLL, VK_SHIFT, VK_SPACE, VK_TAB, VK_UP,
};

/// ToUnicodeEx flag: do not change the keyboard state (dead keys).
/// Windows 10 1607 and later.
const TOUNICODE_NO_STATE_CHANGE: u32 = 0x4;

fn down(state: &[u8; 256], vk: u16) -> bool {
    state[usize::from(vk)] & 0x80 != 0
}

/// Translate a key event from `ITfKeyEventSink`.
pub fn key_event(wparam: WPARAM, lparam: LPARAM, kind: KeyKind) -> KeyEvent {
    let vk = (wparam.0 & 0xFF) as u16;
    let scan = ((lparam.0 >> 16) & 0xFF) as u32;
    let mut state = [0u8; 256];
    // SAFETY: plain query of the calling thread's keyboard state.
    if unsafe { GetKeyboardState(&mut state) }.is_err() {
        state = [0; 256];
    }
    let ctrl = down(&state, VK_CONTROL.0);
    let alt = down(&state, VK_MENU.0);
    let shift = down(&state, VK_SHIFT.0);
    let mut modifiers = Vec::new();
    if ctrl {
        modifiers.push(Modifier::Ctrl);
    }
    if alt {
        modifiers.push(Modifier::Alt);
    }

    let mut key = translate(vk, scan, &mut state, ctrl, alt, shift, modifiers);
    key.kind = kind;
    key
}

fn translate(
    vk: u16,
    scan: u32,
    state: &mut [u8; 256],
    ctrl: bool,
    alt: bool,
    shift: bool,
    modifiers: Vec<Modifier>,
) -> KeyEvent {
    if is_modifier(vk) {
        return KeyEvent::symbol(MODIFIER_SYMBOL, modifiers);
    }
    let mut with_shift = modifiers.clone();
    if shift {
        with_shift.push(Modifier::Shift);
    }
    if let Some(name) = name_of(vk) {
        return KeyEvent::symbol(&name, with_shift);
    }
    if !alt {
        let letter = (u16::from(b'A')..=u16::from(b'Z')).contains(&vk);
        if ctrl && letter {
            let c = char::from(vk as u8).to_ascii_lowercase();
            return KeyEvent::symbol(&c.to_string(), with_shift);
        }
        if let Some(c) = printable(vk, scan, state) {
            // With Ctrl, named as in Emacs: the character the key types,
            // Shift included (C-+ rather than C-S-;).
            return if ctrl {
                KeyEvent::symbol(&c.to_string(), modifiers)
            } else {
                KeyEvent::text(c)
            };
        }
    }
    // Alt combinations, keys without a name: the routing passes these to
    // the application.
    KeyEvent::symbol(&format!("vk{vk:02x}"), with_shift)
}

/// The protocol's name of a key without a character of its own.
fn name_of(vk: u16) -> Option<String> {
    let name = match VIRTUAL_KEY(vk) {
        VK_RETURN => NamedKey::Return.symbol(),
        VK_BACK => NamedKey::Backspace.symbol(),
        VK_SPACE => NamedKey::Space.symbol(),
        VK_TAB => NamedKey::Tab.symbol(),
        VK_ESCAPE => NamedKey::Escape.symbol(),
        VK_LEFT => NamedKey::Left.symbol(),
        VK_RIGHT => NamedKey::Right.symbol(),
        VK_HOME => NamedKey::Home.symbol(),
        VK_END => NamedKey::End.symbol(),
        VK_DELETE => NamedKey::Delete.symbol(),
        VK_UP => "up",
        VK_DOWN => "down",
        VK_PRIOR => "pageup",
        VK_NEXT => "pagedown",
        VK_INSERT => "insert",
        VK_CONVERT => HENKAN_SYMBOL,
        VK_NONCONVERT => MUHENKAN_SYMBOL,
        VIRTUAL_KEY(v) if (VK_F1.0..=VK_F24.0).contains(&v) => {
            return Some(format!("f{}", v - VK_F1.0 + 1));
        }
        _ => return None,
    };
    Some(name.to_owned())
}

/// Keys that only modify others or switch input methods: Shift, Ctrl,
/// Alt, Windows, the lock keys and the Japanese keyboard's IME keys
/// other than henkan and muhenkan, which have names.
fn is_modifier(vk: u16) -> bool {
    [
        VK_SHIFT, VK_CONTROL, VK_MENU, VK_LSHIFT, VK_RSHIFT, VK_LCONTROL, VK_RCONTROL, VK_LMENU,
        VK_RMENU, VK_LWIN, VK_RWIN, VK_CAPITAL, VK_NUMLOCK, VK_SCROLL,
    ]
    .iter()
    .any(|k| k.0 == vk)
        // VK_KANA..VK_KANJI, VK_ACCEPT..VK_MODECHANGE, VK_OEM_ATTN..VK_OEM_BACKTAB
        || (0x15..=0x19).contains(&vk)
        || (0x1E..=0x1F).contains(&vk)
        || (0xF0..=0xF6).contains(&vk)
}

/// The character the key types with the current layout, Shift applied.
fn printable(vk: u16, scan: u32, state: &mut [u8; 256]) -> Option<char> {
    // Ctrl/Alt are not held here, but clear them anyway so that AltGr-less
    // layouts give the plain character.
    for k in [
        VK_CONTROL,
        VK_LCONTROL,
        VK_RCONTROL,
        VK_MENU,
        VK_LMENU,
        VK_RMENU,
    ] {
        state[usize::from(k.0)] = 0;
    }
    let mut buf = [0u16; 4];
    // SAFETY: valid buffers; the flag keeps the dead-key state unchanged.
    let n = unsafe {
        ToUnicodeEx(
            u32::from(vk),
            scan,
            state,
            &mut buf,
            TOUNICODE_NO_STATE_CHANGE,
            Some(GetKeyboardLayout(0)),
        )
    };
    if n != 1 {
        return None; // dead key, nothing, or several characters
    }
    char::from_u32(u32::from(buf[0])).filter(|c| !c.is_control())
}
