use std::env;
use std::ffi::{OsStr, OsString};
use std::fs;
use std::os::unix::process::CommandExt;
use std::process::{Command, ExitCode};

const SYSTEMCTL: &str = env!("SYSTEMCTL_PATH");
const NSENTER: &str = env!("NSENTER_PATH");
const ALLOWED_CONTAINERS: &str = env!("ALLOWED_CONTAINERS");
const CONTAINER_ENVS: &str = env!("CONTAINER_ENVS");

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct ContainerIdentity {
    uid: &'static str,
    gid: &'static str,
}

fn is_root() -> bool {
    fs::read_to_string("/proc/self/status")
        .ok()
        .and_then(|status| {
            status.lines().find_map(|line| {
                line.strip_prefix("Uid:")?
                    .split_whitespace()
                    .nth(1)?
                    .parse::<u32>()
                    .ok()
                    .map(|euid| euid == 0)
            })
        })
        .unwrap_or(false)
}

fn allowed_container_names() -> Vec<&'static str> {
    let mut names: Vec<&'static str> = ALLOWED_CONTAINERS
        .lines()
        .filter_map(|line| line.split('\t').next())
        .filter(|name| !name.is_empty())
        .collect();
    names.sort_unstable();
    names
}

fn usage_text() -> String {
    format!(
        "Usage: sudo exec-in-container <container> <command> [args...]\n\
         \n\
         Runs <command> inside a serverone sandboxed container as its configured container user.\n\
         Stdin is forwarded without a TTY (non-interactive). For logs, use:\n\
         \n\
           journalctl -u <container>.service\n\
         \n\
         Allowed containers: {}\n",
        allowed_container_names().join(", ")
    )
}

fn identity_for(container: &OsStr) -> Option<ContainerIdentity> {
    let container = container.to_str()?;

    ALLOWED_CONTAINERS.lines().find_map(|line| {
        let mut parts = line.split('\t');
        let name = parts.next()?;
        let uid = parts.next()?;
        let gid = parts.next()?;
        (name == container).then_some(ContainerIdentity { uid, gid })
    })
}

fn resolve_main_pid(container: &str) -> Result<u32, String> {
    let unit = format!("{container}.service");
    let output = Command::new(SYSTEMCTL)
        .env_clear()
        .args(["show", "--property=MainPID", "--value", &unit])
        .output()
        .map_err(|e| format!("failed to query systemd for {unit}: {e}"))?;

    if !output.status.success() {
        return Err(format!("systemctl show failed for {unit}"));
    }

    let raw = String::from_utf8_lossy(&output.stdout);
    let pid: u32 = raw
        .trim()
        .parse()
        .map_err(|_| format!("invalid MainPID {:?} for {unit}", raw.trim()))?;
    if pid <= 1 {
        return Err(format!("{unit} is not running"));
    }
    Ok(pid)
}

fn env_for(container: &str) -> Vec<(&'static str, &'static str)> {
    CONTAINER_ENVS
        .lines()
        .filter_map(|line| {
            let mut parts = line.splitn(3, '\t');
            let name = parts.next()?;
            let key = parts.next()?;
            let value = parts.next()?;
            (name == container).then_some((key, value))
        })
        .collect()
}

fn nsenter_command(
    pid: u32,
    identity: ContainerIdentity,
    env_vars: &[(&str, &str)],
    command_and_args: impl IntoIterator<Item = OsString>,
) -> Command {
    let mut command = Command::new(NSENTER);
    command.env_clear();
    let mut has_path = false;
    for &(key, value) in env_vars {
        if key == "PATH" {
            has_path = true;
        }
        command.env(key, value);
    }
    if !has_path {
        command.env("PATH", "/bin:/usr/bin");
    }
    command
        .arg("--target")
        .arg(pid.to_string())
        .arg("--mount")
        .arg("--net")
        .arg("--ipc")
        .arg("--uts")
        .arg("--setuid")
        .arg(identity.uid)
        .arg("--setgid")
        .arg(identity.gid)
        .arg("--")
        .args(command_and_args);
    command
}

fn main() -> ExitCode {
    let mut args = env::args_os().skip(1);
    let Some(first) = args.next() else {
        eprint!("{}", usage_text());
        return ExitCode::from(2);
    };
    if first == OsStr::new("--help") || first == OsStr::new("-h") {
        print!("{}", usage_text());
        return ExitCode::SUCCESS;
    }
    if !is_root() {
        eprintln!("exec-in-container: must be run as root (use sudo)");
        return ExitCode::from(77);
    }
    let container = first;
    let Some(command) = args.next() else {
        eprintln!("exec-in-container: no command supplied");
        return ExitCode::from(2);
    };
    let Some(identity) = identity_for(&container) else {
        eprintln!(
            "exec-in-container: container is not allowed (run 'exec-in-container --help' to list allowed containers)"
        );
        return ExitCode::from(1);
    };

    let container_name = container.to_str().expect("allowlisted names are UTF-8");
    let pid = match resolve_main_pid(container_name) {
        Ok(pid) => pid,
        Err(err) => {
            eprintln!("exec-in-container: {err}");
            return ExitCode::from(1);
        }
    };

    let env_vars = env_for(container_name);
    let error = nsenter_command(
        pid,
        identity,
        &env_vars,
        std::iter::once(command).chain(args),
    )
    .exec();
    eprintln!(
        "exec-in-container: failed to execute nsenter: {}",
        error.kind()
    );
    ExitCode::from(126)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::ffi::OsStringExt;

    fn command_args(command: &Command) -> Vec<OsString> {
        command.get_args().map(OsStr::to_os_string).collect()
    }

    #[test]
    fn constructs_fixed_nsenter_invocation() {
        let command = nsenter_command(
            4242,
            ContainerIdentity {
                uid: "5021",
                gid: "5000",
            },
            &[],
            [
                OsString::from("ls"),
                OsString::from("-la"),
                OsString::from("/tmp"),
            ],
        );

        assert_eq!(command.get_program(), OsStr::new(NSENTER));
        assert_eq!(
            command_args(&command),
            [
                "--target", "4242", "--mount", "--net", "--ipc", "--uts", "--setuid", "5021",
                "--setgid", "5000", "--", "ls", "-la", "/tmp",
            ]
            .map(OsString::from)
        );
        assert_eq!(
            command.get_envs().collect::<Vec<_>>(),
            [(OsStr::new("PATH"), Some(OsStr::new("/bin:/usr/bin")))]
        );
    }

    #[test]
    fn preserves_configured_container_env() {
        let command = nsenter_command(
            4242,
            ContainerIdentity {
                uid: "5021",
                gid: "5000",
            },
            &[("HOME", "/home/t3"), ("PATH", "/bin")],
            [OsString::from("env")],
        );

        assert_eq!(
            command.get_envs().collect::<Vec<_>>(),
            [
                (OsStr::new("HOME"), Some(OsStr::new("/home/t3"))),
                (OsStr::new("PATH"), Some(OsStr::new("/bin"))),
            ]
        );
    }

    #[test]
    fn effective_uid_is_parsed_from_proc() {
        assert!(!is_root());
    }

    #[test]
    fn command_arguments_cannot_become_nsenter_options() {
        let hostile = [
            "--all",
            "--setuid",
            "--target",
            "-sh",
            ";",
            "&&",
            "$(touch /root/pwned)",
            "`touch /root/pwned`",
            "spaces in one argument",
            "newlines\nin one argument",
        ];
        let command = nsenter_command(
            4242,
            ContainerIdentity {
                uid: "5021",
                gid: "5000",
            },
            &[],
            hostile.map(OsString::from),
        );
        let args = command_args(&command);
        let separator = args.iter().position(|arg| arg == "--").unwrap();

        assert_eq!(args[separator + 1..], hostile.map(OsString::from));
    }

    #[test]
    fn preserves_non_utf8_command_arguments() {
        let non_utf8 = OsString::from_vec(vec![b'f', b'o', 0x80, b'o']);
        let command = nsenter_command(
            4242,
            ContainerIdentity {
                uid: "5021",
                gid: "5000",
            },
            &[],
            [non_utf8.clone()],
        );

        assert_eq!(command_args(&command).last(), Some(&non_utf8));
    }

    #[test]
    fn only_configured_containers_have_identities() {
        let mut parts = ALLOWED_CONTAINERS.lines().next().unwrap().split('\t');
        let name = parts.next().unwrap();
        let uid = parts.next().unwrap();
        let gid = parts.next().unwrap();

        assert_eq!(
            identity_for(OsStr::new(name)),
            Some(ContainerIdentity { uid, gid })
        );
        assert_eq!(identity_for(OsStr::new("not-configured")), None);
        assert_eq!(identity_for(&OsString::from_vec(vec![0x80])), None);
    }

    #[test]
    fn usage_lists_allowed_containers_and_journalctl_hint() {
        let usage = usage_text();
        let names = allowed_container_names();

        assert!(!names.is_empty());
        assert!(usage.contains("journalctl -u <container>.service"));
        for name in names {
            assert!(usage.contains(name), "usage missing container {name}");
        }
    }
}
