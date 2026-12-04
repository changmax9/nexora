use reqwest::{Client, Proxy, Url};
use serde_json::{json, Value};
use std::time::{Duration, Instant};
use tokio::sync::watch;

const MAX_URL_LEN: usize = 2048;
const PROBE_CONNECT_TIMEOUT: Duration = Duration::from_secs(4);
const PROBE_REQUEST_TIMEOUT: Duration = Duration::from_secs(8);
const PROBE_TOTAL_TIMEOUT: Duration = Duration::from_secs(10);

fn http_url(raw: &str) -> Result<Url, String> {
    let input = raw.trim();
    if input.is_empty()
        || input.len() > MAX_URL_LEN
        || input.chars().any(|c| c.is_whitespace() || c.is_control())
    {
        return Err("Enter an HTTP or HTTPS address.".into());
    }
    let mut url = if input.contains("://") {
        Url::parse(input)
    } else {
        Url::parse(&format!("https://{input}"))
    }
    .map_err(|_| "Invalid website address.")?;
    if !matches!(url.scheme(), "https" | "http")
        || url.host().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return Err("Use an HTTP or HTTPS address without credentials.".into());
    }
    url.set_fragment(None);
    Ok(url)
}

fn new_client(proxy: Option<u16>) -> reqwest::Result<Client> {
    let mut builder = Client::builder()
        .no_proxy()
        .timeout(PROBE_REQUEST_TIMEOUT)
        .connect_timeout(PROBE_CONNECT_TIMEOUT)
        .redirect(reqwest::redirect::Policy::limited(5));
    if let Some(port) = proxy {
        builder = builder.proxy(Proxy::all(format!("http://127.0.0.1:{port}"))?);
    }
    builder.build()
}

async fn probe(url: Url, port: Option<u16>) -> Value {
    let start = Instant::now();
    let result = tokio::time::timeout(PROBE_TOTAL_TIMEOUT, async {
        let client = new_client(port)?;
        let response = client.head(url.clone()).send().await?;
        if matches!(response.status().as_u16(), 405 | 501) {
            return client.get(url).header("Range", "bytes=0-0").send().await;
        }
        Ok(response)
    })
    .await;
    let ms = start.elapsed().as_millis() as u64;
    match result {
        Ok(Ok(r)) => json!({"status": r.status().as_u16(), "ms": ms}),
        Err(_) => json!({"error": "timeout", "ms": ms}),
        Ok(Err(e)) => {
            // reqwest display errors include the full URL, which can carry private query strings.
            let kind = if e.is_timeout() {
                "timeout"
            } else if e.is_redirect() {
                "redirect"
            } else if e.is_connect() {
                "connection"
            } else {
                "request"
            };
            json!({"error": kind, "ms": ms})
        }
    }
}

pub async fn compare(
    raw: &str,
    port: Option<u16>,
    mut cancellation: watch::Receiver<u64>,
) -> Result<Value, String> {
    if cancellation.has_changed().unwrap_or(true) {
        return Err("Comparison cancelled.".into());
    }
    let url = http_url(raw)?;
    let proxied_url = url.clone();
    let both = async {
        let via = async {
            match port {
                Some(port) => probe(proxied_url, Some(port)).await,
                None => json!({"error": "inactive", "ms": 0}),
            }
        };
        let (direct, nexora) = tokio::join!(probe(url, None), via);
        Ok(json!({"direct": direct, "nexora": nexora}))
    };
    tokio::select! {
        biased;
        _ = cancellation.changed() => Err("Comparison cancelled.".into()),
        result = both => result,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Read, Write};
    use std::net::TcpListener;

    #[test]
    fn validates_urls_without_disclosing_input_in_errors() {
        let url = http_url("example.org/path?token=secret#anchor").unwrap();
        assert_eq!(url.as_str(), "https://example.org/path?token=secret");
        let long = format!("https://example.org/{}", "a".repeat(MAX_URL_LEN));
        for input in [
            "file:///secret/path",
            "https://user:secretpass@example.org",
            "host name?secret=1",
            "https://example.org/\x00secret",
            "",
            &long,
        ] {
            let err = http_url(input).unwrap_err();
            assert!(!err.contains("secret"), "error leaked input: {err}");
        }
    }

    #[tokio::test]
    async fn server_responses_and_inactive_proxy_are_distinct() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let server = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut buf = [0; 512];
            let _ = stream.read(&mut buf).unwrap();
            stream
                .write_all(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n")
                .unwrap();
        });
        let (_cancel, rx) = watch::channel(0);
        let result = compare(&format!("http://{address}"), None, rx)
            .await
            .unwrap();
        assert_eq!(result["direct"]["status"], 403);
        assert_eq!(result["nexora"]["error"], "inactive");
        server.join().unwrap();
    }

    #[tokio::test]
    async fn head_405_falls_back_to_range_get() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let server = std::thread::spawn(move || {
            for expected in ["HEAD ", "GET "] {
                let (mut stream, _) = listener.accept().unwrap();
                let mut buf = [0; 1024];
                let n = stream.read(&mut buf).unwrap();
                let req = String::from_utf8_lossy(&buf[..n]);
                assert!(req.starts_with(expected), "unexpected request: {req}");
                if expected == "HEAD " {
                    stream
                        .write_all(b"HTTP/1.1 405 Method Not Allowed\r\nConnection: close\r\nContent-Length: 0\r\n\r\n")
                        .unwrap();
                } else {
                    assert!(req.to_ascii_lowercase().contains("range: bytes=0-0"));
                    stream
                        .write_all(b"HTTP/1.1 206 Partial Content\r\nConnection: close\r\nContent-Length: 1\r\n\r\nx")
                        .unwrap();
                }
            }
        });
        let (_cancel, rx) = watch::channel(0);
        let result = compare(&format!("http://{address}"), None, rx)
            .await
            .unwrap();
        assert_eq!(result["direct"]["status"], 206);
        server.join().unwrap();
    }

    #[tokio::test]
    async fn compare_cancels_promptly_while_in_flight() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let (done_tx, done_rx) = std::sync::mpsc::channel::<()>();
        let server = std::thread::spawn(move || {
            let (_stream, _) = listener.accept().unwrap();
            let _ = done_rx.recv_timeout(Duration::from_secs(3));
        });

        let (cancel, rx) = watch::channel(0u64);
        let start = Instant::now();
        let trigger = tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(40)).await;
            cancel.send_modify(|n| *n = n.wrapping_add(1));
        });

        let err = compare(&format!("http://{address}"), None, rx)
            .await
            .unwrap_err();
        let elapsed = start.elapsed();
        assert_eq!(err, "Comparison cancelled.");
        assert!(
            elapsed < Duration::from_secs(1),
            "cancellation took too long: {elapsed:?}"
        );

        let _ = trigger.await;
        let _ = done_tx.send(());
        server.join().unwrap();
    }

    #[tokio::test]
    async fn compare_pre_cancelled_receiver_aborts_immediately() {
        let (cancel, rx) = watch::channel(0u64);
        cancel.send_modify(|n| *n = n.wrapping_add(1));
        let err = compare("http://127.0.0.1:1", None, rx).await.unwrap_err();
        assert_eq!(err, "Comparison cancelled.");
    }

    #[tokio::test]
    async fn compare_routes_both_direct_and_proxied_requests() {
        let origin = TcpListener::bind("127.0.0.1:0").unwrap();
        let origin_addr = origin.local_addr().unwrap();
        let proxy = TcpListener::bind("127.0.0.1:0").unwrap();
        let proxy_port = proxy.local_addr().unwrap().port();

        let origin_thread = std::thread::spawn(move || {
            let (mut stream, _) = origin.accept().unwrap();
            let mut buf = [0; 1024];
            let _ = stream.read(&mut buf).unwrap();
            stream
                .write_all(b"HTTP/1.1 204 No Content\r\nConnection: close\r\nContent-Length: 0\r\n\r\n")
                .unwrap();
        });
        let proxy_thread = std::thread::spawn(move || {
            let (mut stream, _) = proxy.accept().unwrap();
            let mut buf = [0; 1024];
            let n = stream.read(&mut buf).unwrap();
            let req = String::from_utf8_lossy(&buf[..n]);
            assert!(
                req.starts_with(&format!("HEAD http://{origin_addr}/")),
                "expected proxy absolute-form HEAD, got: {req}"
            );
            stream
                .write_all(b"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 0\r\n\r\n")
                .unwrap();
        });

        let (_cancel, rx) = watch::channel(0);
        let result = compare(&format!("http://{origin_addr}"), Some(proxy_port), rx)
            .await
            .unwrap();
        assert_eq!(result["direct"]["status"], 204);
        assert_eq!(result["nexora"]["status"], 200);
        origin_thread.join().unwrap();
        proxy_thread.join().unwrap();
    }
}
