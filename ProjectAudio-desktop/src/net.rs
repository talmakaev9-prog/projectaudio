//! One HTTP agent for the whole app (proxy from the environment, platform certificates).

use std::sync::OnceLock;
use std::time::Duration;

pub const USER_AGENT: &str = concat!("ProjectAudio-desktop/", env!("CARGO_PKG_VERSION"));

fn build(timeout: Option<Duration>) -> ureq::Agent {
    ureq::Agent::config_builder()
        .user_agent(USER_AGENT)
        .timeout_connect(Some(Duration::from_secs(6)))
        .timeout_global(timeout)
        .http_status_as_error(false)
        .tls_config(
            ureq::tls::TlsConfig::builder()
                .root_certs(ureq::tls::RootCerts::PlatformVerifier)
                .build(),
        )
        .build()
        .into()
}

/// For JSON / feed calls: 20 s for the whole call.
pub fn api() -> &'static ureq::Agent {
    static A: OnceLock<ureq::Agent> = OnceLock::new();
    A.get_or_init(|| build(Some(Duration::from_secs(20))))
}

/// For streams and downloads: no overall limit, only connect + per-read.
pub fn stream() -> &'static ureq::Agent {
    static A: OnceLock<ureq::Agent> = OnceLock::new();
    A.get_or_init(|| {
        ureq::Agent::config_builder()
            .user_agent(USER_AGENT)
            .timeout_connect(Some(Duration::from_secs(8)))
            .timeout_per_read(Some(Duration::from_secs(20)))
            .http_status_as_error(false)
            .tls_config(
                ureq::tls::TlsConfig::builder()
                    .root_certs(ureq::tls::RootCerts::PlatformVerifier)
                    .build(),
            )
            .build()
            .into()
    })
}

#[derive(Debug)]
pub struct HttpError {
    pub status: u16,
    pub body: String,
}

impl std::fmt::Display for HttpError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        if self.status == 0 { write!(f, "{}", self.body) } else { write!(f, "HTTP {}: {}", self.status, self.body.chars().take(200).collect::<String>()) }
    }
}

pub fn get_text(url: &str) -> Result<String, HttpError> {
    get_text_with(url, &[])
}

pub fn get_text_with(url: &str, headers: &[(&str, &str)]) -> Result<String, HttpError> {
    let mut req = api().get(url);
    for (k, v) in headers {
        req = req.header(*k, *v);
    }
    let mut res = req.call().map_err(|e| HttpError { status: 0, body: friendly(&e) })?;
    let status = res.status().as_u16();
    let body = res
        .body_mut()
        .with_config()
        .limit(50 * 1024 * 1024)
        .read_to_string()
        .map_err(|e| HttpError { status: 0, body: friendly(&e) })?;
    if status >= 400 {
        return Err(HttpError { status, body });
    }
    Ok(body)
}

pub fn get_json(url: &str) -> Result<serde_json::Value, HttpError> {
    let t = get_text(url)?;
    serde_json::from_str(&t).map_err(|e| HttpError { status: 0, body: format!("Bad answer from server: {e}") })
}

fn friendly(e: &ureq::Error) -> String {
    match e {
        ureq::Error::Timeout(_) => "The server took too long to answer.".into(),
        ureq::Error::HostNotFound => "Server not found. Check your internet connection.".into(),
        ureq::Error::ConnectionFailed => "Could not connect. Check your internet connection.".into(),
        other => other.to_string(),
    }
}

/// Query-string encoding.
pub fn enc(s: &str) -> String {
    let mut out = String::new();
    for b in s.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => out.push(b as char),
            _ => out.push_str(&format!("%{b:02X}")),
        }
    }
    out
}

pub fn query(pairs: &[(&str, String)]) -> String {
    pairs.iter().map(|(k, v)| format!("{}={}", k, enc(v))).collect::<Vec<_>>().join("&")
}
