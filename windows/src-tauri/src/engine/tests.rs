use std::collections::HashMap;
use std::fs;
use std::io::{Read, Write};
use std::net::TcpListener;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use super::config::{derive_yaml, prepare_runtime_config, DeriveRequest};
use super::profiles::{infer_profile_name, ProfileStore};
use super::yaml::{collect_anchors, map_get, parse_yaml, ScalarStyle};

#[path = "tests_lifecycle.rs"]
mod lifecycle;
#[path = "tests_tun_smoke.rs"]
mod tun_smoke;

static DIR_SEQ: AtomicU64 = AtomicU64::new(0);

pub(super) struct TempDir(PathBuf);

impl TempDir {
    pub(super) fn new(label: &str) -> Self {
        let seq = DIR_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "nexora-win-engine-test-{label}-{}-{seq}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("create temp test dir");
        Self(dir)
    }

    pub(super) fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

const SAMPLE_YAML: &str = "\
# Fixture comment
mixed-port: 17890
port: 7891
socks-port: 7892
allow-lan: true
bind-address: '*'
external-controller: 0.0.0.0:9090
external-controller-unix: /tmp/evil.sock
external-ui: /tmp/ui
mode: rule
base-node: &node_defaults
  cipher: aes-256-gcm
  short-id: \"01234567\"
  password: '00123'
  flag-str: 'yes'
proxies:
  - <<: *node_defaults
    name: Fixture Alpha
    type: ss
    server: 198.51.100.10
    port: 443
proxy-groups:
  - name: Smoke Group
    type: select
    proxies: [Fixture Alpha, DIRECT, REJECT]
dns:
  enable: true
  listen: 0.0.0.0:1053
  nameserver-policy:
    'bad+.example.com,good.example.com': ['1.1.1.1']
    '+.keep.example.com': ['8.8.8.8']
    'geosite:cn': ['223.5.5.5']
rules:
  - MATCH,Smoke Group
";

#[test]
fn yaml_preserves_scalar_quoting_merges_and_loopback_derivation() {
    let doc = parse_yaml(SAMPLE_YAML).expect("parse sample yaml");
    let mut anchors = HashMap::new();
    collect_anchors(&doc, &mut anchors);
    let secret = "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2";
    let custom_rules = vec![
        "DOMAIN-SUFFIX,fixture.example,DIRECT".to_owned(),
        "DOMAIN,exact.example,Smoke Group".to_owned(),
    ];

    let out = derive_yaml(
        &doc,
        &anchors,
        18080,
        19090,
        Some(15353),
        secret,
        "direct",
        &custom_rules,
        false,
    )
    .expect("derive yaml");

    // Quoted scalars looking like octal/numbers/booleans must keep quotes.
    assert!(out.contains("\"01234567\""), "short-id lost double quotes:\n{out}");
    assert!(out.contains("'00123'"), "password lost single quotes:\n{out}");
    assert!(out.contains("'yes'"), "flag-str lost single quotes:\n{out}");
    // Merge anchor & alias preserved in non-TUN mode.
    assert!(out.contains("&node_defaults"), "anchor lost:\n{out}");
    assert!(out.contains("<<: *node_defaults"), "merge alias lost:\n{out}");
    // Loopback + auth secret + stripped unsafe controllers.
    let reparsed = parse_yaml(&out).expect("derived yaml must re-parse cleanly");
    let mut r_anchors = HashMap::new();
    collect_anchors(&reparsed, &mut r_anchors);
    assert_eq!(map_get(&reparsed, "mixed-port", &r_anchors).and_then(|n| n.as_i64()), Some(18080));
    assert_eq!(map_get(&reparsed, "port", &r_anchors).and_then(|n| n.as_i64()), Some(0));
    assert_eq!(map_get(&reparsed, "socks-port", &r_anchors).and_then(|n| n.as_i64()), Some(0));
    assert_eq!(map_get(&reparsed, "allow-lan", &r_anchors).and_then(|n| n.as_bool()), Some(false));
    assert_eq!(map_get(&reparsed, "bind-address", &r_anchors).and_then(|n| n.as_str()), Some("127.0.0.1"));
    assert_eq!(map_get(&reparsed, "external-controller", &r_anchors).and_then(|n| n.as_str()), Some("127.0.0.1:19090"));
    assert_eq!(map_get(&reparsed, "secret", &r_anchors).and_then(|n| n.as_str()), Some(secret));
    assert_eq!(map_get(&reparsed, "mode", &r_anchors).and_then(|n| n.as_str()), Some("direct"));
    assert!(map_get(&reparsed, "external-controller-unix", &r_anchors).is_none());
    assert!(map_get(&reparsed, "external-ui", &r_anchors).is_none());

    // Custom rules prepended before profile rules.
    let rules = map_get(&reparsed, "rules", &r_anchors)
        .and_then(|n| n.as_sequence())
        .expect("rules sequence");
    assert_eq!(rules.len(), 3);
    assert_eq!(rules[0].as_str(), Some("DOMAIN-SUFFIX,fixture.example,DIRECT"));
    assert_eq!(rules[1].as_str(), Some("DOMAIN,exact.example,Smoke Group"));
    assert_eq!(rules[2].as_str(), Some("MATCH,Smoke Group"));

    // Legacy DNS literal '+' domain removed while keeping good domain and bare '+.'.
    let dns = map_get(&reparsed, "dns", &r_anchors).expect("dns");
    assert_eq!(map_get(dns, "listen", &r_anchors).and_then(|n| n.as_str()), Some("127.0.0.1:15353"));
    let policy = map_get(dns, "nameserver-policy", &r_anchors).expect("nameserver-policy");
    assert!(map_get(policy, "good.example.com", &r_anchors).is_some());
    assert!(map_get(policy, "+.keep.example.com", &r_anchors).is_some());
    assert!(map_get(policy, "geosite:cn", &r_anchors).is_some());
    assert!(map_get(policy, "bad+.example.com,good.example.com", &r_anchors).is_none());
}

#[test]
fn privileged_tun_restrictions_expand_merges_and_reject_unsafe_inputs() {
    let secret = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    // Valid privileged profile with merge, inline PEM, HTTP provider, and extra tun fields.
    let good_yaml = "\
base: &base
  short-id: \"0042\"
  certificate: |
    -----BEGIN CERTIFICATE-----
    MIIBTEST
    -----END CERTIFICATE-----
proxies:
  - <<: *base
    name: NodeA
    type: ss
    server: 198.51.100.1
    port: 443
tls:
  certificate: /etc/secret.pem
listeners:
  - name: bad
    type: http
    port: 9999
proxy-providers:
  sub1:
    type: http
    url: https://example.invalid/sub.yaml
    path: sub/cache.yaml
tun:
  enable: true
  stack: system
  mtu: 1400
  device: custom_evil
rules:
  - MATCH,DIRECT
";
    let doc = parse_yaml(good_yaml).unwrap();
    let mut anchors = HashMap::new();
    collect_anchors(&doc, &mut anchors);
    let out = derive_yaml(&doc, &anchors, 18081, 19091, None, secret, "rule", &[], true)
        .expect("privileged tun derivation");
    let reparsed = parse_yaml(&out).expect("reparse tun yaml");
    let empty = HashMap::new();
    assert!(map_get(&reparsed, "tls", &empty).is_none());
    assert!(map_get(&reparsed, "listeners", &empty).is_none());
    let proxies = map_get(&reparsed, "proxies", &empty).unwrap().as_sequence().unwrap();
    let short_id = map_get(&proxies[0], "short-id", &empty).unwrap();
    assert_eq!(short_id.as_str(), Some("0042"));
    assert!(matches!(short_id.kind, super::yaml::NodeKind::Scalar(_, ScalarStyle::Double)));

    let tun = map_get(&reparsed, "tun", &empty).unwrap();
    assert_eq!(map_get(tun, "enable", &empty).and_then(|n| n.as_bool()), Some(true));
    assert_eq!(map_get(tun, "stack", &empty).and_then(|n| n.as_str()), Some("gvisor"));
    assert_eq!(map_get(tun, "mtu", &empty).and_then(|n| n.as_i64()), Some(1400));
    assert!(map_get(tun, "device", &empty).is_none());

    let provs = map_get(&reparsed, "proxy-providers", &empty).unwrap();
    let sub1 = map_get(provs, "sub1", &empty).unwrap();
    let rewritten_path = map_get(sub1, "path", &empty).unwrap().as_str().unwrap();
    assert!(rewritten_path.starts_with("providers/") && rewritten_path.ends_with(".yaml"));
    assert_ne!(rewritten_path, "sub/cache.yaml");

    // Reject external certificate path in TUN mode.
    let bad_cert = "proxies:\n  - name: A\n    ca: C:\\Windows\\secret.pem\nrules: [MATCH,DIRECT]\n";
    let d = parse_yaml(bad_cert).unwrap();
    let a = HashMap::new();
    assert!(derive_yaml(&d, &a, 18081, 19091, None, secret, "rule", &[], true).is_err());

    // Reject file provider in TUN mode.
    let bad_file_prov = "proxy-providers:\n  local:\n    type: file\n    path: ./a.yaml\nrules: [MATCH,DIRECT]\n";
    let d = parse_yaml(bad_file_prov).unwrap();
    assert!(derive_yaml(&d, &a, 18081, 19091, None, secret, "rule", &[], true).is_err());

    // Reject traversal path in HTTP provider in TUN mode.
    let bad_trav = "proxy-providers:\n  http1:\n    type: http\n    path: ../escape.yaml\nrules: [MATCH,DIRECT]\n";
    let d = parse_yaml(bad_trav).unwrap();
    assert!(derive_yaml(&d, &a, 18081, 19091, None, secret, "rule", &[], true).is_err());
}

#[tokio::test]
async fn profiles_are_immutable_and_support_url_import_and_refresh() {
    let tmp = TempDir::new("profiles");
    let mut store = ProfileStore::load(tmp.path().to_path_buf()).expect("load store");

    // Local YAML import stays byte-for-byte unchanged even after deriving runtime config.
    let id = store.import_yaml(Some("Local Fixture"), SAMPLE_YAML).expect("import yaml");
    let source_path = store.profile_path(&id);
    let before = fs::read_to_string(&source_path).unwrap();
    assert_eq!(before, SAMPLE_YAML);

    let derived = prepare_runtime_config(&DeriveRequest {
        source_yaml: &before,
        runtime_dir: &tmp.path().join("runtime"),
        mode: "rule",
        custom_rules: &["DOMAIN,example.com,DIRECT".to_owned()],
        tun: false,
        preferred_mixed_port: None,
    })
    .expect("prepare runtime config");
    assert_eq!(fs::read_to_string(&source_path).unwrap(), SAMPLE_YAML);
    assert!(derived.config_path.is_file());
    assert!(derived.secret.len() >= 64);

    // Rename & persist reload check.
    store.rename_profile(&id, "Renamed Fixture").expect("rename");
    let reloaded = ProfileStore::load(tmp.path().to_path_buf()).expect("reload");
    assert_eq!(reloaded.summaries()[0].name, "Renamed Fixture");
    assert!(!reloaded.summaries()[0].remote);

    // Remote URL import + refresh using isolated local loopback HTTP server.
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let handle = std::thread::spawn(move || {
        let bodies = [
            ("mixed-port: 17890\nmode: rule\nrules:\n  - MATCH,DIRECT\n", "attachment; filename=\"RemoteOne.yaml\""),
            ("mixed-port: 17891\nmode: global\nrules:\n  - MATCH,REJECT\n", "attachment; filename=\"RemoteOne.yaml\""),
            ("<html>not yaml</html>", "text/html"),
        ];
        for (body, disp) in bodies {
            let (mut stream, _) = listener.accept().unwrap();
            let mut buf = [0u8; 1024];
            let _ = stream.read(&mut buf);
            let resp = format!(
                "HTTP/1.1 200 OK\r\nContent-Disposition: {disp}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            stream.write_all(resp.as_bytes()).unwrap();
        }
    });

    let sub_url = format!("http://{addr}/sub?token=super-secret-token");
    let remote_id = store.import_url(None, &sub_url, None).await.expect("import url");
    let remote_summary = store.summaries().into_iter().find(|p| p.id == remote_id).unwrap();
    assert_eq!(remote_summary.name, "RemoteOne");
    assert!(remote_summary.remote);

    // Valid refresh updates source YAML.
    store.refresh_profile(&remote_id, None).await.expect("refresh ok");
    let refreshed = store.read_source_yaml(&remote_id).unwrap();
    assert!(refreshed.contains("MATCH,REJECT"));

    // Invalid HTML response on refresh fails and keeps previous working YAML intact, without leaking URL token.
    let err = store.refresh_profile(&remote_id, None).await.unwrap_err();
    assert!(!err.contains("super-secret-token"), "error leaked secret token: {err}");
    assert_eq!(store.read_source_yaml(&remote_id).unwrap(), refreshed);

    handle.join().unwrap();
}

#[test]
fn infer_profile_name_handles_rfc5987_and_url_fallback() {
    let url = reqwest::Url::parse("https://sub.example.test/files/my_nodes.yml?k=1").unwrap();
    assert_eq!(
        infer_profile_name(Some("attachment; filename*=UTF-8''Nexora%20Edge.yaml"), &url),
        "Nexora Edge"
    );
    assert_eq!(infer_profile_name(None, &url), "my_nodes");
}

#[test]
fn yaml_handles_bom_crlf_zero_indent_sequences_flow_proxies_and_merge_precedence() {
    let raw = "\u{FEFF}a: &a\r\n  x: 1\r\n  y: 1\r\nb: &b\r\n  y: 2\r\n  z: 2\r\nproxies:\r\n- {name: \"HK 01 | IEPL\", type: vless, server: 198.51.100.2, port: 443, reality-opts: {short-id: \"0077\"}, url: https://example.test:8443/p}\r\n- <<: [*a, *b]\r\n  x: 3\r\n  name: Merged\r\ntun:\r\n  enable: true\r\nrules:\r\n- DOMAIN,a.test,DIRECT\r\n- MATCH,DIRECT\r\n";
    let doc = parse_yaml(raw).expect("parse complex yaml");
    let mut anchors = HashMap::new();
    collect_anchors(&doc, &mut anchors);
    let proxies = map_get(&doc, "proxies", &anchors).unwrap().as_sequence().unwrap();
    assert_eq!(proxies.len(), 2);
    assert_eq!(map_get(&proxies[1], "x", &anchors).and_then(|n| n.as_i64()), Some(3));
    assert_eq!(map_get(&proxies[1], "y", &anchors).and_then(|n| n.as_i64()), Some(1));
    assert_eq!(map_get(&proxies[1], "z", &anchors).and_then(|n| n.as_i64()), Some(2));

    let secret = "f".repeat(64);
    let out = derive_yaml(&doc, &anchors, 18082, 19092, None, &secret, "rule", &[], false).unwrap();
    let reparsed = parse_yaml(&out).unwrap();
    let mut ra = HashMap::new();
    collect_anchors(&reparsed, &mut ra);
    // Non-TUN mode must force source tun.enable=true back to false.
    let tun = map_get(&reparsed, "tun", &ra).unwrap();
    assert_eq!(map_get(tun, "enable", &ra).and_then(|n| n.as_bool()), Some(false));
    assert!(out.contains("\"0077\""));
}
