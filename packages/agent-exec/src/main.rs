mod cgroup;
mod client;
mod gate_client;
mod json;
mod lease;
mod protocol;
mod server;
#[cfg(test)]
mod tests;

use std::collections::HashSet;
use std::env;
use std::fs;
use std::io;
use std::os::fd::{AsRawFd, FromRawFd};
use std::os::unix::net::UnixListener;
use std::process::ExitCode;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::thread;
use std::time::Duration;

use crate::client::{DEFAULT_CONTROL_SOCKET, run_client};
use crate::gate_client::GateClient;
use crate::lease::{LeaseConfig, LeaseManager};
use crate::protocol::FrameWriter;
use crate::server::Server;

const MAX_CONCURRENT_CONNS: usize = 64;

static SHUTDOWN_SIGNALED: AtomicBool = AtomicBool::new(false);

const SIGINT: i32 = 2;
const SIGTERM: i32 = 15;
const F_GETFD: i32 = 1;
const F_SETFD: i32 = 2;
const FD_CLOEXEC: i32 = 1;

unsafe extern "C" {
    fn signal(sig: i32, handler: extern "C" fn(i32)) -> usize;
    fn fcntl(fd: i32, cmd: i32, ...) -> i32;
}

extern "C" fn handle_shutdown_signal(_sig: i32) {
    SHUTDOWN_SIGNALED.store(true, Ordering::Release);
}

fn usage() {
    eprint!(
        "Usage:\n  \
         agent-exec [--reason \"why\"] [--socket PATH] <container> <command> [args...]\n  \
         agent-exec serve [--socket PATH] [--gate-socket PATH] [--exec-bin PATH] [--allowed-containers LIST]\n\
         \n\
         Runs <command> inside a serverone container after Telegram approval.\n\
         If no lease is active for <container>, blocks waiting for Telegram approval\n\
         (Approve once, Approve 5m, Approve 15m, or Deny).\n"
    );
}

fn main() -> ExitCode {
    let args: Vec<String> = env::args().collect();
    if args.len() < 2 {
        usage();
        return ExitCode::from(2);
    }
    if args[1] == "-h" || args[1] == "--help" {
        usage();
        return ExitCode::SUCCESS;
    }
    if args[1] == "serve" {
        return run_serve(&args[2..]);
    }

    let mut socket_path = env::var("AGENT_EXEC_SOCKET")
        .ok()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| DEFAULT_CONTROL_SOCKET.to_owned());
    let mut reason = String::new();

    // Parse leading flags manually so flags after <container> <command> are
    // passed untouched to the container command.
    let mut i = 1;
    while i < args.len() {
        let a = args[i].as_str();
        if a == "--" {
            i += 1;
            break;
        } else if a == "--reason" {
            if i + 1 >= args.len() {
                eprintln!("agent-exec: --reason requires a value");
                usage();
                return ExitCode::from(2);
            }
            reason = args[i + 1].clone();
            i += 2;
        } else if let Some(v) = a.strip_prefix("--reason=") {
            reason = v.to_owned();
            i += 1;
        } else if a == "--socket" {
            if i + 1 >= args.len() {
                eprintln!("agent-exec: --socket requires a value");
                usage();
                return ExitCode::from(2);
            }
            socket_path = args[i + 1].clone();
            i += 2;
        } else if let Some(v) = a.strip_prefix("--socket=") {
            socket_path = v.to_owned();
            i += 1;
        } else if a.starts_with('-') {
            eprintln!("agent-exec: unknown flag {a:?}");
            usage();
            return ExitCode::from(2);
        } else {
            break;
        }
    }

    let rest = &args[i..];
    if rest.len() < 2 {
        usage();
        return ExitCode::from(2);
    }
    let code = run_client(&socket_path, &reason, &rest[0], &rest[1..]);
    ExitCode::from((code & 0xff) as u8)
}

fn run_serve(args: &[String]) -> ExitCode {
    let mut socket_path = DEFAULT_CONTROL_SOCKET.to_owned();
    let mut gate_socket = "/run/telegram-gate/agent-exec/gate.sock".to_owned();
    let mut exec_bin = "/run/current-system/sw/bin/exec-in-container".to_owned();
    let mut allowed_csv = String::new();

    let mut i = 0;
    while i < args.len() {
        let a = args[i].as_str();
        let next_val = |idx: usize, name: &str| -> Result<String, ExitCode> {
            if idx + 1 >= args.len() {
                eprintln!("agent-exec serve: {name} requires a value");
                return Err(ExitCode::from(2));
            }
            Ok(args[idx + 1].clone())
        };
        if a == "--socket" {
            match next_val(i, "--socket") {
                Ok(v) => socket_path = v,
                Err(c) => return c,
            }
            i += 2;
        } else if let Some(v) = a.strip_prefix("--socket=") {
            socket_path = v.to_owned();
            i += 1;
        } else if a == "--gate-socket" {
            match next_val(i, "--gate-socket") {
                Ok(v) => gate_socket = v,
                Err(c) => return c,
            }
            i += 2;
        } else if let Some(v) = a.strip_prefix("--gate-socket=") {
            gate_socket = v.to_owned();
            i += 1;
        } else if a == "--exec-bin" {
            match next_val(i, "--exec-bin") {
                Ok(v) => exec_bin = v,
                Err(c) => return c,
            }
            i += 2;
        } else if let Some(v) = a.strip_prefix("--exec-bin=") {
            exec_bin = v.to_owned();
            i += 1;
        } else if a == "--allowed-containers" {
            match next_val(i, "--allowed-containers") {
                Ok(v) => allowed_csv = v,
                Err(c) => return c,
            }
            i += 2;
        } else if let Some(v) = a.strip_prefix("--allowed-containers=") {
            allowed_csv = v.to_owned();
            i += 1;
        } else if a == "-h" || a == "--help" {
            usage();
            return ExitCode::SUCCESS;
        } else {
            eprintln!("agent-exec serve: unknown flag {a:?}");
            return ExitCode::from(2);
        }
    }

    let allowed_containers: HashSet<String> = allowed_csv
        .split(',')
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
        .collect();

    let listener = match systemd_listener() {
        Some(ln) => ln,
        None => {
            let _ = fs::remove_file(&socket_path);
            match UnixListener::bind(&socket_path) {
                Ok(ln) => ln,
                Err(e) => {
                    eprintln!("agent-exec: listen {socket_path}: {e}");
                    return ExitCode::FAILURE;
                }
            }
        }
    };

    if let Err(e) = listener.set_nonblocking(true) {
        eprintln!("agent-exec: set_nonblocking: {e}");
        return ExitCode::FAILURE;
    }

    unsafe {
        signal(SIGINT, handle_shutdown_signal);
        signal(SIGTERM, handle_shutdown_signal);
    }

    let srv = Arc::new(Server {
        exec_bin,
        allowed_containers,
        leases: LeaseManager::new(LeaseConfig {
            gate: GateClient::unix(&gate_socket),
            request_ttl: Duration::from_secs(120),
            deny_cooldown: Duration::from_secs(60),
            now: None,
        }),
    });

    let shutdown = Arc::new(AtomicBool::new(false));
    eprintln!(
        "agent-exec: listening on {:?} (gate={gate_socket})",
        listener.local_addr().ok()
    );

    let active_conns = Arc::new(AtomicUsize::new(0));
    let mut handles = Vec::new();
    while !SHUTDOWN_SIGNALED.load(Ordering::Acquire) {
        match listener.accept() {
            Ok((stream, _)) => {
                let _ = stream.set_nonblocking(false);
                if active_conns.fetch_add(1, Ordering::AcqRel) >= MAX_CONCURRENT_CONNS {
                    active_conns.fetch_sub(1, Ordering::AcqRel);
                    let _ =
                        FrameWriter::new(stream).write_exit(1, "too many concurrent connections");
                    continue;
                }
                let srv_c = Arc::clone(&srv);
                let shutdown_c = Arc::clone(&shutdown);
                let active_c = Arc::clone(&active_conns);
                handles.push(thread::spawn(move || {
                    struct ActiveGuard(Arc<AtomicUsize>);
                    impl Drop for ActiveGuard {
                        fn drop(&mut self) {
                            self.0.fetch_sub(1, Ordering::AcqRel);
                        }
                    }
                    let _guard = ActiveGuard(active_c);
                    srv_c.handle_conn(&shutdown_c, stream);
                }));
                handles.retain(|h| !h.is_finished());
            }
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                thread::sleep(Duration::from_millis(25));
            }
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) => {
                eprintln!("agent-exec: accept error: {e}");
                thread::sleep(Duration::from_millis(50));
            }
        }
    }

    shutdown.store(true, Ordering::Release);
    for h in handles {
        let _ = h.join();
    }
    ExitCode::SUCCESS
}

fn systemd_listener() -> Option<UnixListener> {
    let pid_str = env::var("LISTEN_PID").ok()?;
    let fds_str = env::var("LISTEN_FDS").ok()?;
    let pid: u32 = pid_str.parse().ok()?;
    if pid != std::process::id() {
        return None;
    }
    let nfds: i32 = fds_str.parse().ok()?;
    if nfds <= 0 {
        return None;
    }
    // SAFETY: systemd passes the first listening socket on fd 3 when
    // LISTEN_PID matches our PID and LISTEN_FDS >= 1.
    let ln = unsafe { UnixListener::from_raw_fd(3) };
    let fd = ln.as_raw_fd();
    unsafe {
        let flags = fcntl(fd, F_GETFD);
        if flags >= 0 {
            let _ = fcntl(fd, F_SETFD, flags | FD_CLOEXEC);
        }
    }
    Some(ln)
}
