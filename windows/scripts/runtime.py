"""Prepare and verify pinned Windows x64 runtime assets for Tauri packaging.

Bundled runtime payload:
- Mihomo v1.19.34 (amd64-compatible Windows binary + GPL-3.0 license/source)
- Wintun 0.14.1 (amd64 DLL + license) for optional elevated TUN mode
- geoip.metadb (Loyalsoldier/geoip 202612030025 Country.mmdb, ~7.3 MiB raw /
  ~2.0 MiB LZMA, CC-BY-SA-4.0) staged under Mihomo's default MMDB filename;
  Mihomo auto-detects the MaxMind Country DB format for all ISO countries +
  CN/private/cloud GEOIP rules offline
- geosite.dat (v2fly/domain-list-community 20261203122625 dlc.dat, ~2.3 MiB
  raw / ~322 KiB LZMA, MIT) for GEOSITE rules offline

Lightweight tradeoff:
GeoIP.dat (~16.8 MB, only used when a profile sets `geodata-mode: true`) and
ASN.mmdb (~9.1 MB, only used by `IP-ASN` rules and lacking long-retained
immutable upstream tags) are intentionally omitted from the installer (~25.9 MB
saved uncompressed). Mihomo downloads them on demand if a profile requires them.
"""
from __future__ import annotations

import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
from zipfile import ZipFile

ROOT = Path(__file__).resolve().parents[1]
TAURI_DIR = ROOT / "src-tauri"
DEST = TAURI_DIR / "runtime"
TAURI_CONF = TAURI_DIR / "tauri.conf.json"

MIHOMO_TAG = "v1.19.34"
MIHOMO_CORE = f"mihomo-windows-amd64-compatible-{MIHOMO_TAG}"
MIHOMO_REPO = "https://github.com/MetaCubeX/mihomo"
MIHOMO_ZIP_SHA256 = "cd6738d4648cc1a5f48049a1343b697ab510889d648f045c5c780fc1ab443a79"

WINTUN_VERSION = "0.14.1"
WINTUN_URL = f"https://www.wintun.net/builds/wintun-{WINTUN_VERSION}.zip"
WINTUN_ZIP_SHA256 = "07c256185d6ee3652e09fa55c0b673e2624b565e02c4b9091c79ca7d2f24ef51"

GEOIP_TAG = "202612030025"
GEOIP_REPO = "https://github.com/Loyalsoldier/geoip"

GEOSITE_TAG = "20261203122625"
GEOSITE_REPO = "https://github.com/v2fly/domain-list-community"

PINNED_SHA256: dict[str, str] = {
    "mihomo.exe": "5a0231811a80b27477ebdee15684b41946d01afbd2114534e9a4b256125ca147",
    "wintun.dll": "e5da8447dc2c320edc0fc52fa01885c103de8c118481f683643cacc3220dafce",
    "geoip.metadb": "4d6e48b9e08fc4e7c5caa7dcda5f12d56648e515dcfc9303954b27c28963dfd9",
    "geosite.dat": "4c99ad27d1fbcdcd70b7cc820bb66823ee568aea771fae2295d8ffca3be59aa5",
    "Mihomo-LICENSE.txt": "3972dc9744f6499f0f9b2dbf76696f2ae7ad8af9b23dde66d6af86c9dfb36986",
    "Wintun-LICENSE.txt": "183adac21e7d96c508c8fd34d394b7b6708bc81564ad1bad61ab66143a008cd2",
    "GeoIP-LICENSE.txt": "5e436ff8ffbb77d8607220e9bce20c8915d860010feeb6c1ebef5a85688e9b39",
    "GeoSite-LICENSE.txt": "b9d84a22870d3f21c91a4c6e410c9cc51d00902f5233ad0c84011479244bf7d2",
}

SOURCE_TEXTS: dict[str, str] = {
    "Mihomo-source.txt": f"Mihomo {MIHOMO_TAG}\n{MIHOMO_REPO}/tree/{MIHOMO_TAG}\n",
    "GeoIP-source.txt": f"Loyalsoldier/geoip {GEOIP_TAG} (Country.mmdb packaged as geoip.metadb)\n{GEOIP_REPO}/releases/tag/{GEOIP_TAG}\n",
    "GeoSite-source.txt": f"v2fly/domain-list-community {GEOSITE_TAG} (dlc.dat packaged as geosite.dat)\n{GEOSITE_REPO}/releases/tag/{GEOSITE_TAG}\n",
}

REQUIRED_FILES: tuple[str, ...] = (
    "mihomo.exe",
    "wintun.dll",
    "geoip.metadb",
    "geosite.dat",
    "Mihomo-LICENSE.txt",
    "Mihomo-source.txt",
    "Wintun-LICENSE.txt",
    "GeoIP-LICENSE.txt",
    "GeoIP-source.txt",
    "GeoSite-LICENSE.txt",
    "GeoSite-source.txt",
)


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def has_expected_hash(path: Path, digest: str) -> bool:
    return path.is_file() and sha256_file(path) == digest


def download(url: str, target: Path, digest: str | None = None) -> bytes:
    subprocess.run(
        [
            "curl",
            "--fail",
            "--location",
            "--silent",
            "--show-error",
            "--retry",
            "3",
            "--max-time",
            "240",
            "-o",
            str(target),
            url,
        ],
        check=True,
    )
    data = target.read_bytes()
    actual = sha256_bytes(data)
    if digest and actual != digest:
        raise ValueError(f"Checksum mismatch for {target.name}: expected {digest}, got {actual}")
    return data


def verify_pe_x64(path: Path) -> None:
    data = path.read_bytes()
    if len(data) < 0x100 or data[:2] != b"MZ":
        raise ValueError(f"{path.name} is not a valid Windows PE binary (missing MZ header)")
    pe_offset = struct.unpack_from("<I", data, 0x3C)[0]
    if pe_offset + 6 > len(data) or data[pe_offset : pe_offset + 4] != b"PE\x00\x00":
        raise ValueError(f"{path.name} is not a valid Windows PE binary (missing PE signature)")
    machine = struct.unpack_from("<H", data, pe_offset + 4)[0]
    if machine != 0x8664:
        raise ValueError(f"{path.name} has unexpected PE machine 0x{machine:04x}; expected x64 (0x8664)")


def verify_mmdb(path: Path) -> None:
    data = path.read_bytes()
    tail = data[-131072:]
    marker = b"\xab\xcd\xefMaxMind.com"
    idx = tail.rfind(marker)
    if idx < 0:
        raise ValueError(f"{path.name} is missing the MaxMind DB metadata marker")
    metadata = tail[idx + len(marker) :]
    if b"Country" not in metadata:
        raise ValueError(f"{path.name} metadata does not identify a Country MMDB database")


def _read_varint(buf: bytes, pos: int) -> tuple[int, int]:
    shift = 0
    value = 0
    while pos < len(buf):
        byte = buf[pos]
        pos += 1
        value |= (byte & 0x7F) << shift
        if not (byte & 0x80):
            return value, pos
        shift += 7
        if shift > 63:
            raise ValueError("Invalid protobuf varint")
    raise ValueError("Truncated protobuf varint")


def _parse_geosite_codes(data: bytes) -> set[str]:
    codes: set[str] = set()
    pos = 0
    end = len(data)
    while pos < end:
        tag, pos = _read_varint(data, pos)
        field_no, wire = tag >> 3, tag & 0x7
        if wire != 2:
            raise ValueError(f"Unexpected GeoSiteList wire type {wire}")
        length, pos = _read_varint(data, pos)
        entry_end = pos + length
        if entry_end > end:
            raise ValueError("Truncated GeoSiteList entry")
        if field_no == 1:
            sub = pos
            while sub < entry_end:
                sub_tag, sub = _read_varint(data, sub)
                sub_field, sub_wire = sub_tag >> 3, sub_tag & 0x7
                if sub_wire == 2:
                    sub_len, sub = _read_varint(data, sub)
                    if sub + sub_len > entry_end:
                        raise ValueError("Truncated GeoSite field")
                    if sub_field == 1:
                        codes.add(data[sub : sub + sub_len].decode("utf-8").upper())
                    sub += sub_len
                elif sub_wire == 0:
                    _, sub = _read_varint(data, sub)
                else:
                    raise ValueError(f"Unexpected GeoSite wire type {sub_wire}")
        pos = entry_end
    return codes


def verify_geosite(path: Path) -> None:
    codes = _parse_geosite_codes(path.read_bytes())
    required = {"CN", "PRIVATE", "GEOLOCATION-!CN", "CATEGORY-ADS-ALL"}
    missing = required - codes
    if missing or len(codes) < 100:
        raise ValueError(f"{path.name} failed GeoSite validation (count={len(codes)}, missing={sorted(missing)})")


def verify_tauri_packaging(conf_path: Path = TAURI_CONF) -> None:
    config = json.loads(conf_path.read_text(encoding="utf-8"))
    resources = config.get("bundle", {}).get("resources")
    if isinstance(resources, dict):
        packaged = set(resources.keys())
    elif isinstance(resources, list):
        packaged = set(resources)
    else:
        raise ValueError("tauri.conf.json bundle.resources is missing")
    missing = [f"runtime/{name}" for name in REQUIRED_FILES if f"runtime/{name}" not in packaged]
    if missing:
        raise ValueError(
            f"tauri.conf.json bundle.resources must explicitly package all runtime assets; missing: {missing}"
        )


def verify_dir(directory: Path = DEST, check_tauri_conf: bool = True) -> dict[str, int]:
    sizes: dict[str, int] = {}
    for name in REQUIRED_FILES:
        path = directory / name
        if not path.is_file():
            raise ValueError(f"Missing required runtime asset: {path}")
        if name in PINNED_SHA256:
            actual = sha256_file(path)
            expected = PINNED_SHA256[name]
            if actual != expected:
                raise ValueError(f"Checksum mismatch for {path}: expected {expected}, got {actual}")
        elif name in SOURCE_TEXTS:
            text = path.read_text(encoding="utf-8")
            if text != SOURCE_TEXTS[name]:
                raise ValueError(f"Unexpected provenance contents in {path}")
        sizes[name] = path.stat().st_size

    verify_pe_x64(directory / "mihomo.exe")
    verify_pe_x64(directory / "wintun.dll")
    verify_mmdb(directory / "geoip.metadb")
    verify_geosite(directory / "geosite.dat")

    if check_tauri_conf:
        verify_tauri_packaging()
    return sizes


def install(force: bool = False) -> None:
    DEST.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=DEST.parent) as directory:
        work = Path(directory)
        staged: list[str] = []

        if force or not has_expected_hash(DEST / "mihomo.exe", PINNED_SHA256["mihomo.exe"]):
            core_zip = download(
                f"{MIHOMO_REPO}/releases/download/{MIHOMO_TAG}/{MIHOMO_CORE}.zip",
                work / "core.zip",
                MIHOMO_ZIP_SHA256,
            )
            with ZipFile(io.BytesIO(core_zip)) as archive:
                executables = [entry for entry in archive.namelist() if entry.lower().endswith(".exe")]
                if len(executables) != 1:
                    raise ValueError("Unexpected core archive layout")
                raw = archive.read(executables[0])
                if sha256_bytes(raw) != PINNED_SHA256["mihomo.exe"]:
                    raise ValueError("Extracted mihomo.exe checksum mismatch")
                (work / "mihomo.exe").write_bytes(raw)
                staged.append("mihomo.exe")

        if force or not (
            has_expected_hash(DEST / "wintun.dll", PINNED_SHA256["wintun.dll"])
            and has_expected_hash(DEST / "Wintun-LICENSE.txt", PINNED_SHA256["Wintun-LICENSE.txt"])
        ):
            driver = download(WINTUN_URL, work / "driver.zip", WINTUN_ZIP_SHA256)
            with ZipFile(io.BytesIO(driver)) as archive:
                dll = archive.read("wintun/bin/amd64/wintun.dll")
                lic = archive.read("wintun/LICENSE.txt")
                if sha256_bytes(dll) != PINNED_SHA256["wintun.dll"]:
                    raise ValueError("Extracted wintun.dll checksum mismatch")
                if sha256_bytes(lic) != PINNED_SHA256["Wintun-LICENSE.txt"]:
                    raise ValueError("Extracted Wintun-LICENSE.txt checksum mismatch")
                (work / "wintun.dll").write_bytes(dll)
                (work / "Wintun-LICENSE.txt").write_bytes(lic)
                staged.extend(["wintun.dll", "Wintun-LICENSE.txt"])

        direct_downloads = (
            ("geoip.metadb", f"{GEOIP_REPO}/releases/download/{GEOIP_TAG}/Country.mmdb"),
            ("geosite.dat", f"{GEOSITE_REPO}/releases/download/{GEOSITE_TAG}/dlc.dat"),
            ("Mihomo-LICENSE.txt", f"https://raw.githubusercontent.com/MetaCubeX/mihomo/{MIHOMO_TAG}/LICENSE"),
            ("GeoIP-LICENSE.txt", f"https://raw.githubusercontent.com/Loyalsoldier/geoip/{GEOIP_TAG}/LICENSE"),
            (
                "GeoSite-LICENSE.txt",
                f"https://raw.githubusercontent.com/v2fly/domain-list-community/{GEOSITE_TAG}/LICENSE",
            ),
        )
        for name, url in direct_downloads:
            if force or not has_expected_hash(DEST / name, PINNED_SHA256[name]):
                download(url, work / name, PINNED_SHA256[name])
                staged.append(name)

        for name, content in SOURCE_TEXTS.items():
            target = DEST / name
            if force or not target.is_file() or target.read_text(encoding="utf-8") != content:
                (work / name).write_text(content, encoding="utf-8", newline="\n")
                staged.append(name)

        for name in staged:
            os.replace(work / name, DEST / name)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Prepare and verify Nexora Windows runtime assets.")
    parser.add_argument("--verify", action="store_true", help="Verify runtime assets without downloading.")
    parser.add_argument("--force", action="store_true", help="Redownload all pinned assets even if present.")
    parser.add_argument(
        "--dir",
        type=Path,
        default=DEST,
        help="Runtime directory to verify (defaults to windows/src-tauri/runtime).",
    )
    parser.add_argument(
        "--skip-tauri-conf",
        action="store_true",
        help="Skip checking tauri.conf.json (useful when verifying an installed directory).",
    )
    args = parser.parse_args(argv)

    if not args.verify:
        install(force=args.force)

    check_conf = not args.skip_tauri_conf and args.dir.resolve() == DEST.resolve()
    sizes = verify_dir(args.dir, check_tauri_conf=check_conf)
    total_mb = sum(sizes.values()) / (1024 * 1024)
    print(f"Verified {len(sizes)} runtime assets in {args.dir} ({total_mb:.2f} MiB uncompressed).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
