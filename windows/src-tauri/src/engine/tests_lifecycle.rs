use std::io::{Read, Write};
use std::net::TcpListener;
use std::path::Path;
use std::process::Child;
use std::sync::{Arc, Mutex};

use serde_json::json;

use super::super::api::ControllerClient;
use super::super::{Engine, SystemOps};
use super::{TempDir, SAMPLE_YAML};
use crate::system::{supervise, ChildGuard};

#[derive(Default)]
struct MockSysState {
    elevated: bool,
    proxy_port: Option<u16>,
    fail_restore: bool,
    fail_enable: bool,
    recover_calls: usize,
}

#[derive(Clone)]
struct MockSys(Arc<Mutex<MockSysState>>);

impl MockSys {
    fn new(elevated: bool) -> Self {
        Self(Arc::new(Mutex::new(MockSysState {
            elevated,
            ..Default::default()
        })))
    }
}

impl SystemOps for MockSys {
    fn recover_proxy(&self, _data: &Path) -> Result<(), String> {
        let mut s = self.0.lock().unwrap();
        s.recover_calls += 1;
        if s.fail_restore {
            return Err("simulated restore failure".into());
        }
        s.proxy_port = None;
        Ok(())
    }

    fn set_proxy(&self, _data: &Path, port: Option<u16>) -> Result<(), String> {
        let mut s = self.0.lock().unwrap();
        match port {
            Some(p) => {
                if s.fail_enable {
                    return Err("simulated proxy enable failure".into());
                }
                s.proxy_port = Some(p);
                Ok(())
            }
            None => {
                if s.fail_restore {
                    return Err("simulated proxy restore failure".into());
                }
                s.proxy_port = None;
                Ok(())
            }
        }
    }

    fn proxy_owned(&self, _data: &Path) -> Result<bool, String> {
        Ok(self.0.lock().unwrap().proxy_port.is_some())
    }

    fn tun_authorized(&self) -> bool {
        self.0.lock().unwrap().elevated
    }

    fn verify_tun_core(&self, _binary: &Path) -> Result<(), String> {
        Ok(())
    }

    fn expected_wintun_sha256(&self) -> Option<&'static str> {
        None
    }

    fn supervise(&self, child: &Child) -> Result<ChildGuard, String> {
        supervise(child)
    }
}

#[tokio::test]
async fn ipc_status_profiles_rules_and_tun_elevation_guard() {
    let data = TempDir::new("ipc-data");
    let res = TempDir::new("ipc-res");
    let sys = MockSys::new(false);
    let mut engine = Engine::with_system(
        data.path().to_path_buf(),
        res.path().to_path_buf(),
        Box::new(sys.clone()),
    )
    .expect("create engine");

    let st = engine.dispatch("status", json!({})).await.unwrap();
    assert_eq!(st["running"], false);
    assert_eq!(st["systemProxy"], false);
    assert_eq!(st["tun"], false);
    assert!(st["mixedPort"].is_null());
    assert_eq!(st["mode"], "rule");
    assert_eq!(st["profiles"].as_array().unwrap().len(), 0);
    assert_eq!(st["rules"].as_array().unwrap().len(), 0);

    // Import, rename, setRules, setMode
    let st = engine
        .dispatch("importProfile", json!({ "name": "CI local fixture", "yaml": SAMPLE_YAML }))
        .await
        .unwrap();
    let id = st["profiles"][0]["id"].as_str().unwrap().to_owned();
    assert_eq!(st["profiles"][0]["active"], true);
    assert_eq!(st["profiles"][0]["remote"], false);

    let st = engine
        .dispatch("renameProfile", json!({ "id": id, "name": "Renamed" }))
        .await
        .unwrap();
    assert_eq!(st["profiles"][0]["name"], "Renamed");

    let st = engine
        .dispatch("setRules", json!({ "rules": ["DOMAIN-SUFFIX,example.test,DIRECT"] }))
        .await
        .unwrap();
    assert_eq!(st["rules"], json!(["DOMAIN-SUFFIX,example.test,DIRECT"]));

    let st = engine
        .dispatch("setMode", json!({ "mode": "DIRECT" }))
        .await
        .unwrap();
    assert_eq!(st["mode"], "direct");

    // Non-elevated TUN must fail; proxy while stopped must fail.
    assert!(engine.dispatch("setTun", json!({ "enabled": true })).await.is_err());
    assert_eq!(engine.dispatch("status", json!({})).await.unwrap()["tun"], false);
    assert!(engine.dispatch("setProxy", json!({ "enabled": true })).await.is_err());

    // Elevated TUN succeeds.
    sys.0.lock().unwrap().elevated = true;
    let st = engine.dispatch("setTun", json!({ "enabled": true })).await.unwrap();
    assert_eq!(st["tun"], true);

    let st = engine.dispatch("removeProfile", json!({ "id": id })).await.unwrap();
    assert_eq!(st["profiles"].as_array().unwrap().len(), 0);
}

#[tokio::test]
async fn controller_client_rejects_unauthenticated_listener() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let server = std::thread::spawn(move || {
        // Respond 200 OK to BOTH requests (failing to enforce auth!).
        for _ in 0..2 {
            let (mut s, _) = listener.accept().unwrap();
            let mut buf = [0u8; 512];
            let _ = s.read(&mut buf);
            let body = r#"{"version":"v1.19.34"}"#;
            let resp = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            s.write_all(resp.as_bytes()).unwrap();
        }
    });
    let client = ControllerClient::new(port, "s".repeat(64)).unwrap();
    match client.verify_authenticated_ready().await {
        super::super::api::ReadyOutcome::Fatal(err) => {
            assert!(err.contains("authentication"), "unexpected error: {err}");
        }
        other => panic!("expected Fatal auth error, got {other:?}"),
    }
    server.join().unwrap();
}

#[cfg(not(windows))]
fn write_mock_mihomo(resources: &Path, enforce_auth: bool) {
    use std::os::unix::fs::PermissionsExt;
    let runtime_dir = resources.join("runtime");
    std::fs::create_dir_all(&runtime_dir).unwrap();
    let bin = runtime_dir.join("mihomo");
    let auth_flag = if enforce_auth { "True" } else { "False" };
    let script = format!(
        r#"#!/usr/bin/env python3
import http.server, json, re, sys, urllib.parse

cfg_path = None
for i, arg in enumerate(sys.argv[1:]):
    if arg == "-f" and i + 2 <= len(sys.argv) - 1:
        cfg_path = sys.argv[i + 2]
text = open(cfg_path, encoding="utf-8").read()
ctrl = re.search(r"external-controller:\s*'?([^'\n]+)'?", text).group(1).strip()
sec_m = re.search(r"secret:\s*'?([^'\n]+)'?", text)
secret = sec_m.group(1).strip() if sec_m else ""
mode_m = re.search(r"(?m)^mode:\s*'?([^'\n]+)'?", text)
state = {{"mode": mode_m.group(1).strip() if mode_m else "rule", "selected": "DIRECT", "closed": []}}
host, port_s = ctrl.rsplit(":", 1)

class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args): pass
    def check_auth(self):
        if {auth_flag} and self.headers.get("Authorization") != f"Bearer {{secret}}":
            self.send_response(401)
            self.end_headers()
            self.wfile.write(b'{{"message":"Unauthorized"}}')
            return False
        return True
    def send_json(self, code, obj):
        data = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
    def do_GET(self):
        if not self.check_auth(): return
        p = urllib.parse.urlparse(self.path)
        if p.path == "/version":
            self.send_json(200, {{"version": "v1.19.34-mock"}})
        elif p.path == "/proxies":
            self.send_json(200, {{"proxies": {{"Smoke Group": {{"type": "Selector", "now": state["selected"], "all": ["DIRECT", "REJECT"]}}}}}})
        elif p.path.endswith("/delay"):
            self.send_json(200, {{"delay": 27}})
        elif p.path == "/connections":
            self.send_json(200, {{"downloadTotal": 10, "uploadTotal": 5, "connections": [{{"id": "conn-1"}}]}})
        else:
            self.send_json(404, {{"message": "not found"}})
    def do_PUT(self):
        if not self.check_auth(): return
        n = int(self.headers.get("Content-Length", "0"))
        body = json.loads(self.rfile.read(n) or b"{{}}")
        state["selected"] = body.get("name", state["selected"])
        self.send_response(204)
        self.end_headers()
    def do_PATCH(self):
        if not self.check_auth(): return
        n = int(self.headers.get("Content-Length", "0"))
        body = json.loads(self.rfile.read(n) or b"{{}}")
        if "mode" in body: state["mode"] = body["mode"]
        self.send_response(204)
        self.end_headers()
    def do_DELETE(self):
        if not self.check_auth(): return
        state["closed"].append(self.path)
        self.send_response(204)
        self.end_headers()

http.server.ThreadingHTTPServer((host, int(port_s)), H).serve_forever()
"#
    );
    std::fs::write(&bin, script).unwrap();
    let mut perms = std::fs::metadata(&bin).unwrap().permissions();
    perms.set_mode(0o755);
    std::fs::set_permissions(&bin, perms).unwrap();
}

#[cfg(not(windows))]
#[tokio::test]
async fn managed_lifecycle_ipc_and_retain_listener_on_failed_restore() {
    let data = TempDir::new("life-data");
    let res = TempDir::new("life-res");
    write_mock_mihomo(res.path(), true);
    let sys = MockSys::new(false);

    let mut engine = Engine::with_system(
        data.path().to_path_buf(),
        res.path().to_path_buf(),
        Box::new(sys.clone()),
    )
    .expect("engine new");

    let st = engine
        .dispatch("importProfile", json!({ "name": "Smoke", "yaml": SAMPLE_YAML }))
        .await
        .unwrap();
    let id = st["profiles"][0]["id"].as_str().unwrap().to_owned();
    let source_path = data.path().join("profiles").join(format!("{id}.yaml"));

    // Start & verify healthy authenticated launch.
    let st = engine.dispatch("start", json!({})).await.unwrap();
    assert_eq!(st["running"], true);
    let port = st["mixedPort"].as_u64().unwrap() as u16;
    assert_eq!(engine.proxy_port(), Some(port));

    // Source YAML remains untouched.
    assert_eq!(std::fs::read_to_string(&source_path).unwrap(), SAMPLE_YAML);

    // Controller IPC commands.
    let proxies = engine.dispatch("proxies", json!({})).await.unwrap();
    assert!(proxies["proxies"]["Smoke Group"].is_object());
    engine
        .dispatch("selectNode", json!({ "group": "Smoke Group", "name": "REJECT" }))
        .await
        .unwrap();
    let proxies = engine.dispatch("proxies", json!({})).await.unwrap();
    assert_eq!(proxies["proxies"]["Smoke Group"]["now"], "REJECT");
    let delay = engine.dispatch("delay", json!({ "name": "Smoke Group" })).await.unwrap();
    assert_eq!(delay["delay"], 27);
    let st = engine.dispatch("setMode", json!({ "mode": "direct" })).await.unwrap();
    assert_eq!(st["mode"], "direct");
    let conns = engine.dispatch("connections", json!({})).await.unwrap();
    assert_eq!(conns["connections"][0]["id"], "conn-1");
    engine.dispatch("closeConnection", json!({ "id": "conn-1" })).await.unwrap();

    // Enable system proxy.
    let st = engine.dispatch("setProxy", json!({ "enabled": true })).await.unwrap();
    assert_eq!(st["systemProxy"], true);
    assert_eq!(sys.0.lock().unwrap().proxy_port, Some(port));

    // Live setRules triggers blue-green reload and updates system proxy to active port.
    let st = engine
        .dispatch("setRules", json!({ "rules": ["DOMAIN-SUFFIX,reload.test,DIRECT"] }))
        .await
        .unwrap();
    assert_eq!(st["running"], true);
    assert_eq!(st["systemProxy"], true);
    let reloaded_port = engine.proxy_port().unwrap();
    assert_eq!(sys.0.lock().unwrap().proxy_port, Some(reloaded_port));

    // Simulate failed proxy restore: setProxy(false), stop, AND shutdown MUST retain listener!
    sys.0.lock().unwrap().fail_restore = true;
    assert!(engine.dispatch("setProxy", json!({ "enabled": false })).await.is_err());
    assert_eq!(engine.proxy_port(), Some(reloaded_port));

    assert!(engine.dispatch("stop", json!({})).await.is_err());
    let st = engine.dispatch("status", json!({})).await.unwrap();
    assert_eq!(st["running"], true, "listener must stay running after failed restore");
    assert_eq!(st["systemProxy"], true);
    assert!(engine.dispatch("proxies", json!({})).await.is_ok());

    assert!(engine.shutdown().await.is_err());
    assert_eq!(engine.proxy_port(), Some(reloaded_port));

    // Once restore works again, shutdown cleanly restores proxy and stops listener.
    sys.0.lock().unwrap().fail_restore = false;
    engine.shutdown().await.expect("clean shutdown");
    let st = engine.dispatch("status", json!({})).await.unwrap();
    assert_eq!(st["running"], false);
    assert_eq!(st["systemProxy"], false);
    assert!(engine.proxy_port().is_none());
    assert_eq!(sys.0.lock().unwrap().proxy_port, None);
    assert_eq!(sys.0.lock().unwrap().recover_calls, 1);
}

#[cfg(not(windows))]
#[tokio::test]
async fn start_rejects_unauthenticated_sidecar_and_supports_elevated_tun_staging() {
    // 1. Unauthenticated sidecar must fail healthy authenticated launch.
    let data = TempDir::new("rogue-data");
    let res = TempDir::new("rogue-res");
    write_mock_mihomo(res.path(), false);
    let sys = MockSys::new(false);
    let mut engine = Engine::with_system(
        data.path().to_path_buf(),
        res.path().to_path_buf(),
        Box::new(sys),
    )
    .unwrap();
    let smoke_yaml = "mixed-port: 17950\nmode: rule\nproxy-groups:\n  - name: Smoke Group\n    type: select\n    proxies: [DIRECT, REJECT]\nrules: [\"MATCH,DIRECT\"]\n";
    engine
        .dispatch("importProfile", json!({ "name": "CI local fixture", "yaml": smoke_yaml }))
        .await
        .unwrap();
    let err = engine.dispatch("start", json!({})).await.unwrap_err();
    assert!(err.contains("authentication"), "expected auth failure, got: {err}");
    assert!(engine.proxy_port().is_none());

    // 2. Elevated TUN launch with authenticated sidecar stages wintun.dll & restricted config.
    write_mock_mihomo(res.path(), true);
    std::fs::write(res.path().join("runtime").join("wintun.dll"), b"fake-wintun").unwrap();
    let sys_elev = MockSys::new(true);
    let mut elev_engine = Engine::with_system(
        data.path().to_path_buf(),
        res.path().to_path_buf(),
        Box::new(sys_elev),
    )
    .unwrap();
    elev_engine.dispatch("setTun", json!({ "enabled": true })).await.unwrap();
    let st = elev_engine.dispatch("start", json!({})).await.unwrap();
    assert_eq!(st["running"], true);
    assert_eq!(st["tun"], true);
    assert!(data.path().join("runtime").join("wintun.dll").is_file());
    let derived_text = std::fs::read_to_string(data.path().join("runtime").join("config.yaml")).unwrap();
    assert!(derived_text.contains("stack: gvisor"));
    assert!(derived_text.contains("allow-lan: false"));
    elev_engine.shutdown().await.unwrap();
}
