# Nexora for Windows (x64)

Desktop Tauri v2 client for Mihomo on Windows x64 with WinINet system-proxy journaling/recovery, optional elevated Wintun TUN mode, and pinned offline Geo routing data.

## Requirements

- **Runtime**: Windows 10 or Windows 11 (x64) with Microsoft Edge WebView2 Runtime. The NSIS installer uses `installMode: "both"` (per-user or per-machine) and can still request a UAC elevation prompt even when selecting a current-user install; after installation, normal system-proxy usage runs without Administrator privileges, while Administrator privileges are required to enable TUN mode.
- **Native build**:
  - Windows x64 with Visual Studio C++ Build Tools (MSVC)
  - Rust stable (`x86_64-pc-windows-msvc`)
  - Node.js 22+ and npm
  - Python 3.10+ and `curl` (for `scripts/runtime.py`)
  - NSIS (`makensis`, used by Tauri's `nsis` bundler)

> **Cross-check note on macOS**: `cargo test` runs host unit tests (including proxy journaling, engine config/lifecycle, diagnostics, announcements, and Tauri security assertions), while compiling `x86_64-pc-windows-msvc` requires Windows MSVC CRT headers (`ring` C sources) and should be built on Windows or GitHub Actions.

## Runtime Assets & Lightweight Geo Tradeoff

`scripts/runtime.py` downloads, verifies exact SHA-256 digests and binary/format headers, and validates explicit packaging in `src-tauri/tauri.conf.json` for 11 assets in `src-tauri/runtime/` (68.43 MiB uncompressed):

| Asset | Pinned Upstream | Raw Size | LZMA Size | Purpose |
| --- | --- | ---: | ---: | --- |
| `mihomo.exe` | `MetaCubeX/mihomo` `v1.19.34` (`amd64-compatible`) | 58.36 MiB | 15.09 MiB | Proxy core & local controller |
| `wintun.dll` | `wintun` `0.14.1` (`amd64`) | 418 KiB | 155 KiB | Elevated TUN adapter library |
| `geoip.metadb` | `Loyalsoldier/geoip` `202612030025` (`Country.mmdb`) | 7.29 MiB | 1.99 MiB | Offline `GEOIP` rules (all ISO countries + CN/private/cloud; Mihomo auto-detects MaxMind Country format under `geoip.metadb`) |
| `geosite.dat` | `v2fly/domain-list-community` `20261203122625` (`dlc.dat`) | 2.32 MiB | 322 KiB | Offline `GEOSITE` rules |
| License & source notices (7 files) | Matched upstream tags (`GPL-3.0`, Wintun, `CC-BY-SA-4.0`, `MIT`) | 56 KiB | — | Redistribution compliance & provenance |

**Lightweight tradeoff**: Bundling `geoip.metadb` + `geosite.dat` adds **2.30 MiB LZMA** (9.61 MiB uncompressed) to the NSIS installer so standard `GEOIP` (default MMDB mode, without forcing `-m`) and `GEOSITE` rules work offline on first launch. `geoip.dat` (~16.0 MiB raw, only used when a profile sets `geodata-mode: true`) and `ASN.mmdb` (~8.7 MiB raw, only used for `IP-ASN` rules and lacking long-retained immutable upstream releases) are intentionally omitted (~24.6 MiB uncompressed saved); normal profiles with explicit Geo settings keep their configuration, while privileged TUN mode locks `geodata-mode: false` and `geo-auto-update: false` and strips `geox-url`/`geo-update-interval` overrides.

## Provider & TUN Limits

- **Immutable profiles**: Imported subscription files are stored as source profiles; runtime overrides are written to a derived config with controller bound exclusively to `127.0.0.1` and a per-launch random secret.
- **External controller / UI keys**: `external-controller-unix`, `external-controller-pipe`, `external-controller-tls`, and `external-ui*` directives are stripped from derived configs.
- **TUN elevation (`--tun-session`)**: Enabling TUN requires installing Nexora per-machine into `C:\Program Files\Nexora` (choose per-machine / all users in the NSIS installer). Because Nexora uses single-instance enforcement and hides to the system tray when the window is closed, **quit any running normal Nexora instance from the system tray (`Quit`) first**, then launch the installed `nexora-windows.exe` binary explicitly as Administrator with `--tun-session`:
  ```powershell
  & "$env:ProgramFiles\Nexora\nexora-windows.exe" --tun-session
  ```
  Before creating the Tauri app, `--tun-session` verifies Administrator elevation, resolves and validates protected app/working/WebView2 directories under `<ProgramFiles>\Nexora\tun-data`, clears `WEBVIEW2_*` environment overrides, and verifies pinned `mihomo.exe` and `wintun.dll` SHA-256 digests. Normal non-elevated launches reject TUN activation and keep standard system-proxy mode available.
- **Separate protected TUN config**: `--tun-session` keeps its own administrator-protected configuration, imported profiles, custom rules, and WebView2 state under `<ProgramFiles>\Nexora\tun-data` (`tun-data\app` and `tun-data\webview2`), completely separate from the per-user `%LOCALAPPDATA%` store used by normal launches. Profiles and rules must be imported or configured separately inside `--tun-session`.
- **TUN provider & Geo restrictions**:
  - `proxy-providers` and `rule-providers` with `type: file` (external local file paths) are rejected in TUN mode; use `inline` or `http` providers instead.
  - Provider `path` values must be relative (no absolute paths, drive prefixes, or `..` traversal) and are rewritten into isolated `providers/<uuid>.yaml` files under Nexora's app data directory.
  - External TLS certificate file paths are rejected in TUN mode; inline PEM certificates are required so elevated Mihomo does not read arbitrary local files.
  - Derived TUN configs force `geodata-mode: false` and `geo-auto-update: false` and strip profile `geo-update-interval` and `geox-url` overrides so elevated Mihomo uses the bundled offline Geo databases rather than downloading `geoip.dat` or fetching from profile-supplied URLs.
- **Security boundary**: `tauri.conf.json` disables `withGlobalTauri`, enforces a local-only CSP (`connect-src 'self' ipc: http://ipc.localhost`, no remote hosts, no `unsafe-eval`), and `capabilities/main.json` grants only `core:event:default` to the local `main` window.

## Native Verification (Windows x64)

Run from `windows/`:

```powershell
npm ci
python scripts/runtime.py
python scripts/runtime.py --verify
npm run tauri -- build --bundles nsis -- --locked
cargo test --locked --release --manifest-path src-tauri/Cargo.toml
```

### Disposable-Runner Desktop Smoke Test

`scripts/smoke.ps1` + `scripts/smoke.mjs` silently install the `installMode: "both"` NSIS bundle in per-user mode (`/S /CURRENTUSER /D=...`) into a temporary directory, verify every packaged runtime file via `runtime.py --verify`, test `mihomo.exe -t` offline with `geoip.metadb` + `geosite.dat`, drive the installed WebView2 UI over loopback CDP, verify `compare` + `cancelCompare`, inspect HKCU WinINet registry values **while active**, verify exact WinINet restoration and `mihomo.exe` exit on `stop`, and verify clean exit via `quit`.

Because this test mutates HKCU WinINet proxy settings, both scripts refuse to execute unless `GITHUB_ACTIONS=true` and `RUNNER_OS=Windows` (Win32). Never run them on a primary workstation or active VPN session.

## GitHub Actions & Installer Artifact

Workflow: [`.github/workflows/windows.yml`](../.github/workflows/windows.yml) (`Nexora Windows`, job `windows-x64` on `windows-2022`).

- Triggers on pushes/PRs touching `windows/**` or `.github/workflows/windows.yml`, or manually via **Actions → Nexora Windows → Run workflow** (`workflow_dispatch`).
- Runs `npm ci`, `scripts/runtime.py` + `--verify`, `npm run tauri -- build --bundles nsis -- --locked`, `cargo test --locked --release`, and `scripts/smoke.ps1`.
- Publishes the signed-layout NSIS installer artifact **`Nexora-Windows-x64`** (`windows/src-tauri/target/release/bundle/nsis/*-setup.exe`, 30-day retention) on the workflow run summary page.
