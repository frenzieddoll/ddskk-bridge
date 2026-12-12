//! Finding and starting the Emacs server from inside an application.

use std::path::PathBuf;
use std::time::{Duration, Instant};

use ddskk_ime_ipc_client::Client;
use ddskk_ime_ipc_client::discovery::{self, ServerInfo};
use windows::Win32::Foundation::{CloseHandle, STILL_ACTIVE};
use windows::Win32::System::Threading::{
    EVENT_MODIFY_STATE, GetExitCodeProcess, OpenEventW, OpenProcess,
    PROCESS_QUERY_LIMITED_INFORMATION, SetEvent,
};
use windows::core::w;

use crate::frontend::Connector;

/// Deadline for connecting and for each request.
const CALL_DEADLINE: Duration = Duration::from_secs(3);
/// How long the first C-j waits for Emacs to start.
const STARTUP_WAIT: Duration = Duration::from_secs(20);
/// After a failed start, keys go to the application for this long
/// instead of blocking again.
const RETRY_AFTER: Duration = Duration::from_secs(30);

pub struct ServerConnector {
    path: Option<PathBuf>,
    failed_start: Option<Instant>,
}

impl ServerConnector {
    pub fn new() -> Self {
        ServerConnector {
            path: discovery::default_path(),
            failed_start: None,
        }
    }

    /// Connect if the discovery file names a live server.
    fn try_connect(&self) -> Option<Client> {
        let info = ServerInfo::read(self.path.as_deref()?)?;
        // A stale file would make us wait seconds for a refused
        // connection; check the process first.
        if !process_alive(info.pid) {
            return None;
        }
        Client::connect(info.addr(), &info.token, CALL_DEADLINE).ok()
    }
}

impl Connector for ServerConnector {
    type Link = Client;

    fn connect(&mut self, start: bool) -> Option<Client> {
        if let Some(client) = self.try_connect() {
            self.failed_start = None;
            return Some(client);
        }
        if !start || self.failed_start.is_some_and(|t| t.elapsed() < RETRY_AFTER) {
            return None;
        }
        if request_start() {
            let begin = Instant::now();
            while begin.elapsed() < STARTUP_WAIT {
                std::thread::sleep(Duration::from_millis(50));
                if let Some(client) = self.try_connect() {
                    self.failed_start = None;
                    return Some(client);
                }
            }
        }
        self.failed_start = Some(Instant::now());
        None
    }
}

/// Ask the launcher to start Emacs. False if no launcher is running.
fn request_start() -> bool {
    // SAFETY: plain Win32 calls; the handle is closed before returning.
    unsafe {
        let Ok(event) = OpenEventW(EVENT_MODIFY_STATE, false, w!("Local\\ddskk-ime-start")) else {
            return false;
        };
        let ok = SetEvent(event).is_ok();
        let _ = CloseHandle(event);
        ok
    }
}

fn process_alive(pid: u32) -> bool {
    // SAFETY: plain Win32 calls; the handle is closed before returning.
    unsafe {
        let Ok(process) = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid) else {
            return false;
        };
        let mut code = 0u32;
        let alive = GetExitCodeProcess(process, &mut code).is_ok() && code == STILL_ACTIVE.0 as u32;
        let _ = CloseHandle(process);
        alive
    }
}
