#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod announcements;
mod diagnostics;
mod engine;
mod instance;
mod system;
mod tun_paths;

use engine::Engine;
use serde_json::Value;
use std::ffi::{OsStr, OsString};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use tauri::menu::{Menu, MenuItem};
use tauri::tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent};
use tauri::{AppHandle, Manager, RunEvent, State, WindowEvent};
use tauri_plugin_opener::OpenerExt;
use tokio::sync::{watch, Mutex};

const TRAY_ID: &str = "main";

struct LifecycleState {
    cancellation: watch::Sender<u64>,
    quitting: AtomicBool,
    cleaned: AtomicBool,
}

impl LifecycleState {
    fn new() -> Self {
        Self {
            cancellation: watch::channel(0).0,
            quitting: AtomicBool::new(false),
            cleaned: AtomicBool::new(false),
        }
    }

    fn is_quitting(&self) -> bool {
        self.quitting.load(Ordering::Acquire)
    }

    fn is_cleaned(&self) -> bool {
        self.cleaned.load(Ordering::Acquire)
    }

    fn cancel_diagnostics(&self) {
        self.cancellation.send_modify(|n| *n = n.wrapping_add(1));
    }

    fn begin_compare(&self) -> Result<watch::Receiver<u64>, String> {
        if self.is_quitting() {
            return Err("Nexora is shutting down.".into());
        }
        // Supersede any earlier in-flight compare so stale results cannot overtake a new probe.
        self.cancel_diagnostics();
        Ok(self.cancellation.subscribe())
    }

    fn begin_quit(&self) -> bool {
        if self.quitting.swap(true, Ordering::AcqRel) {
            return false;
        }
        self.cancel_diagnostics();
        true
    }

    fn complete_quit(&self, result: Result<(), String>) -> Result<(), String> {
        match result {
            Ok(()) => {
                self.cleaned.store(true, Ordering::Release);
                Ok(())
            }
            Err(error) => {
                self.quitting.store(false, Ordering::Release);
                Err(error)
            }
        }
    }

    fn cancels_diagnostics(action: &str) -> bool {
        matches!(
            action,
            "stop"
                | "start"
                | "selectProfile"
                | "refreshProfile"
                | "removeProfile"
                | "setRules"
                | "selectNode"
                | "setMode"
                | "setTun"
                | "setProxy"
        )
    }
}

struct AppState {
    engine: Mutex<Engine>,
    lifecycle: LifecycleState,
}

#[tauri::command]
async fn command(
    app: AppHandle,
    state: State<'_, AppState>,
    action: String,
    payload: Value,
) -> Result<Value, String> {
    let url = || payload["url"].as_str().ok_or_else(|| "Enter a URL.".to_owned());
    match action.as_str() {
        "cancelCompare" => {
            state.lifecycle.cancel_diagnostics();
            Ok(Value::Null)
        }
        "quit" => {
            request_quit(app, 0);
            Ok(Value::Null)
        }
        "compare" => {
            let target = url()?.to_owned();
            let mut rx = state.lifecycle.begin_compare()?;
            let port = tokio::select! {
                biased;
                _ = rx.changed() => return Err("Comparison cancelled.".into()),
                engine = state.engine.lock() => {
                    if state.lifecycle.is_quitting() {
                        return Err("Nexora is shutting down.".into());
                    }
                    engine.proxy_port()
                }
            };
            diagnostics::compare(&target, port, rx).await
        }
        "announcement" => {
            if state.lifecycle.is_quitting() {
                return Err("Nexora is shutting down.".into());
            }
            announcements::fetch().await
        }
        "openAnnouncement" => {
            if state.lifecycle.is_quitting() {
                return Err("Nexora is shutting down.".into());
            }
            let url = announcements::action_url(url()?)?;
            app.opener()
                .open_url(url.as_str(), None::<&str>)
                .map_err(|_| "Cannot open announcement link.")?;
            Ok(Value::Null)
        }
        _ => {
            if state.lifecycle.is_quitting() {
                return Err("Nexora is shutting down.".into());
            }
            let cancels = LifecycleState::cancels_diagnostics(&action);
            if cancels {
                state.lifecycle.cancel_diagnostics();
            }
            let mut engine = state.engine.lock().await;
            if state.lifecycle.is_quitting() {
                return Err("Nexora is shutting down.".into());
            }
            let result = engine.dispatch(&action, payload).await;
            if cancels {
                state.lifecycle.cancel_diagnostics();
            }
            result
        }
    }
}

fn show(app: &AppHandle) {
    if let Some(window) = app.get_webview_window("main") {
        let _ = window.show();
        let _ = window.unminimize();
        let _ = window.set_focus();
    }
}

fn request_quit(app: AppHandle, exit_code: i32) {
    let state = app.state::<AppState>();
    if !state.lifecycle.begin_quit() {
        return;
    }
    tauri::async_runtime::spawn(async move {
        let state = app.state::<AppState>();
        let result = state.engine.lock().await.shutdown().await;
        match state.lifecycle.complete_quit(result) {
            Ok(()) => {
                let _ = app.remove_tray_by_id(TRAY_ID);
                app.exit(exit_code);
            }
            Err(error) => {
                show(&app);
                use tauri_plugin_dialog::DialogExt;
                app.dialog().message(error).title("Nexora").show(|_| {});
            }
        }
    });
}

const TUN_SESSION_ARG: &str = "--tun-session";

#[derive(Debug, Clone, PartialEq, Eq)]
struct TunSession {
    app_data_dir: PathBuf,
    resource_dir: PathBuf,
    working_dir: PathBuf,
    webview_data_dir: PathBuf,
}

fn has_tun_session_arg<I, S>(args: I) -> bool
where
    I: IntoIterator<Item = S>,
    S: AsRef<OsStr>,
{
    args.into_iter()
        .any(|arg| arg.as_ref() == OsStr::new(TUN_SESSION_ARG))
}

fn is_webview2_env_key(key: &OsStr) -> bool {
    let s = key.to_string_lossy();
    s.as_bytes().len() >= 9 && s.as_bytes()[..9].eq_ignore_ascii_case(b"WEBVIEW2_")
}

fn clear_webview2_env_overrides() {
    let keys: Vec<OsString> = std::env::vars_os()
        .filter_map(|(k, _)| is_webview2_env_key(&k).then_some(k))
        .collect();
    for key in keys {
        std::env::remove_var(&key);
    }
}

fn is_reparse_or_symlink(meta: &fs::Metadata) -> bool {
    if meta.file_type().is_symlink() {
        return true;
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x0400;
        if meta.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT != 0 {
            return true;
        }
    }
    false
}

fn paths_equal(a: &Path, b: &Path) -> bool {
    let mut ac = a.components();
    let mut bc = b.components();
    loop {
        match (ac.next(), bc.next()) {
            (Some(x), Some(y)) => {
                #[cfg(windows)]
                let same = x
                    .as_os_str()
                    .to_string_lossy()
                    .eq_ignore_ascii_case(&y.as_os_str().to_string_lossy());
                #[cfg(not(windows))]
                let same = x == y;
                if !same {
                    return false;
                }
            }
            (None, None) => return true,
            _ => return false,
        }
    }
}

fn ensure_protected_subdir(parent: &Path, name: &str) -> Result<PathBuf, String> {
    let path = parent.join(name);
    if let Err(err) = fs::create_dir(&path) {
        if err.kind() != std::io::ErrorKind::AlreadyExists {
            return Err(format!(
                "Failed to create protected directory {}: {err}",
                path.display()
            ));
        }
    }
    let meta = fs::symlink_metadata(&path)
        .map_err(|err| format!("Failed to inspect protected directory {}: {err}", path.display()))?;
    if is_reparse_or_symlink(&meta) || !meta.file_type().is_dir() {
        return Err(format!(
            "Protected directory must be a real directory without reparse points: {}",
            path.display()
        ));
    }
    let canon_parent = fs::canonicalize(parent)
        .map_err(|err| format!("Failed to canonicalize {}: {err}", parent.display()))?;
    let canon_path = fs::canonicalize(&path)
        .map_err(|err| format!("Failed to canonicalize {}: {err}", path.display()))?;
    if !paths_equal(&canon_path, &canon_parent.join(name)) {
        return Err(format!(
            "Protected directory escapes root: {}",
            path.display()
        ));
    }
    Ok(path)
}

fn prepare_tun_session_from_paths(paths: &tun_paths::ProtectedTunPaths) -> Result<TunSession, String> {
    let data_root = paths.ensure_data_dir()?.to_path_buf();
    let app_data_dir = ensure_protected_subdir(&data_root, "app")?;
    let webview_data_dir = ensure_protected_subdir(&data_root, "webview2")?;
    Ok(TunSession {
        app_data_dir,
        resource_dir: paths.install_root.clone(),
        working_dir: data_root,
        webview_data_dir,
    })
}

fn require_elevated_tun_session() -> Result<(), String> {
    if !system::is_elevated() {
        return Err(concat!(
            "TUN mode requires launching the Program Files installation of Nexora as Administrator with --tun-session.\n\n",
            "If Nexora is already running in normal mode, quit it from the system tray first."
        )
        .into());
    }
    Ok(())
}

fn init_tun_session() -> Result<TunSession, String> {
    require_elevated_tun_session()?;
    let paths = tun_paths::protected_tun_paths()?;
    let session = prepare_tun_session_from_paths(&paths)?;
    clear_webview2_env_overrides();
    std::env::set_current_dir(&session.working_dir).map_err(|err| {
        format!(
            "Failed to switch to protected working directory {}: {err}",
            session.working_dir.display()
        )
    })?;
    Ok(session)
}

fn main() {
    let is_tun_session = has_tun_session_arg(std::env::args_os().skip(1));
    let (tun_session, instance_guard) = if is_tun_session {
        if let Err(err) = require_elevated_tun_session() {
            instance::report_startup_error("Nexora TUN Session", &err);
            std::process::exit(1);
        }
        let guard = match instance::acquire(instance::InstanceMode::TunSession) {
            Ok(guard) => guard,
            Err(err) => {
                instance::report_startup_error("Nexora TUN Session", &err.user_message());
                std::process::exit(1);
            }
        };
        let session = match init_tun_session() {
            Ok(session) => session,
            Err(err) => {
                drop(guard);
                instance::report_startup_error(
                    "Nexora TUN Session",
                    &format!("Nexora TUN session startup failed:\n\n{err}"),
                );
                std::process::exit(1);
            }
        };
        (Some(session), guard)
    } else {
        let guard = match instance::acquire(instance::InstanceMode::Normal) {
            Ok(guard) => guard,
            Err(err) => {
                instance::report_startup_error("Nexora", &err.user_message());
                std::process::exit(1);
            }
        };
        (None, guard)
    };

    let mut builder = tauri::Builder::default();
    if !is_tun_session {
        builder = builder.plugin(tauri_plugin_single_instance::init(|app, args, _| {
            show(app);
            if has_tun_session_arg(args.iter().skip(1)) {
                use tauri_plugin_dialog::DialogExt;
                app.dialog()
                    .message(instance::StartupBlock::NormalRunning.user_message())
                    .title("Nexora TUN Session")
                    .show(|_| {});
            }
        }));
    }

    let app = match builder
        .plugin(tauri_plugin_opener::init())
        .plugin(tauri_plugin_dialog::init())
        .invoke_handler(tauri::generate_handler![command])
        .setup(move |app| {
            let handle = app.handle();
            let engine = match &tun_session {
                Some(tun) => Engine::new_tun_session(
                    tun.app_data_dir.clone(),
                    tun.resource_dir.clone(),
                ),
                None => Engine::new(
                    handle.path().app_local_data_dir()?,
                    handle.path().resource_dir()?,
                ),
            }
            .map_err(std::io::Error::other)?;
            app.manage(AppState {
                engine: Mutex::new(engine),
                lifecycle: LifecycleState::new(),
            });
            let mut main_window = tauri::WebviewWindowBuilder::from_config(
                app,
                &app.config().app.windows[0],
            )?;
            if let Some(tun) = &tun_session {
                main_window = main_window.data_directory(tun.webview_data_dir.clone());
            }
            main_window.build()?;
            let (open_text, exit_text) = tray_labels(&sys_locale::get_locale().unwrap_or_default());
            let open = MenuItem::with_id(app, "show", open_text, true, None::<&str>)?;
            let quit = MenuItem::with_id(app, "quit", exit_text, true, None::<&str>)?;
            let menu = Menu::with_items(app, &[&open, &quit])?;
            TrayIconBuilder::with_id(TRAY_ID)
                .tooltip("Nexora")
                .icon(tauri::image::Image::from_bytes(include_bytes!(
                    "../icons/icon.png"
                ))?)
                .menu(&menu)
                .show_menu_on_left_click(false)
                .on_menu_event(|app, event| match event.id.as_ref() {
                    "show" => show(app),
                    "quit" => request_quit(app.clone(), 0),
                    _ => {}
                })
                .on_tray_icon_event(|tray, event| {
                    if matches!(
                        event,
                        TrayIconEvent::Click {
                            button: MouseButton::Left,
                            button_state: MouseButtonState::Up,
                            ..
                        }
                    ) {
                        show(tray.app_handle());
                    }
                })
                .build(app)?;
            Ok(())
        })
        .on_window_event(|window, event| {
            if let WindowEvent::CloseRequested { api, .. } = event {
                if !window.app_handle().state::<AppState>().lifecycle.is_quitting() {
                    api.prevent_close();
                    let _ = window.hide();
                }
            }
        })
        .build(tauri::generate_context!())
    {
        Ok(app) => app,
        Err(err) => {
            drop(instance_guard);
            if is_tun_session {
                instance::report_startup_error(
                    "Nexora TUN Session",
                    &format!("Nexora TUN session startup failed:\n\n{err}"),
                );
            } else {
                eprintln!("Nexora startup failed: {err}");
            }
            std::process::exit(1);
        }
    };
    app.run(|app, event| {
        if let RunEvent::ExitRequested { code, api, .. } = event {
            if !app.state::<AppState>().lifecycle.is_cleaned() {
                api.prevent_exit();
                request_quit(app.clone(), code.unwrap_or(0));
            }
        }
    });
    drop(instance_guard);
}

fn tray_labels(locale: &str) -> (&'static str, &'static str) {
    let locale = locale.to_ascii_lowercase();
    match locale.split(['-', '_']).next().unwrap_or("") {
        "zh" if locale.contains("tw") || locale.contains("hk") || locale.contains("hant") => {
            ("開啟 Nexora", "結束")
        }
        "zh" => ("打开 Nexora", "退出"),
        "ja" => ("Nexora を開く", "終了"),
        "fr" => ("Ouvrir Nexora", "Quitter"),
        "ru" => ("Открыть Nexora", "Выйти"),
        "es" => ("Abrir Nexora", "Salir"),
        "pt" => ("Abrir Nexora", "Sair"),
        _ => ("Open Nexora", "Quit"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tray_labels_handle_hyphen_and_underscore_locales() {
        assert_eq!(tray_labels("en-US"), ("Open Nexora", "Quit"));
        assert_eq!(tray_labels("zh-CN"), ("打开 Nexora", "退出"));
        assert_eq!(tray_labels("zh_TW"), ("開啟 Nexora", "結束"));
        assert_eq!(tray_labels("zh-Hant-HK"), ("開啟 Nexora", "結束"));
        assert_eq!(tray_labels("ja_JP"), ("Nexora を開く", "終了"));
        assert_eq!(tray_labels("fr-FR"), ("Ouvrir Nexora", "Quitter"));
        assert_eq!(tray_labels(""), ("Open Nexora", "Quit"));
    }

    #[test]
    fn lifecycle_quit_is_idempotent_and_recovers_on_shutdown_error() {
        let lifecycle = LifecycleState::new();
        assert!(!lifecycle.is_quitting());
        assert!(!lifecycle.is_cleaned());

        assert!(lifecycle.begin_quit());
        assert!(lifecycle.is_quitting());
        assert!(!lifecycle.begin_quit(), "duplicate quit must be ignored");

        let err = lifecycle
            .complete_quit(Err("proxy restore failed".into()))
            .unwrap_err();
        assert_eq!(err, "proxy restore failed");
        assert!(!lifecycle.is_quitting(), "failed quit must unlock retry");
        assert!(!lifecycle.is_cleaned());

        assert!(lifecycle.begin_quit());
        lifecycle.complete_quit(Ok(())).unwrap();
        assert!(lifecycle.is_quitting(), "cleaned quit keeps commands closed");
        assert!(lifecycle.is_cleaned());
    }

    #[test]
    fn lifecycle_cancels_prior_compares_and_blocks_during_quit() {
        let lifecycle = LifecycleState::new();
        let rx1 = lifecycle.begin_compare().unwrap();
        assert!(!rx1.has_changed().unwrap());

        let rx2 = lifecycle.begin_compare().unwrap();
        assert!(rx1.has_changed().unwrap(), "new compare must cancel prior compare");
        assert!(!rx2.has_changed().unwrap());

        assert!(LifecycleState::cancels_diagnostics("selectNode"));
        assert!(LifecycleState::cancels_diagnostics("setMode"));
        assert!(LifecycleState::cancels_diagnostics("setTun"));
        assert!(LifecycleState::cancels_diagnostics("stop"));
        assert!(!LifecycleState::cancels_diagnostics("status"));

        assert!(lifecycle.begin_quit());
        assert!(rx2.has_changed().unwrap(), "quit must cancel in-flight compare");
        assert!(lifecycle.begin_compare().is_err(), "compare blocked while quitting");
    }

    #[test]
    fn tauri_security_config_and_capabilities_are_bounded() {
        let conf: Value = serde_json::from_str(include_str!("../tauri.conf.json")).unwrap();
        assert_eq!(conf["app"]["withGlobalTauri"], Value::Bool(false));
        assert_eq!(conf["app"]["windows"][0]["create"], Value::Bool(false));

        let csp = conf["app"]["security"]["csp"].as_str().unwrap();
        assert!(csp.contains("default-src 'self'"));
        assert!(csp.contains("script-src 'self'"));
        assert!(csp.contains("connect-src 'self' ipc: http://ipc.localhost"));
        assert!(csp.contains("object-src 'none'"));
        assert!(csp.contains("frame-src 'none'"));
        assert!(csp.contains("form-action 'none'"));
        assert!(csp.contains("base-uri 'none'"));
        assert!(!csp.contains("unsafe-eval"));
        assert!(!csp.contains('*'));
        assert!(!csp.contains("https:"));

        let resources = conf["bundle"]["resources"].as_array().unwrap();
        for required in [
            "runtime/mihomo.exe",
            "runtime/wintun.dll",
            "runtime/geoip.metadb",
            "runtime/geosite.dat",
            "runtime/Mihomo-LICENSE.txt",
            "runtime/Wintun-LICENSE.txt",
            "runtime/GeoIP-LICENSE.txt",
            "runtime/GeoSite-LICENSE.txt",
        ] {
            assert!(
                resources.iter().any(|v| v.as_str() == Some(required)),
                "missing bundled resource {required}"
            );
        }

        let cap: Value = serde_json::from_str(include_str!("../capabilities/main.json")).unwrap();
        assert_eq!(cap["local"], Value::Bool(true));
        assert_eq!(cap["windows"], serde_json::json!(["main"]));
        let perms: Vec<&str> = cap["permissions"]
            .as_array()
            .unwrap()
            .iter()
            .map(|v| v.as_str().unwrap())
            .collect();
        assert_eq!(perms, vec!["core:event:default"]);
    }

    #[test]
    fn tun_session_arg_and_webview2_env_cleanup() {
        assert!(!has_tun_session_arg(["--other", "tun-session"]));
        assert!(has_tun_session_arg(["--tun-session"]));
        assert!(has_tun_session_arg(["--foo", "--tun-session"]));

        assert!(is_webview2_env_key(OsStr::new("WEBVIEW2_USER_DATA_FOLDER")));
        assert!(is_webview2_env_key(OsStr::new(
            "webview2_additional_browser_arguments"
        )));
        assert!(!is_webview2_env_key(OsStr::new("NEXORA_SMOKE")));

        std::env::set_var("WEBVIEW2_TEST_OVERRIDE_A", "1");
        std::env::set_var("webview2_test_override_b", "2");
        std::env::set_var("NEXORA_KEEP_ENV_TEST", "keep");
        clear_webview2_env_overrides();
        assert!(std::env::var_os("WEBVIEW2_TEST_OVERRIDE_A").is_none());
        assert!(std::env::var_os("webview2_test_override_b").is_none());
        assert_eq!(
            std::env::var_os("NEXORA_KEEP_ENV_TEST"),
            Some(OsString::from("keep"))
        );
        std::env::remove_var("NEXORA_KEEP_ENV_TEST");
    }

    #[test]
    fn prepare_tun_session_creates_protected_dirs() {
        let base = fs::canonicalize(std::env::temp_dir()).unwrap().join(format!(
            "nexora-main-tun-test-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&base);
        let pf = base.join("Program Files");
        let install = pf.join(tun_paths::INSTALL_DIR_NAME);
        fs::create_dir_all(install.join("runtime")).unwrap();
        let exe = install.join("Nexora.exe");
        fs::write(&exe, b"stub").unwrap();

        let paths = tun_paths::resolve_protected_paths_in(&pf, &exe).unwrap();
        let session = prepare_tun_session_from_paths(&paths).unwrap();
        assert_eq!(session.resource_dir, paths.install_root);
        assert_eq!(session.working_dir, paths.data_dir);
        assert_eq!(session.app_data_dir, paths.data_dir.join("app"));
        assert_eq!(session.webview_data_dir, paths.data_dir.join("webview2"));
        assert!(session.app_data_dir.is_dir());
        assert!(session.webview_data_dir.is_dir());

        let _ = fs::remove_dir_all(&base);
    }

    #[cfg(not(windows))]
    #[test]
    fn init_tun_session_rejects_non_elevated_process() {
        let err = init_tun_session().unwrap_err();
        assert!(err.contains("Administrator"), "got: {err}");
    }
}
