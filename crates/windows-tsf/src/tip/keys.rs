//! Windows key events to protocol [`KeyEvent`]s.

use ddskk_bridge_protocol::{KeyEvent, KeyKind, Modifier, NamedKey};
use ddskk_bridge_routing::MODIFIER_SYMBOL;
use windows::Win32::Foundation::{LPARAM, WPARAM};
use windows::Win32::UI::Input::KeyboardAndMouse::{
    GetKeyboardLayout, GetKeyboardState, ToUnicodeEx, VK_BACK, VK_CAPITAL, VK_CONTROL, VK_DELETE,
    VK_END, VK_ESCAPE, VK_HOME, VK_LCONTROL, VK_LEFT, VK_LMENU, VK_LSHIFT, VK_LWIN, VK_MENU,
    VK_NUMLOCK, VK_RCONTROL, VK_RETURN, VK_RIGHT, VK_RMENU, VK_RSHIFT, VK_RWIN, VK_SCROLL,
    VK_SHIFT, VK_SPACE, VK_TAB,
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
    let named = match vk {
        v if v == VK_RETURN.0 => Some(NamedKey::Return),
        v if v == VK_BACK.0 => Some(NamedKey::Backspace),
        v if v == VK_SPACE.0 => Some(NamedKey::Space),
        v if v == VK_TAB.0 => Some(NamedKey::Tab),
        v if v == VK_ESCAPE.0 => Some(NamedKey::Escape),
        v if v == VK_LEFT.0 => Some(NamedKey::Left),
        v if v == VK_RIGHT.0 => Some(NamedKey::Right),
        v if v == VK_HOME.0 => Some(NamedKey::Home),
        v if v == VK_END.0 => Some(NamedKey::End),
        v if v == VK_DELETE.0 => Some(NamedKey::Delete),
        _ => None,
    };
    if is_modifier(vk) {
        let mut key = KeyEvent::named(NamedKey::Escape);
        key.symbol = Some(MODIFIER_SYMBOL.into());
        key.modifiers = modifiers;
        return key;
    }
    // Shift with a named key or a Ctrl letter is not something DDSKK is
    // asked to handle (the routing does not tell them apart): leave those
    // to the application as "other" keys.
    if let Some(named) = named
        && !shift
    {
        let mut key = KeyEvent::named(named);
        key.modifiers = modifiers;
        return key;
    }
    let letter = (u16::from(b'A')..=u16::from(b'Z')).contains(&vk);
    if ctrl && !alt && !shift && letter {
        return KeyEvent::ctrl(char::from(vk as u8));
    }
    if named.is_none()
        && !ctrl
        && !alt
        && let Some(c) = printable(vk, scan, state)
    {
        return KeyEvent::text(c);
    }
    // Function keys, arrows, Alt combinations, modifier keys themselves:
    // the routing passes these to the application.
    other(vk, modifiers, shift)
}

/// Keys that only modify others or switch input methods: Shift, Ctrl,
/// Alt, Windows, the lock keys and the Japanese keyboard's IME keys.
fn is_modifier(vk: u16) -> bool {
    [
        VK_SHIFT, VK_CONTROL, VK_MENU, VK_LSHIFT, VK_RSHIFT, VK_LCONTROL, VK_RCONTROL, VK_LMENU,
        VK_RMENU, VK_LWIN, VK_RWIN, VK_CAPITAL, VK_NUMLOCK, VK_SCROLL,
    ]
    .iter()
    .any(|k| k.0 == vk)
        // VK_KANA..VK_KANJI, VK_CONVERT..VK_MODECHANGE, VK_OEM_ATTN..VK_OEM_BACKTAB
        || (0x15..=0x19).contains(&vk)
        || (0x1C..=0x1F).contains(&vk)
        || (0xF0..=0xF6).contains(&vk)
}

fn other(vk: u16, mut modifiers: Vec<Modifier>, shift: bool) -> KeyEvent {
    if shift {
        modifiers.push(Modifier::Shift);
    }
    let mut key = KeyEvent::named(NamedKey::Escape);
    key.symbol = Some(format!("vk{vk:02x}"));
    key.modifiers = modifiers;
    key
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
