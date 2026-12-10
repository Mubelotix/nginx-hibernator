use std::net::IpAddr;
use std::str::from_utf8;
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpStream, UnixStream};
use tokio::time::timeout;

const MAX_RESPONSE_BYTES: u64 = 4096;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ActivityCheckTarget {
    UnixSocket(String),
    Http {
        host: String,
        port: u16,
        path: String,
    },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ActivityCheckSetting {
    Disabled,
    Enabled(ActivityCheckTarget),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum ActivityCheckErrorAction {
    #[default]
    Stop,
    KeepAlive,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ActivityCheckOutcome {
    Idle,
    Active,
    Error(String),
}

pub fn parse_activity_check_error_action(raw: &str) -> Option<ActivityCheckErrorAction> {
    if raw.eq_ignore_ascii_case("stop") {
        Some(ActivityCheckErrorAction::Stop)
    } else if raw.eq_ignore_ascii_case("keep_alive") {
        Some(ActivityCheckErrorAction::KeepAlive)
    } else {
        None
    }
}

pub fn parse_activity_check_setting(raw: &str) -> Result<ActivityCheckSetting, &'static str> {
    if raw.eq_ignore_ascii_case("off") {
        return Ok(ActivityCheckSetting::Disabled);
    }
    if raw.is_empty() || raw.bytes().any(|b| b.is_ascii_control() || b.is_ascii_whitespace()) {
        return Err("activity check target must not be empty or contain whitespace");
    }
    if let Some(path) = raw.strip_prefix("unix:") {
        if !path.starts_with('/') || path.len() <= 1 {
            return Err("unix activity check socket path must be an absolute path");
        }
        return Ok(ActivityCheckSetting::Enabled(ActivityCheckTarget::UnixSocket(
            path.to_owned(),
        )));
    }
    if raw.starts_with("https://") {
        return Err("https:// activity checks are not supported; use http:// or unix:");
    }
    let Some(rest) = raw.strip_prefix("http://") else {
        return Err("invalid activity check target: use unix:/path, http://host[:port][/path], or off");
    };
    parse_http_target(rest).map(ActivityCheckSetting::Enabled)
}

fn parse_http_target(rest: &str) -> Result<ActivityCheckTarget, &'static str> {
    if rest.contains('#') {
        return Err("activity check URL must not contain a fragment");
    }
    let (authority, path) = match rest.find(['/', '?']) {
        Some(i) if rest.as_bytes()[i] == b'?' => (&rest[..i], format!("/{}", &rest[i..])),
        Some(i) => (&rest[..i], rest[i..].to_owned()),
        None => (rest, "/".to_owned()),
    };
    if authority.is_empty() || authority.contains('@') {
        return Err("invalid authority in activity check URL");
    }
    let (host, port) = parse_host_port(authority)?;
    Ok(ActivityCheckTarget::Http { host, port, path })
}

fn parse_host_port(authority: &str) -> Result<(String, u16), &'static str> {
    if let Some(rest) = authority.strip_prefix('[') {
        let Some((host, tail)) = rest.split_once(']') else {
            return Err("invalid IPv6 host in activity check URL");
        };
        if host.parse::<IpAddr>().is_err() {
            return Err("invalid IPv6 address in activity check URL");
        }
        let port = match tail {
            "" => 80,
            _ => parse_port(tail.strip_prefix(':').ok_or("invalid IPv6 port")?)?,
        };
        return Ok((host.to_owned(), port));
    }

    let (host, port) = match authority.rsplit_once(':') {
        Some((h, p)) => (h, parse_port(p)?),
        None => (authority, 80),
    };
    if host.is_empty() || host.contains(':') {
        return Err("invalid host in activity check URL");
    }
    Ok((host.to_owned(), port))
}

fn parse_port(raw: &str) -> Result<u16, &'static str> {
    match raw.parse::<u16>() {
        Ok(p) if p > 0 => Ok(p),
        _ => Err("activity check URL port must be between 1 and 65535"),
    }
}

pub async fn check_activity(target: &ActivityCheckTarget, timeout_ms: u64) -> ActivityCheckOutcome {
    let dur = Duration::from_millis(timeout_ms.max(1));
    let fut = async {
        match target {
            ActivityCheckTarget::UnixSocket(path) => probe_unix(path).await,
            ActivityCheckTarget::Http { host, port, path } => probe_http(host, *port, path).await,
        }
    };
    match timeout(dur, fut).await {
        Ok(outcome) => outcome,
        Err(_) => ActivityCheckOutcome::Error(format!("timed out after {}ms", dur.as_millis())),
    }
}

async fn probe_unix(path: &str) -> ActivityCheckOutcome {
    let mut stream = match UnixStream::connect(path).await {
        Ok(s) => s,
        Err(e) => return ActivityCheckOutcome::Error(format!("connect {path}: {e}")),
    };
    let _ = stream.shutdown().await;

    let mut buf = Vec::with_capacity(32);
    if let Err(e) = stream.take(MAX_RESPONSE_BYTES + 1).read_to_end(&mut buf).await {
        return ActivityCheckOutcome::Error(format!("read {path}: {e}"));
    }
    if buf.len() as u64 > MAX_RESPONSE_BYTES {
        return ActivityCheckOutcome::Error(format!("{path} response exceeded {MAX_RESPONSE_BYTES} bytes"));
    }
    let Ok(text) = from_utf8(&buf) else {
        return ActivityCheckOutcome::Error(format!("non-UTF-8 response from {path}"));
    };
    match text.trim() {
        "IDLE" => ActivityCheckOutcome::Idle,
        "ACTIVE" => ActivityCheckOutcome::Active,
        "" => ActivityCheckOutcome::Error("empty response from socket".to_owned()),
        other => ActivityCheckOutcome::Error(format!("unrecognized socket response: {other:?}")),
    }
}

async fn probe_http(host: &str, port: u16, path: &str) -> ActivityCheckOutcome {
    let mut stream = match TcpStream::connect((host, port)).await {
        Ok(s) => s,
        Err(e) => return ActivityCheckOutcome::Error(format!("connect {host}:{port}: {e}")),
    };
    let host_hdr = match (host.contains(':'), port) {
        (true, 80) => format!("[{host}]"),
        (true, p) => format!("[{host}]:{p}"),
        (false, 80) => host.to_owned(),
        (false, p) => format!("{host}:{p}"),
    };
    let req = format!("GET {path} HTTP/1.1\r\nHost: {host_hdr}\r\nConnection: close\r\n\r\n");
    if let Err(e) = stream.write_all(req.as_bytes()).await {
        return ActivityCheckOutcome::Error(format!("write {host}:{port}: {e}"));
    }

    let mut line = String::new();
    if let Err(e) = BufReader::new(stream.take(MAX_RESPONSE_BYTES)).read_line(&mut line).await {
        return ActivityCheckOutcome::Error(format!("read {host}:{port}: {e}"));
    }
    classify_http_status_line(&line)
}

pub fn classify_http_status_line(line: &str) -> ActivityCheckOutcome {
    let mut parts = line.split_whitespace();
    let Some(ver) = parts.next() else {
        return ActivityCheckOutcome::Error("empty HTTP response".to_owned());
    };
    if !ver.starts_with("HTTP/1.") && ver != "HTTP/2" {
        return ActivityCheckOutcome::Error(format!("invalid HTTP version: {ver}"));
    }
    let Some(code) = parts.next().filter(|s| s.len() == 3 && s.bytes().all(|b| b.is_ascii_digit())) else {
        return ActivityCheckOutcome::Error("invalid HTTP status code".to_owned());
    };
    match code {
        "204" => ActivityCheckOutcome::Idle,
        "409" => ActivityCheckOutcome::Active,
        other => ActivityCheckOutcome::Error(format!("unexpected HTTP status {other}")),
    }
}

#[cfg(test)]
mod tests {
    use super::{
        check_activity, parse_activity_check_error_action, parse_activity_check_setting,
        ActivityCheckErrorAction, ActivityCheckOutcome, ActivityCheckSetting, ActivityCheckTarget,
    };
    use std::env::temp_dir;
    use std::fs::remove_file;
    use std::process::id;
    use std::time::{Duration, SystemTime, UNIX_EPOCH};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::{TcpListener, UnixListener};
    use tokio::runtime::Builder;

    fn block_on<F: std::future::Future>(fut: F) -> F::Output {
        Builder::new_current_thread().enable_all().build().unwrap().block_on(fut)
    }

    #[test]
    fn parses_and_validates_targets() {
        assert_eq!(parse_activity_check_setting("off"), Ok(ActivityCheckSetting::Disabled));
        assert_eq!(
            parse_activity_check_setting("unix:/run/t3.sock"),
            Ok(ActivityCheckSetting::Enabled(ActivityCheckTarget::UnixSocket("/run/t3.sock".into())))
        );
        assert_eq!(
            parse_activity_check_setting("http://[::1]:9090?q=1"),
            Ok(ActivityCheckSetting::Enabled(ActivityCheckTarget::Http {
                host: "::1".into(),
                port: 9090,
                path: "/?q=1".into(),
            }))
        );
        for bad in ["", "unix:rel.sock", "https://127.0.0.1/a", "http://u:p@host/", "http://host:0/"] {
            assert!(parse_activity_check_setting(bad).is_err(), "{bad} should fail");
        }
        assert_eq!(parse_activity_check_error_action("stop"), Some(ActivityCheckErrorAction::Stop));
        assert_eq!(parse_activity_check_error_action("keep_alive"), Some(ActivityCheckErrorAction::KeepAlive));
        assert_eq!(parse_activity_check_error_action("invalid"), None);
    }

    #[test]
    fn probes_unix_and_http_endpoints() {
        block_on(async {
            let sock = temp_dir().join(format!("hibernator-test-{}-{}.sock", id(), SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()));
            let ulistener = UnixListener::bind(&sock).unwrap();
            let utarget = ActivityCheckTarget::UnixSocket(sock.to_string_lossy().into_owned());
            let userver = tokio::spawn(async move {
                for body in ["IDLE\n", "ACTIVE\n", "bad\n"] {
                    let (mut s, _) = ulistener.accept().await.unwrap();
                    s.write_all(body.as_bytes()).await.unwrap();
                }
                let (_s, _) = ulistener.accept().await.unwrap();
                tokio::time::sleep(Duration::from_millis(200)).await;
            });
            assert_eq!(check_activity(&utarget, 500).await, ActivityCheckOutcome::Idle);
            assert_eq!(check_activity(&utarget, 500).await, ActivityCheckOutcome::Active);
            assert!(matches!(check_activity(&utarget, 500).await, ActivityCheckOutcome::Error(_)));
            assert!(matches!(check_activity(&utarget, 40).await, ActivityCheckOutcome::Error(_)));
            userver.await.unwrap();
            let _ = remove_file(&sock);

            let tlistener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let ttarget = ActivityCheckTarget::Http {
                host: "127.0.0.1".into(),
                port: tlistener.local_addr().unwrap().port(),
                path: "/ready-to-stop".into(),
            };
            let tserver = tokio::spawn(async move {
                for resp in ["HTTP/1.1 204 No Content\r\n\r\n", "HTTP/1.1 409 Conflict\r\n\r\n", "HTTP/1.1 200 OK\r\n\r\n"] {
                    let (mut s, _) = tlistener.accept().await.unwrap();
                    let _ = s.read(&mut [0_u8; 256]).await.unwrap();
                    s.write_all(resp.as_bytes()).await.unwrap();
                }
            });
            assert_eq!(check_activity(&ttarget, 500).await, ActivityCheckOutcome::Idle);
            assert_eq!(check_activity(&ttarget, 500).await, ActivityCheckOutcome::Active);
            assert!(matches!(check_activity(&ttarget, 500).await, ActivityCheckOutcome::Error(_)));
            tserver.await.unwrap();
        });
    }
}
