//! The IME's menu on Linux. The fcitx5 addon runs `ddskk-bridge-server
//! --command COMMAND` for what may take long or opens windows, and shows
//! the text it prints. It restarts Emacs itself.

use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

use ddskk_bridge_ipc_client::Client;
use ddskk_bridge_ipc_client::discovery::ServerInfo;

use crate::{Config, first_settings, merge, old_log};

/// How long to wait for an error from xdg-open. Without a desktop it
/// stays until the program it opened ends.
const OPEN_LIMIT: Duration = Duration::from_secs(5);

/// Do `command`; returns what to tell the user, if anything.
pub fn run(config: &Config, command: &str) -> Result<String, String> {
    match command {
        "open-settings" => open(&settings_file(config)?),
        "open-folder" => open(&first_settings::user_dir()?),
        "open-log" => open(&log_file(config)?),
        "merge" => merge_chosen(config),
        "version" => Ok(versions(config)),
        "restart" => Err("再起動は fcitx5 のメニューか /@restart でできます".into()),
        _ => Err(format!("unknown command {command:?}")),
    }
}

/// init.el (or a plain `init` from before), made if there is neither.
fn settings_file(config: &Config) -> Result<PathBuf, String> {
    let dir = first_settings::user_dir()?;
    let init_el = dir.join("init.el");
    let init = dir.join("init");
    if !init_el.exists() && init.exists() {
        return Ok(init);
    }
    first_settings::make(&init_el, &config.lisp_dir)?;
    Ok(init_el)
}

/// emacs.log, or the one before if Emacs has not started since.
fn log_file(config: &Config) -> Result<PathBuf, String> {
    [config.log.clone(), old_log(config)]
        .into_iter()
        .find(|log| log.exists())
        .ok_or_else(|| format!("{} はまだありません", config.log.display()))
}

/// Open `path` with the desktop's program for it.
fn open(path: &Path) -> Result<String, String> {
    let failed = |why: String| format!("{} を開けません（{why}）", path.display());
    // Nothing of ours to write to: whoever reads our output waits until
    // the program that was opened ends.
    let mut child = Command::new("xdg-open")
        .arg(path)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| failed(format!("xdg-open: {e}")))?;
    let asked = Instant::now();
    while asked.elapsed() < OPEN_LIMIT {
        match child.try_wait() {
            Ok(Some(status)) if status.success() => return Ok(String::new()),
            Ok(Some(status)) => return Err(failed(format!("xdg-open: {status}"))),
            Ok(None) => thread::sleep(Duration::from_millis(50)),
            Err(e) => return Err(failed(format!("xdg-open: {e}"))),
        }
    }
    Ok(String::new())
}

/// Ask for a dictionary file and merge it into the personal dictionary.
fn merge_chosen(config: &Config) -> Result<String, String> {
    let Some(file) = choose_file()? else {
        return Ok(String::new());
    };
    let result = merge::merge_jisyo(config, &file);
    let text = merge::describe(&file, &result);
    result.map(|_| text.clone()).map_err(|_| text)
}

/// The file chosen in a dialog; `None` if cancelled.
fn choose_file() -> Result<Option<PathBuf>, String> {
    const TITLE: &str = "個人辞書に取り込む辞書を選ぶ（ddskk-bridge）";
    let home = std::env::var("HOME").unwrap_or_else(|_| "/".into());
    let dialogs: [(&str, Vec<&str>); 2] = [
        (
            "kdialog",
            vec!["--title", TITLE, "--getopenfilename", &home],
        ),
        ("zenity", vec!["--file-selection", "--title", TITLE]),
    ];
    for (program, args) in dialogs {
        let Ok(out) = Command::new(program).args(args).output() else {
            continue; // not installed
        };
        let chosen = String::from_utf8_lossy(&out.stdout);
        let chosen = chosen.trim_end_matches('\n');
        return match out.status.code() {
            Some(0) if !chosen.is_empty() => Ok(Some(chosen.into())),
            Some(0 | 1) => Ok(None),
            _ => Err(format!(
                "{program}: {}",
                String::from_utf8_lossy(&out.stderr).trim()
            )),
        };
    }
    Err(
        "ファイルを選ぶ画面を出すには kdialog か zenity が要ります。\n\
         端末から ddskk-bridge-server --merge-jisyo FILE でも取り込めます"
            .into(),
    )
}

fn versions(config: &Config) -> String {
    let server = match ServerInfo::read_live(&config.discovery) {
        Some(info) => Client::connect(info.addr(), &info.token, Duration::from_secs(3))
            .ok()
            .and_then(|c| c.server_name().map(str::to_owned))
            .unwrap_or_else(|| "(Emacs に問い合わせられません)".into()),
        None => "Emacs はまだ動いていません（C-j で起動します）".into(),
    };
    format!(
        "ddskk-bridge {}\n{server}\nログ: {}",
        env!("CARGO_PKG_VERSION"),
        config.log.display()
    )
}
