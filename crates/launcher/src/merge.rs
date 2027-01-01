//! `ddskk-bridge-server --merge-jisyo FILE`: merge an SKK dictionary (one
//! grown elsewhere, e.g. with DDSKK on Linux) into the personal
//! dictionary of the running ddskk-bridge.
//!
//! The personal dictionary lives in Emacs's memory and is written back
//! after each update, so the file cannot simply be replaced: Emacs does
//! the merge (`merge_jisyo` in the protocol) and saves. The request goes
//! over TCP with the token from the discovery file, which applications
//! in an AppContainer cannot read: they may not have Emacs read files
//! into the dictionary.
//!
//! If Emacs is not running yet, on Windows the launcher is asked through
//! its pipe to start it. On Linux one is started here just for the merge.
//! The discovery file does not tell of it, so nobody is typing in it when
//! it ends; whoever wants an Emacs meanwhile waits for the launcher's lock.

use std::path::Path;
use std::time::Duration;
#[cfg(target_os = "linux")]
use std::time::Instant;

use ddskk_bridge_ipc_client::Client;
use ddskk_bridge_ipc_client::discovery::ServerInfo;
use ddskk_bridge_protocol::{MergeResult, RequestBody};

use crate::{Config, STARTUP_TIMEOUT};

/// How long Emacs may take to merge (a whole SKK-JISYO.L takes seconds).
const MERGE_TIMEOUT: Duration = Duration::from_secs(300);
/// How long an Emacs started for the merge may take to end.
#[cfg(target_os = "linux")]
const END_LIMIT: Duration = Duration::from_secs(10);

/// Merge `file` into the personal dictionary.
pub fn merge_jisyo(config: &Config, file: &Path) -> Result<MergeResult, String> {
    let path = std::path::absolute(file).map_err(|e| format!("{}: {e}", file.display()))?;
    if !path.is_file() {
        return Err(format!("{} is not a file", path.display()));
    }
    let path = path
        .to_str()
        .ok_or_else(|| format!("{} is not valid Unicode", path.display()))?
        .to_owned();

    #[cfg(target_os = "linux")]
    {
        let emacs = Borrowed::get(config)?;
        merge_with(emacs.info(), path)
    }
    #[cfg(not(target_os = "linux"))]
    {
        #[cfg(windows)]
        ensure_emacs()?;
        let info = ServerInfo::read(&config.discovery)
            .ok_or("ddskk-bridge is not running (no Emacs server)")?;
        merge_with(&info, path)
    }
}

/// Have the Emacs of `info` merge the file at `path`.
fn merge_with(info: &ServerInfo, path: String) -> Result<MergeResult, String> {
    let mut client = Client::connect(info.addr(), &info.token, STARTUP_TIMEOUT)
        .map_err(|e| format!("cannot connect to Emacs: {e}"))?;
    client
        .set_deadline(MERGE_TIMEOUT)
        .map_err(|e| format!("cannot connect to Emacs: {e}"))?;
    let response = client
        .call(RequestBody::MergeJisyo {
            token: info.token.clone(),
            path,
        })
        .map_err(|e| e.to_string())?;
    response
        .merge
        .ok_or_else(|| "Emacs did not say what it merged".into())
}

/// An Emacs for the merge.
#[cfg(target_os = "linux")]
enum Borrowed {
    /// The one that was there.
    Theirs(ServerInfo),
    /// Ours, with the launcher's lock: until it has ended, no other may
    /// start, since each writes the personal dictionary from its memory.
    Ours(crate::Running, #[allow(dead_code)] std::fs::File),
}

#[cfg(target_os = "linux")]
impl Borrowed {
    fn get(config: &Config) -> Result<Borrowed, String> {
        let asked = Instant::now();
        loop {
            // The lock first: with it, no Emacs can appear after the look.
            let lock = crate::lock(config)?;
            if let Some(info) = ServerInfo::read_live(&config.discovery) {
                return Ok(Borrowed::Theirs(info));
            }
            if let Some(lock) = lock {
                let running = crate::launch_emacs(config, "--merge-jisyo")?;
                return Ok(Borrowed::Ours(running, lock));
            }
            // Another launcher is starting one, or waits for its end.
            if asked.elapsed() >= STARTUP_TIMEOUT {
                return Err("another ddskk-bridge-server is still starting Emacs".into());
            }
            std::thread::sleep(Duration::from_millis(100));
        }
    }

    fn info(&self) -> &ServerInfo {
        match self {
            Borrowed::Theirs(info) => info,
            Borrowed::Ours(running, _) => &running.info,
        }
    }
}

#[cfg(target_os = "linux")]
impl Drop for Borrowed {
    /// End an Emacs of ours.
    fn drop(&mut self) {
        let Borrowed::Ours(running, _) = self else {
            return;
        };
        let info = &running.info;
        let asked = Client::connect(info.addr(), &info.token, END_LIMIT).and_then(|mut client| {
            client.set_deadline(END_LIMIT)?;
            client.call(RequestBody::Shutdown {
                token: info.token.clone(),
            })
        });
        let since = Instant::now();
        while asked.is_ok() && since.elapsed() < END_LIMIT {
            if !matches!(running.child.try_wait(), Ok(None)) {
                return;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        let _ = running.child.kill();
        let _ = running.child.wait();
    }
}

/// Have the launcher start Emacs if it is not running.
#[cfg(windows)]
fn ensure_emacs() -> Result<(), String> {
    use ddskk_bridge_ipc_client::pipe;
    let name = pipe::default_name().map_err(|e| format!("cannot name the pipe: {e}"))?;
    match pipe::connect(&name, true, STARTUP_TIMEOUT) {
        Ok(Some(_)) => Ok(()),
        Ok(None) => Err("ddskk-bridge-server is not running (sign out and in, or start it)".into()),
        Err(e) => Err(format!("cannot start Emacs: {e}")),
    }
}

/// What to tell the user after a merge.
pub fn describe(file: &Path, result: &Result<MergeResult, String>) -> String {
    match result {
        Ok(r) => {
            let mut text = format!(
                "{} を個人辞書に取り込みました。\n新しい見出し: {}\n新しい候補: {}",
                file.display(),
                r.entries,
                r.candidates
            );
            if let Some(backup) = &r.backup {
                // Emacs writes c:/Users/...
                let backup = if cfg!(windows) {
                    backup.replace('/', "\\")
                } else {
                    backup.clone()
                };
                text.push_str(&format!("\n取り込む前の個人辞書: {backup}"));
            }
            text
        }
        Err(e) => format!("{} を取り込めませんでした。\n{e}", file.display()),
    }
}
