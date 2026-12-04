use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::Duration;

use reqwest::{Client, Proxy, Url};
use serde::{Deserialize, Serialize};

use super::util::{percent_decode, random_uuid_v4, write_atomic};
use super::yaml::{collect_anchors, map_get, parse_yaml, MAX_YAML_BYTES};

const STATE_FILE: &str = "state.json";
const MAX_URL_LEN: usize = 2048;
const MAX_NAME_LEN: usize = 128;
const MAX_RULES: usize = 5000;
const MAX_RULE_LEN: usize = 1024;

const MIHOMO_KEYS: &[&str] = &[
    "proxies",
    "proxy-providers",
    "proxy-groups",
    "rules",
    "rule-providers",
    "mixed-port",
    "port",
    "socks-port",
    "redir-port",
    "tproxy-port",
    "tun",
    "dns",
    "mode",
    "external-controller",
];

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProfileRecord {
    pub id: String,
    pub name: String,
    pub remote: bool,
    #[serde(default)]
    pub source_url: Option<String>,
    #[serde(default)]
    pub rules: Vec<String>,
    #[serde(default)]
    pub selected_nodes: HashMap<String, String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ProfileSummary {
    pub id: String,
    pub name: String,
    pub active: bool,
    pub remote: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct PersistedState {
    #[serde(default)]
    active_profile_id: Option<String>,
    #[serde(default = "default_mode")]
    mode: String,
    #[serde(default)]
    tun: bool,
    #[serde(default)]
    profiles: Vec<ProfileRecord>,
    #[serde(default)]
    unassigned_rules: Vec<String>,
}

fn default_mode() -> String {
    "rule".to_owned()
}

impl Default for PersistedState {
    fn default() -> Self {
        Self {
            active_profile_id: None,
            mode: default_mode(),
            tun: false,
            profiles: Vec::new(),
            unassigned_rules: Vec::new(),
        }
    }
}

pub struct ProfileStore {
    data_dir: PathBuf,
    state: PersistedState,
}

impl ProfileStore {
    pub fn load(data_dir: PathBuf) -> Result<Self, String> {
        fs::create_dir_all(data_dir.join("profiles"))
            .map_err(|e| format!("Failed to prepare profiles directory: {e}"))?;
        let state_path = data_dir.join(STATE_FILE);
        let mut state = match fs::read(&state_path) {
            Ok(bytes) => serde_json::from_slice::<PersistedState>(&bytes)
                .map_err(|_| "Failed to read Nexora profile state.".to_owned())?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => PersistedState::default(),
            Err(e) => return Err(format!("Failed to load Nexora state: {e}")),
        };
        if normalize_mode(&state.mode).is_err() {
            state.mode = default_mode();
        } else {
            state.mode = normalize_mode(&state.mode)?;
        }
        if let Some(ref active) = state.active_profile_id {
            if !state.profiles.iter().any(|p| &p.id == active) {
                state.active_profile_id = None;
            }
        }
        Ok(Self { data_dir, state })
    }

    pub fn save(&self) -> Result<(), String> {
        let bytes = serde_json::to_vec_pretty(&self.state)
            .map_err(|e| format!("Failed to serialize Nexora state: {e}"))?;
        write_atomic(&self.data_dir.join(STATE_FILE), &bytes)
    }

    pub fn profile_path(&self, id: &str) -> PathBuf {
        self.data_dir.join("profiles").join(format!("{id}.yaml"))
    }

    pub fn active_profile(&self) -> Option<&ProfileRecord> {
        let id = self.state.active_profile_id.as_deref()?;
        self.state.profiles.iter().find(|p| p.id == id)
    }

    pub fn active_profile_id(&self) -> Option<&str> {
        self.state.active_profile_id.as_deref()
    }

    pub fn mode(&self) -> &str {
        &self.state.mode
    }

    pub fn tun(&self) -> bool {
        self.state.tun
    }

    pub fn active_rules(&self) -> &[String] {
        match self.active_profile() {
            Some(p) => &p.rules,
            None => &self.state.unassigned_rules,
        }
    }

    pub fn active_selected_nodes(&self) -> HashMap<String, String> {
        self.active_profile()
            .map(|p| p.selected_nodes.clone())
            .unwrap_or_default()
    }

    pub fn summaries(&self) -> Vec<ProfileSummary> {
        let active = self.state.active_profile_id.as_deref();
        self.state
            .profiles
            .iter()
            .map(|p| ProfileSummary {
                id: p.id.clone(),
                name: p.name.clone(),
                active: active == Some(p.id.as_str()),
                remote: p.remote,
            })
            .collect()
    }

    pub fn import_yaml(&mut self, name: Option<&str>, yaml: &str) -> Result<String, String> {
        validate_mihomo_yaml(yaml)?;
        let clean_name = match name.map(str::trim).filter(|s| !s.is_empty()) {
            Some(n) => validate_name(n)?,
            None => "Profile".to_owned(),
        };
        let id = random_uuid_v4()?;
        write_atomic(&self.profile_path(&id), yaml.as_bytes())?;
        self.state.profiles.push(ProfileRecord {
            id: id.clone(),
            name: clean_name,
            remote: false,
            source_url: None,
            rules: Vec::new(),
            selected_nodes: HashMap::new(),
        });
        if self.state.active_profile_id.is_none() {
            self.state.active_profile_id = Some(id.clone());
        }
        self.save()?;
        Ok(id)
    }

    pub async fn import_url(
        &mut self,
        name: Option<&str>,
        raw_url: &str,
        proxy_port: Option<u16>,
    ) -> Result<String, String> {
        let url = validate_subscription_url(raw_url)?;
        let (yaml, inferred_name) = download_subscription(&url, proxy_port).await?;
        validate_mihomo_yaml(&yaml)?;
        let clean_name = match name.map(str::trim).filter(|s| !s.is_empty()) {
            Some(n) => validate_name(n)?,
            None => validate_name(&inferred_name).unwrap_or_else(|_| "Profile".to_owned()),
        };
        let id = random_uuid_v4()?;
        write_atomic(&self.profile_path(&id), yaml.as_bytes())?;
        self.state.profiles.push(ProfileRecord {
            id: id.clone(),
            name: clean_name,
            remote: true,
            source_url: Some(url.to_string()),
            rules: Vec::new(),
            selected_nodes: HashMap::new(),
        });
        if self.state.active_profile_id.is_none() {
            self.state.active_profile_id = Some(id.clone());
        }
        self.save()?;
        Ok(id)
    }

    pub async fn refresh_profile(
        &mut self,
        id: &str,
        proxy_port: Option<u16>,
    ) -> Result<bool, String> {
        let (source_url, is_active) = {
            let rec = self
                .state
                .profiles
                .iter()
                .find(|p| p.id == id)
                .ok_or_else(|| "Profile not found.".to_owned())?;
            if !rec.remote {
                return Err("Only remote URL profiles can be refreshed.".into());
            }
            let raw = rec
                .source_url
                .clone()
                .ok_or_else(|| "Profile has no subscription URL.".to_owned())?;
            (raw, self.state.active_profile_id.as_deref() == Some(id))
        };
        let url = validate_subscription_url(&source_url)?;
        let (yaml, _) = download_subscription(&url, proxy_port).await?;
        validate_mihomo_yaml(&yaml)?;
        write_atomic(&self.profile_path(id), yaml.as_bytes())?;
        Ok(is_active)
    }

    pub fn select_profile(&mut self, id: &str) -> Result<bool, String> {
        if !self.state.profiles.iter().any(|p| p.id == id) {
            return Err("Profile not found.".into());
        }
        let changed = self.state.active_profile_id.as_deref() != Some(id);
        self.state.active_profile_id = Some(id.to_owned());
        self.save()?;
        Ok(changed)
    }

    pub fn rename_profile(&mut self, id: &str, name: &str) -> Result<(), String> {
        let clean = validate_name(name)?;
        let rec = self
            .state
            .profiles
            .iter_mut()
            .find(|p| p.id == id)
            .ok_or_else(|| "Profile not found.".to_owned())?;
        rec.name = clean;
        self.save()
    }

    pub fn remove_profile(&mut self, id: &str) -> Result<(), String> {
        let pos = self
            .state
            .profiles
            .iter()
            .position(|p| p.id == id)
            .ok_or_else(|| "Profile not found.".to_owned())?;
        self.state.profiles.remove(pos);
        if self.state.active_profile_id.as_deref() == Some(id) {
            self.state.active_profile_id = None;
        }
        let path = self.profile_path(id);
        match fs::remove_file(&path) {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(format!("Failed to delete profile file: {e}")),
        }
        self.save()
    }

    pub fn set_mode(&mut self, mode: &str) -> Result<String, String> {
        let normalized = normalize_mode(mode)?;
        self.state.mode = normalized.clone();
        self.save()?;
        Ok(normalized)
    }

    pub fn set_tun(&mut self, enabled: bool) -> Result<bool, String> {
        let changed = self.state.tun != enabled;
        self.state.tun = enabled;
        self.save()?;
        Ok(changed)
    }

    pub fn set_rules(&mut self, rules: Vec<String>) -> Result<Vec<String>, String> {
        let cleaned = validate_rules(rules)?;
        if let Some(active_id) = self.state.active_profile_id.clone() {
            if let Some(rec) = self.state.profiles.iter_mut().find(|p| p.id == active_id) {
                rec.rules = cleaned.clone();
                self.save()?;
                return Ok(cleaned);
            }
        }
        self.state.unassigned_rules = cleaned.clone();
        self.save()?;
        Ok(cleaned)
    }

    pub fn record_node_selection(&mut self, group: &str, node: &str) -> Result<(), String> {
        if let Some(active_id) = self.state.active_profile_id.clone() {
            if let Some(rec) = self.state.profiles.iter_mut().find(|p| p.id == active_id) {
                rec.selected_nodes.insert(group.to_owned(), node.to_owned());
                self.save()?;
            }
        }
        Ok(())
    }

    pub fn read_source_yaml(&self, id: &str) -> Result<String, String> {
        let path = self.profile_path(id);
        let bytes = fs::read(&path)
            .map_err(|_| "Failed to read profile source file.".to_owned())?;
        if bytes.len() > MAX_YAML_BYTES {
            return Err("Profile file exceeds maximum supported size.".into());
        }
        String::from_utf8(bytes)
            .map_err(|_| "Profile source file is not valid UTF-8.".to_owned())
    }
}

pub fn validate_mihomo_yaml(yaml: &str) -> Result<(), String> {
    if yaml.trim().is_empty() {
        return Err("Profile YAML is empty.".into());
    }
    if yaml.len() > MAX_YAML_BYTES {
        return Err("Profile YAML exceeds the 8 MiB limit.".into());
    }
    let doc = parse_yaml(yaml)?;
    if doc.as_mapping().is_none() {
        return Err("Profile YAML must be a mapping.".into());
    }
    let mut anchors = HashMap::new();
    collect_anchors(&doc, &mut anchors);
    let has_known = MIHOMO_KEYS
        .iter()
        .any(|key| map_get(&doc, key, &anchors).is_some());
    if !has_known {
        return Err("YAML does not look like a Mihomo configuration.".into());
    }
    Ok(())
}

pub fn normalize_mode(raw: &str) -> Result<String, String> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "rule" => Ok("rule".to_owned()),
        "global" => Ok("global".to_owned()),
        "direct" => Ok("direct".to_owned()),
        _ => Err("Mode must be 'rule', 'global', or 'direct'.".into()),
    }
}

pub fn validate_name(raw: &str) -> Result<String, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("Profile name cannot be empty.".into());
    }
    if trimmed.chars().count() > MAX_NAME_LEN {
        return Err("Profile name is too long.".into());
    }
    if trimmed.chars().any(char::is_control) {
        return Err("Profile name contains invalid control characters.".into());
    }
    Ok(trimmed.to_owned())
}

pub fn validate_rules(rules: Vec<String>) -> Result<Vec<String>, String> {
    if rules.len() > MAX_RULES {
        return Err("Too many custom routing rules.".into());
    }
    let mut out = Vec::with_capacity(rules.len());
    for raw in rules {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return Err("Routing rule cannot be empty.".into());
        }
        if trimmed.len() > MAX_RULE_LEN || trimmed.chars().any(char::is_control) {
            return Err("Routing rule contains invalid characters or is too long.".into());
        }
        let parts: Vec<&str> = trimmed.split(',').map(str::trim).collect();
        if parts.len() < 2 || parts.iter().any(|p| p.is_empty()) {
            return Err("Each routing rule must use 'TYPE,PAYLOAD,TARGET' or 'MATCH,TARGET' format.".into());
        }
        if !parts[0]
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
        {
            return Err("Routing rule type must contain only ASCII letters, digits, or hyphens.".into());
        }
        out.push(trimmed.to_owned());
    }
    Ok(out)
}

pub fn validate_subscription_url(raw: &str) -> Result<Url, String> {
    let input = raw.trim();
    if input.is_empty() || input.len() > MAX_URL_LEN || input.chars().any(char::is_whitespace) {
        return Err("Enter a valid HTTP or HTTPS subscription URL.".into());
    }
    let url = Url::parse(input)
        .map_err(|_| "Invalid subscription URL.".to_owned())?;
    if !matches!(url.scheme(), "http" | "https") || url.host_str().is_none() {
        return Err("Subscription URL must use HTTP or HTTPS.".into());
    }
    Ok(url)
}

async fn download_subscription(url: &Url, proxy_port: Option<u16>) -> Result<(String, String), String> {
    let is_loopback = matches!(url.host_str(), Some("127.0.0.1" | "localhost" | "::1" | "[::1]"));
    if !is_loopback {
        if let Some(port) = proxy_port {
            if let Ok(res) = fetch_once(url, Some(port)).await {
                return Ok(res);
            }
        }
    }
    fetch_once(url, None).await
}

async fn fetch_once(url: &Url, proxy_port: Option<u16>) -> Result<(String, String), String> {
    let mut builder = Client::builder()
        .no_proxy()
        .timeout(Duration::from_secs(30))
        .connect_timeout(Duration::from_secs(10))
        .redirect(reqwest::redirect::Policy::limited(5));
    if let Some(port) = proxy_port {
        let proxy = Proxy::all(format!("http://127.0.0.1:{port}"))
            .map_err(|_| "Failed to configure proxy for profile download.".to_owned())?;
        builder = builder.proxy(proxy);
    }
    let client = builder
        .build()
        .map_err(|_| "Failed to build subscription HTTP client.".to_owned())?;
    let mut resp = client
        .get(url.clone())
        .header("User-Agent", "Clash.Meta")
        .header("Accept", "application/yaml, text/yaml, text/plain, */*")
        .send()
        .await
        .map_err(|e| {
            if e.is_timeout() {
                "Subscription download timed out.".to_owned()
            } else if e.is_connect() {
                "Could not connect to subscription server.".to_owned()
            } else {
                "Failed to download subscription profile.".to_owned()
            }
        })?;
    let status = resp.status();
    if !status.is_success() {
        return Err(format!("Subscription server returned HTTP {}.", status.as_u16()));
    }
    let content_disp = resp
        .headers()
        .get("content-disposition")
        .and_then(|v| v.to_str().ok())
        .map(ToOwned::to_owned);
    let mut bytes = Vec::new();
    while let Some(chunk) = resp
        .chunk()
        .await
        .map_err(|_| "Failed while reading subscription response.".to_owned())?
    {
        if bytes.len() + chunk.len() > MAX_YAML_BYTES {
            return Err("Downloaded profile exceeds the 8 MiB limit.".into());
        }
        bytes.extend_from_slice(&chunk);
    }
    if bytes.is_empty() {
        return Err("Subscription server returned an empty profile.".into());
    }
    let yaml = String::from_utf8(bytes)
        .map_err(|_| "Downloaded profile is not valid UTF-8 YAML.".to_owned())?;
    let inferred = infer_profile_name(content_disp.as_deref(), url);
    Ok((yaml, inferred))
}

pub fn infer_profile_name(content_disposition: Option<&str>, url: &Url) -> String {
    if let Some(disp) = content_disposition {
        if let Some(encoded) = disposition_param(disp, "filename*") {
            let parts: Vec<&str> = encoded.splitn(3, '\'').collect();
            if parts.len() == 3
                && matches!(parts[0].to_ascii_lowercase().as_str(), "utf-8" | "us-ascii")
            {
                if let Some(decoded) = percent_decode(parts[2]) {
                    if let Some(clean) = display_filename(&decoded) {
                        return clean;
                    }
                }
            }
        }
        if let Some(filename) = disposition_param(disp, "filename") {
            if let Some(clean) = display_filename(&filename) {
                return clean;
            }
        }
    }
    if let Some(seg) = url.path_segments().and_then(|s| s.last()) {
        let lower = seg.to_ascii_lowercase();
        if lower.ends_with(".yaml") || lower.ends_with(".yml") {
            let decoded = percent_decode(seg).unwrap_or_else(|| seg.to_owned());
            if let Some(clean) = display_filename(&decoded) {
                return clean;
            }
        }
    }
    url.host_str().unwrap_or("Profile").to_owned()
}

fn disposition_param(header: &str, key: &str) -> Option<String> {
    for part in header.split(';') {
        let trimmed = part.trim();
        let Some((k, v)) = trimmed.split_once('=') else {
            continue;
        };
        if k.trim().eq_ignore_ascii_case(key) {
            let v = v.trim();
            let unquoted = v
                .strip_prefix('"')
                .and_then(|s| s.strip_suffix('"'))
                .unwrap_or(v)
                .trim();
            if !unquoted.is_empty() {
                return Some(unquoted.to_owned());
            }
        }
    }
    None
}

fn display_filename(raw: &str) -> Option<String> {
    let cleaned: String = raw
        .chars()
        .filter(|c| !c.is_control())
        .map(|c| if c == '\\' { '/' } else { c })
        .collect();
    let base = Path::new(&cleaned)
        .file_name()
        .and_then(|s| s.to_str())?
        .trim();
    let stem = base
        .strip_suffix(".yaml")
        .or_else(|| base.strip_suffix(".YAML"))
        .or_else(|| base.strip_suffix(".yml"))
        .or_else(|| base.strip_suffix(".YML"))
        .unwrap_or(base)
        .trim();
    if stem.is_empty() || matches!(stem, "." | ".." | "~") {
        None
    } else {
        Some(stem.to_owned())
    }
}
