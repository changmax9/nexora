<p align="center">
  <img src="Assets/AppIcon.png" width="128" alt="Nexora icon">
</p>

<h1 align="center">Nexora</h1>

<p align="center">
  A lightweight, native macOS client powered by <a href="https://github.com/MetaCubeX/mihomo">Mihomo</a>.
</p>

Nexora is written in SwiftUI for macOS. It manages local Mihomo profiles,
proxy groups, routing overrides, connections, logs, system proxy settings, and
TUN state through Mihomo's controller API.

> Nexora is an independent community project and is not affiliated with
> MetaCubeX.

## Highlights

- Native macOS interface with responsive Liquid Glass controls
- Direct Mihomo process lifecycle and controller API integration
- Local YAML profile import, validation, selection, rename, and removal
- In-place updates for individual subscriptions or all saved subscriptions
- Rule, Global, and Direct outbound modes
- VLESS & Hysteria2 runtime optimization (XUDP, per-proxy TLS fingerprint, high-BDP QUIC windows, randomized port hopping, NAT keep-alive), Hysteria2 Brutal bandwidth presets, selectable core memory profiles (128/256 MiB), opt-in insecure Trojan toggle (off by default), and silent post-wake active-node pre-warming
- Per-profile routing overrides
- Proxy latency testing (all nodes or single node), latency sorting, and live traffic charts
- **Connections → By app** groups active connections by their source application. Expand an app to inspect hosts, rules and proxy chains. Totals follow the current search and update as connections open or close.
- Website diagnostics comparing direct access and the current Nexora route without disconnecting
- Wi-Fi network automation rules that switch outbound mode automatically per SSID
- Native macOS menu bar quick access and optional Dock icon hiding when closed
- Light, dark, and live system appearance modes
- English, Simplified Chinese, Traditional Chinese, Japanese, French, Russian,
  Spanish, and Portuguese interface support
- Signed automatic background updates powered by Sparkle (enabled by default; toggleable in Settings)
- Liquid Glass broadcast announcements ([docs/announcements.md](docs/announcements.md))
- No bundled subscriptions or sample profiles; optional anonymous daily version counts (app version, macOS major version, CPU architecture, and TUN state only — no IP, device ID, or proxy data; toggleable in Settings)

## Requirements

- macOS 15 or later
- Xcode 16 or a Swift 6 toolchain

## Build

Download the current Mihomo core and Geo data:

```bash
./script/bootstrap.sh
```

The bootstrap builds the Nexora security revision of Mihomo v1.19.35 from a pinned upstream commit, a checked-in patch and Go 1.27.5. Install Go with toolchain download support before building. To use a different release, set both
`MIHOMO_VERSION` and `MIHOMO_SHA256` to that release's tag and asset digest.

Build and launch the app:

```bash
./script/build_and_run.sh
```

Normal launches and staged app bundles use an optimized release build. Use
`./script/build_and_run.sh --debug` for a debug build in LLDB, or set
`BUILD_CONFIGURATION=debug` explicitly when needed.

The downloaded runtime files stay local and are excluded from Git.

## Test

```bash
swift test
```

## Publish an update

Build the community DMG locally with an Apple signing identity. This keeps the
app, Mihomo, and the TUN helper signed by the same team:

```bash
CODE_SIGN_IDENTITY="Apple Development: ..." ./script/package_release.sh 1.3.2 --community
```

Build from a clean commit. Stage the DMG, its matching
`Nexora-1.3.2.manifest.json`, and a source archive in a draft GitHub Release.
Point the tag at that commit. The manual Release workflow compares the mounted
app, DMG digest, build inputs, dependency lock, core patch and GeoData with
the manifest. It then signs the DMG with Sparkle's EdDSA key,
uploads the appcast, and publishes the release. Installed copies show an
**Update** capsule beside the macOS window controls when a newer release is
available.

The `SPARKLE_PRIVATE_KEY` repository secret must remain configured. GitHub also
adds source code archives to each release automatically. The version number
determines an increasing build number so Sparkle can recognize updates from
locally installed builds.
Application preferences stay in `~/Library/Preferences`, while profiles and runtime data
stay in `~/Library/Application Support/Nexora`. Replacing the app bundle
does not remove either location.

Community releases use Apple Development signing and are not notarized. macOS
requires the user to allow the app manually in Privacy & Security. TUN also
requires administrator approval in Login Items & Extensions. TUN has been
verified on the development Mac, but installation on another Mac is not yet
verified. Sparkle's EdDSA signature verifies that updates were produced with
the project's private key. See [TUN service](docs/tun-service.md) for details.

## Project layout

- `Sources/ClashGlass` — macOS application entry point and menu bar host
- `Sources/ClashGlassCore` — UI, state, Mihomo services, and repositories
- `Tests/ClashGlassTests` — unit and integration-oriented tests
- `script` — runtime bootstrap and local app bundle scripts

## License

Nexora is available under the MIT License. Mihomo and Geo data retain
their respective upstream licenses; see [NOTICE.md](NOTICE.md).
