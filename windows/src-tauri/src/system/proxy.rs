#![cfg_attr(not(windows), allow(dead_code))]

use serde::{Deserialize, Serialize};
use std::fs::{self, File};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

pub const PROXY_TYPE_DIRECT: u32 = 1;
pub const PROXY_TYPE_PROXY: u32 = 2;
pub const PROXY_TYPE_AUTO_PROXY_URL: u32 = 4;
pub const PROXY_TYPE_AUTO_DETECT: u32 = 8;

const ACTIVE_MODE_MASK: u32 =
    PROXY_TYPE_PROXY | PROXY_TYPE_AUTO_PROXY_URL | PROXY_TYPE_AUTO_DETECT;
const JOURNAL_FILE: &str = "system-proxy-recovery.json";
const JOURNAL_VERSION: u32 = 1;

const DEFAULT_BYPASS: &[&str] = &[
    "localhost",
    "127.*",
    "10.*",
    "172.16.*",
    "172.17.*",
    "172.18.*",
    "172.19.*",
    "172.20.*",
    "172.21.*",
    "172.22.*",
    "172.23.*",
    "172.24.*",
    "172.25.*",
    "172.26.*",
    "172.27.*",
    "172.28.*",
    "172.29.*",
    "172.30.*",
    "172.31.*",
    "192.168.*",
    "*.local",
    "<local>",
];

static TEMP_SEQ: AtomicU64 = AtomicU64::new(0);

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProxySnapshot {
    pub flags: u32,
    pub server: Option<String>,
    pub bypass: Option<String>,
    pub auto_config_url: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProxyJournal {
    pub version: u32,
    pub original: ProxySnapshot,
    pub managed: ProxySnapshot,
    #[serde(default)]
    pub added_bypass: Vec<String>,
    #[serde(default)]
    pub owner_pid: Option<u32>,
    #[serde(default)]
    pub owner_exe: Option<String>,
}

pub trait ProxyBackend {
    fn read(&self) -> Result<ProxySnapshot, String>;
    fn write(&self, target: &ProxySnapshot) -> Result<(), String>;
    fn is_live_owner(&self, pid: u32, exe: &str) -> bool;
}

impl ProxySnapshot {
    pub fn proxy_enabled(&self) -> bool {
        self.flags & PROXY_TYPE_PROXY != 0
    }

    pub fn pac_enabled(&self) -> bool {
        self.flags & PROXY_TYPE_AUTO_PROXY_URL != 0
    }

    pub fn auto_detect_enabled(&self) -> bool {
        self.flags & PROXY_TYPE_AUTO_DETECT != 0
    }

    fn manual_matches(&self, other: &Self) -> bool {
        self.proxy_enabled() == other.proxy_enabled()
            && (!self.proxy_enabled() || servers_match(&self.server, &other.server))
    }

    fn pac_matches(&self, other: &Self) -> bool {
        self.pac_enabled() == other.pac_enabled()
            && (!self.pac_enabled()
                || opt_trimmed_eq(&self.auto_config_url, &other.auto_config_url))
    }

    pub fn effectively_matches(&self, expected: &Self) -> bool {
        if (self.flags & ACTIVE_MODE_MASK) != (expected.flags & ACTIVE_MODE_MASK) {
            return false;
        }
        if !server_readback_matches(&self.server, &expected.server) {
            return false;
        }
        if !bypass_readback_matches(&self.bypass, &expected.bypass) {
            return false;
        }
        opt_presence_trimmed_eq(&self.auto_config_url, &expected.auto_config_url)
    }
}

impl ProxyJournal {
    fn owned_by_other_live_process(&self, backend: &dyn ProxyBackend) -> bool {
        match (self.owner_pid, self.owner_exe.as_deref()) {
            (Some(pid), Some(exe)) if pid != std::process::id() => backend.is_live_owner(pid, exe),
            _ => false,
        }
    }

    pub fn restoration_target(&self, current: &ProxySnapshot) -> ProxySnapshot {
        let mut flags = self.original.flags & PROXY_TYPE_DIRECT;

        // Manual proxy: restore original unless externally changed away from both managed & original.
        let manual_unchanged =
            current.manual_matches(&self.managed) || current.manual_matches(&self.original);
        let server = if manual_unchanged {
            if self.original.proxy_enabled() {
                flags |= PROXY_TYPE_PROXY;
            }
            self.original.server.clone()
        } else {
            if current.proxy_enabled() {
                flags |= PROXY_TYPE_PROXY;
            }
            // If user turned off proxy while leaving our dead loopback address in server, restore original server.
            if !current.proxy_enabled() && servers_match(&current.server, &self.managed.server) {
                self.original.server.clone()
            } else {
                current.server.clone()
            }
        };

        // PAC URL: restore original unless externally changed away from both managed & original.
        let pac_unchanged =
            current.pac_matches(&self.managed) || current.pac_matches(&self.original);
        let auto_config_url = if pac_unchanged {
            if self.original.pac_enabled() {
                flags |= PROXY_TYPE_AUTO_PROXY_URL;
            }
            self.original.auto_config_url.clone()
        } else {
            if current.pac_enabled() {
                flags |= PROXY_TYPE_AUTO_PROXY_URL;
            }
            current.auto_config_url.clone()
        };

        // Auto-detect: restore original unless externally changed away from both managed & original.
        let auto_detect_unchanged = current.auto_detect_enabled()
            == self.managed.auto_detect_enabled()
            || current.auto_detect_enabled() == self.original.auto_detect_enabled();
        let auto_detect = if auto_detect_unchanged {
            self.original.auto_detect_enabled()
        } else {
            current.auto_detect_enabled()
        };
        if auto_detect {
            flags |= PROXY_TYPE_AUTO_DETECT;
        }
        if flags == 0 {
            flags = PROXY_TYPE_DIRECT;
        }
        if server.as_deref().is_none_or(str::is_empty) {
            flags &= !PROXY_TYPE_PROXY;
        }
        if auto_config_url.as_deref().is_none_or(str::is_empty) {
            flags &= !PROXY_TYPE_AUTO_PROXY_URL;
        }
        if flags == 0 {
            flags = PROXY_TYPE_DIRECT;
        }

        let bypass = restore_bypass(
            self.original.bypass.as_deref(),
            current.bypass.as_deref(),
            &self.added_bypass,
        );

        ProxySnapshot {
            flags,
            server,
            bypass,
            auto_config_url,
        }
    }
}

pub fn recover(data: &Path, backend: &dyn ProxyBackend) -> Result<(), String> {
    let Some(journal) = load_journal(data)? else {
        return Ok(());
    };
    if journal.owned_by_other_live_process(backend) {
        return Err("System proxy is managed by another running Nexora instance.".into());
    }
    restore_and_clear(data, &journal, backend)
}

pub fn apply(data: &Path, port: Option<u16>, backend: &dyn ProxyBackend) -> Result<(), String> {
    match port {
        None => recover(data, backend),
        Some(0) => Err("System proxy port must be greater than zero.".into()),
        Some(port) => enable_proxy(data, port, backend),
    }
}

pub fn is_owned(data: &Path, backend: &dyn ProxyBackend) -> Result<bool, String> {
    let Some(journal) = load_journal(data)? else {
        return Ok(false);
    };
    let current = backend.read()?;
    Ok(current.proxy_enabled() && servers_match(&current.server, &journal.managed.server))
}

fn enable_proxy(data: &Path, port: u16, backend: &dyn ProxyBackend) -> Result<(), String> {
    let existing = load_journal(data)?;
    if let Some(ref journal) = existing {
        if journal.owned_by_other_live_process(backend) {
            return Err("System proxy is managed by another running Nexora instance.".into());
        }
    }

    let current = backend.read()?;
    let (original, prior_added) = match existing {
        Some(journal) => (journal.original, journal.added_bypass),
        None => (current.clone(), Vec::new()),
    };

    let (merged_bypass, added_bypass) = merge_bypass(current.bypass.as_deref(), &prior_added);
    let managed = ProxySnapshot {
        flags: PROXY_TYPE_DIRECT | PROXY_TYPE_PROXY,
        server: Some(format!("127.0.0.1:{port}")),
        bypass: Some(merged_bypass),
        auto_config_url: None,
    };

    let journal = ProxyJournal {
        version: JOURNAL_VERSION,
        original,
        managed: managed.clone(),
        added_bypass,
        owner_pid: Some(std::process::id()),
        owner_exe: current_exe_string(),
    };

    save_journal_atomic(data, &journal)?;
    write_and_verify(backend, &managed, "apply")
}

fn restore_and_clear(
    data: &Path,
    journal: &ProxyJournal,
    backend: &dyn ProxyBackend,
) -> Result<(), String> {
    let current = backend.read()?;
    let target = journal.restoration_target(&current);
    write_and_verify(backend, &target, "restore")?;
    clear_journal(data)
}

fn write_and_verify(
    backend: &dyn ProxyBackend,
    target: &ProxySnapshot,
    action: &str,
) -> Result<(), String> {
    backend.write(target)?;
    let readback = backend.read()?;
    if !readback.effectively_matches(target) {
        return Err(format!(
            "WinINet verification mismatch after {action}: expected {:?}, got {:?}.",
            target, readback
        ));
    }
    Ok(())
}

fn journal_path(data: &Path) -> PathBuf {
    data.join(JOURNAL_FILE)
}

fn load_journal(data: &Path) -> Result<Option<ProxyJournal>, String> {
    let path = journal_path(data);
    match fs::read(&path) {
        Ok(bytes) => {
            let journal = serde_json::from_slice::<ProxyJournal>(&bytes).map_err(|err| {
                format!("Failed to parse proxy recovery journal {}: {err}", path.display())
            })?;
            Ok(Some(journal))
        }
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(err) => Err(format!(
            "Failed to read proxy recovery journal {}: {err}",
            path.display()
        )),
    }
}

fn save_journal_atomic(data: &Path, journal: &ProxyJournal) -> Result<(), String> {
    fs::create_dir_all(data)
        .map_err(|err| format!("Failed to create data dir {}: {err}", data.display()))?;
    let bytes = serde_json::to_vec_pretty(journal)
        .map_err(|err| format!("Failed to serialize proxy journal: {err}"))?;
    let seq = TEMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp = data.join(format!(".{JOURNAL_FILE}.{}.{seq}.tmp", std::process::id()));
    let write_res = (|| -> std::io::Result<()> {
        let mut file = File::create(&tmp)?;
        file.write_all(&bytes)?;
        file.sync_all()?;
        Ok(())
    })();
    if let Err(err) = write_res {
        let _ = fs::remove_file(&tmp);
        return Err(format!("Failed to write temp proxy journal: {err}"));
    }
    let dest = journal_path(data);
    if let Err(err) = fs::rename(&tmp, &dest) {
        let _ = fs::remove_file(&tmp);
        return Err(format!(
            "Failed to atomically persist proxy journal {}: {err}",
            dest.display()
        ));
    }
    Ok(())
}

fn clear_journal(data: &Path) -> Result<(), String> {
    let path = journal_path(data);
    match fs::remove_file(&path) {
        Ok(()) => Ok(()),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(err) => Err(format!(
            "Failed to clear proxy recovery journal {}: {err}",
            path.display()
        )),
    }
}

fn current_exe_string() -> Option<String> {
    std::env::current_exe()
        .ok()
        .map(|p| p.to_string_lossy().into_owned())
}

fn parse_bypass(raw: &str) -> Vec<String> {
    raw.split(';')
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
        .collect()
}

fn contains_ci(list: &[String], needle: &str) -> bool {
    list.iter().any(|item| item.eq_ignore_ascii_case(needle))
}

fn merge_bypass(current: Option<&str>, prior_added: &[String]) -> (String, Vec<String>) {
    let mut entries = current.map(parse_bypass).unwrap_or_default();
    let mut added: Vec<String> = prior_added
        .iter()
        .filter(|item| contains_ci(&entries, item))
        .cloned()
        .collect();

    let trailing_local = entries
        .last()
        .map(|s| s.eq_ignore_ascii_case("<local>"))
        .unwrap_or(false);
    let mut insert_pos = if trailing_local {
        entries.len() - 1
    } else {
        entries.len()
    };

    for &default_entry in DEFAULT_BYPASS {
        if contains_ci(&entries, default_entry) {
            continue;
        }
        if default_entry.eq_ignore_ascii_case("<local>") {
            entries.push(default_entry.to_owned());
        } else {
            entries.insert(insert_pos, default_entry.to_owned());
            insert_pos += 1;
        }
        if !contains_ci(&added, default_entry) {
            added.push(default_entry.to_owned());
        }
    }
    (entries.join(";"), added)
}

fn restore_bypass(
    original: Option<&str>,
    current: Option<&str>,
    added_bypass: &[String],
) -> Option<String> {
    let current_entries = current.map(parse_bypass).unwrap_or_default();
    let remaining: Vec<String> = current_entries
        .into_iter()
        .filter(|item| !contains_ci(added_bypass, item))
        .collect();
    let original_entries = original.map(parse_bypass).unwrap_or_default();
    if remaining.len() == original_entries.len()
        && remaining
            .iter()
            .zip(original_entries.iter())
            .all(|(a, b)| a.eq_ignore_ascii_case(b))
    {
        return original.map(ToOwned::to_owned);
    }
    if remaining.is_empty() {
        match original {
            Some("") => Some(String::new()),
            _ => None,
        }
    } else {
        Some(remaining.join(";"))
    }
}

fn normalize_server(raw: &str) -> String {
    let trimmed = raw.trim().to_ascii_lowercase();
    for prefix in ["localhost:", "[::1]:", "::1:"] {
        if let Some(port) = trimmed.strip_prefix(prefix) {
            return format!("127.0.0.1:{port}");
        }
    }
    trimmed
}

fn servers_match(a: &Option<String>, b: &Option<String>) -> bool {
    match (a.as_deref().map(str::trim), b.as_deref().map(str::trim)) {
        (None | Some(""), None | Some("")) => true,
        (Some(x), Some(y)) => !x.is_empty() && normalize_server(x) == normalize_server(y),
        _ => false,
    }
}

fn server_readback_matches(actual: &Option<String>, expected: &Option<String>) -> bool {
    match (actual, expected) {
        (None, None) => true,
        (Some(a), Some(b)) => normalize_server(a) == normalize_server(b),
        _ => false,
    }
}

fn bypass_readback_matches(actual: &Option<String>, expected: &Option<String>) -> bool {
    match (actual, expected) {
        (None, None) => true,
        (Some(a), Some(b)) => {
            let la = parse_bypass(a);
            let lb = parse_bypass(b);
            la.len() == lb.len()
                && la
                    .iter()
                    .zip(lb.iter())
                    .all(|(x, y)| x.eq_ignore_ascii_case(y))
        }
        _ => false,
    }
}

fn opt_trimmed_eq(a: &Option<String>, b: &Option<String>) -> bool {
    match (a.as_deref().map(str::trim), b.as_deref().map(str::trim)) {
        (None | Some(""), None | Some("")) => true,
        (Some(x), Some(y)) => x == y,
        _ => false,
    }
}

fn opt_presence_trimmed_eq(actual: &Option<String>, expected: &Option<String>) -> bool {
    match (actual, expected) {
        (None, None) => true,
        (Some(a), Some(b)) => a.trim() == b.trim(),
        _ => false,
    }
}

#[cfg(test)]
#[path = "proxy_tests.rs"]
mod tests;
