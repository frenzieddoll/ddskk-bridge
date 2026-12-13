//! `--appcontainer`: run the harness again inside an AppContainer, like
//! a sandboxed (packaged) application, to see what the IME can do there.
//!
//! The child gets no capabilities. It inherits this process's standard
//! handles and environment, and writes its trace to a new directory that
//! AppContainers may write to. Files the child cannot read (the
//! case file) are passed in the environment.

use std::os::windows::ffi::OsStrExt;
use std::path::Path;

use windows::Win32::Foundation::{
    CloseHandle, HANDLE, HANDLE_FLAG_INHERIT, SetHandleInformation, WAIT_OBJECT_0,
};
use windows::Win32::Security::Isolation::{
    CreateAppContainerProfile, DeriveAppContainerSidFromAppContainerName,
};
use windows::Win32::Security::{FreeSid, PSID, SECURITY_CAPABILITIES};
use windows::Win32::System::Console::{
    GetStdHandle, STD_ERROR_HANDLE, STD_INPUT_HANDLE, STD_OUTPUT_HANDLE,
};
use windows::Win32::System::Threading::{
    CreateProcessW, DeleteProcThreadAttributeList, EXTENDED_STARTUPINFO_PRESENT,
    GetExitCodeProcess, INFINITE, InitializeProcThreadAttributeList, LPPROC_THREAD_ATTRIBUTE_LIST,
    PROC_THREAD_ATTRIBUTE_SECURITY_CAPABILITIES, PROCESS_INFORMATION, STARTF_USESTDHANDLES,
    STARTUPINFOEXW, UpdateProcThreadAttribute, WaitForSingleObject,
};
use windows_core::{PWSTR, w};

/// The case file's contents, for a child that cannot read the file.
pub const CASES_ENV: &str = "DDSKK_BRIDGE_HARNESS_CASES";

/// A directory the child may write its trace to.
pub const TRACE_DIR_ENV: &str = "DDSKK_BRIDGE_HARNESS_TRACE_DIR";

/// SID of ALL APPLICATION PACKAGES: every AppContainer.
const ALL_APP_PACKAGES: &str = "*S-1-15-2-1";

/// Run `args` (without `--appcontainer`) in the AppContainer; return
/// the child's exit code.
pub fn run(args: Vec<String>) -> Result<u32, String> {
    let exe = std::env::current_exe().map_err(|e| format!("cannot find this program: {e}"))?;
    // The child must be able to read and run this program.
    grant(&exe, "(RX)")?;
    // A test reads its case files here, and passes the contents.
    if args.first().map(String::as_str) == Some("test") {
        let files: Vec<String> = args[1..]
            .iter()
            .take_while(|a| !a.starts_with("--"))
            .cloned()
            .collect();
        let text = crate::test::read_cases(&files)?;
        // SAFETY: single-threaded here.
        unsafe { std::env::set_var(CASES_ENV, text) };
    }

    // SAFETY: Win32 calls with buffers that outlive them; the SID and the
    // attribute list are freed before returning.
    unsafe {
        let name = w!("ddskk-bridge-tsf-harness");
        let sid: PSID = match CreateAppContainerProfile(
            name,
            w!("ddskk-bridge TSF harness"),
            w!("Runs ddskk-bridge's TSF tests as a sandboxed application"),
            None,
        ) {
            Ok(sid) => sid,
            Err(_) => DeriveAppContainerSidFromAppContainerName(name)
                .map_err(|e| format!("AppContainer profile: {e}"))?,
        };
        let result = spawn(&exe, &args, sid);
        FreeSid(sid);
        result
    }
}

/// SAFETY: `sid` is a valid AppContainer SID.
unsafe fn spawn(exe: &Path, args: &[String], sid: PSID) -> Result<u32, String> {
    unsafe {
        // A temporary directory the child may write to (the trace).
        // Under the user profile: TEMP may be on a drive that
        // AppContainers do not see (a RAM disk).
        let profile = std::env::var_os("USERPROFILE").ok_or("USERPROFILE is not set")?;
        let temp = Path::new(&profile)
            .join(r"AppData\Local\Temp")
            .join(format!("ddskk-bridge-harness-{}", std::process::id()));
        std::fs::create_dir_all(&temp).map_err(|e| format!("{}: {e}", temp.display()))?;
        grant(&temp, "(OI)(CI)M")?;
        // AppContainers run at low integrity: no writing up to medium.
        let status = std::process::Command::new("icacls")
            .arg(&temp)
            .args(["/setintegritylevel", "(OI)(CI)low", "/q"])
            .stdout(std::process::Stdio::null())
            .status()
            .map_err(|e| format!("icacls: {e}"))?;
        if !status.success() {
            return Err(format!("icacls could not lower {}", temp.display()));
        }
        // Not TEMP: Windows sets that to the AppContainer's own folder.
        // SAFETY: single-threaded here; the child inherits it.
        std::env::set_var(TRACE_DIR_ENV, &temp);

        let capabilities = SECURITY_CAPABILITIES {
            AppContainerSid: sid,
            ..Default::default()
        };
        let mut size = 0;
        let _ = InitializeProcThreadAttributeList(None, 1, None, &mut size);
        let mut buffer = vec![0u8; size];
        let list = LPPROC_THREAD_ATTRIBUTE_LIST(buffer.as_mut_ptr().cast());
        InitializeProcThreadAttributeList(Some(list), 1, None, &mut size)
            .map_err(|e| format!("InitializeProcThreadAttributeList: {e}"))?;
        let result = (|| {
            UpdateProcThreadAttribute(
                list,
                0,
                PROC_THREAD_ATTRIBUTE_SECURITY_CAPABILITIES as usize,
                Some((&raw const capabilities).cast()),
                size_of::<SECURITY_CAPABILITIES>(),
                None,
                None,
            )
            .map_err(|e| format!("UpdateProcThreadAttribute: {e}"))?;

            let std = |which| {
                let h: HANDLE = GetStdHandle(which).unwrap_or_default();
                let _ = SetHandleInformation(h, HANDLE_FLAG_INHERIT.0, HANDLE_FLAG_INHERIT);
                h
            };
            let mut startup = STARTUPINFOEXW::default();
            startup.StartupInfo.cb = size_of::<STARTUPINFOEXW>() as u32;
            startup.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
            startup.StartupInfo.hStdInput = std(STD_INPUT_HANDLE);
            startup.StartupInfo.hStdOutput = std(STD_OUTPUT_HANDLE);
            startup.StartupInfo.hStdError = std(STD_ERROR_HANDLE);
            startup.lpAttributeList = list;

            let mut command_line: Vec<u16> = quote(&exe.to_string_lossy()).encode_utf16().collect();
            for arg in args {
                command_line.push(u16::from(b' '));
                command_line.extend(quote(arg).encode_utf16());
            }
            command_line.push(0);
            let exe_w: Vec<u16> = exe.as_os_str().encode_wide().chain([0]).collect();
            let mut info = PROCESS_INFORMATION::default();
            CreateProcessW(
                windows_core::PCWSTR(exe_w.as_ptr()),
                Some(PWSTR(command_line.as_mut_ptr())),
                None,
                None,
                true,
                EXTENDED_STARTUPINFO_PRESENT,
                None,
                None,
                &startup.StartupInfo,
                &mut info,
            )
            .map_err(|e| format!("cannot start the harness in an AppContainer: {e}"))?;
            let mut code = 1u32;
            if WaitForSingleObject(info.hProcess, INFINITE) == WAIT_OBJECT_0 {
                let _ = GetExitCodeProcess(info.hProcess, &mut code);
            }
            let _ = CloseHandle(info.hThread);
            let _ = CloseHandle(info.hProcess);
            Ok(code)
        })();
        DeleteProcThreadAttributeList(list);
        result
    }
}

/// Give every AppContainer `rights` (icacls syntax) on `path`.
fn grant(path: &Path, rights: &str) -> Result<(), String> {
    let status = std::process::Command::new("icacls")
        .arg(path)
        .args(["/grant", &format!("{ALL_APP_PACKAGES}:{rights}"), "/q"])
        .stdout(std::process::Stdio::null())
        .status()
        .map_err(|e| format!("icacls: {e}"))?;
    if status.success() {
        Ok(())
    } else {
        Err(format!(
            "icacls could not open {} to AppContainers",
            path.display()
        ))
    }
}

/// Quote an argument for the Windows command line (CommandLineToArgvW).
fn quote(arg: &str) -> String {
    if !arg.is_empty() && !arg.contains([' ', '\t', '"']) {
        return arg.to_string();
    }
    let mut out = String::from('"');
    let mut backslashes = 0;
    for c in arg.chars() {
        match c {
            '\\' => backslashes += 1,
            '"' => {
                out.extend(std::iter::repeat_n('\\', backslashes * 2 + 1));
                out.push('"');
                backslashes = 0;
            }
            _ => {
                out.extend(std::iter::repeat_n('\\', backslashes));
                out.push(c);
                backslashes = 0;
            }
        }
    }
    out.extend(std::iter::repeat_n('\\', backslashes * 2));
    out.push('"');
    out
}
