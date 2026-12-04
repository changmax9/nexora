use std::process::Child;

#[derive(Debug)]
pub struct ChildGuard {
    #[cfg_attr(not(windows), allow(dead_code))]
    job: usize,
}

impl Drop for ChildGuard {
    fn drop(&mut self) {
        #[cfg(windows)]
        if self.job != 0 {
            unsafe {
                windows_sys::Win32::Foundation::CloseHandle(
                    self.job as windows_sys::Win32::Foundation::HANDLE,
                );
            }
            self.job = 0;
        }
    }
}

pub fn supervise(child: &Child) -> Result<ChildGuard, String> {
    #[cfg(windows)]
    {
        use std::mem::{size_of, zeroed};
        use std::os::windows::io::AsRawHandle;
        use std::ptr;
        use windows_sys::Win32::Foundation::{GetLastError, HANDLE, INVALID_HANDLE_VALUE};
        use windows_sys::Win32::System::JobObjects::{
            AssignProcessToJobObject, CreateJobObjectW, JobObjectExtendedLimitInformation,
            SetInformationJobObject, JOBOBJECT_EXTENDED_LIMIT_INFORMATION,
            JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
        };

        unsafe {
            let job = CreateJobObjectW(ptr::null(), ptr::null());
            if job.is_null() || job == INVALID_HANDLE_VALUE {
                return Err(format!(
                    "Failed to create Windows job object (error {}).",
                    GetLastError()
                ));
            }
            let guard = ChildGuard { job: job as usize };
            let mut info: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = zeroed();
            info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
            if SetInformationJobObject(
                job,
                JobObjectExtendedLimitInformation,
                (&info as *const JOBOBJECT_EXTENDED_LIMIT_INFORMATION).cast(),
                size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
            ) == 0
            {
                return Err(format!(
                    "Failed to configure kill-on-close job limit (error {}).",
                    GetLastError()
                ));
            }
            if AssignProcessToJobObject(job, child.as_raw_handle() as HANDLE) == 0 {
                return Err(format!(
                    "Failed to assign child process to job object (error {}).",
                    GetLastError()
                ));
            }
            Ok(guard)
        }
    }
    #[cfg(not(windows))]
    {
        let _ = child;
        Ok(ChildGuard { job: 0 })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn assert_send_sync<T: Send + Sync>() {}

    #[test]
    fn guard_is_send_sync() {
        assert_send_sync::<ChildGuard>();
    }

    #[cfg(not(windows))]
    #[test]
    fn non_windows_supervise_is_harmless_fallback() {
        let mut child = std::process::Command::new("/bin/sh")
            .args(["-c", "exit 0"])
            .spawn()
            .expect("spawn shell");
        let guard = supervise(&child).expect("fallback supervise");
        drop(guard);
        let status = child.wait().expect("wait child");
        assert!(status.success());
    }
}
