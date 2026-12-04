//! Validated Program Files paths for elevated Windows TUN execution.
//!
//! Security model distinction:
//! - Install parent (`<ProgramFiles>\Nexora` and `<ProgramFiles>\Nexora\runtime`): relies on
//!   Windows Program Files inherited ACLs (administrator-only write; standard users may read/execute).
//! - Elevated data directory (`<ProgramFiles>\Nexora\tun-data`): does NOT rely on inherited
//!   Program Files read permissions. On Windows, `ensure_data_dir` creates and verifies a
//!   protected (non-inheriting) admin-only ACL via `tun_acl` (SYSTEM and BUILTIN\Administrators
//!   full control only, owned by BUILTIN\Administrators).

use std::fs;
use std::io;
use std::path::{Component, Path, PathBuf};

#[cfg(windows)]
#[path = "tun_acl.rs"]
mod tun_acl;

pub const INSTALL_DIR_NAME: &str = "Nexora";
pub const PROTECTED_DATA_DIR_NAME: &str = "tun-data";
pub const RUNTIME_SUBPATH: [&str; 1] = ["runtime"];

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProtectedTunPaths {
    pub install_root: PathBuf,
    pub data_dir: PathBuf,
    pub runtime_dir: PathBuf,
}

impl ProtectedTunPaths {
    /// Creates or validates the elevated data directory beneath the verified installation
    /// root, enforcing a protected admin-only ACL on Windows and rejecting reparse points
    /// both before ACL inspection/creation and after creation.
    pub fn ensure_data_dir(&self) -> Result<&Path, String> {
        verify_chain(&self.install_root, true, "installation path")?;

        // Reject reparse points and non-directories before inspecting ACLs or creating.
        match inspect_entry(&self.data_dir)? {
            EntryKind::Missing | EntryKind::Dir => {}
            EntryKind::ReparsePoint => {
                return Err(format!(
                    "protected data path contains reparse point: {}",
                    self.data_dir.display()
                ));
            }
            EntryKind::File => {
                return Err(format!(
                    "protected data path must be a directory, found file: {}",
                    self.data_dir.display()
                ));
            }
        }

        #[cfg(windows)]
        {
            tun_acl::ensure_admin_directory(&self.data_dir)?;
        }

        #[cfg(not(windows))]
        {
            if let Err(err) = fs::create_dir(&self.data_dir) {
                if err.kind() != io::ErrorKind::AlreadyExists {
                    return Err(format!(
                        "failed to create protected data directory {}: {err}",
                        self.data_dir.display()
                    ));
                }
            }
        }

        verify_chain(&self.data_dir, true, "protected data path")?;
        let canon_install = canonicalize_checked(&self.install_root, "installation path")?;
        let canon_data = canonicalize_checked(&self.data_dir, "protected data path")?;
        let expected_data = canon_install.join(PROTECTED_DATA_DIR_NAME);
        if !paths_equal(&canon_data, &expected_data) {
            return Err(format!(
                "protected data path escapes installation root: {}",
                self.data_dir.display()
            ));
        }
        Ok(self.data_dir.as_path())
    }
}

/// Returns the validated elevated TUN data directory beneath `<ProgramFiles>\Nexora`,
/// paired with `<ProgramFiles>\Nexora\runtime`.
pub fn protected_root() -> Result<PathBuf, String> {
    protected_tun_paths().map(|paths| paths.data_dir)
}

/// Validates and returns the exact installed root `<ProgramFiles>\Nexora`,
/// its elevated data directory, and its paired `runtime` directory.
pub fn protected_tun_paths() -> Result<ProtectedTunPaths, String> {
    #[cfg(windows)]
    {
        let program_files = query_program_files_dir()?;
        let current_exe = std::env::current_exe()
            .map_err(|err| format!("failed to locate current executable: {err}"))?;
        resolve_protected_paths_in(&program_files, &current_exe)
    }

    #[cfg(not(windows))]
    {
        Err("protected TUN paths are only available on Windows".to_string())
    }
}

/// Core filesystem validation decoupled from Windows shell APIs for native unit testing.
pub fn resolve_protected_paths_in(
    program_files: &Path,
    current_exe: &Path,
) -> Result<ProtectedTunPaths, String> {
    validate_clean_absolute(program_files, "Program Files path")?;
    validate_clean_absolute(current_exe, "current executable path")?;

    let install_root = program_files.join(INSTALL_DIR_NAME);
    verify_chain(&install_root, true, "installation path")?;
    verify_chain(current_exe, false, "current executable path")?;

    let canon_pf = canonicalize_checked(program_files, "Program Files path")?;
    let canon_install = canonicalize_checked(&install_root, "installation path")?;
    let canon_exe = canonicalize_checked(current_exe, "current executable path")?;

    let expected_install = canon_pf.join(INSTALL_DIR_NAME);
    if !paths_equal(&canon_install, &expected_install) {
        return Err(format!(
            "installation path {} does not match exact root {}",
            install_root.display(),
            expected_install.display()
        ));
    }

    if !is_strict_descendant(&canon_install, &canon_exe) {
        return Err(format!(
            "current executable {} is outside exact installation root {}",
            current_exe.display(),
            install_root.display()
        ));
    }

    let mut runtime_dir = install_root.clone();
    let mut expected_runtime = canon_install.clone();
    for segment in RUNTIME_SUBPATH {
        runtime_dir.push(segment);
        expected_runtime.push(segment);
    }
    verify_chain(&runtime_dir, true, "runtime directory")?;
    let canon_runtime = canonicalize_checked(&runtime_dir, "runtime directory")?;
    if !paths_equal(&canon_runtime, &expected_runtime) {
        return Err(format!(
            "runtime directory escapes installation root: {}",
            runtime_dir.display()
        ));
    }

    let data_dir = install_root.join(PROTECTED_DATA_DIR_NAME);
    match inspect_entry(&data_dir)? {
        EntryKind::Missing => {}
        EntryKind::Dir => {
            let canon_data = canonicalize_checked(&data_dir, "protected data path")?;
            let expected_data = canon_install.join(PROTECTED_DATA_DIR_NAME);
            if !paths_equal(&canon_data, &expected_data) {
                return Err(format!(
                    "protected data path escapes installation root: {}",
                    data_dir.display()
                ));
            }
        }
        EntryKind::ReparsePoint => {
            return Err(format!(
                "protected data path contains reparse point: {}",
                data_dir.display()
            ));
        }
        EntryKind::File => {
            return Err(format!(
                "protected data path must be a directory, found file: {}",
                data_dir.display()
            ));
        }
    }

    Ok(ProtectedTunPaths {
        install_root,
        data_dir,
        runtime_dir,
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum EntryKind {
    Dir,
    File,
    ReparsePoint,
    Missing,
}

fn validate_clean_absolute(path: &Path, label: &str) -> Result<(), String> {
    if path.as_os_str().is_empty() || !path.is_absolute() {
        return Err(format!(
            "{label} must be an absolute path: {}",
            path.display()
        ));
    }

    #[cfg(windows)]
    {
        use std::path::Prefix;
        match path.components().next() {
            Some(Component::Prefix(prefix))
                if matches!(prefix.kind(), Prefix::Disk(_) | Prefix::VerbatimDisk(_)) => {}
            _ => {
                return Err(format!(
                    "{label} must reside on a local drive: {}",
                    path.display()
                ));
            }
        }
    }

    let mut has_normal = false;
    for comp in path.components() {
        match comp {
            Component::CurDir | Component::ParentDir => {
                return Err(format!(
                    "{label} must not contain relative segments: {}",
                    path.display()
                ));
            }
            Component::Normal(seg) if seg == "." || seg == ".." => {
                return Err(format!(
                    "{label} must not contain relative segments: {}",
                    path.display()
                ));
            }
            Component::Normal(_) => has_normal = true,
            _ => {}
        }
    }
    if !has_normal {
        return Err(format!(
            "{label} must not be a bare root path: {}",
            path.display()
        ));
    }
    Ok(())
}

fn verify_chain(path: &Path, expect_leaf_dir: bool, label: &str) -> Result<(), String> {
    let components: Vec<Component<'_>> = path.components().collect();
    let last_normal_idx = components
        .iter()
        .rposition(|comp| matches!(comp, Component::Normal(_)))
        .ok_or_else(|| format!("{label} has no path components: {}", path.display()))?;

    let mut current = PathBuf::new();
    for (idx, comp) in components.iter().enumerate() {
        current.push(comp.as_os_str());
        if !matches!(comp, Component::Normal(_)) {
            continue;
        }
        let expect_dir = if idx == last_normal_idx {
            expect_leaf_dir
        } else {
            true
        };
        match inspect_entry(&current)? {
            EntryKind::ReparsePoint => {
                return Err(format!(
                    "{label} contains reparse point: {}",
                    current.display()
                ));
            }
            EntryKind::Dir if expect_dir => {}
            EntryKind::File if !expect_dir => {}
            EntryKind::Dir => {
                return Err(format!(
                    "{label} expected file but found directory: {}",
                    current.display()
                ));
            }
            EntryKind::File => {
                return Err(format!(
                    "{label} expected directory but found file: {}",
                    current.display()
                ));
            }
            EntryKind::Missing => {
                return Err(format!("{label} does not exist: {}", current.display()));
            }
        }
    }
    Ok(())
}

fn canonicalize_checked(path: &Path, label: &str) -> Result<PathBuf, String> {
    fs::canonicalize(path)
        .map_err(|err| format!("failed to canonicalize {label} {}: {err}", path.display()))
}

fn components_match(a: Component<'_>, b: Component<'_>) -> bool {
    #[cfg(windows)]
    {
        a.as_os_str()
            .to_string_lossy()
            .eq_ignore_ascii_case(&b.as_os_str().to_string_lossy())
    }
    #[cfg(not(windows))]
    {
        a == b
    }
}

fn paths_equal(a: &Path, b: &Path) -> bool {
    let mut ac = a.components();
    let mut bc = b.components();
    loop {
        match (ac.next(), bc.next()) {
            (Some(x), Some(y)) if components_match(x, y) => continue,
            (None, None) => return true,
            _ => return false,
        }
    }
}

fn is_strict_descendant(parent: &Path, child: &Path) -> bool {
    let mut pc = parent.components();
    let mut cc = child.components();
    for p in pc.by_ref() {
        match cc.next() {
            Some(c) if components_match(p, c) => continue,
            _ => return false,
        }
    }
    cc.next().is_some()
}

#[cfg(windows)]
fn inspect_entry(path: &Path) -> Result<EntryKind, String> {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::Storage::FileSystem::{
        GetFileAttributesW, FILE_ATTRIBUTE_DIRECTORY, FILE_ATTRIBUTE_REPARSE_POINT,
        INVALID_FILE_ATTRIBUTES,
    };

    let wide: Vec<u16> = path
        .as_os_str()
        .encode_wide()
        .chain(std::iter::once(0))
        .collect();
    if wide[..wide.len() - 1].contains(&0) {
        return Err(format!("path contains interior NUL: {}", path.display()));
    }

    let attrs = unsafe { GetFileAttributesW(wide.as_ptr()) };
    if attrs == INVALID_FILE_ATTRIBUTES {
        let err = io::Error::last_os_error();
        if err.kind() == io::ErrorKind::NotFound {
            return Ok(EntryKind::Missing);
        }
        return Err(format!(
            "failed to inspect attributes for {}: {err}",
            path.display()
        ));
    }
    if attrs & FILE_ATTRIBUTE_REPARSE_POINT != 0 {
        return Ok(EntryKind::ReparsePoint);
    }
    if attrs & FILE_ATTRIBUTE_DIRECTORY != 0 {
        return Ok(EntryKind::Dir);
    }
    Ok(EntryKind::File)
}

#[cfg(not(windows))]
fn inspect_entry(path: &Path) -> Result<EntryKind, String> {
    match fs::symlink_metadata(path) {
        Ok(meta) => {
            let ft = meta.file_type();
            if ft.is_symlink() {
                Ok(EntryKind::ReparsePoint)
            } else if ft.is_dir() {
                Ok(EntryKind::Dir)
            } else if ft.is_file() {
                Ok(EntryKind::File)
            } else {
                Err(format!(
                    "unsupported filesystem entry type at {}",
                    path.display()
                ))
            }
        }
        Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(EntryKind::Missing),
        Err(err) => Err(format!(
            "failed to inspect metadata for {}: {err}",
            path.display()
        )),
    }
}

#[cfg(windows)]
fn query_program_files_dir() -> Result<PathBuf, String> {
    use std::ffi::{c_void, OsString};
    use std::os::windows::ffi::OsStringExt;
    use windows_sys::core::PWSTR;
    use windows_sys::Win32::Foundation::S_OK;
    use windows_sys::Win32::System::Com::CoTaskMemFree;
    use windows_sys::Win32::UI::Shell::{
        FOLDERID_ProgramFiles, KF_FLAG_DEFAULT, SHGetKnownFolderPath,
    };

    struct CoTaskMemGuard(PWSTR);
    impl Drop for CoTaskMemGuard {
        fn drop(&mut self) {
            if !self.0.is_null() {
                unsafe { CoTaskMemFree(self.0 as *const c_void) };
            }
        }
    }

    let mut raw: PWSTR = std::ptr::null_mut();
    let hr = unsafe {
        SHGetKnownFolderPath(
            &FOLDERID_ProgramFiles,
            KF_FLAG_DEFAULT as u32,
            std::ptr::null_mut(),
            &mut raw,
        )
    };
    let _guard = CoTaskMemGuard(raw);
    if hr != S_OK || raw.is_null() {
        return Err(format!(
            "SHGetKnownFolderPath(FOLDERID_ProgramFiles) failed (HRESULT 0x{:08X})",
            hr as u32
        ));
    }

    let mut len = 0usize;
    unsafe {
        while *raw.add(len) != 0 {
            len += 1;
        }
    }
    if len == 0 {
        return Err("SHGetKnownFolderPath(FOLDERID_ProgramFiles) returned empty path".to_string());
    }
    let slice = unsafe { std::slice::from_raw_parts(raw, len) };
    Ok(PathBuf::from(OsString::from_wide(slice)))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};

    struct TestDir {
        path: PathBuf,
    }

    impl TestDir {
        fn new(label: &str) -> Self {
            static COUNTER: AtomicU64 = AtomicU64::new(0);
            let base = fs::canonicalize(std::env::temp_dir()).expect("canonical temp dir");
            let id = COUNTER.fetch_add(1, Ordering::Relaxed);
            let path = base.join(format!(
                "nexora-tun-paths-{}-{}-{id}",
                std::process::id(),
                label
            ));
            fs::create_dir_all(&path).expect("create test temp dir");
            Self { path }
        }
    }

    impl Drop for TestDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.path);
        }
    }

    fn setup_valid_install(base: &Path, pf_name: &str) -> (PathBuf, PathBuf) {
        let pf = base.join(pf_name);
        let install = pf.join(INSTALL_DIR_NAME);
        let runtime = install.join("runtime");
        fs::create_dir_all(&runtime).expect("create runtime dir");
        let exe = install.join("Nexora.exe");
        fs::write(&exe, b"stub").expect("create stub exe");
        (pf, exe)
    }

    fn create_dir_reparse(link: &Path, target: &Path) -> bool {
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(target, link).is_ok()
        }
        #[cfg(windows)]
        {
            std::process::Command::new("cmd")
                .args(["/C", "mklink", "/J"])
                .arg(link)
                .arg(target)
                .status()
                .map(|status| status.success())
                .unwrap_or(false)
        }
    }

    #[cfg(windows)]
    fn is_current_process_elevated() -> bool {
        use windows_sys::Win32::Security::{
            CheckTokenMembership, CreateWellKnownSid, WinBuiltinAdministratorsSid, PSID,
            SECURITY_MAX_SID_SIZE,
        };

        #[repr(C, align(4))]
        struct SidBuf([u8; SECURITY_MAX_SID_SIZE as usize]);

        let mut buf = SidBuf([0u8; SECURITY_MAX_SID_SIZE as usize]);
        let mut size = SECURITY_MAX_SID_SIZE;
        let sid = buf.0.as_mut_ptr() as PSID;
        let ok = unsafe {
            CreateWellKnownSid(
                WinBuiltinAdministratorsSid,
                std::ptr::null_mut(),
                sid,
                &mut size,
            )
        };
        if ok == 0 {
            return false;
        }
        let mut is_member = 0;
        let checked = unsafe { CheckTokenMembership(std::ptr::null_mut(), sid, &mut is_member) };
        checked != 0 && is_member != 0
    }

    #[test]
    fn accepts_valid_installation_and_ensures_data_dir() {
        let tmp = TestDir::new("valid");
        let (pf, exe) = setup_valid_install(&tmp.path, "Program Files");

        let paths = resolve_protected_paths_in(&pf, &exe).expect("valid layout");
        assert_eq!(paths.install_root, pf.join(INSTALL_DIR_NAME));
        assert_eq!(
            paths.data_dir,
            pf.join(INSTALL_DIR_NAME).join(PROTECTED_DATA_DIR_NAME)
        );
        assert_eq!(
            paths.runtime_dir,
            pf.join(INSTALL_DIR_NAME).join("runtime")
        );

        #[cfg(windows)]
        if !is_current_process_elevated() {
            return;
        }

        let created = paths.ensure_data_dir().expect("create protected data dir");
        assert!(created.is_dir());

        // Second call must idempotently validate the existing protected directory.
        let ensured_again = paths
            .ensure_data_dir()
            .expect("revalidate existing protected data dir");
        assert_eq!(ensured_again, created);

        let revalidated =
            resolve_protected_paths_in(&pf, &exe).expect("valid layout with existing data dir");
        assert_eq!(revalidated, paths);
    }

    #[test]
    fn ensure_data_dir_rejects_preexisting_reparse_point() {
        let tmp = TestDir::new("ensure-reparse-data");
        let (pf, exe) = setup_valid_install(&tmp.path, "pf");
        let paths = resolve_protected_paths_in(&pf, &exe).expect("valid layout before link");

        let outside = tmp.path.join("outside_ensure_data");
        fs::create_dir_all(&outside).expect("create outside dir");
        assert!(
            create_dir_reparse(&paths.data_dir, &outside),
            "create dir reparse"
        );

        let err = paths.ensure_data_dir().unwrap_err();
        assert!(err.contains("reparse point"), "got: {err}");
    }

    #[cfg(windows)]
    #[test]
    fn ensure_data_dir_rejects_non_admin_preexisting_acl() {
        if !is_current_process_elevated() {
            return;
        }
        let tmp = TestDir::new("weak-acl-data");
        let (pf, exe) = setup_valid_install(&tmp.path, "Program Files");
        let paths = resolve_protected_paths_in(&pf, &exe).expect("valid layout");

        // Pre-create with inherited temp-dir permissions instead of protected admin-only ACL.
        fs::create_dir(&paths.data_dir).expect("create weak-acl data dir");

        let err = paths.ensure_data_dir().unwrap_err();
        assert!(
            err.contains("DACL") || err.contains("Administrators"),
            "expected admin ACL rejection, got: {err}"
        );
    }

    #[test]
    fn rejects_exe_outside_exact_install_root() {
        let tmp = TestDir::new("outside-exe");
        let (pf, _exe) = setup_valid_install(&tmp.path, "Program Files");
        let fake_dir = pf.join("NexoraFake");
        fs::create_dir_all(&fake_dir).expect("create sibling dir");
        let fake_exe = fake_dir.join("Nexora.exe");
        fs::write(&fake_exe, b"stub").expect("create fake exe");

        let err = resolve_protected_paths_in(&pf, &fake_exe).unwrap_err();
        assert!(err.contains("outside exact installation root"), "got: {err}");
    }

    #[test]
    fn rejects_missing_runtime_dir() {
        let tmp = TestDir::new("missing-runtime");
        let pf = tmp.path.join("Program Files");
        let install = pf.join(INSTALL_DIR_NAME);
        fs::create_dir_all(&install).expect("create install dir");
        let exe = install.join("Nexora.exe");
        fs::write(&exe, b"stub").expect("create exe");

        let err = resolve_protected_paths_in(&pf, &exe).unwrap_err();
        assert!(err.contains("runtime directory"), "got: {err}");
    }

    #[test]
    fn rejects_file_at_protected_data_path() {
        let tmp = TestDir::new("file-data");
        let (pf, exe) = setup_valid_install(&tmp.path, "Program Files");
        let bad_data = pf.join(INSTALL_DIR_NAME).join(PROTECTED_DATA_DIR_NAME);
        fs::write(&bad_data, b"not-a-dir").expect("create colliding file");

        let err = resolve_protected_paths_in(&pf, &exe).unwrap_err();
        assert!(err.contains("must be a directory"), "got: {err}");
    }

    #[test]
    fn rejects_relative_and_traversal_paths() {
        let tmp = TestDir::new("traversal");
        let (pf, exe) = setup_valid_install(&tmp.path, "Program Files");

        let rel_err = resolve_protected_paths_in(Path::new("Program Files"), &exe).unwrap_err();
        assert!(rel_err.contains("absolute path"), "got: {rel_err}");

        let runtime_dir = pf.join(INSTALL_DIR_NAME).join("runtime");
        #[cfg(windows)]
        let mut raw_dotdot: std::ffi::OsString = {
            use std::os::windows::ffi::{OsStrExt, OsStringExt};
            let wide: Vec<u16> = runtime_dir.as_os_str().encode_wide().collect();
            let verbatim: Vec<u16> = r"\\?\".encode_utf16().collect();
            if wide.starts_with(&verbatim) {
                std::ffi::OsString::from_wide(&wide[verbatim.len()..])
            } else {
                runtime_dir.as_os_str().to_os_string()
            }
        };
        #[cfg(not(windows))]
        let mut raw_dotdot = runtime_dir.as_os_str().to_os_string();
        raw_dotdot.push(std::path::MAIN_SEPARATOR_STR);
        raw_dotdot.push("..");
        raw_dotdot.push(std::path::MAIN_SEPARATOR_STR);
        raw_dotdot.push("Nexora.exe");
        let dotdot_exe = PathBuf::from(raw_dotdot);
        assert!(
            dotdot_exe
                .components()
                .any(|comp| matches!(comp, Component::ParentDir)),
            "expected ParentDir component in {}",
            dotdot_exe.display()
        );
        let dotdot_err = resolve_protected_paths_in(&pf, &dotdot_exe).unwrap_err();
        assert!(
            dotdot_err.contains("relative segments"),
            "got: {dotdot_err}"
        );
    }

    #[test]
    fn rejects_reparse_in_install_root() {
        let tmp = TestDir::new("reparse-install");
        let pf = tmp.path.join("pf");
        fs::create_dir_all(&pf).expect("create pf");
        let target = tmp.path.join("outside_install");
        fs::create_dir_all(target.join("runtime")).expect("create target");
        let target_exe = target.join("Nexora.exe");
        fs::write(&target_exe, b"stub").expect("create target exe");

        let link = pf.join(INSTALL_DIR_NAME);
        assert!(create_dir_reparse(&link, &target), "create dir reparse");

        let err = resolve_protected_paths_in(&pf, &link.join("Nexora.exe")).unwrap_err();
        assert!(err.contains("reparse point"), "got: {err}");
    }

    #[test]
    fn rejects_reparse_in_protected_data_dir() {
        let tmp = TestDir::new("reparse-data");
        let (pf, exe) = setup_valid_install(&tmp.path, "pf");
        let outside = tmp.path.join("outside_data");
        fs::create_dir_all(&outside).expect("create outside dir");

        let link = pf.join(INSTALL_DIR_NAME).join(PROTECTED_DATA_DIR_NAME);
        assert!(create_dir_reparse(&link, &outside), "create dir reparse");

        let err = resolve_protected_paths_in(&pf, &exe).unwrap_err();
        assert!(err.contains("reparse point"), "got: {err}");
    }

    #[test]
    fn rejects_reparse_in_runtime_dir() {
        let tmp = TestDir::new("reparse-runtime");
        let pf = tmp.path.join("pf");
        let install = pf.join(INSTALL_DIR_NAME);
        fs::create_dir_all(&install).expect("create install");
        let exe = install.join("Nexora.exe");
        fs::write(&exe, b"stub").expect("create exe");

        let outside = tmp.path.join("outside_runtime");
        fs::create_dir_all(&outside).expect("create outside runtime");
        let link = install.join("runtime");
        assert!(create_dir_reparse(&link, &outside), "create dir reparse");

        let err = resolve_protected_paths_in(&pf, &exe).unwrap_err();
        assert!(err.contains("reparse point"), "got: {err}");
    }

    #[cfg(unix)]
    #[test]
    fn rejects_symlink_current_exe() {
        let tmp = TestDir::new("symlink-exe");
        let pf = tmp.path.join("pf");
        let install = pf.join(INSTALL_DIR_NAME);
        fs::create_dir_all(install.join("runtime")).expect("create runtime");
        let outside_exe = tmp.path.join("evil.exe");
        fs::write(&outside_exe, b"stub").expect("create outside exe");
        let linked_exe = install.join("Nexora.exe");
        std::os::unix::fs::symlink(&outside_exe, &linked_exe).expect("create exe symlink");

        let err = resolve_protected_paths_in(&pf, &linked_exe).unwrap_err();
        assert!(err.contains("reparse point"), "got: {err}");
    }

    #[cfg(not(windows))]
    #[test]
    fn protected_root_errors_on_non_windows() {
        assert!(protected_root().is_err());
    }
}
