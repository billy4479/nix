use std::collections::{HashMap, HashSet};
use std::fs;
use std::io::{Read, Write};
use std::net::TcpListener;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::thread;
use std::time::{Duration, Instant, SystemTime};

use crate::gate_client::GateClient;
use crate::json::{escape_json_string, parse_json};
use crate::lease::{LeaseConfig, LeaseManager};
use crate::protocol::{
    ExitResponse, FRAME_EXIT, FRAME_READY, FRAME_START, FRAME_STATUS, FRAME_STDERR, FRAME_STDIN,
    FRAME_STDIN_EOF, FRAME_STDOUT, FrameWriter, StartRequest, read_frame,
};
use crate::server::Server;

static TMP_SEQ: AtomicU64 = AtomicU64::new(0);

fn temp_dir(name: &str) -> PathBuf {
    let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let dir = std::env::temp_dir().join(format!(
        "agent-exec-test-{}-{}-{seq}",
        name,
        std::process::id()
    ));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).unwrap();
    dir
}

struct ActionSlot {
    mu: Mutex<Vec<String>>,
    cv: Condvar,
}

impl ActionSlot {
    fn new() -> Self {
        Self {
            mu: Mutex::new(Vec::new()),
            cv: Condvar::new(),
        }
    }

    fn push(&self, action: String) {
        let mut q = self.mu.lock().unwrap();
        q.push(action);
        self.cv.notify_all();
    }

    fn pop_timeout(&self, timeout: Duration) -> Option<String> {
        let mut q = self.mu.lock().unwrap();
        let deadline = Instant::now() + timeout;
        loop {
            if !q.is_empty() {
                return Some(q.remove(0));
            }
            let now = Instant::now();
            if now >= deadline {
                return None;
            }
            let (new_q, _) = self.cv.wait_timeout(q, deadline - now).unwrap();
            q = new_q;
        }
    }
}

struct FakeGateState {
    next_id: usize,
    tokens: Vec<String>,
    sent: Vec<String>,
    edits: Vec<String>,
    actions: HashMap<String, Arc<ActionSlot>>,
    fail_edit: bool,
    edit_delay: Duration,
    force_wait_timeout: bool,
}

struct FakeGate {
    addr: String,
    state: Arc<Mutex<FakeGateState>>,
    stop: Arc<AtomicBool>,
}

impl FakeGate {
    fn start() -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let addr = listener.local_addr().unwrap().to_string();
        let state = Arc::new(Mutex::new(FakeGateState {
            next_id: 0,
            tokens: Vec::new(),
            sent: Vec::new(),
            edits: Vec::new(),
            actions: HashMap::new(),
            fail_edit: false,
            edit_delay: Duration::ZERO,
            force_wait_timeout: false,
        }));
        let stop = Arc::new(AtomicBool::new(false));

        let state_bg = Arc::clone(&state);
        let stop_bg = Arc::clone(&stop);
        thread::spawn(move || {
            while !stop_bg.load(Ordering::Acquire) {
                match listener.accept() {
                    Ok((mut stream, _)) => {
                        let _ = stream.set_nonblocking(false);
                        let st = Arc::clone(&state_bg);
                        thread::spawn(move || handle_fake_http(&mut stream, &st));
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                        thread::sleep(Duration::from_millis(5));
                    }
                    Err(_) => break,
                }
            }
        });

        Self { addr, state, stop }
    }

    fn client(&self) -> GateClient {
        GateClient::tcp(&self.addr)
    }

    fn wait_token(&self, idx: usize) -> String {
        let deadline = Instant::now() + Duration::from_secs(3);
        while Instant::now() < deadline {
            let st = self.state.lock().unwrap();
            if st.tokens.len() > idx {
                return st.tokens[idx].clone();
            }
            drop(st);
            thread::sleep(Duration::from_millis(10));
        }
        panic!("timed out waiting for token #{idx}");
    }

    fn click(&self, token: &str, action: &str) {
        let slot = {
            let st = self.state.lock().unwrap();
            st.actions.get(token).cloned().expect("unknown token")
        };
        slot.push(action.to_owned());
    }
}

impl Drop for FakeGate {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
    }
}

fn handle_fake_http(stream: &mut std::net::TcpStream, state: &Mutex<FakeGateState>) {
    let mut buf = Vec::new();
    let mut tmp = [0u8; 4096];
    let header_end = loop {
        let Ok(n) = stream.read(&mut tmp) else {
            return;
        };
        if n == 0 {
            return;
        }
        buf.extend_from_slice(&tmp[..n]);
        if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            break pos;
        }
    };
    let header_str = String::from_utf8_lossy(&buf[..header_end]).into_owned();
    let mut lines = header_str.split("\r\n");
    let req_line = lines.next().unwrap_or("");
    let mut parts = req_line.split_whitespace();
    let method = parts.next().unwrap_or("");
    let path = parts.next().unwrap_or("");
    let mut content_len = 0usize;
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            if k.eq_ignore_ascii_case("content-length") {
                content_len = v.trim().parse().unwrap_or(0);
            }
        }
    }
    let mut body = buf[header_end + 4..].to_vec();
    while body.len() < content_len {
        let Ok(n) = stream.read(&mut tmp) else {
            return;
        };
        if n == 0 {
            break;
        }
        body.extend_from_slice(&tmp[..n]);
    }
    body.truncate(content_len);

    if method == "POST" && path == "/v1/messages" {
        let val = parse_json(&String::from_utf8_lossy(&body)).unwrap();
        let html = val
            .get("html")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_owned();
        let (tok, id) = {
            let mut st = state.lock().unwrap();
            st.next_id += 1;
            let id = st.next_id;
            let tok = format!("tok-{id}");
            st.tokens.push(tok.clone());
            st.sent.push(html);
            st.actions.insert(tok.clone(), Arc::new(ActionSlot::new()));
            (tok, id)
        };
        let resp = format!(
            "{{\"token\":{},\"message_id\":{id}}}",
            escape_json_string(&tok)
        );
        write_http(stream, 200, &resp);
    } else if method == "POST" && path.ends_with("/edit") {
        let (fail, delay) = {
            let st = state.lock().unwrap();
            (st.fail_edit, st.edit_delay)
        };
        if !delay.is_zero() {
            thread::sleep(delay);
        }
        if fail {
            write_http(stream, 502, "{\"error\":\"edit failed\"}");
            return;
        }
        let val = parse_json(&String::from_utf8_lossy(&body)).unwrap();
        let html = val
            .get("html")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_owned();
        state.lock().unwrap().edits.push(html);
        write_http(stream, 200, "{\"ok\":true}");
    } else if method == "DELETE" {
        write_http(stream, 200, "{\"ok\":true}");
    } else if method == "GET" && path.contains("/wait") {
        let path_no_q = path.split('?').next().unwrap_or(path);
        let tok = path_no_q
            .strip_prefix("/v1/messages/")
            .and_then(|s| s.strip_suffix("/wait"))
            .unwrap_or("");
        let (slot, force_timeout) = {
            let st = state.lock().unwrap();
            (st.actions.get(tok).cloned(), st.force_wait_timeout)
        };
        let Some(slot) = slot else {
            write_http(stream, 404, "{\"error\":\"not found\"}");
            return;
        };
        let wait_dur = if force_timeout {
            Duration::from_millis(40)
        } else {
            Duration::from_secs(5)
        };
        match slot.pop_timeout(wait_dur) {
            Some(act) => {
                let resp = format!("{{\"action\":{}}}", escape_json_string(&act));
                write_http(stream, 200, &resp);
            }
            None => {
                write_http(stream, 408, "{\"error\":\"timeout\"}");
            }
        }
    } else {
        write_http(stream, 404, "{\"error\":\"not found\"}");
    }
}

fn write_http(stream: &mut std::net::TcpStream, status: u16, body: &str) {
    let resp = format!(
        "HTTP/1.1 {status} OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
    let _ = stream.write_all(resp.as_bytes());
}

struct ExecResult {
    stdout: String,
    stderr: String,
    code: i32,
    err_msg: String,
}

fn run_test_request(
    sock_path: &std::path::Path,
    container: &str,
    reason: &str,
    args: &[&str],
    stdin: &str,
) -> ExecResult {
    let mut conn = UnixStream::connect(sock_path).unwrap();
    let fw = FrameWriter::new(conn.try_clone().unwrap());
    let req = StartRequest {
        container: container.to_owned(),
        args: args.iter().map(|s| (*s).to_owned()).collect(),
        reason: reason.to_owned(),
    };
    fw.write_frame(FRAME_START, req.to_json().as_bytes())
        .unwrap();

    let mut stdout = Vec::new();
    let mut stderr = Vec::new();
    loop {
        let (kind, payload) = read_frame(&mut conn).unwrap();
        match kind {
            FRAME_READY => {
                if !stdin.is_empty() {
                    let _ = fw.write_frame(FRAME_STDIN, stdin.as_bytes());
                }
                let _ = fw.write_frame(FRAME_STDIN_EOF, &[]);
            }
            FRAME_STDOUT => stdout.extend_from_slice(&payload),
            FRAME_STDERR | FRAME_STATUS => stderr.extend_from_slice(&payload),
            FRAME_EXIT => {
                let resp = ExitResponse::from_json(&payload).unwrap();
                return ExecResult {
                    stdout: String::from_utf8_lossy(&stdout).into_owned(),
                    stderr: String::from_utf8_lossy(&stderr).into_owned(),
                    code: resp.code,
                    err_msg: resp.error,
                };
            }
            _ => {}
        }
    }
}

fn create_fake_exec(dir: &std::path::Path) -> PathBuf {
    let fake_exec = dir.join("fake-exec");
    fs::write(
        &fake_exec,
        "#!/bin/sh\ncontainer=\"$1\"\nshift\nexec \"$@\"\n",
    )
    .unwrap();
    let mut perms = fs::metadata(&fake_exec).unwrap().permissions();
    perms.set_mode(0o755);
    fs::set_permissions(&fake_exec, perms).unwrap();
    fake_exec
}

#[test]
fn json_roundtrip_and_escapes() {
    let req = StartRequest {
        container: "app".to_owned(),
        args: vec!["echo".to_owned(), "hello \"world\"\nline2".to_owned()],
        reason: "test & check".to_owned(),
    };
    let parsed = StartRequest::from_json(req.to_json().as_bytes()).unwrap();
    assert_eq!(parsed, req);

    // Deeply nested JSON must fail cleanly instead of overflowing the stack.
    let deep = format!("{}{}", "[".repeat(200), "]".repeat(200));
    let err = parse_json(&deep).unwrap_err();
    assert!(err.contains("depth"), "unexpected err: {err}");
}

#[test]
fn once_lease_revoke_and_deny() {
    let fg = FakeGate::start();
    let tmp = temp_dir("flow");
    let fake_exec = create_fake_exec(&tmp);
    let sock_path = tmp.join("control.sock");
    let ln = UnixListener::bind(&sock_path).unwrap();
    ln.set_nonblocking(true).unwrap();

    let srv = Arc::new(Server {
        exec_bin: fake_exec.to_string_lossy().into_owned(),
        allowed_containers: HashSet::from(["app".to_owned()]),
        leases: LeaseManager::new(LeaseConfig {
            gate: fg.client(),
            request_ttl: Duration::from_secs(5),
            deny_cooldown: Duration::from_secs(30),
            now: None,
        }),
    });
    let shutdown = Arc::new(AtomicBool::new(false));
    let srv_bg = Arc::clone(&srv);
    let shut_bg = Arc::clone(&shutdown);
    thread::spawn(move || {
        while !shut_bg.load(Ordering::Acquire) {
            match ln.accept() {
                Ok((c, _)) => {
                    let _ = c.set_nonblocking(false);
                    let s = Arc::clone(&srv_bg);
                    let sh = Arc::clone(&shut_bg);
                    thread::spawn(move || s.handle_conn(&sh, c));
                }
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                    thread::sleep(Duration::from_millis(5));
                }
                Err(_) => break,
            }
        }
    });

    // 1. Disallowed container is rejected without sending a Telegram prompt.
    let res = run_test_request(&sock_path, "forbidden", "nope", &["echo", "hi"], "");
    assert_eq!(res.code, 1);
    assert!(res.err_msg.contains("not allowed"));
    assert_eq!(fg.state.lock().unwrap().sent.len(), 0);

    // 2. Approve once: executes command with stdin/stdout, does not create a lease.
    let sp = sock_path.clone();
    let h =
        thread::spawn(move || run_test_request(&sp, "app", "test once", &["cat"], "hello-stdin"));
    let tok0 = fg.wait_token(0);
    fg.click(&tok0, "once");
    let res = h.join().unwrap();
    assert_eq!(res.code, 0);
    assert_eq!(res.stdout, "hello-stdin");
    assert!(res.stderr.contains("waiting for Telegram approval"));

    // 3. Approve 5m: creates lease, second command runs without prompting and updates Telegram message.
    let sp = sock_path.clone();
    let h = thread::spawn(move || run_test_request(&sp, "app", "debug", &["echo", "first"], ""));
    let tok1 = fg.wait_token(1);
    fg.click(&tok1, "5m");
    let res = h.join().unwrap();
    assert_eq!(res.code, 0);
    assert_eq!(res.stdout.trim(), "first");

    let res2 = run_test_request(&sock_path, "app", "debug", &["echo", "second"], "");
    assert_eq!(res2.code, 0);
    assert_eq!(res2.stdout.trim(), "second");

    let deadline = Instant::now() + Duration::from_secs(2);
    let mut joined = String::new();
    while Instant::now() < deadline {
        joined = fg.state.lock().unwrap().edits.join("\n---\n");
        if joined.contains("echo first") && joined.contains("echo second") {
            break;
        }
        thread::sleep(Duration::from_millis(10));
    }
    assert!(
        joined.contains("echo first") && joined.contains("echo second"),
        "expected both commands in edits, got:\n{joined}"
    );

    // 4. Revoke while a command is running kills the in-flight command immediately.
    let sp = sock_path.clone();
    let h = thread::spawn(move || run_test_request(&sp, "app", "long", &["sleep", "30"], ""));
    thread::sleep(Duration::from_millis(100));
    fg.click(&tok1, "revoke");
    let res = h.join().unwrap();
    assert_eq!(res.code, 137);
    assert!(res.err_msg.contains("revoked"), "got: {}", res.err_msg);

    // 5. Deny triggers cooldown.
    let sp = sock_path.clone();
    let h = thread::spawn(move || run_test_request(&sp, "app", "blocked", &["echo", "no"], ""));
    let tok2 = fg.wait_token(2);
    fg.click(&tok2, "deny");
    let res = h.join().unwrap();
    assert_eq!(res.code, 77);
    assert!(res.err_msg.contains("denied"));

    let res_cd = run_test_request(&sock_path, "app", "retry", &["echo", "no"], "");
    assert_eq!(res_cd.code, 77);
    assert!(res_cd.err_msg.contains("wait before retrying"));

    shutdown.store(true, Ordering::Release);
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn lease_fails_closed_and_blocks_concurrent_callers_while_installing_revoke() {
    let fg = FakeGate::start();
    {
        let mut st = fg.state.lock().unwrap();
        st.fail_edit = true;
        st.edit_delay = Duration::from_millis(80);
    }

    let lm = LeaseManager::new(LeaseConfig {
        gate: fg.client(),
        request_ttl: Duration::from_secs(5),
        deny_cooldown: Duration::from_secs(60),
        now: None,
    });

    let lm1 = Arc::clone(&lm);
    let h1 = thread::spawn(move || {
        let cancel = AtomicBool::new(false);
        lm1.ensure_approved("app", "echo hi", "test", &cancel, || {})
    });
    let tok = fg.wait_token(0);
    fg.click(&tok, "5m");

    // While install_revoke_button is in flight, a concurrent caller must NOT
    // observe an active lease (it must see pending).
    thread::sleep(Duration::from_millis(30));
    let cancel2 = AtomicBool::new(false);
    let res2 = lm.ensure_approved("app", "echo sneak", "test", &cancel2, || {});
    assert!(
        res2.is_err(),
        "concurrent caller must not slip in before revoke button is installed"
    );

    let err = h1.join().unwrap().unwrap_err();
    assert!(err.contains("revoke button"), "unexpected err: {err}");
    assert!(!lm.revoke("app", None, "test"));
}

#[test]
fn expiry_cleans_up_even_with_clock_jitter_and_kills_active_procs() {
    let fg = FakeGate::start();
    // Force wait_action to return 408 quickly while local clock is still
    // before lease_until (simulating timer jitter).
    fg.state.lock().unwrap().force_wait_timeout = false;

    let fixed_now = SystemTime::now();
    let lm = LeaseManager::new(LeaseConfig {
        gate: fg.client(),
        request_ttl: Duration::from_secs(5),
        deny_cooldown: Duration::from_secs(60),
        now: Some(Arc::new(move || fixed_now)),
    });

    let lm1 = Arc::clone(&lm);
    let h = thread::spawn(move || {
        let cancel = AtomicBool::new(false);
        lm1.ensure_approved("app", "echo hi", "test", &cancel, || {})
    });
    let tok = fg.wait_token(0);
    fg.state.lock().unwrap().force_wait_timeout = true;
    fg.click(&tok, "5m");
    let grant = h.join().unwrap().unwrap();
    assert!(grant.leased);

    let killed_reason = Arc::new(Mutex::new(String::new()));
    let kr = Arc::clone(&killed_reason);
    let _ = lm.register_proc(
        "app",
        &grant,
        Box::new(move |r| {
            *kr.lock().unwrap() = r.to_owned();
        }),
    );

    let deadline = Instant::now() + Duration::from_secs(2);
    while Instant::now() < deadline {
        if killed_reason.lock().unwrap().as_str() == "expired" {
            break;
        }
        thread::sleep(Duration::from_millis(10));
    }
    assert_eq!(killed_reason.lock().unwrap().as_str(), "expired");
    assert!(!lm.revoke("app", None, "test"));
}

#[test]
fn disconnect_kills_child_even_with_unread_stdin() {
    let fg = FakeGate::start();
    let tmp = temp_dir("disconnect");
    let fake_exec = create_fake_exec(&tmp);
    let sock_path = tmp.join("control.sock");
    let ln = UnixListener::bind(&sock_path).unwrap();

    let srv = Arc::new(Server {
        exec_bin: fake_exec.to_string_lossy().into_owned(),
        allowed_containers: HashSet::from(["app".to_owned()]),
        leases: LeaseManager::new(LeaseConfig {
            gate: fg.client(),
            request_ttl: Duration::from_secs(5),
            deny_cooldown: Duration::from_secs(60),
            now: None,
        }),
    });

    let (done_tx, done_rx) = std::sync::mpsc::channel();
    let srv_bg = Arc::clone(&srv);
    thread::spawn(move || {
        let (c, _) = ln.accept().unwrap();
        let shutdown = Arc::new(AtomicBool::new(false));
        srv_bg.handle_conn(&shutdown, c);
        let _ = done_tx.send(());
    });

    let mut conn = UnixStream::connect(&sock_path).unwrap();
    let fw = FrameWriter::new(conn.try_clone().unwrap());
    let req = StartRequest {
        container: "app".to_owned(),
        args: vec!["sleep".to_owned(), "30".to_owned()],
        reason: "disconnect test".to_owned(),
    };
    fw.write_frame(FRAME_START, req.to_json().as_bytes())
        .unwrap();

    let tok = fg.wait_token(0);
    fg.click(&tok, "once");

    loop {
        let (kind, _) = read_frame(&mut conn).unwrap();
        if kind == FRAME_READY {
            break;
        }
    }
    // Fill the child stdin pipe (~64 KiB) and sync_channel(32) without filling
    // the client Unix socket buffer, so the server enters stdin backpressure
    // and must detect disconnect via POLLRDHUP.
    let pipe_fill = vec![b'x'; 16 * 1024];
    for _ in 0..5 {
        fw.write_frame(FRAME_STDIN, &pipe_fill).unwrap();
    }
    let small = vec![b'y'; 1024];
    for _ in 0..40 {
        fw.write_frame(FRAME_STDIN, &small).unwrap();
    }
    drop(fw);
    drop(conn);

    done_rx
        .recv_timeout(Duration::from_secs(3))
        .expect("handle_conn did not exit after client disconnect with unread stdin");

    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn lease_refresh_is_not_dropped_across_lease_transitions() {
    let fg = FakeGate::start();
    let lm = LeaseManager::new(LeaseConfig {
        gate: fg.client(),
        request_ttl: Duration::from_secs(5),
        deny_cooldown: Duration::from_secs(60),
        now: None,
    });

    // Lease A: start and trigger a slow async refresh.
    let lm1 = Arc::clone(&lm);
    let h1 = thread::spawn(move || {
        let cancel = AtomicBool::new(false);
        lm1.ensure_approved("app", "cmd-a1", "r1", &cancel, || {})
    });
    let tok_a = fg.wait_token(0);
    fg.click(&tok_a, "5m");
    h1.join().unwrap().unwrap();

    fg.state.lock().unwrap().edit_delay = Duration::from_millis(120);
    let cancel = AtomicBool::new(false);
    lm.ensure_approved("app", "cmd-a2", "r1", &cancel, || {})
        .unwrap();
    thread::sleep(Duration::from_millis(20));

    // Revoke lease A while its refresh is in flight, then start lease B.
    fg.state.lock().unwrap().edit_delay = Duration::ZERO;
    assert!(lm.revoke("app", Some(&tok_a), "test"));

    let lm2 = Arc::clone(&lm);
    let h2 = thread::spawn(move || {
        let cancel = AtomicBool::new(false);
        lm2.ensure_approved("app", "cmd-b1", "r2", &cancel, || {})
    });
    let tok_b = fg.wait_token(1);
    fg.click(&tok_b, "5m");
    h2.join().unwrap().unwrap();

    lm.ensure_approved("app", "cmd-b2", "r2", &cancel, || {})
        .unwrap();

    let deadline = Instant::now() + Duration::from_secs(2);
    let mut joined = String::new();
    while Instant::now() < deadline {
        joined = fg.state.lock().unwrap().edits.join("\n---\n");
        if joined.contains("cmd-b1") && joined.contains("cmd-b2") {
            break;
        }
        thread::sleep(Duration::from_millis(10));
    }
    assert!(
        joined.contains("cmd-b1") && joined.contains("cmd-b2"),
        "lease B refresh was lost; edits:\n{joined}"
    );
}
