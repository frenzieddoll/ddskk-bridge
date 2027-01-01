//! One input method engine: the frontend, what it shows, and its timers.
//!
//! There is one for the whole of fcitx5. The input mode is global in
//! Emacs, and only one input field has the focus, so the applications
//! share one connection; moving between fields is a change of focus.

use std::cell::RefCell;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::rc::Rc;
use std::sync::mpsc::{self, Receiver, TryRecvError};
use std::thread;
use std::time::{Duration, Instant};

use ddskk_bridge_frontend::{DocOp, Frontend};
use ddskk_bridge_ipc_client::discovery;
use ddskk_bridge_protocol::{InputMode, KeyEvent, KeyKind, ModeLabels};
use ddskk_bridge_routing::KeyClass;

use crate::connector::{Progress, Requests, ServerConnector, Starter};
use crate::view::View;

/// How often to look whether Emacs has started.
const START_POLL: Duration = Duration::from_millis(50);
/// How often to look whether the launcher is done with a menu item.
const JOB_POLL: Duration = Duration::from_millis(200);
const DEFAULT_MESSAGE_TIMEOUT: Duration = Duration::from_secs(5);

/// What became of a key or a timer.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Outcome {
    /// The application must not see the key.
    pub taken: bool,
    /// [`Session::view`] or the mode may have changed.
    pub changed: bool,
}

pub struct Session {
    frontend: Frontend<ServerConnector>,
    starter: Rc<RefCell<Starter>>,
    pub view: View,
    labels: ModeLabels,
    message_timeout: Option<Duration>,
    /// The key that had Emacs started, to be typed once it runs.
    pending: Option<KeyEvent>,
    focused: bool,
    launcher: PathBuf,
    requests: Rc<RefCell<Requests>>,
    /// Emacs was restarted on request and is not back yet.
    restarting: bool,
    /// Menu items the launcher is doing; each sends what to tell.
    jobs: Vec<Receiver<String>>,
    /// Something to tell once an input field has the focus.
    notice: Option<String>,
}

/// Have the launcher do `command` of the menu. It may take long (a file is
/// chosen in a dialog), so the text it prints comes later.
fn run_command(launcher: &Path, command: &str) -> Receiver<String> {
    let (tx, rx) = mpsc::channel();
    let mut process = Command::new(launcher);
    process
        .args(["--command", command])
        .stdin(Stdio::null())
        .process_group(0);
    thread::spawn(move || {
        let text = match process.output() {
            Ok(out) if out.status.success() => out.stdout,
            Ok(out) => out.stderr,
            Err(e) => format!("ddskk-bridge-server: {e}").into(),
        };
        let _ = tx.send(String::from_utf8_lossy(&text).trim().to_owned());
    });
    rx
}

impl Session {
    /// `launcher` is the `ddskk-bridge-server` to start Emacs with.
    pub fn new(launcher: PathBuf) -> Self {
        Self::with_discovery(launcher, discovery::default_path())
    }

    fn with_discovery(launcher: PathBuf, discovery: Option<PathBuf>) -> Self {
        let starter = Rc::new(RefCell::new(Starter::new(launcher.clone(), discovery)));
        let requests = Rc::new(RefCell::new(Requests::default()));
        let connector = ServerConnector::new(Rc::clone(&starter), Rc::clone(&requests));
        Session {
            frontend: Frontend::new(connector),
            starter,
            view: View::default(),
            labels: ModeLabels::default(),
            message_timeout: Some(DEFAULT_MESSAGE_TIMEOUT),
            pending: None,
            focused: false,
            launcher,
            requests,
            restarting: false,
            jobs: Vec::new(),
            notice: None,
        }
    }

    /// `read` gives the text of the clipboard, when something is pasted.
    pub fn set_clipboard(&mut self, read: impl Fn() -> String + 'static) {
        self.requests.borrow_mut().clipboard = Some(Box::new(read));
    }

    /// Do `command`, an item of the menu (`ddskk-bridge-menu-commands` in
    /// Lisp).
    pub fn menu(&mut self, command: &str) {
        if command == "restart" {
            self.restart();
        } else {
            self.jobs.push(run_command(&self.launcher, command));
        }
    }

    fn restart(&mut self) {
        self.starter.borrow_mut().restart();
        self.restarting = true;
        // The connection is to the old Emacs.
        let mut ops = self.frontend.set_enabled(false);
        if self.focused {
            ops.extend(self.frontend.set_enabled(true));
            ops.extend(self.frontend.set_focus(true));
        }
        self.apply(ops);
        self.view.clear();
        self.tell("Emacs を再起動しています…");
    }

    /// An input field of `program` (empty if unknown) got the focus.
    pub fn focus_in(&mut self, program: &str) {
        // Emacs has its own DDSKK, as in the default of
        // `ddskk-bridge-disabled-applications`.
        let name = program.rsplit('/').next().unwrap_or_default();
        self.frontend
            .set_disabled_default(name.to_ascii_lowercase().starts_with("emacs"));
        self.focused = true;
        let mut ops = self.frontend.set_enabled(true);
        ops.extend(self.frontend.set_focus(true));
        self.apply(ops);
        if let Some(notice) = self.notice.take() {
            self.say(&notice);
        }
    }

    /// The field lost the focus: what was being composed is cancelled.
    pub fn focus_out(&mut self) {
        let ops = self.frontend.set_focus(false);
        self.apply(ops);
        self.focused = false;
        self.pending = None;
        self.view.clear();
    }

    /// The application ended the composition by itself.
    pub fn reset(&mut self) {
        let ops = self.frontend.composition_terminated();
        self.apply(ops);
        self.view.clear();
    }

    pub fn key(&mut self, key: KeyEvent) -> Outcome {
        let mut outcome = Outcome::default();
        if key.kind == KeyKind::Down && KeyClass::of(&key) != KeyClass::Modifier {
            // Emacs may be there since the last look: first what came first.
            outcome.changed = self.check_start();
            outcome.changed |= self.view.hide_message();
        }
        if !self.frontend.test_key(&key) {
            return outcome;
        }
        let down = key.kind == KeyKind::Down;
        let done = self.frontend.key(key.clone());
        outcome.taken = done.taken;
        outcome.changed |= down;
        self.apply(done.ops);
        if down && self.frontend.mode().is_none() && self.starter.borrow().starting() {
            self.pending = Some(key);
            self.say("Emacs を起動しています…");
        }
        let asked = self.requests.borrow_mut().menu.take();
        if let Some(command) = asked {
            self.menu(&command);
            outcome.changed = true;
        }
        outcome
    }

    /// Choose candidate `index` of the list, as with its key.
    pub fn select(&mut self, index: usize) -> Outcome {
        let key = self.view.candidates.as_ref().and_then(|list| {
            let mut chars = list.keys.get(index)?.chars();
            Some(KeyEvent::text(chars.next()?.to_ascii_lowercase()))
        });
        let Some(key) = key else {
            return Outcome::default();
        };
        let outcome = self.key(key.clone());
        self.release(key);
        outcome
    }

    /// How long until [`Session::tick`] should be called, if at all.
    pub fn next_tick(&self) -> Option<Duration> {
        let now = Instant::now();
        let view = self
            .view
            .deadline()
            .map(|t| t.saturating_duration_since(now));
        let start = self.starter.borrow().starting().then_some(START_POLL);
        let job = (!self.jobs.is_empty()).then_some(JOB_POLL);
        view.into_iter().chain(start).chain(job).min()
    }

    /// Do what is due. Returns whether anything changed.
    pub fn tick(&mut self) -> bool {
        self.check_start() | self.check_jobs() | self.view.tick(Instant::now())
    }

    /// The character for the input mode.
    pub fn mode_label(&self) -> &str {
        let (label, default) = match self.frontend.mode() {
            Some(InputMode::Hiragana) => (&self.labels.hiragana, "あ"),
            Some(InputMode::Katakana) => (&self.labels.katakana, "ア"),
            Some(InputMode::Jisx0208Latin) => (&self.labels.jisx0208_latin, "Ａ"),
            Some(InputMode::Abbrev) => (&self.labels.abbrev, "a"),
            Some(InputMode::Latin) | None => (&self.labels.latin, "A"),
        };
        label.as_deref().unwrap_or(default)
    }

    /// Tell what the launcher says about the menu items it has done.
    fn check_jobs(&mut self) -> bool {
        let mut texts = Vec::new();
        self.jobs.retain(|job| match job.try_recv() {
            Ok(text) => {
                texts.push(text);
                false
            }
            Err(e) => e == TryRecvError::Empty,
        });
        texts.retain(|text| !text.is_empty());
        if texts.is_empty() {
            return false;
        }
        self.tell(&texts.join("\n"));
        true
    }

    /// If Emacs has started, type the key that asked for it.
    fn check_start(&mut self) -> bool {
        let progress = self.starter.borrow_mut().poll();
        match progress {
            Progress::Idle | Progress::Starting => false,
            Progress::Ready => {
                self.view.hide_message();
                if let Some(key) = self.pending.take()
                    && self.focused
                {
                    let ops = self.frontend.key(key.clone()).ops;
                    self.apply(ops);
                    self.release(key);
                }
                if std::mem::take(&mut self.restarting) {
                    self.tell("Emacs を再起動しました");
                }
                true
            }
            Progress::Failed => {
                let restarting = std::mem::take(&mut self.restarting);
                if self.pending.take().is_some() || restarting {
                    let log = discovery::state_dir()
                        .map(|d| d.join("emacs.log").display().to_string())
                        .unwrap_or_default();
                    self.tell(&format!("Emacs を起動できません（{log}）"));
                }
                true
            }
        }
    }

    fn release(&mut self, mut key: KeyEvent) {
        key.kind = KeyKind::Up;
        let ops = self.frontend.key(key).ops;
        self.apply(ops);
    }

    /// Say it now or, without the focus, when it is back.
    fn tell(&mut self, message: &str) {
        if self.focused {
            self.notice = None;
            self.say(message);
        } else {
            self.notice = Some(message.into());
        }
    }

    fn say(&mut self, message: &str) {
        self.apply(vec![DocOp::ShowMessage(message.into())]);
    }

    fn apply(&mut self, ops: Vec<DocOp>) {
        if let Some(settings) = self.frontend.take_settings() {
            self.labels = settings.mode_labels.unwrap_or_default();
            self.message_timeout = match settings.message_timeout_ms {
                None => Some(DEFAULT_MESSAGE_TIMEOUT),
                Some(0) => None,
                Some(ms) => Some(Duration::from_millis(ms.into())),
            };
        }
        let now = Instant::now();
        for op in ops {
            self.view.apply(op, now, self.message_timeout);
        }
        if self.frontend.mode().is_none() {
            // Nobody is left to answer to.
            self.view.candidates = None;
            self.view.minibuffer = None;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn session(launcher: &str) -> Session {
        let none = std::env::temp_dir().join("ddskk-bridge-no-such-directory/server.json");
        let mut s = Session::with_discovery(launcher.into(), Some(none));
        s.focus_in("kate");
        s
    }

    fn taken(s: &mut Session, key: KeyEvent) -> bool {
        s.key(key).taken
    }

    #[test]
    fn starting_emacs_keeps_nobody_waiting() {
        use std::os::unix::fs::PermissionsExt;
        let script = std::env::temp_dir().join(format!("ddskk-slow-{}", std::process::id()));
        std::fs::write(&script, "#!/bin/sh\nexec sleep 30\n").unwrap();
        std::fs::set_permissions(&script, PermissionsExt::from_mode(0o755)).unwrap();
        let mut s = session(script.to_str().unwrap());
        let asked = Instant::now();
        assert!(taken(&mut s, KeyEvent::ctrl('j')));
        assert!(s.view.message.as_ref().unwrap().contains("起動しています"));
        // Typing goes on meanwhile.
        assert!(!taken(&mut s, KeyEvent::text('a')));
        assert!(s.starter.borrow().starting());
        assert!(asked.elapsed() < Duration::from_secs(1));
        drop(s); // ends the script
        std::fs::remove_file(&script).unwrap();
    }

    #[test]
    fn a_failed_start_is_told_and_can_be_repeated() {
        let mut s = session("/nonexistent/ddskk-bridge-server");
        for _ in 0..2 {
            assert!(taken(&mut s, KeyEvent::ctrl('j')));
            assert!(s.view.message.is_some());
            assert!(s.next_tick().unwrap() <= START_POLL);
            assert!(s.tick());
            assert!(s.view.message.as_ref().unwrap().contains("起動できません"));
            assert!(!s.starter.borrow().starting());
        }
    }

    #[test]
    fn emacs_keeps_its_own_ddskk() {
        let mut s = session("/nonexistent/ddskk-bridge-server");
        s.focus_out();
        s.focus_in("/usr/bin/emacs-31.1");
        assert!(!taken(&mut s, KeyEvent::ctrl('j')));
        s.focus_out();
        s.focus_in("kate");
        assert!(taken(&mut s, KeyEvent::ctrl('j')));
    }
}
