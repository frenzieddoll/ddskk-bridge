//! The resident launcher on Windows: the named pipe that the TSF DLL
//! connects to (see `ddskk_bridge_ipc_client::pipe`), starting Emacs on
//! demand, and a job object that ties Emacs's lifetime to the launcher's.
//!
//! The pipe is the IME's only way to Emacs: applications in an
//! AppContainer may neither connect to 127.0.0.1 nor read the discovery
//! file, but may open a pipe whose security descriptor lets them in. The
//! launcher authenticates to Emacs itself and relays the protocol.
//!
//! Only one launcher runs per pipe name: the first pipe instance is
//! created with FILE_FLAG_FIRST_PIPE_INSTANCE.
//!
//! The launcher puts itself in the job, so every process it starts is in
//! it from the first instruction: `emacs.exe` may be a launcher shim
//! (scoop) whose real Emacs would escape a job assigned after the fact.

use std::fs::File;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpStream;
use std::os::windows::io::FromRawHandle;
use std::process::ExitCode;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

use ddskk_bridge_ipc_client::discovery::ServerInfo;
use ddskk_bridge_ipc_client::pipe;
use ddskk_bridge_ipc_client::settings::Saved;
use ddskk_bridge_protocol::{
    ConfigStatus, MAX_LINE_BYTES, PROTOCOL_VERSION, Request, RequestBody, decode_response,
    encode_request, paste_request, replaced_reply,
};
use windows::Win32::Foundation::{CloseHandle, WAIT_TIMEOUT};
use windows::Win32::Foundation::{
    ERROR_ACCESS_DENIED, ERROR_PIPE_CONNECTED, HANDLE, HLOCAL, LocalFree,
};
use windows::Win32::Security::Authorization::{
    ConvertStringSecurityDescriptorToSecurityDescriptorW, SDDL_REVISION_1,
};
use windows::Win32::Security::{PSECURITY_DESCRIPTOR, SECURITY_ATTRIBUTES};
use windows::Win32::Storage::FileSystem::{
    FILE_FLAG_FIRST_PIPE_INSTANCE, FILE_FLAGS_AND_ATTRIBUTES, PIPE_ACCESS_DUPLEX,
};
use windows::Win32::System::JobObjects::{
    AssignProcessToJobObject, CreateJobObjectW, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JobObjectExtendedLimitInformation,
    SetInformationJobObject,
};
use windows::Win32::System::Pipes::{
    ConnectNamedPipe, CreateNamedPipeW, PIPE_READMODE_BYTE, PIPE_REJECT_REMOTE_CLIENTS,
    PIPE_TYPE_BYTE, PIPE_UNLIMITED_INSTANCES, PIPE_WAIT,
};
use windows::Win32::System::Threading::{
    GetCurrentProcess, OpenProcess, PROCESS_SYNCHRONIZE, PROCESS_TERMINATE, TerminateProcess,
    WaitForSingleObject,
};
use windows::core::HSTRING;

use crate::{Config, Running, report, start_emacs};

/// How long the relay waits for Emacs to answer a request. The client
/// gives up much earlier; this only frees the relay of a hung Emacs.
const RELAY_TIMEOUT: Duration = Duration::from_secs(60);

/// FILE_GENERIC_READ | FILE_WRITE_DATA: enough to use the pipe, not to
/// create instances of it (FILE_APPEND_DATA), so no client can pose as
/// the launcher.
const CLIENT_ACCESS: u32 = 0x0012_008B;

/// How long after its start Emacs is asked about the personal settings:
/// the application that had it started goes first.
const CONFIG_CHECK_DELAY: Duration = Duration::from_secs(1);

/// How long a restart waits for Emacs to save and exit by itself.
const SHUTDOWN_WAIT: Duration = Duration::from_secs(10);

/// Emacs as the launcher knows it.
pub struct Emacs {
    pub config: Config,
    /// The running server; also held while starting one, so that
    /// concurrent clients wait for it instead of starting another.
    info: Mutex<Option<ServerInfo>>,
}

impl Emacs {
    /// The running server; with `start`, start it if there is none
    /// (`reason` goes into the log).
    pub fn server(self: &Arc<Self>, start: bool, reason: &str) -> Option<ServerInfo> {
        let mut info = self.info.lock().unwrap_or_else(|e| e.into_inner());
        // Emacs may have exited before its watcher noticed: a client
        // asking right after a crash would otherwise get a dead port.
        if let Some(i) = info.as_ref()
            && !alive(i.pid)
        {
            let _ = i.remove_if_current(&self.config.discovery);
            *info = None;
        }
        if info.is_none() && start {
            self.start(&mut info, reason);
        }
        info.clone()
    }

    /// Start Emacs into `info` (held locked by the caller).
    fn start(self: &Arc<Self>, info: &mut Option<ServerInfo>, reason: &str) {
        match start_emacs(&self.config, reason) {
            Ok(running) => {
                *info = Some(running.info.clone());
                let (emacs, started) = (Arc::clone(self), running.info.clone());
                thread::spawn(move || emacs.check_config(&started));
                let emacs = Arc::clone(self);
                thread::spawn(move || emacs.watch(running));
            }
            Err(e) => report(&self.config, &e),
        }
    }

    /// Whether the Emacs of a relay's connection, `old`, was replaced by
    /// another (a restart): then a request for it reaches no Emacs.
    /// Waits for a restart under way to end.
    fn replaced(&self, old: &ServerInfo) -> bool {
        let info = self.info.lock().unwrap_or_else(|e| e.into_inner());
        info.as_ref().is_some_and(|current| current != old)
    }

    /// Have Emacs save the personal dictionary and exit (killing it if it
    /// does not), then start a new one: it reads the settings again.
    ///
    /// All under the lock: relays wait in `replaced` instead of sending
    /// requests to an Emacs that is going away, which might or might not
    /// run them.
    pub fn restart(self: &Arc<Self>) -> Result<ServerInfo, String> {
        let mut info = self.info.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(old) = info.take() {
            let asked = shutdown(&old);
            if !(asked && wait_exit(old.pid, SHUTDOWN_WAIT)) {
                terminate(old.pid);
            }
            let _ = old.remove_if_current(&self.config.discovery);
        }
        self.start(&mut info, "restart from the menu");
        info.clone()
            .ok_or_else(|| format!("Emacs did not start; see {}", self.config.log.display()))
    }

    /// Show the user what is wrong with the personal settings, if
    /// anything: Emacs works on without the faulty part, and has no
    /// screen to say so. Also keep the settings the IME needs while
    /// Emacs is not running.
    fn check_config(&self, info: &ServerInfo) {
        thread::sleep(CONFIG_CHECK_DELAY);
        let config = config_status(info);
        if let Some(saved) = config.as_ref().ok().and_then(Saved::from_config)
            && let Err(e) = saved.save(&Saved::file(&self.config.log))
        {
            report(&self.config, &format!("cannot save the settings: {e}"));
        }
        match config.map(|c| c.errors) {
            Ok(errors) if errors.is_empty() => {}
            Ok(errors) => message_box(
                &format!(
                    "個人設定に問題があります。\n\n{}\n\n直したら、タスクバーの入力モードの右クリックメニューで\n「Emacs を再起動」を選んでください。",
                    errors.join("\n\n")
                ),
                true,
            ),
            Err(e) => report(&self.config, &format!("cannot check the settings: {e}")),
        }
    }

    fn watch(&self, mut running: Running) {
        let _ = running.child.wait();
        // Under the lock, so that the file of a server started meanwhile
        // is never removed. `running` (and with it the process handle,
        // which keeps the pid from being reused) lives until after this.
        let mut info = self.info.lock().unwrap_or_else(|e| e.into_inner());
        if info.as_ref() == Some(&running.info) {
            let _ = running.info.remove_if_current(&self.config.discovery);
            *info = None;
        }
    }
}

/// The answer to `pipe::SETTINGS`: one line of JSON.
fn app_settings(config: &Config, exe: &str) -> String {
    let settings = Saved::load(&Saved::file(&config.log))
        .map(|saved| saved.for_application(exe))
        .unwrap_or_default();
    serde_json::to_string(&settings).unwrap_or_else(|_| "{}".into())
}

/// Ask Emacs about the personal settings: what is wrong with them, and
/// what they say to the IME.
fn config_status(info: &ServerInfo) -> Result<ConfigStatus, String> {
    let mut client =
        ddskk_bridge_ipc_client::Client::connect(info.addr(), &info.token, RELAY_TIMEOUT)
            .map_err(|e| e.to_string())?;
    let reply = client
        .call(RequestBody::Config {
            token: info.token.clone(),
        })
        .map_err(|e| e.to_string())?;
    Ok(reply.config.unwrap_or_default())
}

/// Ask Emacs to save and exit (`shutdown`); whether it agreed.
fn shutdown(info: &ServerInfo) -> bool {
    let Ok(mut client) =
        ddskk_bridge_ipc_client::Client::connect(info.addr(), &info.token, Duration::from_secs(3))
    else {
        return false;
    };
    client
        .call(RequestBody::Shutdown {
            token: info.token.clone(),
        })
        .is_ok_and(|r| r.ok)
}

/// Wait up to `timeout` for process `pid` to exit; whether it did.
fn wait_exit(pid: u32, timeout: Duration) -> bool {
    let ms = u32::try_from(timeout.as_millis()).unwrap_or(u32::MAX);
    // SAFETY: plain Win32 calls; the handle is closed before returning.
    unsafe {
        match OpenProcess(PROCESS_SYNCHRONIZE, false, pid) {
            Ok(process) => {
                let exited = WaitForSingleObject(process, ms) != WAIT_TIMEOUT;
                let _ = CloseHandle(process);
                exited
            }
            Err(_) => true,
        }
    }
}

/// Kill process `pid` and wait for it to go.
fn terminate(pid: u32) {
    // SAFETY: plain Win32 calls; the handle is closed before returning.
    unsafe {
        if let Ok(process) = OpenProcess(PROCESS_TERMINATE | PROCESS_SYNCHRONIZE, false, pid) {
            let _ = TerminateProcess(process, 1);
            let _ = WaitForSingleObject(process, 5000);
            let _ = CloseHandle(process);
        }
    }
}

/// The local time as `YYYY-MM-DD hh:mm:ss`.
pub fn local_time() -> String {
    // SAFETY: GetLocalTime only fills the returned struct.
    let t = unsafe { windows::Win32::System::SystemInformation::GetLocalTime() };
    format!(
        "{:04}-{:02}-{:02} {:02}:{:02}:{:02}",
        t.wYear, t.wMonth, t.wDay, t.wHour, t.wMinute, t.wSecond
    )
}

/// Whether process `pid` is still running. Called only for the Emacs
/// whose watcher still holds its handle, so the pid is not reused.
fn alive(pid: u32) -> bool {
    // SAFETY: plain Win32 calls; the handle is closed before returning.
    unsafe {
        match OpenProcess(PROCESS_SYNCHRONIZE, false, pid) {
            Ok(process) => {
                let running = WaitForSingleObject(process, 0) == WAIT_TIMEOUT;
                let _ = CloseHandle(process);
                running
            }
            // An exited process still open elsewhere can be opened; one
            // that cannot be opened is gone.
            Err(_) => false,
        }
    }
}

/// Serve the pipe; start Emacs when a client asks. `foreground`: also
/// start it now (tests).
pub fn serve(config: Config, foreground: bool) -> ExitCode {
    let name = match pipe::default_name() {
        Ok(name) => name,
        Err(e) => {
            report(&config, &format!("cannot name the pipe: {e}"));
            return ExitCode::FAILURE;
        }
    };
    let first = match create_instance(&name, true) {
        Ok(handle) => handle,
        // Another launcher owns the pipe.
        Err(e) if e.code() == ERROR_ACCESS_DENIED.to_hresult() => {
            return if foreground {
                report(&config, &format!("{name} is already served"));
                ExitCode::FAILURE
            } else {
                ExitCode::SUCCESS
            };
        }
        Err(e) => {
            report(&config, &format!("cannot create {name}: {e}"));
            return ExitCode::FAILURE;
        }
    };
    // Keep the handle open for the launcher's lifetime; closing it (at
    // exit) kills Emacs.
    // SAFETY: see kill_on_close_job.
    let _job = match unsafe { kill_on_close_job() } {
        Ok(job) => job,
        Err(e) => {
            report(&config, &format!("cannot create the job object: {e}"));
            return ExitCode::FAILURE;
        }
    };
    // A file left by a crash describes a server that is gone.
    let _ = std::fs::remove_file(&config.discovery);
    let emacs = Arc::new(Emacs {
        config,
        info: Mutex::new(None),
    });
    if foreground {
        match emacs.server(true, "--foreground") {
            Some(info) => eprintln!("Emacs server on {} (pid {})", info.addr(), info.pid),
            None => return ExitCode::FAILURE,
        }
    }

    let mut instance = first;
    loop {
        // SAFETY: `instance` is a pipe instance we created; blocking wait
        // for a client.
        let connected = match unsafe { ConnectNamedPipe(instance, None) } {
            Ok(()) => true,
            Err(e) => e.code() == ERROR_PIPE_CONNECTED.to_hresult(),
        };
        if connected {
            // SAFETY: the File takes ownership of the instance handle.
            let pipe = unsafe { File::from_raw_handle(instance.0) };
            let emacs = Arc::clone(&emacs);
            thread::spawn(move || {
                if let Err(e) = relay(&emacs, pipe) {
                    report(&emacs.config, &format!("client: {e}"));
                }
            });
        } else {
            // SAFETY: the failed instance is ours to close.
            drop(unsafe { File::from_raw_handle(instance.0) });
        }
        instance = match create_instance(&name, false) {
            Ok(handle) => handle,
            Err(e) => {
                report(&emacs.config, &format!("cannot create {name}: {e}"));
                return ExitCode::FAILURE;
            }
        };
    }
}

/// A new instance of the pipe, open to this user and to this user's
/// AppContainer processes (also the "less privileged" ones), at low
/// integrity so that AppContainers may write to it.
fn create_instance(name: &str, first: bool) -> windows::core::Result<HANDLE> {
    let user = pipe::user_sid().map_err(|e| {
        windows::core::Error::new(windows::Win32::Foundation::E_FAIL, e.to_string())
    })?;
    let sddl = format!(
        "D:P(A;;GA;;;SY)(A;;GA;;;{user})(A;;{CLIENT_ACCESS:#x};;;AC)\
         (A;;{CLIENT_ACCESS:#x};;;S-1-15-2-2)S:(ML;;NW;;;LW)"
    );
    let mut sd = PSECURITY_DESCRIPTOR::default();
    // SAFETY: `sd` receives a LocalAlloc'd descriptor, freed below after
    // CreateNamedPipeW copied it.
    unsafe {
        ConvertStringSecurityDescriptorToSecurityDescriptorW(
            &HSTRING::from(sddl),
            SDDL_REVISION_1,
            &mut sd,
            None,
        )?;
        let attributes = SECURITY_ATTRIBUTES {
            nLength: size_of::<SECURITY_ATTRIBUTES>() as u32,
            lpSecurityDescriptor: sd.0,
            bInheritHandle: false.into(),
        };
        let mut open_mode = PIPE_ACCESS_DUPLEX;
        if first {
            open_mode |= FILE_FLAGS_AND_ATTRIBUTES(FILE_FLAG_FIRST_PIPE_INSTANCE.0);
        }
        let handle = CreateNamedPipeW(
            &HSTRING::from(name),
            open_mode,
            PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS,
            PIPE_UNLIMITED_INSTANCES,
            64 * 1024,
            64 * 1024,
            0,
            Some(&attributes),
        );
        let _ = LocalFree(Some(HLOCAL(sd.0)));
        if handle.is_invalid() {
            return Err(windows::core::Error::from_thread());
        }
        Ok(handle)
    }
}

/// Serve one client: the `start`/`probe` line, then relay requests.
fn relay(emacs: &Arc<Emacs>, pipe: File) -> Result<(), String> {
    let mut pipe_in = BufReader::new(&pipe);
    let mut pipe_out = &pipe;
    let mut request = String::new();
    pipe_in
        .by_ref()
        .take(pipe::REQUEST_MAX)
        .read_line(&mut request)
        .map_err(|e| e.to_string())?;
    if let Some(exe) = request
        .trim_end()
        .strip_prefix(pipe::SETTINGS)
        .and_then(|rest| rest.strip_prefix(' '))
    {
        return writeln!(pipe_out, "{}", app_settings(&emacs.config, exe))
            .map_err(|e| e.to_string());
    }
    let start = match request.trim_end() {
        pipe::START => true,
        pipe::PROBE => false,
        command if pipe::COMMANDS.contains(&command) => {
            // Answer at once: the IME's menu must not wait for dialogs.
            writeln!(pipe_out, "{}", pipe::DONE).map_err(|e| e.to_string())?;
            crate::menu::run(emacs, command);
            return Ok(());
        }
        other => return Err(format!("unknown request {other:?}")),
    };
    let Some(info) = emacs.server(start, "asked by the IME") else {
        let _ = writeln!(pipe_out, "{}", pipe::NONE);
        return Ok(());
    };
    let tcp = TcpStream::connect_timeout(&info.addr(), Duration::from_secs(3))
        .map_err(|e| format!("cannot connect to Emacs: {e}"))?;
    tcp.set_nodelay(true).map_err(|e| e.to_string())?;
    tcp.set_read_timeout(Some(RELAY_TIMEOUT))
        .map_err(|e| e.to_string())?;
    let mut tcp_in = BufReader::new(&tcp);
    let mut tcp_out = &tcp;
    // Authenticate on the client's behalf.
    tcp_out
        .write_all(&encode_request(&Request {
            v: PROTOCOL_VERSION,
            id: 0,
            body: RequestBody::Hello {
                token: info.token.clone(),
            },
        }))
        .map_err(|e| e.to_string())?;
    let line = read_line(&mut tcp_in)?.ok_or("Emacs closed the connection")?;
    let hello = decode_response(&line).map_err(|e| e.to_string())?;
    if !hello.ok {
        return Err(format!("Emacs refused hello: {:?}", hello.error));
    }
    writeln!(pipe_out, "{}", pipe::READY).map_err(|e| e.to_string())?;

    // One request in flight: a line from the client, then Emacs's reply.
    while let Some(line) = read_line(&mut pipe_in)? {
        if emacs.replaced(&info) {
            // Not sent: the client may connect again and send it to the
            // new Emacs (a request that failed on the old one could have
            // run, so it would be dropped).
            pipe_out
                .write_all(&replaced_reply(&line))
                .map_err(|e| e.to_string())?;
            break;
        }
        tcp_out.write_all(&line).map_err(|e| e.to_string())?;
        let Some(mut reply) = read_line(&mut tcp_in)? else {
            break;
        };
        // A paste asks for the clipboard (the engine does not read it):
        // send it and give the client that reply instead.
        if let Some(paste) = paste_wanted(&reply) {
            tcp_out
                .write_all(&encode_request(&paste))
                .map_err(|e| e.to_string())?;
            let Some(pasted) = read_line(&mut tcp_in)? else {
                break;
            };
            reply = pasted;
        }
        pipe_out.write_all(&reply).map_err(|e| e.to_string())?;
        // An item of the IME's menu (/@restart...): after the reply is
        // back in the application, as when chosen in the menu.
        if let Some(command) = menu_wanted(&reply) {
            let emacs = Arc::clone(emacs);
            thread::spawn(move || crate::menu::run(&emacs, &command));
        }
    }
    Ok(())
}

/// The menu command a reply line asks for, if one of `pipe::COMMANDS`.
fn menu_wanted(reply: &[u8]) -> Option<String> {
    const MARK: &[u8] = b"\"menu\":";
    if !reply.windows(MARK.len()).any(|w| w == MARK) {
        return None;
    }
    let command = decode_response(reply).ok()?.menu?;
    pipe::COMMANDS
        .contains(&command.as_str())
        .then_some(command)
}

/// The `paste` request for a `reply` line that asks for the clipboard.
fn paste_wanted(reply: &[u8]) -> Option<Request> {
    // Most replies do not: look before parsing.
    const MARK: &[u8] = b"\"paste\":true";
    if !reply.windows(MARK.len()).any(|w| w == MARK) {
        return None;
    }
    let reply = decode_response(reply).ok()?;
    paste_request(&reply, &crate::clipboard::text().unwrap_or_default())
}

/// One line with its newline; `None` at the end of the stream.
fn read_line(reader: &mut impl BufRead) -> Result<Option<Vec<u8>>, String> {
    let mut line = Vec::new();
    let limit = MAX_LINE_BYTES as u64 + 1;
    reader
        .take(limit)
        .read_until(b'\n', &mut line)
        .map_err(|e| e.to_string())?;
    if line.last() != Some(&b'\n') {
        // End of stream, or a line too long to be the protocol's.
        return Ok(None);
    }
    Ok(Some(line))
}

/// A job containing this process whose processes are killed when its
/// last handle closes, i.e. when the launcher exits for any reason.
unsafe fn kill_on_close_job() -> windows::core::Result<HANDLE> {
    // SAFETY: valid arguments; `info` outlives the call.
    unsafe {
        let job = CreateJobObjectW(None, None)?;
        let mut info = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
        info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        SetInformationJobObject(
            job,
            JobObjectExtendedLimitInformation,
            &info as *const _ as *const _,
            size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
        )?;
        AssignProcessToJobObject(job, GetCurrentProcess())?;
        Ok(job)
    }
}

/// Whether standard output leads somewhere (a file or pipe the parent
/// gave us; the launcher is a GUI program, so there is no console).
pub fn has_stdout() -> bool {
    use windows::Win32::System::Console::{GetStdHandle, STD_OUTPUT_HANDLE};
    // SAFETY: GetStdHandle only reads the process parameters.
    matches!(unsafe { GetStdHandle(STD_OUTPUT_HANDLE) }, Ok(h) if !h.is_invalid() && !h.0.is_null())
}

/// Show `text` in a message box and wait for the user to close it.
pub fn message_box(text: &str, error: bool) {
    use windows::Win32::UI::WindowsAndMessaging::{
        MB_ICONERROR, MB_ICONINFORMATION, MB_OK, MB_SETFOREGROUND, MB_TOPMOST, MessageBoxW,
    };
    let icon = if error {
        MB_ICONERROR
    } else {
        MB_ICONINFORMATION
    };
    // SAFETY: both strings outlive the call.
    unsafe {
        MessageBoxW(
            None,
            &HSTRING::from(text),
            &HSTRING::from("ddskk-bridge"),
            // In front: the launcher has no window of its own (the menu's
            // DLL allowed us to take the foreground).
            MB_OK | icon | MB_SETFOREGROUND | MB_TOPMOST,
        );
    }
}
