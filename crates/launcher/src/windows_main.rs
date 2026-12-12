//! The resident launcher on Windows: single instance, start requests,
//! and a job object that ties Emacs's lifetime to the launcher's.
//!
//! The launcher puts itself in the job, so every process it starts is in
//! it from the first instruction: `emacs.exe` may be a launcher shim
//! (scoop) whose real Emacs would escape a job assigned after the fact.

use std::process::ExitCode;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;

use windows::Win32::Foundation::{ERROR_ALREADY_EXISTS, GetLastError, HANDLE, WAIT_OBJECT_0};
use windows::Win32::System::JobObjects::{
    AssignProcessToJobObject, CreateJobObjectW, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JobObjectExtendedLimitInformation,
    SetInformationJobObject,
};
use windows::Win32::System::Threading::{
    CreateEventW, CreateMutexW, GetCurrentProcess, INFINITE, WaitForSingleObject,
};
use windows::core::w;

use crate::{Config, report, start_emacs, wait_for_exit};

pub fn serve(config: Config) -> ExitCode {
    // SAFETY: plain Win32 calls with valid arguments. The handles live
    // until the process exits, which also releases them.
    unsafe {
        let _mutex = match CreateMutexW(None, true, w!("Local\\ddskk-ime-server")) {
            Ok(mutex) if GetLastError() != ERROR_ALREADY_EXISTS => mutex,
            Ok(_) => return ExitCode::SUCCESS, // another launcher is running
            Err(e) => {
                report(&config, &format!("cannot create the mutex: {e}"));
                return ExitCode::FAILURE;
            }
        };
        let event = match CreateEventW(None, false, false, w!("Local\\ddskk-ime-start")) {
            Ok(event) => event,
            Err(e) => {
                report(&config, &format!("cannot create the start event: {e}"));
                return ExitCode::FAILURE;
            }
        };
        // Keep the handle open for the launcher's lifetime; closing it
        // (at exit) kills Emacs.
        let _job = match kill_on_close_job() {
            Ok(job) => job,
            Err(e) => {
                report(&config, &format!("cannot create the job object: {e}"));
                return ExitCode::FAILURE;
            }
        };
        // A file left by a crash describes a server that is gone.
        let _ = std::fs::remove_file(&config.discovery);
        let config = Arc::new(config);
        let running = Arc::new(AtomicBool::new(false));
        loop {
            if WaitForSingleObject(event, INFINITE) != WAIT_OBJECT_0 {
                report(&config, "waiting for the start event failed");
                return ExitCode::FAILURE;
            }
            if running.load(Ordering::SeqCst) {
                continue;
            }
            match start_emacs(&config) {
                Ok(emacs) => {
                    running.store(true, Ordering::SeqCst);
                    let (config, running) = (Arc::clone(&config), Arc::clone(&running));
                    thread::spawn(move || {
                        wait_for_exit(&config, emacs);
                        running.store(false, Ordering::SeqCst);
                    });
                }
                Err(e) => report(&config, &e),
            }
        }
    }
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
