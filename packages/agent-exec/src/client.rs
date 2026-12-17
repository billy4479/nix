use std::io::{self, Read, Write};
use std::os::unix::net::UnixStream;
use std::sync::Arc;
use std::thread;

use crate::protocol::{
    ExitResponse, FRAME_EXIT, FRAME_READY, FRAME_START, FRAME_STATUS, FRAME_STDERR, FRAME_STDIN,
    FRAME_STDIN_EOF, FRAME_STDOUT, FrameWriter, StartRequest, read_frame,
};

pub const DEFAULT_CONTROL_SOCKET: &str = "/run/agent-exec/control.sock";

pub fn run_client(socket_path: &str, reason: &str, container: &str, cmd_args: &[String]) -> i32 {
    let mut conn = match UnixStream::connect(socket_path) {
        Ok(c) => c,
        Err(e) => {
            eprintln!("agent-exec: failed to connect to {socket_path}: {e}");
            return 1;
        }
    };
    let write_conn = match conn.try_clone() {
        Ok(c) => c,
        Err(e) => {
            eprintln!("agent-exec: clone socket: {e}");
            return 1;
        }
    };
    let fw = Arc::new(FrameWriter::new(write_conn));

    let start = StartRequest {
        container: container.to_owned(),
        args: cmd_args.to_vec(),
        reason: reason.to_owned(),
    };
    if let Err(e) = fw.write_frame(FRAME_START, start.to_json().as_bytes()) {
        eprintln!("agent-exec: send request: {e}");
        return 1;
    }

    let mut stdin_started = false;
    loop {
        let (kind, payload) = match read_frame(&mut conn) {
            Ok(f) => f,
            Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => {
                eprintln!("agent-exec: connection closed unexpectedly");
                return 1;
            }
            Err(e) => {
                eprintln!("agent-exec: read error: {e}");
                return 1;
            }
        };

        match kind {
            FRAME_READY => {
                if !stdin_started {
                    stdin_started = true;
                    let fw_in = Arc::clone(&fw);
                    thread::spawn(move || {
                        let mut stdin = io::stdin().lock();
                        let mut buf = [0u8; 32 * 1024];
                        loop {
                            match stdin.read(&mut buf) {
                                Ok(0) => {
                                    let _ = fw_in.write_frame(FRAME_STDIN_EOF, &[]);
                                    return;
                                }
                                Ok(n) => {
                                    if fw_in.write_frame(FRAME_STDIN, &buf[..n]).is_err() {
                                        return;
                                    }
                                }
                                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                                Err(_) => {
                                    let _ = fw_in.write_frame(FRAME_STDIN_EOF, &[]);
                                    return;
                                }
                            }
                        }
                    });
                }
            }
            FRAME_STATUS | FRAME_STDERR => {
                let _ = io::stderr().write_all(&payload);
            }
            FRAME_STDOUT => {
                let _ = io::stdout().write_all(&payload);
            }
            FRAME_EXIT => match ExitResponse::from_json(&payload) {
                Ok(resp) => {
                    if !resp.error.trim().is_empty() {
                        eprintln!("agent-exec: {}", resp.error);
                    }
                    return resp.code;
                }
                Err(e) => {
                    eprintln!("agent-exec: invalid exit response: {e}");
                    return 1;
                }
            },
            _ => {}
        }
    }
}
