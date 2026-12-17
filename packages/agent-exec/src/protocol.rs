use std::io::{self, Read, Write};
use std::sync::Mutex;

use crate::json::{escape_json_string, parse_json};

pub const FRAME_START: u8 = b'S';
pub const FRAME_READY: u8 = b'A';
pub const FRAME_STDIN: u8 = b'I';
pub const FRAME_STDIN_EOF: u8 = b'E';
pub const FRAME_STATUS: u8 = b'M';
pub const FRAME_STDOUT: u8 = b'O';
pub const FRAME_STDERR: u8 = b'R';
pub const FRAME_EXIT: u8 = b'X';

pub const MAX_FRAME_SIZE: usize = 1 << 20; // 1 MiB

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StartRequest {
    pub container: String,
    pub args: Vec<String>,
    pub reason: String,
}

impl StartRequest {
    pub fn to_json(&self) -> String {
        let mut out = String::from("{\"container\":");
        out.push_str(&escape_json_string(&self.container));
        out.push_str(",\"args\":[");
        for (i, arg) in self.args.iter().enumerate() {
            if i > 0 {
                out.push(',');
            }
            out.push_str(&escape_json_string(arg));
        }
        out.push(']');
        if !self.reason.is_empty() {
            out.push_str(",\"reason\":");
            out.push_str(&escape_json_string(&self.reason));
        }
        out.push('}');
        out
    }

    pub fn from_json(bytes: &[u8]) -> Result<Self, String> {
        let s = std::str::from_utf8(bytes).map_err(|_| "invalid UTF-8".to_owned())?;
        let val = parse_json(s)?;
        let container = val
            .get("container")
            .and_then(|v| v.as_str())
            .unwrap_or_default()
            .to_owned();
        let mut args = Vec::new();
        if let Some(arr) = val.get("args").and_then(|v| v.as_array()) {
            for item in arr {
                let s = item
                    .as_str()
                    .ok_or_else(|| "args must be strings".to_owned())?;
                args.push(s.to_owned());
            }
        }
        let reason = val
            .get("reason")
            .and_then(|v| v.as_str())
            .unwrap_or_default()
            .to_owned();
        Ok(Self {
            container,
            args,
            reason,
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExitResponse {
    pub code: i32,
    pub error: String,
}

impl ExitResponse {
    pub fn to_json(&self) -> String {
        let mut out = format!("{{\"code\":{}", self.code);
        if !self.error.is_empty() {
            out.push_str(",\"error\":");
            out.push_str(&escape_json_string(&self.error));
        }
        out.push('}');
        out
    }

    pub fn from_json(bytes: &[u8]) -> Result<Self, String> {
        let s = std::str::from_utf8(bytes).map_err(|_| "invalid UTF-8".to_owned())?;
        let val = parse_json(s)?;
        let code = val
            .get("code")
            .and_then(|v| v.as_i64())
            .ok_or_else(|| "missing code".to_owned())? as i32;
        let error = val
            .get("error")
            .and_then(|v| v.as_str())
            .unwrap_or_default()
            .to_owned();
        Ok(Self { code, error })
    }
}

pub struct FrameWriter<W: Write> {
    inner: Mutex<W>,
}

impl<W: Write> FrameWriter<W> {
    pub fn new(w: W) -> Self {
        Self {
            inner: Mutex::new(w),
        }
    }

    pub fn write_frame(&self, kind: u8, payload: &[u8]) -> io::Result<()> {
        if payload.len() > MAX_FRAME_SIZE {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                format!("frame payload too large: {}", payload.len()),
            ));
        }
        let mut hdr = [0u8; 5];
        hdr[0] = kind;
        hdr[1..5].copy_from_slice(&(payload.len() as u32).to_be_bytes());
        let mut w = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        w.write_all(&hdr)?;
        if !payload.is_empty() {
            w.write_all(payload)?;
        }
        Ok(())
    }

    pub fn write_exit(&self, code: i32, error: impl Into<String>) -> io::Result<()> {
        let resp = ExitResponse {
            code,
            error: error.into(),
        };
        self.write_frame(FRAME_EXIT, resp.to_json().as_bytes())
    }
}

pub fn read_frame<R: Read>(r: &mut R) -> io::Result<(u8, Vec<u8>)> {
    let mut hdr = [0u8; 5];
    r.read_exact(&mut hdr)?;
    let n = u32::from_be_bytes([hdr[1], hdr[2], hdr[3], hdr[4]]) as usize;
    if n > MAX_FRAME_SIZE {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("frame too large: {n}"),
        ));
    }
    let mut payload = vec![0u8; n];
    if n > 0 {
        r.read_exact(&mut payload)?;
    }
    Ok((hdr[0], payload))
}
