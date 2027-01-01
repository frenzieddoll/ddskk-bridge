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

use ddskk_bridge_frontend::{Connector, Link, LinkError};
use ddskk_bridge_ipc_client::Client;
use ddskk_bridge_ipc_client::discovery::ServerInfo;
use ddskk_bridge_ipc_client::settings::Saved;
use ddskk_bridge_protocol::{AppSettings, RequestBody, Response, paste_request};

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
/// How long an Emacs asked to end may take, saving the dictionary.
const END_LIMIT: Duration = Duration::from_secs(10);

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
    /// The process of the Emacs that is to end before a new one starts.
    replacing: Option<u32>,
}

/// Send `signal` to `pid`.
fn signal(pid: u32, signal: i32) {
    unsafe extern "C" {
        fn kill(pid: i32, signal: i32) -> i32;
    }
    if let Ok(pid @ 1..) = i32::try_from(pid) {
        // SAFETY: no memory is involved.
        unsafe { kill(pid, signal) };
    }
}

const SIGKILL: i32 = 9;
const SIGTERM: i32 = 15;

/// Ask the Emacs of `info` to save the dictionary and end.
fn shut_down(info: &ServerInfo) -> bool {
    Client::connect(info.addr(), &info.token, CONNECT_DEADLINE)
        .and_then(|mut client| {
            client.set_deadline(CALL_DEADLINE)?;
            client.call(RequestBody::Shutdown {
                token: info.token.clone(),
            })
        })
        .is_ok()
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
            replacing: None,
        }
    }

    fn any_server(&self) -> Option<ServerInfo> {
        ServerInfo::read_live(self.discovery.as_deref()?)
    }

    /// The Emacs to talk to: not one that is about to end.
    fn server(&self) -> Option<ServerInfo> {
        self.any_server()
            .filter(|info| Some(info.pid) != self.replacing)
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

    /// Have Emacs end and start a new one; `poll` tells how it goes, as
    /// after `start`. Without an Emacs, only start one.
    pub fn restart(&mut self) {
        if self.starting() {
            return;
        }
        let Some(info) = self.server() else {
            self.start();
            return;
        };
        if !shut_down(&info) {
            // It hangs, perhaps the reason for the restart.
            signal(info.pid, SIGTERM);
        }
        self.replacing = Some(info.pid);
        self.since = Some(Instant::now());
    }

    /// Whether the Emacs to be replaced is still there. Its launcher must
    /// end too: it holds the lock that keeps others from starting.
    fn old_remains(&mut self, pid: u32, since: Instant) -> bool {
        self.reap();
        let emacs = self.any_server().is_some_and(|info| info.pid == pid);
        if emacs && since.elapsed() >= END_LIMIT {
            signal(pid, SIGKILL);
        }
        emacs || self.child.is_some()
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
        if let Some(pid) = self.replacing {
            if since.elapsed() >= STARTUP_LIMIT {
                self.replacing = None;
                self.since = None;
                return Progress::Failed;
            }
            if !self.old_remains(pid, since) {
                self.replacing = None;
                self.since = Some(Instant::now());
                self.run_launcher();
            }
            return Progress::Starting;
        }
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
        if server.is_some_and(|info| shut_down(&info)) || self.replacing.is_some() {
            // The launcher sees Emacs end and follows.
        } else if self.since.is_some() {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

/// What Emacs asks of this side in its replies.
#[derive(Default)]
pub struct Requests {
    /// Reads the clipboard.
    pub clipboard: Option<Box<dyn Fn() -> String>>,
    /// An item of the menu to do, from a command typed as a word.
    pub menu: Option<String>,
}

/// A connection that answers what Emacs asks for in a reply.
pub struct ServerLink {
    client: Client,
    requests: Rc<RefCell<Requests>>,
}

impl Link for ServerLink {
    fn call(&mut self, body: RequestBody) -> Result<Response, LinkError> {
        let mut reply = Link::call(&mut self.client, body)?;
        if reply.paste {
            let text = match &self.requests.borrow().clipboard {
                Some(read) => read(),
                None => String::new(),
            };
            if let Some(paste) = paste_request(&reply, &text) {
                reply = Link::call(&mut self.client, paste.body)?;
            }
        }
        if let Some(command) = reply.menu.take() {
            self.requests.borrow_mut().menu = Some(command);
        }
        Ok(reply)
    }
}

pub struct ServerConnector {
    starter: Rc<RefCell<Starter>>,
    requests: Rc<RefCell<Requests>>,
    /// The file with the settings; see [`Saved`].
    settings: Option<PathBuf>,
    /// When which process did not answer.
    unanswered: Option<(Instant, u32)>,
}

impl ServerConnector {
    pub fn new(
        starter: Rc<RefCell<Starter>>,
        requests: Rc<RefCell<Requests>>,
        settings: Option<PathBuf>,
    ) -> Self {
        ServerConnector {
            starter,
            requests,
            settings,
            unanswered: None,
        }
    }
}

impl Connector for ServerConnector {
    type Link = ServerLink;

    /// Never waits for Emacs to start: with `start` and no server, this
    /// has one started and returns `None`.
    fn connect(&mut self, start: bool) -> Option<ServerLink> {
        let server = self.starter.borrow().server();
        if let Some(info) = server {
            if self
                .unanswered
                .is_some_and(|(t, pid)| pid == info.pid && t.elapsed() < RETRY_AFTER)
            {
                return None;
            }
            self.unanswered = None;
            let asked = Instant::now();
            let client = Client::connect(info.addr(), &info.token, CONNECT_DEADLINE)
                .and_then(|mut c| c.set_deadline(CALL_DEADLINE).map(|()| c));
            match client {
                Ok(client) => {
                    return Some(ServerLink {
                        client,
                        requests: Rc::clone(&self.requests),
                    });
                }
                Err(_) if asked.elapsed() >= CONNECT_DEADLINE => {
                    self.unanswered = Some((Instant::now(), info.pid));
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

    /// The settings from the last time Emacs ran. Not whether the
    /// application goes without the IME: the frontend asks here only once
    /// in a while, but the application may be another with each focus. The
    /// session knows.
    fn app_settings(&mut self) -> Option<AppSettings> {
        let saved = Saved::load(self.settings.as_deref()?)?;
        Some(AppSettings {
            disabled: None,
            ..saved.for_application("")
        })
    }
}
