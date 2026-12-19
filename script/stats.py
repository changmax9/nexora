#!/usr/bin/env python3
"""View Nexora anonymous daily version & platform adoption statistics."""

import argparse
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

DEFAULT_URL = "https://nexora-telemetry.dous-club-changmax9.workers.dev"
DEFAULT_CONFIG = Path.home() / ".config" / "nexora" / "stats.json"


def load_config(config_path: Path):
    if not config_path.is_file():
        return {}
    try:
        data = json.loads(config_path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except (OSError, json.JSONDecodeError) as exc:
        raise SystemExit(f"error: failed to read {config_path}: {exc}")


def bar(count: int, total: int, width: int = 20) -> str:
    if total <= 0 or count <= 0:
        return " " * width
    filled = max(1, round((count / total) * width))
    return "█" * min(width, filled) + "░" * max(0, width - filled)


def format_report(payload: dict) -> str:
    rng = payload.get("range", {})
    totals = payload.get("totals", {})
    pings = int(totals.get("telemetryPings", 0))
    tun = int(totals.get("tunEnabledPings", 0))
    appcast = int(totals.get("appcastHits", 0))
    announce = int(totals.get("announcementHits", 0))
    tun_pct = (tun / pings * 100.0) if pings > 0 else 0.0

    lines = [
        f"Nexora Anonymous Stats ({rng.get('since', '?')} .. {rng.get('until', '?')}, {rng.get('days', '?')}d)",
        "=" * 64,
        f"Daily active pings : {pings}",
        f"TUN mode share     : {tun}/{pings} ({tun_pct:.1f}%)",
        f"Update feed checks : {appcast}",
        f"Announcement checks: {announce}",
    ]

    def append_breakdown(title: str, rows: list, key: str):
        lines.append("")
        lines.append(title)
        if not rows:
            lines.append("  (no data yet)")
            return
        for row in rows:
            label = str(row.get(key, "?"))
            cnt = int(row.get("pings", 0))
            pct = (cnt / pings * 100.0) if pings > 0 else 0.0
            lines.append(f"  {label:<16} {bar(cnt, pings)} {cnt:>5} ({pct:5.1f}%)")

    append_breakdown("By App Version:", payload.get("byVersion", []), "appVersion")
    append_breakdown("By macOS Major:", payload.get("byOSMajor", []), "osMajor")
    append_breakdown("By Architecture:", payload.get("byArch", []), "arch")

    by_day = payload.get("byDay", [])
    lines.append("")
    lines.append("Daily Timeline:")
    if not by_day:
        lines.append("  (no data yet)")
    else:
        lines.append(f"  {'Date':<12} {'Pings':>6} {'TUN':>5} {'Appcast':>8} {'Announce':>9}  Versions")
        for row in by_day:
            versions = row.get("versions", {})
            ver_summary = ", ".join(
                f"{k}:{v}" for k, v in sorted(versions.items(), key=lambda kv: (-kv[1], kv[0]))
            )
            lines.append(
                f"  {row.get('day', '?'):<12} "
                f"{int(row.get('pings', 0)):>6} "
                f"{int(row.get('tunEnabledPings', 0)):>5} "
                f"{int(row.get('appcastHits', 0)):>8} "
                f"{int(row.get('announcementHits', 0)):>9}  "
                f"{ver_summary}"
            )
    return "\n".join(lines)


def main() -> int:
    parser = argparse.ArgumentParser(description="Fetch Nexora anonymous aggregate statistics.")
    parser.add_argument("--days", type=int, default=14, help="Number of UTC days to include (1-90, default 14).")
    parser.add_argument("--json", action="store_true", dest="as_json", help="Print raw JSON response.")
    parser.add_argument("--url", help="Override telemetry Worker base URL.")
    parser.add_argument("--config", type=Path, default=DEFAULT_CONFIG, help="Path to local stats config JSON.")
    args = parser.parse_args()

    if not 1 <= args.days <= 90:
        raise SystemExit("error: --days must be between 1 and 90")

    cfg = load_config(args.config)
    base_url = (args.url or os.environ.get("NEXORA_STATS_URL") or cfg.get("url") or DEFAULT_URL).rstrip("/")
    token = os.environ.get("NEXORA_STATS_TOKEN") or cfg.get("token")
    if not token:
        raise SystemExit(
            f"error: missing stats API token. Set NEXORA_STATS_TOKEN or save {{\"token\": \"...\"}} in {args.config}"
        )

    query = urllib.parse.urlencode({"days": args.days})
    endpoint = f"{base_url}/v1/stats?{query}"
    req = urllib.request.Request(
        endpoint,
        headers={
            "Authorization": f"Bearer {token}",
            "Accept": "application/json",
            "User-Agent": "Nexora-Stats-CLI",
        },
        method="GET",
    )
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            payload = json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        raise SystemExit(f"error: stats endpoint returned HTTP {exc.code}")
    except (urllib.error.URLError, OSError, json.JSONDecodeError) as exc:
        raise SystemExit(f"error: failed to fetch stats: {exc}")

    if args.as_json:
        print(json.dumps(payload, indent=2, ensure_ascii=False))
    else:
        print(format_report(payload))
    return 0


if __name__ == "__main__":
    sys.exit(main())
