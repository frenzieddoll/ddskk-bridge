//! Reaching the Emacs server from fcitx5.
//!
//! fcitx5 runs outside the applications and their sandboxes, so it talks
//! to Emacs directly (the discovery file has the port and the token)
//! instead of through a launcher's pipe as on Windows.
//!
//! It starts Emacs through the launcher, `ddskk-bridge-server
//! --foreground`, and does not wait: [`Starter::poll`] looks for the
//! discovery file, which the launcher writes once DDSKK is ready.

use std::cell::RefCell;
use std::os::unix::process::CommandExt;
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::rc::Rc;
use std::time::{Duration, Instant};

use ddskk_bridge_frontend::Connector;
use ddskk_bridge_ipc_client::Client;
use ddskk_bridge_ipc_client::discovery::ServerInfo;
use ddskk_bridge_protocol::{AppSettings, RequestBody};

/// Deadline for each request.
const CALL_DEADLINE: Duration = Duration::from_secs(3);
/// Deadline for connecting: a server that is there answers at once.
const CONNECT_DEADLINE: Duration = Duration::from_secs(1);
/// How long Emacs may take to start; a little longer than the launcher
/// gives it, so that its error is seen first.
const STARTUP_LIMIT: Duration = Duration::from_secs(65);
/// How long to leave another launcher before trying again ourselves.
const LAUNCHER_RETRY: Duration = Duration::from_millis(500);
/// After a server that did not answer, leave it alone for this long
/// instead of having every application wait again.
const RETRY_AFTER: Duration = Duration::from_secs(30);

/// How a start of Emacs is going.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Progress {
    /// None was asked for.
    Idle,
    Starting,
    Ready,
    Failed,
}

/// Starts Emacs and remembers how that went.
pub struct Starter {
    launcher: PathBuf,
    discovery: Option<PathBuf>,
    /// The launcher started here, until it has been waited for.
    child: Option<Child>,
    since: Option<Instant>,
    /// The launcher could not even be run.
    no_launcher: bool,
    /// When to run the launcher again; see `poll`.
    again: Option<Instant>,
}

impl Starter {
    pub fn new(launcher: PathBuf, discovery: Option<PathBuf>) -> Self {
        Starter {
            launcher,
            discovery,
            child: None,
            since: None,
            no_launcher: false,
            again: None,
        }
    }

    fn server(&self) -> Option<ServerInfo> {
        ServerInfo::read_live(self.discovery.as_deref()?)
    }

    pub fn starting(&self) -> bool {
        self.since.is_some()
    }

    /// Start Emacs unless that is already under way.
    fn start(&mut self) {
        if self.starting() {
            return;
        }
        self.reap();
        self.since = Some(Instant::now());
        self.run_launcher();
    }

    fn run_launcher(&mut self) {
        self.again = None;
        // A group of its own: signals for fcitx5's terminal are not for it.
        self.child = Command::new(&self.launcher)
            .arg("--foreground")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .process_group(0)
            .spawn()
            .ok();
        self.no_launcher = self.child.is_none();
    }

    /// Look how the start is going. Each start ends with one `Ready` or
    /// `Failed`.
    pub fn poll(&mut self) -> Progress {
        let Some(since) = self.since else {
            return Progress::Idle;
        };
        if self.server().is_some() {
            self.since = None;
            return Progress::Ready;
        }
        let ended = self.reap();
        if self.no_launcher || ended == Some(false) || since.elapsed() >= STARTUP_LIMIT {
            self.since = None;
            return Progress::Failed;
        }
        if ended == Some(true) {
            // Another launcher was there. It may be starting Emacs, or
            // just ending after its Emacs died.
            self.again = Some(Instant::now() + LAUNCHER_RETRY);
        } else if self.again.is_some_and(|t| t <= Instant::now()) {
            self.run_launcher();
        }
        Progress::Starting
    }

    /// Whether the launcher has ended, and then whether it succeeded.
    fn reap(&mut self) -> Option<bool> {
        let status = self.child.as_mut()?.try_wait().ok()??;
        self.child = None;
        Some(status.success())
    }
}

impl Drop for Starter {
    /// The Emacs started here ends with fcitx5, saving the personal
    /// dictionary. One that was there before is someone else's.
    fn drop(&mut self) {
        self.reap();
        let server = self.server();
        let Some(child) = self.child.as_mut() else {
            return;
        };
        if let Some(info) = server
            && let Ok(mut client) = Client::connect(info.addr(), &info.token, CONNECT_DEADLINE)
        {
            // The launcher sees Emacs end and follows.
            let _ = client.call(RequestBody::Shutdown {
                token: info.token.clone(),
            });
        } else if self.since.is_some() {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

pub struct ServerConnector {
    starter: Rc<RefCell<Starter>>,
    unanswered: Option<Instant>,
}

impl ServerConnector {
    pub fn new(starter: Rc<RefCell<Starter>>) -> Self {
        ServerConnector {
            starter,
            unanswered: None,
        }
    }
}

impl Connector for ServerConnector {
    type Link = Client;

    /// Never waits for Emacs to start: with `start` and no server, this
    /// has one started and returns `None`.
    fn connect(&mut self, start: bool) -> Option<Client> {
        if self.unanswered.is_some_and(|t| t.elapsed() < RETRY_AFTER) {
            return None;
        }
        self.unanswered = None;
        let server = self.starter.borrow().server();
        if let Some(info) = server {
            let asked = Instant::now();
            let client = Client::connect(info.addr(), &info.token, CONNECT_DEADLINE)
                .and_then(|mut c| c.set_deadline(CALL_DEADLINE).map(|()| c));
            match client {
                Ok(client) => return Some(client),
                Err(_) if asked.elapsed() >= CONNECT_DEADLINE => {
                    self.unanswered = Some(Instant::now());
                    return None;
                }
                // Refused at once: nobody is there.
                Err(_) => {}
            }
        }
        if start {
            self.starter.borrow_mut().start();
        }
        None
    }

    /// Nobody remembers the settings while Emacs is not running (yet).
    fn app_settings(&mut self) -> Option<AppSettings> {
        None
    }
}
