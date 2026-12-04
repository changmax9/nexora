use std::time::Duration;

use reqwest::{Client, Method, Response, StatusCode, Url};
use serde_json::{json, Value};

use super::util::percent_encode_segment;

pub const DEFAULT_DELAY_URL: &str = "https://www.gstatic.com/generate_204";
pub const DEFAULT_DELAY_TIMEOUT_MS: u64 = 5000;

#[derive(Debug)]
pub enum ReadyOutcome {
    Ready,
    Retry(String),
    Fatal(String),
}

#[derive(Clone)]
pub struct ControllerClient {
    base_url: String,
    secret: String,
    client: Client,
}

impl ControllerClient {
    pub fn new(port: u16, secret: String) -> Result<Self, String> {
        let client = Client::builder()
            .no_proxy()
            .connect_timeout(Duration::from_secs(2))
            .timeout(Duration::from_secs(8))
            .build()
            .map_err(|_| "Failed to initialize controller HTTP client.".to_owned())?;
        Ok(Self {
            base_url: format!("http://127.0.0.1:{port}"),
            secret,
            client,
        })
    }

    pub async fn verify_authenticated_ready(&self) -> ReadyOutcome {
        let auth_url = format!("{}/version", self.base_url);
        let resp = match self
            .client
            .get(&auth_url)
            .header("Authorization", format!("Bearer {}", self.secret))
            .timeout(Duration::from_secs(2))
            .send()
            .await
        {
            Ok(r) => r,
            Err(_) => return ReadyOutcome::Retry("Controller is not reachable yet.".into()),
        };
        if resp.status() != StatusCode::OK {
            return ReadyOutcome::Retry(format!(
                "Controller health check returned HTTP {}.",
                resp.status().as_u16()
            ));
        }
        if resp.json::<Value>().await.is_err() {
            return ReadyOutcome::Retry("Controller returned invalid version payload.".into());
        }

        // Verify unauthenticated requests are rejected so we never attach to an unauthenticated listener.
        let unauth = match self
            .client
            .get(&auth_url)
            .timeout(Duration::from_secs(2))
            .send()
            .await
        {
            Ok(r) => r,
            Err(_) => return ReadyOutcome::Retry("Controller authentication verification failed.".into()),
        };
        if !matches!(unauth.status(), StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN) {
            return ReadyOutcome::Fatal("Controller did not enforce authentication.".into());
        }
        ReadyOutcome::Ready
    }

    pub async fn get_proxies(&self) -> Result<Value, String> {
        self.request_json(Method::GET, "/proxies", None, Duration::from_secs(5))
            .await
    }

    pub async fn select_node(&self, group: &str, name: &str) -> Result<(), String> {
        let path = format!("/proxies/{}", percent_encode_segment(group));
        self.request_empty(
            Method::PUT,
            &path,
            Some(json!({ "name": name })),
            Duration::from_secs(5),
        )
        .await
    }

    pub async fn delay(&self, name: &str, url: &str, timeout_ms: u64) -> Result<Value, String> {
        let path = format!("/proxies/{}/delay", percent_encode_segment(name));
        let mut endpoint = Url::parse(&format!("{}{}", self.base_url, path))
            .map_err(|_| "Invalid proxy delay endpoint.".to_owned())?;
        endpoint
            .query_pairs_mut()
            .append_pair("url", url)
            .append_pair("timeout", &timeout_ms.to_string());
        let req_timeout = Duration::from_millis(timeout_ms.saturating_add(2500).max(5000));
        let resp = self
            .client
            .get(endpoint)
            .header("Authorization", format!("Bearer {}", self.secret))
            .timeout(req_timeout)
            .send()
            .await
            .map_err(|e| {
                if e.is_timeout() {
                    "Latency test timed out.".to_owned()
                } else {
                    "Latency test request failed.".to_owned()
                }
            })?;
        self.parse_json_response(resp).await
    }

    pub async fn patch_mode(&self, mode: &str) -> Result<(), String> {
        self.request_empty(
            Method::PATCH,
            "/configs",
            Some(json!({ "mode": mode })),
            Duration::from_secs(5),
        )
        .await
    }

    pub async fn get_connections(&self) -> Result<Value, String> {
        self.request_json(Method::GET, "/connections", None, Duration::from_secs(5))
            .await
    }

    pub async fn close_connection(&self, id: &str) -> Result<(), String> {
        let path = format!("/connections/{}", percent_encode_segment(id));
        self.request_empty(Method::DELETE, &path, None, Duration::from_secs(5))
            .await
    }

    async fn send(
        &self,
        method: Method,
        path: &str,
        body: Option<Value>,
        timeout: Duration,
    ) -> Result<Response, String> {
        let url = format!("{}{}", self.base_url, path);
        let mut req = self
            .client
            .request(method, &url)
            .header("Authorization", format!("Bearer {}", self.secret))
            .timeout(timeout);
        if let Some(json_body) = body {
            req = req.json(&json_body);
        }
        req.send().await.map_err(|e| {
            if e.is_timeout() {
                "Controller request timed out.".to_owned()
            } else {
                "Could not reach Mihomo controller.".to_owned()
            }
        })
    }

    async fn request_json(
        &self,
        method: Method,
        path: &str,
        body: Option<Value>,
        timeout: Duration,
    ) -> Result<Value, String> {
        let resp = self.send(method, path, body, timeout).await?;
        self.parse_json_response(resp).await
    }

    async fn request_empty(
        &self,
        method: Method,
        path: &str,
        body: Option<Value>,
        timeout: Duration,
    ) -> Result<(), String> {
        let resp = self.send(method, path, body, timeout).await?;
        if resp.status().is_success() {
            return Ok(());
        }
        Err(self.error_from_response(resp).await)
    }

    async fn parse_json_response(&self, resp: Response) -> Result<Value, String> {
        if !resp.status().is_success() {
            return Err(self.error_from_response(resp).await);
        }
        resp.json::<Value>()
            .await
            .map_err(|_| "Controller returned an unexpected response.".to_owned())
    }

    async fn error_from_response(&self, resp: Response) -> String {
        let status = resp.status().as_u16();
        if let Ok(body) = resp.text().await {
            if let Ok(v) = serde_json::from_str::<Value>(&body) {
                if let Some(msg) = v.get("message").and_then(Value::as_str) {
                    let clean = msg.replace(&self.secret, "[redacted]");
                    if !clean.trim().is_empty() {
                        return format!("Controller error ({status}): {}", clean.trim());
                    }
                }
            }
        }
        format!("Controller returned HTTP {status}.")
    }
}

pub fn validate_delay_url(raw: &str) -> Result<String, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.len() > 2048 || trimmed.chars().any(char::is_whitespace) {
        return Err("Enter a valid HTTP or HTTPS test URL.".into());
    }
    let parsed = Url::parse(trimmed).map_err(|_| "Invalid test URL.".to_owned())?;
    if !matches!(parsed.scheme(), "http" | "https")
        || parsed.host_str().is_none()
        || !parsed.username().is_empty()
        || parsed.password().is_some()
    {
        return Err("Test URL must use HTTP or HTTPS without credentials.".into());
    }
    Ok(parsed.to_string())
}
