//! Windows terminals on ConPTY (Windows 10 1809 and later).
//!
//! Shape: two anonymous pipes feed a pseudo-console, the shell is created
//! attached to it, and the shell is put into a job object that kills the whole
//! process tree when the session goes away. The reader polls the output pipe
//! (there is no `poll` for pipes) and notices the shell's exit through its
//! process handle, because ConPTY does not close the output pipe on its own.
//!
//! This file needs a Windows machine to run; the string logic it relies on lives
//! in `winargs.rs` and is tested everywhere.

use super::winargs::{self, MAX_COMMAND_LINE};
use super::{
    CommandSpec, PtyError, SessionInner, SessionStatus, SpawnedPty, StopReason, TerminalSize,
};
use std::ffi::c_void;
use std::io;
use std::os::windows::ffi::OsStrExt;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};
use windows_sys::Win32::Foundation::{
    CloseHandle, ERROR_BROKEN_PIPE, ERROR_NO_DATA, HANDLE, INVALID_HANDLE_VALUE, WAIT_OBJECT_0,
};
use windows_sys::Win32::Storage::FileSystem::{ReadFile, WriteFile};
use windows_sys::Win32::System::Console::{
    COORD, ClosePseudoConsole, CreatePseudoConsole, HPCON, ResizePseudoConsole,
};
use windows_sys::Win32::System::JobObjects::{
    AssignProcessToJobObject, CreateJobObjectW, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JobObjectExtendedLimitInformation,
    SetInformationJobObject, TerminateJobObject,
};
use windows_sys::Win32::System::Pipes::{CreatePipe, PeekNamedPipe};
use windows_sys::Win32::System::Threading::{
    CREATE_SUSPENDED, CREATE_UNICODE_ENVIRONMENT, CreateProcessW, DeleteProcThreadAttributeList,
    EXTENDED_STARTUPINFO_PRESENT, GetExitCodeProcess, InitializeProcThreadAttributeList,
    PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE, PROCESS_INFORMATION, ResumeThread, STARTF_USESTDHANDLES,
    STARTUPINFOEXW, TerminateProcess, UpdateProcThreadAttribute, WaitForSingleObject,
};

/// A kernel handle that closes itself. Null and `INVALID_HANDLE_VALUE` mean "none".
struct Owned(HANDLE);

// A HANDLE is just an index into the process's handle table; the kernel
// serializes use of the object behind it.
unsafe impl Send for Owned {}
unsafe impl Sync for Owned {}

impl Owned {
    fn none() -> Self {
        Self(std::ptr::null_mut())
    }

    fn is_valid(&self) -> bool {
        !self.0.is_null() && self.0 != INVALID_HANDLE_VALUE
    }
}

impl Drop for Owned {
    fn drop(&mut self) {
        if self.is_valid() {
            unsafe { CloseHandle(self.0) };
        }
    }
}

/// The pseudo-console and our two ends of its pipes.
struct Conpty {
    hpc: HPCON,
    /// We write keystrokes here.
    input: Owned,
    /// We read the shell's output here.
    output: Owned,
}

impl Conpty {
    fn available(&self) -> io::Result<u32> {
        let mut available = 0u32;
        let ok = unsafe {
            PeekNamedPipe(
                self.output.0,
                std::ptr::null_mut(),
                0,
                std::ptr::null_mut(),
                &mut available,
                std::ptr::null_mut(),
            )
        };
        if ok == 0 {
            Err(io::Error::last_os_error())
        } else {
            Ok(available)
        }
    }

    fn read(&self, buffer: &mut [u8]) -> io::Result<usize> {
        let mut read = 0u32;
        let ok = unsafe {
            ReadFile(
                self.output.0,
                buffer.as_mut_ptr(),
                buffer.len().min(u32::MAX as usize) as u32,
                &mut read,
                std::ptr::null_mut(),
            )
        };
        if ok == 0 {
            Err(io::Error::last_os_error())
        } else {
            Ok(read as usize)
        }
    }
}

impl Drop for Conpty {
    fn drop(&mut self) {
        // `ClosePseudoConsole` can wait for the output pipe to be emptied on
        // older Windows builds, so something has to keep reading while it runs.
        let hpc = self.hpc;
        let closed = Arc::new(AtomicBool::new(false));
        let flag = Arc::clone(&closed);
        let spawned = std::thread::Builder::new()
            .name("cet-pty-conpty-close".into())
            .spawn(move || {
                unsafe { ClosePseudoConsole(hpc) };
                flag.store(true, Ordering::Release);
            });
        if spawned.is_err() {
            unsafe { ClosePseudoConsole(hpc) };
            return;
        }
        let deadline = Instant::now() + Duration::from_secs(2);
        let mut scratch = [0u8; 4096];
        while !closed.load(Ordering::Acquire) && Instant::now() < deadline {
            match self.available() {
                Ok(n) if n > 0 => {
                    let _ = self.read(&mut scratch);
                }
                _ => std::thread::sleep(Duration::from_millis(5)),
            }
        }
    }
}

/// The master side as the generic host sees it: something it can write input to.
pub(super) struct Master(Arc<Conpty>);

impl io::Write for Master {
    fn write(&mut self, data: &[u8]) -> io::Result<usize> {
        if data.is_empty() {
            return Ok(0);
        }
        let mut written = 0u32;
        let ok = unsafe {
            WriteFile(
                self.0.input.0,
                data.as_ptr(),
                data.len().min(u32::MAX as usize) as u32,
                &mut written,
                std::ptr::null_mut(),
            )
        };
        if ok == 0 {
            Err(io::Error::last_os_error())
        } else {
            Ok(written as usize)
        }
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// What it takes to stop the shell and everything it started.
pub(super) struct Control {
    process: Owned,
    job: Owned,
}

impl Control {
    fn terminate(&self) {
        unsafe {
            if self.job.is_valid() {
                TerminateJobObject(self.job.0, 1);
            }
            if self.process.is_valid() {
                TerminateProcess(self.process.0, 1);
            }
        }
    }

    fn exit_code(&self) -> Option<i32> {
        if !self.process.is_valid() {
            return None;
        }
        unsafe {
            if WaitForSingleObject(self.process.0, 0) != WAIT_OBJECT_0 {
                return None;
            }
            let mut code = 0u32;
            if GetExitCodeProcess(self.process.0, &mut code) == 0 {
                return None;
            }
            // Exit codes are 32 bits; NTSTATUS-style codes (0xC000013A) read as negative.
            Some(code as i32)
        }
    }
}

pub(super) fn ensure_supported() -> Result<(), PtyError> {
    Ok(())
}

fn env_lookup(name: &str) -> Option<String> {
    std::env::var(name).ok()
}

fn wide(value: &std::ffi::OsStr) -> Vec<u16> {
    value.encode_wide().collect()
}

fn nul_terminated(mut value: Vec<u16>) -> Vec<u16> {
    value.push(0);
    value
}

/// `KEY=value\0KEY=value\0\0`, UTF-16, sorted.
fn environment_block() -> Vec<u16> {
    let mut block = Vec::new();
    for (name, value) in winargs::terminal_environment(env_lookup) {
        block.extend(format!("{name}={value}").encode_utf16());
        block.push(0);
    }
    block.push(0);
    block
}

fn create_pipe() -> Result<(Owned, Owned), PtyError> {
    let mut read: HANDLE = std::ptr::null_mut();
    let mut write: HANDLE = std::ptr::null_mut();
    // No security attributes: the handles are not inheritable, so the shell
    // never gets our ends of the pipes.
    let ok = unsafe { CreatePipe(&mut read, &mut write, std::ptr::null(), 64 * 1024) };
    if ok == 0 {
        return Err(PtyError::Io(io::Error::last_os_error()));
    }
    Ok((Owned(read), Owned(write)))
}

fn coord(size: TerminalSize) -> COORD {
    COORD {
        X: size.cols.min(i16::MAX as u16) as i16,
        Y: size.rows.min(i16::MAX as u16) as i16,
    }
}

fn hresult_error(what: &str, hresult: i32) -> PtyError {
    PtyError::Io(io::Error::other(format!(
        "{what} failed (HRESULT 0x{:08X}); ConPTY needs Windows 10 1809 or later",
        hresult as u32
    )))
}

/// Owns an initialised `PROC_THREAD_ATTRIBUTE_LIST` and frees it.
struct AttributeList {
    // `usize` elements give the 8-byte alignment the list requires.
    storage: Vec<usize>,
}

impl AttributeList {
    fn with_pseudoconsole(hpc: HPCON) -> Result<Self, PtyError> {
        let mut bytes = 0usize;
        // The first call only reports the size; it is expected to "fail".
        unsafe { InitializeProcThreadAttributeList(std::ptr::null_mut(), 1, 0, &mut bytes) };
        if bytes == 0 {
            return Err(PtyError::Io(io::Error::last_os_error()));
        }
        let mut list = Self {
            storage: vec![0usize; bytes.div_ceil(size_of::<usize>())],
        };
        if unsafe { InitializeProcThreadAttributeList(list.pointer(), 1, 0, &mut bytes) } == 0 {
            return Err(PtyError::Io(io::Error::last_os_error()));
        }
        let ok = unsafe {
            UpdateProcThreadAttribute(
                list.pointer(),
                0,
                PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE as usize,
                hpc as *const c_void,
                size_of::<HPCON>(),
                std::ptr::null_mut(),
                std::ptr::null(),
            )
        };
        if ok == 0 {
            return Err(PtyError::Io(io::Error::last_os_error()));
        }
        Ok(list)
    }

    fn pointer(&mut self) -> *mut c_void {
        self.storage.as_mut_ptr().cast()
    }
}

impl Drop for AttributeList {
    fn drop(&mut self) {
        unsafe { DeleteProcThreadAttributeList(self.pointer()) };
    }
}

pub(super) fn spawn(command: &CommandSpec, size: TerminalSize) -> Result<SpawnedPty, PtyError> {
    let program = wide(command.program.as_os_str());
    let args: Vec<Vec<u16>> = command.args.iter().map(|arg| wide(arg)).collect();
    let mut line = winargs::command_line(&program, &args);
    if line.len() > MAX_COMMAND_LINE {
        return Err(PtyError::InvalidCommand("command line is too long"));
    }
    line.push(0);
    let program = nul_terminated(program);
    let environment = environment_block();
    // Without an explicit directory the shell would start wherever the daemon
    // happens to be; the account's profile folder is what a person expects.
    let directory = command
        .cwd
        .as_ref()
        .map(|cwd| nul_terminated(wide(cwd.as_os_str())))
        .or_else(|| {
            std::env::var_os("USERPROFILE")
                .filter(|value| std::path::Path::new(value).is_absolute())
                .map(|value| nul_terminated(wide(&value)))
        });

    let (input_read, input_write) = create_pipe()?;
    let (output_read, output_write) = create_pipe()?;
    let mut hpc: HPCON = 0;
    let hresult =
        unsafe { CreatePseudoConsole(coord(size), input_read.0, output_write.0, 0, &mut hpc) };
    if hresult < 0 {
        return Err(hresult_error("CreatePseudoConsole", hresult));
    }
    // The pseudo-console holds its own references to these two ends.
    drop(input_read);
    drop(output_write);
    let conpty = Conpty {
        hpc,
        input: input_write,
        output: output_read,
    };

    let mut attributes = AttributeList::with_pseudoconsole(hpc)?;
    let mut startup: STARTUPINFOEXW = unsafe { std::mem::zeroed() };
    startup.StartupInfo.cb = size_of::<STARTUPINFOEXW>() as u32;
    // Keep the zeroed standard handles explicit. Otherwise Windows can
    // duplicate the host's redirected streams into the ConPTY client.
    startup.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
    startup.lpAttributeList = attributes.pointer();
    let mut info: PROCESS_INFORMATION = unsafe { std::mem::zeroed() };
    let created = unsafe {
        CreateProcessW(
            program.as_ptr(),
            line.as_mut_ptr(),
            std::ptr::null(),
            std::ptr::null(),
            0,
            EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT | CREATE_SUSPENDED,
            environment.as_ptr().cast(),
            directory
                .as_ref()
                .map_or(std::ptr::null(), |directory| directory.as_ptr()),
            std::ptr::addr_of!(startup.StartupInfo),
            &mut info,
        )
    };
    if created == 0 {
        return Err(PtyError::Io(io::Error::last_os_error()));
    }
    let thread = Owned(info.hThread);
    let mut control = Control {
        process: Owned(info.hProcess),
        job: Owned::none(),
    };

    // Created suspended so it is in the job before it can start anything of its own.
    let job = unsafe { CreateJobObjectW(std::ptr::null(), std::ptr::null()) };
    control.job = Owned(job);
    if !control.job.is_valid() {
        let error = io::Error::last_os_error();
        control.terminate();
        return Err(PtyError::Io(error));
    }
    let mut limits: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = unsafe { std::mem::zeroed() };
    limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    let limited = unsafe {
        SetInformationJobObject(
            control.job.0,
            JobObjectExtendedLimitInformation,
            std::ptr::addr_of!(limits).cast(),
            size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
        )
    };
    let assigned =
        limited != 0 && unsafe { AssignProcessToJobObject(control.job.0, control.process.0) } != 0;
    if !assigned {
        let error = io::Error::last_os_error();
        control.terminate();
        return Err(PtyError::Io(error));
    }
    if unsafe { ResumeThread(thread.0) } == u32::MAX {
        let error = io::Error::last_os_error();
        control.terminate();
        return Err(PtyError::Io(error));
    }
    drop(thread);
    drop(attributes);

    Ok(SpawnedPty {
        master: Master(Arc::new(conpty)),
        control,
        pid: info.dwProcessId as i32,
    })
}

pub(super) fn resize(session: &SessionInner, size: TerminalSize) -> Result<(), PtyError> {
    let master = session.master.lock().unwrap_or_else(|e| e.into_inner());
    let master = master
        .as_ref()
        .ok_or(PtyError::SessionClosed(session.status()))?;
    let hresult = unsafe { ResizePseudoConsole(master.0.hpc, coord(size)) };
    if hresult < 0 {
        return Err(hresult_error("ResizePseudoConsole", hresult));
    }
    Ok(())
}

pub(super) fn is_closed_error(error: &io::Error) -> bool {
    matches!(
        error.raw_os_error(),
        Some(code) if code as u32 == ERROR_BROKEN_PIPE || code as u32 == ERROR_NO_DATA
    )
}

pub(super) fn signal_terminate(session: &SessionInner) {
    session.control.terminate();
}

pub(super) fn terminate_and_reap(session: &SessionInner) {
    session.control.terminate();
    // Give the kernel a moment to finish tearing the process down.
    unsafe { WaitForSingleObject(session.control.process.0, 2_000) };
}

pub(super) fn reader_loop(session: Arc<SessionInner>) {
    let conpty = match session
        .master
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .as_ref()
        .map(|master| Arc::clone(&master.0))
    {
        Some(conpty) => conpty,
        None => return,
    };
    let mut buffer = [0u8; 8192];
    loop {
        if session.cancellation.is_cancelled() {
            session.request_stop(StopReason::Cancelled);
        }
        if let Some(reason) = session.expired() {
            session.request_stop(reason);
        }
        if session.stop.load(Ordering::Acquire) {
            terminate_and_reap(&session);
            let status = match session.take_stop_reason() {
                Some(StopReason::Closed) | None => SessionStatus::Closed,
                Some(StopReason::Cancelled) => SessionStatus::Cancelled,
                Some(StopReason::TimedOut { idle }) => SessionStatus::TimedOut { idle },
                Some(StopReason::OutputLimitExceeded) => SessionStatus::OutputLimitExceeded,
            };
            session.set_status(status);
            return;
        }

        match conpty.available() {
            Ok(0) => {}
            Ok(_) => {
                match conpty.read(&mut buffer) {
                    Ok(0) => {}
                    Ok(bytes) => {
                        if !session.append_output(&buffer[..bytes]) {
                            session.request_stop(StopReason::OutputLimitExceeded);
                        }
                    }
                    Err(_) => return fail(&session),
                }
                // More may be waiting; do not sleep on a busy stream.
                continue;
            }
            // The console host went away: nothing more will ever arrive.
            Err(error) if is_closed_error(&error) => return finish(&session, &conpty),
            Err(_) => return fail(&session),
        }

        if session.control.exit_code().is_some() {
            return finish(&session, &conpty);
        }
        std::thread::sleep(Duration::from_millis(10));
    }
}

/// The shell is gone: collect what it printed last, then record how it ended.
fn finish(session: &SessionInner, conpty: &Conpty) {
    let mut buffer = [0u8; 8192];
    let mut quiet = 0;
    // The console host flushes a little after the process exits.
    while quiet < 4 {
        match conpty.available() {
            Ok(n) if n > 0 => match conpty.read(&mut buffer) {
                Ok(bytes) if bytes > 0 => {
                    session.append_output(&buffer[..bytes]);
                    quiet = 0;
                }
                _ => quiet += 1,
            },
            Err(_) => break,
            _ => {
                quiet += 1;
                std::thread::sleep(Duration::from_millis(25));
            }
        }
    }
    // Make sure nothing the shell left behind keeps running.
    terminate_and_reap(session);
    let status = match session.control.exit_code() {
        Some(code) => SessionStatus::Exited {
            code: Some(code),
            signal: None,
        },
        None => SessionStatus::IoError,
    };
    session.set_status(status);
}

fn fail(session: &SessionInner) {
    session.set_status(SessionStatus::IoError);
    terminate_and_reap(session);
}
