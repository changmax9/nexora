mod api;
mod config;
mod profiles;
mod runtime;
mod util;
mod yaml;

#[cfg(test)]
mod tests;

use std::path::{Path, PathBuf};
use std::process::Child;

use serde_json::{json, Value};

use crate::system::{self, ChildGuard};

use api::{validate_delay_url, DEFAULT_DELAY_TIMEOUT_MS, DEFAULT_DELAY_URL};
use config::{prepare_runtime_config, DeriveRequest};
use profiles::ProfileStore;
use runtime::{launch, resolve_sidecar, stage_runtime_assets, RunningCore};

pub use runtime::{
    verify_bundled_tun_assets, verify_sha256, PINNED_MIHOMO_SHA256, PINNED_WINTUN_SHA256,
};

const TUN_SESSION_REQUIRED_ERR: &str =
    "TUN mode requires launching the Program Files installation of Nexora as Administrator with --tun-session.";

pub(crate) trait SystemOps: Send + Sync {
    fn recover_proxy(&self, data: &Path) -> Result<(), String>;
    fn set_proxy(&self, data: &Path, port: Option<u16>) -> Result<(), String>;
    fn proxy_owned(&self, data: &Path) -> Result<bool, String>;
    fn tun_authorized(&self) -> bool;
    fn verify_tun_core(&self, binary: &Path) -> Result<(), String>;
    fn expected_wintun_sha256(&self) -> Option<&'static str>;
    fn supervise(&self, child: &Child) -> Result<ChildGuard, String>;
}

pub(crate) struct LiveSystemOps {
    tun_authorized: bool,
}

impl LiveSystemOps {
    pub(crate) fn new(tun_authorized: bool) -> Self {
        Self { tun_authorized }
    }
}

impl SystemOps for LiveSystemOps {
    fn recover_proxy(&self, data: &Path) -> Result<(), String> {
        system::recover_proxy(data)
    }

    fn set_proxy(&self, data: &Path, port: Option<u16>) -> Result<(), String> {
        system::set_proxy(data, port)
    }

    fn proxy_owned(&self, data: &Path) -> Result<bool, String> {
        system::proxy_owned(data)
    }

    fn tun_authorized(&self) -> bool {
        #[cfg(windows)]
        {
            self.tun_authorized && system::is_elevated()
        }
        #[cfg(not(windows))]
        {
            self.tun_authorized
        }
    }

    fn verify_tun_core(&self, binary: &Path) -> Result<(), String> {
        verify_sha256(binary, PINNED_MIHOMO_SHA256, "Bundled mihomo.exe")
    }

    fn expected_wintun_sha256(&self) -> Option<&'static str> {
        Some(PINNED_WINTUN_SHA256)
    }

    fn supervise(&self, child: &Child) -> Result<ChildGuard, String> {
        system::supervise(child)
    }
}

pub struct Engine {
    data: PathBuf,
    resources: PathBuf,
    store: ProfileStore,
    core: Option<RunningCore>,
    running_tun: bool,
    system_proxy: bool,
    sys: Box<dyn SystemOps>,
}

impl Engine {
    pub fn new(data: PathBuf, resources: PathBuf) -> Result<Self, String> {
        Self::with_system(data, resources, Box::new(LiveSystemOps::new(false)))
    }

    pub fn new_tun_session(data: PathBuf, resources: PathBuf) -> Result<Self, String> {
        verify_bundled_tun_assets(&resources)?;
        Self::with_system(data, resources, Box::new(LiveSystemOps::new(true)))
    }

    pub(crate) fn with_system(
        data: PathBuf,
        resources: PathBuf,
        sys: Box<dyn SystemOps>,
    ) -> Result<Self, String> {
        let store = ProfileStore::load(data.clone())?;
        let _ = sys.recover_proxy(&data);
        let system_proxy = sys.proxy_owned(&data).unwrap_or(false);
        Ok(Self {
            data,
            resources,
            store,
            core: None,
            running_tun: false,
            system_proxy,
            sys,
        })
    }

    pub fn proxy_port(&self) -> Option<u16> {
        self.core.as_ref().map(|c| c.mixed_port)
    }

    pub async fn shutdown(&mut self) -> Result<(), String> {
        self.stop_core()
    }

    pub async fn dispatch(&mut self, action: &str, payload: Value) -> Result<Value, String> {
        self.reap_exited_core();
        match action {
            "status" => Ok(self.status_json()),
            "importProfile" => self.handle_import_profile(payload).await,
            "selectProfile" => self.handle_select_profile(payload).await,
            "renameProfile" => self.handle_rename_profile(payload),
            "refreshProfile" => self.handle_refresh_profile(payload).await,
            "removeProfile" => self.handle_remove_profile(payload),
            "start" => {
                self.start_core().await?;
                Ok(self.status_json())
            }
            "stop" => {
                self.stop_core()?;
                Ok(self.status_json())
            }
            "setProxy" => self.handle_set_proxy(payload),
            "setTun" => self.handle_set_tun(payload).await,
            "setMode" => self.handle_set_mode(payload).await,
            "setRules" => self.handle_set_rules(payload).await,
            "proxies" => self.active_controller()?.get_proxies().await,
            "selectNode" => self.handle_select_node(payload).await,
            "delay" => self.handle_delay(payload).await,
            "connections" => self.active_controller()?.get_connections().await,
            "closeConnection" => self.handle_close_connection(payload).await,
            _ => Err(format!("Unknown action: {action}")),
        }
    }

    fn status_json(&self) -> Value {
        let running = self.core.is_some();
        let mixed_port = self.core.as_ref().map(|c| c.mixed_port);
        json!({
            "running": running,
            "systemProxy": self.system_proxy,
            "tun": self.store.tun(),
            "mixedPort": mixed_port,
            "mode": self.store.mode(),
            "profiles": self.store.summaries(),
            "rules": self.store.active_rules(),
        })
    }

    fn reap_exited_core(&mut self) {
        let exited = self.core.as_mut().is_some_and(|c| !c.is_alive());
        if exited {
            self.core = None;
            self.running_tun = false;
            if self.system_proxy || self.sys.proxy_owned(&self.data).unwrap_or(false) {
                if self.sys.set_proxy(&self.data, None).is_ok() {
                    self.system_proxy = false;
                } else {
                    self.system_proxy = self.sys.proxy_owned(&self.data).unwrap_or(true);
                }
            }
        }
    }

    fn active_controller(&self) -> Result<api::ControllerClient, String> {
        self.core
            .as_ref()
            .map(|c| c.controller.clone())
            .ok_or_else(|| "Nexora core is not running.".to_owned())
    }

    async fn handle_import_profile(&mut self, payload: Value) -> Result<Value, String> {
        let name = payload.get("name").and_then(Value::as_str);
        if let Some(yaml) = payload.get("yaml").and_then(Value::as_str) {
            self.store.import_yaml(name, yaml)?;
            return Ok(self.status_json());
        }
        if let Some(url) = payload.get("url").and_then(Value::as_str) {
            let port = self.proxy_port();
            self.store.import_url(name, url, port).await?;
            return Ok(self.status_json());
        }
        Err("Provide either 'yaml' or 'url' to import a profile.".into())
    }

    async fn handle_select_profile(&mut self, payload: Value) -> Result<Value, String> {
        let id = req_str(&payload, "id")?;
        let prev = self.store.active_profile_id().map(ToOwned::to_owned);
        let changed = self.store.select_profile(id)?;
        if changed && self.core.is_some() {
            if let Err(err) = self.reload_running_core().await {
                if let Some(old_id) = prev {
                    let _ = self.store.select_profile(&old_id);
                }
                return Err(err);
            }
        }
        Ok(self.status_json())
    }

    fn handle_rename_profile(&mut self, payload: Value) -> Result<Value, String> {
        let id = req_str(&payload, "id")?;
        let name = req_str(&payload, "name")?;
        self.store.rename_profile(id, name)?;
        Ok(self.status_json())
    }

    async fn handle_refresh_profile(&mut self, payload: Value) -> Result<Value, String> {
        let id = match payload.get("id").and_then(Value::as_str) {
            Some(s) if !s.trim().is_empty() => s.to_owned(),
            _ => self
                .store
                .active_profile_id()
                .ok_or_else(|| "Select a profile to refresh.".to_owned())?
                .to_owned(),
        };
        let port = self.proxy_port();
        let is_active = self.store.refresh_profile(&id, port).await?;
        if is_active && self.core.is_some() {
            self.reload_running_core().await?;
        }
        Ok(self.status_json())
    }

    fn handle_remove_profile(&mut self, payload: Value) -> Result<Value, String> {
        let id = req_str(&payload, "id")?;
        let is_active = self.store.active_profile_id() == Some(id);
        if is_active && self.core.is_some() {
            self.stop_core()?;
        }
        self.store.remove_profile(id)?;
        Ok(self.status_json())
    }

    fn handle_set_proxy(&mut self, payload: Value) -> Result<Value, String> {
        let enabled = payload
            .get("enabled")
            .and_then(Value::as_bool)
            .ok_or_else(|| "Missing boolean 'enabled' field.".to_owned())?;
        if enabled {
            let port = self
                .proxy_port()
                .ok_or_else(|| "Start Nexora before enabling system proxy.".to_owned())?;
            self.sys.set_proxy(&self.data, Some(port))?;
            self.system_proxy = true;
        } else {
            // Retain listener if system proxy restoration fails.
            self.sys.set_proxy(&self.data, None)?;
            self.system_proxy = false;
        }
        Ok(self.status_json())
    }

    async fn handle_set_tun(&mut self, payload: Value) -> Result<Value, String> {
        let enabled = payload
            .get("enabled")
            .and_then(Value::as_bool)
            .ok_or_else(|| "Missing boolean 'enabled' field.".to_owned())?;
        if enabled && !self.sys.tun_authorized() {
            return Err(TUN_SESSION_REQUIRED_ERR.into());
        }
        let prev = self.store.tun();
        let changed = self.store.set_tun(enabled)?;
        if changed && self.core.is_some() {
            if let Err(err) = self.reload_running_core().await {
                let _ = self.store.set_tun(prev);
                return Err(err);
            }
        }
        Ok(self.status_json())
    }

    async fn handle_set_mode(&mut self, payload: Value) -> Result<Value, String> {
        let raw_mode = req_str(&payload, "mode")?;
        let prev = self.store.mode().to_owned();
        let mode = self.store.set_mode(raw_mode)?;
        if let Some(ref core) = self.core {
            if let Err(err) = core.controller.patch_mode(&mode).await {
                let _ = self.store.set_mode(&prev);
                return Err(err);
            }
        }
        Ok(self.status_json())
    }

    async fn handle_set_rules(&mut self, payload: Value) -> Result<Value, String> {
        let arr = payload
            .get("rules")
            .and_then(Value::as_array)
            .ok_or_else(|| "Missing 'rules' array.".to_owned())?;
        let mut parsed = Vec::with_capacity(arr.len());
        for item in arr {
            let s = item
                .as_str()
                .ok_or_else(|| "Every rule entry must be a string.".to_owned())?;
            parsed.push(s.to_owned());
        }
        let prev = self.store.active_rules().to_vec();
        self.store.set_rules(parsed)?;
        if self.core.is_some() {
            if let Err(err) = self.reload_running_core().await {
                let _ = self.store.set_rules(prev);
                return Err(err);
            }
        }
        Ok(self.status_json())
    }

    async fn handle_select_node(&mut self, payload: Value) -> Result<Value, String> {
        let group = req_str(&payload, "group")?;
        let name = req_str(&payload, "name")?;
        self.active_controller()?.select_node(group, name).await?;
        let _ = self.store.record_node_selection(group, name);
        Ok(json!({ "group": group, "name": name }))
    }

    async fn handle_delay(&mut self, payload: Value) -> Result<Value, String> {
        let name = req_str(&payload, "name")?;
        let url = match payload.get("url").and_then(Value::as_str) {
            Some(raw) if !raw.trim().is_empty() => validate_delay_url(raw)?,
            _ => DEFAULT_DELAY_URL.to_owned(),
        };
        let timeout = payload
            .get("timeout")
            .and_then(Value::as_u64)
            .unwrap_or(DEFAULT_DELAY_TIMEOUT_MS)
            .clamp(500, 30_000);
        self.active_controller()?.delay(name, &url, timeout).await
    }

    async fn handle_close_connection(&mut self, payload: Value) -> Result<Value, String> {
        let id = req_str(&payload, "id")?;
        if id.contains('/') || id.contains('\\') || id.contains("..") || id.chars().any(char::is_control) {
            return Err("Invalid connection identifier.".into());
        }
        self.active_controller()?.close_connection(id).await?;
        Ok(Value::Null)
    }

    async fn start_core(&mut self) -> Result<(), String> {
        if self.core.is_some() {
            return Ok(());
        }
        let tun = self.store.tun();
        if tun && !self.sys.tun_authorized() {
            return Err(TUN_SESSION_REQUIRED_ERR.into());
        }
        let new_core = self.spawn_derived_core(tun, None).await?;
        self.apply_saved_node_selections(&new_core).await;
        if self.system_proxy {
            if let Err(err) = self.sys.set_proxy(&self.data, Some(new_core.mixed_port)) {
                let mut core = new_core;
                core.stop();
                return Err(err);
            }
        }
        self.core = Some(new_core);
        self.running_tun = tun;
        Ok(())
    }

    async fn reload_running_core(&mut self) -> Result<(), String> {
        let tun = self.store.tun();
        if tun && !self.sys.tun_authorized() {
            return Err(TUN_SESSION_REQUIRED_ERR.into());
        }
        if self.running_tun {
            // Stop existing TUN instance first so Wintun interface routes do not conflict.
            let prev_port = self.proxy_port();
            let runtime_dir = self.data.join("runtime");
            let active_id = self
                .store
                .active_profile_id()
                .ok_or_else(|| "Select a profile before starting.".to_owned())?
                .to_owned();
            let source_yaml = self.store.read_source_yaml(&active_id)?;
            let binary = self.prepare_sidecar_and_assets(&runtime_dir, tun)?;
            // Validate derivation before tearing down the existing TUN core.
            let _ = prepare_runtime_config(&DeriveRequest {
                source_yaml: &source_yaml,
                runtime_dir: &runtime_dir,
                mode: self.store.mode(),
                custom_rules: self.store.active_rules(),
                tun,
                preferred_mixed_port: prev_port,
            })?;
            if let Some(mut old) = self.core.take() {
                old.stop();
            }
            self.running_tun = false;
            let derived = prepare_runtime_config(&DeriveRequest {
                source_yaml: &source_yaml,
                runtime_dir: &runtime_dir,
                mode: self.store.mode(),
                custom_rules: self.store.active_rules(),
                tun,
                preferred_mixed_port: prev_port,
            })?;
            let sys = &self.sys;
            let new_core = match launch(&binary, &derived, |c| sys.supervise(c)).await {
                Ok(c) => c,
                Err(err) => {
                    if self.system_proxy && self.sys.set_proxy(&self.data, None).is_ok() {
                        self.system_proxy = false;
                    }
                    return Err(err);
                }
            };
            if self.system_proxy {
                if let Err(err) = self.sys.set_proxy(&self.data, Some(new_core.mixed_port)) {
                    let mut core = new_core;
                    core.stop();
                    return Err(err);
                }
            }
            self.apply_saved_node_selections(&new_core).await;
            self.core = Some(new_core);
            self.running_tun = tun;
            return Ok(());
        }

        // Blue-green reload: start replacement before stopping current core so failure keeps listener alive.
        let new_core = self.spawn_derived_core(tun, None).await?;
        if self.system_proxy {
            if let Err(err) = self.sys.set_proxy(&self.data, Some(new_core.mixed_port)) {
                let mut core = new_core;
                core.stop();
                return Err(err);
            }
        }
        self.apply_saved_node_selections(&new_core).await;
        if let Some(mut old) = self.core.replace(new_core) {
            old.stop();
        }
        self.running_tun = tun;
        Ok(())
    }

    fn prepare_sidecar_and_assets(&self, runtime_dir: &Path, tun: bool) -> Result<PathBuf, String> {
        let binary = resolve_sidecar(&self.resources)?;
        let privileged = tun || self.sys.tun_authorized();
        if privileged {
            self.sys.verify_tun_core(&binary)?;
        }
        let expected_wintun = if privileged {
            self.sys.expected_wintun_sha256()
        } else {
            None
        };
        stage_runtime_assets(&self.resources, runtime_dir, tun, expected_wintun)?;
        Ok(binary)
    }

    async fn spawn_derived_core(
        &self,
        tun: bool,
        preferred_mixed_port: Option<u16>,
    ) -> Result<RunningCore, String> {
        let active_id = self
            .store
            .active_profile_id()
            .ok_or_else(|| "Select a profile before starting.".to_owned())?;
        let source_yaml = self.store.read_source_yaml(active_id)?;
        let runtime_dir = self.data.join("runtime");
        let binary = self.prepare_sidecar_and_assets(&runtime_dir, tun)?;
        let derived = prepare_runtime_config(&DeriveRequest {
            source_yaml: &source_yaml,
            runtime_dir: &runtime_dir,
            mode: self.store.mode(),
            custom_rules: self.store.active_rules(),
            tun,
            preferred_mixed_port,
        })?;
        let sys = &self.sys;
        launch(&binary, &derived, |c| sys.supervise(c)).await
    }

    async fn apply_saved_node_selections(&self, core: &RunningCore) {
        for (group, node) in self.store.active_selected_nodes() {
            let _ = core.controller.select_node(&group, &node).await;
        }
    }

    fn stop_core(&mut self) -> Result<(), String> {
        let must_restore = self.system_proxy || self.sys.proxy_owned(&self.data).unwrap_or(false);
        if must_restore {
            if let Err(err) = self.sys.set_proxy(&self.data, None) {
                // CRITICAL: Retain the running Mihomo listener so system proxy traffic does not blackhole.
                self.system_proxy = self.sys.proxy_owned(&self.data).unwrap_or(true);
                return Err(format!(
                    "Failed to restore system proxy; keeping Mihomo listener running: {err}"
                ));
            }
            self.system_proxy = false;
        }
        if let Some(mut core) = self.core.take() {
            core.stop();
        }
        self.running_tun = false;
        Ok(())
    }
}

fn req_str<'a>(payload: &'a Value, field: &str) -> Result<&'a str, String> {
    let s = payload
        .get(field)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| format!("Missing required '{field}' field."))?;
    Ok(s)
}
