//! Runs button actions on the PC. v1 only knows hotkeys.

use relay_model::{keys, Action, Modifier};
use std::sync::Mutex;

#[derive(Debug, thiserror::Error)]
pub enum InputError {
    #[error("unknown key \"{0}\"")]
    UnknownKey(String),
    #[error("Windows rejected the input (another app may be blocking it, or the target window is elevated)")]
    Rejected,
    #[error("input injection is only supported on Windows")]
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
}
