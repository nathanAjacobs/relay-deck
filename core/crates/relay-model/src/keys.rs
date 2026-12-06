//! The keys a hotkey button can press. This table is the single source of
//! truth: the desktop GUI asks the core for it over IPC.

use serde::Serialize;

#[derive(Debug, Clone, Copy, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct KeyDef {
    /// Stable name used in layouts, e.g. `"A"`, `"F5"`, `"VolumeUp"`.
    pub name: &'static str,
    /// Grouping for the GUI picker.
    pub group: &'static str,
    /// Windows virtual-key code.
    #[serde(skip)]
    pub vk: u16,
    /// Whether the key needs `KEYEVENTF_EXTENDEDKEY`.
    #[serde(skip)]
    pub extended: bool,
}

const fn k(name: &'static str, group: &'static str, vk: u16, extended: bool) -> KeyDef {
    KeyDef { name, group, vk, extended }
}

macro_rules! range_keys {
    ($group:literal; $($name:literal = $vk:literal),* $(,)?) => {
        [$(k($name, $group, $vk, false)),*]
    };
}

const LETTERS: [KeyDef; 26] = range_keys!["Letters";
    "A" = 0x41, "B" = 0x42, "C" = 0x43, "D" = 0x44, "E" = 0x45, "F" = 0x46, "G" = 0x47,
    "H" = 0x48, "I" = 0x49, "J" = 0x4A, "K" = 0x4B, "L" = 0x4C, "M" = 0x4D, "N" = 0x4E,
    "O" = 0x4F, "P" = 0x50, "Q" = 0x51, "R" = 0x52, "S" = 0x53, "T" = 0x54, "U" = 0x55,
    "V" = 0x56, "W" = 0x57, "X" = 0x58, "Y" = 0x59, "Z" = 0x5A,
];

const DIGITS: [KeyDef; 10] = range_keys!["Digits";
    "0" = 0x30, "1" = 0x31, "2" = 0x32, "3" = 0x33, "4" = 0x34,
    "5" = 0x35, "6" = 0x36, "7" = 0x37, "8" = 0x38, "9" = 0x39,
];

const FUNCTION: [KeyDef; 24] = range_keys!["Function";
    "F1" = 0x70, "F2" = 0x71, "F3" = 0x72, "F4" = 0x73, "F5" = 0x74, "F6" = 0x75,
    "F7" = 0x76, "F8" = 0x77, "F9" = 0x78, "F10" = 0x79, "F11" = 0x7A, "F12" = 0x7B,
    "F13" = 0x7C, "F14" = 0x7D, "F15" = 0x7E, "F16" = 0x7F, "F17" = 0x80, "F18" = 0x81,
    "F19" = 0x82, "F20" = 0x83, "F21" = 0x84, "F22" = 0x85, "F23" = 0x86, "F24" = 0x87,
];

const OTHER: [KeyDef; 51] = [
    k("Enter", "Editing", 0x0D, false),
    k("Esc", "Editing", 0x1B, false),
    k("Tab", "Editing", 0x09, false),
    k("Space", "Editing", 0x20, false),
    k("Backspace", "Editing", 0x08, false),
    k("Delete", "Editing", 0x2E, true),
    k("Insert", "Editing", 0x2D, true),
    k("Home", "Navigation", 0x24, true),
    k("End", "Navigation", 0x23, true),
    k("PageUp", "Navigation", 0x21, true),
    k("PageDown", "Navigation", 0x22, true),
    k("Left", "Navigation", 0x25, true),
    k("Up", "Navigation", 0x26, true),
    k("Right", "Navigation", 0x27, true),
    k("Down", "Navigation", 0x28, true),
    k("PrintScreen", "System", 0x2C, true),
    k("Pause", "System", 0x13, false),
    k("CapsLock", "System", 0x14, false),
    k("NumLock", "System", 0x90, true),
    k("ScrollLock", "System", 0x91, false),
    k("ContextMenu", "System", 0x5D, true),
    k("Minus", "Symbols", 0xBD, false),
    k("Equals", "Symbols", 0xBB, false),
    k("Comma", "Symbols", 0xBC, false),
    k("Period", "Symbols", 0xBE, false),
    k("Slash", "Symbols", 0xBF, false),
    k("Semicolon", "Symbols", 0xBA, false),
    k("Quote", "Symbols", 0xDE, false),
    k("BracketLeft", "Symbols", 0xDB, false),
    k("BracketRight", "Symbols", 0xDD, false),
    k("Backslash", "Symbols", 0xDC, false),
    k("Backquote", "Symbols", 0xC0, false),
    k("Numpad0", "Numpad", 0x60, false),
    k("Numpad1", "Numpad", 0x61, false),
    k("Numpad2", "Numpad", 0x62, false),
    k("Numpad3", "Numpad", 0x63, false),
    k("Numpad4", "Numpad", 0x64, false),
    k("Numpad5", "Numpad", 0x65, false),
    k("Numpad6", "Numpad", 0x66, false),
    k("Numpad7", "Numpad", 0x67, false),
    k("Numpad8", "Numpad", 0x68, false),
    k("Numpad9", "Numpad", 0x69, false),
    k("NumpadAdd", "Numpad", 0x6B, false),
    k("NumpadSubtract", "Numpad", 0x6D, false),
    k("NumpadMultiply", "Numpad", 0x6A, false),
    k("NumpadDivide", "Numpad", 0x6F, true),
    k("VolumeMute", "Media", 0xAD, true),
    k("VolumeDown", "Media", 0xAE, true),
    k("VolumeUp", "Media", 0xAF, true),
    k("MediaPlayPause", "Media", 0xB3, true),
    k("MediaNext", "Media", 0xB0, true),
];

const MORE_MEDIA: [KeyDef; 2] = [
    k("MediaPrev", "Media", 0xB1, true),
    k("MediaStop", "Media", 0xB2, true),
];

/// Every supported key, in display order.
pub fn all() -> impl Iterator<Item = &'static KeyDef> {
    LETTERS
        .iter()
        .chain(DIGITS.iter())
        .chain(FUNCTION.iter())
        .chain(OTHER.iter())
        .chain(MORE_MEDIA.iter())
}

/// Looks a key up by its exact name.
pub fn find(name: &str) -> Option<&'static KeyDef> {
    all().find(|key| key.name == name)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashSet;

    #[test]
    fn names_and_codes_are_unique() {
        let mut names = HashSet::new();
        let mut codes = HashSet::new();
        for key in all() {
            assert!(names.insert(key.name), "duplicate name {}", key.name);
            assert!(codes.insert(key.vk), "duplicate vk {:#x}", key.vk);
        }
        assert_eq!(names.len(), 113);
    }

    #[test]
    fn lookups() {
        assert_eq!(find("A").unwrap().vk, 0x41);
        assert_eq!(find("F24").unwrap().vk, 0x87);
        assert!(find("VolumeUp").unwrap().extended);
        assert!(find("a").is_none());
    }
}
