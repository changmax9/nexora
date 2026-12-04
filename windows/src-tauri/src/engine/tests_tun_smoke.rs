use std::collections::HashMap;
use std::fs::{self, File};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use reqwest::Client;
use serde_json::{json, Value};

use super::super::config::{prepare_runtime_config, DeriveRequest};
use super::super::runtime::{launch, verify_sha256, PINNED_WINTUN_SHA256};
use super::super::util::{random_hex, write_atomic};
use super::super::yaml::{emit_yaml, map_get, map_set, parse_yaml, Node};
use super::super::Engine;

const SYNTHETIC_TUN_YAML: &str = "\
mixed-port: 0
mode: rule
log-level: info
ipv6: false
dns:
  enable: true
  ipv6: false
  enhanced-mode: fake-ip
  fake-ip-range: 198.18.0.1/16
  nameserver:
    - 127.0.0.1
proxies: []
proxy-groups:
  - name: Smoke Group
    type: select
    proxies:
      - DIRECT
rules:
  - MATCH,DIRECT
";

const ADAPTER_POLL_SECONDS: u64 = 5;
const POWERSHELL_TIMEOUT: Duration = Duration::from_secs(9);

struct IsolatedSmokeDir(PathBuf);

impl IsolatedSmokeDir {
    fn new() -> Result<Self, String> {
        let base = std::env::var_os("RUNNER_TEMP")
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(std::env::temp_dir);
        let suffix = random_hex(4)?;
        let dir = base.join(format!("nexora-wintun-smoke-{}-{suffix}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir)
            .map_err(|e| format!("Failed to create isolated Wintun smoke directory {}: {e}", dir.display()))?;
        Ok(Self(dir))
    }

    fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for IsolatedSmokeDir {
    fn drop(&mut self) {
        for attempt in 0..4 {
            match fs::remove_dir_all(&self.0) {
                Ok(()) => break,
                Err(_) if !self.0.exists() => break,
                Err(_) if attempt < 3 => std::thread::sleep(Duration::from_millis(100)),
                Err(_) => break,
            }
        }
    }
}

fn require_disposable_windows_ci_env() -> Result<(), String> {
    if !cfg!(windows) {
        return Err("windows_wintun_smoke must only run on Windows.".into());
    }
    let is_gha = std::env::var("GITHUB_ACTIONS").ok().as_deref() == Some("true");
    let is_win_runner = std::env::var("RUNNER_OS").ok().as_deref() == Some("Windows");
    let opt_in = std::env::var("NEXORA_WINTUN_SMOKE").ok().as_deref() == Some("1");
    if !is_gha || !is_win_runner || !opt_in {
        return Err(
            "Refusing to run live Wintun smoke check outside a disposable GitHub Windows runner \
             (requires GITHUB_ACTIONS=true, RUNNER_OS=Windows, NEXORA_WINTUN_SMOKE=1)."
                .into(),
        );
    }
    if !crate::system::is_elevated() {
        return Err(
            "Runner process is not elevated (TokenElevation=false); Wintun adapter creation requires Administrator privileges."
                .into(),
        );
    }
    Ok(())
}

fn resolve_resources_dir() -> PathBuf {
    std::env::var_os("NEXORA_WINTUN_RESOURCES_DIR")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(env!("CARGO_MANIFEST_DIR")))
}

fn rewrite_tun_for_non_routing_smoke(config_path: &Path, device: &str) -> Result<(), String> {
    let raw = fs::read_to_string(config_path)
        .map_err(|e| format!("Failed to read derived runtime config: {e}"))?;
    let mut doc = parse_yaml(&raw)?;
    let tun_node = Node::mapping(vec![
        (Node::plain("enable"), Node::bool_node(true)),
        (Node::plain("stack"), Node::plain("gvisor")),
        (Node::plain("device"), Node::single(device)),
        (Node::plain("auto-route"), Node::bool_node(false)),
        (Node::plain("auto-redirect"), Node::bool_node(false)),
        (Node::plain("auto-detect-interface"), Node::bool_node(false)),
        (Node::plain("dns-hijack"), Node::sequence(Vec::new())),
    ]);
    map_set(&mut doc, "tun", tun_node)?;
    let updated = emit_yaml(&doc);

    // Re-parse before writing to guarantee non-routing smoke invariants.
    let reparsed = parse_yaml(&updated)?;
    let empty = HashMap::new();
    let tun = map_get(&reparsed, "tun", &empty)
        .ok_or_else(|| "Rewritten smoke config is missing 'tun' section.".to_owned())?;
    if map_get(tun, "enable", &empty).and_then(Node::as_bool) != Some(true)
        || map_get(tun, "auto-route", &empty).and_then(Node::as_bool) != Some(false)
        || map_get(tun, "auto-redirect", &empty).and_then(Node::as_bool) != Some(false)
        || map_get(tun, "auto-detect-interface", &empty).and_then(Node::as_bool) != Some(false)
        || map_get(tun, "device", &empty).and_then(Node::as_str) != Some(device)
        || map_get(tun, "dns-hijack", &empty)
            .and_then(Node::as_sequence)
            .is_none_or(|seq| !seq.is_empty())
    {
        return Err("Rewritten smoke config failed non-routing TUN invariant verification.".into());
    }
    write_atomic(config_path, updated.as_bytes())
}

fn read_sanitized_log_tail(log_path: &Path, secret: &str) -> String {
    let Ok(raw) = fs::read_to_string(log_path) else {
        return "<no mihomo log output>".to_owned();
    };
    let lines: Vec<String> = raw
        .lines()
        .rev()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .take(12)
        .map(|line| line.replace(secret, "[redacted]"))
        .collect::<Vec<_>>()
        .into_iter()
        .rev()
        .collect();
    if lines.is_empty() {
        "<empty mihomo log>".to_owned()
    } else {
        lines.join(" | ")
    }
}

fn run_bounded_powershell_json(
    scratch_dir: &Path,
    tag: &str,
    device: &str,
    script: &str,
) -> Result<Value, String> {
    let stdout_path = scratch_dir.join(format!("ps-{tag}-out.txt"));
    let stderr_path = scratch_dir.join(format!("ps-{tag}-err.txt"));
    let out_file = File::create(&stdout_path)
        .map_err(|e| format!("Failed to create PowerShell stdout capture: {e}"))?;
    let err_file = File::create(&stderr_path)
        .map_err(|e| format!("Failed to create PowerShell stderr capture: {e}"))?;

    let mut child = Command::new("powershell.exe")
        .args([
            "-NoProfile",
            "-NonInteractive",
            "-ExecutionPolicy",
            "Bypass",
            "-Command",
            script,
        ])
        .env("NEXORA_SMOKE_DEVICE", device)
        .stdin(Stdio::null())
        .stdout(Stdio::from(out_file))
        .stderr(Stdio::from(err_file))
        .spawn()
        .map_err(|e| format!("Failed to spawn powershell.exe for {tag}: {e}"))?;

    let deadline = Instant::now() + POWERSHELL_TIMEOUT;
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) if Instant::now() >= deadline => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(format!(
                    "Timed out after {}s waiting for PowerShell {tag} probe.",
                    POWERSHELL_TIMEOUT.as_secs()
                ));
            }
            Ok(None) => std::thread::sleep(Duration::from_millis(50)),
            Err(e) => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(format!("Failed waiting for PowerShell {tag} probe: {e}"));
            }
        }
    };

    let stdout = fs::read_to_string(&stdout_path).unwrap_or_default();
    let stderr = fs::read_to_string(&stderr_path).unwrap_or_default();
    let _ = fs::remove_file(&stdout_path);
    let _ = fs::remove_file(&stderr_path);

    if !status.success() {
        return Err(format!(
            "PowerShell {tag} probe failed ({status}): stderr={}",
            stderr.trim()
        ));
    }

    let trimmed = stdout.trim().trim_start_matches('\u{feff}');
    serde_json::from_str(trimmed).map_err(|e| {
        format!(
            "PowerShell {tag} probe returned non-JSON output ({e}): stdout={trimmed} stderr={}",
            stderr.trim()
        )
    })
}

fn wait_for_wintun_adapter(scratch_dir: &Path, device: &str) -> Result<Value, String> {
    let script = format!(
        "$ErrorActionPreference = 'Stop'; \
         $ProgressPreference = 'SilentlyContinue'; \
         $deadline = (Get-Date).AddSeconds({ADAPTER_POLL_SECONDS}); \
         $adapter = $null; \
         while ((Get-Date) -lt $deadline) {{ \
           $adapter = Get-NetAdapter -IncludeHidden -ErrorAction SilentlyContinue | \
             Where-Object {{ $_.Name -eq $env:NEXORA_SMOKE_DEVICE -or $_.InterfaceAlias -eq $env:NEXORA_SMOKE_DEVICE }} | \
             Select-Object -First 1; \
           if ($null -ne $adapter) {{ break }}; \
           Start-Sleep -Milliseconds 250 \
         }}; \
         if ($null -eq $adapter) {{ \
           $seen = @(Get-NetAdapter -IncludeHidden -ErrorAction SilentlyContinue | \
             Select-Object Name, InterfaceDescription, Status); \
           @{{ found = $false; adapters = $seen }} | ConvertTo-Json -Compress -Depth 4 \
         }} else {{ \
           $routes = @(Get-NetRoute -InterfaceIndex $adapter.ifIndex -ErrorAction SilentlyContinue | \
             Where-Object {{ $_.DestinationPrefix -in @('0.0.0.0/0','0.0.0.0/1','128.0.0.0/1','::/0','::/1','8000::/1') }} | \
             Select-Object -ExpandProperty DestinationPrefix); \
           @{{ \
             found = $true; \
             name = [string]$adapter.Name; \
             description = [string]$adapter.InterfaceDescription; \
             status = [string]$adapter.Status; \
             ifIndex = [int]$adapter.ifIndex; \
             defaultRoutes = $routes \
           }} | ConvertTo-Json -Compress -Depth 4 \
         }}"
    );
    run_bounded_powershell_json(scratch_dir, "adapter-up", device, &script)
}

fn wait_for_wintun_adapter_cleanup(scratch_dir: &Path, device: &str) -> Result<bool, String> {
    let script = format!(
        "$ErrorActionPreference = 'Stop'; \
         $ProgressPreference = 'SilentlyContinue'; \
         $deadline = (Get-Date).AddSeconds({ADAPTER_POLL_SECONDS}); \
         $present = $true; \
         while ((Get-Date) -lt $deadline) {{ \
           $adapter = Get-NetAdapter -IncludeHidden -ErrorAction SilentlyContinue | \
             Where-Object {{ $_.Name -eq $env:NEXORA_SMOKE_DEVICE -or $_.InterfaceAlias -eq $env:NEXORA_SMOKE_DEVICE }} | \
             Select-Object -First 1; \
           if ($null -eq $adapter) {{ $present = $false; break }}; \
           Start-Sleep -Milliseconds 250 \
         }}; \
         @{{ cleaned = (-not $present) }} | ConvertTo-Json -Compress"
    );
    let val = run_bounded_powershell_json(scratch_dir, "adapter-down", device, &script)?;
    val.get("cleaned")
        .and_then(Value::as_bool)
        .ok_or_else(|| format!("Unexpected adapter cleanup probe output: {val}"))
}

async fn fetch_live_controller_configs(controller_port: u16, secret: &str) -> Result<Value, String> {
    let client = Client::builder()
        .no_proxy()
        .connect_timeout(Duration::from_secs(2))
        .timeout(Duration::from_secs(4))
        .build()
        .map_err(|e| format!("Failed to construct controller HTTP client: {e}"))?;
    let resp = client
        .get(format!("http://127.0.0.1:{controller_port}/configs"))
        .header("Authorization", format!("Bearer {secret}"))
        .send()
        .await
        .map_err(|e| format!("Failed to query Mihomo /configs: {e}"))?;
    if !resp.status().is_success() {
        return Err(format!("Mihomo /configs returned HTTP {}", resp.status().as_u16()));
    }
    resp.json::<Value>()
        .await
        .map_err(|e| format!("Mihomo /configs returned invalid JSON: {e}"))
}

fn default_routes_from_probe(probe: &Value) -> Vec<String> {
    match probe.get("defaultRoutes") {
        Some(Value::Array(items)) => items
            .iter()
            .filter_map(Value::as_str)
            .map(ToOwned::to_owned)
            .collect(),
        Some(Value::String(single)) if !single.is_empty() => vec![single.clone()],
        _ => Vec::new(),
    }
}

async fn verify_live_wintun(
    engine: &mut Engine,
    scratch_dir: &Path,
    expected_mixed_port: u16,
    controller_port: u16,
    secret: &str,
    device: &str,
) -> Result<String, String> {
    let status = engine.dispatch("status", json!({})).await?;
    if status["running"] != true || status["tun"] != true || status["systemProxy"] != false {
        return Err(format!("Unexpected live Engine status during TUN smoke: {status}"));
    }
    if status["mixedPort"].as_u64() != Some(u64::from(expected_mixed_port)) {
        return Err(format!(
            "Expected mixedPort={expected_mixed_port}, got {}",
            status["mixedPort"]
        ));
    }

    let proxies = engine.dispatch("proxies", json!({})).await?;
    if !proxies["proxies"]["Smoke Group"].is_object() {
        return Err(format!("Expected synthetic 'Smoke Group' in live /proxies response: {proxies}"));
    }

    // Mihomo opens its controller before Wintun finishes creating the adapter.
    let deadline = Instant::now() + Duration::from_secs(15);
    let configs = loop {
        let configs = fetch_live_controller_configs(controller_port, secret).await?;
        if configs["tun"]["enable"] == true || Instant::now() >= deadline {
            break configs;
        }
        tokio::time::sleep(Duration::from_millis(250)).await;
    };
    let tun_cfg = configs
        .get("tun")
        .filter(|v| v.is_object())
        .ok_or_else(|| format!("Live Mihomo /configs is missing 'tun' object: {configs}"))?;
    if tun_cfg["enable"] != true {
        return Err(format!("Live Mihomo /configs reported tun.enable != true: {tun_cfg}"));
    }
    if tun_cfg["device"].as_str() != Some(device) {
        return Err(format!(
            "Live Mihomo /configs reported unexpected tun.device (expected '{device}'): {tun_cfg}"
        ));
    }
    if tun_cfg["auto-route"] != false {
        return Err(format!("Live Mihomo /configs enabled auto-route unexpectedly: {tun_cfg}"));
    }
    if tun_cfg["auto-detect-interface"] != false {
        return Err(format!(
            "Live Mihomo /configs enabled auto-detect-interface unexpectedly: {tun_cfg}"
        ));
    }
    if tun_cfg.get("auto-redirect") == Some(&Value::Bool(true)) {
        return Err(format!("Live Mihomo /configs enabled auto-redirect unexpectedly: {tun_cfg}"));
    }
    let hijack_non_empty = match tun_cfg.get("dns-hijack") {
        None | Some(Value::Null) => false,
        Some(Value::Array(items)) => !items.is_empty(),
        Some(_) => true,
    };
    if hijack_non_empty {
        return Err(format!("Live Mihomo /configs has non-empty dns-hijack: {tun_cfg}"));
    }

    let adapter = wait_for_wintun_adapter(scratch_dir, device)?;
    if adapter.get("found").and_then(Value::as_bool) != Some(true) {
        return Err(format!(
            "Wintun adapter '{device}' was not created within {ADAPTER_POLL_SECONDS}s \
             (likely runner Wintun driver/virtualization limitation). Visible adapters: {}",
            adapter["adapters"]
        ));
    }

    let description = adapter["description"].as_str().unwrap_or("");
    let driver_description = description.to_ascii_lowercase();
    // Mihomo's pinned Windows build gives the Wintun device a branded description.
    if driver_description != "meta tunnel"
        && !driver_description.contains("wintun")
        && !driver_description.contains("sing-tun")
    {
        return Err(format!(
            "Created adapter '{device}' does not report a Wintun driver description: {adapter}"
        ));
    }
    let adapter_status = adapter["status"].as_str().unwrap_or("");
    if adapter_status.eq_ignore_ascii_case("Disabled")
        || adapter_status.eq_ignore_ascii_case("Not Present")
    {
        return Err(format!("Wintun adapter '{device}' is not active: {adapter}"));
    }

    let default_routes = default_routes_from_probe(&adapter);
    if !default_routes.is_empty() {
        return Err(format!(
            "Wintun adapter '{device}' unexpectedly received default/split-default routes: {default_routes:?}"
        ));
    }

    Ok(format!(
        "device={} description='{}' status={} ifIndex={}",
        adapter["name"].as_str().unwrap_or(device),
        description,
        adapter_status,
        adapter["ifIndex"]
    ))
}

#[tokio::test]
#[ignore = "opt-in live Windows Wintun smoke check on disposable GitHub runner"]
async fn windows_wintun_smoke() {
    require_disposable_windows_ci_env().expect("Wintun smoke runner guard");

    let temp_dir = IsolatedSmokeDir::new().expect("create isolated temp dir");
    let data_dir = temp_dir.path().join("data");
    let scratch_dir = temp_dir.path().join("probe");
    fs::create_dir_all(&data_dir).expect("create isolated data dir");
    fs::create_dir_all(&scratch_dir).expect("create probe scratch dir");

    let resources_dir = resolve_resources_dir();
    let device = format!(
        "NexoraSmoke-{}",
        random_hex(4).expect("generate unique Wintun device suffix")
    );

    // 1. Construct production elevated TUN session (verifies pinned mihomo.exe + wintun.dll SHA-256).
    let mut engine = Engine::new_tun_session(data_dir.clone(), resources_dir.clone())
        .expect("Engine::new_tun_session with pinned bundled runtime assets");

    let initial = engine.dispatch("status", json!({})).await.expect("initial status");
    assert_eq!(initial["running"], false);
    assert_eq!(initial["systemProxy"], false);
    assert_eq!(initial["tun"], false);
    assert!(
        engine
            .dispatch("setProxy", json!({ "enabled": true }))
            .await
            .is_err(),
        "elevated TUN session must reject WinINet system proxy"
    );

    // 2. Import synthetic DIRECT-only profile and enable TUN (exercises real elevation + mutex checks).
    engine
        .dispatch(
            "importProfile",
            json!({ "name": "CI Wintun Smoke", "yaml": SYNTHETIC_TUN_YAML }),
        )
        .await
        .expect("import synthetic DIRECT-only profile");
    let tun_on = engine
        .dispatch("setTun", json!({ "enabled": true }))
        .await
        .expect("enable TUN in elevated session");
    assert_eq!(tun_on["tun"], true);

    // 3. Stage verified pinned sidecar + wintun.dll and derive config in isolated runtime dir.
    let runtime_dir = data_dir.join("runtime");
    let binary = engine
        .prepare_sidecar_and_assets(&runtime_dir, true)
        .expect("stage verified mihomo.exe and wintun.dll");
    verify_sha256(
        &runtime_dir.join("wintun.dll"),
        PINNED_WINTUN_SHA256,
        "Staged wintun.dll",
    )
    .expect("staged wintun.dll matches pinned SHA-256");

    let derived = prepare_runtime_config(&DeriveRequest {
        source_yaml: SYNTHETIC_TUN_YAML,
        runtime_dir: &runtime_dir,
        mode: "rule",
        custom_rules: &[],
        tun: true,
        preferred_mixed_port: None,
    })
    .expect("derive privileged TUN config");
    rewrite_tun_for_non_routing_smoke(&derived.config_path, &device)
        .expect("apply non-routing Wintun smoke override");

    let log_path = runtime_dir.join(format!("mihomo-{}.log", derived.controller_port));

    // 4. Launch bundled Mihomo under production Job Object supervision and authenticated health check.
    let core = match launch(&binary, &derived, |c| engine.sys.supervise(c)).await {
        Ok(core) => core,
        Err(err) => {
            let log_tail = read_sanitized_log_tail(&log_path, &derived.secret);
            panic!(
                "Live Wintun launch failed for device '{device}' (possible runner Wintun/driver limitation): {err}\nMihomo log tail: {log_tail}"
            );
        }
    };
    engine.core = Some(core);
    engine.running_tun = true;

    // 5. Verify live TUN status, controller config, and actual Wintun adapter creation without default routes.
    let verify_res = verify_live_wintun(
        &mut engine,
        &scratch_dir,
        derived.mixed_port,
        derived.controller_port,
        &derived.secret,
        &device,
    )
    .await;
    let log_tail = if verify_res.is_err() {
        Some(read_sanitized_log_tail(&log_path, &derived.secret))
    } else {
        None
    };

    // 6. Always stop core and verify Wintun adapter cleanup before reporting any failure.
    let stop_res = engine.shutdown().await;
    let post_stop_status = engine.dispatch("status", json!({})).await;
    let cleanup_res = wait_for_wintun_adapter_cleanup(&scratch_dir, &device);

    if let Err(err) = verify_res {
        panic!(
            "Live Wintun verification failed: {err}\nMihomo log tail: {}\nShutdown result: {stop_res:?}\nAdapter cleanup result: {cleanup_res:?}",
            log_tail.unwrap_or_default()
        );
    }
    stop_res.expect("stop running Wintun Mihomo core");
    let post_stop = post_stop_status.expect("post-stop status");
    assert_eq!(post_stop["running"], false);
    assert_eq!(post_stop["systemProxy"], false);

    match cleanup_res {
        Ok(true) => {}
        Ok(false) => panic!(
            "Wintun adapter '{device}' was still present {ADAPTER_POLL_SECONDS}s after stopping Mihomo."
        ),
        Err(err) => panic!("Failed checking Wintun adapter cleanup for '{device}': {err}"),
    }

    println!(
        "Wintun smoke passed: {} (auto-route=false, cleaned=true)",
        verify_res.unwrap()
    );
}
