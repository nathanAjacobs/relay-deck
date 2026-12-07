//! Runs button actions on the PC: hotkeys and program launches.

use relay_model::{keys, Action, Modifier};
use std::sync::Mutex;

#[derive(Debug, thiserror::Error)]
pub enum InputError {
    #[error("unknown key \"{0}\"")]
    UnknownKey(String),
    #[error("Windows rejected the input (another app may be blocking it, or the target window is elevated)")]
    Rejected,
    #[error("could not start \"{program}\": {reason}")]
    Launch { program: String, reason: String },
    #[error("button actions are only supported on Windows")]
    Unsupported,
}

/// Something that can perform a button's action.
pub trait ActionExecutor: Send + Sync {
    fn execute(&self, action: &Action) -> Result<(), InputError>;
}

/// One key transition in a hotkey sequence.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct KeyStroke {
    pub vk: u16,
    pub extended: bool,
    pub up: bool,
}

fn modifier_key(m: Modifier) -> (u16, bool) {
    match m {
        Modifier::Ctrl => (0xA2, false),  // VK_LCONTROL
        Modifier::Alt => (0xA4, false),   // VK_LMENU
        Modifier::Shift => (0xA0, false), // VK_LSHIFT
        Modifier::Win => (0x5B, true),    // VK_LWIN
    }
}

/// Turns a hotkey into its key transitions: modifiers down (Ctrl, Alt, Shift,
/// Win), key down, key up, modifiers up in reverse order.
pub fn hotkey_strokes(modifiers: &[Modifier], key: &str) -> Result<Vec<KeyStroke>, InputError> {
    let def = keys::find(key).ok_or_else(|| InputError::UnknownKey(key.to_string()))?;
    let mut mods: Vec<Modifier> = modifiers.to_vec();
    mods.sort();
    mods.dedup();
    let mods: Vec<(u16, bool)> = mods.into_iter().map(modifier_key).collect();

    let mut strokes = Vec::with_capacity(mods.len() * 2 + 2);
    strokes.extend(mods.iter().map(|&(vk, extended)| KeyStroke { vk, extended, up: false }));
    strokes.push(KeyStroke { vk: def.vk, extended: def.extended, up: false });
    strokes.push(KeyStroke { vk: def.vk, extended: def.extended, up: true });
    strokes.extend(mods.iter().rev().map(|&(vk, extended)| KeyStroke { vk, extended, up: true }));
    Ok(strokes)
}

/// What to hand to `ShellExecuteExW` for a launch: the program without the
/// quotes a pasted "Copy as path" brings, and the folder to start in, which
/// is the program's own folder when none is given and the program is a path.
pub fn launch_target(program: &str, working_dir: &str) -> (String, Option<String>) {
    let unquote = |s: &str| {
        let s = s.trim();
        s.strip_prefix('"').and_then(|s| s.strip_suffix('"')).unwrap_or(s).trim().to_string()
    };
    let program = unquote(program);
    let dir = unquote(working_dir);
    if !dir.is_empty() {
        return (program, Some(dir));
    }
    // A bare name (`notepad`) or a URL has no folder of its own.
    let is_path = program.contains(['\\', '/']) && !program.contains("://");
    let parent = is_path
        .then(|| std::path::Path::new(&program).parent())
        .flatten()
        .map(|p| p.to_string_lossy().into_owned())
        .filter(|p| !p.is_empty());
    (program, parent)
}

/// Injects input with `SendInput`. A mutex keeps two presses from interleaving.
#[derive(Default)]
pub struct SystemExecutor {
    lock: Mutex<()>,
}

impl SystemExecutor {
    pub fn new() -> Self {
        Self::default()
    }
}

impl ActionExecutor for SystemExecutor {
    fn execute(&self, action: &Action) -> Result<(), InputError> {
        match action {
            Action::Hotkey { modifiers, key } => {
                let strokes = hotkey_strokes(modifiers, key)?;
                let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
                send(&strokes)
            }
            Action::Launch { program, arguments, working_dir } => {
                let (file, dir) = launch_target(program, working_dir);
                launch(&file, arguments.trim(), dir.as_deref())
                    .map_err(|reason| InputError::Launch { program: file, reason })
            }
        }
    }
}

#[cfg(windows)]
fn send(strokes: &[KeyStroke]) -> Result<(), InputError> {
    use windows_sys::Win32::UI::Input::KeyboardAndMouse::{
        MapVirtualKeyW, SendInput, INPUT, INPUT_0, INPUT_KEYBOARD, KEYBDINPUT, KEYEVENTF_EXTENDEDKEY,
        KEYEVENTF_KEYUP, MAPVK_VK_TO_VSC,
    };

    let inputs: Vec<INPUT> = strokes
        .iter()
        .map(|s| {
            let mut flags = 0;
            if s.extended {
                flags |= KEYEVENTF_EXTENDEDKEY;
            }
            if s.up {
                flags |= KEYEVENTF_KEYUP;
            }
            // SAFETY: MapVirtualKeyW has no preconditions.
            let scan = unsafe { MapVirtualKeyW(s.vk as u32, MAPVK_VK_TO_VSC) } as u16;
            INPUT {
                r#type: INPUT_KEYBOARD,
                Anonymous: INPUT_0 {
                    ki: KEYBDINPUT { wVk: s.vk, wScan: scan, dwFlags: flags, time: 0, dwExtraInfo: 0 },
                },
            }
        })
        .collect();

    // SAFETY: `inputs` is a valid slice of INPUT structures of the size passed.
    let sent = unsafe {
        SendInput(inputs.len() as u32, inputs.as_ptr(), std::mem::size_of::<INPUT>() as i32)
    };
    if sent as usize == inputs.len() {
        Ok(())
    } else {
        Err(InputError::Rejected)
    }
}

#[cfg(windows)]
fn launch(file: &str, arguments: &str, dir: Option<&str>) -> Result<(), String> {
    use windows_sys::Win32::System::Com::{
        CoInitializeEx, CoUninitialize, COINIT_APARTMENTTHREADED, COINIT_DISABLE_OLE1DDE,
    };
    use windows_sys::Win32::UI::Shell::{
        ShellExecuteExW, SEE_MASK_DOENVSUBST, SEE_MASK_FLAG_NO_UI, SEE_MASK_NOASYNC, SHELLEXECUTEINFOW,
    };
    use windows_sys::Win32::UI::WindowsAndMessaging::SW_SHOWNORMAL;

    fn wide(s: &str) -> Vec<u16> {
        s.encode_utf16().chain(std::iter::once(0)).collect()
    }
    let verb = wide("open");
    let file_w = wide(file);
    let args_w = wide(arguments);
    let dir_w = dir.map(wide);

    let mut info: SHELLEXECUTEINFOW = unsafe { std::mem::zeroed() };
    info.cbSize = std::mem::size_of::<SHELLEXECUTEINFOW>() as u32;
    // Synchronous, since this thread pumps no messages; no error dialogs on
    // the PC, as the error goes back to the phone; %VARS% in the path expand.
    info.fMask = SEE_MASK_NOASYNC | SEE_MASK_FLAG_NO_UI | SEE_MASK_DOENVSUBST;
    info.lpVerb = verb.as_ptr();
    info.lpFile = file_w.as_ptr();
    info.lpParameters = if arguments.is_empty() { std::ptr::null() } else { args_w.as_ptr() };
    info.lpDirectory = dir_w.as_ref().map_or(std::ptr::null(), |d| d.as_ptr());
    info.nShow = SW_SHOWNORMAL;

    // The shell wants COM on the calling thread. A thread that already has
    // it in another mode refuses, and the launch still works.
    // SAFETY: plain calls; every CoInitializeEx that succeeds is paired with
    // CoUninitialize, and the strings `info` points at outlive the call.
    unsafe {
        let hr = CoInitializeEx(std::ptr::null(), (COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE) as u32);
        let ok = ShellExecuteExW(&mut info) != 0;
        let err = std::io::Error::last_os_error();
        if hr >= 0 {
            CoUninitialize();
        }
        if ok {
            Ok(())
        } else {
            Err(err.to_string())
        }
    }
}

#[cfg(not(windows))]
fn launch(_file: &str, _arguments: &str, _dir: Option<&str>) -> Result<(), String> {
    Err("launching programs is only supported on Windows".into())
}

#[cfg(not(windows))]
fn send(_strokes: &[KeyStroke]) -> Result<(), InputError> {
    Err(InputError::Unsupported)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ctrl_shift_esc_sequence() {
        let s = hotkey_strokes(&[Modifier::Shift, Modifier::Ctrl], "Esc").unwrap();
        let summary: Vec<(u16, bool)> = s.iter().map(|k| (k.vk, k.up)).collect();
        assert_eq!(
            summary,
            vec![(0xA2, false), (0xA0, false), (0x1B, false), (0x1B, true), (0xA0, true), (0xA2, true)]
        );
    }

    #[test]
    fn extended_flags_and_unknown_keys() {
        let s = hotkey_strokes(&[Modifier::Win], "Left").unwrap();
        assert!(s.iter().all(|k| k.extended));
        assert!(matches!(hotkey_strokes(&[], "Bogus"), Err(InputError::UnknownKey(_))));
    }

    #[test]
    fn launch_targets() {
        let t = |p, d| launch_target(p, d);
        assert_eq!(
            t(r#" "C:\Games\Foo\foo.exe" "#, ""),
            (r"C:\Games\Foo\foo.exe".into(), Some(r"C:\Games\Foo".into()))
        );
        assert_eq!(t("notepad", ""), ("notepad".into(), None));
        assert_eq!(t("https://example.com/a/b", ""), ("https://example.com/a/b".into(), None));
        assert_eq!(
            t(r"%WINDIR%\notepad.exe", r#""D:\work""#),
            (r"%WINDIR%\notepad.exe".into(), Some(r"D:\work".into()))
        );
    }
}
