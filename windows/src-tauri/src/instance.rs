//! Fail-closed cross-mode instance coordination and native startup error display.

#![cfg_attr(not(windows), allow(dead_code))]

#[cfg(windows)]
use std::ptr;

#[cfg(windows)]
use windows_sys::Win32::Foundation::{
    CloseHandle, GetLastError, ERROR_ACCESS_DENIED, ERROR_ALREADY_EXISTS, ERROR_FILE_NOT_FOUND,
    FALSE, HANDLE,
};
#[cfg(windows)]
use windows_sys::Win32::Storage::FileSystem::SYNCHRONIZE;
#[cfg(windows)]
use windows_sys::Win32::System::Threading::{CreateMutexW, OpenMutexW};
#[cfg(windows)]
use windows_sys::Win32::UI::WindowsAndMessaging::{
    MessageBoxW, MB_ICONERROR, MB_OK, MB_SETFOREGROUND, MB_TOPMOST,
};

pub const NORMAL_MUTEX_NAME: &str = r"Local\com.maxchang.nexora.windows.instance.normal.v1";
pub const TUN_MUTEX_NAME: &str = r"Local\com.maxchang.nexora.windows.instance.tun.v1";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InstanceMode {
    Normal,
    TunSession,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum StartupBlock {
    NormalRunning,
    TunRunning,
    TunAlreadyRunning,
    NormalAccessDenied,
    CoordinationFailed { detail: String },
}

impl StartupBlock {
    pub fn user_message(&self) -> String {
        match self {
            Self::NormalRunning => concat!(
                "Nexora is already running in normal mode (check the system tray).\n\n",
                "Quit the Nexora tray app first, then launch the Program Files installation ",
                "of Nexora as Administrator with --tun-session."
            )
            .to_owned(),
            Self::TunRunning => concat!(
                "Nexora is already running in Administrator TUN mode (check the system tray).\n\n",
                "Quit the elevated Nexora tray app first before starting normal mode."
            )
            .to_owned(),
            Self::TunAlreadyRunning => concat!(
                "An elevated Nexora TUN session is already running (check the system tray).\n\n",
                "Open it from the system tray, or quit the existing tray app before starting ",
                "a new --tun-session."
            )
            .to_owned(),
            Self::NormalAccessDenied => concat!(
                "Nexora is already running with different privileges (check the system tray).\n\n",
                "Quit the existing Nexora tray app first."
            )
            .to_owned(),
            Self::CoordinationFailed { detail } => format!(
                "Nexora could not verify whether another Nexora instance is already running ({detail}).\n\n\
                 Quit any running Nexora tray app and try again."
            ),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ProbeStatus {
    NotFound,
    Active,
    Error(u32),
}

#[derive(Debug, PartialEq, Eq)]
enum CreateStatus<H> {
    Created(H),
    AlreadyExists(H),
    AccessDenied,
    Error(u32),
}

trait MutexOps {
    type Handle;

    fn probe(&self, name: &str) -> ProbeStatus;
    fn create(&self, name: &str) -> CreateStatus<Self::Handle>;
    fn close(&self, handle: Self::Handle);
}

#[cfg(windows)]
struct Win32MutexOps;

#[cfg(windows)]
fn to_wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

#[cfg(windows)]
impl MutexOps for Win32MutexOps {
    type Handle = HANDLE;

    fn probe(&self, name: &str) -> ProbeStatus {
        let wide = to_wide(name);
        unsafe {
            let handle = OpenMutexW(SYNCHRONIZE, FALSE, wide.as_ptr());
            if !handle.is_null() {
                CloseHandle(handle);
                return ProbeStatus::Active;
            }
            match GetLastError() {
                ERROR_FILE_NOT_FOUND => ProbeStatus::NotFound,
                // Under UAC split-token, an elevated mutex returns ERROR_ACCESS_DENIED
                // to an unprivileged caller; treat this as active (fail closed).
                ERROR_ACCESS_DENIED => ProbeStatus::Active,
                code => ProbeStatus::Error(code),
            }
        }
    }

    fn create(&self, name: &str) -> CreateStatus<Self::Handle> {
        let wide = to_wide(name);
        unsafe {
            let handle = CreateMutexW(ptr::null(), FALSE, wide.as_ptr());
            let err = GetLastError();
            if handle.is_null() {
                return match err {
                    ERROR_ACCESS_DENIED => CreateStatus::AccessDenied,
                    code => CreateStatus::Error(code),
                };
            }
            if err == ERROR_ALREADY_EXISTS {
                CreateStatus::AlreadyExists(handle)
            } else {
                CreateStatus::Created(handle)
            }
        }
    }

    fn close(&self, handle: Self::Handle) {
        if !handle.is_null() {
            unsafe {
                CloseHandle(handle);
            }
        }
    }
}

fn acquire_with<O: MutexOps>(
    ops: &O,
    mode: InstanceMode,
    normal_name: &str,
    tun_name: &str,
) -> Result<O::Handle, StartupBlock> {
    match mode {
        InstanceMode::TunSession => {
            match ops.probe(normal_name) {
                ProbeStatus::NotFound => {}
                ProbeStatus::Active => return Err(StartupBlock::NormalRunning),
                ProbeStatus::Error(code) => {
                    return Err(StartupBlock::CoordinationFailed {
                        detail: format!("Win32 error {code}"),
                    });
                }
            }
            let handle = match ops.create(tun_name) {
                CreateStatus::Created(h) => h,
                CreateStatus::AlreadyExists(h) => {
                    ops.close(h);
                    return Err(StartupBlock::TunAlreadyRunning);
                }
                CreateStatus::AccessDenied => return Err(StartupBlock::TunAlreadyRunning),
                CreateStatus::Error(code) => {
                    return Err(StartupBlock::CoordinationFailed {
                        detail: format!("Win32 error {code}"),
                    });
                }
            };
            // Re-probe after acquiring the TUN mutex to close simultaneous-launch races.
            match ops.probe(normal_name) {
                ProbeStatus::NotFound => Ok(handle),
                ProbeStatus::Active => {
                    ops.close(handle);
                    Err(StartupBlock::NormalRunning)
                }
                ProbeStatus::Error(code) => {
                    ops.close(handle);
                    Err(StartupBlock::CoordinationFailed {
                        detail: format!("Win32 error {code}"),
                    })
                }
            }
        }
        InstanceMode::Normal => {
            match ops.probe(tun_name) {
                ProbeStatus::NotFound => {}
                ProbeStatus::Active => return Err(StartupBlock::TunRunning),
                ProbeStatus::Error(code) => {
                    return Err(StartupBlock::CoordinationFailed {
                        detail: format!("Win32 error {code}"),
                    });
                }
            }
            // Keep the handle open even on AlreadyExists so same-mode duplicate activation
            // can proceed via tauri-plugin-single-instance without dropping coordination
            // if the primary exits mid-handoff.
            let handle = match ops.create(normal_name) {
                CreateStatus::Created(h) | CreateStatus::AlreadyExists(h) => h,
                CreateStatus::AccessDenied => return Err(StartupBlock::NormalAccessDenied),
                CreateStatus::Error(code) => {
                    return Err(StartupBlock::CoordinationFailed {
                        detail: format!("Win32 error {code}"),
                    });
                }
            };
            // Re-probe after acquiring the normal mutex to close simultaneous-launch races.
            match ops.probe(tun_name) {
                ProbeStatus::NotFound => Ok(handle),
                ProbeStatus::Active => {
                    ops.close(handle);
                    Err(StartupBlock::TunRunning)
                }
                ProbeStatus::Error(code) => {
                    ops.close(handle);
                    Err(StartupBlock::CoordinationFailed {
                        detail: format!("Win32 error {code}"),
                    })
                }
            }
        }
    }
}

fn check_normal_absent_with<O: MutexOps>(ops: &O, normal_name: &str) -> Result<(), String> {
    match ops.probe(normal_name) {
        ProbeStatus::NotFound => Ok(()),
        ProbeStatus::Active => Err(
            "Cannot enable TUN mode while Nexora is still running in normal mode. Quit Nexora from the system tray first."
                .into(),
        ),
        ProbeStatus::Error(code) => Err(format!(
            "Cannot verify whether normal Nexora is running (Win32 error {code}). Quit any running Nexora tray app first."
        )),
    }
}

pub struct InstanceGuard {
    #[cfg(windows)]
    handle: HANDLE,
}

#[cfg(windows)]
impl Drop for InstanceGuard {
    fn drop(&mut self) {
        if !self.handle.is_null() {
            unsafe {
                CloseHandle(self.handle);
            }
            self.handle = ptr::null_mut();
        }
    }
}

pub fn acquire(mode: InstanceMode) -> Result<InstanceGuard, StartupBlock> {
    #[cfg(windows)]
    {
        let handle = acquire_with(&Win32MutexOps, mode, NORMAL_MUTEX_NAME, TUN_MUTEX_NAME)?;
        Ok(InstanceGuard { handle })
    }
    #[cfg(not(windows))]
    {
        let _ = mode;
        Ok(InstanceGuard {})
    }
}

/// Fail-closed runtime check used before enabling or starting TUN mode.
pub fn ensure_no_normal_instance_running() -> Result<(), String> {
    #[cfg(windows)]
    {
        check_normal_absent_with(&Win32MutexOps, NORMAL_MUTEX_NAME)
    }
    #[cfg(not(windows))]
    {
        Ok(())
    }
}

/// Reports a startup error to stderr and, on Windows, displays a native modal dialog so
/// errors remain visible even under release `windows_subsystem = "windows"`.
pub fn report_startup_error(title: &str, message: &str) {
    eprintln!("{title}: {message}");
    #[cfg(windows)]
    {
        let wide_title = to_wide(title);
        let wide_message = to_wide(message);
        unsafe {
            MessageBoxW(
                ptr::null_mut(),
                wide_message.as_ptr(),
                wide_title.as_ptr(),
                MB_OK | MB_ICONERROR | MB_SETFOREGROUND | MB_TOPMOST,
            );
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::RefCell;
    use std::collections::HashMap;

    #[derive(Clone, Copy, PartialEq, Eq)]
    enum MockEntry {
        Accessible(usize),
        AccessDenied,
    }

    #[derive(Default)]
    struct MockMutexOps {
        entries: RefCell<HashMap<String, MockEntry>>,
        probe_error: RefCell<Option<(String, u32)>>,
        create_error: RefCell<Option<(String, u32)>>,
        /// Injects an entry for `target` after `trigger` is created (to simulate a race).
        race_on_create: RefCell<Option<(String, String, MockEntry)>>,
        closed: RefCell<Vec<String>>,
    }

    impl MockMutexOps {
        fn insert(&self, name: &str, entry: MockEntry) {
            self.entries.borrow_mut().insert(name.to_owned(), entry);
        }

        fn is_held(&self, name: &str) -> bool {
            self.entries.borrow().contains_key(name)
        }
    }

    impl MutexOps for MockMutexOps {
        type Handle = String;

        fn probe(&self, name: &str) -> ProbeStatus {
            if let Some((target, code)) = self.probe_error.borrow().as_ref() {
                if target == name {
                    return ProbeStatus::Error(*code);
                }
            }
            match self.entries.borrow().get(name) {
                None => ProbeStatus::NotFound,
                Some(MockEntry::Accessible(_)) | Some(MockEntry::AccessDenied) => {
                    ProbeStatus::Active
                }
            }
        }

        fn create(&self, name: &str) -> CreateStatus<Self::Handle> {
            if let Some((target, code)) = self.create_error.borrow().as_ref() {
                if target == name {
                    return CreateStatus::Error(*code);
                }
            }
            let status = {
                let mut map = self.entries.borrow_mut();
                match map.get_mut(name) {
                    None => {
                        map.insert(name.to_owned(), MockEntry::Accessible(1));
                        CreateStatus::Created(name.to_owned())
                    }
                    Some(MockEntry::Accessible(count)) => {
                        *count += 1;
                        CreateStatus::AlreadyExists(name.to_owned())
                    }
                    Some(MockEntry::AccessDenied) => CreateStatus::AccessDenied,
                }
            };
            if let Some((trigger, target, entry)) = self.race_on_create.borrow_mut().take() {
                if trigger == name {
                    self.entries.borrow_mut().insert(target, entry);
                }
            }
            status
        }

        fn close(&self, handle: Self::Handle) {
            self.closed.borrow_mut().push(handle.clone());
            let mut map = self.entries.borrow_mut();
            if let Some(MockEntry::Accessible(count)) = map.get_mut(&handle) {
                *count -= 1;
                if *count == 0 {
                    map.remove(&handle);
                }
            }
        }
    }

    const N: &str = "normal";
    const T: &str = "tun";

    #[test]
    fn tun_session_fails_closed_when_normal_is_running() {
        let ops = MockMutexOps::default();
        let normal = acquire_with(&ops, InstanceMode::Normal, N, T).unwrap();

        let err = acquire_with(&ops, InstanceMode::TunSession, N, T).unwrap_err();
        assert_eq!(err, StartupBlock::NormalRunning);
        assert!(err.user_message().contains("tray"));
        assert!(err.user_message().contains("--tun-session"));
        assert!(!ops.is_held(T), "failed TUN launch must not leave TUN mutex behind");

        ops.close(normal);
    }

    #[test]
    fn normal_fails_closed_when_elevated_tun_mutex_returns_access_denied() {
        let ops = MockMutexOps::default();
        // Simulate elevated TUN session mutex under UAC split-token.
        ops.insert(T, MockEntry::AccessDenied);

        let err = acquire_with(&ops, InstanceMode::Normal, N, T).unwrap_err();
        assert_eq!(err, StartupBlock::TunRunning);
        assert!(err.user_message().contains("Administrator TUN"));
        assert!(err.user_message().contains("tray"));
        assert!(!ops.is_held(N), "blocked normal launch must not leave normal mutex behind");
    }

    #[test]
    fn normal_fails_closed_when_elevated_normal_mutex_returns_access_denied() {
        let ops = MockMutexOps::default();
        ops.insert(N, MockEntry::AccessDenied);

        let err = acquire_with(&ops, InstanceMode::Normal, N, T).unwrap_err();
        assert_eq!(err, StartupBlock::NormalAccessDenied);
        assert!(err.user_message().contains("tray"));
    }

    #[test]
    fn normal_duplicate_is_allowed_for_single_instance_activation() {
        let ops = MockMutexOps::default();
        let first = acquire_with(&ops, InstanceMode::Normal, N, T).unwrap();
        let second = acquire_with(&ops, InstanceMode::Normal, N, T).unwrap();
        // Dropping the duplicate keeps the primary's mutex held.
        ops.close(second);
        assert!(ops.is_held(N));
        ops.close(first);
        assert!(!ops.is_held(N));
    }

    #[test]
    fn duplicate_tun_session_is_rejected_exclusively() {
        let ops = MockMutexOps::default();
        let first = acquire_with(&ops, InstanceMode::TunSession, N, T).unwrap();

        let err = acquire_with(&ops, InstanceMode::TunSession, N, T).unwrap_err();
        assert_eq!(err, StartupBlock::TunAlreadyRunning);
        assert!(err.user_message().contains("tray"));
        assert!(ops.is_held(T), "primary TUN mutex must remain held");

        ops.close(first);
        assert!(!ops.is_held(T));
    }

    #[test]
    fn simultaneous_cross_mode_race_rolls_back_own_handle_and_fails_closed() {
        // Normal acquires N, but TUN appears before re-probe -> N must be closed and fail.
        let ops = MockMutexOps::default();
        *ops.race_on_create.borrow_mut() =
            Some((N.to_owned(), T.to_owned(), MockEntry::AccessDenied));
        let err = acquire_with(&ops, InstanceMode::Normal, N, T).unwrap_err();
        assert_eq!(err, StartupBlock::TunRunning);
        assert!(!ops.is_held(N), "normal handle must be released on race rollback");

        // TUN acquires T, but Normal appears before re-probe -> T must be closed and fail.
        let ops = MockMutexOps::default();
        *ops.race_on_create.borrow_mut() =
            Some((T.to_owned(), N.to_owned(), MockEntry::Accessible(1)));
        let err = acquire_with(&ops, InstanceMode::TunSession, N, T).unwrap_err();
        assert_eq!(err, StartupBlock::NormalRunning);
        assert!(!ops.is_held(T), "TUN handle must be released on race rollback");
    }

    #[test]
    fn unexpected_os_errors_fail_closed_and_runtime_normal_check_blocks_tun() {
        let ops = MockMutexOps::default();
        *ops.probe_error.borrow_mut() = Some((N.to_owned(), 1234));
        let err = acquire_with(&ops, InstanceMode::TunSession, N, T).unwrap_err();
        assert!(matches!(err, StartupBlock::CoordinationFailed { .. }));
        assert!(check_normal_absent_with(&ops, N).is_err());

        *ops.probe_error.borrow_mut() = None;
        assert!(check_normal_absent_with(&ops, N).is_ok());
        ops.insert(N, MockEntry::AccessDenied);
        let err = check_normal_absent_with(&ops, N).unwrap_err();
        assert!(err.contains("normal mode") && err.contains("tray"));
    }

    #[cfg(windows)]
    #[test]
    fn win32_mutex_coordination_blocks_cross_mode_and_releases_on_close() {
        let pid = std::process::id();
        let n = format!(r"Local\nexora-test-normal-{pid}");
        let t = format!(r"Local\nexora-test-tun-{pid}");

        let normal = acquire_with(&Win32MutexOps, InstanceMode::Normal, &n, &t).unwrap();
        assert_eq!(
            acquire_with(&Win32MutexOps, InstanceMode::TunSession, &n, &t).unwrap_err(),
            StartupBlock::NormalRunning
        );
        assert!(check_normal_absent_with(&Win32MutexOps, &n).is_err());

        // Same-mode normal duplicate succeeds for single-instance handoff.
        let normal_dup = acquire_with(&Win32MutexOps, InstanceMode::Normal, &n, &t).unwrap();
        Win32MutexOps.close(normal_dup);
        assert!(check_normal_absent_with(&Win32MutexOps, &n).is_err());

        Win32MutexOps.close(normal);
        assert!(check_normal_absent_with(&Win32MutexOps, &n).is_ok());

        let tun = acquire_with(&Win32MutexOps, InstanceMode::TunSession, &n, &t).unwrap();
        assert_eq!(
            acquire_with(&Win32MutexOps, InstanceMode::Normal, &n, &t).unwrap_err(),
            StartupBlock::TunRunning
        );
        assert_eq!(
            acquire_with(&Win32MutexOps, InstanceMode::TunSession, &n, &t).unwrap_err(),
            StartupBlock::TunAlreadyRunning
        );
        Win32MutexOps.close(tun);
    }
}
