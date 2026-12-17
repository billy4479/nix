use std::collections::HashSet;
use std::io::{self, Read, Write};
use std::net::Shutdown;
use std::os::fd::AsRawFd;
use std::os::unix::net::UnixStream;
use std::os::unix::process::{CommandExt, ExitStatusExt};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, mpsc};
use std::thread;
use std::time::Duration;

use crate::cgroup::{ProcCgroup, create_proc_cgroup};
use crate::lease::LeaseManager;
use crate::protocol::{
    FRAME_READY, FRAME_START, FRAME_STATUS, FRAME_STDERR, FRAME_STDIN, FRAME_STDIN_EOF,
    FRAME_STDOUT, FrameWriter, StartRequest, read_frame,
};

#[repr(C)]
struct PollFd {
    fd: i32,
    events: i16,
    revents: i16,
}

unsafe extern "C" {
    fn setpgid(pid: i32, pgid: i32) -> i32;
    fn kill(pid: i32, sig: i32) -> i32;
    fn write(fd: i32, buf: *const std::ffi::c_void, count: usize) -> isize;
    fn poll(fds: *mut PollFd, nfds: usize, timeout: i32) -> i32;
}

const SIGKILL: i32 = 9;
const POLLERR: i16 = 0x0008;
const POLLHUP: i16 = 0x0010;
const POLLRDHUP: i16 = 0x2000;

pub struct Server {
    pub exec_bin: String,
    pub allowed_containers: HashSet<String>,
    pub leases: Arc<LeaseManager>,
}

struct ProcControl {
    exited: bool,
    killed: bool,
    stop_reason: Option<String>,
    pid: Option<u32>,
    cgroup: Option<ProcCgroup>,
}

impl ProcControl {
    fn kill_now(&mut self, reason: Option<&str>) {
        if self.exited {
            return;
        }
        self.killed = true;
        if let Some(r) = reason {
            if self.stop_reason.is_none() {
                self.stop_reason = Some(r.to_owned());
            }
        }
        if let Some(cg) = &self.cgroup {
            cg.kill();
        }
        if let Some(pid) = self.pid {
            unsafe {
                kill(-(pid as i32), SIGKILL);
            }
        }
    }
}

struct CancelSignal {
    flag: AtomicBool,
    mu: Mutex<bool>,
    cv: Condvar,
}

impl CancelSignal {
    fn new() -> Arc<Self> {
        Arc::new(Self {
            flag: AtomicBool::new(false),
            mu: Mutex::new(false),
            cv: Condvar::new(),
        })
    }

    fn cancel(&self) {
        self.flag.store(true, Ordering::Release);
        let mut done = self.mu.lock().unwrap_or_else(|e| e.into_inner());
        *done = true;
        self.cv.notify_all();
    }

    fn is_cancelled(&self) -> bool {
        self.flag.load(Ordering::Acquire)
    }

    fn wait_cancelled(&self) {
        let mut done = self.mu.lock().unwrap_or_else(|e| e.into_inner());
        while !*done {
            done = self.cv.wait(done).unwrap_or_else(|e| e.into_inner());
        }
    }
}

impl Server {
    pub fn is_allowed(&self, container: &str) -> bool {
        self.allowed_containers.contains(container)
    }

    pub fn handle_conn(&self, shutdown: &Arc<AtomicBool>, mut conn: UnixStream) {
        let Ok(write_conn) = conn.try_clone() else {
            return;
        };
        let Ok(shutdown_conn) = conn.try_clone() else {
            return;
        };
        let fw = Arc::new(FrameWriter::new(write_conn));

        let _ = conn.set_read_timeout(Some(Duration::from_secs(5)));
        let Ok((kind, payload)) = read_frame(&mut conn) else {
            return;
        };
        let _ = conn.set_read_timeout(None);
        if kind != FRAME_START {
            let _ = fw.write_exit(2, "expected start frame");
            return;
        }
        let req = match StartRequest::from_json(&payload) {
            Ok(r) => r,
            Err(_) => {
                let _ = fw.write_exit(2, "invalid start request");
                return;
            }
        };
        if req.container.is_empty() || req.args.is_empty() {
            let _ = fw.write_exit(2, "container and command are required");
            return;
        }
        if !self.is_allowed(&req.container) {
            let _ = fw.write_exit(1, format!("container {:?} is not allowed", req.container));
            return;
        }

        let cancel = CancelSignal::new();
        let ready = Arc::new(AtomicBool::new(false));
        let (stdin_tx, stdin_rx) = mpsc::sync_channel::<Vec<u8>>(32);

        // Continuously read frames from conn so client disconnect cancels
        // immediately, even while waiting for Telegram approval or when the
        // child never reads stdin.
        {
            let cancel_r = Arc::clone(&cancel);
            let ready_r = Arc::clone(&ready);
            thread::spawn(move || {
                let mut stdin_tx = Some(stdin_tx);
                loop {
                    match read_frame(&mut conn) {
                        Ok((k, p)) => {
                            if !ready_r.load(Ordering::Acquire) {
                                cancel_r.cancel();
                                return;
                            }
                            match k {
                                FRAME_STDIN => {
                                    if !p.is_empty() {
                                        let mut pending = Some(p);
                                        while let Some(chunk) = pending.take() {
                                            let Some(tx) = &stdin_tx else {
                                                break;
                                            };
                                            match tx.try_send(chunk) {
                                                Ok(()) => {}
                                                Err(mpsc::TrySendError::Disconnected(_)) => {
                                                    stdin_tx = None;
                                                }
                                                Err(mpsc::TrySendError::Full(chunk)) => {
                                                    if cancel_r.is_cancelled() {
                                                        return;
                                                    }
                                                    // Keep monitoring peer disconnect even while
                                                    // child stdin is backpressured.
                                                    let mut pfd = PollFd {
                                                        fd: conn.as_raw_fd(),
                                                        events: POLLRDHUP,
                                                        revents: 0,
                                                    };
                                                    let rc = unsafe { poll(&mut pfd, 1, 25) };
                                                    if rc > 0
                                                        && (pfd.revents
                                                            & (POLLHUP | POLLERR | POLLRDHUP))
                                                            != 0
                                                    {
                                                        cancel_r.cancel();
                                                        return;
                                                    }
                                                    pending = Some(chunk);
                                                }
                                            }
                                        }
                                    }
                                }
                                FRAME_STDIN_EOF => {
                                    stdin_tx = None;
                                }
                                _ => {
                                    cancel_r.cancel();
                                    return;
                                }
                            }
                        }
                        Err(_) => {
                            cancel_r.cancel();
                            return;
                        }
                    }
                }
            });
        }

        // Propagate server shutdown into this connection's cancel signal.
        let conn_done = Arc::new(AtomicBool::new(false));
        {
            let shutdown_w = Arc::clone(shutdown);
            let cancel_w = Arc::clone(&cancel);
            let done_w = Arc::clone(&conn_done);
            thread::spawn(move || {
                while !done_w.load(Ordering::Acquire) {
                    if shutdown_w.load(Ordering::Acquire) {
                        cancel_w.cancel();
                        return;
                    }
                    thread::sleep(std::time::Duration::from_millis(50));
                }
            });
        }

        struct DoneGuard(Arc<AtomicBool>, Arc<CancelSignal>, UnixStream);
        impl Drop for DoneGuard {
            fn drop(&mut self) {
                self.0.store(true, Ordering::Release);
                self.1.cancel();
                // Unblock the detached frame reader thread immediately so
                // lingering clients cannot leak threads or FDs.
                let _ = self.2.shutdown(Shutdown::Both);
            }
        }
        let _done_guard = DoneGuard(Arc::clone(&conn_done), Arc::clone(&cancel), shutdown_conn);

        let cmd_display = format_command(&req.args);
        let grant = match self.leases.ensure_approved(
            &req.container,
            &cmd_display,
            &req.reason,
            &cancel.flag,
            || {
                let _ = fw.write_frame(
                    FRAME_STATUS,
                    b"agent-exec: waiting for Telegram approval...\n",
                );
            },
        ) {
            Ok(g) => g,
            Err(err) => {
                eprintln!(
                    "denied container={} cmd={:?} reason={:?} err={}",
                    req.container, cmd_display, req.reason, err
                );
                let _ = fw.write_exit(77, err);
                return;
            }
        };

        ready.store(true, Ordering::Release);
        if fw.write_frame(FRAME_READY, &[]).is_err() {
            return;
        }

        let proc_ctrl = Arc::new(Mutex::new(ProcControl {
            exited: false,
            killed: false,
            stop_reason: None,
            pid: None,
            cgroup: create_proc_cgroup(),
        }));

        // Register kill callback BEFORE spawning so a concurrent Revoke cannot
        // slip through between EnsureApproved and child start.
        let kill_ctrl = Arc::clone(&proc_ctrl);
        let proc_id = match self.leases.register_proc(
            &req.container,
            &grant,
            Box::new(move |reason: &str| {
                let mut guard = kill_ctrl.lock().unwrap_or_else(|e| e.into_inner());
                guard.kill_now(Some(reason));
            }),
        ) {
            Ok(id) => id,
            Err(err) => {
                let _ = fw.write_exit(77, err);
                return;
            }
        };

        struct UnregisterGuard<'a> {
            leases: &'a LeaseManager,
            container: &'a str,
            proc_id: usize,
        }
        impl Drop for UnregisterGuard<'_> {
            fn drop(&mut self) {
                self.leases.unregister_proc(self.container, self.proc_id);
            }
        }
        let _unreg = UnregisterGuard {
            leases: &self.leases,
            container: &req.container,
            proc_id,
        };

        // Kill child if client disconnects or server shuts down.
        {
            let cancel_k = Arc::clone(&cancel);
            let ctrl_k = Arc::clone(&proc_ctrl);
            thread::spawn(move || {
                cancel_k.wait_cancelled();
                let mut guard = ctrl_k.lock().unwrap_or_else(|e| e.into_inner());
                guard.kill_now(None);
            });
        }

        let mut cmd = Command::new(&self.exec_bin);
        cmd.arg(&req.container)
            .args(&req.args)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());

        let mut child = {
            let mut guard = proc_ctrl.lock().unwrap_or_else(|e| e.into_inner());
            if guard.killed || cancel.is_cancelled() {
                let reason = guard.stop_reason.clone();
                guard.exited = true;
                drop(guard);
                if let Some(r) = reason {
                    let _ = fw.write_exit(77, format!("container exec lease {r}"));
                }
                return;
            }
            let procs_fd = guard.cgroup.as_ref().and_then(|cg| cg.procs_fd());
            // SAFETY: pre_exec only calls async-signal-safe syscalls (setpgid, write).
            unsafe {
                cmd.pre_exec(move || {
                    if setpgid(0, 0) != 0 {
                        return Err(io::Error::last_os_error());
                    }
                    if let Some(fd) = procs_fd {
                        if write(fd, b"0\n".as_ptr().cast(), 2) != 2 {
                            return Err(io::Error::last_os_error());
                        }
                    }
                    Ok(())
                });
            }
            match cmd.spawn() {
                Ok(c) => {
                    guard.pid = Some(c.id());
                    if let Some(cg) = guard.cgroup.as_mut() {
                        cg.close_procs_fd();
                    }
                    c
                }
                Err(err) => {
                    guard.exited = true;
                    drop(guard);
                    eprintln!(
                        "start failed container={} cmd={:?} err={}",
                        req.container, cmd_display, err
                    );
                    let _ = fw.write_exit(126, format!("failed to start {}: {err}", self.exec_bin));
                    return;
                }
            }
        };

        let child_stdin = child.stdin.take();
        let child_stdout = child.stdout.take();
        let child_stderr = child.stderr.take();

        // Forward stdin frames to child stdin.
        let stdin_handle = thread::spawn(move || {
            let Some(mut w) = child_stdin else {
                return;
            };
            while let Ok(chunk) = stdin_rx.recv() {
                if w.write_all(&chunk).is_err() {
                    return;
                }
            }
        });

        let fw_out = Arc::clone(&fw);
        let stdout_handle = thread::spawn(move || {
            if let Some(r) = child_stdout {
                pump_stream(r, &fw_out, FRAME_STDOUT);
            }
        });

        let fw_err = Arc::clone(&fw);
        let stderr_handle = thread::spawn(move || {
            if let Some(r) = child_stderr {
                pump_stream(r, &fw_err, FRAME_STDERR);
            }
        });

        let wait_res = child.wait();
        let stop_reason = {
            let mut guard = proc_ctrl.lock().unwrap_or_else(|e| e.into_inner());
            guard.exited = true;
            guard.pid = None;
            // Dropping cgroup runs cgroup.kill + rmdir immediately so any
            // backgrounded descendants close inherited stdout/stderr pipes
            // and cannot outlive the command or block pipe draining.
            guard.cgroup = None;
            guard.stop_reason.clone()
        };
        let _ = stdout_handle.join();
        let _ = stderr_handle.join();

        // Release stdin thread (don't block if conn is still open until exit frame).
        drop(stdin_handle);

        let (code, err_msg) = if let Some(reason) = stop_reason {
            (137, format!("terminated: container exec lease {reason}"))
        } else {
            match wait_res {
                Ok(status) => {
                    if let Some(c) = status.code() {
                        (c, String::new())
                    } else if let Some(sig) = status.signal() {
                        (128 + sig, String::new())
                    } else {
                        (128, String::new())
                    }
                }
                Err(e) => (1, e.to_string()),
            }
        };

        eprintln!(
            "exec container={} leased={} exit={} cmd={:?} reason={:?}",
            req.container, grant.leased, code, cmd_display, req.reason
        );
        let _ = fw.write_exit(code, err_msg);
    }
}

fn pump_stream<R: Read>(mut r: R, fw: &FrameWriter<UnixStream>, kind: u8) {
    let mut buf = [0u8; 32 * 1024];
    loop {
        match r.read(&mut buf) {
            Ok(0) => return,
            Ok(n) => {
                if fw.write_frame(kind, &buf[..n]).is_err() {
                    return;
                }
            }
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(_) => return,
        }
    }
}

pub fn format_command(args: &[String]) -> String {
    args.iter()
        .map(|arg| {
            if arg.is_empty()
                || arg
                    .chars()
                    .any(|c| matches!(c, ' ' | '\t' | '\n' | '\'' | '"' | '\\' | '$' | '`'))
            {
                format!("{arg:?}")
            } else {
                arg.clone()
            }
        })
        .collect::<Vec<_>>()
        .join(" ")
}
