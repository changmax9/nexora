use reqwest::{Client, Url};
use serde_json::Value;
use std::time::Duration;

const MAX_BODY_BYTES: usize = 65_536;
const MAX_ACTION_URL_LEN: usize = 2048;

const FEEDS: [&str; 2] = [
    "https://raw.githubusercontent.com/changmax9/nexora/announcements/current.json",
    "https://api.github.com/repos/changmax9/nexora/contents/current.json?ref=announcements",
];

fn parse_announcement(bytes: &[u8]) -> Option<Value> {
    if bytes.len() > MAX_BODY_BYTES {
        return None;
    }
    let value = serde_json::from_slice::<Value>(bytes).ok()?;
    if value["schemaVersion"] == 1 && value.get("announcement").is_some() {
        Some(value)
    } else {
        None
    }
}

pub async fn fetch() -> Result<Value, String> {
    let client = Client::builder()
        .connect_timeout(Duration::from_secs(4))
        .timeout(Duration::from_secs(8))
        .redirect(reqwest::redirect::Policy::limited(5))
        .user_agent("Nexora")
        .build()
        .map_err(|_| "Could not create announcement client.")?;
    for feed in FEEDS {
        let request = client
            .get(feed)
            .header("Accept", "application/vnd.github.raw+json");
        let Ok(mut response) = request.send().await.and_then(|r| r.error_for_status()) else {
            continue;
        };
        if response.url().scheme() != "https" {
            continue;
        }
        let mut bytes = Vec::new();
        while let Ok(chunk) = response.chunk().await {
            match chunk {
                None => {
                    if let Some(value) = parse_announcement(&bytes) {
                        return Ok(value);
                    }
                    break;
                }
                Some(chunk) if chunk.len() <= MAX_BODY_BYTES - bytes.len() => {
                    bytes.extend_from_slice(&chunk);
                }
                Some(_) => break,
            }
        }
    }
    Err("Could not retrieve announcements.".into())
}

pub fn action_url(raw: &str) -> Result<Url, String> {
    let input = raw.trim();
    if input.is_empty()
        || input.len() > MAX_ACTION_URL_LEN
        || input.chars().any(|c| c.is_whitespace() || c.is_control())
    {
        return Err("Invalid announcement link.".into());
    }
    let url = Url::parse(input).map_err(|_| "Invalid announcement link.")?;
    if url.scheme() != "https"
        || url.host().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return Err("Invalid announcement link.".into());
    }
    Ok(url)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn action_url_allows_only_clean_https_without_credentials() {
        let ok = action_url("https://github.com/changmax9/nexora/releases").unwrap();
        assert_eq!(ok.as_str(), "https://github.com/changmax9/nexora/releases");
        let long = format!("https://example.com/{}", "a".repeat(MAX_ACTION_URL_LEN));
        for bad in [
            "",
            "http://example.com",
            "file:///C:/Windows/System32/calc.exe",
            "javascript:alert(1)",
            "https://user:pass@example.com",
            "https://user@example.com",
            "https://example.com/a b",
            "https://example.com/\x00",
            &long,
        ] {
            assert!(action_url(bad).is_err(), "expected rejection for {bad:?}");
        }
    }

    #[test]
    fn parse_announcement_enforces_schema_and_size_bounds() {
        let valid = br#"{"schemaVersion":1,"announcement":null}"#;
        assert!(parse_announcement(valid).is_some());
        assert!(parse_announcement(br#"{"schemaVersion":2,"announcement":null}"#).is_none());
        assert!(parse_announcement(br#"{"schemaVersion":1}"#).is_none());
        let oversized = vec![b' '; MAX_BODY_BYTES + 1];
        assert!(parse_announcement(&oversized).is_none());
    }
}
