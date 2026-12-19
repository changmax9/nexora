#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

python3 - "$ROOT_DIR" "$TMP_DIR" <<'PY'
import http.server
import json
import subprocess
import sys
import threading
from pathlib import Path

root = Path(sys.argv[1])
tmp = Path(sys.argv[2])
token = "offline-test-token-xyz"
seen_auth = []

sample = {
    "range": {"days": 7, "since": "2026-12-13", "until": "2026-12-19"},
    "totals": {"telemetryPings": 12, "tunEnabledPings": 9, "appcastHits": 30, "announcementHits": 18},
    "byVersion": [{"appVersion": "1.3.0", "pings": 10}, {"appVersion": "1.2.2", "pings": 2}],
    "byOSMajor": [{"osMajor": "26", "pings": 8}, {"osMajor": "15", "pings": 4}],
    "byArch": [{"arch": "arm64", "pings": 11}, {"arch": "x86_64", "pings": 1}],
    "byDay": [{
        "day": "2026-12-19",
        "pings": 12,
        "tunEnabledPings": 9,
        "appcastHits": 30,
        "announcementHits": 18,
        "versions": {"1.3.0": 10, "1.2.2": 2},
    }],
}


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        auth = self.headers.get("Authorization")
        seen_auth.append(auth)
        if auth != f"Bearer {token}":
            self.send_response(401)
            self.end_headers()
            return
        body = json.dumps(sample).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
port = server.server_address[1]
thread = threading.Thread(target=server.serve_forever, daemon=True)
thread.start()

try:
    cfg = tmp / "stats.json"
    cfg.write_text(json.dumps({"url": f"http://127.0.0.1:{port}", "token": token}))

    # 1. Human-readable dashboard
    res = subprocess.run(
        [sys.executable, str(root / "script/stats.py"), "--config", str(cfg), "--days", "7"],
        capture_output=True, text=True, check=True,
    )
    assert "Daily active pings : 12" in res.stdout, res.stdout
    assert "TUN mode share     : 9/12 (75.0%)" in res.stdout, res.stdout
    assert "1.3.0" in res.stdout and "1.2.2" in res.stdout, res.stdout
    assert token not in res.stdout and token not in res.stderr

    # 2. JSON output mode
    res_json = subprocess.run(
        [sys.executable, str(root / "script/stats.py"), "--config", str(cfg), "--json"],
        capture_output=True, text=True, check=True,
    )
    parsed = json.loads(res_json.stdout)
    assert parsed["totals"]["telemetryPings"] == 12

    # 3. Invalid days rejected before network call
    res_bad = subprocess.run(
        [sys.executable, str(root / "script/stats.py"), "--config", str(cfg), "--days", "120"],
        capture_output=True, text=True,
    )
    assert res_bad.returncode != 0
finally:
    server.shutdown()

print("Stats CLI: all 3 offline regression cases passed.")
PY
