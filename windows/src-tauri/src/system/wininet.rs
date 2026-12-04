use std::mem::{size_of, zeroed};
use std::ptr;

use windows_sys::Win32::Foundation::{
    CloseHandle, GetLastError, GlobalFree, ERROR_FILE_NOT_FOUND, ERROR_MORE_DATA, ERROR_SUCCESS,
    FALSE, HANDLE, STILL_ACTIVE,
};
use windows_sys::Win32::Networking::WinInet::{
    InternetQueryOptionW, InternetSetOptionW, INTERNET_OPTION_PER_CONNECTION_OPTION,
    INTERNET_OPTION_REFRESH, INTERNET_OPTION_SETTINGS_CHANGED, INTERNET_PER_CONN_AUTOCONFIG_URL,
    INTERNET_PER_CONN_FLAGS, INTERNET_PER_CONN_FLAGS_UI, INTERNET_PER_CONN_OPTIONW,
    INTERNET_PER_CONN_OPTIONW_0, INTERNET_PER_CONN_OPTION_LISTW, INTERNET_PER_CONN_PROXY_BYPASS,
    INTERNET_PER_CONN_PROXY_SERVER,
};
use windows_sys::Win32::Security::{GetTokenInformation, TokenElevation, TOKEN_ELEVATION, TOKEN_QUERY};
use windows_sys::Win32::System::Registry::{
    RegCloseKey, RegDeleteValueW, RegOpenKeyExW, RegQueryValueExW, RegSetValueExW,
    HKEY, HKEY_CURRENT_USER, KEY_READ, KEY_SET_VALUE, REG_SZ,
};
use windows_sys::Win32::System::Threading::{
    GetCurrentProcess, GetExitCodeProcess, OpenProcess, OpenProcessToken,
    QueryFullProcessImageNameW, PROCESS_NAME_WIN32, PROCESS_QUERY_LIMITED_INFORMATION,
};

use super::proxy::{ProxyBackend, ProxySnapshot};

const INTERNET_SETTINGS_KEY: &str = "Software\\Microsoft\\Windows\\CurrentVersion\\Internet Settings";

pub struct WinInetBackend;

impl ProxyBackend for WinInetBackend {
    fn read(&self) -> Result<ProxySnapshot, String> {
        let (flags, server, bypass, auto_config_url) = query_per_conn(INTERNET_PER_CONN_FLAGS_UI)
            .or_else(|_| query_per_conn(INTERNET_PER_CONN_FLAGS))?;

        Ok(ProxySnapshot {
            flags,
            server: reconcile_reg_string("ProxyServer", server),
            bypass: reconcile_reg_string("ProxyOverride", bypass),
            auto_config_url: reconcile_reg_string("AutoConfigURL", auto_config_url),
        })
    }

    fn write(&self, target: &ProxySnapshot) -> Result<(), String> {
        let mut server_buf = non_empty_wide(target.server.as_deref());
        let mut bypass_buf = non_empty_wide(target.bypass.as_deref());
        let mut pac_buf = non_empty_wide(target.auto_config_url.as_deref());

        let mut options = [
            INTERNET_PER_CONN_OPTIONW {
                dwOption: INTERNET_PER_CONN_FLAGS,
                Value: INTERNET_PER_CONN_OPTIONW_0 {
                    dwValue: target.flags,
                },
            },
            INTERNET_PER_CONN_OPTIONW {
                dwOption: INTERNET_PER_CONN_PROXY_SERVER,
                Value: INTERNET_PER_CONN_OPTIONW_0 {
                    pszValue: opt_wide_ptr(&mut server_buf),
                },
            },
            INTERNET_PER_CONN_OPTIONW {
                dwOption: INTERNET_PER_CONN_PROXY_BYPASS,
                Value: INTERNET_PER_CONN_OPTIONW_0 {
                    pszValue: opt_wide_ptr(&mut bypass_buf),
                },
            },
            INTERNET_PER_CONN_OPTIONW {
                dwOption: INTERNET_PER_CONN_AUTOCONFIG_URL,
                Value: INTERNET_PER_CONN_OPTIONW_0 {
                    pszValue: opt_wide_ptr(&mut pac_buf),
                },
            },
        ];

        let mut list = INTERNET_PER_CONN_OPTION_LISTW {
            dwSize: size_of::<INTERNET_PER_CONN_OPTION_LISTW>() as u32,
            pszConnection: ptr::null_mut(),
            dwOptionCount: options.len() as u32,
            dwOptionError: 0,
            pOptions: options.as_mut_ptr(),
        };

        unsafe {
            if InternetSetOptionW(
                ptr::null(),
                INTERNET_OPTION_PER_CONNECTION_OPTION,
                (&mut list as *mut INTERNET_PER_CONN_OPTION_LISTW).cast(),
                size_of::<INTERNET_PER_CONN_OPTION_LISTW>() as u32,
            ) == 0
            {
                return Err(format!(
                    "InternetSetOptionW(PER_CONNECTION) failed (error {}, option {}).",
                    GetLastError(),
                    list.dwOptionError
                ));
            }
        }

        // Preserve exact HKCU absence vs explicit empty string for ProxyServer/ProxyOverride/AutoConfigURL.
        sync_reg_presence("ProxyServer", target.server.as_deref())?;
        sync_reg_presence("ProxyOverride", target.bypass.as_deref())?;
        sync_reg_presence("AutoConfigURL", target.auto_config_url.as_deref())?;

        unsafe {
            if InternetSetOptionW(ptr::null(), INTERNET_OPTION_SETTINGS_CHANGED, ptr::null(), 0) == 0
            {
                return Err(format!(
                    "InternetSetOptionW(SETTINGS_CHANGED) failed (error {}).",
                    GetLastError()
                ));
            }
            if InternetSetOptionW(ptr::null(), INTERNET_OPTION_REFRESH, ptr::null(), 0) == 0 {
                return Err(format!(
                    "InternetSetOptionW(REFRESH) failed (error {}).",
                    GetLastError()
                ));
            }
        }
        Ok(())
    }

    fn is_live_owner(&self, pid: u32, expected_exe: &str) -> bool {
        if pid == 0 {
            return false;
        }
        unsafe {
            let handle = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
            if handle.is_null() {
                return false;
            }
            let alive = is_handle_running_exe(handle, expected_exe);
            CloseHandle(handle);
            alive
        }
    }
}

pub fn is_elevated() -> bool {
    unsafe {
        let mut token: HANDLE = ptr::null_mut();
        if OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token) == 0 {
            return false;
        }
        let mut elevation = TOKEN_ELEVATION { TokenIsElevated: 0 };
        let mut returned: u32 = 0;
        let ok = GetTokenInformation(
            token,
            TokenElevation,
            (&mut elevation as *mut TOKEN_ELEVATION).cast(),
            size_of::<TOKEN_ELEVATION>() as u32,
            &mut returned,
        );
        CloseHandle(token);
        ok != 0 && elevation.TokenIsElevated != 0
    }
}

unsafe fn is_handle_running_exe(handle: HANDLE, expected_exe: &str) -> bool {
    let mut exit_code: u32 = 0;
    if GetExitCodeProcess(handle, &mut exit_code) == 0 || exit_code != STILL_ACTIVE as u32 {
        return false;
    }
    let mut buf = vec![0u16; 1024];
    let mut len = buf.len() as u32;
    if QueryFullProcessImageNameW(handle, PROCESS_NAME_WIN32, buf.as_mut_ptr(), &mut len) == 0 {
        return false;
    }
    let actual = String::from_utf16_lossy(&buf[..len as usize]);
    let actual_norm = actual.strip_prefix(r"\\?\").unwrap_or(&actual);
    let expected_norm = expected_exe.strip_prefix(r"\\?\").unwrap_or(expected_exe);
    actual_norm.eq_ignore_ascii_case(expected_norm)
}

fn query_per_conn(
    flags_opt: u32,
) -> Result<(u32, Option<String>, Option<String>, Option<String>), String> {
    let mut options: [INTERNET_PER_CONN_OPTIONW; 4] = unsafe { zeroed() };
    options[0].dwOption = flags_opt;
    options[1].dwOption = INTERNET_PER_CONN_PROXY_SERVER;
    options[2].dwOption = INTERNET_PER_CONN_PROXY_BYPASS;
    options[3].dwOption = INTERNET_PER_CONN_AUTOCONFIG_URL;

    let mut list = INTERNET_PER_CONN_OPTION_LISTW {
        dwSize: size_of::<INTERNET_PER_CONN_OPTION_LISTW>() as u32,
        pszConnection: ptr::null_mut(),
        dwOptionCount: options.len() as u32,
        dwOptionError: 0,
        pOptions: options.as_mut_ptr(),
    };
    let mut len = size_of::<INTERNET_PER_CONN_OPTION_LISTW>() as u32;

    let ok = unsafe {
        InternetQueryOptionW(
            ptr::null(),
            INTERNET_OPTION_PER_CONNECTION_OPTION,
            (&mut list as *mut INTERNET_PER_CONN_OPTION_LISTW).cast(),
            &mut len,
        )
    };
    if ok == 0 {
        let err = unsafe { GetLastError() };
        for opt in &options[1..] {
            unsafe { free_wininet_str(opt.Value.pszValue) };
        }
        return Err(format!("InternetQueryOptionW failed (error {err})."));
    }

    unsafe {
        let flags = options[0].Value.dwValue;
        let server = take_wininet_str(options[1].Value.pszValue);
        let bypass = take_wininet_str(options[2].Value.pszValue);
        let pac = take_wininet_str(options[3].Value.pszValue);
        Ok((flags, server, bypass, pac))
    }
}

unsafe fn take_wininet_str(ptr: *mut u16) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    let mut len = 0usize;
    while *ptr.add(len) != 0 {
        len += 1;
    }
    let slice = std::slice::from_raw_parts(ptr, len);
    let value = String::from_utf16_lossy(slice);
    GlobalFree(ptr.cast());
    if value.is_empty() {
        None
    } else {
        Some(value)
    }
}

unsafe fn free_wininet_str(ptr: *mut u16) {
    if !ptr.is_null() {
        GlobalFree(ptr.cast());
    }
}

fn to_wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

fn non_empty_wide(s: Option<&str>) -> Option<Vec<u16>> {
    s.filter(|v| !v.is_empty()).map(to_wide)
}

fn opt_wide_ptr(buf: &mut Option<Vec<u16>>) -> *mut u16 {
    buf.as_mut().map_or(ptr::null_mut(), Vec::as_mut_ptr)
}

fn open_internet_settings(access: u32) -> Result<HKEY, String> {
    let subkey = to_wide(INTERNET_SETTINGS_KEY);
    let mut key: HKEY = ptr::null_mut();
    let status = unsafe { RegOpenKeyExW(HKEY_CURRENT_USER, subkey.as_ptr(), 0, access, &mut key) };
    if status != ERROR_SUCCESS {
        return Err(format!("RegOpenKeyExW(Internet Settings) failed (error {status})."));
    }
    Ok(key)
}

fn reconcile_reg_string(name: &str, wininet_val: Option<String>) -> Option<String> {
    if wininet_val.as_deref().is_some_and(|s| !s.is_empty()) {
        return wininet_val;
    }
    reg_read_string(name).ok().flatten()
}

fn reg_read_string(name: &str) -> Result<Option<String>, String> {
    let key = open_internet_settings(KEY_READ)?;
    let wide_name = to_wide(name);
    let mut value_type: u32 = 0;
    let mut bytes_len: u32 = 0;
    let status = unsafe {
        RegQueryValueExW(
            key,
            wide_name.as_ptr(),
            ptr::null(),
            &mut value_type,
            ptr::null_mut(),
            &mut bytes_len,
        )
    };
    if status == ERROR_FILE_NOT_FOUND {
        unsafe { RegCloseKey(key) };
        return Ok(None);
    }
    if status != ERROR_SUCCESS && status != ERROR_MORE_DATA {
        unsafe { RegCloseKey(key) };
        return Err(format!("RegQueryValueExW({name}) failed (error {status})."));
    }
    if value_type != REG_SZ {
        unsafe { RegCloseKey(key) };
        return Ok(None);
    }
    let mut buf = vec![0u16; (bytes_len as usize).div_ceil(2).max(1)];
    let mut actual_len = (buf.len() * 2) as u32;
    let status = unsafe {
        RegQueryValueExW(
            key,
            wide_name.as_ptr(),
            ptr::null(),
            &mut value_type,
            buf.as_mut_ptr().cast(),
            &mut actual_len,
        )
    };
    unsafe { RegCloseKey(key) };
    if status != ERROR_SUCCESS {
        return Err(format!("RegQueryValueExW({name}) read failed (error {status})."));
    }
    let words = (actual_len as usize) / 2;
    let end = buf[..words].iter().position(|&c| c == 0).unwrap_or(words);
    Ok(Some(String::from_utf16_lossy(&buf[..end])))
}

fn sync_reg_presence(name: &str, value: Option<&str>) -> Result<(), String> {
    match value {
        Some(s) if !s.is_empty() => Ok(()),
        None => {
            let key = open_internet_settings(KEY_SET_VALUE)?;
            let wide_name = to_wide(name);
            let status = unsafe { RegDeleteValueW(key, wide_name.as_ptr()) };
            unsafe { RegCloseKey(key) };
            if status == ERROR_SUCCESS || status == ERROR_FILE_NOT_FOUND {
                Ok(())
            } else {
                Err(format!("RegDeleteValueW({name}) failed (error {status})."))
            }
        }
        Some("") => {
            let key = open_internet_settings(KEY_SET_VALUE)?;
            let wide_name = to_wide(name);
            let empty: [u16; 1] = [0];
            let status = unsafe {
                RegSetValueExW(
                    key,
                    wide_name.as_ptr(),
                    0,
                    REG_SZ,
                    empty.as_ptr().cast(),
                    size_of::<[u16; 1]>() as u32,
                )
            };
            unsafe { RegCloseKey(key) };
            if status == ERROR_SUCCESS {
                Ok(())
            } else {
                Err(format!("RegSetValueExW({name}) failed (error {status})."))
            }
        }
        Some(_) => Ok(()),
    }
}
