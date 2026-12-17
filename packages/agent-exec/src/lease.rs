use std::collections::{HashMap, VecDeque};
use std::ffi::CStr;
use std::fmt::Write as _;
use std::sync::atomic::AtomicBool;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use crate::gate_client::{GateButton, GateClient, GateError};

const MAX_TELEGRAM_HTML_BYTES: usize = 3800;
const MAX_COMMAND_DISPLAY_LEN: usize = 180;
const MAX_REASON_LEN: usize = 200;
const MAX_STORED_COMMANDS: usize = 256;

pub type KillFn = Box<dyn Fn(&str) + Send + Sync>;

struct ContainerLease {
    pending: bool,
    cooldown_until: Option<SystemTime>,
    lease_until: Option<SystemTime>,
    lease_dur: Duration,
    lease_token: String,
    lease_reason: String,
    commands: VecDeque<String>,
    omitted_commands: usize,
    next_proc_id: usize,
    active_procs: HashMap<usize, KillFn>,
    refresh_running: bool,
    refresh_dirty: bool,
    edit_mu: Arc<Mutex<()>>,
}

impl ContainerLease {
    fn new() -> Self {
        Self {
            pending: false,
            cooldown_until: None,
            lease_until: None,
            lease_dur: Duration::ZERO,
            lease_token: String::new(),
            lease_reason: String::new(),
            commands: VecDeque::new(),
            omitted_commands: 0,
            next_proc_id: 0,
            active_procs: HashMap::new(),
            refresh_running: false,
            refresh_dirty: false,
            edit_mu: Arc::new(Mutex::new(())),
        }
    }
}

pub struct LeaseConfig {
    pub gate: GateClient,
    pub request_ttl: Duration,
    pub deny_cooldown: Duration,
    pub now: Option<Arc<dyn Fn() -> SystemTime + Send + Sync>>,
}

pub struct LeaseManager {
    mu: Mutex<HashMap<String, ContainerLease>>,
    gate: GateClient,
    now_fn: Arc<dyn Fn() -> SystemTime + Send + Sync>,
    request_ttl: Duration,
    deny_cooldown: Duration,
}

#[derive(Debug, Clone)]
pub struct ApprovalGrant {
    pub leased: bool,
    pub token: String,
}

impl LeaseManager {
    pub fn new(cfg: LeaseConfig) -> Arc<Self> {
        let now_fn = cfg.now.unwrap_or_else(|| Arc::new(SystemTime::now));
        let request_ttl = if cfg.request_ttl.is_zero() {
            Duration::from_secs(120)
        } else {
            cfg.request_ttl
        };
        let deny_cooldown = if cfg.deny_cooldown.is_zero() {
            Duration::from_secs(60)
        } else {
            cfg.deny_cooldown
        };
        Arc::new(Self {
            mu: Mutex::new(HashMap::new()),
            gate: cfg.gate,
            now_fn,
            request_ttl,
            deny_cooldown,
        })
    }

    fn now(&self) -> SystemTime {
        (self.now_fn)()
    }

    pub fn ensure_approved(
        self: &Arc<Self>,
        container: &str,
        cmd_display: &str,
        reason: &str,
        cancel: &AtomicBool,
        on_waiting: impl FnOnce(),
    ) -> Result<ApprovalGrant, String> {
        let reason = sanitize_reason(reason);
        let cmd_display = truncate(cmd_display, MAX_COMMAND_DISPLAY_LEN);

        let edit_mu: Arc<Mutex<()>>;
        {
            let mut map = self.mu.lock().unwrap_or_else(|e| e.into_inner());
            let st = map
                .entry(container.to_owned())
                .or_insert_with(ContainerLease::new);
            let now = self.now();
            if st.lease_until.is_some_and(|u| now < u) && !st.lease_token.is_empty() {
                if st.commands.len() >= MAX_STORED_COMMANDS {
                    st.commands.pop_front();
                    st.omitted_commands += 1;
                }
                st.commands.push_back(cmd_display);
                let token = st.lease_token.clone();
                drop(map);
                // Coalesce Telegram message edits asynchronously so commands do not
                // block on Telegram RTT or trigger rate limits during bursts.
                self.schedule_lease_refresh(container.to_owned());
                return Ok(ApprovalGrant {
                    leased: true,
                    token,
                });
            }
            if st.cooldown_until.is_some_and(|u| now < u) {
                return Err(
                    "approval recently denied for this container; please wait before retrying"
                        .to_owned(),
                );
            }
            if st.pending {
                return Err("an approval request is already pending for this container".to_owned());
            }
            st.pending = true;
            edit_mu = Arc::clone(&st.edit_mu);
        }

        let clear_pending = || {
            let mut map = self.mu.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(st) = map.get_mut(container) {
                st.pending = false;
            }
        };

        let prompt_text = format_prompt_message(container, &cmd_display, &reason);
        let row1 = [
            GateButton {
                text: "Approve once",
                action: "once",
            },
            GateButton {
                text: "Approve 5m",
                action: "5m",
            },
        ];
        let row2 = [
            GateButton {
                text: "Approve 15m",
                action: "15m",
            },
            GateButton {
                text: "Deny",
                action: "deny",
            },
        ];
        let buttons: [&[GateButton]; 2] = [&row1, &row2];

        let token = match self.gate.send_message(
            &prompt_text,
            &buttons,
            Duration::from_secs(10),
            Some(cancel),
        ) {
            Ok(t) => t,
            Err(e) => {
                clear_pending();
                return Err(format!("failed to send telegram approval: {e}"));
            }
        };

        on_waiting();

        let action = match self
            .gate
            .wait_action(&token, self.request_ttl, Some(cancel))
        {
            Ok(a) => a,
            Err(err) => {
                clear_pending();
                let (why, ret_err) = match err {
                    GateError::Timeout => ("timed out", "approval request timed out".to_owned()),
                    GateError::Cancelled => ("cancelled", "request cancelled".to_owned()),
                    other => ("failed", other.to_string()),
                };
                let msg = format_outcome_message(why, container, &cmd_display, &reason);
                if self
                    .gate
                    .edit_message(&token, &msg, &[], Duration::from_secs(5))
                    .is_err()
                {
                    let _ = self.gate.delete_token(&token, Duration::from_secs(5));
                }
                return Err(ret_err);
            }
        };

        match action.as_str() {
            "once" => {
                clear_pending();
                let msg =
                    format_outcome_message("approved (once)", container, &cmd_display, &reason);
                if self
                    .gate
                    .edit_message(&token, &msg, &[], Duration::from_secs(5))
                    .is_err()
                {
                    let _ = self.gate.delete_token(&token, Duration::from_secs(5));
                }
                Ok(ApprovalGrant {
                    leased: false,
                    token: String::new(),
                })
            }
            "5m" | "15m" => {
                let dur = if action == "15m" {
                    Duration::from_secs(15 * 60)
                } else {
                    Duration::from_secs(5 * 60)
                };
                let expires_at = self.now() + dur;
                let mut initial_cmds = VecDeque::with_capacity(1);
                initial_cmds.push_back(cmd_display);

                // Keep st.pending set and do not publish the lease until the
                // Telegram Revoke button is installed, so no concurrent command
                // can slip in without a working revoke control.
                if let Err(e) = self.install_revoke_button(
                    &edit_mu,
                    container,
                    &token,
                    dur,
                    expires_at,
                    &reason,
                    &initial_cmds,
                ) {
                    clear_pending();
                    let _ = self.gate.delete_token(&token, Duration::from_secs(5));
                    return Err(format!("failed to activate lease revoke button: {e}"));
                }

                {
                    let mut map = self.mu.lock().unwrap_or_else(|e| e.into_inner());
                    let st = map
                        .entry(container.to_owned())
                        .or_insert_with(ContainerLease::new);
                    st.lease_until = Some(expires_at);
                    st.lease_dur = dur;
                    st.lease_token = token.clone();
                    st.lease_reason = reason;
                    st.commands = initial_cmds;
                    st.omitted_commands = 0;
                    st.pending = false;
                }

                let mgr = Arc::clone(self);
                let container_owned = container.to_owned();
                let token_owned = token.clone();
                thread::spawn(move || {
                    mgr.watch_revoke(&container_owned, &token_owned, dur);
                });

                Ok(ApprovalGrant {
                    leased: true,
                    token,
                })
            }
            _ => {
                {
                    let mut map = self.mu.lock().unwrap_or_else(|e| e.into_inner());
                    let st = map
                        .entry(container.to_owned())
                        .or_insert_with(ContainerLease::new);
                    st.pending = false;
                    st.cooldown_until = Some(self.now() + self.deny_cooldown);
                }
                let msg = format_outcome_message("denied", container, &cmd_display, &reason);
                if self
                    .gate
                    .edit_message(&token, &msg, &[], Duration::from_secs(5))
                    .is_err()
                {
                    let _ = self.gate.delete_token(&token, Duration::from_secs(5));
                }
                Err("container exec request denied".to_owned())
            }
        }
    }

    pub fn register_proc(
        &self,
        container: &str,
        grant: &ApprovalGrant,
        kill_fn: KillFn,
    ) -> Result<usize, String> {
        if !grant.leased {
            return Ok(0);
        }
        let mut map = self.mu.lock().unwrap_or_else(|e| e.into_inner());
        let st = map
            .entry(container.to_owned())
            .or_insert_with(ContainerLease::new);
        if st.lease_token != grant.token || !st.lease_until.is_some_and(|u| self.now() < u) {
            return Err("container exec lease revoked".to_owned());
        }
        st.next_proc_id += 1;
        let id = st.next_proc_id;
        st.active_procs.insert(id, kill_fn);
        Ok(id)
    }

    pub fn unregister_proc(&self, container: &str, id: usize) {
        if id == 0 {
            return;
        }
        let mut map = self.mu.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(st) = map.get_mut(container) {
            st.active_procs.remove(&id);
        }
    }

    pub fn revoke(&self, container: &str, expected_token: Option<&str>, source: &str) -> bool {
        let (was_active, token, dur, expires_at, reason, cmds, omitted, kills, edit_mu) = {
            let mut map = self.mu.lock().unwrap_or_else(|e| e.into_inner());
            let Some(st) = map.get_mut(container) else {
                return false;
            };
            if let Some(exp) = expected_token {
                if !exp.is_empty() && st.lease_token != exp {
                    return false;
                }
            }
            let token = std::mem::take(&mut st.lease_token);
            let expires_at = st.lease_until.take();
            let was_active = !token.is_empty() && expires_at.is_some_and(|u| self.now() < u);
            let dur = st.lease_dur;
            let reason = std::mem::take(&mut st.lease_reason);
            let cmds = std::mem::take(&mut st.commands);
            let omitted = std::mem::take(&mut st.omitted_commands);
            let kills: Vec<KillFn> = st.active_procs.drain().map(|(_, f)| f).collect();
            let edit_mu = Arc::clone(&st.edit_mu);
            (
                was_active, token, dur, expires_at, reason, cmds, omitted, kills, edit_mu,
            )
        };

        for kill in kills {
            kill("revoked");
        }

        if was_active && !token.is_empty() {
            let _guard = edit_mu.lock().unwrap_or_else(|e| e.into_inner());
            let state = format!("revoked ({source})");
            let msg = format_lease_message(
                &state,
                container,
                dur,
                expires_at.unwrap_or_else(|| self.now()),
                &reason,
                &cmds,
                omitted,
            );
            if self
                .gate
                .edit_message(&token, &msg, &[], Duration::from_secs(5))
                .is_err()
            {
                let _ = self.gate.delete_token(&token, Duration::from_secs(5));
            }
        }
        was_active
    }

    fn watch_revoke(&self, container: &str, token: &str, dur: Duration) {
        match self.gate.wait_action(token, dur, None) {
            Ok(ref act) if act == "revoke" => {
                self.revoke(container, Some(token), "telegram");
                return;
            }
            Err(GateError::Timeout) => {}
            Err(_) | Ok(_) => {
                self.revoke(container, Some(token), "gate-disconnected");
                return;
            }
        }

        let (still_this, reason, expires_at, cmds, omitted, kills, edit_mu) = {
            let mut map = self.mu.lock().unwrap_or_else(|e| e.into_inner());
            let Some(st) = map.get_mut(container) else {
                return;
            };
            let still_this = st.lease_token == token;
            if !still_this {
                return;
            }
            let reason = std::mem::take(&mut st.lease_reason);
            let expires_at = st.lease_until.take();
            let cmds = std::mem::take(&mut st.commands);
            let omitted = std::mem::take(&mut st.omitted_commands);
            let kills: Vec<KillFn> = st.active_procs.drain().map(|(_, f)| f).collect();
            st.lease_token.clear();
            let edit_mu = Arc::clone(&st.edit_mu);
            (
                still_this, reason, expires_at, cmds, omitted, kills, edit_mu,
            )
        };

        for kill in kills {
            kill("expired");
        }

        if still_this {
            let _guard = edit_mu.lock().unwrap_or_else(|e| e.into_inner());
            let msg = format_lease_message(
                "expired",
                container,
                dur,
                expires_at.unwrap_or_else(|| self.now()),
                &reason,
                &cmds,
                omitted,
            );
            if self
                .gate
                .edit_message(token, &msg, &[], Duration::from_secs(5))
                .is_err()
            {
                let _ = self.gate.delete_token(token, Duration::from_secs(5));
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn install_revoke_button(
        &self,
        edit_mu: &Mutex<()>,
        container: &str,
        token: &str,
        dur: Duration,
        expires_at: SystemTime,
        reason: &str,
        commands: &VecDeque<String>,
    ) -> Result<(), GateError> {
        let msg = format_lease_message("active", container, dur, expires_at, reason, commands, 0);
        let row = [GateButton {
            text: "Revoke",
            action: "revoke",
        }];
        let buttons: [&[GateButton]; 1] = [&row];
        let _guard = edit_mu.lock().unwrap_or_else(|e| e.into_inner());
        let mut last_err = None;
        for attempt in 0..2 {
            if attempt > 0 {
                thread::sleep(Duration::from_millis(200));
            }
            match self
                .gate
                .edit_message(token, &msg, &buttons, Duration::from_secs(5))
            {
                Ok(()) => return Ok(()),
                Err(e) => last_err = Some(e),
            }
        }
        Err(last_err.unwrap_or_else(|| GateError::Other("edit failed".to_owned())))
    }

    fn schedule_lease_refresh(self: &Arc<Self>, container: String) {
        {
            let mut map = self.mu.lock().unwrap_or_else(|e| e.into_inner());
            let Some(st) = map.get_mut(&container) else {
                return;
            };
            if st.refresh_running {
                st.refresh_dirty = true;
                return;
            }
            st.refresh_running = true;
            st.refresh_dirty = false;
        }

        let mgr = Arc::clone(self);
        thread::spawn(move || {
            loop {
                let token = {
                    let map = mgr.mu.lock().unwrap_or_else(|e| e.into_inner());
                    map.get(&container)
                        .map(|st| st.lease_token.clone())
                        .unwrap_or_default()
                };
                if !token.is_empty() {
                    let _ = mgr.refresh_lease_message(&container, &token);
                }
                let mut map = mgr.mu.lock().unwrap_or_else(|e| e.into_inner());
                let Some(st) = map.get_mut(&container) else {
                    return;
                };
                if !st.refresh_dirty || st.lease_token.is_empty() {
                    st.refresh_running = false;
                    st.refresh_dirty = false;
                    return;
                }
                st.refresh_dirty = false;
            }
        });
    }

    fn refresh_lease_message(&self, container: &str, token: &str) -> Result<(), GateError> {
        let edit_mu = {
            let map = self.mu.lock().unwrap_or_else(|e| e.into_inner());
            let Some(st) = map.get(container) else {
                return Ok(());
            };
            Arc::clone(&st.edit_mu)
        };
        let _guard = edit_mu.lock().unwrap_or_else(|e| e.into_inner());
        let msg = {
            let map = self.mu.lock().unwrap_or_else(|e| e.into_inner());
            let Some(st) = map.get(container) else {
                return Ok(());
            };
            if st.lease_token != token {
                return Ok(());
            }
            format_lease_message(
                "active",
                container,
                st.lease_dur,
                st.lease_until.unwrap_or_else(|| self.now()),
                &st.lease_reason,
                &st.commands,
                st.omitted_commands,
            )
        };
        let row = [GateButton {
            text: "Revoke",
            action: "revoke",
        }];
        let buttons: [&[GateButton]; 1] = [&row];
        self.gate
            .edit_message(token, &msg, &buttons, Duration::from_secs(5))
    }
}

fn format_prompt_message(container: &str, cmd_display: &str, reason: &str) -> String {
    let mut b = format!(
        "<b>Container exec requested</b>\nContainer: <code>{}</code>\nCommand: <code>{}</code>",
        escape_html(container),
        escape_html(cmd_display),
    );
    if !reason.is_empty() {
        let _ = write!(b, "\nReason: {}", escape_html(reason));
    }
    b
}

fn format_outcome_message(
    outcome: &str,
    container: &str,
    cmd_display: &str,
    reason: &str,
) -> String {
    let mut b = format!(
        "<b>Container exec {}</b>\nContainer: <code>{}</code>\nCommand: <code>{}</code>",
        escape_html(outcome),
        escape_html(container),
        escape_html(cmd_display),
    );
    if !reason.is_empty() {
        let _ = write!(b, "\nReason: {}", escape_html(reason));
    }
    b
}

pub fn format_lease_message(
    state: &str,
    container: &str,
    dur: Duration,
    expires_at: SystemTime,
    reason: &str,
    commands: &VecDeque<String>,
    omitted_before: usize,
) -> String {
    let mut header = format!(
        "<b>Container exec lease {}</b> ({})\nContainer: <code>{}</code>\nExpires at: {}",
        escape_html(state),
        format_duration(dur),
        escape_html(container),
        format_local_time(expires_at),
    );
    if !reason.is_empty() {
        let _ = write!(header, "\nReason: {}", escape_html(reason));
    }
    if commands.is_empty() && omitted_before == 0 {
        return header;
    }
    header.push_str("\n\n<b>Commands:</b>");

    // Render as many recent commands as fit inside Telegram's 4096-byte limit,
    // formatting from newest to oldest so we stop as soon as budget is full.
    let budget = MAX_TELEGRAM_HTML_BYTES.saturating_sub(header.len());
    if budget == 0 {
        return header;
    }
    let mut tail = Vec::new();
    let mut used = 0usize;
    for cmd in commands.iter().rev() {
        let line = format!("\n\u{2022} <code>{}</code>", escape_html(cmd));
        if used + line.len() > budget {
            break;
        }
        used += line.len();
        tail.push(line);
    }
    let omitted = omitted_before + commands.len().saturating_sub(tail.len());

    let mut out = header;
    if omitted > 0 {
        let _ = write!(out, "\n<i>... {omitted} earlier command(s) omitted</i>");
    }
    for line in tail.iter().rev() {
        out.push_str(line);
    }
    out
}

fn format_duration(dur: Duration) -> String {
    let secs = dur.as_secs();
    if secs > 0 && secs % 60 == 0 {
        format!("{}m0s", secs / 60)
    } else {
        format!("{secs}s")
    }
}

#[repr(C)]
struct LibcTm {
    tm_sec: i32,
    tm_min: i32,
    tm_hour: i32,
    tm_mday: i32,
    tm_mon: i32,
    tm_year: i32,
    tm_wday: i32,
    tm_yday: i32,
    tm_isdst: i32,
    tm_gmtoff: isize,
    tm_zone: *const std::ffi::c_char,
}

unsafe extern "C" {
    fn localtime_r(timep: *const i64, result: *mut LibcTm) -> *mut LibcTm;
}

fn format_local_time(t: SystemTime) -> String {
    let secs = t
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);
    let mut tm = LibcTm {
        tm_sec: 0,
        tm_min: 0,
        tm_hour: 0,
        tm_mday: 0,
        tm_mon: 0,
        tm_year: 0,
        tm_wday: 0,
        tm_yday: 0,
        tm_isdst: 0,
        tm_gmtoff: 0,
        tm_zone: std::ptr::null(),
    };
    let ptr = unsafe { localtime_r(&secs, &mut tm) };
    if ptr.is_null() {
        return format!("{secs}");
    }
    let tz = if !tm.tm_zone.is_null() {
        unsafe { CStr::from_ptr(tm.tm_zone) }
            .to_string_lossy()
            .into_owned()
    } else {
        "UTC".to_owned()
    };
    format!("{:02}:{:02}:{:02} {tz}", tm.tm_hour, tm.tm_min, tm.tm_sec)
}

fn escape_html(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for ch in s.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&#39;"),
            c => out.push(c),
        }
    }
    out
}

fn sanitize_reason(s: &str) -> String {
    let collapsed = s.split_whitespace().collect::<Vec<_>>().join(" ");
    truncate(&collapsed, MAX_REASON_LEN)
}

fn truncate(s: &str, max: usize) -> String {
    let count = s.chars().count();
    if count <= max {
        return s.to_owned();
    }
    if max <= 3 {
        return s.chars().take(max).collect();
    }
    let mut out: String = s.chars().take(max - 3).collect();
    out.push_str("...");
    out
}
