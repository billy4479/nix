use std::path::PathBuf;

use crate::ffi::parse_capability;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VolumeMount {
    pub host_path: PathBuf,
    pub container_path: PathBuf,
    pub read_only: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TmpfsMount {
    pub container_path: PathBuf,
    pub options: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NixStoreMode {
    ClosureFile(PathBuf),
    HostDaemon,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ContainerConfig {
    pub name: String,
    pub image_root: PathBuf,
    pub nix_store: NixStoreMode,
    pub read_only_rootfs: bool,
    pub working_directory: PathBuf,
    pub path_env: String,
    pub uid: Option<u32>,
    pub gid: Option<u32>,
    pub no_new_privileges: bool,
    pub capabilities: Vec<u32>,
    pub shm_size: String,
    pub resolv_conf: Option<PathBuf>,
    pub volumes: Vec<VolumeMount>,
    pub tmpfs: Vec<TmpfsMount>,
    pub devices: Vec<PathBuf>,
    pub command: Vec<String>,
}

impl ContainerConfig {
    pub fn parse(input: &str) -> Result<Self, String> {
        let mut name: Option<String> = None;
        let mut image_root: Option<PathBuf> = None;
        let mut nix_store: Option<NixStoreMode> = None;
        let mut read_only_rootfs = false;
        let mut working_directory = PathBuf::from("/");
        let mut path_env = String::from("/bin:/usr/bin");
        let mut uid: Option<u32> = None;
        let mut gid: Option<u32> = None;
        let mut no_new_privileges = true;
        let mut capabilities = Vec::new();
        let mut shm_size = String::from("64m");
        let mut resolv_conf: Option<PathBuf> = None;
        let mut volumes = Vec::new();
        let mut tmpfs = Vec::new();
        let mut devices = Vec::new();
        let mut command = Vec::new();

        for (lineno, line) in input.lines().enumerate() {
            if line.is_empty() || line.starts_with('#') {
                continue;
            }
            let (key, value) = line
                .split_once('\t')
                .ok_or_else(|| format!("line {}: expected KEY<tab>VALUE", lineno + 1))?;
            match key {
                "NAME" => name = Some(value.to_owned()),
                "IMAGE_ROOT" => image_root = Some(PathBuf::from(value)),
                "CLOSURE_FILE" => nix_store = Some(NixStoreMode::ClosureFile(PathBuf::from(value))),
                "HOST_NIX_DAEMON" => {
                    if parse_bool(value, lineno)? {
                        nix_store = Some(NixStoreMode::HostDaemon);
                    }
                }
                "READ_ONLY_ROOTFS" => read_only_rootfs = parse_bool(value, lineno)?,
                "WORKDIR" => working_directory = PathBuf::from(value),
                "PATH" => path_env = value.to_owned(),
                "UID" => {
                    uid = Some(
                        value
                            .parse::<u32>()
                            .map_err(|_| format!("line {}: invalid UID {value}", lineno + 1))?,
                    );
                }
                "GID" => {
                    gid = Some(
                        value
                            .parse::<u32>()
                            .map_err(|_| format!("line {}: invalid GID {value}", lineno + 1))?,
                    );
                }
                "NO_NEW_PRIVILEGES" => no_new_privileges = parse_bool(value, lineno)?,
                "CAP" => capabilities.push(parse_capability(value)?),
                "SHM_SIZE" => shm_size = value.to_owned(),
                "RESOLV_CONF" => resolv_conf = Some(PathBuf::from(value)),
                "VOLUME" => {
                    let parts: Vec<&str> = value.split('\t').collect();
                    if parts.len() != 3 {
                        return Err(format!(
                            "line {}: VOLUME expects mode<tab>host<tab>container",
                            lineno + 1
                        ));
                    }
                    let read_only = match parts[0] {
                        "ro" => true,
                        "rw" => false,
                        other => {
                            return Err(format!(
                                "line {}: invalid VOLUME mode {other}",
                                lineno + 1
                            ));
                        }
                    };
                    volumes.push(VolumeMount {
                        host_path: PathBuf::from(parts[1]),
                        container_path: PathBuf::from(parts[2]),
                        read_only,
                    });
                }
                "TMPFS" => {
                    let (path, options) = match value.split_once(':') {
                        Some((p, opts)) if !opts.is_empty() => (p, Some(opts.to_owned())),
                        Some((p, _)) => (p, None),
                        None => (value, None),
                    };
                    tmpfs.push(TmpfsMount {
                        container_path: PathBuf::from(path),
                        options,
                    });
                }
                "DEVICE" => devices.push(PathBuf::from(value)),
                "ARG" => command.push(value.to_owned()),
                other => return Err(format!("line {}: unknown key {other}", lineno + 1)),
            }
        }

        let name = name.ok_or("missing NAME")?;
        let image_root = image_root.ok_or("missing IMAGE_ROOT")?;
        let nix_store = nix_store.ok_or("missing CLOSURE_FILE or HOST_NIX_DAEMON")?;
        if command.is_empty() {
            return Err("missing ARG (command)".to_owned());
        }

        Ok(Self {
            name,
            image_root,
            nix_store,
            read_only_rootfs,
            working_directory,
            path_env,
            uid,
            gid,
            no_new_privileges,
            capabilities,
            shm_size,
            resolv_conf,
            volumes,
            tmpfs,
            devices,
            command,
        })
    }
}

fn parse_bool(value: &str, lineno: usize) -> Result<bool, String> {
    match value {
        "1" | "true" => Ok(true),
        "0" | "false" => Ok(false),
        _ => Err(format!("line {}: invalid boolean {value}", lineno + 1)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_full_config() {
        let raw = "\
NAME\tnginx
IMAGE_ROOT\t/nix/store/aaa-nginx-root
CLOSURE_FILE\t/nix/store/bbb-closure/store-paths
READ_ONLY_ROOTFS\t1
WORKDIR\t/
UID\t5006
GID\t5000
NO_NEW_PRIVILEGES\t1
CAP\tCAP_NET_BIND_SERVICE
SHM_SIZE\t64m
RESOLV_CONF\t/nix/store/ccc-resolv.conf
VOLUME\tro\t/mnt/SSD/certs\t/certs
VOLUME\trw\t/mnt/SSD/cache\t/var/cache
TMPFS\t/tmp:size=2g
DEVICE\t/dev/dri
ARG\t/nix/store/ddd-nginx/bin/nginx
ARG\t-g
ARG\tdaemon off;
";
        let cfg = ContainerConfig::parse(raw).unwrap();
        assert_eq!(cfg.name, "nginx");
        assert!(cfg.read_only_rootfs);
        assert_eq!(cfg.uid, Some(5006));
        assert_eq!(cfg.gid, Some(5000));
        assert_eq!(cfg.capabilities, vec![10]);
        assert_eq!(cfg.volumes.len(), 2);
        assert!(cfg.volumes[0].read_only);
        assert!(!cfg.volumes[1].read_only);
        assert_eq!(cfg.tmpfs[0].container_path, PathBuf::from("/tmp"));
        assert_eq!(cfg.tmpfs[0].options.as_deref(), Some("size=2g"));
        assert_eq!(cfg.devices, vec![PathBuf::from("/dev/dri")]);
        assert_eq!(
            cfg.command,
            vec!["/nix/store/ddd-nginx/bin/nginx", "-g", "daemon off;"]
        );
    }

    #[test]
    fn parses_host_nix_daemon_mode() {
        let raw = "\
NAME\tt3code
IMAGE_ROOT\t/nix/store/aaa-t3code-root
HOST_NIX_DAEMON\t1
ARG\t/bin/sh
";
        let cfg = ContainerConfig::parse(raw).unwrap();
        assert_eq!(cfg.nix_store, NixStoreMode::HostDaemon);
    }

    #[test]
    fn rejects_unknown_capability() {
        let raw = "\
NAME\tbad
IMAGE_ROOT\t/nix/store/aaa
CLOSURE_FILE\t/nix/store/bbb
CAP\tCAP_DOES_NOT_EXIST
ARG\t/bin/sh
";
        assert!(ContainerConfig::parse(raw).is_err());
    }
}
