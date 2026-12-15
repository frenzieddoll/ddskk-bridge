//! The launcher's named pipe (Windows): how the TSF DLL reaches Emacs,
//! including from sandboxed (AppContainer) applications, which may not
//! connect to 127.0.0.1 nor read the discovery file.
//!
//! The launcher (`ddskk-bridge-server`) owns one pipe per user and session,
//! open to the user and to the user's AppContainer processes. On each
//! connection the client sends one line, [`START`] or [`PROBE`]; the
//! launcher starts Emacs for `start` if it is not running, authenticates
//! to it (`hello` with the token) and answers [`READY`], or [`NONE`] when
//! there is no Emacs and the client only probed. After `ready` the pipe
//! carries the protocol as is: the launcher relays each request line to
//! Emacs and its reply back (one request in flight, as on TCP).
//!
//! The line may instead be one of the [`COMMANDS`] of the IME's menu
//! (see [`command`]): the launcher answers [`DONE`] at once and then does
//! the work itself, as the user (restarting Emacs, opening files,
//! dialogs), which an application in an AppContainer could not do.
//!
//! Or it is [`SETTINGS`], a space and the name of the application's
//! executable: the launcher answers with the settings it keeps from the
//! last Emacs (`AppSettings`, one line of JSON).

use std::io::{self, Read, Write};
use std::time::Duration;

use windows::Win32::Foundation::{
    CloseHandle, ERROR_BROKEN_PIPE, ERROR_FILE_NOT_FOUND, ERROR_IO_PENDING, ERROR_PIPE_BUSY,
    HANDLE, HLOCAL, LocalFree, WAIT_OBJECT_0,
};
use windows::Win32::Security::Authorization::ConvertSidToStringSidW;
use windows::Win32::Security::{GetTokenInformation, TOKEN_QUERY, TOKEN_USER, TokenUser};
use windows::Win32::Storage::FileSystem::{
    CreateFileW, FILE_FLAG_OVERLAPPED, FILE_FLAGS_AND_ATTRIBUTES, FILE_GENERIC_READ,
    FILE_SHARE_NONE, FILE_WRITE_DATA, OPEN_EXISTING, ReadFile, SECURITY_IDENTIFICATION,
    SECURITY_SQOS_PRESENT, WriteFile,
};
use windows::Win32::System::IO::{CancelIoEx, GetOverlappedResult, OVERLAPPED};
use windows::Win32::System::Pipes::WaitNamedPipeW;
use windows::Win32::System::RemoteDesktop::ProcessIdToSessionId;
use windows::Win32::System::Threading::{
    CreateEventW, GetCurrentProcess, GetCurrentProcessId, OpenProcessToken, WaitForSingleObject,
};
use windows::core::{HSTRING, PWSTR};

use ddskk_bridge_protocol::{AppSettings, MAX_LINE_BYTES};

use crate::{Client, Error, Result, Transport};

/// Client to launcher: start Emacs if needed.
pub const START: &str = "start";
/// Client to launcher: connect only if Emacs is running.
pub const PROBE: &str = "probe";
/// Launcher to client: authenticated to Emacs; the protocol follows.
pub const READY: &str = "ready";
/// Launcher to client: no Emacs (after `probe`).
pub const NONE: &str = "none";

/// Client to launcher: the settings to use without asking Emacs.
pub const SETTINGS: &str = "settings";
/// Longest first line a client may send: a file name can have 255
/// UTF-16 units, each up to 3 bytes.
pub const REQUEST_MAX: u64 = 1024;
/// Client to launcher (menu): save the dictionary, restart Emacs.
pub const RESTART: &str = "restart";
/// Client to launcher (menu): open the settings file (init.el) in an
/// editor, creating it from the example if there is none.
pub const OPEN_SETTINGS: &str = "open-settings";
/// Client to launcher (menu): open the settings folder in Explorer.
pub const OPEN_FOLDER: &str = "open-folder";
/// Client to launcher (menu): open emacs.log.
pub const OPEN_LOG: &str = "open-log";
/// Client to launcher (menu): choose a dictionary and merge it.
pub const MERGE: &str = "merge";
/// Client to launcher (menu): show the versions.
pub const VERSION: &str = "version";
/// Every menu command.
pub const COMMANDS: [&str; 6] = [
    RESTART,
    OPEN_SETTINGS,
    OPEN_FOLDER,
    OPEN_LOG,
    MERGE,
    VERSION,
];
/// Launcher to client: the command was taken (it runs on its own).
pub const DONE: &str = "done";

/// Overrides the pipe name (tests run their own launcher).
pub const NAME_ENV: &str = "DDSKK_BRIDGE_PIPE";

/// `\\.\pipe\ddskk-bridge-<user SID>-<session>`, or `DDSKK_BRIDGE_PIPE`.
pub fn default_name() -> io::Result<String> {
    if let Ok(name) = std::env::var(NAME_ENV) {
        return Ok(name);
    }
    let mut session = 0;
    // SAFETY: plain query into `session`.
    unsafe { ProcessIdToSessionId(GetCurrentProcessId(), &mut session) }
        .map_err(io::Error::other)?;
    Ok(format!(r"\\.\pipe\ddskk-bridge-{}-{session}", user_sid()?))
}

/// The SID of this process's user, as `S-1-5-21-...` (the same inside an
/// AppContainer).
pub fn user_sid() -> io::Result<String> {
    // SAFETY: the token handle is closed before returning; `buffer` holds
    // the TOKEN_USER that GetTokenInformation writes, and outlives the
    // SID pointer into it.
    unsafe {
        let mut token = HANDLE::default();
        OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token).map_err(io::Error::other)?;
        let mut size = 0;
        let _ = GetTokenInformation(token, TokenUser, None, 0, &mut size);
        let mut buffer = vec![0u64; (size as usize).div_ceil(8)];
        let result = GetTokenInformation(
            token,
            TokenUser,
            Some(buffer.as_mut_ptr().cast()),
            size,
            &mut size,
        );
        let _ = CloseHandle(token);
        result.map_err(io::Error::other)?;
        let user = &*(buffer.as_ptr() as *const TOKEN_USER);
        let mut text = PWSTR::null();
        ConvertSidToStringSidW(user.User.Sid, &mut text).map_err(io::Error::other)?;
        let sid = text.to_string().map_err(io::Error::other);
        let _ = LocalFree(Some(HLOCAL(text.0.cast())));
        sid
    }
}

/// Send a menu command (one of [`COMMANDS`]) to the launcher at `name`.
/// Returns once the launcher took it; the work goes on in the launcher.
pub fn command(name: &str, command: &str, deadline: Duration) -> io::Result<()> {
    let Some(mut stream) = PipeStream::open(name)? else {
        return Err(io::Error::new(
            io::ErrorKind::NotFound,
            "ddskk-bridge-server is not running",
        ));
    };
    stream.set_timeout(deadline)?;
    stream.write_all(format!("{command}\n").as_bytes())?;
    let answer = read_answer(&mut stream, ANSWER_MAX)?;
    if answer == DONE {
        Ok(())
    } else {
        Err(io::Error::other(format!("launcher answered {answer:?}")))
    }
}

/// What the launcher at `name` knows for the application `exe` (the name
/// of its executable), whether or not Emacs is running. `Ok(None)`: an
/// older launcher (it hangs up on a request it does not know).
pub fn app_settings(name: &str, exe: &str, deadline: Duration) -> io::Result<Option<AppSettings>> {
    let Some(mut stream) = PipeStream::open(name)? else {
        return Err(io::Error::from(io::ErrorKind::NotFound));
    };
    stream.set_timeout(deadline)?;
    stream.write_all(format!("{SETTINGS} {exe}\n").as_bytes())?;
    match read_answer(&mut stream, MAX_LINE_BYTES) {
        Ok(answer) => Ok(serde_json::from_str(&answer).ok()),
        Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => Ok(None),
        Err(e) => Err(e),
    }
}

/// Longest of the launcher's fixed answers, with room to spare.
const ANSWER_MAX: usize = 64;

/// The launcher's one-line answer (at most `max` bytes), read byte by
/// byte so that nothing after it is consumed.
fn read_answer(stream: &mut PipeStream, max: usize) -> io::Result<String> {
    let mut answer = Vec::new();
    let mut byte = [0u8];
    while answer.len() < max {
        match stream.read(&mut byte)? {
            0 => return Err(io::Error::from(io::ErrorKind::UnexpectedEof)),
            _ if byte[0] == b'\n' => break,
            _ => answer.push(byte[0]),
        }
    }
    Ok(String::from_utf8_lossy(&answer).into_owned())
}

/// Connect to the launcher at `name`. `start`: have it start Emacs if it
/// is not running (waiting up to `deadline` for that). `Ok(None)`: no
/// launcher, or no Emacs and `start` was false.
pub fn connect(name: &str, start: bool, deadline: Duration) -> Result<Option<Client>> {
    let Some(mut stream) = PipeStream::open(name).map_err(Error::Io)? else {
        return Ok(None);
    };
    stream.set_timeout(deadline).map_err(Error::Io)?;
    let request = if start { START } else { PROBE };
    stream
        .write_all(format!("{request}\n").as_bytes())
        .map_err(crate::io_error)?;
    let answer = match read_answer(&mut stream, ANSWER_MAX) {
        Ok(answer) => answer,
        Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => return Err(Error::Closed),
        Err(e) => return Err(crate::io_error(e)),
    };
    match answer.as_str() {
        READY => Client::over(Box::new(stream), deadline).map(Some),
        NONE => Ok(None),
        _ => Err(Error::Protocol(format!("launcher answered {answer:?}"))),
    }
}

/// The client end of the pipe, with overlapped I/O so that reads and
/// writes can give up after a timeout.
pub struct PipeStream {
    handle: HANDLE,
    event: HANDLE,
    timeout: Duration,
}

impl PipeStream {
    /// `Ok(None)` if there is no such pipe (no launcher).
    fn open(name: &str) -> io::Result<Option<PipeStream>> {
        let wide = HSTRING::from(name);
        for attempt in 0..2 {
            // SAFETY: plain Win32 calls; the handles are owned by the
            // returned value. SECURITY_IDENTIFICATION: the server may
            // learn who we are but cannot act as us.
            let opened = unsafe {
                CreateFileW(
                    &wide,
                    // Not GENERIC_WRITE: the pipe grants AppContainers
                    // only reading and writing data.
                    FILE_GENERIC_READ.0 | FILE_WRITE_DATA.0,
                    FILE_SHARE_NONE,
                    None,
                    OPEN_EXISTING,
                    FILE_FLAG_OVERLAPPED
                        | FILE_FLAGS_AND_ATTRIBUTES(
                            SECURITY_SQOS_PRESENT.0 | SECURITY_IDENTIFICATION.0,
                        ),
                    None,
                )
            };
            match opened {
                Ok(handle) => {
                    // SAFETY: a manual-reset event, owned by the stream.
                    let event = match unsafe { CreateEventW(None, true, false, None) } {
                        Ok(event) => event,
                        Err(e) => {
                            // SAFETY: `handle` was just opened.
                            let _ = unsafe { CloseHandle(handle) };
                            return Err(io::Error::other(e));
                        }
                    };
                    return Ok(Some(PipeStream {
                        handle,
                        event,
                        timeout: Duration::from_secs(3),
                    }));
                }
                Err(e) if e.code() == ERROR_FILE_NOT_FOUND.to_hresult() => return Ok(None),
                Err(e) if e.code() == ERROR_PIPE_BUSY.to_hresult() && attempt == 0 => {
                    // All instances taken: the launcher makes another as
                    // soon as it hands one over.
                    // SAFETY: plain wait on the pipe name.
                    let _ = unsafe { WaitNamedPipeW(&wide, 1000) };
                }
                Err(e) => return Err(io::Error::other(e)),
            }
        }
        Err(io::Error::new(
            io::ErrorKind::TimedOut,
            "the pipe stays busy",
        ))
    }

    /// Wait for the overlapped operation `ov` to end; cancel it after the
    /// timeout. Returns the bytes transferred.
    fn finish(&self, started: windows::core::Result<()>, ov: &mut OVERLAPPED) -> io::Result<usize> {
        if let Err(e) = started
            && e.code() != ERROR_IO_PENDING.to_hresult()
        {
            return Err(map_error(e));
        }
        let ms = u32::try_from(self.timeout.as_millis()).unwrap_or(u32::MAX);
        let mut n = 0u32;
        // SAFETY: `ov` is the OVERLAPPED of the pending operation on
        // `self.handle`; we wait for it to end before returning, even when
        // cancelling, so the buffers outlive it.
        unsafe {
            if WaitForSingleObject(self.event, ms) != WAIT_OBJECT_0 {
                let _ = CancelIoEx(self.handle, Some(ov));
                let _ = GetOverlappedResult(self.handle, ov, &mut n, true);
                return Err(io::Error::new(io::ErrorKind::TimedOut, "pipe timeout"));
            }
            GetOverlappedResult(self.handle, ov, &mut n, false).map_err(map_error)?;
        }
        Ok(n as usize)
    }

    fn overlapped(&self) -> OVERLAPPED {
        OVERLAPPED {
            hEvent: self.event,
            ..Default::default()
        }
    }
}

fn map_error(e: windows::core::Error) -> io::Error {
    if e.code() == ERROR_BROKEN_PIPE.to_hresult() {
        io::Error::new(io::ErrorKind::BrokenPipe, e)
    } else {
        io::Error::other(e)
    }
}

impl Read for PipeStream {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let mut ov = self.overlapped();
        // SAFETY: `buf` and `ov` outlive the operation (see `finish`).
        let started = unsafe { ReadFile(self.handle, Some(buf), None, Some(&mut ov)) };
        match self.finish(started, &mut ov) {
            // The launcher closed the pipe: end of stream.
            Err(e) if e.kind() == io::ErrorKind::BrokenPipe => Ok(0),
            other => other,
        }
    }
}

impl Write for PipeStream {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        let mut ov = self.overlapped();
        // SAFETY: `buf` and `ov` outlive the operation (see `finish`).
        let started = unsafe { WriteFile(self.handle, Some(buf), None, Some(&mut ov)) };
        self.finish(started, &mut ov)
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

impl Transport for PipeStream {
    fn set_timeout(&mut self, timeout: Duration) -> io::Result<()> {
        self.timeout = timeout;
        Ok(())
    }
}

impl Drop for PipeStream {
    fn drop(&mut self) {
        // SAFETY: both handles are owned by this value; no operation is
        // pending (each read/write waits for its end).
        unsafe {
            let _ = CloseHandle(self.handle);
            let _ = CloseHandle(self.event);
        }
    }
}
