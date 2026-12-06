//! [`Remote`] over the real `VoicemeeterRemote64.dll`, loaded at runtime from
//! the Voicemeeter install folder.

use std::ffi::{c_char, c_void, CString};
use std::path::{Path, PathBuf};

use relay_model::ipc::VmEdition;
use windows_sys::Win32::Foundation::{FreeLibrary, ERROR_SUCCESS, HMODULE};
use windows_sys::Win32::System::LibraryLoader::{GetProcAddress, LoadLibraryW};
use windows_sys::Win32::System::Registry::{RegGetValueW, HKEY_LOCAL_MACHINE, RRF_RT_REG_SZ};

use crate::{LevelKind, Remote, RemoteError};

const DLL_NAME: &str = "VoicemeeterRemote64.dll";
/// Every Voicemeeter edition registers its uninstaller under this key.
const UNINSTALL_KEYS: [&str; 2] = [
    r"SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\VB:Voicemeeter {17359A74-1236-5467}",
    r"SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\VB:Voicemeeter {17359A74-1236-5467}",
];
const DEFAULT_DIRS: [&str; 2] = [r"C:\Program Files (x86)\VB\Voicemeeter", r"C:\Program Files\VB\Voicemeeter"];

#[derive(Debug, thiserror::Error)]
pub enum LoadError {
    #[error("Voicemeeter is not installed ({DLL_NAME} not found)")]
    NotFound,
    #[error("cannot load {0}")]
    Load(String),
    #[error("{DLL_NAME} has no function {0}")]
    MissingFunction(&'static str),
}

type FnVoid = unsafe extern "system" fn() -> i32;
type FnGetType = unsafe extern "system" fn(*mut i32) -> i32;
type FnGetFloat = unsafe extern "system" fn(*const c_char, *mut f32) -> i32;
type FnGetStringW = unsafe extern "system" fn(*const c_char, *mut u16) -> i32;
type FnSetFloat = unsafe extern "system" fn(*const c_char, f32) -> i32;
type FnGetLevel = unsafe extern "system" fn(i32, i32, *mut f32) -> i32;

pub struct DllRemote {
    module: HMODULE,
    login: FnVoid,
    logout: FnVoid,
    get_type: FnGetType,
    is_dirty: FnVoid,
    get_float: FnGetFloat,
    get_string: FnGetStringW,
    set_float: FnSetFloat,
    get_level: FnGetLevel,
    logged_in: bool,
}

// SAFETY: the module handle and function pointers may be used from any thread;
// the service only ever uses them from its own thread.
unsafe impl Send for DllRemote {}

fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

/// The folder Voicemeeter's installer registered, from its uninstall command.
fn install_dir_from_registry() -> Option<PathBuf> {
    for key in UNINSTALL_KEYS {
        let (key, value) = (wide(key), wide("UninstallString"));
        let mut buf = [0u16; 1024];
        let mut size = (buf.len() * 2) as u32;
        // SAFETY: buffers are valid for the sizes passed.
        let status = unsafe {
            RegGetValueW(
                HKEY_LOCAL_MACHINE,
                key.as_ptr(),
                value.as_ptr(),
                RRF_RT_REG_SZ,
                std::ptr::null_mut(),
                buf.as_mut_ptr().cast::<c_void>(),
                &mut size,
            )
        };
        if status != ERROR_SUCCESS {
            continue;
        }
        let len = buf.iter().position(|&c| c == 0).unwrap_or(buf.len());
        let cmd = String::from_utf16_lossy(&buf[..len]);
        if let Some(dir) = Path::new(cmd.trim().trim_matches('"')).parent() {
            return Some(dir.to_path_buf());
        }
    }
    None
}

/// Where `VoicemeeterRemote64.dll` is, if Voicemeeter is installed.
pub fn find_dll() -> Option<PathBuf> {
    install_dir_from_registry()
        .into_iter()
        .chain(DEFAULT_DIRS.iter().map(PathBuf::from))
        .map(|d| d.join(DLL_NAME))
        .find(|p| p.is_file())
}

impl DllRemote {
    /// Finds and loads the DLL. Does not log in yet.
    pub fn load() -> Result<Self, LoadError> {
        let path = find_dll().ok_or(LoadError::NotFound)?;
        let wpath = wide(&path.to_string_lossy());
        // SAFETY: `wpath` is a NUL-terminated wide string.
        let module = unsafe { LoadLibraryW(wpath.as_ptr()) };
        if module.is_null() {
            return Err(LoadError::Load(path.display().to_string()));
        }
        macro_rules! func {
            ($name:literal, $ty:ty) => {{
                // SAFETY: `module` is loaded and the name is NUL-terminated.
                let f = unsafe { GetProcAddress(module, concat!($name, "\0").as_ptr()) };
                match f {
                    // SAFETY: the signature matches VoicemeeterRemote.h.
                    Some(f) => unsafe { std::mem::transmute::<unsafe extern "system" fn() -> isize, $ty>(f) },
                    None => {
                        // SAFETY: loaded above and not used after this.
                        unsafe { FreeLibrary(module) };
                        return Err(LoadError::MissingFunction($name));
                    }
                }
            }};
        }
        let remote = DllRemote {
            module,
            login: func!("VBVMR_Login", FnVoid),
            logout: func!("VBVMR_Logout", FnVoid),
            get_type: func!("VBVMR_GetVoicemeeterType", FnGetType),
            is_dirty: func!("VBVMR_IsParametersDirty", FnVoid),
            get_float: func!("VBVMR_GetParameterFloat", FnGetFloat),
            get_string: func!("VBVMR_GetParameterStringW", FnGetStringW),
            set_float: func!("VBVMR_SetParameterFloat", FnSetFloat),
            get_level: func!("VBVMR_GetLevel", FnGetLevel),
            logged_in: false,
        };
        tracing::info!("loaded {}", path.display());
        Ok(remote)
    }
}

fn param_name(param: &str) -> Result<CString, RemoteError> {
    CString::new(param).map_err(|_| RemoteError::UnknownParam)
}

fn check(code: i32) -> Result<(), RemoteError> {
    match code {
        0 => Ok(()),
        -2 => Err(RemoteError::NotRunning),
        -3 => Err(RemoteError::UnknownParam),
        other => Err(RemoteError::Code(other)),
    }
}

impl Remote for DllRemote {
    fn login(&mut self) -> Result<(), RemoteError> {
        // SAFETY: no arguments. 0 = logged in, 1 = logged in but Voicemeeter is not running.
        match unsafe { (self.login)() } {
            0 | 1 => {
                self.logged_in = true;
                Ok(())
            }
            other => Err(RemoteError::Code(other)),
        }
    }

    fn logout(&mut self) {
        if std::mem::take(&mut self.logged_in) {
            // SAFETY: no arguments; only after a successful login.
            unsafe { (self.logout)() };
        }
    }

    fn edition(&mut self) -> Result<VmEdition, RemoteError> {
        let mut kind = 0i32;
        // SAFETY: `kind` is a valid out pointer.
        check(unsafe { (self.get_type)(&mut kind) })?;
        Ok(match kind {
            1 => VmEdition::Standard,
            2 => VmEdition::Banana,
            // 3 is Potato; treat anything newer as the largest layout.
            _ => VmEdition::Potato,
        })
    }

    fn is_dirty(&mut self) -> Result<bool, RemoteError> {
        // SAFETY: no arguments.
        match unsafe { (self.is_dirty)() } {
            0 => Ok(false),
            1 => Ok(true),
            other => check(other).map(|_| false),
        }
    }

    fn get_float(&mut self, param: &str) -> Result<f32, RemoteError> {
        let name = param_name(param)?;
        let mut value = 0f32;
        // SAFETY: `name` is NUL-terminated, `value` a valid out pointer.
        check(unsafe { (self.get_float)(name.as_ptr(), &mut value) })?;
        Ok(value)
    }

    fn get_string(&mut self, param: &str) -> Result<String, RemoteError> {
        let name = param_name(param)?;
        // The API writes at most 512 wide characters.
        let mut buf = [0u16; 512];
        // SAFETY: `name` is NUL-terminated and `buf` holds 512 characters.
        check(unsafe { (self.get_string)(name.as_ptr(), buf.as_mut_ptr()) })?;
        let len = buf.iter().position(|&c| c == 0).unwrap_or(buf.len());
        Ok(String::from_utf16_lossy(&buf[..len]))
    }

    fn set_float(&mut self, param: &str, value: f32) -> Result<(), RemoteError> {
        let name = param_name(param)?;
        // SAFETY: `name` is NUL-terminated.
        check(unsafe { (self.set_float)(name.as_ptr(), value) })
    }

    fn get_level(&mut self, kind: LevelKind, channel: u32) -> Result<f32, RemoteError> {
        let kind = match kind {
            LevelKind::PostMuteInput => 2,
            LevelKind::Output => 3,
        };
        let mut value = 0f32;
        // SAFETY: `value` is a valid out pointer.
        check(unsafe { (self.get_level)(kind, channel as i32, &mut value) })?;
        Ok(value)
    }
}

impl Drop for DllRemote {
    fn drop(&mut self) {
        self.logout();
        // SAFETY: loaded in `load`; no function pointer is used after this.
        unsafe { FreeLibrary(self.module) };
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Against the Voicemeeter installed on this PC: `cargo test -p relay-voicemeeter -- --ignored --nocapture`.
    #[test]
    #[ignore = "needs Voicemeeter installed"]
    fn real_dll() {
        let mut vm = DllRemote::load().expect("Voicemeeter installed");
        vm.login().unwrap();
        match vm.edition() {
            Ok(edition) => {
                let _ = vm.is_dirty();
                println!("running: {edition:?}");
                println!("Strip[0].Gain = {:?}", vm.get_float("Strip[0].Gain"));
                println!("Strip[0].Label = {:?}", vm.get_string("Strip[0].Label"));
                println!("Bus[0].Mute = {:?}", vm.get_float("Bus[0].Mute"));
                println!("level = {:?}", vm.get_level(LevelKind::Output, 0));
            }
            Err(e) => println!("logged in; {e}"),
        }
        vm.logout();
    }
}
