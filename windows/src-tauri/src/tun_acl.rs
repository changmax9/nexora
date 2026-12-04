#![cfg(windows)]

use std::ffi::c_void;
use std::os::windows::ffi::OsStrExt;
use std::path::Path;
use std::ptr;

use windows_sys::Win32::Foundation::{
    GetLastError, LocalFree, ERROR_ALREADY_EXISTS, ERROR_SUCCESS, HLOCAL,
};
use windows_sys::Win32::Security::Authorization::{
    ConvertStringSecurityDescriptorToSecurityDescriptorW, GetNamedSecurityInfoW, SDDL_REVISION_1,
    SE_FILE_OBJECT,
};
use windows_sys::Win32::Security::{
    AclSizeInformation, CreateWellKnownSid, EqualSid, GetAce, GetAclInformation,
    GetSecurityDescriptorControl, IsValidSid, WinBuiltinAdministratorsSid, WinLocalSystemSid,
    ACCESS_ALLOWED_ACE, ACE_HEADER, ACL, ACL_SIZE_INFORMATION, CONTAINER_INHERIT_ACE,
    DACL_SECURITY_INFORMATION, OBJECT_INHERIT_ACE, OWNER_SECURITY_INFORMATION,
    PSECURITY_DESCRIPTOR, PSID, SECURITY_ATTRIBUTES, SECURITY_MAX_SID_SIZE, SE_DACL_PRESENT,
    SE_DACL_PROTECTED, WELL_KNOWN_SID_TYPE,
};
use windows_sys::Win32::Storage::FileSystem::{
    CreateDirectoryW, GetFileAttributesW, FILE_ALL_ACCESS, FILE_ATTRIBUTE_DIRECTORY,
    FILE_ATTRIBUTE_REPARSE_POINT, INVALID_FILE_ATTRIBUTES,
};
use windows_sys::Win32::System::SystemServices::ACCESS_ALLOWED_ACE_TYPE;

const ADMIN_DIRECTORY_SDDL: &str = "O:BAG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)";
const EXPECTED_ACE_FLAGS: u8 = (OBJECT_INHERIT_ACE | CONTAINER_INHERIT_ACE) as u8;

struct LocalMemGuard {
    ptr: *mut c_void,
}

impl LocalMemGuard {
    fn new(ptr: *mut c_void) -> Self {
        Self { ptr }
    }

    fn as_ptr(&self) -> *mut c_void {
        self.ptr
    }
}

impl Drop for LocalMemGuard {
    fn drop(&mut self) {
        if !self.ptr.is_null() {
            unsafe {
                LocalFree(self.ptr as HLOCAL);
            }
            self.ptr = ptr::null_mut();
        }
    }
}

fn encode_wide_str(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

fn encode_wide_path(path: &Path) -> Result<Vec<u16>, String> {
    let mut wide: Vec<u16> = path.as_os_str().encode_wide().collect();
    if wide.is_empty() {
        return Err("admin directory path is empty".to_string());
    }
    if wide.contains(&0) {
        return Err(format!(
            "admin directory path contains interior NUL: {}",
            path.display()
        ));
    }
    wide.push(0);
    Ok(wide)
}

fn build_admin_security_descriptor() -> Result<LocalMemGuard, String> {
    let sddl_wide = encode_wide_str(ADMIN_DIRECTORY_SDDL);
    let mut sd: PSECURITY_DESCRIPTOR = ptr::null_mut();
    let ok = unsafe {
        ConvertStringSecurityDescriptorToSecurityDescriptorW(
            sddl_wide.as_ptr(),
            SDDL_REVISION_1,
            &mut sd,
            ptr::null_mut(),
        )
    };
    if ok == 0 || sd.is_null() {
        let err = unsafe { GetLastError() };
        return Err(format!(
            "ConvertStringSecurityDescriptorToSecurityDescriptorW failed (Win32 error {})",
            err
        ));
    }
    Ok(LocalMemGuard::new(sd))
}

pub(super) fn ensure_admin_directory(path: &Path) -> Result<(), String> {
    let path_wide = encode_wide_path(path)?;
    let sd_guard = build_admin_security_descriptor()?;
    let sa = SECURITY_ATTRIBUTES {
        nLength: std::mem::size_of::<SECURITY_ATTRIBUTES>() as u32,
        lpSecurityDescriptor: sd_guard.as_ptr(),
        bInheritHandle: 0,
    };

    let created = unsafe { CreateDirectoryW(path_wide.as_ptr(), &sa) };
    if created != 0 {
        return verify_existing_admin_directory(&path_wide, path);
    }

    let err = unsafe { GetLastError() };
    if err == ERROR_ALREADY_EXISTS {
        return verify_existing_admin_directory(&path_wide, path);
    }

    Err(format!(
        "CreateDirectoryW failed for {} (Win32 error {})",
        path.display(),
        err
    ))
}

#[repr(C, align(4))]
struct WellKnownSidBuf {
    bytes: [u8; SECURITY_MAX_SID_SIZE as usize],
}

impl WellKnownSidBuf {
    fn new(sid_type: WELL_KNOWN_SID_TYPE) -> Result<Self, String> {
        let mut buf = Self {
            bytes: [0u8; SECURITY_MAX_SID_SIZE as usize],
        };
        let mut size = SECURITY_MAX_SID_SIZE;
        let ok = unsafe {
            CreateWellKnownSid(
                sid_type,
                ptr::null_mut(),
                buf.bytes.as_mut_ptr() as PSID,
                &mut size,
            )
        };
        if ok == 0 {
            let err = unsafe { GetLastError() };
            return Err(format!(
                "CreateWellKnownSid({}) failed (Win32 error {})",
                sid_type, err
            ));
        }
        Ok(buf)
    }

    fn as_psid(&mut self) -> PSID {
        self.bytes.as_mut_ptr() as PSID
    }
}

fn verify_directory_attributes(path_wide: &[u16], path: &Path) -> Result<(), String> {
    let attrs = unsafe { GetFileAttributesW(path_wide.as_ptr()) };
    if attrs == INVALID_FILE_ATTRIBUTES {
        let err = unsafe { GetLastError() };
        return Err(format!(
            "GetFileAttributesW failed for {} (Win32 error {})",
            path.display(),
            err
        ));
    }
    if (attrs & FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
        return Err(format!(
            "existing path {} is a reparse point (symlink/junction)",
            path.display()
        ));
    }
    if (attrs & FILE_ATTRIBUTE_DIRECTORY) == 0 {
        return Err(format!(
            "existing path {} is not a directory",
            path.display()
        ));
    }
    Ok(())
}

fn verify_existing_admin_directory(path_wide: &[u16], path: &Path) -> Result<(), String> {
    verify_directory_attributes(path_wide, path)?;

    let mut owner_sid: PSID = ptr::null_mut();
    let mut dacl: *mut ACL = ptr::null_mut();
    let mut sd: PSECURITY_DESCRIPTOR = ptr::null_mut();
    let status = unsafe {
        GetNamedSecurityInfoW(
            path_wide.as_ptr(),
            SE_FILE_OBJECT,
            OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
            &mut owner_sid,
            ptr::null_mut(),
            &mut dacl,
            ptr::null_mut(),
            &mut sd,
        )
    };
    let _sd_guard = LocalMemGuard::new(sd);
    if status != ERROR_SUCCESS || sd.is_null() {
        return Err(format!(
            "GetNamedSecurityInfoW failed for {} (Win32 error {})",
            path.display(),
            status
        ));
    }

    let mut admins_sid = WellKnownSidBuf::new(WinBuiltinAdministratorsSid)?;
    let mut system_sid = WellKnownSidBuf::new(WinLocalSystemSid)?;

    if owner_sid.is_null() || unsafe { IsValidSid(owner_sid) } == 0 {
        return Err(format!(
            "existing directory {} has missing or invalid owner SID",
            path.display()
        ));
    }
    if unsafe { EqualSid(owner_sid, admins_sid.as_psid()) } == 0 {
        return Err(format!(
            "existing directory {} is not owned by BUILTIN\\Administrators",
            path.display()
        ));
    }

    let mut control: u16 = 0;
    let mut revision: u32 = 0;
    let ok = unsafe { GetSecurityDescriptorControl(sd, &mut control, &mut revision) };
    if ok == 0 {
        let err = unsafe { GetLastError() };
        return Err(format!(
            "GetSecurityDescriptorControl failed for {} (Win32 error {})",
            path.display(),
            err
        ));
    }
    if (control & SE_DACL_PRESENT) == 0 {
        return Err(format!(
            "existing directory {} has no DACL present",
            path.display()
        ));
    }
    if (control & SE_DACL_PROTECTED) == 0 {
        return Err(format!(
            "existing directory {} DACL is not protected against inheritance",
            path.display()
        ));
    }
    if dacl.is_null() {
        return Err(format!(
            "existing directory {} has a NULL DACL",
            path.display()
        ));
    }

    verify_admin_dacl(dacl as *const ACL, &mut system_sid, &mut admins_sid, path)?;
    verify_directory_attributes(path_wide, path)?;
    Ok(())
}

fn verify_admin_dacl(
    dacl: *const ACL,
    system_sid: &mut WellKnownSidBuf,
    admins_sid: &mut WellKnownSidBuf,
    path: &Path,
) -> Result<(), String> {
    let mut acl_size = ACL_SIZE_INFORMATION {
        AceCount: 0,
        AclBytesInUse: 0,
        AclBytesFree: 0,
    };
    let ok = unsafe {
        GetAclInformation(
            dacl,
            (&mut acl_size as *mut ACL_SIZE_INFORMATION).cast(),
            std::mem::size_of::<ACL_SIZE_INFORMATION>() as u32,
            AclSizeInformation,
        )
    };
    if ok == 0 {
        let err = unsafe { GetLastError() };
        return Err(format!(
            "GetAclInformation failed for {} (Win32 error {})",
            path.display(),
            err
        ));
    }
    if acl_size.AceCount != 2 {
        return Err(format!(
            "existing directory {} DACL has {} ACE(s), expected exactly 2 (SYSTEM and Administrators)",
            path.display(),
            acl_size.AceCount
        ));
    }

    let mut saw_system = false;
    let mut saw_admins = false;

    for index in 0..acl_size.AceCount {
        let mut ace_ptr: *mut c_void = ptr::null_mut();
        let ok = unsafe { GetAce(dacl, index, &mut ace_ptr) };
        if ok == 0 || ace_ptr.is_null() {
            let err = unsafe { GetLastError() };
            return Err(format!(
                "GetAce({}) failed for {} (Win32 error {})",
                index,
                path.display(),
                err
            ));
        }

        let header = unsafe { ptr::read_unaligned(ace_ptr as *const ACE_HEADER) };
        if (header.AceSize as usize) < std::mem::size_of::<ACCESS_ALLOWED_ACE>() {
            return Err(format!(
                "existing directory {} DACL ACE {} has truncated size {}",
                path.display(),
                index,
                header.AceSize
            ));
        }
        if header.AceType != ACCESS_ALLOWED_ACE_TYPE as u8 {
            return Err(format!(
                "existing directory {} DACL ACE {} has unexpected type {}",
                path.display(),
                index,
                header.AceType
            ));
        }
        if header.AceFlags != EXPECTED_ACE_FLAGS {
            return Err(format!(
                "existing directory {} DACL ACE {} has unexpected flags 0x{:02x} (expected 0x{:02x})",
                path.display(),
                index,
                header.AceFlags,
                EXPECTED_ACE_FLAGS
            ));
        }

        let ace = ace_ptr as *const ACCESS_ALLOWED_ACE;
        let mask = unsafe { ptr::read_unaligned(ptr::addr_of!((*ace).Mask)) };
        if mask != FILE_ALL_ACCESS {
            return Err(format!(
                "existing directory {} DACL ACE {} has unexpected access mask 0x{:08x} (expected 0x{:08x})",
                path.display(),
                index,
                mask,
                FILE_ALL_ACCESS
            ));
        }

        let sid_ptr = unsafe { ptr::addr_of!((*ace).SidStart) as PSID };
        if sid_ptr.is_null() || unsafe { IsValidSid(sid_ptr) } == 0 {
            return Err(format!(
                "existing directory {} DACL ACE {} has invalid SID",
                path.display(),
                index
            ));
        }

        let is_system = unsafe { EqualSid(sid_ptr, system_sid.as_psid()) } != 0;
        let is_admins = unsafe { EqualSid(sid_ptr, admins_sid.as_psid()) } != 0;
        if is_system {
            if saw_system {
                return Err(format!(
                    "existing directory {} DACL contains duplicate SYSTEM ACE",
                    path.display()
                ));
            }
            saw_system = true;
        } else if is_admins {
            if saw_admins {
                return Err(format!(
                    "existing directory {} DACL contains duplicate Administrators ACE",
                    path.display()
                ));
            }
            saw_admins = true;
        } else {
            return Err(format!(
                "existing directory {} DACL ACE {} grants access to unexpected principal",
                path.display(),
                index
            ));
        }
    }

    if !saw_system || !saw_admins {
        return Err(format!(
            "existing directory {} DACL must grant full inheritable access to both SYSTEM and Administrators",
            path.display()
        ));
    }

    Ok(())
}
