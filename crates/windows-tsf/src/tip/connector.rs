//! Reaching the Emacs server from inside an application: through the
//! launcher's named pipe (`ddskk_bridge_ipc_client::pipe`), which also works
//! in sandboxed (AppContainer) applications. The launcher starts Emacs
//! when asked.

use std::time::{Duration, Instant};

use ddskk_bridge_ipc_client::{Client, pipe};

use ddskk_bridge_protocol::AppSettings;

use ddskk_bridge_frontend::Connector;

/// Deadline for each request.
const CALL_DEADLINE: Duration = Duration::from_secs(3);
/// Deadline for the launcher's own settings. It only reads a file, and
/// the focus waits for it.
const ASK_DEADLINE: Duration = Duration::from_millis(500);
/// How long the first C-j waits for Emacs to start.
const STARTUP_WAIT: Duration = Duration::from_secs(20);
/// After a failed start, keys go to the application for this long
/// instead of blocking again.
const RETRY_AFTER: Duration = Duration::from_secs(30);

pub struct ServerConnector {
    /// The pipe's name; `None` if it could not be worked out.
    name: Option<String>,
    /// This application's executable, without the directory.
    exe: String,
    failed_start: Option<Instant>,
}

impl ServerConnector {
    pub fn new(exe: String) -> Self {
        ServerConnector {
            name: pipe::default_name().ok(),
            exe,
            failed_start: None,
        }
    }
}

impl Connector for ServerConnector {
    type Link = Client;

    fn connect(&mut self, start: bool) -> Option<Client> {
        let name = self.name.as_deref()?;
        let start = start && self.failed_start.is_none_or(|t| t.elapsed() >= RETRY_AFTER);
        let deadline = if start { STARTUP_WAIT } else { CALL_DEADLINE };
        match pipe::connect(name, start, deadline) {
            Ok(Some(mut client)) => {
                if client.set_deadline(CALL_DEADLINE).is_err() {
                    return None;
                }
                self.failed_start = None;
                Some(client)
            }
            // No launcher, or no Emacs and not asked to start one.
            Ok(None) | Err(_) => {
                if start {
                    self.failed_start = Some(Instant::now());
                }
                None
            }
        }
    }

    fn app_settings(&mut self) -> Option<AppSettings> {
        pipe::app_settings(self.name.as_deref()?, &self.exe, ASK_DEADLINE)
            .ok()
            .flatten()
    }
}
