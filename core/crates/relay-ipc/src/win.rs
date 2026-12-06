//! Win32 helpers: the current user's SID and a DACL that admits only that user.

use anyhow::{bail, Result};
use std::ffi::c_void;
use windows_sys::Win32::Foundation::{CloseHandle, LocalFree, HANDLE};
use windows_sys::Win32::Security::Authorization::{
    ConvertSidToStringSidW, ConvertStringSecurityDescriptorToSecurityDescriptorW, SDDL_REVISION_1,
};
use windows_sys::Win32::Security::{GetTokenInformation, TokenUser, SECURITY_ATTRIBUTES, TOKEN_QUERY, TOKEN_USER};
use windows_sys::Win32::System::Threading::{GetCurrentProcess, OpenProcessToken};

fn last_error() -> std::io::Error {
    std::io::Error::last_os_error()
}

fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

/// The string SID (`S-1-5-21-...`) of the user running this process.
pub fn current_user_sid() -> Result<String> {
    // SAFETY: standard token query; every buffer is sized from the first call
    // and every handle/allocation is released before returning.
    unsafe {
        let mut token: HANDLE = std::ptr::null_mut();
        if OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token) == 0 {
            bail!("OpenProcessToken: {}", last_error());
        }
        let mut len = 0u32;
        GetTokenInformation(token, TokenUser, std::ptr::null_mut(), 0, &mut len);
        let mut buf = vec![0u64; (len as usize).div_ceil(8)];
        let ok = GetTokenInformation(token, TokenUser, buf.as_mut_ptr() as *mut c_void, len, &mut len);
        CloseHandle(token);
        if ok == 0 {
            bail!("GetTokenInformation: {}", last_error());
        }
        let user = &*(buf.as_ptr() as *const TOKEN_USER);
        let mut wsid: *mut u16 = std::ptr::null_mut();
        if ConvertSidToStringSidW(user.User.Sid, &mut wsid) == 0 {
            bail!("ConvertSidToStringSidW: {}", last_error());
        }
        let n = (0..).take_while(|&i| *wsid.add(i) != 0).count();
        let sid = String::from_utf16_lossy(std::slice::from_raw_parts(wsid, n));
        LocalFree(wsid as _);
        Ok(sid)
    }
}

/// `SECURITY_ATTRIBUTES` whose DACL grants full access to the current user and
/// SYSTEM only. Protected (`P`), so nothing is inherited.
pub struct OwnerOnlySecurity {
    attrs: Box<SECURITY_ATTRIBUTES>,
}

// The descriptor is immutable after creation.
unsafe impl Send for OwnerOnlySecurity {}
unsafe impl Sync for OwnerOnlySecurity {}

impl OwnerOnlySecurity {
    pub fn new() -> Result<Self> {
        let sddl = wide(&format!("D:P(A;;GA;;;{})(A;;GA;;;SY)", current_user_sid()?));
        let mut sd: *mut c_void = std::ptr::null_mut();
        // SAFETY: `sddl` is NUL-terminated; the descriptor is freed in Drop.
        let ok = unsafe {
            ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl.as_ptr(), SDDL_REVISION_1, &mut sd, std::ptr::null_mut())
        };
        if ok == 0 {
            bail!("ConvertStringSecurityDescriptorToSecurityDescriptorW: {}", last_error());
        }
        Ok(Self {
            attrs: Box::new(SECURITY_ATTRIBUTES {
                nLength: std::mem::size_of::<SECURITY_ATTRIBUTES>() as u32,
                lpSecurityDescriptor: sd,
                bInheritHandle: 0,
            }),
        })
    }

    pub fn as_ptr(&self) -> *mut c_void {
        &*self.attrs as *const SECURITY_ATTRIBUTES as *mut c_void
    }
}

impl Drop for OwnerOnlySecurity {
    fn drop(&mut self) {
        // SAFETY: allocated by ConvertStringSecurityDescriptorToSecurityDescriptorW.
        unsafe { LocalFree(self.attrs.lpSecurityDescriptor as _) };
    }
}
