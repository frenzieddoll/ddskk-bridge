//! The IME's menu (right click on the input mode in the taskbar): the
//! DLL sends one of `pipe::COMMANDS` and the launcher does the work, as
//! the user. The menu runs inside whatever application has the focus,
//! which may be sandboxed (AppContainer) and could neither restart Emacs
//! nor open the user's files.
//!
//! The DLL lets any process take the foreground (AllowSetForegroundWindow)
//! before it sends a command, so the dialogs and message boxes shown here
//! come up in front.

use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use ddskk_bridge_ipc_client::Client;
use ddskk_bridge_ipc_client::pipe;
use windows::Win32::System::Com::{COINIT_APARTMENTTHREADED, CoInitializeEx};
use windows::Win32::UI::Controls::Dialogs::{
    GetOpenFileNameW, OFN_EXPLORER, OFN_FILEMUSTEXIST, OFN_NOCHANGEDIR, OFN_PATHMUSTEXIST,
    OPENFILENAMEW,
};
use windows::Win32::UI::Shell::{SE_ERR_NOASSOC, ShellExecuteW};
use windows::Win32::UI::WindowsAndMessaging::SW_SHOWNORMAL;
use windows::core::{HSTRING, PCWSTR, PWSTR};

use crate::windows_main::{Emacs, message_box};
use crate::{merge, old_log, report};

/// Do `command` (one of `pipe::COMMANDS`).
pub fn run(emacs: &Arc<Emacs>, command: &str) {
    let result = match command {
        pipe::RESTART => emacs.restart().map(|_| ()),
        pipe::OPEN_SETTINGS => open_settings(),
        pipe::OPEN_FOLDER => user_dir().and_then(|dir| open(&dir)),
        pipe::OPEN_LOG => open_log(emacs),
        pipe::MERGE => {
            merge_chosen(emacs);
            Ok(())
        }
        pipe::VERSION => {
            message_box(&versions(emacs), false);
            Ok(())
        }
        _ => Err(format!("unknown command {command}")),
    };
    if let Err(e) = result {
        report(&emacs.config, &format!("{command}: {e}"));
        message_box(&e, true);
    }
}

/// `~/.ddskk-bridge/user`, made if missing (HOME as Emacs sees it).
fn user_dir() -> Result<PathBuf, String> {
    let home = std::env::var_os("HOME")
        .or_else(|| std::env::var_os("USERPROFILE"))
        .ok_or("cannot find the home directory")?;
    let dir = PathBuf::from(home).join(".ddskk-bridge").join("user");
    std::fs::create_dir_all(&dir).map_err(|e| format!("cannot create {}: {e}", dir.display()))?;
    Ok(dir)
}

/// Open init.el (or a plain `init` from before), first making init.el
/// from the example installed with ddskk-bridge if there is neither.
fn open_settings() -> Result<(), String> {
    let dir = user_dir()?;
    let init_el = dir.join("init.el");
    let init = dir.join("init");
    if !init_el.exists() && init.exists() {
        return open(&init);
    }
    if !init_el.exists() {
        let example = std::env::current_exe()
            .map_err(|e| e.to_string())?
            .with_file_name("doc")
            .join("user-init-example.el");
        if example.is_file() {
            std::fs::copy(&example, &init_el)
        } else {
            std::fs::File::create(&init_el).and_then(|mut f| {
                writeln!(
                    f,
                    ";;; init.el --- DDSKK settings for ddskk-bridge  -*- lexical-binding: t; -*-"
                )
                .map(|_| 0)
            })
        }
        .map_err(|e| format!("cannot create {}: {e}", init_el.display()))?;
    }
    open(&init_el)
}

/// Open emacs.log, or the one before if Emacs has not started since.
fn open_log(emacs: &Arc<Emacs>) -> Result<(), String> {
    let log = &emacs.config.log;
    if log.exists() {
        open(log)
    } else if old_log(&emacs.config).exists() {
        open(&old_log(&emacs.config))
    } else {
        Err(format!("{} does not exist yet", log.display()))
    }
}

/// Open `path` with its associated program (Explorer for a folder);
/// a file type with none (`init`, `.el` without Emacs) goes to Notepad.
fn open(path: &Path) -> Result<(), String> {
    let file = HSTRING::from(path.as_os_str());
    // SAFETY: the strings outlive the calls.
    let code = unsafe {
        ShellExecuteW(
            None,
            &HSTRING::from("open"),
            &file,
            None,
            None,
            SW_SHOWNORMAL,
        )
    };
    let code = code.0 as usize;
    if code > 32 {
        return Ok(());
    }
    if code == SE_ERR_NOASSOC as usize {
        let quoted = HSTRING::from(format!("\"{}\"", path.display()));
        // SAFETY: as above.
        let code = unsafe {
            ShellExecuteW(
                None,
                &HSTRING::from("open"),
                &HSTRING::from("notepad.exe"),
                &quoted,
                None,
                SW_SHOWNORMAL,
            )
        };
        if code.0 as usize > 32 {
            return Ok(());
        }
    }
    Err(format!("cannot open {} (error {code})", path.display()))
}

/// Ask for a dictionary file and merge it into the personal dictionary.
fn merge_chosen(emacs: &Arc<Emacs>) {
    let Some(file) = choose_file() else { return };
    let result = merge::merge_jisyo(&emacs.config, &file);
    message_box(&merge::describe(&file, &result), result.is_err());
}

/// The standard "open file" dialog; `None` if cancelled.
fn choose_file() -> Option<PathBuf> {
    // SAFETY: the dialog wants COM on this thread (a relay thread of our
    // own, which does nothing else afterwards).
    let _ = unsafe { CoInitializeEx(None, COINIT_APARTMENTTHREADED) };
    let mut buffer = vec![0u16; 32 * 1024];
    let filter: Vec<u16> = "SKK 辞書 (すべてのファイル)\0*.*\0\0"
        .encode_utf16()
        .collect();
    let title = HSTRING::from("個人辞書に取り込む辞書を選ぶ（ddskk-bridge）");
    let mut ofn = OPENFILENAMEW {
        lStructSize: size_of::<OPENFILENAMEW>() as u32,
        lpstrFilter: PCWSTR(filter.as_ptr()),
        lpstrFile: PWSTR(buffer.as_mut_ptr()),
        nMaxFile: buffer.len() as u32,
        lpstrTitle: PCWSTR(title.as_ptr()),
        Flags: OFN_EXPLORER | OFN_FILEMUSTEXIST | OFN_PATHMUSTEXIST | OFN_NOCHANGEDIR,
        ..Default::default()
    };
    // SAFETY: `ofn` points into `buffer`, `filter` and `title`, which
    // outlive the call.
    if !unsafe { GetOpenFileNameW(&mut ofn) }.as_bool() {
        return None;
    }
    let len = buffer.iter().position(|&c| c == 0).unwrap_or(buffer.len());
    Some(PathBuf::from(String::from_utf16_lossy(&buffer[..len])))
}

/// What the version dialog says.
fn versions(emacs: &Arc<Emacs>) -> String {
    let exe = std::env::current_exe().map_or_else(|_| "?".into(), |p| p.display().to_string());
    let server = match emacs.server(false, "") {
        Some(info) => Client::connect(info.addr(), &info.token, Duration::from_secs(3))
            .ok()
            .and_then(|c| c.server_name().map(str::to_owned))
            .unwrap_or_else(|| "(Emacs に問い合わせられません)".into()),
        None => "Emacs はまだ動いていません（C-j で起動します）".into(),
    };
    format!(
        "ddskk-bridge {}\n{server}\n\nランチャー: {exe}\nログ: {}",
        env!("CARGO_PKG_VERSION"),
        emacs.config.log.display()
    )
}
