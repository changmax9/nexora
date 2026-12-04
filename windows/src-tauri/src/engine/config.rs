use std::collections::{HashMap, HashSet};
use std::net::{TcpListener, UdpSocket};
use std::path::{Path, PathBuf};

use super::util::{random_hex, random_uuid_v4, write_atomic};
use super::yaml::{
    collect_anchors, emit_yaml, expand_all, map_get, map_remove, map_set, parse_yaml, Node,
    NodeKind, ScalarStyle, MAX_YAML_BYTES,
};

const STRIP_ALWAYS: &[&str] = &[
    "external-controller-unix",
    "external-controller-pipe",
    "external-controller-tls",
    "external-ui",
    "external-ui-url",
    "external-ui-name",
];

const STRIP_PRIVILEGED: &[&str] = &[
    "tls",
    "listeners",
    "geodata-mode",
    "geo-auto-update",
    "geo-update-interval",
    "geox-url",
];

const INLINE_CERT_KEYS: &[&str] = &[
    "certificate",
    "private-key",
    "client-cert",
    "client-key",
    "ca",
];

const ALLOWED_TUN_KEYS: &[&str] = &[
    "mtu",
    "route-exclude-address",
    "inet4-route-exclude-address",
    "inet6-route-exclude-address",
];

#[derive(Debug, Clone)]
pub struct DerivedConfig {
    pub config_path: PathBuf,
    pub runtime_dir: PathBuf,
    pub mixed_port: u16,
    pub controller_port: u16,
    pub secret: String,
}

#[derive(Debug, Clone)]
pub struct DeriveRequest<'a> {
    pub source_yaml: &'a str,
    pub runtime_dir: &'a Path,
    pub mode: &'a str,
    pub custom_rules: &'a [String],
    pub tun: bool,
    pub preferred_mixed_port: Option<u16>,
}

pub fn prepare_runtime_config(req: &DeriveRequest<'_>) -> Result<DerivedConfig, String> {
    let doc = parse_yaml(req.source_yaml)?;
    if doc.as_mapping().is_none() {
        return Err("The Mihomo configuration must be a YAML mapping.".into());
    }
    let mut anchors = HashMap::new();
    collect_anchors(&doc, &mut anchors);

    let src_mixed = inspect_port(map_get(&doc, "mixed-port", &anchors), "mixed-port")?.unwrap_or(7890);
    let src_http = inspect_port(map_get(&doc, "port", &anchors), "port")?.unwrap_or(src_mixed);
    let src_ctrl = inspect_endpoint_port(
        map_get(&doc, "external-controller", &anchors).and_then(Node::as_str),
        "external-controller",
        Some(9090),
    )?
    .unwrap_or(9090);
    let src_dns = if let Some(dns) = map_get(&doc, "dns", &anchors) {
        if let Some(listen) = map_get(dns, "listen", &anchors).and_then(Node::as_str) {
            inspect_endpoint_port(Some(listen), "dns.listen", None)?
        } else {
            None
        }
    } else {
        None
    };

    let mixed_pref = req.preferred_mixed_port.unwrap_or(src_http).max(1024);
    let mixed_port = alloc_tcp_port(mixed_pref, &[])?;
    let controller_port = alloc_ephemeral_tcp_port(&[mixed_port])
        .or_else(|_| alloc_tcp_port(src_ctrl.max(1024), &[mixed_port]))?;
    let dns_port = match src_dns {
        Some(pref) => Some(alloc_tcp_udp_port(pref.max(1024), &[mixed_port, controller_port])?),
        None => None,
    };
    let secret = random_hex(32)?;

    let derived_yaml = derive_yaml(
        &doc,
        &anchors,
        mixed_port,
        controller_port,
        dns_port,
        &secret,
        req.mode,
        req.custom_rules,
        req.tun,
    )?;

    if derived_yaml.len() > MAX_YAML_BYTES {
        return Err("Derived runtime configuration exceeds the 8 MiB limit.".into());
    }
    let config_path = req.runtime_dir.join("config.yaml");
    write_atomic(&config_path, derived_yaml.as_bytes())?;

    Ok(DerivedConfig {
        config_path,
        runtime_dir: req.runtime_dir.to_path_buf(),
        mixed_port,
        controller_port,
        secret,
    })
}

#[allow(clippy::too_many_arguments)]
pub fn derive_yaml(
    source_doc: &Node,
    source_anchors: &HashMap<String, &Node>,
    mixed_port: u16,
    controller_port: u16,
    dns_port: Option<u16>,
    secret: &str,
    mode: &str,
    custom_rules: &[String],
    tun: bool,
) -> Result<String, String> {
    if secret.len() < 32 {
        return Err("Missing authenticated controller secret.".into());
    }
    if controller_port < 1024 {
        return Err("Controller must bind an unprivileged loopback port.".into());
    }

    let mut cfg = if tun {
        expand_all(source_doc, MAX_YAML_BYTES)?
    } else {
        source_doc.clone()
    };
    let empty_anchors = HashMap::new();
    let active_anchors = if tun { &empty_anchors } else { source_anchors };

    let has_port = map_get(&cfg, "port", active_anchors).is_some();
    let has_socks = map_get(&cfg, "socks-port", active_anchors).is_some();
    let has_find_proc = map_get(&cfg, "find-process-mode", active_anchors).is_some();
    let existing_rules = map_get(&cfg, "rules", active_anchors).cloned();
    let existing_dns = map_get(&cfg, "dns", active_anchors).cloned();
    let existing_tun = map_get(&cfg, "tun", active_anchors).cloned();

    map_set(&mut cfg, "mixed-port", Node::int_node(mixed_port as i64))?;
    if has_port {
        map_set(&mut cfg, "port", Node::int_node(0))?;
    }
    if has_socks {
        map_set(&mut cfg, "socks-port", Node::int_node(0))?;
    }
    map_set(&mut cfg, "allow-lan", Node::bool_node(false))?;
    map_set(&mut cfg, "bind-address", Node::single("127.0.0.1"))?;
    map_set(
        &mut cfg,
        "external-controller",
        Node::single(format!("127.0.0.1:{controller_port}")),
    )?;
    map_set(&mut cfg, "secret", Node::single(secret))?;
    map_set(&mut cfg, "mode", Node::plain(mode))?;
    map_set(&mut cfg, "unified-delay", Node::bool_node(true))?;
    map_set(&mut cfg, "tcp-concurrent", Node::bool_node(true))?;
    if !has_find_proc {
        map_set(&mut cfg, "find-process-mode", Node::plain("always"))?;
    }
    for key in STRIP_ALWAYS {
        map_remove(&mut cfg, key);
    }

    if let Some(mut dns) = existing_dns {
        if dns.as_mapping().is_some() {
            if let Some(dp) = dns_port {
                map_set(&mut dns, "listen", Node::single(format!("127.0.0.1:{dp}")))?;
            }
            normalize_legacy_dns_policies(&mut dns);
            map_set(&mut cfg, "dns", dns)?;
        }
    }

    if !custom_rules.is_empty() {
        let mut combined: Vec<Node> = custom_rules.iter().map(|r| Node::single(r)).collect();
        if let Some(ref existing) = existing_rules {
            if existing.is_null() {
                // empty
            } else if let Some(seq) = existing.as_sequence() {
                combined.extend(seq.iter().cloned());
            } else {
                return Err("The profile's 'rules' field must be a YAML list.".into());
            }
        }
        map_set(&mut cfg, "rules", Node::sequence(combined))?;
    }

    if tun {
        apply_privileged_tun_restrictions(&mut cfg)?;
    } else if let Some(mut tun_node) = existing_tun {
        if tun_node.as_mapping().is_some() {
            map_set(&mut tun_node, "enable", Node::bool_node(false))?;
            map_set(&mut cfg, "tun", tun_node)?;
        }
    }

    Ok(emit_yaml(&cfg))
}

fn apply_privileged_tun_restrictions(cfg: &mut Node) -> Result<(), String> {
    for key in STRIP_PRIVILEGED {
        map_remove(cfg, key);
    }
    map_set(cfg, "geodata-mode", Node::bool_node(false))?;
    map_set(cfg, "geo-auto-update", Node::bool_node(false))?;
    reject_external_cert_files(cfg)?;

    for group in ["proxy-providers", "rule-providers"] {
        let has_group = cfg
            .as_mapping()
            .and_then(|pairs| pairs.iter().find(|(k, _)| k.as_str() == Some(group)))
            .is_some();
        if !has_group {
            continue;
        }
        let pairs = cfg.as_mapping_mut().unwrap();
        let (_, prov_node) = pairs.iter_mut().find(|(k, _)| k.as_str() == Some(group)).unwrap();
        if prov_node.is_null() {
            continue;
        }
        let providers = prov_node
            .as_mapping_mut()
            .ok_or_else(|| format!("Invalid TUN '{group}' section."))?;
        for (pk, pv) in providers.iter_mut() {
            let pname = pk.as_str().unwrap_or(group);
            if pv.as_mapping().is_none() {
                return Err(format!("Invalid TUN provider '{pname}'."));
            }
            let empty_anchors = HashMap::new();
            if let Some(path) = map_get(pv, "path", &empty_anchors).and_then(Node::as_str) {
                validate_relative_provider_path(path, pname)?;
            }
            if map_get(pv, "type", &empty_anchors).and_then(Node::as_str) == Some("file") {
                return Err(format!(
                    "TUN cannot use external file provider '{pname}'. Use an inline or HTTP provider."
                ));
            }
            let safe_path = format!("providers/{}.yaml", random_uuid_v4()?);
            map_set(pv, "path", Node::single(safe_path))?;
        }
    }

    let empty = HashMap::new();
    let requested_tun = map_get(cfg, "tun", &empty).cloned();
    let mut tun_pairs = vec![
        (Node::plain("enable"), Node::bool_node(true)),
        (Node::plain("stack"), Node::plain("gvisor")),
        (Node::plain("auto-route"), Node::bool_node(true)),
        (Node::plain("auto-detect-interface"), Node::bool_node(true)),
        (
            Node::plain("dns-hijack"),
            Node::sequence(vec![Node::single("any:53"), Node::single("tcp://any:53")]),
        ),
    ];
    if let Some(ref req) = requested_tun {
        for &key in ALLOWED_TUN_KEYS {
            if let Some(val) = map_get(req, key, &empty) {
                tun_pairs.push((Node::plain(key), val.clone()));
            }
        }
    }
    map_set(cfg, "tun", Node::mapping(tun_pairs))?;

    let mut dns = map_get(cfg, "dns", &empty)
        .filter(|n| n.as_mapping().is_some())
        .cloned()
        .unwrap_or_else(|| Node::mapping(Vec::new()));
    map_set(&mut dns, "enable", Node::bool_node(true))?;
    if map_get(&dns, "nameserver", &empty).is_none() {
        map_set(
            &mut dns,
            "nameserver",
            Node::sequence(vec![
                Node::single("https://1.1.1.1/dns-query"),
                Node::single("https://8.8.8.8/dns-query"),
            ]),
        )?;
    }
    map_set(cfg, "dns", dns)?;
    Ok(())
}

fn reject_external_cert_files(node: &Node) -> Result<(), String> {
    match &node.kind {
        NodeKind::Sequence(items, _) => {
            for item in items {
                reject_external_cert_files(item)?;
            }
        }
        NodeKind::Mapping(pairs, _) => {
            for (k, v) in pairs {
                if let Some(name) = k.as_str() {
                    if INLINE_CERT_KEYS.contains(&name) {
                        if let Some(val) = v.as_str() {
                            if !val.trim().is_empty() && !val.contains("-----BEGIN ") {
                                return Err(
                                    "TUN requires inline PEM certificates; external certificate files are not read with administrator privileges."
                                        .into(),
                                );
                            }
                        }
                    }
                }
                reject_external_cert_files(v)?;
            }
        }
        _ => {}
    }
    Ok(())
}

fn validate_relative_provider_path(path: &str, name: &str) -> Result<(), String> {
    let trimmed = path.trim();
    let has_drive = trimmed.as_bytes().get(1) == Some(&b':')
        && trimmed.as_bytes().first().is_some_and(u8::is_ascii_alphabetic);
    if trimmed.starts_with('/')
        || trimmed.starts_with('\\')
        || trimmed.starts_with('~')
        || has_drive
        || trimmed.contains('\\')
        || trimmed.split('/').any(|seg| seg == "..")
    {
        return Err(format!(
            "TUN provider '{name}' uses an external file path. Import a profile with relative provider paths."
        ));
    }
    Ok(())
}

fn normalize_legacy_dns_policies(dns: &mut Node) {
    let Some(pairs) = dns.as_mapping_mut() else {
        return;
    };
    for (k, v) in pairs.iter_mut() {
        if matches!(
            k.as_str(),
            Some("nameserver-policy" | "proxy-server-nameserver-policy")
        ) {
            strip_legacy_plus_domains(v);
        }
    }
}

fn strip_legacy_plus_domains(node: &mut Node) {
    match &mut node.kind {
        NodeKind::Sequence(items, _) => {
            for item in items {
                strip_legacy_plus_domains(item);
            }
        }
        NodeKind::Mapping(pairs, _) => {
            let mut occupied: HashSet<String> = pairs
                .iter()
                .filter_map(|(k, _)| k.as_str().map(ToOwned::to_owned))
                .collect();
            let old = std::mem::take(pairs);
            for (k, mut v) in old {
                if k.is_merge_key() {
                    strip_legacy_plus_domains(&mut v);
                    pairs.push((k, v));
                    continue;
                }
                let Some(key_str) = k.as_str() else {
                    pairs.push((k, v));
                    continue;
                };
                let lower = key_str.to_ascii_lowercase();
                if lower.starts_with("geosite:") || lower.starts_with("rule-set:") {
                    pairs.push((k, v));
                    continue;
                }
                let domains: Vec<&str> = key_str.split(',').collect();
                let retained: Vec<&str> = domains
                    .iter()
                    .copied()
                    .filter(|dom| {
                        !dom.split('.')
                            .enumerate()
                            .any(|(idx, label)| label.contains('+') && (idx > 0 || label != "+"))
                    })
                    .collect();
                if retained.len() == domains.len() {
                    pairs.push((k, v));
                    continue;
                }
                if let Some(&first) = retained.first() {
                    let mut compat = retained.join(",");
                    while occupied.contains(&compat) {
                        compat.push(',');
                        compat.push_str(first);
                    }
                    occupied.insert(compat.clone());
                    pairs.push((
                        Node {
                            anchor: k.anchor,
                            tag: k.tag,
                            kind: NodeKind::Scalar(compat, ScalarStyle::Single),
                        },
                        v,
                    ));
                }
            }
        }
        _ => {}
    }
}

fn inspect_port(node: Option<&Node>, field: &str) -> Result<Option<u16>, String> {
    let Some(node) = node else { return Ok(None) };
    if node.is_null() {
        return Ok(None);
    }
    let val = node
        .as_i64()
        .ok_or_else(|| format!("The '{field}' port must be between 0 and 65535."))?;
    if !(0..=65535).contains(&val) {
        return Err(format!("The '{field}' port must be between 0 and 65535."));
    }
    Ok(if val == 0 { None } else { Some(val as u16) })
}

fn inspect_endpoint_port(
    raw: Option<&str>,
    field: &str,
    default_port: Option<u16>,
) -> Result<Option<u16>, String> {
    let Some(raw) = raw else { return Ok(default_port) };
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(default_port);
    }
    let authority = if trimmed.starts_with(':') && !trimmed.starts_with("::") {
        format!("127.0.0.1{trimmed}")
    } else {
        trimmed.to_owned()
    };
    let parsed = reqwest::Url::parse(&format!("http://{authority}"))
        .map_err(|_| format!("The '{field}' address must contain a valid host and port."))?;
    if parsed.host_str().is_none()
        || !parsed.username().is_empty()
        || parsed.password().is_some()
        || (parsed.path() != "/" && !parsed.path().is_empty())
        || parsed.query().is_some()
        || parsed.fragment().is_some()
    {
        return Err(format!("The '{field}' address must contain a valid host and port."));
    }
    Ok(parsed.port().or(default_port))
}

pub fn alloc_ephemeral_tcp_port(excluding: &[u16]) -> Result<u16, String> {
    for _ in 0..32 {
        if let Ok(listener) = TcpListener::bind(("127.0.0.1", 0)) {
            if let Ok(addr) = listener.local_addr() {
                let p = addr.port();
                if p >= 1024 && !excluding.contains(&p) {
                    return Ok(p);
                }
            }
        }
    }
    Err("No free ephemeral local TCP port was available.".into())
}

pub fn alloc_tcp_port(preferred: u16, excluding: &[u16]) -> Result<u16, String> {
    let start = preferred.max(1024);
    let end = start.saturating_add(200);
    for port in start..=end {
        if !excluding.contains(&port) && can_bind_tcp(port) {
            return Ok(port);
        }
    }
    alloc_ephemeral_tcp_port(excluding)
        .map_err(|_| format!("No free local TCP port was found near {preferred}."))
}

pub fn alloc_tcp_udp_port(preferred: u16, excluding: &[u16]) -> Result<u16, String> {
    let start = preferred.max(1024);
    let end = start.saturating_add(200);
    for port in start..=end {
        if !excluding.contains(&port) && can_bind_tcp(port) && can_bind_udp(port) {
            return Ok(port);
        }
    }
    Err(format!("No free local DNS port was found near {preferred}."))
}

fn can_bind_tcp(port: u16) -> bool {
    TcpListener::bind(("127.0.0.1", port)).is_ok()
}

fn can_bind_udp(port: u16) -> bool {
    UdpSocket::bind(("127.0.0.1", port)).is_ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    const TEST_SECRET: &str = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    #[test]
    fn privileged_tun_blocks_geodata_download_and_geo_overrides() {
        let yaml = "\
geo_defaults: &geo_defaults
  geodata-mode: true
  geo-auto-update: true
  geo-update-interval: 6
  geox-url:
    mmdb: https://evil.invalid/Country.mmdb
    geoip: https://evil.invalid/geoip.dat
    geosite: https://evil.invalid/geosite.dat
    asn: https://evil.invalid/asn.mmdb
<<: *geo_defaults
geodata-mode: true
geo-auto-update: true
rules:
  - GEOIP,CN,DIRECT
  - MATCH,DIRECT
";
        let doc = parse_yaml(yaml).expect("parse yaml");
        let mut anchors = HashMap::new();
        collect_anchors(&doc, &mut anchors);

        let out = derive_yaml(&doc, &anchors, 18081, 19091, None, TEST_SECRET, "rule", &[], true)
            .expect("derive privileged tun yaml");
        let reparsed = parse_yaml(&out).expect("reparse derived yaml");
        let empty = HashMap::new();

        assert_eq!(
            map_get(&reparsed, "geodata-mode", &empty).and_then(Node::as_bool),
            Some(false)
        );
        assert_eq!(
            map_get(&reparsed, "geo-auto-update", &empty).and_then(Node::as_bool),
            Some(false)
        );
        assert!(map_get(&reparsed, "geo-update-interval", &empty).is_none());
        assert!(map_get(&reparsed, "geox-url", &empty).is_none());
    }

    #[test]
    fn normal_profile_preserves_explicit_geo_config_and_keeps_defaults_offline() {
        let custom_yaml = "\
geodata-mode: true
geo-auto-update: true
geo-update-interval: 24
geox-url:
  mmdb: http://127.0.0.1:1/custom-mmdb
  geoip: http://127.0.0.1:1/custom-geoip
  geosite: http://127.0.0.1:1/custom-geosite
  asn: http://127.0.0.1:1/custom-asn
rules:
  - MATCH,DIRECT
";
        let doc = parse_yaml(custom_yaml).expect("parse custom yaml");
        let mut anchors = HashMap::new();
        collect_anchors(&doc, &mut anchors);

        let out = derive_yaml(&doc, &anchors, 18082, 19092, None, TEST_SECRET, "rule", &[], false)
            .expect("derive normal yaml");
        let reparsed = parse_yaml(&out).expect("reparse normal yaml");
        let mut r_anchors = HashMap::new();
        collect_anchors(&reparsed, &mut r_anchors);

        assert_eq!(
            map_get(&reparsed, "geodata-mode", &r_anchors).and_then(Node::as_bool),
            Some(true)
        );
        assert_eq!(
            map_get(&reparsed, "geo-auto-update", &r_anchors).and_then(Node::as_bool),
            Some(true)
        );
        assert_eq!(
            map_get(&reparsed, "geo-update-interval", &r_anchors).and_then(Node::as_i64),
            Some(24)
        );
        let geox = map_get(&reparsed, "geox-url", &r_anchors).expect("geox-url preserved");
        assert_eq!(
            map_get(geox, "geoip", &r_anchors).and_then(Node::as_str),
            Some("http://127.0.0.1:1/custom-geoip")
        );

        let default_yaml = "mixed-port: 17890\nmode: rule\nrules:\n  - GEOIP,CN,DIRECT\n  - MATCH,DIRECT\n";
        let default_doc = parse_yaml(default_yaml).expect("parse default yaml");
        let default_anchors = HashMap::new();
        let default_out = derive_yaml(
            &default_doc,
            &default_anchors,
            18083,
            19093,
            None,
            TEST_SECRET,
            "rule",
            &[],
            false,
        )
        .expect("derive default yaml");
        let default_reparsed = parse_yaml(&default_out).expect("reparse default yaml");
        assert!(map_get(&default_reparsed, "geodata-mode", &default_anchors).is_none());
    }
}
