use std::env;
use std::ffi::{OsStr, OsString};
use std::fs::{self, File};
use std::io::{IsTerminal, Read};
use std::os::unix::fs::MetadataExt;
use std::os::unix::process::CommandExt;
use std::process::{Command, ExitCode};

const SYSTEMCTL: &str = env!("SYSTEMCTL_PATH");
const NSENTER: &str = env!("NSENTER_PATH");
const ALLOWED_CONTAINERS: &str = env!("ALLOWED_CONTAINERS");
const CONTAINER_ENVS: &str = env!("CONTAINER_ENVS");
const CONTAINER_ENV_FILES: &str = env!("CONTAINER_ENV_FILES");
const MAX_ENV_FILE_BYTES: u64 = 1024 * 1024;
const MAX_TTY_ENV_LEN: usize = 64;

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
         Inherits the caller's TTY when interactive (forwarding TERM/COLORTERM). For logs, use:\n\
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

fn env_for(container: &str) -> Vec<(String, String)> {
    CONTAINER_ENVS
        .lines()
        .filter_map(|line| {
            let mut parts = line.splitn(3, '\t');
            let name = parts.next()?;
            let key = parts.next()?;
            let value = parts.next()?;
            (name == container).then(|| (key.to_owned(), value.to_owned()))
        })
        .collect()
}

fn env_files_for(container: &str) -> Vec<&'static str> {
    CONTAINER_ENV_FILES
        .lines()
        .filter_map(|line| {
            let mut parts = line.splitn(2, '\t');
            let name = parts.next()?;
            let path = parts.next()?;
            (name == container && !path.is_empty()).then_some(path)
        })
        .collect()
}

fn is_valid_env_key(key: &str) -> bool {
    let mut bytes = key.bytes();
    let Some(first) = bytes.next() else {
        return false;
    };
    if !(first.is_ascii_alphabetic() || first == b'_') {
        return false;
    }
    bytes.all(|b| b.is_ascii_alphanumeric() || b == b'_')
}

// nsenter runs as root before dropping privileges to the container UID, so
// never let environmentFile entries set dynamic-linker, glibc, or PATH hooks.
fn is_blocked_env_file_key(key: &str) -> bool {
    key.starts_with("LD_")
        || key.starts_with("GLIBC_")
        || key.starts_with("MALLOC_")
        || matches!(
            key,
            "PATH"
                | "GCONV_PATH"
                | "LOCPATH"
                | "NLSPATH"
                | "GETCONF_DIR"
                | "HOSTALIASES"
                | "RES_OPTIONS"
                | "LOCALDOMAIN"
                | "IFS"
                | "ENV"
                | "BASH_ENV"
        )
}

fn unquote_env_value(raw: &str) -> String {
    let trimmed = raw.strip_suffix('\r').unwrap_or(raw);
    if trimmed.len() >= 2 && trimmed.starts_with('\'') && trimmed.ends_with('\'') {
        return trimmed[1..trimmed.len() - 1].to_owned();
    }
    if trimmed.len() >= 2 && trimmed.starts_with('"') && trimmed.ends_with('"') {
        let inner = &trimmed[1..trimmed.len() - 1];
        let mut out = String::with_capacity(inner.len());
        let mut chars = inner.chars();
        while let Some(c) = chars.next() {
            if c == '\\' {
                match chars.next() {
                    Some('n') => out.push('\n'),
                    Some('r') => out.push('\r'),
                    Some('t') => out.push('\t'),
                    Some('"') => out.push('"'),
                    Some('\\') => out.push('\\'),
                    Some(other) => {
                        out.push('\\');
                        out.push(other);
                    }
                    None => out.push('\\'),
                }
            } else {
                out.push(c);
            }
        }
        return out;
    }
    trimmed.to_owned()
}

fn parse_env_file_content(content: &str) -> Result<Vec<(String, String)>, String> {
    if content.contains('\0') {
        return Err("environment file contains NUL byte".to_owned());
    }
    let mut vars = Vec::new();
    for (idx, line) in content.lines().enumerate() {
        let trimmed = line.trim_start();
        if trimmed.is_empty() || trimmed.starts_with('#') || trimmed.starts_with(';') {
            continue;
        }
        let Some((raw_key, raw_value)) = trimmed.split_once('=') else {
            return Err(format!("invalid line {} in environment file", idx + 1));
        };
        let key = raw_key.trim();
        if !is_valid_env_key(key) {
            return Err(format!(
                "invalid variable name {:?} on line {}",
                key,
                idx + 1
            ));
        }
        if is_blocked_env_file_key(key) {
            continue;
        }
        vars.push((key.to_owned(), unquote_env_value(raw_value)));
    }
    Ok(vars)
}

fn load_env_file(path: &str) -> Result<Vec<(String, String)>, String> {
    if !path.starts_with('/') {
        return Err(format!("environment file path must be absolute: {path}"));
    }
    let file = File::open(path).map_err(|e| format!("failed to open {path}: {e}"))?;
    let meta = file
        .metadata()
        .map_err(|e| format!("failed to stat {path}: {e}"))?;
    if !meta.is_file() {
        return Err(format!("environment file is not a regular file: {path}"));
    }
    if meta.uid() != 0 {
        return Err(format!("environment file must be owned by root: {path}"));
    }
    if meta.mode() & 0o022 != 0 {
        return Err(format!(
            "environment file must not be group- or world-writable: {path}"
        ));
    }
    if meta.len() > MAX_ENV_FILE_BYTES {
        return Err(format!("environment file exceeds size limit: {path}"));
    }

    let mut content = String::new();
    file.take(MAX_ENV_FILE_BYTES + 1)
        .read_to_string(&mut content)
        .map_err(|e| format!("failed to read {path}: {e}"))?;
    if content.len() as u64 > MAX_ENV_FILE_BYTES {
        return Err(format!("environment file exceeds size limit: {path}"));
    }
    parse_env_file_content(&content).map_err(|e| format!("{path}: {e}"))
}

fn is_safe_tty_env_value(value: &str) -> bool {
    if value.is_empty() || value.len() > MAX_TTY_ENV_LEN {
        return false;
    }
    let mut bytes = value.bytes();
    let Some(first) = bytes.next() else {
        return false;
    };
    if !first.is_ascii_alphanumeric() {
        return false;
    }
    bytes.all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'+'))
}

fn append_tty_env(
    env_vars: &mut Vec<(String, String)>,
    is_tty: bool,
    lookup: impl Fn(&str) -> Option<String>,
) {
    if !is_tty {
        return;
    }
    for key in ["TERM", "COLORTERM"] {
        if env_vars.iter().any(|(k, _)| k == key) {
            continue;
        }
        if let Some(value) = lookup(key) {
            if is_safe_tty_env_value(&value) {
                env_vars.push((key.to_owned(), value));
            }
        }
    }
}

fn nsenter_command(
    pid: u32,
    identity: ContainerIdentity,
    env_vars: &[(String, String)],
    command_and_args: impl IntoIterator<Item = OsString>,
) -> Command {
    let mut command = Command::new(NSENTER);
    command.env_clear();
    let mut has_path = false;
    for (key, value) in env_vars {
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

    let mut env_vars = env_for(container_name);
    for path in env_files_for(container_name) {
        match load_env_file(path) {
            Ok(file_vars) => env_vars.extend(file_vars),
            Err(err) => {
                eprintln!("exec-in-container: {err}");
                return ExitCode::from(1);
            }
        }
    }
    let is_tty = std::io::stdin().is_terminal() || std::io::stdout().is_terminal();
    append_tty_env(&mut env_vars, is_tty, |key| env::var(key).ok());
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
            &[
                ("HOME".to_owned(), "/home/t3".to_owned()),
                ("PATH".to_owned(), "/bin".to_owned()),
            ],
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
    fn parses_env_file_with_comments_quotes_and_base64() {
        let input = "\
            # comment\n\
            ; semicolon comment\n\
            \n\
            ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64=abc123==\n\
            QUOTED_SINGLE='hello world'\n\
            QUOTED_DOUBLE=\"line1\\nline2\\\"ok\\\"\"\n\
            EMPTY=\n\
        ";
        let vars = parse_env_file_content(input).unwrap();
        assert_eq!(
            vars,
            vec![
                (
                    "ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64".to_owned(),
                    "abc123==".to_owned()
                ),
                ("QUOTED_SINGLE".to_owned(), "hello world".to_owned()),
                ("QUOTED_DOUBLE".to_owned(), "line1\nline2\"ok\"".to_owned()),
                ("EMPTY".to_owned(), "".to_owned()),
            ]
        );
    }

    #[test]
    fn blocks_dangerous_loader_and_path_vars_from_env_files() {
        let input = "\
            LD_PRELOAD=/tmp/evil.so\n\
            LD_LIBRARY_PATH=/tmp\n\
            GLIBC_TUNABLES=glibc.malloc.check=1\n\
            PATH=/tmp/evil\n\
            BASH_ENV=/tmp/evil.sh\n\
            SAFE_SECRET=keep-me\n\
        ";
        let vars = parse_env_file_content(input).unwrap();
        assert_eq!(vars, vec![("SAFE_SECRET".to_owned(), "keep-me".to_owned())]);
    }

    #[test]
    fn rejects_invalid_env_file_entries_and_nul_bytes() {
        assert!(parse_env_file_content("NO_EQUALS_LINE\n").is_err());
        assert!(parse_env_file_content("1BAD_KEY=val\n").is_err());
        assert!(parse_env_file_content("GOOD=bad\0val\n").is_err());
    }

    #[test]
    fn rejects_relative_and_non_root_env_files() {
        assert!(load_env_file("relative/path.env").is_err());
        let tmp =
            env::temp_dir().join(format!("exec-in-container-test-{}.env", std::process::id()));
        fs::write(&tmp, "FOO=bar\n").unwrap();
        // Unit tests run unprivileged, so the temp file is not owned by root.
        let result = load_env_file(tmp.to_str().unwrap());
        let _ = fs::remove_file(&tmp);
        assert!(result.is_err());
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
    fn forwards_validated_tty_env_only_when_interactive() {
        let mut non_tty = vec![("HOME".to_owned(), "/data".to_owned())];
        append_tty_env(&mut non_tty, false, |k| match k {
            "TERM" => Some("xterm-256color".to_owned()),
            "COLORTERM" => Some("truecolor".to_owned()),
            _ => None,
        });
        assert_eq!(non_tty, vec![("HOME".to_owned(), "/data".to_owned())]);

        let mut tty = vec![("HOME".to_owned(), "/data".to_owned())];
        append_tty_env(&mut tty, true, |k| match k {
            "TERM" => Some("xterm-256color".to_owned()),
            "COLORTERM" => Some("truecolor".to_owned()),
            _ => None,
        });
        assert_eq!(
            tty,
            vec![
                ("HOME".to_owned(), "/data".to_owned()),
                ("TERM".to_owned(), "xterm-256color".to_owned()),
                ("COLORTERM".to_owned(), "truecolor".to_owned()),
            ]
        );

        let mut hostile = Vec::new();
        append_tty_env(&mut hostile, true, |k| match k {
            "TERM" => Some("../etc/passwd".to_owned()),
            "COLORTERM" => Some("bad value".to_owned()),
            _ => None,
        });
        assert!(hostile.is_empty());

        let mut preset = vec![("TERM".to_owned(), "dumb".to_owned())];
        append_tty_env(&mut preset, true, |k| match k {
            "TERM" => Some("xterm-256color".to_owned()),
            _ => None,
        });
        assert_eq!(preset, vec![("TERM".to_owned(), "dumb".to_owned())]);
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
