use std::ffi::{CString, OsStr};
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::path::Path;

pub const MS_RDONLY: usize = 1;
pub const MS_NOSUID: usize = 2;
pub const MS_NODEV: usize = 4;
pub const MS_NOEXEC: usize = 8;
pub const MS_REMOUNT: usize = 32;
pub const MS_BIND: usize = 4096;
pub const MS_REC: usize = 16384;
pub const MS_PRIVATE: usize = 1 << 18;

pub const MNT_DETACH: i32 = 2;
pub const CLONE_NEWUTS: i32 = 0x0400_0000;

pub const PR_SET_KEEPCAPS: i32 = 8;
pub const PR_CAPBSET_DROP: i32 = 24;
pub const PR_SET_NO_NEW_PRIVS: i32 = 38;
pub const PR_CAP_AMBIENT: i32 = 47;
pub const PR_CAP_AMBIENT_RAISE: usize = 2;

const LINUX_CAPABILITY_VERSION_3: u32 = 0x2008_0522;

#[cfg(target_arch = "x86_64")]
const SYS_CAPSET: i64 = 126;
#[cfg(target_arch = "x86_64")]
const SYS_PIVOT_ROOT: i64 = 155;

#[cfg(target_arch = "aarch64")]
const SYS_CAPSET: i64 = 91;
#[cfg(target_arch = "aarch64")]
const SYS_PIVOT_ROOT: i64 = 41;

#[repr(C)]
struct CapUserHeader {
    version: u32,
    pid: i32,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
struct CapUserData {
    effective: u32,
    permitted: u32,
    inheritable: u32,
}

#[repr(C)]
struct Statvfs {
    f_bsize: usize,
    f_frsize: usize,
    f_blocks: u64,
    f_bfree: u64,
    f_bavail: u64,
    f_files: u64,
    f_ffree: u64,
    f_favail: u64,
    f_fsid: usize,
    f_flag: usize,
    f_namemax: usize,
    __f_spare: [i32; 6],
}

unsafe extern "C" {
    fn mount(
        source: *const i8,
        target: *const i8,
        filesystemtype: *const i8,
        mountflags: usize,
        data: *const i8,
    ) -> i32;
    fn umount2(target: *const i8, flags: i32) -> i32;
    fn statvfs(path: *const i8, buf: *mut Statvfs) -> i32;
    fn syscall(num: i64, ...) -> i64;
    fn setgroups(size: usize, list: *const u32) -> i32;
    fn setresgid(rgid: u32, egid: u32, sgid: u32) -> i32;
    fn setresuid(ruid: u32, euid: u32, suid: u32) -> i32;
    fn prctl(option: i32, arg2: usize, arg3: usize, arg4: usize, arg5: usize) -> i32;
    fn unshare(flags: i32) -> i32;
    fn sethostname(name: *const u8, len: usize) -> i32;
}

fn cstr_path(path: &Path) -> io::Result<CString> {
    cstr_os(path.as_os_str())
}

fn cstr_os(s: &OsStr) -> io::Result<CString> {
    CString::new(s.as_bytes()).map_err(|e| io::Error::new(io::ErrorKind::InvalidInput, e))
}

fn cstr_str(s: &str) -> io::Result<CString> {
    CString::new(s).map_err(|e| io::Error::new(io::ErrorKind::InvalidInput, e))
}

pub fn do_mount(
    source: Option<&Path>,
    target: &Path,
    fstype: Option<&str>,
    flags: usize,
    data: Option<&str>,
) -> io::Result<()> {
    let c_src = source.map(cstr_path).transpose()?;
    let c_tgt = cstr_path(target)?;
    let c_fs = fstype.map(cstr_str).transpose()?;
    let c_data = data.map(cstr_str).transpose()?;

    let rc = unsafe {
        mount(
            c_src.as_ref().map_or(std::ptr::null(), |s| s.as_ptr()),
            c_tgt.as_ptr(),
            c_fs.as_ref().map_or(std::ptr::null(), |s| s.as_ptr()),
            flags,
            c_data.as_ref().map_or(std::ptr::null(), |s| s.as_ptr()),
        )
    };
    if rc != 0 {
        return Err(io::Error::new(
            io::Error::last_os_error().kind(),
            format!(
                "mount({:?} -> {:?}, fstype={:?}, flags={:#x}, data={:?}): {}",
                source,
                target,
                fstype,
                flags,
                data,
                io::Error::last_os_error()
            ),
        ));
    }
    Ok(())
}

pub fn do_umount2(target: &Path, flags: i32) -> io::Result<()> {
    let c_tgt = cstr_path(target)?;
    let rc = unsafe { umount2(c_tgt.as_ptr(), flags) };
    if rc != 0 {
        return Err(io::Error::new(
            io::Error::last_os_error().kind(),
            format!("umount2({:?}): {}", target, io::Error::last_os_error()),
        ));
    }
    Ok(())
}

pub fn do_pivot_root(new_root: &Path, put_old: &Path) -> io::Result<()> {
    let c_new = cstr_path(new_root)?;
    let c_old = cstr_path(put_old)?;
    let rc = unsafe { syscall(SYS_PIVOT_ROOT, c_new.as_ptr(), c_old.as_ptr()) };
    if rc != 0 {
        return Err(io::Error::new(
            io::Error::last_os_error().kind(),
            format!(
                "pivot_root({:?}, {:?}): {}",
                new_root,
                put_old,
                io::Error::last_os_error()
            ),
        ));
    }
    Ok(())
}

pub fn mount_flags_for(path: &Path) -> io::Result<usize> {
    let c_path = cstr_path(path)?;
    let mut buf = std::mem::MaybeUninit::<Statvfs>::zeroed();
    let rc = unsafe { statvfs(c_path.as_ptr(), buf.as_mut_ptr()) };
    if rc != 0 {
        return Err(io::Error::last_os_error());
    }
    let st = unsafe { buf.assume_init() };
    // ST_* flags match MS_* flags for RDONLY/NOSUID/NODEV/NOEXEC on Linux.
    Ok(st.f_flag & (MS_RDONLY | MS_NOSUID | MS_NODEV | MS_NOEXEC))
}

pub fn setup_uts(hostname: &str) -> io::Result<()> {
    if unsafe { unshare(CLONE_NEWUTS) } != 0 {
        return Err(io::Error::new(
            io::Error::last_os_error().kind(),
            format!("unshare(CLONE_NEWUTS): {}", io::Error::last_os_error()),
        ));
    }
    if unsafe { sethostname(hostname.as_ptr(), hostname.len()) } != 0 {
        return Err(io::Error::new(
            io::Error::last_os_error().kind(),
            format!("sethostname({hostname:?}): {}", io::Error::last_os_error()),
        ));
    }
    Ok(())
}

pub fn drop_privileges(
    uid: Option<u32>,
    gid: Option<u32>,
    capabilities: &[u32],
    no_new_privileges: bool,
) -> io::Result<()> {
    let keep_caps = !capabilities.is_empty();
    if keep_caps && uid.is_some() {
        let rc = unsafe { prctl(PR_SET_KEEPCAPS, 1, 0, 0, 0) };
        if rc != 0 {
            return Err(io::Error::last_os_error());
        }
    }

    // Drop every bounding-set capability not explicitly requested.
    for cap in 0u32..64 {
        if !capabilities.contains(&cap) {
            let rc = unsafe { prctl(PR_CAPBSET_DROP, cap as usize, 0, 0, 0) };
            if rc != 0 {
                let err = io::Error::last_os_error();
                // EINVAL means cap > kernel cap_last_cap; stop cleanly.
                if err.raw_os_error() == Some(22) {
                    break;
                }
                return Err(err);
            }
        }
    }

    if let Some(g) = gid {
        if unsafe { setgroups(1, &g) } != 0 {
            return Err(io::Error::last_os_error());
        }
        if unsafe { setresgid(g, g, g) } != 0 {
            return Err(io::Error::last_os_error());
        }
    }

    if let Some(u) = uid {
        if unsafe { setresuid(u, u, u) } != 0 {
            return Err(io::Error::last_os_error());
        }
    }

    // Set exact permitted, effective, and inheritable capability masks.
    let mut mask: u64 = 0;
    for &cap in capabilities {
        if cap < 64 {
            mask |= 1u64 << cap;
        }
    }
    let low = mask as u32;
    let high = (mask >> 32) as u32;
    let hdr = CapUserHeader {
        version: LINUX_CAPABILITY_VERSION_3,
        pid: 0,
    };
    let data = [
        CapUserData {
            effective: low,
            permitted: low,
            inheritable: low,
        },
        CapUserData {
            effective: high,
            permitted: high,
            inheritable: high,
        },
    ];
    let rc = unsafe { syscall(SYS_CAPSET, &hdr as *const CapUserHeader, data.as_ptr()) };
    if rc != 0 {
        return Err(io::Error::last_os_error());
    }

    for &cap in capabilities {
        let rc = unsafe { prctl(PR_CAP_AMBIENT, PR_CAP_AMBIENT_RAISE, cap as usize, 0, 0) };
        if rc != 0 {
            return Err(io::Error::last_os_error());
        }
    }

    if no_new_privileges {
        let rc = unsafe { prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) };
        if rc != 0 {
            return Err(io::Error::last_os_error());
        }
    }

    Ok(())
}

pub fn parse_capability(name: &str) -> Result<u32, String> {
    match name {
        "CAP_CHOWN" => Ok(0),
        "CAP_DAC_OVERRIDE" => Ok(1),
        "CAP_DAC_READ_SEARCH" => Ok(2),
        "CAP_FOWNER" => Ok(3),
        "CAP_FSETID" => Ok(4),
        "CAP_KILL" => Ok(5),
        "CAP_SETGID" => Ok(6),
        "CAP_SETUID" => Ok(7),
        "CAP_SETPCAP" => Ok(8),
        "CAP_NET_BIND_SERVICE" => Ok(10),
        "CAP_NET_BROADCAST" => Ok(11),
        "CAP_NET_ADMIN" => Ok(12),
        "CAP_NET_RAW" => Ok(13),
        "CAP_IPC_LOCK" => Ok(14),
        "CAP_SYS_CHROOT" => Ok(18),
        "CAP_SYS_PTRACE" => Ok(19),
        "CAP_SYS_ADMIN" => Ok(21),
        "CAP_SYS_NICE" => Ok(23),
        "CAP_SYS_RESOURCE" => Ok(24),
        "CAP_MKNOD" => Ok(27),
        "CAP_AUDIT_WRITE" => Ok(29),
        "CAP_SETFCAP" => Ok(31),
        _ => Err(format!("unsupported capability: {name}")),
    }
}
