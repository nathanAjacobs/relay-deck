//! Runs button actions on the PC: hotkeys, program launches and bringing
//! windows to the front.

use relay_model::ipc::WindowInfo;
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
    #[error("no open window matches {0}")]
    NoWindow(String),
    #[error("Windows would not bring \"{0}\" to the front")]
    Focus(String),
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

/// Which windows a focus button brings forward. Both parts ignore case, and
/// an empty part matches any window.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WindowRule {
    /// A full path, or an executable name with or without `.exe`.
    program: String,
    title: String,
}

impl WindowRule {
    pub fn new(program: &str, title: &str) -> Self {
        let program = program.trim();
        let program = program
            .strip_prefix('"')
            .and_then(|p| p.strip_suffix('"'))
            .unwrap_or(program);
        Self {
            program: program.trim().to_lowercase(),
            title: title.trim().to_lowercase(),
        }
    }

    /// Whether a window with this title, of the process at `path`, matches.
    pub fn matches(&self, path: &str, title: &str) -> bool {
        if !self.title.is_empty() && !title.to_lowercase().contains(&self.title) {
            return false;
        }
        if self.program.is_empty() {
            return true;
        }
        let path = path.to_lowercase().replace('/', "\\");
        let rule = self.program.replace('/', "\\");
        if rule.contains('\\') {
            return path == rule;
        }
        let name = path.rsplit('\\').next().unwrap_or(&path);
        name == rule || name.strip_suffix(".exe") == Some(rule.as_str())
    }

    /// What it looks for, for an error message.
    fn describe(&self) -> String {
        match (self.program.is_empty(), self.title.is_empty()) {
            (false, true) => format!("\"{}\"", self.program),
            (true, false) => format!("the title \"{}\"", self.title),
            _ => format!("\"{}\" with the title \"{}\"", self.program, self.title),
        }
    }
}

/// Of the matching windows, front first, the one to bring forward: the
/// frontmost, or while that one is already in front, the rearmost, so that
/// repeated presses cycle through every match.
pub fn pick_window<T: PartialEq + Copy>(matches: &[T], foreground: Option<T>) -> Option<T> {
    match matches {
        [] => None,
        [first, .., last] if Some(*first) == foreground => Some(*last),
        [first, ..] => Some(*first),
    }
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
            Action::Focus { program, title } => {
                let rule = WindowRule::new(program, title);
                let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
                focus(&rule)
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

/// The windows Alt+Tab would show, front first.
pub fn list_windows() -> Vec<WindowInfo> {
    windows::top_level()
        .into_iter()
        .map(|w| WindowInfo {
            title: w.title,
            path: w.path,
        })
        .collect()
}

fn focus(rule: &WindowRule) -> Result<(), InputError> {
    let found: Vec<_> = windows::top_level()
        .into_iter()
        .filter(|w| rule.matches(&w.path, &w.title))
        .collect();
    let handles: Vec<_> = found.iter().map(|w| w.handle).collect();
    let target = pick_window(&handles, windows::foreground())
        .ok_or_else(|| InputError::NoWindow(rule.describe()))?;
    let title = found
        .iter()
        .find(|w| w.handle == target)
        .map(|w| w.title.clone())
        .unwrap_or_default();
    if windows::activate(target) {
        Ok(())
    } else {
        Err(InputError::Focus(title))
    }
}

#[cfg(windows)]
mod windows {
    use windows_sys::Win32::Foundation::{CloseHandle, BOOL, HWND, LPARAM};
    use windows_sys::Win32::Graphics::Dwm::{DwmGetWindowAttribute, DWMWA_CLOAKED};
    use windows_sys::Win32::System::Threading::{
        AttachThreadInput, GetCurrentThreadId, OpenProcess, QueryFullProcessImageNameW,
        PROCESS_NAME_WIN32, PROCESS_QUERY_LIMITED_INFORMATION,
    };
    use windows_sys::Win32::UI::Input::KeyboardAndMouse::{SendInput, INPUT, INPUT_0, INPUT_MOUSE};
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        BringWindowToTop, EnumWindows, GetForegroundWindow, GetShellWindow, GetWindow,
        GetWindowLongW, GetWindowTextLengthW, GetWindowTextW, GetWindowThreadProcessId, IsIconic,
        IsWindowVisible, ShowWindow, GWL_EXSTYLE, GW_OWNER, SW_RESTORE, WS_EX_TOOLWINDOW,
    };

    /// A window handle, kept as an integer so it can cross threads.
    pub type Handle = isize;

    pub struct Window {
        pub handle: Handle,
        pub title: String,
        pub path: String,
    }

    pub fn foreground() -> Option<Handle> {
        // SAFETY: no preconditions.
        let h = unsafe { GetForegroundWindow() };
        (!h.is_null()).then_some(h as Handle)
    }

    /// Visible, uncloaked, unowned windows with a title that are not tool
    /// windows nor the desktop: what Alt+Tab shows. EnumWindows goes front
    /// to back.
    pub fn top_level() -> Vec<Window> {
        unsafe extern "system" fn collect(hwnd: HWND, out: LPARAM) -> BOOL {
            // SAFETY: `out` is the `&mut Vec<HWND>` passed to EnumWindows below.
            unsafe { (*(out as *mut Vec<HWND>)).push(hwnd) };
            1
        }
        let mut all: Vec<HWND> = Vec::new();
        // SAFETY: the callback only pushes onto `all`, which outlives the call.
        unsafe { EnumWindows(Some(collect), &mut all as *mut Vec<HWND> as LPARAM) };
        // SAFETY: no preconditions.
        let shell = unsafe { GetShellWindow() };
        all.into_iter()
            .filter(|&h| h != shell && switchable(h))
            .filter_map(|h| {
                let title = title(h);
                (!title.trim().is_empty()).then(|| Window {
                    handle: h as Handle,
                    title,
                    path: process_path(h),
                })
            })
            .collect()
    }

    fn switchable(h: HWND) -> bool {
        // SAFETY: plain queries on a handle EnumWindows just gave; a window
        // that closed since makes them fail harmlessly.
        unsafe {
            if IsWindowVisible(h) == 0 || !GetWindow(h, GW_OWNER).is_null() {
                return false;
            }
            if GetWindowLongW(h, GWL_EXSTYLE) as u32 & WS_EX_TOOLWINDOW != 0 {
                return false;
            }
            // Suspended store apps and windows on other virtual desktops are
            // cloaked: there, but not shown.
            let mut cloaked: u32 = 0;
            let hr = DwmGetWindowAttribute(
                h,
                DWMWA_CLOAKED as u32,
                &mut cloaked as *mut u32 as *mut _,
                std::mem::size_of::<u32>() as u32,
            );
            hr < 0 || cloaked == 0
        }
    }

    fn title(h: HWND) -> String {
        // SAFETY: the buffer is as long as the length passed.
        unsafe {
            let len = GetWindowTextLengthW(h);
            if len <= 0 {
                return String::new();
            }
            let mut buf = vec![0u16; len as usize + 1];
            let n = GetWindowTextW(h, buf.as_mut_ptr(), buf.len() as i32);
            String::from_utf16_lossy(&buf[..n.max(0) as usize])
        }
    }

    fn process_path(h: HWND) -> String {
        // SAFETY: the process handle is closed on every path, and the buffer
        // is as long as the size passed.
        unsafe {
            let mut pid = 0u32;
            GetWindowThreadProcessId(h, &mut pid);
            let process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
            if process.is_null() {
                return String::new();
            }
            let mut buf = vec![0u16; 1024];
            let mut len = buf.len() as u32;
            let ok =
                QueryFullProcessImageNameW(process, PROCESS_NAME_WIN32, buf.as_mut_ptr(), &mut len)
                    != 0;
            CloseHandle(process);
            if ok {
                String::from_utf16_lossy(&buf[..len as usize])
            } else {
                String::new()
            }
        }
    }

    /// Restores the window if minimized and brings it to the front.
    pub fn activate(handle: Handle) -> bool {
        use windows_sys::Win32::UI::WindowsAndMessaging::SetForegroundWindow;
        let h = handle as HWND;
        // SAFETY: plain calls on a window handle; a window that closed since
        // makes them fail, which is reported.
        unsafe {
            if IsIconic(h) != 0 {
                ShowWindow(h, SW_RESTORE);
            }
            // Windows lets only the process that got the last input take the
            // foreground. An empty mouse input makes that the core.
            let input = INPUT {
                r#type: INPUT_MOUSE,
                Anonymous: INPUT_0 {
                    mi: std::mem::zeroed(),
                },
            };
            SendInput(1, &input, std::mem::size_of::<INPUT>() as i32);
            if SetForegroundWindow(h) != 0 {
                return true;
            }
            // Failing that, share input state with the front window's thread.
            let front = GetForegroundWindow();
            let front_thread = GetWindowThreadProcessId(front, std::ptr::null_mut());
            let me = GetCurrentThreadId();
            let attached = front_thread != 0
                && front_thread != me
                && AttachThreadInput(me, front_thread, 1) != 0;
            BringWindowToTop(h);
            let ok = SetForegroundWindow(h) != 0;
            if attached {
                AttachThreadInput(me, front_thread, 0);
            }
            ok || GetForegroundWindow() == h
        }
    }
}

#[cfg(not(windows))]
mod windows {
    pub type Handle = isize;

    pub struct Window {
        pub handle: Handle,
        pub title: String,
        pub path: String,
    }

    pub fn foreground() -> Option<Handle> {
        None
    }

    pub fn top_level() -> Vec<Window> {
        Vec::new()
    }

    pub fn activate(_handle: Handle) -> bool {
        false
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
    fn window_rules() {
        let chrome = r"C:\Program Files\Google\Chrome\Application\chrome.exe";
        assert!(WindowRule::new("chrome.exe", "").matches(chrome, "New Tab - Google Chrome"));
        assert!(WindowRule::new("Chrome", "").matches(chrome, ""));
        assert!(WindowRule::new(&format!("\"{}\"", chrome.to_uppercase()), "").matches(chrome, ""));
        assert!(
            WindowRule::new("C:/Program Files/Google/Chrome/Application/chrome.exe", "")
                .matches(chrome, "")
        );
        assert!(!WindowRule::new("chrom", "").matches(chrome, ""));
        assert!(!WindowRule::new(r"D:\chrome.exe", "").matches(chrome, ""));
        assert!(WindowRule::new("", "google chrome").matches(chrome, "New Tab - Google Chrome"));
        assert!(!WindowRule::new("chrome", "Discord").matches(chrome, "New Tab - Google Chrome"));
        assert!(WindowRule::new("", "Discord").matches("", "#general - Discord"));
        assert!(!WindowRule::new("discord", "").matches("", "#general - Discord"));
    }

    #[test]
    fn picking_cycles_through_matches() {
        assert_eq!(pick_window::<isize>(&[], Some(1)), None);
        assert_eq!(pick_window(&[1, 2, 3], None), Some(1));
        assert_eq!(pick_window(&[1, 2, 3], Some(9)), Some(1));
        assert_eq!(pick_window(&[1, 2, 3], Some(1)), Some(3));
        assert_eq!(pick_window(&[1], Some(1)), Some(1));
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
