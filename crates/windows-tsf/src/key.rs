//! OS-independent key decisions of the Phase 4 TIP.
//!
//! The real routing (crates/routing) is wired in Phase 5. Until then the
//! TIP takes exactly one key, so that installing it cannot get in the way
//! of normal typing.

/// Virtual-key code of the J key (`'J'` in Win32).
pub const VK_J: u16 = 0x4A;

/// The string inserted by the test key.
pub const TEST_TEXT: &str = "DDSKK 漢字テスト";

/// Modifier keys held down when a key event arrives.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Modifiers {
    pub ctrl: bool,
    pub shift: bool,
    pub alt: bool,
}

/// Whether a key-down of `vk` with `modifiers` is the test key (Ctrl+J
/// alone). Everything else goes to the application.
pub fn is_test_key(vk: u16, modifiers: Modifiers) -> bool {
    vk == VK_J
        && modifiers
            == Modifiers {
                ctrl: true,
                ..Modifiers::default()
            }
}

/// Tracks the key-up that belongs to a key-down the TIP took.
///
/// The application must see either both halves of a key press or neither,
/// so the TIP takes a key-up only when it took the matching key-down.
#[derive(Debug, Default)]
pub struct KeyUpTracker {
    pending: Option<u16>,
}

impl KeyUpTracker {
    /// Record that the key-down of `vk` was taken.
    pub fn took_down(&mut self, vk: u16) {
        self.pending = Some(vk);
    }

    /// Whether the key-up of `vk` should be taken (OnTestKeyUp); no change.
    pub fn wants_up(&self, vk: u16) -> bool {
        self.pending == Some(vk)
    }

    /// Whether to take the key-up of `vk` (OnKeyUp); forgets it if so.
    pub fn take_up(&mut self, vk: u16) -> bool {
        let wanted = self.wants_up(vk);
        if wanted {
            self.pending = None;
        }
        wanted
    }

    /// Forget any pending key-up (focus lost, deactivated).
    pub fn reset(&mut self) {
        self.pending = None;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const CTRL: Modifiers = Modifiers {
        ctrl: true,
        shift: false,
        alt: false,
    };

    #[test]
    fn only_ctrl_j_is_the_test_key() {
        assert!(is_test_key(VK_J, CTRL));
        assert!(!is_test_key(VK_J, Modifiers::default()));
        assert!(!is_test_key(0x4B, CTRL)); // K
        assert!(!is_test_key(
            VK_J,
            Modifiers {
                shift: true,
                ..CTRL
            }
        ));
        assert!(!is_test_key(VK_J, Modifiers { alt: true, ..CTRL }));
    }

    #[test]
    fn key_up_is_taken_once_after_its_key_down() {
        let mut t = KeyUpTracker::default();
        assert!(!t.wants_up(VK_J));
        t.took_down(VK_J);
        assert!(t.wants_up(VK_J));
        assert!(!t.take_up(0x11)); // Ctrl released first: not ours
        assert!(t.take_up(VK_J));
        assert!(!t.take_up(VK_J));
    }

    #[test]
    fn reset_forgets_the_pending_key_up() {
        let mut t = KeyUpTracker::default();
        t.took_down(VK_J);
        t.reset();
        assert!(!t.take_up(VK_J));
    }
}
