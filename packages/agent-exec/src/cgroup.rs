use std::fs::{self, File, OpenOptions};
use std::io;
use std::os::fd::{AsRawFd, RawFd};
use std::os::unix::fs::OpenOptionsExt;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::thread;
use std::time::Duration;

static CGROUP_SEQ: AtomicU64 = AtomicU64::new(0);

pub struct ProcCgroup {
    dir: PathBuf,
    procs_file: Option<File>,
}

/// Creates a per-invocation cgroup v2 directory under the current process's
/// delegated cgroup so Revoke/expiry/disconnect can atomically kill all
/// descendants via `cgroup.kill` (even across setsid/setpgid/double-fork).
/// Returns `None` if cgroup v2 delegation is unavailable (e.g. unit tests).
pub fn create_proc_cgroup() -> Option<ProcCgroup> {
    let raw = fs::read_to_string("/proc/self/cgroup").ok()?;
    let rel = raw
        .lines()
        .find_map(|line| line.strip_prefix("0::"))?
        .trim();
    if rel.is_empty() {
        return None;
    }
    let parent = PathBuf::from("/sys/fs/cgroup").join(rel.trim_start_matches('/'));
    let seq = CGROUP_SEQ.fetch_add(1, Ordering::Relaxed) + 1;
    let dir = parent.join(format!("exec-{}-{seq}", std::process::id()));
    if fs::create_dir(&dir).is_err() {
        return None;
    }
    let procs_path = dir.join("cgroup.procs");
    let procs_file = match OpenOptions::new()
        .write(true)
        .custom_flags(0o2000000) // O_CLOEXEC
        .open(&procs_path)
    {
        Ok(f) => f,
        Err(_) => {
            let _ = fs::remove_dir(&dir);
            return None;
        }
    };
    Some(ProcCgroup {
        dir,
        procs_file: Some(procs_file),
    })
}

impl ProcCgroup {
    pub fn procs_fd(&self) -> Option<RawFd> {
        self.procs_file.as_ref().map(|f| f.as_raw_fd())
    }

    pub fn close_procs_fd(&mut self) {
        self.procs_file = None;
    }

    pub fn kill(&self) {
        let _ = fs::write(self.dir.join("cgroup.kill"), b"1");
    }

    pub fn cleanup(&mut self) {
        self.close_procs_fd();
        // Kill any backgrounded descendants so nothing outlives the invocation
        // or escapes a later Revoke, then wait briefly for cgroup reaping.
        self.kill();
        for _ in 0..20 {
            match fs::remove_dir(&self.dir) {
                Ok(()) => return,
                Err(e) if e.kind() == io::ErrorKind::NotFound => return,
                Err(e) if e.raw_os_error() == Some(16) => {
                    // EBUSY: cgroup still reaping
                    thread::sleep(Duration::from_millis(10));
                }
                Err(_) => return,
            }
        }
    }
}

impl Drop for ProcCgroup {
    fn drop(&mut self) {
        self.cleanup();
    }
}
