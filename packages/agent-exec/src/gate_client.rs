use std::fmt;
use std::io::{self, Read, Write};
use std::net::TcpStream;
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use crate::json::{escape_json_string, parse_json};

#[derive(Debug, Clone)]
pub struct GateButton {
    pub text: &'static str,
    pub action: &'static str,
}

#[derive(Debug)]
pub enum GateError {
    Timeout,
    Closed,
    Cancelled,
    Other(String),
}

impl fmt::Display for GateError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            GateError::Timeout => write!(f, "telegram-gate wait timed out"),
            GateError::Closed => write!(f, "telegram-gate token closed"),
            GateError::Cancelled => write!(f, "request cancelled"),
            GateError::Other(msg) => write!(f, "{msg}"),
        }
    }
}

#[derive(Debug, Clone)]
pub enum GateEndpoint {
    Unix(PathBuf),
    #[cfg_attr(not(test), allow(dead_code))]
    Tcp(String),
}

#[derive(Debug, Clone)]
pub struct GateClient {
    endpoint: GateEndpoint,
}

enum Stream {
    Unix(UnixStream),
    Tcp(TcpStream),
}

impl Stream {
    fn set_read_timeout(&self, dur: Option<Duration>) -> io::Result<()> {
        match self {
            Stream::Unix(s) => s.set_read_timeout(dur),
            Stream::Tcp(s) => s.set_read_timeout(dur),
        }
    }

    fn set_write_timeout(&self, dur: Option<Duration>) -> io::Result<()> {
        match self {
            Stream::Unix(s) => s.set_write_timeout(dur),
            Stream::Tcp(s) => s.set_write_timeout(dur),
        }
    }
}

impl Read for Stream {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        match self {
            Stream::Unix(s) => s.read(buf),
            Stream::Tcp(s) => s.read(buf),
        }
    }
}

impl Write for Stream {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        match self {
            Stream::Unix(s) => s.write(buf),
            Stream::Tcp(s) => s.write(buf),
        }
    }

    fn flush(&mut self) -> io::Result<()> {
        match self {
            Stream::Unix(s) => s.flush(),
            Stream::Tcp(s) => s.flush(),
        }
    }
}

impl GateClient {
    pub fn unix(socket_path: impl Into<PathBuf>) -> Self {
        Self {
            endpoint: GateEndpoint::Unix(socket_path.into()),
        }
    }

    #[cfg(test)]
    pub fn tcp(addr: impl Into<String>) -> Self {
        Self {
            endpoint: GateEndpoint::Tcp(addr.into()),
        }
    }

    fn connect(&self) -> Result<Stream, GateError> {
        match &self.endpoint {
            GateEndpoint::Unix(path) => UnixStream::connect(path)
                .map(Stream::Unix)
                .map_err(|e| GateError::Other(format!("connect {}: {e}", path.display()))),
            GateEndpoint::Tcp(addr) => TcpStream::connect(addr)
                .map(Stream::Tcp)
                .map_err(|e| GateError::Other(format!("connect {addr}: {e}"))),
        }
    }

    pub fn send_message(
        &self,
        html_text: &str,
        buttons: &[&[GateButton]],
        timeout: Duration,
        cancel: Option<&AtomicBool>,
    ) -> Result<String, GateError> {
        let payload = encode_message_payload(html_text, buttons);
        let (status, body) = self.http_request(
            "POST",
            "/v1/messages",
            Some(payload.as_bytes()),
            timeout,
            cancel,
        )?;
        if status != 200 {
            return Err(GateError::Other(format!(
                "telegram-gate send HTTP {status}: {}",
                String::from_utf8_lossy(&body).trim()
            )));
        }
        let s = std::str::from_utf8(&body)
            .map_err(|_| GateError::Other("invalid UTF-8 in send response".to_owned()))?;
        let val = parse_json(s)
            .map_err(|e| GateError::Other(format!("invalid JSON in send response: {e}")))?;
        val.get("token")
            .and_then(|v| v.as_str())
            .filter(|t| !t.is_empty())
            .map(ToOwned::to_owned)
            .ok_or_else(|| GateError::Other("missing token in send response".to_owned()))
    }

    pub fn edit_message(
        &self,
        token: &str,
        html_text: &str,
        buttons: &[&[GateButton]],
        timeout: Duration,
    ) -> Result<(), GateError> {
        let payload = encode_message_payload(html_text, buttons);
        let path = format!("/v1/messages/{token}/edit");
        let (status, body) =
            self.http_request("POST", &path, Some(payload.as_bytes()), timeout, None)?;
        if status != 200 {
            return Err(GateError::Other(format!(
                "telegram-gate edit HTTP {status}: {}",
                String::from_utf8_lossy(&body).trim()
            )));
        }
        Ok(())
    }

    pub fn delete_token(&self, token: &str, timeout: Duration) -> Result<(), GateError> {
        let path = format!("/v1/messages/{token}");
        let _ = self.http_request("DELETE", &path, None, timeout, None)?;
        Ok(())
    }

    pub fn wait_action(
        &self,
        token: &str,
        timeout: Duration,
        cancel: Option<&AtomicBool>,
    ) -> Result<String, GateError> {
        let ms = timeout.as_millis().max(1);
        let path = format!("/v1/messages/{token}/wait?timeout={ms}ms");
        // Give the HTTP read slightly more headroom than the server-side wait
        // timeout so telegram-gate returns 408 cleanly.
        let http_timeout = timeout + Duration::from_secs(5);
        let (status, body) = self.http_request("GET", &path, None, http_timeout, cancel)?;
        match status {
            200 => {
                let s = std::str::from_utf8(&body)
                    .map_err(|_| GateError::Other("invalid UTF-8 in wait response".to_owned()))?;
                let val = parse_json(s)
                    .map_err(|e| GateError::Other(format!("invalid JSON in wait response: {e}")))?;
                val.get("action")
                    .and_then(|v| v.as_str())
                    .map(ToOwned::to_owned)
                    .ok_or_else(|| GateError::Other("missing action in wait response".to_owned()))
            }
            408 => Err(GateError::Timeout),
            404 | 410 => Err(GateError::Closed),
            _ => Err(GateError::Other(format!(
                "telegram-gate wait HTTP {status}: {}",
                String::from_utf8_lossy(&body).trim()
            ))),
        }
    }

    fn http_request(
        &self,
        method: &str,
        path: &str,
        body: Option<&[u8]>,
        timeout: Duration,
        cancel: Option<&AtomicBool>,
    ) -> Result<(u16, Vec<u8>), GateError> {
        if cancel.is_some_and(|c| c.load(Ordering::Acquire)) {
            return Err(GateError::Cancelled);
        }
        let mut stream = self.connect()?;
        let deadline = Instant::now() + timeout;
        let _ = stream.set_write_timeout(Some(timeout.min(Duration::from_secs(10))));

        let mut req =
            format!("{method} {path} HTTP/1.1\r\nHost: telegram-gate\r\nConnection: close\r\n");
        if let Some(b) = body {
            req.push_str(&format!(
                "Content-Type: application/json\r\nContent-Length: {}\r\n\r\n",
                b.len()
            ));
            stream
                .write_all(req.as_bytes())
                .and_then(|()| stream.write_all(b))
                .map_err(|e| GateError::Other(format!("write request: {e}")))?;
        } else {
            req.push_str("\r\n");
            stream
                .write_all(req.as_bytes())
                .map_err(|e| GateError::Other(format!("write request: {e}")))?;
        }

        // Read full HTTP response until EOF (Connection: close), polling so
        // cancellation and deadline are enforced promptly.
        let mut raw = Vec::new();
        let mut buf = [0u8; 8192];
        const MAX_RESPONSE_BYTES: usize = 256 * 1024;
        loop {
            if cancel.is_some_and(|c| c.load(Ordering::Acquire)) {
                return Err(GateError::Cancelled);
            }
            let now = Instant::now();
            if now >= deadline {
                return Err(GateError::Timeout);
            }
            let remaining = deadline - now;
            let slice = if cancel.is_some() {
                remaining.min(Duration::from_millis(100))
            } else {
                remaining
            };
            let _ = stream.set_read_timeout(Some(slice));
            match stream.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => {
                    if raw.len() + n > MAX_RESPONSE_BYTES {
                        return Err(GateError::Other(
                            "telegram-gate response too large".to_owned(),
                        ));
                    }
                    raw.extend_from_slice(&buf[..n]);
                }
                Err(e)
                    if e.kind() == io::ErrorKind::WouldBlock
                        || e.kind() == io::ErrorKind::TimedOut
                        || e.kind() == io::ErrorKind::Interrupted =>
                {
                    continue;
                }
                Err(e) => return Err(GateError::Other(format!("read response: {e}"))),
            }
        }

        parse_http_response(&raw)
    }
}

fn encode_message_payload(html_text: &str, buttons: &[&[GateButton]]) -> String {
    let mut out = String::from("{\"html\":");
    out.push_str(&escape_json_string(html_text));
    out.push_str(",\"buttons\":[");
    for (ri, row) in buttons.iter().enumerate() {
        if ri > 0 {
            out.push(',');
        }
        out.push('[');
        for (bi, btn) in row.iter().enumerate() {
            if bi > 0 {
                out.push(',');
            }
            out.push_str("{\"text\":");
            out.push_str(&escape_json_string(btn.text));
            out.push_str(",\"action\":");
            out.push_str(&escape_json_string(btn.action));
            out.push('}');
        }
        out.push(']');
    }
    out.push_str("]}");
    out
}

fn parse_http_response(raw: &[u8]) -> Result<(u16, Vec<u8>), GateError> {
    let header_end = raw
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .ok_or_else(|| GateError::Other("malformed HTTP response".to_owned()))?;
    let header_str = std::str::from_utf8(&raw[..header_end])
        .map_err(|_| GateError::Other("invalid UTF-8 in HTTP headers".to_owned()))?;
    let mut lines = header_str.split("\r\n");
    let status_line = lines
        .next()
        .ok_or_else(|| GateError::Other("empty HTTP status line".to_owned()))?;
    let status: u16 = status_line
        .split_whitespace()
        .nth(1)
        .and_then(|s| s.parse().ok())
        .ok_or_else(|| GateError::Other(format!("invalid HTTP status line: {status_line}")))?;

    let mut is_chunked = false;
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            if k.eq_ignore_ascii_case("transfer-encoding")
                && v.to_ascii_lowercase().contains("chunked")
            {
                is_chunked = true;
            }
        }
    }

    let body_raw = &raw[header_end + 4..];
    let body = if is_chunked {
        decode_chunked(body_raw)?
    } else {
        body_raw.to_vec()
    };
    Ok((status, body))
}

fn decode_chunked(mut data: &[u8]) -> Result<Vec<u8>, GateError> {
    let mut out = Vec::new();
    loop {
        let crlf = data
            .windows(2)
            .position(|w| w == b"\r\n")
            .ok_or_else(|| GateError::Other("malformed chunked body".to_owned()))?;
        let size_str = std::str::from_utf8(&data[..crlf])
            .map_err(|_| GateError::Other("invalid chunk size".to_owned()))?
            .split(';')
            .next()
            .unwrap_or("")
            .trim();
        let size = usize::from_str_radix(size_str, 16)
            .map_err(|_| GateError::Other(format!("invalid chunk size {size_str:?}")))?;
        data = &data[crlf + 2..];
        if size == 0 {
            return Ok(out);
        }
        if size.checked_add(2).is_none_or(|need| data.len() < need) {
            return Err(GateError::Other("truncated chunk".to_owned()));
        }
        out.extend_from_slice(&data[..size]);
        data = &data[size + 2..];
    }
}
