mod config;
mod ffi;
mod mount;

use std::env;
use std::fs;
use std::os::unix::process::CommandExt;
use std::process::{Command, ExitCode};

use config::ContainerConfig;

fn main() -> ExitCode {
    let mut args = env::args_os().skip(1);
    let Some(config_path) = args.next() else {
        eprintln!("Usage: container-run <config-file>");
        return ExitCode::from(2);
    };
    if args.next().is_some() {
        eprintln!("container-run: expected exactly one argument (<config-file>)");
        return ExitCode::from(2);
    }

    let raw = match fs::read_to_string(&config_path) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("container-run: failed to read {:?}: {e}", config_path);
            return ExitCode::from(1);
        }
    };

    let cfg = match ContainerConfig::parse(&raw) {
        Ok(c) => c,
        Err(e) => {
            eprintln!("container-run: invalid config: {e}");
            return ExitCode::from(1);
        }
    };

    if let Err(e) = ffi::setup_uts(&cfg.name) {
        eprintln!("container-run({}): UTS setup failed: {e}", cfg.name);
        return ExitCode::from(1);
    }

    if let Err(e) = mount::setup_rootfs(&cfg) {
        eprintln!("container-run({}): rootfs setup failed: {e}", cfg.name);
        return ExitCode::from(1);
    }

    if let Err(e) = env::set_current_dir(&cfg.working_directory) {
        eprintln!(
            "container-run({}): chdir({:?}) failed: {e}",
            cfg.name, cfg.working_directory
        );
        return ExitCode::from(1);
    }

    if let Err(e) = ffi::drop_privileges(cfg.uid, cfg.gid, &cfg.capabilities, cfg.no_new_privileges)
    {
        eprintln!("container-run({}): privilege drop failed: {e}", cfg.name);
        return ExitCode::from(1);
    }

    let err = Command::new(&cfg.command[0])
        .env("PATH", &cfg.path_env)
        .args(&cfg.command[1..])
        .exec();
    eprintln!(
        "container-run({}): exec({:?}) failed: {err}",
        cfg.name, cfg.command[0]
    );
    ExitCode::from(126)
}
