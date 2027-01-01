//! X keysyms, as fcitx5 gives them, to protocol [`KeyEvent`]s. The rules
//! are those of `crates/windows-tsf/src/tip/keys.rs`.

use ddskk_bridge_protocol::{KeyEvent, KeyKind, Modifier, NamedKey};
use ddskk_bridge_routing::{HENKAN_SYMBOL, MODIFIER_SYMBOL, MUHENKAN_SYMBOL};

// Bits of fcitx::KeyState.
const SHIFT: u32 = 1 << 0;
const CTRL: u32 = 1 << 2;
const ALT: u32 = 1 << 3;
/// Hyper, Super, their virtual ones of GTK, and Meta.
const DESKTOP: u32 = 1 << 5 | 1 << 6 | 1 << 26 | 1 << 27 | 1 << 28;

/// Translate a key. `sym` has Shift and Caps Lock applied (fcitx5's
/// `rawKey`), `unicode` is the character it types, or 0.
pub fn key_event(sym: u32, unicode: u32, states: u32, release: bool) -> KeyEvent {
    let mut key = translate(sym, unicode, states);
    if release {
        key.kind = KeyKind::Up;
    }
    key
}

fn translate(sym: u32, unicode: u32, states: u32) -> KeyEvent {
    let ctrl = states & CTRL != 0;
    let alt = states & ALT != 0;
    let mut modifiers = Vec::new();
    if ctrl {
        modifiers.push(Modifier::Ctrl);
    }
    if alt {
        modifiers.push(Modifier::Alt);
    }
    if is_modifier(sym) {
        return KeyEvent::symbol(MODIFIER_SYMBOL, modifiers);
    }
    let mut with_shift = modifiers.clone();
    if states & SHIFT != 0 {
        with_shift.push(Modifier::Shift);
    }
    if states & DESKTOP == 0 {
        if let Some(name) = name_of(sym) {
            return KeyEvent::symbol(&name, with_shift);
        }
        if !alt && let Some(c) = char::from_u32(unicode).filter(|c| !c.is_control()) {
            return match (ctrl, c.is_ascii_alphabetic()) {
                (false, _) => KeyEvent::text(c),
                (true, true) => KeyEvent::symbol(&c.to_ascii_lowercase().to_string(), with_shift),
                // Named as in Emacs: C-+ rather than C-S-;.
                (true, false) => KeyEvent::symbol(&c.to_string(), modifiers),
            };
        }
    }
    // Alt and Super combinations, keys without a name: the application's.
    KeyEvent::symbol(&format!("sym{sym:04x}"), with_shift)
}

/// The protocol's name of a key without a character of its own.
fn name_of(sym: u32) -> Option<String> {
    // The second of two is the key pad's.
    let name = match sym {
        0xff0d | 0xff8d => NamedKey::Return.symbol(),
        0xff08 => NamedKey::Backspace.symbol(),
        0x0020 | 0xff80 => NamedKey::Space.symbol(),
        // ISO_Left_Tab is Shift+Tab.
        0xff09 | 0xff89 | 0xfe20 => NamedKey::Tab.symbol(),
        0xff1b => NamedKey::Escape.symbol(),
        0xff51 | 0xff96 => NamedKey::Left.symbol(),
        0xff53 | 0xff98 => NamedKey::Right.symbol(),
        0xff50 | 0xff95 => NamedKey::Home.symbol(),
        0xff57 | 0xff9c => NamedKey::End.symbol(),
        0xffff | 0xff9f => NamedKey::Delete.symbol(),
        0xff52 | 0xff97 => "up",
        0xff54 | 0xff99 => "down",
        0xff55 | 0xff9a => "pageup",
        0xff56 | 0xff9b => "pagedown",
        0xff63 | 0xff9e => "insert",
        0xff23 => HENKAN_SYMBOL,
        0xff22 => MUHENKAN_SYMBOL,
        // F1..F24
        0xffbe..=0xffd5 => return Some(format!("f{}", sym - 0xffbe + 1)),
        _ => return None,
    };
    Some(name.to_owned())
}

/// Keys that only modify others or switch input methods: Shift, Ctrl, Alt,
/// Super, the locks, the ISO level and group keys, and the Japanese
/// keyboard's IME keys other than henkan and muhenkan, which have names.
fn is_modifier(sym: u32) -> bool {
    matches!(sym,
        0xffe1..=0xffee // Shift_L..Hyper_R
        | 0xff14 | 0xff7f // Scroll_Lock, Num_Lock
        | 0xff7e // Mode_switch
        | 0xfe01..=0xfe13 // ISO_Lock..ISO_Level5_Lock
        | 0xff20..=0xff21 | 0xff24..=0xff3f // Multi_key, Kanji, Romaji...
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn down(sym: u32, unicode: char, states: u32) -> KeyEvent {
        key_event(sym, unicode as u32, states, false)
    }

    #[test]
    fn characters() {
        assert_eq!(down(0x61, 'a', 0), KeyEvent::text('a'));
        // Shift is applied already.
        assert_eq!(down(0x4b, 'K', SHIFT), KeyEvent::text('K'));
        assert_eq!(down(0xffb1, '1', 1 << 4), KeyEvent::text('1'));
        assert_eq!(down(0x6a, 'j', CTRL), KeyEvent::ctrl('j'));
        // Caps Lock does not change a control key.
        assert_eq!(down(0x4a, 'J', CTRL | 1 << 1), KeyEvent::ctrl('j'));
        assert_eq!(
            down(0x4a, 'J', CTRL | SHIFT),
            KeyEvent::symbol("j", vec![Modifier::Ctrl, Modifier::Shift])
        );
        assert_eq!(
            down(0x2b, '+', CTRL | SHIFT),
            KeyEvent::symbol("+", vec![Modifier::Ctrl])
        );
    }

    #[test]
    fn named_keys() {
        // Return and the like have a control character.
        assert_eq!(down(0xff0d, '\r', 0), KeyEvent::named(NamedKey::Return));
        assert_eq!(down(0x20, ' ', 0), KeyEvent::named(NamedKey::Space));
        assert_eq!(
            down(0xfe20, '\0', SHIFT),
            KeyEvent::symbol("tab", vec![Modifier::Shift])
        );
        assert_eq!(down(0xffca, '\0', 0), KeyEvent::symbol("f13", vec![]));
        assert_eq!(down(0xff23, '\0', 0), KeyEvent::symbol("henkan", vec![]));
    }

    #[test]
    fn modifiers_and_desktop_keys() {
        assert_eq!(
            down(0xffe3, '\0', 0),
            KeyEvent::symbol(MODIFIER_SYMBOL, vec![])
        );
        assert_eq!(
            down(0xff21, '\0', 0),
            KeyEvent::symbol(MODIFIER_SYMBOL, vec![])
        );
        // Super+a is not the character a.
        assert_eq!(down(0x61, 'a', 1 << 6).text, None);
        assert_eq!(down(0x61, 'a', ALT).text, None);
        assert_eq!(key_event(0x61, 0x61, 0, true).kind, KeyKind::Up);
    }
}
