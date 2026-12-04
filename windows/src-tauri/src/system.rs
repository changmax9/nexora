mod job;
mod proxy;
#[cfg(windows)]
mod wininet;

use std::path::Path;

pub use job::{supervise, ChildGuard};

pub fn recover_proxy(data: &Path) -> Result<(), String> {
    #[cfg(windows)]
    {
        proxy::recover(data, &wininet::WinInetBackend)
    }
    #[cfg(not(windows))]
    {
        let _ = data;
        Ok(())
    }
}

pub fn set_proxy(data: &Path, port: Option<u16>) -> Result<(), String> {
    #[cfg(windows)]
    {
        proxy::apply(data, port, &wininet::WinInetBackend)
    }
    #[cfg(not(windows))]
    {
        let _ = (data, port);
        Ok(())
    }
}

pub fn proxy_owned(data: &Path) -> Result<bool, String> {
    #[cfg(windows)]
    {
        proxy::is_owned(data, &wininet::WinInetBackend)
    }
    #[cfg(not(windows))]
    {
        let _ = data;
        Ok(false)
    }
}

pub fn is_elevated() -> bool {
    #[cfg(windows)]
    {
        wininet::is_elevated()
    }
    #[cfg(not(windows))]
    {
        false
    }
}
