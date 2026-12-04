use super::*;
use std::cell::RefCell;

struct MockBackend {
    state: RefCell<ProxySnapshot>,
    fail_write: RefCell<bool>,
    drop_write: RefCell<bool>,
    live_owner: RefCell<Option<(u32, String)>>,
    journal_seen_on_write: RefCell<Option<bool>>,
    journal_check_path: Option<PathBuf>,
}

impl MockBackend {
    fn new(initial: ProxySnapshot) -> Self {
        Self {
            state: RefCell::new(initial),
            fail_write: RefCell::new(false),
            drop_write: RefCell::new(false),
            live_owner: RefCell::new(None),
            journal_seen_on_write: RefCell::new(None),
            journal_check_path: None,
        }
    }

    fn with_journal_check(mut self, dir: &Path) -> Self {
        self.journal_check_path = Some(journal_path(dir));
        self
    }

    fn current(&self) -> ProxySnapshot {
        self.state.borrow().clone()
    }

    fn set_current(&self, snap: ProxySnapshot) {
        *self.state.borrow_mut() = snap;
    }
}

impl ProxyBackend for MockBackend {
    fn read(&self) -> Result<ProxySnapshot, String> {
        Ok(self.state.borrow().clone())
    }

    fn write(&self, target: &ProxySnapshot) -> Result<(), String> {
        if let Some(ref path) = self.journal_check_path {
            *self.journal_seen_on_write.borrow_mut() = Some(path.exists());
        }
        if *self.fail_write.borrow() {
            return Err("simulated WinINet write failure".into());
        }
        if !*self.drop_write.borrow() {
            *self.state.borrow_mut() = target.clone();
        }
        Ok(())
    }

    fn is_live_owner(&self, pid: u32, exe: &str) -> bool {
        self.live_owner
            .borrow()
            .as_ref()
            .is_some_and(|(p, e)| *p == pid && e.eq_ignore_ascii_case(exe))
    }
}

fn temp_dir(label: &str) -> PathBuf {
    let seq = TEMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let dir = std::env::temp_dir().join(format!(
        "nexora-sys-proxy-test-{}-{}-{seq}",
        label,
        std::process::id()
    ));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).expect("create temp dir");
    dir
}

#[test]
fn enable_and_restore_clears_autodetect_and_journals_before_mutation() {
    let dir = temp_dir("clean");
    let original = ProxySnapshot {
        flags: PROXY_TYPE_DIRECT | PROXY_TYPE_AUTO_DETECT,
        server: None,
        bypass: None,
        auto_config_url: None,
    };
    let backend = MockBackend::new(original.clone()).with_journal_check(&dir);

    assert!(!is_owned(&dir, &backend).unwrap());
    apply(&dir, Some(17890), &backend).unwrap();

    assert_eq!(*backend.journal_seen_on_write.borrow(), Some(true));
    assert!(is_owned(&dir, &backend).unwrap());
    let active = backend.current();
    assert_eq!(active.flags, PROXY_TYPE_DIRECT | PROXY_TYPE_PROXY);
    assert_eq!(active.server.as_deref(), Some("127.0.0.1:17890"));
    assert!(active.auto_config_url.is_none());
    assert!(active.bypass.as_deref().unwrap().contains("<local>"));

    apply(&dir, None, &backend).unwrap();
    assert_eq!(backend.current(), original);
    assert!(!is_owned(&dir, &backend).unwrap());
    assert!(!journal_path(&dir).exists());

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn avoids_pac_conflict_and_restores_pac_and_custom_bypass() {
    let dir = temp_dir("pac");
    let original = ProxySnapshot {
        flags: PROXY_TYPE_DIRECT | PROXY_TYPE_AUTO_PROXY_URL | PROXY_TYPE_AUTO_DETECT,
        server: None,
        bypass: Some("*.corp.internal;<local>".into()),
        auto_config_url: Some("https://corp.internal/proxy.pac".into()),
    };
    let backend = MockBackend::new(original.clone());

    apply(&dir, Some(7890), &backend).unwrap();
    let active = backend.current();
    assert_eq!(active.flags, PROXY_TYPE_DIRECT | PROXY_TYPE_PROXY);
    assert!(active.auto_config_url.is_none());
    assert!(active.bypass.as_deref().unwrap().starts_with("*.corp.internal;"));
    assert!(active.bypass.as_deref().unwrap().ends_with(";<local>"));

    // User adds an extra bypass entry while Nexora is running.
    let mut edited = active;
    edited.bypass = Some(format!(
        "{};*.bank.example;<local>",
        edited.bypass.unwrap().trim_end_matches(";<local>")
    ));
    backend.set_current(edited);

    apply(&dir, None, &backend).unwrap();
    let restored = backend.current();
    assert_eq!(restored.flags, original.flags);
    assert_eq!(restored.server, None);
    assert_eq!(restored.auto_config_url, original.auto_config_url);
    assert_eq!(
        restored.bypass.as_deref(),
        Some("*.corp.internal;*.bank.example;<local>")
    );

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn preserves_external_proxy_and_pac_edits_on_restore() {
    let dir = temp_dir("external");
    let original = ProxySnapshot {
        flags: PROXY_TYPE_DIRECT,
        server: None,
        bypass: Some("*.orig.test".into()),
        auto_config_url: None,
    };
    let backend = MockBackend::new(original);

    apply(&dir, Some(7890), &backend).unwrap();
    // Another tool switches proxy and configures a PAC URL while adding a bypass entry.
    let mut external = backend.current();
    external.flags = PROXY_TYPE_DIRECT | PROXY_TYPE_PROXY | PROXY_TYPE_AUTO_PROXY_URL;
    external.server = Some("127.0.0.1:8888".into());
    external.auto_config_url = Some("https://other.local/a.pac".into());
    external.bypass = Some(format!("{};*.other.test", external.bypass.unwrap()));
    backend.set_current(external);

    assert!(!is_owned(&dir, &backend).unwrap());
    apply(&dir, None, &backend).unwrap();

    let restored = backend.current();
    assert_eq!(
        restored.flags,
        PROXY_TYPE_DIRECT | PROXY_TYPE_PROXY | PROXY_TYPE_AUTO_PROXY_URL
    );
    assert_eq!(restored.server.as_deref(), Some("127.0.0.1:8888"));
    assert_eq!(
        restored.auto_config_url.as_deref(),
        Some("https://other.local/a.pac")
    );
    assert_eq!(restored.bypass.as_deref(), Some("*.orig.test;*.other.test"));
    assert!(!journal_path(&dir).exists());

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn port_change_preserves_original_snapshot_and_user_bypass() {
    let dir = temp_dir("rebind");
    let original = ProxySnapshot {
        flags: PROXY_TYPE_DIRECT | PROXY_TYPE_AUTO_DETECT,
        server: None,
        bypass: Some("*.corp.local".into()),
        auto_config_url: None,
    };
    let backend = MockBackend::new(original.clone());

    apply(&dir, Some(17890), &backend).unwrap();
    let mut edited = backend.current();
    edited.bypass = Some(format!("{};*.added.local", edited.bypass.unwrap()));
    backend.set_current(edited);

    apply(&dir, Some(17891), &backend).unwrap();
    assert_eq!(backend.current().server.as_deref(), Some("127.0.0.1:17891"));

    apply(&dir, None, &backend).unwrap();
    let restored = backend.current();
    assert_eq!(restored.flags, original.flags);
    assert_eq!(restored.server, None);
    assert_eq!(
        restored.bypass.as_deref(),
        Some("*.corp.local;*.added.local")
    );

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn keeps_journal_on_write_or_readback_failure_and_recovers_later() {
    let dir = temp_dir("errors");
    let original = ProxySnapshot {
        flags: PROXY_TYPE_DIRECT,
        server: None,
        bypass: None,
        auto_config_url: None,
    };
    let backend = MockBackend::new(original.clone());

    apply(&dir, Some(17890), &backend).unwrap();

    // Restore write error must keep journal intact.
    *backend.fail_write.borrow_mut() = true;
    assert!(apply(&dir, None, &backend).is_err());
    assert!(journal_path(&dir).exists());
    assert!(is_owned(&dir, &backend).unwrap());

    // Readback verification mismatch (silent no-op write) must also keep journal intact.
    *backend.fail_write.borrow_mut() = false;
    *backend.drop_write.borrow_mut() = true;
    assert!(recover(&dir, &backend).is_err());
    assert!(journal_path(&dir).exists());

    // Once healthy, recovery completes and clears the journal.
    *backend.drop_write.borrow_mut() = false;
    recover(&dir, &backend).unwrap();
    assert_eq!(backend.current(), original);
    assert!(!journal_path(&dir).exists());

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn corrupt_journal_is_kept_and_reports_error() {
    let dir = temp_dir("corrupt");
    fs::write(journal_path(&dir), b"{not-valid-json").unwrap();
    let backend = MockBackend::new(ProxySnapshot {
        flags: PROXY_TYPE_DIRECT,
        server: None,
        bypass: None,
        auto_config_url: None,
    });
    assert!(recover(&dir, &backend).is_err());
    assert!(journal_path(&dir).exists());
    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn manual_disable_preserves_disabled_state_and_clears_managed_server() {
    let dir = temp_dir("manual-off");
    let original = ProxySnapshot {
        flags: PROXY_TYPE_DIRECT | PROXY_TYPE_PROXY,
        server: Some("corp.proxy:8080".into()),
        bypass: None,
        auto_config_url: None,
    };
    let backend = MockBackend::new(original);

    apply(&dir, Some(17890), &backend).unwrap();
    let mut user_disabled = backend.current();
    user_disabled.flags = PROXY_TYPE_DIRECT; // User unchecked proxy toggle while leaving 127.0.0.1:17890.
    backend.set_current(user_disabled);

    apply(&dir, None, &backend).unwrap();
    let restored = backend.current();
    assert_eq!(restored.flags, PROXY_TYPE_DIRECT);
    assert_eq!(restored.server.as_deref(), Some("corp.proxy:8080"));
    assert!(restored.bypass.is_none());

    let _ = fs::remove_dir_all(&dir);
}

#[cfg(not(windows))]
#[test]
fn non_windows_public_fallbacks_are_harmless() {
    let dir = temp_dir("fallback");
    assert!(!super::super::is_elevated());
    assert!(!super::super::proxy_owned(&dir).unwrap());
    super::super::set_proxy(&dir, Some(17890)).unwrap();
    assert!(!super::super::proxy_owned(&dir).unwrap());
    super::super::set_proxy(&dir, None).unwrap();
    super::super::recover_proxy(&dir).unwrap();
    assert!(!journal_path(&dir).exists());
    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn respects_live_other_owner_and_recovers_stale_owner() {
    let dir = temp_dir("owner");
    let original = ProxySnapshot {
        flags: PROXY_TYPE_DIRECT,
        server: None,
        bypass: None,
        auto_config_url: None,
    };
    let managed = ProxySnapshot {
        flags: PROXY_TYPE_DIRECT | PROXY_TYPE_PROXY,
        server: Some("127.0.0.1:17890".into()),
        bypass: Some("localhost;<local>".into()),
        auto_config_url: None,
    };
    let journal = ProxyJournal {
        version: JOURNAL_VERSION,
        original: original.clone(),
        managed: managed.clone(),
        added_bypass: vec!["localhost".into(), "<local>".into()],
        owner_pid: Some(999_999),
        owner_exe: Some("C:\\Program Files\\Nexora\\nexora.exe".into()),
    };
    save_journal_atomic(&dir, &journal).unwrap();

    let backend = MockBackend::new(managed);
    *backend.live_owner.borrow_mut() = Some((999_999, "C:\\Program Files\\Nexora\\nexora.exe".into()));
    assert!(recover(&dir, &backend).is_err());
    assert!(journal_path(&dir).exists());

    // Once previous owner exits, recovery restores original settings.
    *backend.live_owner.borrow_mut() = None;
    recover(&dir, &backend).unwrap();
    assert_eq!(backend.current(), original);
    assert!(!journal_path(&dir).exists());

    let _ = fs::remove_dir_all(&dir);
}
