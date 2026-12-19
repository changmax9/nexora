#!/usr/bin/env python3
"""Check Nexora bundle compatibility and bind a candidate DMG to its source tree."""

import argparse
import hashlib
import json
import os
import plistlib
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BUNDLE_ID = "com.maxchang.Nexora"
HELPER_ID = BUNDLE_ID + ".TUNHelper"
CORE_ID = BUNDLE_ID + ".mihomo"
ASSETS = {"geoip.dat", "geoip.metadb", "geosite.dat", "ASN.mmdb"}
ACTIONS = {"ConnectNexoraIntent", "DisconnectNexoraIntent", "EnableNexoraTUNIntent",
           "DisableNexoraTUNIntent", "SelectNexoraProxyNodeIntent"}
SOURCE_PATHS = ["Sources", "Assets", "Package.swift", "Package.resolved", "script/build_and_run.sh",
                "script/build_patched_mihomo.sh", "script/patches", "script/extract_app_intents.py",
                "script/package_release.sh", "script/verify_bundle.py", "script/sign_release_assets.sh"]


def require(condition, message):
    if not condition:
        raise ValueError(message)


def command(*args):
    return subprocess.check_output(args, cwd=ROOT, stderr=subprocess.STDOUT).decode().strip()


def sha256(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def sources():
    # Include modified and new Swift files, not just the checked-out commit.
    paths = subprocess.check_output(["git", "ls-files", "-z", "--cached", "--others",
                                     "--exclude-standard", "--", *SOURCE_PATHS], cwd=ROOT)
    digest = hashlib.sha256()
    for name in sorted(set(paths.split(b"\0")) - {b""}):
        path = ROOT / os.fsdecode(name)
        if path.is_file():
            digest.update(name + b"\0" + sha256(path).encode() + b"\n")
    recipe = (ROOT / "script/build_patched_mihomo.sh").read_text()
    return {
        "commit": command("git", "rev-parse", "HEAD"),
        "modifiedInputs": bool(command("git", "status", "--porcelain", "--", *SOURCE_PATHS)),
        "sourceSHA256": digest.hexdigest(),
        "packageResolvedSHA256": sha256(ROOT / "Package.resolved"),
        "coreRecipeCommit": re.search(r"^commit=([a-f0-9]{40})$", recipe, re.M)[1],
        "corePatchSHA256": sha256(ROOT / "script/patches/mihomo-v1.19.35-security.patch"),
    }


def write_json(path, value):
    path.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n")


def signature(path, identifier):
    details = command("/usr/bin/codesign", "-d", "--verbose=2", str(path))
    require("Identifier=" + identifier in details.splitlines(), f"Wrong signing identifier for {path.name}")


def bundle(app, version, build, release):
    contents = app / "Contents"
    resources = contents / "Resources"
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    for key, expected in {
        "CFBundleIdentifier": BUNDLE_ID, "CFBundleExecutable": "Nexora",
        "CFBundleShortVersionString": version, "CFBundleVersion": build, "LSMinimumSystemVersion": "15.0",
        "SUPublicEDKey": "nNIrqbotaDGgjLrL4Rhx42PoCFiqj04ktB+FidHXvF8=",
        "SUFeedURL": "https://github.com/changmax9/nexora/releases/latest/download/appcast.xml",
    }.items():
        require(info.get(key) == expected, f"Unexpected {key}")
    require(not release or info["SUEnableAutomaticChecks"] is True, "Release has automatic checks disabled")
    require(info.get("SUAllowsAutomaticUpdates") is True, "Automatic updates are disabled in Info.plist")
    require(not release or info.get("SUAutomaticallyUpdate") is True, "Release has automatic background updates disabled")
    stamp = json.loads((resources / "NexoraBuild.json").read_text())
    require(stamp == sources(), "Candidate source commit, build inputs or dependencies differ")
    require(not release or not stamp["modifiedInputs"], "Release has uncommitted build inputs")
    launch = plistlib.loads((contents / "Library/LaunchDaemons" / (HELPER_ID + ".plist")).read_bytes())
    require(launch["Label"] == HELPER_ID and launch["MachServices"].get(HELPER_ID) is True
            and launch["BundleProgram"] == "Contents/MacOS/NexoraTUNHelper"
            and launch["AssociatedBundleIdentifiers"] == [BUNDLE_ID], "TUN helper registration changed")
    metadata = resources / "Metadata.appintents"
    actions = json.loads((metadata / "extract.actionsdata").read_text())
    require(ACTIONS <= set(actions["actions"]) and actions["autoShortcuts"], "Missing App Intents")
    files = [contents / "MacOS/Nexora", contents / "MacOS/NexoraTUNHelper", resources / "mihomo",
             contents / "Frameworks/Sparkle.framework/Versions/B/Sparkle"]
    for binary in files:
        require(binary.is_file() and os.access(binary, os.X_OK) and not binary.is_symlink(),
                f"Missing executable {binary.name}")
    geo = resources / "GeoData"
    require({f.name for f in geo.iterdir()} == ASSETS, "Unexpected GeoData contents")
    files += [geo / name for name in sorted(ASSETS)]
    files += [resources / "Assets.car", resources / "NexoraIcon.icns", metadata / "root.ssu.yaml",
              metadata / "extract.actionsdata"]
    for lang in ("en", "zh-Hans"):
        files += [resources / f"{lang}.lproj" / name for name in ("AppShortcuts.strings", "nlu.appintents/nlu.lzfse")]
    for file in files:
        require(file.is_file() and not file.is_symlink() and file.stat().st_size > 0,
                f"Missing or empty resource {file.name}")
    command("/usr/bin/codesign", "--verify", "--deep", "--strict", str(app))
    signature(app, BUNDLE_ID)
    signature(files[1], HELPER_ID)
    signature(files[2], CORE_ID)
    return {
        "schema": 1, "version": version, "build": build, "source": stamp,
        "automaticChecks": info["SUEnableAutomaticChecks"],
        "bundleFilesSHA256": {str(file.relative_to(contents)): sha256(file) for file in files}
    }


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--stamp", type=Path)
    parser.add_argument("--app", type=Path)
    parser.add_argument("--version")
    parser.add_argument("--build")
    parser.add_argument("--dmg", type=Path)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--write-manifest", type=Path)
    group.add_argument("--verify-manifest", type=Path)
    parser.add_argument("--release", action="store_true")
    args = parser.parse_args()
    if args.stamp:
        write_json(args.stamp, sources())
        return
    require(args.app and args.version and args.build, "Provide the expected app, version and build")
    manifest = bundle(args.app.resolve(), args.version, args.build, args.release)
    if args.write_manifest or args.verify_manifest:
        require(args.dmg and args.dmg.is_file(), "Missing candidate DMG")
        manifest["dmgSHA256"] = sha256(args.dmg)
        if args.write_manifest:
            write_json(args.write_manifest, manifest)
        else:
            require(manifest == json.loads(args.verify_manifest.read_text()),
                    "DMG, source or bundle digest differs from the candidate manifest")
    print(f"Verified Nexora {args.version} ({args.build}), helper, Sparkle, Mihomo, GeoData and shortcuts")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        sys.exit(f"Bundle check failed: {error}")
