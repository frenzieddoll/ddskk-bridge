//! OS-independent key routing and frontend state for ddskk-bridge.
//!
//! The TSF layer must decide whether to take a key (`OnTestKeyDown`)
//! before asking Emacs, and must never take a key it cannot give back.
//! This crate holds that decision and the state it depends on, as a pure
//! state machine in the style of `update(state, event) -> (state, actions)`:
//! it performs no I/O, it only says what to do.
//!
//! The rules mirror `ddskk-engine--wants-key-p` in lisp/ddskk-engine.el
//! (while composing, every key is taken and the engine gives back what
//! DDSKK does not use);
//! `tests/run-cli-test.sh` checks the two against each other with the
//! real engine.

use ddskk_bridge_protocol::{
    Effect, InputMode, KeyEvent, KeyKind, KeySpec, Modifier, Response, TakenKeys,
};

/// Identifies one input context (one TSF document context).
pub type ContextId = String;

/// What a key is, as far as routing is concerned.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum KeyClass {
    /// A printable character typed without Ctrl/Alt (Shift applied).
    Text(char),
    Space,
    Return,
    Backspace,
    Tab,
    Escape,
    /// The cursor keys DDSKK uses (as Windows or AutoHotkey send them).
    Left,
    Right,
    Home,
    End,
    Delete,
    /// Ctrl + a letter (lowercase).
    Ctrl(char),
    /// Shift, Ctrl, Alt, Windows, Caps Lock and IME keys pressed alone:
    /// never taken, so that holding Ctrl to type Ctrl+V changes nothing.
    Modifier,
    /// The Japanese keyboard's henkan and muhenkan: like a modifier,
    /// unless the user gave them a command.
    ImeKey,
    /// Anything else: Alt combinations, function keys, up/down arrows,
    /// Shift with a key that has no text...
    Other,
}

/// The symbol of a key pressed alone that only modifies other keys.
pub const MODIFIER_SYMBOL: &str = "modifier";
/// The symbols of [`KeyClass::ImeKey`].
pub const HENKAN_SYMBOL: &str = "henkan";
pub const MUHENKAN_SYMBOL: &str = "muhenkan";

impl KeyClass {
    pub fn of(key: &KeyEvent) -> KeyClass {
        let ctrl = key.modifiers.contains(&Modifier::Ctrl);
        let alt = key.modifiers.contains(&Modifier::Alt);
        if alt {
            return KeyClass::Other;
        }
        if let Some(text) = &key.text {
            let mut chars = text.chars();
            return match (chars.next(), chars.next(), ctrl) {
                (Some(c), None, false) if !c.is_control() => KeyClass::Text(c),
                _ => KeyClass::Other,
            };
        }
        match key.symbol.as_deref() {
            Some(MODIFIER_SYMBOL) => return KeyClass::Modifier,
            Some(HENKAN_SYMBOL | MUHENKAN_SYMBOL) => return KeyClass::ImeKey,
            _ if key.modifiers.contains(&Modifier::Shift) => return KeyClass::Other,
            _ => {}
        }
        match (key.symbol.as_deref(), ctrl) {
            (Some("space"), false) => KeyClass::Space,
            (Some("return"), false) => KeyClass::Return,
            (Some("backspace"), false) => KeyClass::Backspace,
            (Some("tab"), false) => KeyClass::Tab,
            (Some("escape"), false) => KeyClass::Escape,
            (Some("left"), false) => KeyClass::Left,
            (Some("right"), false) => KeyClass::Right,
            (Some("home"), false) => KeyClass::Home,
            (Some("end"), false) => KeyClass::End,
            (Some("delete"), false) => KeyClass::Delete,
            (Some(s), true) => {
                let mut chars = s.chars();
                match (chars.next(), chars.next()) {
                    (Some(c), None) if c.is_ascii_alphabetic() => {
                        KeyClass::Ctrl(c.to_ascii_lowercase())
                    }
                    _ => KeyClass::Other,
                }
            }
            _ => KeyClass::Other,
        }
    }
}

fn listed(keys: &[KeySpec], key: &KeyEvent) -> bool {
    keys.iter().any(|k| k.matches(key))
}

/// Whether DDSKK should receive a key-down, given the cached engine state
/// and the user's `keys` (by default C-j and C-l; see `TakenKeys`).
///
/// * Nothing composed, latin mode: only `keys.latin`. (C-l does nothing
///   there, but the IME's keys never reach the application.)
/// * Nothing composed, Japanese modes: printable keys, SPC and
///   `keys.japanese`. By default RET, BS, TAB, C-g and every other key go
///   to the application.
/// * Composing (or a candidate list or registration is shown): every
///   key but modifiers, and henkan and muhenkan only if in `keys.henkan`.
///   The engine gives back the keys DDSKK does not use
///   (see [`Action::GiveBack`]), after committing.
pub fn wants_key(keys: &TakenKeys, mode: InputMode, composing: bool, key: &KeyEvent) -> bool {
    use KeyClass::*;
    match (composing, mode, KeyClass::of(key)) {
        (_, _, Modifier) => false,
        (true, _, ImeKey) => listed(&keys.henkan, key),
        (true, _, _) => true,
        (false, InputMode::Latin, _) => listed(&keys.latin, key),
        (false, _, Text(_) | Space) => true,
        (false, _, _) => listed(&keys.japanese, key),
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Connection {
    /// No server; keys go to the application.
    Down,
    /// The server is being started or connected.
    Starting,
    Ready,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Focus {
    pub context: ContextId,
    /// Generation the server last reported for this context.
    pub generation: u64,
    pub composing: bool,
    /// Keys whose key-down we took; their key-up is taken too.
    pub taken_downs: Vec<KeyClass>,
    /// The application got a key since the last one sent to the server.
    pub app_key: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct State {
    /// The IME is selected, the application is not excluded and the field
    /// is not protected.
    pub enabled: bool,
    pub connection: Connection,
    /// The global input mode, as last reported by the server.
    pub mode: InputMode,
    pub focus: Option<Focus>,
    /// The keys the user wants taken, from the server (or what the
    /// launcher remembers of it).
    pub keys: TakenKeys,
}

impl Default for State {
    fn default() -> Self {
        State {
            enabled: false,
            connection: Connection::Down,
            mode: InputMode::Latin,
            focus: None,
            keys: TakenKeys::default(),
        }
    }
}

impl State {
    /// Answer `OnTestKeyDown` / `OnTestKeyUp` without changing anything.
    pub fn takes_key(&self, key: &KeyEvent) -> bool {
        let Some(focus) = self.active_focus() else {
            return false;
        };
        let class = KeyClass::of(key);
        match key.kind {
            KeyKind::Down => wants_key(&self.keys, self.mode, focus.composing, key),
            KeyKind::Up => focus.taken_downs.contains(&class),
        }
    }

    /// Note that the application gets `key`, which `takes_key` declined.
    /// TSF only tests such a key; [`Event::Key`] does this by itself.
    pub fn note_app_key(&mut self, key: &KeyEvent) {
        if key.kind == KeyKind::Down
            && KeyClass::of(key) != KeyClass::Modifier
            && let Some(focus) = self.focus.as_mut()
        {
            focus.app_key = true;
        }
    }

    fn active_focus(&self) -> Option<&Focus> {
        if self.enabled && self.connection == Connection::Ready {
            self.focus.as_ref()
        } else {
            None
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Event {
    /// The IME was selected/deselected, or the focused field became
    /// allowed/excluded/protected.
    SetEnabled(bool),
    ConnectionStarting,
    /// Connected and authenticated.
    ConnectionUp,
    /// The connection failed or was closed.
    ConnectionDown,
    /// The focused context changed. The frontend has already sent `open`
    /// for a new context if needed.
    FocusChanged(Option<ContextId>),
    Key(KeyEvent),
    /// The server's reply to a `key` request sent by [`Action::SendKey`].
    KeyReply {
        context: ContextId,
        key: KeyEvent,
        response: Response,
    },
    /// A `key` request failed (timeout or I/O). Whether the server
    /// processed it is unknown.
    KeyFailed {
        context: ContextId,
    },
    /// The server's reply to `open`, `focus` or `reset`.
    ControlReply {
        context: ContextId,
        response: Response,
    },
    /// The application ended the composition by itself.
    CompositionTerminated {
        context: ContextId,
    },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Action {
    /// Let the application have the key.
    PassThrough,
    /// Take the key; nothing else to do (e.g. the key-up of a taken key).
    Swallow,
    /// The key was taken to ask the server, which did not want it: let
    /// the application have it after all, after the effects (a commit).
    /// The key-down is still being handled, so this is possible.
    GiveBack,
    /// Take the key and send it to the server.
    SendKey {
        context: ContextId,
        generation: u64,
        after_app_key: bool,
        key: KeyEvent,
    },
    SendFocus {
        context: ContextId,
        focused: bool,
    },
    SendReset {
        context: ContextId,
    },
    /// Apply these effects to the document in an edit session.
    ApplyEffects {
        context: ContextId,
        effects: Vec<Effect>,
    },
    /// Remove the composition without committing it.
    CancelComposition {
        context: ContextId,
    },
    /// Show the mode in the taskbar indicator.
    ShowMode(InputMode),
    /// Drop the connection and start a new one.
    Reconnect,
    /// Something unexpected that should be logged (no user text).
    Log(&'static str),
}

/// Compute the next state and the actions to perform for `event`.
pub fn update(mut state: State, event: Event) -> (State, Vec<Action>) {
    let mut actions = Vec::new();
    match event {
        Event::SetEnabled(enabled) => {
            if !enabled {
                cancel_focused(&mut state, &mut actions);
            }
            state.enabled = enabled;
        }
        Event::ConnectionStarting => state.connection = Connection::Starting,
        Event::ConnectionUp => state.connection = Connection::Ready,
        Event::ConnectionDown => {
            // The server state is gone; drop the composition locally.
            if let Some(focus) = state.focus.as_mut() {
                if focus.composing {
                    actions.push(Action::CancelComposition {
                        context: focus.context.clone(),
                    });
                }
                focus.composing = false;
                focus.taken_downs.clear();
            }
            state.connection = Connection::Down;
        }
        Event::FocusChanged(context) => {
            if state.focus.as_ref().map(|f| &f.context) != context.as_ref() {
                if let Some(old) = state.focus.take()
                    && state.connection == Connection::Ready
                {
                    if old.composing {
                        actions.push(Action::CancelComposition {
                            context: old.context.clone(),
                        });
                    }
                    actions.push(Action::SendFocus {
                        context: old.context,
                        focused: false,
                    });
                }
                if let Some(context) = context {
                    if state.connection == Connection::Ready {
                        actions.push(Action::SendFocus {
                            context: context.clone(),
                            focused: true,
                        });
                    }
                    state.focus = Some(Focus {
                        context,
                        generation: 1,
                        composing: false,
                        taken_downs: Vec::new(),
                        app_key: false,
                    });
                }
            }
        }
        Event::Key(key) => {
            let takes = state.takes_key(&key);
            match (key.kind, state.focus.as_mut()) {
                (KeyKind::Down, Some(focus)) if takes => {
                    let class = KeyClass::of(&key);
                    if !focus.taken_downs.contains(&class) {
                        focus.taken_downs.push(class);
                    }
                    actions.push(Action::SendKey {
                        context: focus.context.clone(),
                        generation: focus.generation,
                        after_app_key: std::mem::take(&mut focus.app_key),
                        key,
                    });
                }
                (KeyKind::Up, Some(focus)) if takes => {
                    let class = KeyClass::of(&key);
                    focus.taken_downs.retain(|c| *c != class);
                    actions.push(Action::Swallow);
                }
                (KeyKind::Down, Some(focus)) => {
                    // Several keys share a class such as `Other`: forget one
                    // taken before whose key-up never came as that class
                    // (Shift+Space released Shift first).
                    let class = KeyClass::of(&key);
                    focus.taken_downs.retain(|c| *c != class);
                    focus.app_key |= class != KeyClass::Modifier;
                    actions.push(Action::PassThrough);
                }
                _ => actions.push(Action::PassThrough),
            }
        }
        Event::KeyReply {
            context,
            key,
            response,
        } => {
            let Some(focus) = state.focus.as_mut().filter(|f| f.context == context) else {
                actions.push(Action::Log("reply for an unfocused context"));
                return (state, actions);
            };
            if response.generation != Some(focus.generation) {
                actions.push(Action::Log("stale reply"));
                return (state, actions);
            }
            let given_back = response.handled != Some(true);
            if given_back {
                // The engine did not want the key (e.g. an arrow that leaves
                // the composition): the application gets it.
                let class = KeyClass::of(&key);
                focus.taken_downs.retain(|c| *c != class);
                focus.app_key = true;
            }
            let mut effects = response.effects.clone();
            if let Some(text) = &response.message {
                // Last: the window goes next to the new composition.
                effects.push(Effect::ShowMessage { text: text.clone() });
            } else if let Some(annotation) = &response.annotation {
                effects.push(Effect::ShowAnnotation(annotation.clone()));
            }
            if !effects.is_empty() {
                actions.push(Action::ApplyEffects {
                    context: context.clone(),
                    effects,
                });
            }
            apply_reply_state(&mut state, &response, &mut actions);
            if given_back {
                actions.push(Action::GiveBack);
            }
        }
        Event::KeyFailed { context } => {
            if let Some(focus) = state.focus.as_mut().filter(|f| f.context == context) {
                if focus.composing {
                    actions.push(Action::CancelComposition {
                        context: context.clone(),
                    });
                }
                focus.composing = false;
                focus.taken_downs.clear();
            }
            state.connection = Connection::Down;
            actions.push(Action::Reconnect);
        }
        Event::ControlReply { context, response } => {
            if state.focus.as_ref().is_some_and(|f| f.context == context) {
                if let Some(generation) = response.generation
                    && let Some(focus) = state.focus.as_mut()
                {
                    focus.generation = generation;
                }
                apply_reply_state(&mut state, &response, &mut actions);
            }
        }
        Event::CompositionTerminated { context } => {
            if let Some(focus) = state.focus.as_mut().filter(|f| f.context == context)
                && focus.composing
            {
                focus.composing = false;
                if state.connection == Connection::Ready {
                    actions.push(Action::SendReset { context });
                }
            }
        }
    }
    (state, actions)
}

fn cancel_focused(state: &mut State, actions: &mut Vec<Action>) {
    if let Some(focus) = state.focus.as_mut()
        && focus.composing
    {
        focus.composing = false;
        actions.push(Action::CancelComposition {
            context: focus.context.clone(),
        });
        if state.connection == Connection::Ready {
            actions.push(Action::SendReset {
                context: focus.context.clone(),
            });
        }
    }
}

fn apply_reply_state(state: &mut State, response: &Response, actions: &mut Vec<Action>) {
    if let Some(mode) = response.mode
        && mode != state.mode
    {
        state.mode = mode;
        actions.push(Action::ShowMode(mode));
    }
    if let (Some(composing), Some(focus)) = (response.composing, state.focus.as_mut()) {
        focus.composing = composing;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ddskk_bridge_protocol::Annotation;
    use ddskk_bridge_protocol::NamedKey;

    fn ready(mode: InputMode, composing: bool) -> State {
        State {
            enabled: true,
            connection: Connection::Ready,
            mode,
            focus: Some(Focus {
                context: "c".into(),
                generation: 1,
                composing,
                taken_downs: Vec::new(),
                app_key: false,
            }),
            keys: TakenKeys::default(),
        }
    }

    fn reply(generation: u64, handled: bool, mode: InputMode, composing: bool) -> Response {
        Response {
            v: 1,
            id: Some(1),
            ok: true,
            error: None,
            server: None,
            context: Some("c".into()),
            generation: Some(generation),
            seq: Some(1),
            handled: Some(handled),
            mode: Some(mode),
            composing: Some(composing),
            effects: Vec::new(),
            message: None,
            annotation: None,
            warning: None,
            frontend: None,
            merge: None,
            stats: None,
            config: None,
        }
    }

    fn up(mut key: KeyEvent) -> KeyEvent {
        key.kind = KeyKind::Up;
        key
    }

    #[test]
    fn classifies_keys() {
        assert_eq!(KeyClass::of(&KeyEvent::text('A')), KeyClass::Text('A'));
        assert_eq!(KeyClass::of(&KeyEvent::ctrl('J')), KeyClass::Ctrl('j'));
        assert_eq!(
            KeyClass::of(&KeyEvent::named(NamedKey::Space)),
            KeyClass::Space
        );
        let mut alt_a = KeyEvent::text('a');
        alt_a.modifiers.push(Modifier::Alt);
        assert_eq!(KeyClass::of(&alt_a), KeyClass::Other);
        assert_eq!(
            KeyClass::of(&KeyEvent::named(NamedKey::Left)),
            KeyClass::Left
        );
        let mut ctrl_left = KeyEvent::named(NamedKey::Left);
        ctrl_left.modifiers.push(Modifier::Ctrl);
        assert_eq!(KeyClass::of(&ctrl_left), KeyClass::Other);
    }

    #[test]
    fn latin_takes_only_cj_and_cl() {
        let s = ready(InputMode::Latin, false);
        assert!(s.takes_key(&KeyEvent::ctrl('j')));
        // C-l is the IME's key even when it changes nothing.
        assert!(s.takes_key(&KeyEvent::ctrl('l')));
        for key in [
            KeyEvent::text('a'),
            KeyEvent::text('A'),
            KeyEvent::ctrl('g'),
            KeyEvent::named(NamedKey::Space),
            KeyEvent::named(NamedKey::Return),
        ] {
            assert!(!s.takes_key(&key), "{key:?}");
        }
    }

    #[test]
    fn japanese_idle_and_composing() {
        let idle = ready(InputMode::Hiragana, false);
        for key in [
            KeyEvent::text('a'),
            KeyEvent::ctrl('j'),
            KeyEvent::ctrl('l'),
        ] {
            assert!(idle.takes_key(&key), "{key:?}");
        }
        for key in [
            KeyEvent::ctrl('g'),
            KeyEvent::ctrl('c'),
            KeyEvent::ctrl('v'),
            KeyEvent::named(NamedKey::Return),
            KeyEvent::named(NamedKey::Backspace),
            KeyEvent::named(NamedKey::Escape),
            KeyEvent::named(NamedKey::Left),
        ] {
            assert!(!idle.takes_key(&key), "{key:?}");
        }
        // Composing: everything but modifiers; the engine gives back what
        // DDSKK does not use.
        let composing = ready(InputMode::Hiragana, true);
        for key in [
            KeyEvent::ctrl('g'),
            KeyEvent::ctrl('c'),
            KeyEvent::named(NamedKey::Return),
            KeyEvent::named(NamedKey::Backspace),
            KeyEvent::named(NamedKey::Escape),
            KeyEvent::named(NamedKey::Left),
        ] {
            assert!(composing.takes_key(&key), "{key:?}");
        }
        let mut shift = KeyEvent::named(NamedKey::Escape);
        shift.symbol = Some(MODIFIER_SYMBOL.into());
        assert!(!composing.takes_key(&shift));
    }

    #[test]
    fn takes_the_users_keys() {
        let spec = |symbol: &str, modifiers: &[Modifier]| KeySpec {
            symbol: symbol.into(),
            modifiers: modifiers.to_vec(),
        };
        let with_keys = |mode, composing| State {
            keys: TakenKeys {
                start: vec![spec("henkan", &[])],
                latin: vec![spec("henkan", &[]), spec(";", &[Modifier::Ctrl])],
                japanese: vec![spec("space", &[Modifier::Shift]), spec("f13", &[])],
                henkan: vec![spec("muhenkan", &[])],
            },
            ..ready(mode, composing)
        };
        let key =
            |symbol: &str, modifiers: &[Modifier]| KeyEvent::symbol(symbol, modifiers.to_vec());
        let latin = with_keys(InputMode::Latin, false);
        assert!(latin.takes_key(&key("henkan", &[])));
        assert!(latin.takes_key(&key(";", &[Modifier::Ctrl])));
        for k in [
            KeyEvent::ctrl('j'),
            KeyEvent::ctrl('l'),
            key("muhenkan", &[]),
            key(";", &[Modifier::Ctrl, Modifier::Shift]),
            key("space", &[Modifier::Shift]),
        ] {
            assert!(!latin.takes_key(&k), "{k:?}");
        }
        let japanese = with_keys(InputMode::Hiragana, false);
        for k in [
            key("space", &[Modifier::Shift]),
            key("f13", &[]),
            KeyEvent::named(NamedKey::Space),
            KeyEvent::text('a'),
        ] {
            assert!(japanese.takes_key(&k), "{k:?}");
        }
        for k in [KeyEvent::ctrl('j'), key("henkan", &[]), key("f12", &[])] {
            assert!(!japanese.takes_key(&k), "{k:?}");
        }
        let composing = with_keys(InputMode::Hiragana, true);
        assert!(composing.takes_key(&KeyEvent::ctrl('j')));
        assert!(composing.takes_key(&key("muhenkan", &[])));
        assert!(!composing.takes_key(&key("henkan", &[])));
    }

    #[test]
    fn a_lost_key_up_does_not_swallow_another() {
        let mut s = ready(InputMode::Hiragana, false);
        s.keys.japanese.push(KeySpec {
            symbol: "space".into(),
            modifiers: vec![Modifier::Shift],
        });
        let (s, _) = update(
            s,
            Event::Key(KeyEvent::symbol("space", vec![Modifier::Shift])),
        );
        // Shift went up first; then F5 is the application's, down and up.
        let (s, _) = update(s, Event::Key(up(KeyEvent::named(NamedKey::Space))));
        let f5 = KeyEvent::symbol("f5", vec![]);
        let (s, a) = update(s, Event::Key(f5.clone()));
        assert_eq!(a, [Action::PassThrough]);
        assert!(!s.takes_key(&up(f5)));
    }

    #[test]
    fn disabled_or_disconnected_takes_nothing() {
        let mut s = ready(InputMode::Hiragana, true);
        s.enabled = false;
        assert!(!s.takes_key(&KeyEvent::ctrl('j')));
        let mut s = ready(InputMode::Hiragana, true);
        s.connection = Connection::Starting;
        assert!(!s.takes_key(&KeyEvent::text('a')));
    }

    #[test]
    fn tells_the_server_about_keys_of_the_application() {
        let after = |a: &[Action]| {
            matches!(
                a,
                [Action::SendKey {
                    after_app_key: true,
                    ..
                }]
            )
        };
        let s = ready(InputMode::Hiragana, false);
        let (s, a) = update(s, Event::Key(KeyEvent::text('o')));
        assert!(!after(&a));
        // BS goes to the application; Shift alone changes nothing.
        let (mut s, a) = update(s, Event::Key(KeyEvent::named(NamedKey::Backspace)));
        assert_eq!(a, [Action::PassThrough]);
        let (_, a) = update(s.clone(), Event::Key(KeyEvent::text('h')));
        assert!(after(&a));
        s.focus.as_mut().unwrap().app_key = false;
        s.note_app_key(&KeyEvent::symbol(MODIFIER_SYMBOL, vec![]));
        assert!(!s.focus.as_ref().unwrap().app_key);
        s.note_app_key(&KeyEvent::named(NamedKey::Left));
        let (s, a) = update(s, Event::Key(KeyEvent::text('h')));
        assert!(after(&a));
        let (_, a) = update(s, Event::Key(KeyEvent::text('t')));
        assert!(!after(&a));
    }

    #[test]
    fn key_down_and_up_are_paired() {
        let (s, a) = update(
            ready(InputMode::Latin, false),
            Event::Key(KeyEvent::ctrl('j')),
        );
        assert!(matches!(&a[..], [Action::SendKey { generation: 1, .. }]));
        assert!(s.takes_key(&up(KeyEvent::ctrl('j'))));
        let (s, a) = update(s, Event::Key(up(KeyEvent::ctrl('j'))));
        assert_eq!(a, [Action::Swallow]);
        let (_, a) = update(s, Event::Key(up(KeyEvent::text('a'))));
        assert_eq!(a, [Action::PassThrough]);
    }

    #[test]
    fn reply_updates_mode_and_composition() {
        let s = ready(InputMode::Latin, false);
        let (s, _) = update(s, Event::Key(KeyEvent::ctrl('j')));
        let (s, a) = update(
            s,
            Event::KeyReply {
                context: "c".into(),
                key: KeyEvent::ctrl('j'),
                response: reply(1, true, InputMode::Hiragana, false),
            },
        );
        assert_eq!(a, [Action::ShowMode(InputMode::Hiragana)]);
        let mut r = reply(1, true, InputMode::Hiragana, true);
        r.effects = vec![Effect::SetPreedit {
            text: "▽か".into(),
            cursor: 2,
        }];
        let (s, a) = update(
            s,
            Event::KeyReply {
                context: "c".into(),
                key: KeyEvent::text('a'),
                response: r,
            },
        );
        assert!(matches!(&a[..], [Action::ApplyEffects { .. }]));
        assert!(s.focus.unwrap().composing);
    }

    #[test]
    fn message_is_shown_after_the_effects() {
        let mut r = reply(1, true, InputMode::Hiragana, false);
        r.effects = vec![Effect::ClearPreedit];
        r.message = Some("Too big number!".into());
        let (_, a) = update(
            ready(InputMode::Hiragana, true),
            Event::KeyReply {
                context: "c".into(),
                key: KeyEvent::named(NamedKey::Space),
                response: r,
            },
        );
        assert_eq!(
            a[0],
            Action::ApplyEffects {
                context: "c".into(),
                effects: vec![
                    Effect::ClearPreedit,
                    Effect::ShowMessage {
                        text: "Too big number!".into()
                    }
                ],
            }
        );
    }

    #[test]
    fn annotation_gives_way_to_a_message() {
        let annotation = Annotation {
            text: "山勘".into(),
            delay_ms: 1000,
        };
        let mut r = reply(1, true, InputMode::Hiragana, true);
        r.annotation = Some(annotation.clone());
        let effects = |response: Response| {
            let (_, a) = update(
                ready(InputMode::Hiragana, true),
                Event::KeyReply {
                    context: "c".into(),
                    key: KeyEvent::named(NamedKey::Space),
                    response,
                },
            );
            match &a[..] {
                [Action::ApplyEffects { effects, .. }, ..] => effects.clone(),
                _ => panic!("{a:?}"),
            }
        };
        assert_eq!(effects(r.clone()), [Effect::ShowAnnotation(annotation)]);
        r.message = Some("done".into());
        assert_eq!(
            effects(r),
            [Effect::ShowMessage {
                text: "done".into()
            }]
        );
    }

    #[test]
    fn stale_reply_is_ignored() {
        let (s, a) = update(
            ready(InputMode::Hiragana, false),
            Event::KeyReply {
                context: "c".into(),
                key: KeyEvent::text('a'),
                response: reply(2, true, InputMode::Katakana, true),
            },
        );
        assert_eq!(a, [Action::Log("stale reply")]);
        assert_eq!(s.mode, InputMode::Hiragana);
    }

    #[test]
    fn declined_key_is_given_back_after_the_commit() {
        let left = KeyEvent::named(NamedKey::Left);
        let (s, _) = update(ready(InputMode::Hiragana, true), Event::Key(left.clone()));
        let mut r = reply(1, false, InputMode::Hiragana, false);
        r.effects = vec![
            Effect::Commit {
                text: "漢字".into(),
                cursor: None,
            },
            Effect::ClearPreedit,
        ];
        let (s, a) = update(
            s,
            Event::KeyReply {
                context: "c".into(),
                key: left.clone(),
                response: r.clone(),
            },
        );
        assert_eq!(
            a,
            [
                Action::ApplyEffects {
                    context: "c".into(),
                    effects: r.effects
                },
                Action::GiveBack
            ]
        );
        // Its key-up goes to the application too.
        assert!(!s.takes_key(&up(left)));
    }

    #[test]
    fn timeout_cancels_and_reconnects() {
        let (s, a) = update(
            ready(InputMode::Hiragana, true),
            Event::KeyFailed {
                context: "c".into(),
            },
        );
        assert_eq!(
            a,
            [
                Action::CancelComposition {
                    context: "c".into()
                },
                Action::Reconnect
            ]
        );
        assert_eq!(s.connection, Connection::Down);
        assert!(!s.takes_key(&KeyEvent::text('a')));
    }

    #[test]
    fn focus_change_cancels_old_composition() {
        let (s, a) = update(
            ready(InputMode::Hiragana, true),
            Event::FocusChanged(Some("d".into())),
        );
        assert_eq!(
            a,
            [
                Action::CancelComposition {
                    context: "c".into()
                },
                Action::SendFocus {
                    context: "c".into(),
                    focused: false
                },
                Action::SendFocus {
                    context: "d".into(),
                    focused: true
                },
            ]
        );
        // The mode is global: still Japanese in the new context.
        assert_eq!(s.mode, InputMode::Hiragana);
        assert!(s.takes_key(&KeyEvent::text('a')));
    }

    #[test]
    fn control_reply_sets_generation() {
        let mut r = reply(3, false, InputMode::Hiragana, false);
        r.effects.clear();
        let (s, _) = update(
            ready(InputMode::Hiragana, false),
            Event::ControlReply {
                context: "c".into(),
                response: r,
            },
        );
        assert_eq!(s.focus.unwrap().generation, 3);
    }

    #[test]
    fn app_terminated_composition_resets_engine() {
        let (s, a) = update(
            ready(InputMode::Hiragana, true),
            Event::CompositionTerminated {
                context: "c".into(),
            },
        );
        assert_eq!(
            a,
            [Action::SendReset {
                context: "c".into()
            }]
        );
        assert!(!s.focus.unwrap().composing);
    }

    #[test]
    fn disabling_cancels_composition() {
        let (s, a) = update(ready(InputMode::Hiragana, true), Event::SetEnabled(false));
        assert_eq!(
            a,
            [
                Action::CancelComposition {
                    context: "c".into()
                },
                Action::SendReset {
                    context: "c".into()
                }
            ]
        );
        assert!(!s.takes_key(&KeyEvent::ctrl('j')));
    }
}
