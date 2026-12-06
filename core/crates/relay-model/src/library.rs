//! The control library: everything the PC offers to phones. The desktop app
//! edits it; each phone decides where (and whether) to place each control.

use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use uuid::Uuid;

pub const MAX_CONTROLS: usize = 200;
pub const MAX_LABEL_CHARS: usize = 64;
/// Highest strip or bus index any Voicemeeter edition has (Potato: 8 of each).
pub const VM_MAX_INDEX: u8 = 7;
/// Voicemeeter's fader range, in dB.
pub const GAIN_MIN_DB: f64 = -60.0;
pub const GAIN_MAX_DB: f64 = 12.0;

/// The controls the PC offers. Bumped by the core on every save.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Library {
    pub version: u64,
    pub controls: Vec<Control>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Control {
    pub id: Uuid,
    pub label: String,
    /// `#RRGGBB`.
    pub color: String,
    pub kind: ControlKind,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum ControlKind {
    /// A button that runs an action when tapped.
    Button { action: Action },
    /// A Voicemeeter channel strip: a gain fader with the strip's or bus's
    /// buttons (mute, solo, mono and routing, as the edition offers them),
    /// optionally with a level meter.
    VmGain { target: VmTarget, meter: bool },
    /// A Voicemeeter mute toggle showing the live mute state.
    VmMute { target: VmTarget },
    /// A Voicemeeter level meter.
    VmMeter { target: VmTarget },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum Action {
    /// Press `modifiers` + `key` together, then release them.
    Hotkey { modifiers: Vec<Modifier>, key: String },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Modifier {
    Ctrl,
    Alt,
    Shift,
    Win,
}

/// A Voicemeeter input strip or output bus.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VmTarget {
    pub kind: VmChannelKind,
    /// 0-based, as in Voicemeeter's `Strip[i]` / `Bus[i]`.
    pub index: u8,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum VmChannelKind {
    Strip,
    Bus,
}

impl VmTarget {
    pub fn strip(index: u8) -> Self {
        Self { kind: VmChannelKind::Strip, index }
    }

    pub fn bus(index: u8) -> Self {
        Self { kind: VmChannelKind::Bus, index }
    }

    /// A Voicemeeter parameter name, e.g. `Strip[0].Gain`.
    pub fn param(&self, name: &str) -> String {
        let kind = match self.kind {
            VmChannelKind::Strip => "Strip",
            VmChannelKind::Bus => "Bus",
        };
        format!("{kind}[{}].{name}", self.index)
    }
}

/// One setting of a strip or bus. Its [`key`](VmParam::key) names it in
/// `controlState` values and in a `press` from a phone.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum VmParam {
    /// In dB.
    Gain,
    Mute,
    Solo,
    Mono,
    /// Routing to hardware bus A1..A5.
    A(u8),
    /// Routing to virtual bus B1..B3.
    B(u8),
}

impl VmParam {
    /// `gain`, `mute`, `solo`, `mono`, `A1`..`A5`, `B1`..`B3`.
    pub fn key(&self) -> String {
        match self {
            VmParam::Gain => "gain".into(),
            VmParam::Mute => "mute".into(),
            VmParam::Solo => "solo".into(),
            VmParam::Mono => "mono".into(),
            VmParam::A(n) => format!("A{n}"),
            VmParam::B(n) => format!("B{n}"),
        }
    }

    pub fn parse(key: &str) -> Option<Self> {
        let bus = |rest: &str, max: u8| rest.parse::<u8>().ok().filter(|n| (1..=max).contains(n));
        match key {
            "gain" => Some(VmParam::Gain),
            "mute" => Some(VmParam::Mute),
            "solo" => Some(VmParam::Solo),
            "mono" => Some(VmParam::Mono),
            _ => {
                if let Some(rest) = key.strip_prefix('A') {
                    bus(rest, 5).map(VmParam::A)
                } else if let Some(rest) = key.strip_prefix('B') {
                    bus(rest, 3).map(VmParam::B)
                } else {
                    None
                }
            }
        }
    }

    /// The name in Voicemeeter's API, e.g. `Mute` or `A1`.
    pub fn vm_name(&self) -> String {
        match self {
            VmParam::Gain => "Gain".into(),
            VmParam::Mute => "Mute".into(),
            VmParam::Solo => "Solo".into(),
            VmParam::Mono => "Mono".into(),
            VmParam::A(_) | VmParam::B(_) => self.key(),
        }
    }

    /// Whether it is an on/off button (everything but gain).
    pub fn is_toggle(&self) -> bool {
        *self != VmParam::Gain
    }
}

impl ControlKind {
    /// The size, in grid cells (columns, rows), a new widget gets on a phone.
    pub fn default_size(&self) -> (u8, u8) {
        match self {
            ControlKind::Button { .. } | ControlKind::VmMute { .. } => (1, 1),
            ControlKind::VmGain { .. } => (2, 4),
            ControlKind::VmMeter { .. } => (1, 2),
        }
    }

    pub fn vm_target(&self) -> Option<VmTarget> {
        match self {
            ControlKind::Button { .. } => None,
            ControlKind::VmGain { target, .. } | ControlKind::VmMute { target } | ControlKind::VmMeter { target } => {
                Some(*target)
            }
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum LibraryError {
    #[error("there can be at most {MAX_CONTROLS} controls")]
    TooMany,
    #[error("two controls share the id {0}")]
    DuplicateId(Uuid),
    #[error("label \"{0}\" is longer than {MAX_LABEL_CHARS} characters")]
    LabelTooLong(String),
    #[error("color \"{0}\" is not of the form #RRGGBB")]
    BadColor(String),
    #[error("unknown key \"{0}\"")]
    UnknownKey(String),
    #[error("\"{0}\" repeats a modifier")]
    DuplicateModifier(String),
    #[error("\"{0}\" points at a Voicemeeter strip or bus that does not exist")]
    BadTarget(String),
}

impl Library {
    /// A few media buttons so a fresh install has something to show.
    pub fn starter() -> Self {
        let media = |label: &str, key: &str, color: &str| Control {
            id: Uuid::new_v4(),
            label: label.into(),
            color: color.into(),
            kind: ControlKind::Button { action: Action::Hotkey { modifiers: vec![], key: key.into() } },
        };
        Library {
            version: 1,
            controls: vec![
                media("Play / Pause", "MediaPlayPause", "#3B82F6"),
                media("Mute", "VolumeMute", "#EF4444"),
                media("Vol -", "VolumeDown", "#6B7280"),
                media("Vol +", "VolumeUp", "#6B7280"),
            ],
        }
    }

    pub fn control(&self, id: Uuid) -> Option<&Control> {
        self.controls.iter().find(|c| c.id == id)
    }

    pub fn ids(&self) -> HashSet<Uuid> {
        self.controls.iter().map(|c| c.id).collect()
    }

    pub fn validate(&self) -> Result<(), LibraryError> {
        if self.controls.len() > MAX_CONTROLS {
            return Err(LibraryError::TooMany);
        }
        let mut ids = HashSet::new();
        for c in &self.controls {
            if !ids.insert(c.id) {
                return Err(LibraryError::DuplicateId(c.id));
            }
            if c.label.chars().count() > MAX_LABEL_CHARS {
                return Err(LibraryError::LabelTooLong(c.label.clone()));
            }
            if !is_hex_color(&c.color) {
                return Err(LibraryError::BadColor(c.color.clone()));
            }
            match &c.kind {
                ControlKind::Button { action: Action::Hotkey { modifiers, key } } => {
                    if crate::keys::find(key).is_none() {
                        return Err(LibraryError::UnknownKey(key.clone()));
                    }
                    let unique: HashSet<_> = modifiers.iter().collect();
                    if unique.len() != modifiers.len() {
                        return Err(LibraryError::DuplicateModifier(c.label.clone()));
                    }
                }
                other => {
                    if other.vm_target().is_some_and(|t| t.index > VM_MAX_INDEX) {
                        return Err(LibraryError::BadTarget(c.label.clone()));
                    }
                }
            }
        }
        Ok(())
    }
}

pub(crate) fn is_hex_color(s: &str) -> bool {
    s.len() == 7 && s.starts_with('#') && s[1..].chars().all(|c| c.is_ascii_hexdigit())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn button(key: &str) -> Control {
        Control {
            id: Uuid::new_v4(),
            label: "x".into(),
            color: "#112233".into(),
            kind: ControlKind::Button { action: Action::Hotkey { modifiers: vec![Modifier::Ctrl], key: key.into() } },
        }
    }

    #[test]
    fn starter_is_valid() {
        Library::starter().validate().unwrap();
    }

    #[test]
    fn params() {
        assert_eq!(VmTarget::strip(0).param("Gain"), "Strip[0].Gain");
        assert_eq!(VmTarget::bus(4).param("Mute"), "Bus[4].Mute");
        for p in [VmParam::Gain, VmParam::Mono, VmParam::A(5), VmParam::B(1)] {
            assert_eq!(VmParam::parse(&p.key()), Some(p));
        }
        assert_eq!(VmParam::A(2).vm_name(), "A2");
        assert_eq!(VmParam::parse("A6"), None);
        assert_eq!(VmParam::parse("B0"), None);
        assert_eq!(VmParam::parse("Gain"), None);
    }

    #[test]
    fn rejects_bad_libraries() {
        let lib = |controls| Library { version: 1, controls };

        let a = button("C");
        assert_eq!(lib(vec![a.clone(), a.clone()]).validate(), Err(LibraryError::DuplicateId(a.id)));

        let mut c = button("C");
        c.color = "red".into();
        assert!(matches!(lib(vec![c]).validate(), Err(LibraryError::BadColor(_))));

        assert!(matches!(lib(vec![button("Nope")]).validate(), Err(LibraryError::UnknownKey(_))));

        let mut c = button("A");
        c.kind = ControlKind::Button {
            action: Action::Hotkey { modifiers: vec![Modifier::Alt, Modifier::Alt], key: "A".into() },
        };
        assert!(matches!(lib(vec![c]).validate(), Err(LibraryError::DuplicateModifier(_))));

        let mut c = button("A");
        c.kind = ControlKind::VmGain { target: VmTarget::bus(8), meter: true };
        assert!(matches!(lib(vec![c]).validate(), Err(LibraryError::BadTarget(_))));

        let mut c = button("A");
        c.kind = ControlKind::VmMute { target: VmTarget::strip(7) };
        lib(vec![c]).validate().unwrap();
    }
}
