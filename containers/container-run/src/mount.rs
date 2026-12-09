use std::fs::{self, File};
use std::io;
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};

use crate::config::{ContainerConfig, NixStoreMode};
use crate::ffi::{
    MNT_DETACH, MS_BIND, MS_NODEV, MS_NOEXEC, MS_NOSUID, MS_PRIVATE, MS_RDONLY, MS_REC, MS_REMOUNT,
    do_mount, do_pivot_root, do_umount2, mount_flags_for,
};

/// Replace any `buildEnv` symlinks along `container_path` inside `root` so
/// mountpoint creation and `mount(2)` stay inside `root` before `pivot_root`
/// instead of following symlinks into the read-only host `/nix/store`.
fn materialize_target(root: &Path, container_path: &Path) -> io::Result<PathBuf> {
    let rel = container_path.strip_prefix("/").unwrap_or(container_path);
    let components: Vec<_> = rel.components().collect();
    let mut cur = root.to_path_buf();

    for (idx, comp) in components.iter().enumerate() {
        cur.push(comp);
        let is_last = idx + 1 == components.len();
        let meta = match fs::symlink_metadata(&cur) {
            Ok(m) => m,
            Err(e) if e.kind() == io::ErrorKind::NotFound => continue,
            Err(e) => return Err(e),
        };
        if !meta.file_type().is_symlink() {
            continue;
        }
        if is_last {
            fs::remove_file(&cur)?;
        } else {
            let link_target = fs::read_link(&cur)?;
            let read_target = if link_target.is_absolute() {
                link_target.clone()
            } else {
                cur.parent().unwrap_or(root).join(&link_target)
            };
            let symlink_base = if link_target.is_absolute() {
                link_target
            } else {
                PathBuf::from("..").join(link_target)
            };
            let entries: Vec<_> = match fs::read_dir(&read_target) {
                Ok(rd) => rd
                    .filter_map(Result::ok)
                    .map(|e| {
                        let name = e.file_name();
                        let target = symlink_base.join(&name);
                        (name, target)
                    })
                    .collect(),
                Err(_) => Vec::new(),
            };
            fs::remove_file(&cur)?;
            fs::create_dir(&cur)?;
            for (name, target) in entries {
                symlink(target, cur.join(name))?;
            }
        }
    }

    Ok(cur)
}

fn ensure_mountpoint(host_path: &Path, target: &Path) -> io::Result<()> {
    let meta = fs::metadata(host_path)?;
    if meta.is_dir() {
        fs::create_dir_all(target)?;
    } else {
        if let Some(parent) = target.parent() {
            fs::create_dir_all(parent)?;
        }
        if !target.exists() {
            File::create(target)?;
        }
    }
    Ok(())
}

fn bind_mount(host_path: &Path, target: &Path, read_only: bool) -> io::Result<()> {
    ensure_mountpoint(host_path, target)?;
    do_mount(Some(host_path), target, None, MS_BIND | MS_REC, None)?;
    if read_only {
        let existing = mount_flags_for(target).unwrap_or(0);
        do_mount(
            None,
            target,
            None,
            MS_REMOUNT | MS_BIND | MS_RDONLY | existing,
            None,
        )?;
    }
    Ok(())
}

fn setup_nix_store(new_root: &Path, mode: &NixStoreMode) -> io::Result<()> {
    let store_target = new_root.join("nix/store");
    fs::create_dir_all(&store_target)?;

    match mode {
        NixStoreMode::ClosureFile(closure_file) => {
            // Empty tmpfs holds only the mountpoints for this service's closure.
            do_mount(
                Some(Path::new("tmpfs")),
                &store_target,
                Some("tmpfs"),
                MS_NOSUID | MS_NODEV,
                Some("mode=0755,size=16m"),
            )?;

            let contents = fs::read_to_string(closure_file)?;
            for line in contents.lines() {
                let path = line.trim();
                if path.is_empty() {
                    continue;
                }
                let host_path = Path::new(path);
                let rel = host_path
                    .strip_prefix("/nix/store/")
                    .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, path))?;
                let target = store_target.join(rel);
                bind_mount(host_path, &target, true)?;
            }

            // Lock /nix/store itself read-only so no new entries can be created.
            do_mount(
                None,
                &store_target,
                None,
                MS_REMOUNT | MS_RDONLY | MS_NOSUID | MS_NODEV,
                None,
            )?;
        }
        NixStoreMode::HostDaemon => {
            bind_mount(Path::new("/nix/store"), &store_target, true)?;

            let daemon_sock = Path::new("/nix/var/nix/daemon-socket");
            if daemon_sock.exists() {
                bind_mount(
                    daemon_sock,
                    &new_root.join("nix/var/nix/daemon-socket"),
                    false,
                )?;
            }
            for etc_nix_file in [
                "/etc/nix/nix.conf",
                "/etc/nix/nix.custom.conf",
                "/etc/nix/registry.json",
            ] {
                let p = Path::new(etc_nix_file);
                if p.exists() {
                    let target = materialize_target(new_root, p)?;
                    bind_mount(p, &target, true)?;
                }
            }
        }
    }
    Ok(())
}

fn setup_dev(new_root: &Path, shm_size: &str, devices: &[PathBuf]) -> io::Result<()> {
    let dev = new_root.join("dev");
    fs::create_dir_all(&dev)?;
    do_mount(
        Some(Path::new("tmpfs")),
        &dev,
        Some("tmpfs"),
        MS_NOSUID | MS_NOEXEC,
        Some("mode=0755,size=64k"),
    )?;

    for node in ["null", "zero", "full", "random", "urandom", "tty"] {
        let host_node = Path::new("/dev").join(node);
        if host_node.exists() {
            let target = dev.join(node);
            File::create(&target)?;
            do_mount(Some(&host_node), &target, None, MS_BIND, None)?;
        }
    }

    for (link, target) in [
        ("fd", "/proc/self/fd"),
        ("stdin", "/proc/self/fd/0"),
        ("stdout", "/proc/self/fd/1"),
        ("stderr", "/proc/self/fd/2"),
    ] {
        symlink(target, dev.join(link))?;
    }

    let pts = dev.join("pts");
    fs::create_dir_all(&pts)?;
    do_mount(
        Some(Path::new("devpts")),
        &pts,
        Some("devpts"),
        MS_NOSUID | MS_NOEXEC,
        Some("newinstance,ptmxmode=0666,mode=0620"),
    )?;
    symlink("pts/ptmx", dev.join("ptmx"))?;

    let shm = dev.join("shm");
    fs::create_dir_all(&shm)?;
    let shm_opts = format!("mode=1777,size={shm_size}");
    do_mount(
        Some(Path::new("tmpfs")),
        &shm,
        Some("tmpfs"),
        MS_NOSUID | MS_NODEV,
        Some(&shm_opts),
    )?;

    for device in devices {
        if device.exists() {
            let target = materialize_target(new_root, device)?;
            bind_mount(device, &target, false)?;
        }
    }

    Ok(())
}

pub fn setup_rootfs(cfg: &ContainerConfig) -> io::Result<()> {
    // Ensure mount events never propagate back to the host namespace.
    do_mount(None, Path::new("/"), None, MS_REC | MS_PRIVATE, None)?;

    let stage = Path::new("/run/container-run");
    fs::create_dir_all(stage)?;
    do_mount(
        Some(Path::new("tmpfs")),
        stage,
        Some("tmpfs"),
        MS_NOSUID | MS_NODEV,
        Some("mode=0755,size=64m"),
    )?;

    let upper = stage.join("upper");
    let work = stage.join("work");
    let new_root = stage.join("root");
    fs::create_dir_all(&upper)?;
    fs::create_dir_all(&work)?;
    fs::create_dir_all(&new_root)?;

    let overlay_opts = format!(
        "lowerdir={},upperdir={},workdir={}",
        cfg.image_root.display(),
        upper.display(),
        work.display()
    );
    do_mount(
        Some(Path::new("overlay")),
        &new_root,
        Some("overlay"),
        0,
        Some(&overlay_opts),
    )?;

    // Preserve host /proc (with systemd's ProtectProc=invisible).
    let proc_dir = new_root.join("proc");
    fs::create_dir_all(&proc_dir)?;
    do_mount(
        Some(Path::new("/proc")),
        &proc_dir,
        None,
        MS_BIND | MS_REC,
        None,
    )?;

    setup_dev(&new_root, &cfg.shm_size, &cfg.devices)?;
    setup_nix_store(&new_root, &cfg.nix_store)?;

    if let Some(resolv) = &cfg.resolv_conf {
        let target = materialize_target(&new_root, Path::new("/etc/resolv.conf"))?;
        bind_mount(resolv, &target, true)?;
    }

    // Mount shallower container paths before deeper ones across both tmpfs
    // and volumes so nested mounts are never shadowed.
    enum MountEntry<'a> {
        Tmpfs(&'a crate::config::TmpfsMount),
        Volume(&'a crate::config::VolumeMount),
    }
    impl MountEntry<'_> {
        fn container_path(&self) -> &Path {
            match self {
                Self::Tmpfs(t) => &t.container_path,
                Self::Volume(v) => &v.container_path,
            }
        }
    }

    let mut mounts: Vec<MountEntry<'_>> = cfg
        .tmpfs
        .iter()
        .map(MountEntry::Tmpfs)
        .chain(cfg.volumes.iter().map(MountEntry::Volume))
        .collect();
    mounts.sort_by_key(|m| m.container_path().components().count());

    for entry in mounts {
        match entry {
            MountEntry::Tmpfs(t) => {
                let target = materialize_target(&new_root, &t.container_path)?;
                fs::create_dir_all(&target)?;
                let opts = match &t.options {
                    Some(o) if o.contains("mode=") => o.clone(),
                    Some(o) => format!("mode=1777,{o}"),
                    None => "mode=1777".to_owned(),
                };
                do_mount(
                    Some(Path::new("tmpfs")),
                    &target,
                    Some("tmpfs"),
                    MS_NOSUID | MS_NODEV,
                    Some(&opts),
                )?;
            }
            MountEntry::Volume(v) => {
                let target = materialize_target(&new_root, &v.container_path)?;
                bind_mount(&v.host_path, &target, v.read_only)?;
            }
        }
    }

    let put_old = new_root.join(".oldroot");
    fs::create_dir_all(&put_old)?;

    std::env::set_current_dir(&new_root)?;
    do_pivot_root(&new_root, &put_old)?;
    std::env::set_current_dir("/")?;
    do_umount2(Path::new("/.oldroot"), MNT_DETACH)?;
    let _ = fs::remove_dir("/.oldroot");

    do_mount(None, Path::new("/"), None, MS_REMOUNT | MS_RDONLY, None)?;

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn unique_temp_dir(label: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "container-run-{label}-{}-{nanos}",
            std::process::id()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn materialize_target_preserves_siblings_for_absolute_dir_symlink() {
        let base = unique_temp_dir("abs");
        let store_dir = base.join("store/etc/nix");
        fs::create_dir_all(&store_dir).unwrap();
        fs::write(store_dir.join("nix.conf"), "old").unwrap();
        fs::write(store_dir.join("sibling.conf"), "keep-me").unwrap();

        let root = base.join("root");
        fs::create_dir_all(root.join("etc")).unwrap();
        symlink(&store_dir, root.join("etc/nix")).unwrap();

        let target = materialize_target(&root, Path::new("/etc/nix/nix.conf")).unwrap();
        assert_eq!(target, root.join("etc/nix/nix.conf"));
        assert!(
            !fs::symlink_metadata(root.join("etc/nix"))
                .unwrap()
                .file_type()
                .is_symlink()
        );
        assert!(!target.exists());
        assert_eq!(
            fs::read_link(root.join("etc/nix/sibling.conf")).unwrap(),
            store_dir.join("sibling.conf")
        );
        assert_eq!(
            fs::read_to_string(root.join("etc/nix/sibling.conf")).unwrap(),
            "keep-me"
        );

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn materialize_target_preserves_siblings_for_relative_dir_symlink() {
        let base = unique_temp_dir("rel");
        let root = base.join("root");
        let real_dir = root.join("etc/real-nix");
        fs::create_dir_all(&real_dir).unwrap();
        fs::write(real_dir.join("nix.conf"), "old").unwrap();
        fs::write(real_dir.join("sibling.conf"), "keep-rel").unwrap();

        symlink("real-nix", root.join("etc/nix")).unwrap();

        let target = materialize_target(&root, Path::new("/etc/nix/nix.conf")).unwrap();
        assert_eq!(target, root.join("etc/nix/nix.conf"));
        assert_eq!(
            fs::read_link(root.join("etc/nix/sibling.conf")).unwrap(),
            PathBuf::from("../real-nix/sibling.conf")
        );
        assert_eq!(
            fs::read_to_string(root.join("etc/nix/sibling.conf")).unwrap(),
            "keep-rel"
        );

        let _ = fs::remove_dir_all(&base);
    }
}
