//! `ddskk-bridge-server`: starts the ddskk-bridge Emacs server for the current
//! user, on demand, and tells frontends how to reach it.
//!
//! On Windows it runs from logon without a window, one per user and
//! session, and serves the named pipe the TSF DLL connects to (see
//! `ddskk_bridge_ipc_client::pipe`). When the user first turns Japanese
//! input on, the DLL asks it through the pipe to start Emacs; the
//! launcher authenticates to Emacs and relays the protocol, so that
//! sandboxed (AppContainer) applications can use the IME too. It also
//! writes the discovery file (`ddskk_bridge_ipc_client::discovery`) for
//! other tools. Emacs runs in a job object that is closed with the
//! launcher, so the two always exit together.
//!
//! Emacs is started by the launcher rather than by the DLL because the
//! DLL runs inside applications: a process started from a packaged app
//! (such as Notepad on Windows 11) would stay in that app's package, with
//! its own view of AppData.
//!
//! On Linux the fcitx5 addon (crates/fcitx5) starts it with
//! `--foreground` when it is needed and talks to Emacs directly, as found
//! in the discovery file.
//!
//! ```text
//! ddskk-bridge-server               # Windows: wait for requests (default)
//! ddskk-bridge-server --foreground  # start Emacs now (tests; elsewhere: exit when it exits)
//! ddskk-bridge-server --merge-jisyo FILE  # merge FILE into the personal dictionary
//! ddskk-bridge-server --command COMMAND   # do an item of the IME's menu
//! ```
//!
//! `--merge-jisyo` (see `merge`) prints its result when its standard
//! output is redirected, and otherwise shows it in a message box (the
//! launcher has no console). So does `--command` when it fails: it hands
//! COMMAND (one of `pipe::COMMANDS`) to the running launcher, as the
//! menu does, and returns once it is taken. Emacs runs it for the
//! commands typed as dictionary words (lisp/ddskk-bridge-commands.el).
//! On Linux the addon runs it and shows what it prints (see `desktop`).
//!
//! Settings (environment variables):
//! - `DDSKK_BRIDGE_EMACS`: Emacs executable. Default: the Emacs installed
//!   with ddskk-bridge (`emacs\bin\emacs.exe` next to this executable), or
//!   else `emacs` on PATH.
//! - `DDSKK_BRIDGE_LISP`: directory with ddskk-bridge-init.el and
//!   ddskk-server.el (default: `lisp` next to this executable).
//! - `DDSKK_BRIDGE_PIPE`: the pipe name (tests run their own launcher).
//! - `HOME` is set to the user profile for Emacs if it is not set, so that
//!   `~/.ddskk-bridge` means the same directory as in the tests.
//!
//! With neither variable set, Emacs starts from `emacs\ddskk-bridge.pdmp`
//! if the installer made it (lisp/ddskk-bridge-dump.el): DDSKK and the
//! dictionaries are in it already. If Emacs does not start from it, it is
//! started again without it.
//!
//! Emacs's messages go to `emacs.log` next to the discovery file,
//! started anew (after a heading line: time, version, why) each time
//! Emacs starts; the previous one is kept as `emacs.log.old`. What the
//! user types is never written there.

#![cfg_attr(windows, windows_subsystem = "windows")]

use std::fs::File;
use std::io::{BufReader, Write};
use std::path::PathBuf;
use std::process::{Child, Command, ExitCode, Stdio};
use std::sync::mpsc;
use std::thread;
use std::time::Duration;

use ddskk_bridge_ipc_client::discovery::{self, ServerInfo};

const STARTUP_TIMEOUT: Duration = Duration::from_secs(60);

#[cfg(windows)]
mod clipboard;
#[cfg(not(windows))]
mod desktop;
mod first_settings;
#[cfg(windows)]
mod menu;
mod merge;
#[cfg(windows)]
mod windows_main;

/// Where things are, resolved once at startup.
struct Config {
    emacs: String,
    lisp_dir: PathBuf,
    /// The pdmp to start Emacs from, if it is there.
    dump: Option<PathBuf>,
    discovery: PathBuf,
    log: PathBuf,
}

impl Config {
    fn resolve() -> Result<Config, String> {
        let exe =
            std::env::current_exe().map_err(|e| format!("cannot find this executable: {e}"))?;
        // Only for the installed Emacs and Lisp: a pdmp holds that Lisp and
        // works only with the emacs.exe that made it.
        let dump = (std::env::var_os("DDSKK_BRIDGE_EMACS").is_none()
            && std::env::var_os("DDSKK_BRIDGE_LISP").is_none())
        .then(|| exe.with_file_name("emacs").join("ddskk-bridge.pdmp"));
        let emacs = match std::env::var("DDSKK_BRIDGE_EMACS") {
            Ok(emacs) => emacs,
            Err(_) => {
                let bundled = exe.with_file_name("emacs").join("bin").join("emacs.exe");
                if bundled.is_file() {
                    bundled.to_string_lossy().into_owned()
                } else {
                    "emacs".into()
                }
            }
        };
        let lisp_dir = match std::env::var_os("DDSKK_BRIDGE_LISP") {
            Some(dir) => PathBuf::from(dir),
            None => exe.with_file_name("lisp"),
        };
        let state = discovery::state_dir().ok_or("cannot find the state directory")?;
        Ok(Config {
            emacs,
            lisp_dir,
            dump,
            discovery: state.join("server.json"),
            log: state.join("emacs.log"),
        })
    }
}

fn random_token() -> Result<String, String> {
    let mut bytes = [0u8; 32];
    getrandom::fill(&mut bytes).map_err(|e| format!("cannot generate token: {e}"))?;
    Ok(bytes.iter().map(|b| format!("{b:02x}")).collect())
}

/// A running Emacs server and what the discovery file says about it.
struct Running {
    child: Child,
    info: ServerInfo,
}

/// Start Emacs for everyone: wait for its port and write the discovery
/// file. `reason` (why it starts) goes into the log's heading.
fn start_emacs(config: &Config, reason: &str) -> Result<Running, String> {
    let mut running = launch_emacs(config, reason)?;
    if let Err(e) = running.info.write(&config.discovery) {
        let _ = running.child.kill();
        let _ = running.child.wait();
        return Err(format!("cannot write {}: {e}", config.discovery.display()));
    }
    Ok(running)
}

/// Start Emacs and wait for its port. Nobody else finds it yet.
fn launch_emacs(config: &Config, reason: &str) -> Result<Running, String> {
    if let Some(dir) = config.log.parent() {
        std::fs::create_dir_all(dir).map_err(|e| format!("cannot create {dir:?}: {e}"))?;
    }
    // Keep the log of the Emacs before (it may tell why that one ended).
    let _ = std::fs::rename(&config.log, old_log(config));
    if let Ok(mut log) = File::create(&config.log) {
        let _ = writeln!(
            log,
            "ddskk-bridge-server {}: starting Emacs ({reason}) at {}",
            env!("CARGO_PKG_VERSION"),
            now()
        );
    }
    // Before Emacs starts: it reads init.el and makes the dictionary that
    // tells a new user from others.
    if let Err(e) = first_settings::user_dir()
        .and_then(|user| first_settings::make_for_new_user(&user, &config.lisp_dir))
    {
        report(config, &e);
    }
    let dump = config.dump.as_deref().filter(|dump| dump.is_file());
    if let Some(dump) = dump {
        match spawn_emacs(config, Some(dump)) {
            Ok(running) => return Ok(running),
            Err(e) => {
                // An old or broken pdmp: the Emacs without it still works.
                if let Ok(mut log) = File::options().append(true).open(&config.log) {
                    let _ = writeln!(
                        log,
                        "ddskk-bridge-server: {e}; starting Emacs without {}",
                        dump.display()
                    );
                }
            }
        }
    }
    spawn_emacs(config, None)
}

/// Start Emacs (from `dump` if given) and wait for its port.
fn spawn_emacs(config: &Config, dump: Option<&std::path::Path>) -> Result<Running, String> {
    let token = random_token()?;
    let mut command = Command::new(&config.emacs);
    command
        .args(discovery::emacs_args(&config.lisp_dir, dump))
        .env("DDSKK_BRIDGE_TOKEN", &token)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped());
    if std::env::var_os("HOME").is_none()
        && let Some(profile) = std::env::var_os("USERPROFILE")
    {
        command.env("HOME", profile);
    }
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        command.creation_flags(CREATE_NO_WINDOW);
    }
    let mut child = command
        .spawn()
        .map_err(|e| format!("cannot start {}: {e}", config.emacs))?;

    // Emacs reports the port on stderr; the rest goes to the log. Keep
    // reading so that Emacs never blocks on a full pipe.
    let stderr = child.stderr.take().expect("stderr is piped");
    let mut log = File::options().append(true).open(&config.log).ok();
    let (tx, rx) = mpsc::channel();
    thread::spawn(move || {
        let mut sent = false;
        for line in discovery::lossy_lines(BufReader::new(stderr)) {
            if !sent && let Some(port) = line.strip_prefix("DDSKK-BRIDGE-PORT ") {
                let _ = tx.send(port.trim().parse::<u16>().ok());
                sent = true;
            } else if let Some(log) = log.as_mut()
                && !line.trim().is_empty()
            {
                let _ = writeln!(log, "{line}");
            }
        }
    });
    let port = match rx.recv_timeout(STARTUP_TIMEOUT) {
        Ok(Some(port)) => port,
        Ok(None) => {
            let _ = child.kill();
            return Err("Emacs printed an invalid port".into());
        }
        Err(_) => {
            let _ = child.kill();
            let _ = child.wait();
            return Err(format!(
                "Emacs did not start the server; see {}",
                config.log.display()
            ));
        }
    };
    let info = ServerInfo {
        port,
        token,
        pid: child.id(),
    };
    #[cfg(target_os = "linux")]
    warm_up(config, &info);
    Ok(Running { child, info })
}

/// Have Emacs start DDSKK before anyone finds the server. The fcitx5
/// addon serves every application from one thread, so its first request
/// must not wait for that. What is wrong with the settings goes to the
/// log, and with the settings themselves to the file the addon reads.
#[cfg(target_os = "linux")]
fn warm_up(config: &Config, info: &ServerInfo) {
    use ddskk_bridge_ipc_client::{Client, settings::Saved};
    use ddskk_bridge_protocol::RequestBody;
    let status = Client::connect(info.addr(), &info.token, STARTUP_TIMEOUT).and_then(|mut c| {
        c.call(RequestBody::Config {
            token: info.token.clone(),
        })
    });
    match status {
        Ok(reply) => {
            let status = reply.config.unwrap_or_default();
            if let Some(saved) = Saved::from_config(&status)
                && let Some(file) = Saved::default_file()
                && let Err(e) = saved.save(&file)
            {
                report(config, &format!("cannot save the settings: {e}"));
            }
            for error in status.errors {
                report(config, &error);
            }
        }
        // The server is there; the first key tries again.
        Err(e) => report(config, &format!("cannot start DDSKK: {e}")),
    }
}

/// The lock that keeps a second launcher from starting another Emacs,
/// held until this process ends. `None`: another launcher has it.
#[cfg(target_os = "linux")]
fn lock(config: &Config) -> Result<Option<File>, String> {
    let path = config.discovery.with_file_name("launcher.lock");
    let describe = |e: std::io::Error| format!("cannot lock {}: {e}", path.display());
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir).map_err(describe)?;
    }
    let file = File::create(&path).map_err(describe)?;
    match file.try_lock() {
        Ok(()) => Ok(Some(file)),
        Err(std::fs::TryLockError::WouldBlock) => Ok(None),
        Err(std::fs::TryLockError::Error(e)) => Err(describe(e)),
    }
}

/// Wait for Emacs to exit, then remove its discovery file. (On Windows
/// the launcher's watcher does this under its lock.)
#[cfg(not(windows))]
fn wait_for_exit(config: &Config, mut running: Running) {
    let _ = running.child.wait();
    let _ = running.info.remove_if_current(&config.discovery);
}

/// The previous Emacs's log.
fn old_log(config: &Config) -> PathBuf {
    config.log.with_file_name("emacs.log.old")
}

/// The local time, for the log.
fn now() -> String {
    #[cfg(windows)]
    {
        windows_main::local_time()
    }
    #[cfg(not(windows))]
    {
        let secs = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_secs());
        format!("unix time {secs}")
    }
}

/// Append a launcher message to the log (there is no console).
fn report(config: &Config, message: &str) {
    if let Ok(mut log) = File::options().create(true).append(true).open(&config.log) {
        let _ = writeln!(log, "ddskk-bridge-server: {message}");
    }
    eprintln!("ddskk-bridge-server: {message}");
}

/// Show `text` to the user: on standard output if there is one (it was
/// redirected), else in a message box on Windows.
fn tell_user(text: &str, error: bool) {
    #[cfg(windows)]
    if !windows_main::has_stdout() {
        windows_main::message_box(text, error);
        return;
    }
    if error {
        eprintln!("{text}");
    } else {
        println!("{text}");
    }
}

/// Hand `command`, an item of the IME's menu, to the running launcher.
/// On Linux, where the fcitx5 addon runs this, do it here.
#[cfg_attr(windows, allow(unused_variables))]
fn run_command(config: &Config, command: &str) -> ExitCode {
    #[cfg(windows)]
    {
        use ddskk_bridge_ipc_client::pipe;
        if !pipe::COMMANDS.contains(&command) {
            tell_user(
                &format!(
                    "unknown command {command:?} (one of: {})",
                    pipe::COMMANDS.join(", ")
                ),
                true,
            );
            return ExitCode::FAILURE;
        }
        let sent = pipe::default_name()
            .and_then(|name| pipe::command(&name, command, std::time::Duration::from_secs(5)));
        match sent {
            Ok(()) => ExitCode::SUCCESS,
            Err(e) => {
                tell_user(&format!("{command}: {e}"), true);
                ExitCode::FAILURE
            }
        }
    }
    #[cfg(not(windows))]
    {
        match desktop::run(config, command) {
            Ok(text) => {
                if !text.is_empty() {
                    tell_user(&text, false);
                }
                ExitCode::SUCCESS
            }
            Err(e) => {
                tell_user(&e, true);
                ExitCode::FAILURE
            }
        }
    }
}

fn main() -> ExitCode {
    let config = match Config::resolve() {
        Ok(config) => config,
        Err(e) => {
            eprintln!("ddskk-bridge-server: {e}");
            return ExitCode::FAILURE;
        }
    };
    let args: Vec<String> = std::env::args().skip(1).collect();
    let foreground = match args.iter().map(String::as_str).collect::<Vec<_>>()[..] {
        [] => false,
        ["--foreground"] => true,
        ["--merge-jisyo", file] => {
            let file = std::path::Path::new(file);
            let result = merge::merge_jisyo(&config, file);
            tell_user(&merge::describe(file, &result), result.is_err());
            return if result.is_ok() {
                ExitCode::SUCCESS
            } else {
                ExitCode::FAILURE
            };
        }
        ["--command", command] => return run_command(&config, command),
        _ => {
            tell_user(
                &format!(
                    "usage: ddskk-bridge-server [--foreground | --merge-jisyo FILE | --command COMMAND]\n(got: {})",
                    args.join(" ")
                ),
                true,
            );
            return ExitCode::FAILURE;
        }
    };
    #[cfg(windows)]
    {
        windows_main::serve(config, foreground)
    }
    #[cfg(not(windows))]
    {
        if !foreground {
            eprintln!("ddskk-bridge-server: without --foreground this runs on Windows only");
            return ExitCode::FAILURE;
        }
        #[cfg(target_os = "linux")]
        let _lock = match lock(&config) {
            Ok(Some(_)) if ServerInfo::read_live(&config.discovery).is_some() => {
                eprintln!("ddskk-bridge-server: Emacs is already running");
                return ExitCode::SUCCESS;
            }
            Ok(Some(lock)) => lock,
            Ok(None) => {
                eprintln!("ddskk-bridge-server: another one is already running");
                return ExitCode::SUCCESS;
            }
            Err(e) => {
                report(&config, &e);
                return ExitCode::FAILURE;
            }
        };
        match start_emacs(&config, "--foreground") {
            Ok(running) => {
                eprintln!(
                    "Emacs server on {} (pid {})",
                    running.info.addr(),
                    running.info.pid
                );
                wait_for_exit(&config, running);
                ExitCode::SUCCESS
            }
            Err(e) => {
                report(&config, &e);
                ExitCode::FAILURE
            }
        }
    }
}
