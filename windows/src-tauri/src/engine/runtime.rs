use std::ffi::OsString;
use std::fs::{self, File};
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

use sha2::{Digest, Sha256};

use crate::system::ChildGuard;

use super::api::{ControllerClient, ReadyOutcome};
use super::config::DerivedConfig;

pub const PINNED_MIHOMO_SHA256: &str =
    "5a0231811a80b27477ebdee15684b41946d01afbd2114534e9a4b256125ca147";
pub const PINNED_WINTUN_SHA256: &str =
    "e5da8447dc2c320edc0fc52fa01885c103de8c118481f683643cacc3220dafce";

const STARTUP_TIMEOUT: Duration = Duration::from_secs(10);
const POLL_INTERVAL: Duration = Duration::from_millis(60);
const OPTIONAL_GEO_FILES: &[(&str, &[&str])] = &[
    ("geoip.dat", &["geoip.dat", "GEOIP.dat"]),
    ("geosite.dat", &["geosite.dat", "GEOSITE.dat"]),
    ("geoip.metadb", &["geoip.metadb", "GEOIP.metadb"]),
    ("ASN.mmdb", &["ASN.mmdb"]),
];

pub struct RunningCore {
    child: Child,
    _guard: ChildGuard,
    pub controller: ControllerClient,
    pub mixed_port: u16,
    log_path: PathBuf,
}

impl RunningCore {
    pub fn is_alive(&mut self) -> bool {
        matches!(self.child.try_wait(), Ok(None))
    }

    pub fn stop(&mut self) {
        if self.is_alive() {
            let _ = self.child.kill();
        }
        let deadline = Instant::now() + Duration::from_secs(3);
        while Instant::now() < deadline {
            match self.child.try_wait() {
                Ok(Some(_)) | Err(_) => break,
                Ok(None) => std::thread::sleep(Duration::from_millis(25)),
            }
        }
        let _ = fs::remove_file(&self.log_path);
    }
}

impl Drop for RunningCore {
    fn drop(&mut self) {
        self.stop();
    }
}

fn is_reparse_or_symlink(meta: &fs::Metadata) -> bool {
    if meta.file_type().is_symlink() {
        return true;
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x0400;
        if meta.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT != 0 {
            return true;
        }
    }
    false
}

pub fn sha256_file(path: &Path) -> Result<String, String> {
    let meta = fs::symlink_metadata(path)
        .map_err(|e| format!("Failed to inspect {}: {e}", path.display()))?;
    if is_reparse_or_symlink(&meta) || !meta.file_type().is_file() {
        return Err(format!(
            "Refusing to trust non-regular or linked file: {}",
            path.display()
        ));
    }
    let mut file = File::open(path)
        .map_err(|e| format!("Failed to read {}: {e}", path.display()))?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    loop {
        let n = file
            .read(&mut buf)
            .map_err(|e| format!("Failed to hash {}: {e}", path.display()))?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    let digest = hasher.finalize();
    let mut hex = String::with_capacity(64);
    for b in digest {
        use std::fmt::Write;
        let _ = write!(&mut hex, "{b:02x}");
    }
    Ok(hex)
}

pub fn verify_sha256(path: &Path, expected_hex: &str, label: &str) -> Result<(), String> {
    let actual = sha256_file(path)?;
    if !actual.eq_ignore_ascii_case(expected_hex) {
        return Err(format!(
            "{label} failed SHA-256 verification (expected {expected_hex}, got {actual})."
        ));
    }
    Ok(())
}

pub fn verify_bundled_tun_assets(resources: &Path) -> Result<(PathBuf, PathBuf), String> {
    let runtime_res = resources.join("runtime");
    let mihomo = runtime_res.join("mihomo.exe");
    let wintun = runtime_res.join("wintun.dll");
    verify_sha256(&mihomo, PINNED_MIHOMO_SHA256, "Bundled mihomo.exe")?;
    verify_sha256(&wintun, PINNED_WINTUN_SHA256, "Bundled wintun.dll")?;
    Ok((mihomo, wintun))
}

pub fn resolve_sidecar(resources: &Path) -> Result<PathBuf, String> {
    #[cfg(windows)]
    let candidates = [
        resources.join("runtime").join("mihomo.exe"),
        resources.join("mihomo.exe"),
    ];
    #[cfg(not(windows))]
    let candidates = [
        resources.join("runtime").join("mihomo"),
        resources.join("mihomo"),
    ];

    for path in candidates {
        if path.is_file() {
            return Ok(path);
        }
    }
    Err("Mihomo runtime binary was not found under resources/runtime.".into())
}

pub fn stage_runtime_assets(
    resources: &Path,
    runtime_dir: &Path,
    tun: bool,
    expected_wintun_sha256: Option<&str>,
) -> Result<(), String> {
    fs::create_dir_all(runtime_dir)
        .map_err(|e| format!("Failed to create runtime directory: {e}"))?;
    if expected_wintun_sha256.is_some() {
        let dir_meta = fs::symlink_metadata(runtime_dir)
            .map_err(|e| format!("Failed to inspect runtime directory: {e}"))?;
        if is_reparse_or_symlink(&dir_meta) || !dir_meta.file_type().is_dir() {
            return Err("Runtime directory must not be a symlink or reparse point.".into());
        }
    }
    if tun {
        fs::create_dir_all(runtime_dir.join("providers"))
            .map_err(|e| format!("Failed to create runtime providers directory: {e}"))?;
    }

    let runtime_res = resources.join("runtime");
    let wintun_src = runtime_res.join("wintun.dll");
    let dest = runtime_dir.join("wintun.dll");
    if let Some(expected) = expected_wintun_sha256 {
        verify_sha256(&wintun_src, expected, "Bundled wintun.dll")?;
        let dest_ok = verify_sha256(&dest, expected, "Staged wintun.dll").is_ok();
        if !dest_ok {
            if fs::symlink_metadata(&dest).is_ok() {
                let _ = fs::remove_file(&dest);
            }
            fs::copy(&wintun_src, &dest)
                .map_err(|e| format!("Failed to stage verified wintun.dll: {e}"))?;
            verify_sha256(&dest, expected, "Staged wintun.dll")?;
        }
    } else if wintun_src.is_file() {
        let need_copy = match (fs::metadata(&wintun_src), fs::metadata(&dest)) {
            (Ok(src_m), Ok(dst_m)) => src_m.len() != dst_m.len(),
            _ => true,
        };
        if need_copy {
            fs::copy(&wintun_src, &dest)
                .map_err(|e| format!("Failed to stage wintun.dll: {e}"))?;
        }
    } else if tun && cfg!(windows) {
        return Err("TUN mode requires wintun.dll under resources/runtime.".into());
    }

    for &(dest_name, candidates) in OPTIONAL_GEO_FILES {
        for cand in candidates {
            let src = runtime_res.join(cand);
            if src.is_file() {
                let dst = runtime_dir.join(dest_name);
                let need_copy = match (fs::metadata(&src), fs::metadata(&dst)) {
                    (Ok(src_m), Ok(dst_m)) => src_m.len() != dst_m.len(),
                    _ => true,
                };
                if need_copy {
                    let _ = fs::copy(&src, &dst);
                }
                break;
            }
        }
    }
    Ok(())
}

fn build_mihomo_args(derived: &DerivedConfig) -> Vec<OsString> {
    vec![
        OsString::from("-d"),
        derived.runtime_dir.as_os_str().to_os_string(),
        OsString::from("-f"),
        derived.config_path.as_os_str().to_os_string(),
    ]
}

pub async fn launch<F>(
    binary: &Path,
    derived: &DerivedConfig,
    supervise_fn: F,
) -> Result<RunningCore, String>
where
    F: Fn(&Child) -> Result<ChildGuard, String>,
{
    let log_path = derived
        .runtime_dir
        .join(format!("mihomo-{}.log", derived.controller_port));
    let stdout_file = File::create(&log_path)
        .map_err(|e| format!("Failed to create Mihomo log file: {e}"))?;
    let stderr_file = stdout_file
        .try_clone()
        .map_err(|e| format!("Failed to open Mihomo error log: {e}"))?;

    let mut cmd = Command::new(binary);
    cmd.args(build_mihomo_args(derived))
        .current_dir(&derived.runtime_dir)
        .stdin(Stdio::null())
        .stdout(Stdio::from(stdout_file))
        .stderr(Stdio::from(stderr_file));

    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        cmd.creation_flags(CREATE_NO_WINDOW);
    }

    let mut child = cmd
        .spawn()
        .map_err(|e| format!("Failed to start Mihomo process: {e}"))?;

    let guard = match supervise_fn(&child) {
        Ok(g) => g,
        Err(err) => {
            let _ = child.kill();
            let _ = child.wait();
            return Err(err);
        }
    };

    let controller = ControllerClient::new(derived.controller_port, derived.secret.clone())?;
    let deadline = Instant::now() + STARTUP_TIMEOUT;

    loop {
        if let Ok(Some(status)) = child.try_wait() {
            drop(guard);
            let hint = read_last_log_line(&log_path, &derived.secret);
            return Err(match hint {
                Some(line) => format!("Mihomo exited during startup: {line}"),
                None => format!("Mihomo exited prematurely ({status})."),
            });
        }

        let last_err = match controller.verify_authenticated_ready().await {
            ReadyOutcome::Ready => {
                // Re-verify process did not exit right after responding.
                if let Ok(Some(status)) = child.try_wait() {
                    drop(guard);
                    return Err(format!("Mihomo exited after startup ({status})."));
                }
                return Ok(RunningCore {
                    child,
                    _guard: guard,
                    controller,
                    mixed_port: derived.mixed_port,
                    log_path,
                });
            }
            ReadyOutcome::Fatal(err) => {
                let _ = child.kill();
                let _ = child.wait();
                drop(guard);
                let _ = fs::remove_file(&log_path);
                return Err(err);
            }
            ReadyOutcome::Retry(err) => err,
        };

        if Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            drop(guard);
            let hint = read_last_log_line(&log_path, &derived.secret);
            return Err(match hint {
                Some(line) => format!("{last_err} ({line})"),
                None => format!("Timed out waiting for healthy authenticated Mihomo controller: {last_err}"),
            });
        }

        tokio::time::sleep(POLL_INTERVAL).await;
    }
}

fn read_last_log_line(path: &Path, secret: &str) -> Option<String> {
    let text = fs::read_to_string(path).ok()?;
    let line = text
        .lines()
        .rev()
        .map(str::trim)
        .find(|l| !l.is_empty())?;
    let sanitized = line.replace(secret, "[redacted]");
    let clipped: String = sanitized.chars().take(240).collect();
    Some(clipped)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn launch_args_use_default_mmdb_mode_without_forced_geodata_flag() {
        let derived = DerivedConfig {
            config_path: PathBuf::from("runtime/config.yaml"),
            runtime_dir: PathBuf::from("runtime"),
            mixed_port: 17890,
            controller_port: 19090,
            secret: "a".repeat(64),
        };
        let args = build_mihomo_args(&derived);
        assert!(
            !args.iter().any(|arg| arg == "-m"),
            "mihomo must not be forced into geodata-mode via -m: {args:?}"
        );
        assert_eq!(
            args,
            vec![
                OsString::from("-d"),
                OsString::from("runtime"),
                OsString::from("-f"),
                OsString::from("runtime/config.yaml"),
            ]
        );
    }
}
