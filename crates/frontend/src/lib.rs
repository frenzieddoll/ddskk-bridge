//! Runs the routing state machine against the Emacs server
//! (OS-independent, so that it can be tested without Windows and used by
//! frontends for other systems).
//!
//! The TSF layer (crates/windows-tsf) turns Windows key events into [`KeyEvent`]s, asks
//! [`Frontend::test_key`] in `OnTestKeyDown`, calls [`Frontend::key`] in
//! `OnKeyDown`, and applies the returned [`DocOp`]s in an edit session.
//! IPC happens here, never while the TSF layer holds a document lock.
//!
//! Each text service (one per UI thread) has its own connection and one
//! server context, [`CONTEXT`]. The input mode is global in Emacs, so
//! switching documents only needs a focus change on that context, which
//! cancels the composition as ADR-005 requires.
//!
//! Emacs is started lazily (ADR-010): the first C-j with no server asks
//! the connector to start one and waits for it.
//!
//! The IME's keys (C-j, or what the user sets) never reach the application, even without a server (then they do nothing).

use std::collections::VecDeque;
use std::time::{Duration, Instant};

use ddskk_bridge_ipc_client::Client;
use ddskk_bridge_protocol::{
    Annotation, AppSettings, CandidateList, EMACS_REPLACED, Effect, FEATURES, FrontendSettings,
    InputMode, KeyEvent, KeyKind, KeySpec, Minibuffer, RequestBody, Response,
};
use ddskk_bridge_routing::{Action, Connection, Event, KeyClass, State, update};

/// The server context of a text service.
pub const CONTEXT: &str = "c";

/// How often to look for a server started by someone else.
const PROBE_INTERVAL: Duration = Duration::from_secs(1);

/// Why a [`Link::call`] failed. Either way the connection can no longer
/// be used.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LinkError {
    /// The launcher restarted Emacs since the connection was made and did
    /// not send the request: it may be sent again on a new connection.
    Replaced,
    /// Anything else. The request may or may not have run.
    Failed(String),
}

/// One request/reply exchange with the server.
pub trait Link {
    fn call(&mut self, body: RequestBody) -> Result<Response, LinkError>;
}

impl Link for Client {
    fn call(&mut self, body: RequestBody) -> Result<Response, LinkError> {
        Client::call(self, body).map_err(|e| match e {
            ddskk_bridge_ipc_client::Error::Server { code, .. } if code == EMACS_REPLACED => {
                LinkError::Replaced
            }
            e => LinkError::Failed(e.to_string()),
        })
    }
}

/// Finds (and on request starts) the server.
pub trait Connector {
    type Link: Link;
    /// Connect to a running server and authenticate. With `start`, ask
    /// for a server to be started if there is none, and wait for it.
    fn connect(&mut self, start: bool) -> Option<Self::Link>;
    /// What the launcher knows for this application without Emacs.
    /// `None`: no launcher, or one that cannot tell.
    fn app_settings(&mut self) -> Option<AppSettings>;
}

/// A change to the document, applied in order in one edit session.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DocOp {
    /// Insert text (ending the composition, if any, with this text).
    /// The caret goes to `cursor` (UTF-16 units into it), or to its end.
    Commit {
        text: String,
        cursor: Option<u32>,
    },
    /// Show `text` as the composition, caret at `cursor` (UTF-16 units).
    SetPreedit {
        text: String,
        cursor: u32,
    },
    /// Remove the composition text and end the composition. Also closes
    /// the candidate list.
    EndComposition,
    /// Show (or replace) the candidate list next to the composition.
    ShowCandidates(CandidateList),
    HideCandidates,
    /// Show (or update) what DDSKK asks for in the minibuffer (a
    /// dictionary registration...) next to the composition.
    ShowMinibuffer(Minibuffer),
    HideMinibuffer,
    /// Show DDSKK's message next to the composition or the selection.
    ShowMessage(String),
    /// Show the candidate's annotation there after a while.
    ShowAnnotation(Annotation),
    HideMessage,
}

impl From<Effect> for DocOp {
    fn from(effect: Effect) -> Self {
        match effect {
            Effect::Commit { text, cursor } => DocOp::Commit { text, cursor },
            Effect::SetPreedit { text, cursor } => DocOp::SetPreedit { text, cursor },
            Effect::ClearPreedit => DocOp::EndComposition,
            Effect::ShowCandidates(list) => DocOp::ShowCandidates(list),
            Effect::HideCandidates => DocOp::HideCandidates,
            Effect::ShowMinibuffer(r) => DocOp::ShowMinibuffer(r),
            Effect::HideMinibuffer => DocOp::HideMinibuffer,
            Effect::ShowMessage { text } => DocOp::ShowMessage(text),
            Effect::ShowAnnotation(a) => DocOp::ShowAnnotation(a),
            Effect::HideMessage => DocOp::HideMessage,
        }
    }
}

impl DocOp {
    /// The engine's effect this operation carries out (for traces).
    pub fn to_effect(&self) -> Effect {
        match self {
            DocOp::Commit { text, cursor } => Effect::Commit {
                text: text.clone(),
                cursor: *cursor,
            },
            DocOp::SetPreedit { text, cursor } => Effect::SetPreedit {
                text: text.clone(),
                cursor: *cursor,
            },
            DocOp::EndComposition => Effect::ClearPreedit,
            DocOp::ShowCandidates(list) => Effect::ShowCandidates(list.clone()),
            DocOp::HideCandidates => Effect::HideCandidates,
            DocOp::ShowMinibuffer(r) => Effect::ShowMinibuffer(r.clone()),
            DocOp::HideMinibuffer => Effect::HideMinibuffer,
            DocOp::ShowMessage(text) => Effect::ShowMessage { text: text.clone() },
            DocOp::ShowAnnotation(a) => Effect::ShowAnnotation(a.clone()),
            DocOp::HideMessage => Effect::HideMessage,
        }
    }
}

/// What to do with one key event.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Outcome {
    /// The application must not see the key.
    pub taken: bool,
    pub ops: Vec<DocOp>,
}

pub struct Frontend<C: Connector> {
    connector: C,
    link: Option<C::Link>,
    state: State,
    last_probe: Option<Instant>,
    /// An IME key whose key-down was taken without a server; its key-up
    /// is taken too.
    local_up: Option<KeyClass>,
    /// Frontend settings received from a new server, not yet applied.
    settings: Option<FrontendSettings>,
    /// The settings in use: from a server or, while there is none, from
    /// the launcher. `None`: neither yet.
    current: Option<FrontendSettings>,
    last_asked: Option<Instant>,
    /// The IME is the application's input method.
    active: bool,
    /// The user wants no IME in this application: every key is the
    /// application's.
    disabled: bool,
    /// A request was answered [`LinkError::Replaced`] since this was last
    /// cleared.
    replaced: bool,
}

/// Whether the key-down `key` is one of `keys`.
fn is_down_of(keys: &[KeySpec], key: &KeyEvent) -> bool {
    key.kind == KeyKind::Down && keys.iter().any(|k| k.matches(key))
}

impl<C: Connector> Frontend<C> {
    pub fn new(connector: C) -> Self {
        Frontend {
            connector,
            link: None,
            state: State::default(),
            last_probe: None,
            local_up: None,
            settings: None,
            current: None,
            last_asked: None,
            active: false,
            disabled: false,
            replaced: false,
        }
    }

    fn ready(&self) -> bool {
        self.state.connection == Connection::Ready
    }

    /// The mode to show, or `None` when there is no server.
    pub fn mode(&self) -> Option<InputMode> {
        self.ready().then_some(self.state.mode)
    }

    /// Whether the application goes without the IME until the launcher
    /// says otherwise. To be called before `set_enabled`.
    pub fn set_disabled_default(&mut self, disabled: bool) {
        self.disabled = disabled;
    }

    /// The IME was activated (`true`) or deactivated.
    pub fn set_enabled(&mut self, enabled: bool) -> Vec<DocOp> {
        self.active = enabled;
        self.apply_enabled()
    }

    fn apply_enabled(&mut self) -> Vec<DocOp> {
        let enabled = self.active && !self.disabled;
        if enabled == self.state.enabled {
            return Vec::new();
        }
        let ops = self.handle(Event::SetEnabled(enabled)).ops;
        if !enabled {
            // Free the server connection; its context goes with it.
            self.disconnect();
            self.state.focus = None;
        }
        ops
    }

    /// The document focus moved: away from the current document, and to a
    /// document if `focused`.
    pub fn set_focus(&mut self, focused: bool) -> Vec<DocOp> {
        self.replaced = false;
        let mut ops = self.handle(Event::FocusChanged(None)).ops;
        if std::mem::take(&mut self.replaced) && focused && self.state.enabled {
            // Emacs was restarted: the new one is running.
            self.last_probe = None;
        }
        if focused && self.active {
            ops.extend(self.ask_launcher());
        }
        if focused && self.state.enabled {
            self.probe();
            ops.extend(self.handle(Event::FocusChanged(Some(CONTEXT.into()))).ops);
        }
        ops
    }

    /// Answer `OnTestKeyDown` / `OnTestKeyUp`. Changes nothing in the
    /// document; may connect to a server that is already running.
    pub fn test_key(&mut self, key: &KeyEvent) -> bool {
        if key.kind == KeyKind::Up && self.local_up == Some(KeyClass::of(key)) {
            return true;
        }
        if !self.state.enabled || self.state.focus.is_none() {
            return false;
        }
        if !self.ready() && key.kind == KeyKind::Down {
            self.probe();
        }
        if self.ready() {
            let taken = self.state.takes_key(key);
            if !taken {
                self.state.note_app_key(key);
            }
            taken
        } else {
            // C-j starts the server if needed; without one, the IME's
            // keys are taken and do nothing.
            is_down_of(&self.state.keys.latin, key)
        }
    }

    /// Handle `OnKeyDown` / `OnKeyUp`.
    ///
    /// After a restart of Emacs (the menu, `/@restart`), the connection
    /// still goes to the old one; the launcher answers that it did not
    /// send the key, which then goes to the new Emacs.
    pub fn key(&mut self, key: KeyEvent) -> Outcome {
        self.replaced = false;
        let mut outcome = self.key_once(key.clone());
        if std::mem::take(&mut self.replaced) {
            self.connect(true);
            let again = self.key_once(key);
            outcome.taken = again.taken;
            outcome.ops.extend(again.ops);
            // Once: a second restart meanwhile drops the key.
            self.replaced = false;
        }
        outcome
    }

    fn key_once(&mut self, key: KeyEvent) -> Outcome {
        let class = KeyClass::of(&key);
        if key.kind == KeyKind::Up && self.local_up == Some(class) {
            self.local_up = None;
            return Outcome {
                taken: true,
                ops: Vec::new(),
            };
        }
        let active = self.state.enabled && self.state.focus.is_some();
        // As `test_key` answered: the keys may change with the connection.
        let taken = active && !self.ready() && is_down_of(&self.state.keys.latin, &key);
        if active && !self.ready() && is_down_of(&self.state.keys.start, &key) {
            self.connect(true);
        }
        if taken && !(self.ready() && self.state.takes_key(&key)) {
            self.local_up = Some(class);
            return Outcome {
                taken: true,
                ops: Vec::new(),
            };
        }
        self.handle(Event::Key(key))
    }

    /// Frontend settings from the server connected since the last call:
    /// the user's settings are read when Emacs starts.
    pub fn take_settings(&mut self) -> Option<FrontendSettings> {
        self.settings.take()
    }

    /// The application ended our composition by itself.
    pub fn composition_terminated(&mut self) -> Vec<DocOp> {
        self.handle(Event::CompositionTerminated {
            context: CONTEXT.into(),
        })
        .ops
    }

    /// Ask the launcher whether this application goes without the IME,
    /// and, while there is no server, for the settings. At most once per
    /// `PROBE_INTERVAL`: some applications move the focus all the time.
    fn ask_launcher(&mut self) -> Vec<DocOp> {
        if self
            .last_asked
            .is_some_and(|t| t.elapsed() < PROBE_INTERVAL)
        {
            return Vec::new();
        }
        self.last_asked = Some(Instant::now());
        let Some(told) = self.connector.app_settings() else {
            return Vec::new();
        };
        if self.link.is_none()
            && let Some(settings) = told.frontend
        {
            self.use_settings(settings);
        }
        if let Some(disabled) = told.disabled {
            self.disabled = disabled;
        }
        self.apply_enabled()
    }

    fn use_settings(&mut self, settings: FrontendSettings) {
        if self.current.as_ref() != Some(&settings) {
            self.state.keys = settings.keys.clone().unwrap_or_default();
            self.current = Some(settings.clone());
            self.settings = Some(settings);
        }
    }

    /// Connect if a server is running, at most once per `PROBE_INTERVAL`.
    fn probe(&mut self) {
        if self.link.is_some() {
            return;
        }
        if self
            .last_probe
            .is_some_and(|t| t.elapsed() < PROBE_INTERVAL)
        {
            return;
        }
        self.last_probe = Some(Instant::now());
        self.connect(false);
    }

    fn connect(&mut self, start: bool) {
        if self.link.is_some() {
            return;
        }
        let Some(mut link) = self.connector.connect(start) else {
            return;
        };
        let Ok(opened) = link.call(RequestBody::Open {
            context: CONTEXT.into(),
            features: FEATURES.map(String::from).to_vec(),
        }) else {
            return;
        };
        self.use_settings(opened.frontend.unwrap_or_default());
        self.link = Some(link);
        self.handle(Event::ConnectionUp);
        // Re-enter the focused document so that the server learns about
        // the focus (and we learn the global mode).
        if self.state.focus.take().is_some() {
            self.handle(Event::FocusChanged(Some(CONTEXT.into())));
        }
    }

    fn disconnect(&mut self) {
        if self.link.take().is_some() {
            self.handle(Event::ConnectionDown);
        }
    }

    fn call(&mut self, body: RequestBody) -> Option<Response> {
        let result = self.link.as_mut()?.call(body);
        match result {
            Ok(response) => Some(response),
            Err(e) => {
                self.replaced |= e == LinkError::Replaced;
                self.link = None;
                None
            }
        }
    }

    /// Run `event` and everything it leads to.
    fn handle(&mut self, event: Event) -> Outcome {
        let mut outcome = Outcome::default();
        let mut queue = VecDeque::from([event]);
        while let Some(event) = queue.pop_front() {
            let (state, actions) = update(std::mem::take(&mut self.state), event);
            self.state = state;
            for action in actions {
                match action {
                    Action::PassThrough | Action::ShowMode(_) | Action::Log(_) => {}
                    Action::Swallow => outcome.taken = true,
                    Action::GiveBack => outcome.taken = false,
                    Action::SendKey {
                        context,
                        generation,
                        after_app_key,
                        key,
                    } => {
                        outcome.taken = true;
                        let body = RequestBody::Key {
                            context: context.clone(),
                            generation: Some(generation),
                            after_app_key,
                            key: key.clone(),
                        };
                        queue.push_back(match self.call(body) {
                            Some(response) => Event::KeyReply {
                                context,
                                key,
                                response,
                            },
                            None => Event::KeyFailed { context },
                        });
                    }
                    Action::SendFocus { context, focused } => {
                        let body = RequestBody::Focus {
                            context: context.clone(),
                            focused,
                        };
                        queue.push_back(self.control_reply(context, body));
                    }
                    Action::SendReset { context } => {
                        let body = RequestBody::Reset {
                            context: context.clone(),
                        };
                        queue.push_back(self.control_reply(context, body));
                    }
                    Action::ApplyEffects { effects, .. } => {
                        outcome.ops.extend(effects.into_iter().map(DocOp::from));
                    }
                    Action::CancelComposition { .. } => outcome.ops.push(DocOp::EndComposition),
                    Action::Reconnect => self.link = None,
                }
            }
        }
        outcome
    }

    fn control_reply(&mut self, context: String, body: RequestBody) -> Event {
        match self.call(body) {
            Some(response) => Event::ControlReply { context, response },
            None => Event::ConnectionDown,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ddskk_bridge_protocol::{NamedKey, PROTOCOL_VERSION, TakenKeys};
    use std::cell::RefCell;
    use std::rc::Rc;

    /// Requests seen by the fake server, as op names.
    type Log = Rc<RefCell<Vec<String>>>;

    /// A server that answers `key` from a script and everything else
    /// with the current mode.
    struct FakeLink {
        log: Log,
        mode: InputMode,
        script: VecDeque<Result<Response, LinkError>>,
        keys: Option<TakenKeys>,
    }

    fn reply(mode: InputMode, handled: bool, composing: bool, effects: Vec<Effect>) -> Response {
        Response {
            v: PROTOCOL_VERSION,
            id: Some(1),
            ok: true,
            error: None,
            server: None,
            context: Some(CONTEXT.into()),
            generation: Some(1),
            seq: None,
            handled: Some(handled),
            mode: Some(mode),
            composing: Some(composing),
            effects,
            message: None,
            annotation: None,
            warning: None,
            frontend: None,
            merge: None,
            stats: None,
            config: None,
            paste: false,
            menu: None,
        }
    }

    impl Link for FakeLink {
        fn call(&mut self, body: RequestBody) -> Result<Response, LinkError> {
            let op = match &body {
                RequestBody::Hello { .. } => "hello",
                RequestBody::Ping => "ping",
                RequestBody::Open { .. } => "open",
                RequestBody::Key { .. } => "key",
                RequestBody::Focus { focused: true, .. } => "focus",
                RequestBody::Focus { focused: false, .. } => "blur",
                RequestBody::Reset { .. } => "reset",
                RequestBody::Close { .. } => "close",
                RequestBody::MergeJisyo { .. } => "merge_jisyo",
                RequestBody::Stats { .. } => "stats",
                RequestBody::Shutdown { .. } => "shutdown",
                RequestBody::Config { .. } => "config",
                RequestBody::Paste { .. } => "paste",
            };
            self.log.borrow_mut().push(op.into());
            if op == "key" {
                let r = self.script.pop_front().expect("unexpected key request");
                if let Ok(r) = &r
                    && let Some(mode) = r.mode
                {
                    self.mode = mode;
                }
                r
            } else {
                let mut r = reply(self.mode, true, false, vec![]);
                if op == "open" {
                    r.frontend = Some(FrontendSettings {
                        panel_font: None,
                        panel_font_percent: Some(175),
                        keys: self.keys.clone(),
                        ..Default::default()
                    });
                }
                Ok(r)
            }
        }
    }

    struct FakeConnector {
        log: Log,
        /// Is a server running before anyone asks for one?
        running: bool,
        /// Can one be started?
        startable: bool,
        script: Vec<Result<Response, LinkError>>,
        /// What the server sends, and what the launcher remembers.
        keys: Option<TakenKeys>,
        saved: Option<AppSettings>,
    }

    impl Connector for FakeConnector {
        type Link = FakeLink;
        fn connect(&mut self, start: bool) -> Option<FakeLink> {
            self.log
                .borrow_mut()
                .push(if start { "connect+start" } else { "connect" }.into());
            if !(self.running || (start && self.startable)) {
                return None;
            }
            self.running = true;
            Some(FakeLink {
                log: Rc::clone(&self.log),
                mode: InputMode::Latin,
                script: std::mem::take(&mut self.script).into(),
                keys: self.keys.clone(),
            })
        }
        fn app_settings(&mut self) -> Option<AppSettings> {
            self.saved.clone()
        }
    }

    fn frontend(
        running: bool,
        startable: bool,
        script: Vec<Response>,
    ) -> (Frontend<FakeConnector>, Log) {
        let log = Log::default();
        let connector = FakeConnector {
            log: Rc::clone(&log),
            running,
            startable,
            script: script.into_iter().map(Ok).collect(),
            keys: None,
            saved: None,
        };
        let mut f = Frontend::new(connector);
        f.set_enabled(true);
        f.set_focus(true);
        (f, log)
    }

    fn up(mut key: KeyEvent) -> KeyEvent {
        key.kind = KeyKind::Up;
        key
    }

    fn ops(log: &Log) -> Vec<String> {
        std::mem::take(&mut *log.borrow_mut())
    }

    /// Keys saved by the launcher work before Emacs runs; then the
    /// server's replace them.
    #[test]
    fn the_users_keys_start_the_server() {
        let spec = |symbol: &str| KeySpec {
            symbol: symbol.into(),
            modifiers: Vec::new(),
        };
        let keys = |start: &str| TakenKeys {
            start: vec![spec(start)],
            latin: vec![spec(start), KeySpec::ctrl('l')],
            japanese: Vec::new(),
            henkan: Vec::new(),
        };
        let log = Log::default();
        let mut f = Frontend::new(FakeConnector {
            log: Rc::clone(&log),
            running: false,
            startable: true,
            script: vec![Ok(reply(InputMode::Hiragana, true, false, vec![]))],
            keys: Some(keys("f13")),
            saved: Some(AppSettings {
                disabled: Some(false),
                frontend: Some(FrontendSettings {
                    keys: Some(keys("henkan")),
                    ..Default::default()
                }),
            }),
        });
        f.set_enabled(true);
        f.set_focus(true);
        let henkan = KeyEvent::symbol("henkan", vec![]);
        assert!(!f.test_key(&KeyEvent::ctrl('j')));
        assert!(!f.key(KeyEvent::ctrl('j')).taken);
        // Taken, but only the start key starts Emacs.
        assert!(f.key(KeyEvent::ctrl('l')).taken);
        assert!(!ops(&log).contains(&"connect+start".to_string()));
        assert!(f.test_key(&henkan));
        assert!(f.key(henkan.clone()).taken);
        assert!(ops(&log).contains(&"connect+start".to_string()));
        // The new server has other keys.
        assert!(!f.test_key(&henkan));
        assert!(f.test_key(&KeyEvent::symbol("f13", vec![])));
    }

    /// The launcher's word on whether the IME works here counts from the
    /// next focus, whatever the default, with or without a server.
    #[test]
    fn disabled_applications() {
        let says = |disabled| {
            Some(AppSettings {
                disabled: Some(disabled),
                frontend: None,
            })
        };
        let (mut f, log) = frontend(
            true,
            true,
            vec![reply(InputMode::Hiragana, true, false, vec![])],
        );
        assert!(f.test_key(&KeyEvent::ctrl('j')));
        assert!(f.key(KeyEvent::ctrl('j')).taken);
        ops(&log);
        f.connector.saved = says(true);
        f.last_asked = None;
        f.set_focus(true);
        ops(&log);
        for key in [KeyEvent::ctrl('j'), KeyEvent::text('a')] {
            assert!(!f.test_key(&key));
            assert!(!f.key(key).taken);
        }
        assert_eq!(f.mode(), None);
        assert!(ops(&log).is_empty()); // not even a connection
        f.connector.saved = says(false);
        f.last_asked = None;
        f.last_probe = None;
        f.set_focus(true);
        assert!(f.test_key(&KeyEvent::ctrl('j')));

        // Emacs's own windows, before the launcher knows anything.
        let mut f = Frontend::new(FakeConnector {
            log: Rc::clone(&log),
            running: true,
            startable: true,
            script: vec![],
            keys: None,
            saved: Some(AppSettings::default()),
        });
        f.set_disabled_default(true);
        f.set_enabled(true);
        f.set_focus(true);
        assert!(!f.test_key(&KeyEvent::ctrl('j')));
        f.connector.saved = says(false);
        f.last_asked = None;
        f.set_focus(true);
        assert!(f.test_key(&KeyEvent::ctrl('j')));
    }

    #[test]
    fn settings_come_once_per_server() {
        let (mut f, _) = frontend(false, true, vec![]);
        assert_eq!(f.take_settings(), None); // nothing running yet
        let (mut f, _) = frontend(true, false, vec![]);
        assert_eq!(
            f.take_settings().and_then(|s| s.panel_font_percent),
            Some(175)
        );
        assert_eq!(f.take_settings(), None);
    }

    #[test]
    fn first_ctrl_j_starts_the_server() {
        let (mut f, log) = frontend(
            false,
            true,
            vec![reply(InputMode::Hiragana, true, false, vec![])],
        );
        assert_eq!(ops(&log), ["connect"]); // focus probes; nothing running
        let cj = KeyEvent::ctrl('j');
        assert!(f.test_key(&cj));
        let outcome = f.key(cj.clone());
        assert!(outcome.taken);
        assert_eq!(ops(&log), ["connect+start", "open", "focus", "key"]);
        assert_eq!(f.mode(), Some(InputMode::Hiragana));
        // Its key-up is taken too.
        assert!(f.test_key(&up(cj.clone())));
        assert!(f.key(up(cj)).taken);
    }

    #[test]
    fn without_a_server_keys_go_to_the_application() {
        let (mut f, log) = frontend(false, false, vec![]);
        ops(&log);
        assert!(!f.test_key(&KeyEvent::text('a')));
        assert_eq!(f.key(KeyEvent::text('a')), Outcome::default());
        assert_eq!(f.mode(), None);
    }

    #[test]
    fn without_a_server_ime_keys_do_nothing() {
        let (mut f, log) = frontend(false, false, vec![]);
        assert!(!f.test_key(&KeyEvent::ctrl('l'))); // not a key by default
        f.state.keys.latin.push(KeySpec::ctrl('l'));
        ops(&log);
        for key in [KeyEvent::ctrl('j'), KeyEvent::ctrl('l')] {
            assert!(f.test_key(&key));
            assert!(f.key(key.clone()).taken); // no server could start
            assert!(f.test_key(&up(key.clone())));
            assert!(f.key(up(key)).taken);
        }
        assert_eq!(ops(&log), ["connect+start"]); // only C-j tries
        // Not the key-up of anything we took.
        assert!(!f.test_key(&up(KeyEvent::ctrl('l'))));
        assert_eq!(f.mode(), None);
    }

    #[test]
    fn a_users_key_in_latin_mode_is_taken() {
        let script = vec![reply(InputMode::Latin, true, false, vec![])];
        let (mut f, log) = frontend(true, false, script);
        f.state.keys.latin.push(KeySpec::ctrl('l'));
        ops(&log);
        let cl = KeyEvent::ctrl('l');
        assert!(f.test_key(&cl));
        assert!(f.key(cl).taken);
        assert_eq!(ops(&log), ["key"]);
    }

    #[test]
    fn a_running_server_is_found_on_focus() {
        let (mut f, log) = frontend(true, false, vec![]);
        assert_eq!(ops(&log), ["connect", "open", "focus"]);
        assert_eq!(f.mode(), Some(InputMode::Latin));
        // Latin mode: plain letters are the application's.
        assert!(!f.test_key(&KeyEvent::text('a')));
        assert_eq!(f.key(KeyEvent::text('a')), Outcome::default());
    }

    #[test]
    fn effects_become_document_operations() {
        let script = vec![
            reply(InputMode::Hiragana, true, false, vec![]),
            reply(
                InputMode::Hiragana,
                true,
                true,
                vec![Effect::SetPreedit {
                    text: "▽か".into(),
                    cursor: 2,
                }],
            ),
            reply(
                InputMode::Hiragana,
                true,
                false,
                vec![
                    Effect::Commit {
                        text: "か".into(),
                        cursor: None,
                    },
                    Effect::ClearPreedit,
                ],
            ),
        ];
        let (mut f, _log) = frontend(true, false, script);
        f.key(KeyEvent::ctrl('j'));
        let outcome = f.key(KeyEvent::text('K'));
        assert_eq!(
            outcome.ops,
            [DocOp::SetPreedit {
                text: "▽か".into(),
                cursor: 2
            }]
        );
        // Composing: RET goes to DDSKK.
        let ret = KeyEvent::named(NamedKey::Return);
        assert!(f.test_key(&ret));
        let outcome = f.key(ret);
        assert!(outcome.taken);
        assert_eq!(
            outcome.ops,
            [
                DocOp::Commit {
                    text: "か".into(),
                    cursor: None
                },
                DocOp::EndComposition
            ]
        );
    }

    #[test]
    fn losing_the_server_ends_the_composition() {
        let script = vec![
            reply(InputMode::Hiragana, true, false, vec![]),
            reply(
                InputMode::Hiragana,
                true,
                true,
                vec![Effect::SetPreedit {
                    text: "▽".into(),
                    cursor: 1,
                }],
            ),
        ];
        let (mut f, log) = frontend(true, false, script);
        f.key(KeyEvent::ctrl('j'));
        f.key(KeyEvent::text('K'));
        ops(&log);
        // The script is exhausted: the next key request fails.
        f.link
            .as_mut()
            .unwrap()
            .script
            .push_back(Err(LinkError::Failed("gone".into())));
        let outcome = f.key(KeyEvent::text('a'));
        assert!(outcome.taken); // already taken; it cannot be given back
        assert_eq!(outcome.ops, [DocOp::EndComposition]);
        assert_eq!(f.mode(), None);
        assert!(f.link.is_none());
    }

    /// After Emacs restarts (the menu, `/@restart`), the link still goes
    /// to the old one; the launcher says it did not send the key, which
    /// then goes to the new Emacs on a new link.
    #[test]
    fn a_key_after_a_restart_goes_to_the_new_emacs() {
        let (mut f, log) = frontend(
            true,
            false,
            vec![reply(InputMode::Hiragana, true, false, vec![])],
        );
        let cj = KeyEvent::ctrl('j');
        f.key(cj.clone());
        f.key(up(cj.clone()));
        assert_eq!(f.mode(), Some(InputMode::Hiragana));
        ops(&log);
        // Emacs restarts; the new one is in ASCII until this C-j.
        f.link
            .as_mut()
            .unwrap()
            .script
            .push_back(Err(LinkError::Replaced));
        f.connector.script = vec![Ok(reply(InputMode::Hiragana, true, false, vec![]))];
        let outcome = f.key(cj.clone());
        assert!(outcome.taken);
        assert_eq!(ops(&log), ["key", "connect+start", "open", "focus", "key"]);
        assert_eq!(f.mode(), Some(InputMode::Hiragana));
        // Only once: a key that fails again is dropped.
        f.key(up(cj.clone()));
        f.link
            .as_mut()
            .unwrap()
            .script
            .push_back(Err(LinkError::Replaced));
        f.connector.script = vec![Err(LinkError::Replaced)];
        assert!(f.key(cj).taken);
        assert_eq!(ops(&log), ["key", "connect+start", "open", "focus", "key"]);
        assert_eq!(f.mode(), None);
    }

    /// When Emacs dies, the key that failed might have run: it is
    /// dropped, and the next C-j starts a new Emacs.
    #[test]
    fn a_key_that_failed_is_not_sent_again() {
        let (mut f, log) = frontend(
            true,
            false,
            vec![reply(InputMode::Hiragana, true, false, vec![])],
        );
        let cj = KeyEvent::ctrl('j');
        f.key(cj.clone());
        f.key(up(cj.clone()));
        ops(&log);
        f.link
            .as_mut()
            .unwrap()
            .script
            .push_back(Err(LinkError::Failed("gone".into())));
        f.connector.script = vec![Ok(reply(InputMode::Hiragana, true, false, vec![]))];
        let outcome = f.key(cj.clone());
        assert!(outcome.taken);
        assert!(outcome.ops.is_empty());
        assert_eq!(ops(&log), ["key"]);
        assert_eq!(f.mode(), None);
        f.key(up(cj.clone()));
        assert!(f.key(cj).taken);
        assert_eq!(ops(&log), ["connect+start", "open", "focus", "key"]);
        assert_eq!(f.mode(), Some(InputMode::Hiragana));
    }

    #[test]
    fn focus_change_cancels_the_composition() {
        let script = vec![
            reply(InputMode::Hiragana, true, false, vec![]),
            reply(
                InputMode::Hiragana,
                true,
                true,
                vec![Effect::SetPreedit {
                    text: "▽".into(),
                    cursor: 1,
                }],
            ),
        ];
        let (mut f, log) = frontend(true, false, script);
        f.key(KeyEvent::ctrl('j'));
        f.key(KeyEvent::text('K'));
        ops(&log);
        let ops_ = f.set_focus(true);
        assert_eq!(ops_, [DocOp::EndComposition]);
        assert_eq!(ops(&log), ["blur", "focus"]);
    }

    #[test]
    fn disabled_takes_nothing() {
        let (mut f, log) = frontend(true, false, vec![]);
        f.set_enabled(false);
        ops(&log);
        assert!(!f.test_key(&KeyEvent::ctrl('j')));
        assert_eq!(f.key(KeyEvent::ctrl('j')), Outcome::default());
        assert!(ops(&log).is_empty());
    }
}
