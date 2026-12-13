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
//! On Windows the launcher's pipe is asked first to start Emacs if it is
//! not running yet.

use std::path::Path;
use std::time::Duration;

use ddskk_bridge_ipc_client::Client;
use ddskk_bridge_ipc_client::discovery::ServerInfo;
use ddskk_bridge_protocol::{MergeResult, RequestBody};

use crate::{Config, STARTUP_TIMEOUT};

/// How long Emacs may take to merge (a whole SKK-JISYO.L takes seconds).
const MERGE_TIMEOUT: Duration = Duration::from_secs(300);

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

    #[cfg(windows)]
    ensure_emacs()?;

    let info = ServerInfo::read(&config.discovery)
        .ok_or("ddskk-bridge is not running (no Emacs server)")?;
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
