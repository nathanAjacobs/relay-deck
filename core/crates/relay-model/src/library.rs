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
/// Longest OBS scene or source name a control may name.
pub const MAX_OBS_NAME_CHARS: usize = 256;
/// Longest program path or working folder a launch button may name.
pub const MAX_PATH_CHARS: usize = 1024;
/// Longest argument string a launch button may pass (Windows caps a whole
/// command line at 32,767 characters).
pub const MAX_ARGUMENTS_CHARS: usize = 8192;
/// Longest window title text a focus button may look for.
pub const MAX_TITLE_CHARS: usize = 256;
/// Most steps a macro may have.
pub const MAX_MACRO_STEPS: usize = 50;
/// Longest wait, in milliseconds, one macro step may hold.
pub const MAX_MACRO_DELAY_MS: u32 = 60_000;
/// `controlState` key of a macro: 1 while it runs.
pub const MACRO_RUNNING: &str = "running";
/// `controlState` key of an OBS scene, record or stream control: 1 while
/// that scene is on program, or while recording or live.
pub const OBS_ACTIVE: &str = "active";
/// `controlState` key of an OBS mute control: 1 while muted.
pub const OBS_MUTE: &str = "mute";
/// `controlState` key of an OBS visibility control: 1 while shown.
pub const OBS_VISIBLE: &str = "visible";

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
    /// Switches OBS to a scene; lit while it is the program scene.
    ObsScene { scene: String },
    /// Starts or stops recording in OBS; lit while recording.
    ObsRecord,
    /// Starts or stops streaming in OBS; lit while live.
    ObsStream,
    /// Toggles an OBS audio source's mute, showing the live state.
    ObsMute { input: String },
    /// Shows or hides a source or group at the top level of an OBS scene,
    /// showing the live state.
    ObsVisibility { scene: String, source: String },
    /// Runs its steps in order, one after another, when tapped.
    Macro { steps: Vec<MacroStep> },
}

/// One step of a macro.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum MacroStep {
    /// Does what a button would: press a hotkey, start a program or bring a
    /// window to the front.
    Action { action: Action },
    /// Waits `ms` milliseconds before the next step.
    Delay { ms: u32 },
    /// Switches OBS to a scene.
    ObsScene { scene: String },
    /// Starts (`on`) or stops (`off`) recording in OBS, or toggles it.
    ObsRecord { mode: SwitchMode },
    /// Starts (`on`) or stops (`off`) streaming in OBS, or toggles it.
    ObsStream { mode: SwitchMode },
    /// Mutes (`on`) or unmutes (`off`) an OBS audio source, or toggles it.
    ObsMute { input: String, mode: SwitchMode },
    /// Shows (`on`) or hides (`off`) a top-level source or group of an OBS
    /// scene, or toggles it.
    ObsVisibility { scene: String, source: String, mode: SwitchMode },
    /// Mutes (`on`) or unmutes (`off`) a Voicemeeter strip or bus, or toggles it.
    VmMute { target: VmTarget, mode: SwitchMode },
}

/// What a macro step does to something that is on or off. Turning on what
/// is already on, or off what is already off, does nothing.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SwitchMode {
    #[default]
    Toggle,
    On,
    Off,
}

impl SwitchMode {
    /// The new state, given the current one.
    pub fn apply(self, current: bool) -> bool {
        match self {
            SwitchMode::Toggle => !current,
            SwitchMode::On => true,
            SwitchMode::Off => false,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum Action {
    /// Press `modifiers` + `key` together, then release them.
    Hotkey { modifiers: Vec<Modifier>, key: String },
    /// Start a program, as the Run dialog would: `program` is an executable,
    /// a document, a shortcut or a URL, found on `PATH` if it is a bare name.
    /// `arguments` is passed as typed, quotes and all. `workingDir`, when not
    /// empty, is the folder it starts in; otherwise the program's own folder.
    Launch {
        program: String,
        #[serde(default)]
        arguments: String,
        #[serde(default)]
        working_dir: String,
    },
    /// Bring a window to the front, restoring it if minimized. A window
    /// matches when its process is `program` (an executable name like
    /// `chrome.exe`, `.exe` optional, or a full path) and its title contains
    /// `title`, both ignoring case; an empty one matches any. When the front
    /// window already matches, the next matching window comes forward, so
    /// repeated taps cycle through them.
    Focus {
        #[serde(default)]
        program: String,
        #[serde(default)]
        title: String,
    },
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
            ControlKind::Button { .. }
            | ControlKind::VmMute { .. }
            | ControlKind::ObsScene { .. }
            | ControlKind::ObsRecord
            | ControlKind::ObsStream
            | ControlKind::ObsMute { .. }
            | ControlKind::ObsVisibility { .. }
            | ControlKind::Macro { .. } => (1, 1),
            ControlKind::VmGain { .. } => (2, 4),
            ControlKind::VmMeter { .. } => (1, 2),
        }
    }

    pub fn vm_target(&self) -> Option<VmTarget> {
        match self {
            ControlKind::VmGain { target, .. } | ControlKind::VmMute { target } | ControlKind::VmMeter { target } => {
                Some(*target)
            }
            _ => None,
        }
    }

    /// Whether it controls OBS.
    pub fn is_obs(&self) -> bool {
        matches!(
            self,
            ControlKind::ObsScene { .. }
                | ControlKind::ObsRecord
                | ControlKind::ObsStream
                | ControlKind::ObsMute { .. }
                | ControlKind::ObsVisibility { .. }
        )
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
    #[error("\"{0}\" needs a program of 1 to {MAX_PATH_CHARS} characters, arguments of at most {MAX_ARGUMENTS_CHARS} and a working folder of at most {MAX_PATH_CHARS}")]
    BadLaunch(String),
    #[error("\"{0}\" needs a program or window title to look for: a program of at most {MAX_PATH_CHARS} characters and a title of at most {MAX_TITLE_CHARS}")]
    BadFocus(String),
    #[error("\"{0}\" needs an OBS scene or source name of 1 to {MAX_OBS_NAME_CHARS} characters")]
    BadObsName(String),
    #[error("\"{0}\" needs 1 to {MAX_MACRO_STEPS} steps, each wait at most {secs} seconds", secs = MAX_MACRO_DELAY_MS / 1000)]
    BadMacro(String),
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
                ControlKind::Button { action } => validate_action(&c.label, action)?,
                ControlKind::ObsScene { scene: name } | ControlKind::ObsMute { input: name } => {
                    if !is_obs_name(name) {
                        return Err(LibraryError::BadObsName(c.label.clone()));
                    }
                }
                ControlKind::ObsVisibility { scene, source } => {
                    if !is_obs_name(scene) || !is_obs_name(source) {
                        return Err(LibraryError::BadObsName(c.label.clone()));
                    }
                }
                ControlKind::Macro { steps } => validate_macro(&c.label, steps)?,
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

/// Checks a button's action, or a macro step's; `label` names the control in errors.
fn validate_action(label: &str, action: &Action) -> Result<(), LibraryError> {
    match action {
        Action::Hotkey { modifiers, key } => {
            if crate::keys::find(key).is_none() {
                return Err(LibraryError::UnknownKey(key.clone()));
            }
            let unique: HashSet<_> = modifiers.iter().collect();
            if unique.len() != modifiers.len() {
                return Err(LibraryError::DuplicateModifier(label.into()));
            }
        }
        Action::Launch { program, arguments, working_dir } => {
            if program.trim().is_empty()
                || program.chars().count() > MAX_PATH_CHARS
                || arguments.chars().count() > MAX_ARGUMENTS_CHARS
                || working_dir.chars().count() > MAX_PATH_CHARS
            {
                return Err(LibraryError::BadLaunch(label.into()));
            }
        }
        Action::Focus { program, title } => {
            if (program.trim().is_empty() && title.trim().is_empty())
                || program.chars().count() > MAX_PATH_CHARS
                || title.chars().count() > MAX_TITLE_CHARS
            {
                return Err(LibraryError::BadFocus(label.into()));
            }
        }
    }
    Ok(())
}

/// Checks a macro's steps; `label` names the control in errors.
pub fn validate_macro(label: &str, steps: &[MacroStep]) -> Result<(), LibraryError> {
    if steps.is_empty() || steps.len() > MAX_MACRO_STEPS {
        return Err(LibraryError::BadMacro(label.into()));
    }
    steps.iter().try_for_each(|step| validate_step(label, step))
}

fn validate_step(label: &str, step: &MacroStep) -> Result<(), LibraryError> {
    let obs_names = |names: &[&String]| {
        if names.iter().all(|n| is_obs_name(n)) {
            Ok(())
        } else {
            Err(LibraryError::BadObsName(label.into()))
        }
    };
    match step {
        MacroStep::Action { action } => validate_action(label, action),
        MacroStep::Delay { ms } => {
            if *ms > MAX_MACRO_DELAY_MS {
                return Err(LibraryError::BadMacro(label.into()));
            }
            Ok(())
        }
        MacroStep::ObsScene { scene } => obs_names(&[scene]),
        MacroStep::ObsMute { input, .. } => obs_names(&[input]),
        MacroStep::ObsVisibility { scene, source, .. } => obs_names(&[scene, source]),
        MacroStep::ObsRecord { .. } | MacroStep::ObsStream { .. } => Ok(()),
        MacroStep::VmMute { target, .. } => {
            if target.index > VM_MAX_INDEX {
                return Err(LibraryError::BadTarget(label.into()));
            }
            Ok(())
        }
    }
}

fn is_obs_name(name: &str) -> bool {
    !name.trim().is_empty() && name.chars().count() <= MAX_OBS_NAME_CHARS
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
    fn switch_modes() {
        assert!(SwitchMode::Toggle.apply(false));
        assert!(!SwitchMode::Toggle.apply(true));
        assert!(SwitchMode::On.apply(true));
        assert!(!SwitchMode::Off.apply(true));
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

        let mut c = button("A");
        c.kind = ControlKind::ObsScene { scene: "  ".into() };
        assert!(matches!(lib(vec![c]).validate(), Err(LibraryError::BadObsName(_))));

        let mut c = button("A");
        c.kind = ControlKind::ObsMute { input: "x".repeat(MAX_OBS_NAME_CHARS + 1) };
        assert!(matches!(lib(vec![c]).validate(), Err(LibraryError::BadObsName(_))));

        let mut c = button("A");
        c.kind = ControlKind::ObsMute { input: "Mic/Aux".into() };
        let mut d = button("A");
        d.kind = ControlKind::ObsRecord;
        lib(vec![c, d]).validate().unwrap();

        let mut c = button("A");
        c.kind = ControlKind::ObsVisibility { scene: "Game".into(), source: "".into() };
        assert!(matches!(lib(vec![c]).validate(), Err(LibraryError::BadObsName(_))));

        let launch = |program: &str, arguments: &str| {
            let mut c = button("A");
            c.kind = ControlKind::Button {
                action: Action::Launch { program: program.into(), arguments: arguments.into(), working_dir: String::new() },
            };
            lib(vec![c]).validate()
        };
        assert!(matches!(launch(" ", ""), Err(LibraryError::BadLaunch(_))));
        assert!(matches!(launch("x.exe", &"a".repeat(MAX_ARGUMENTS_CHARS + 1)), Err(LibraryError::BadLaunch(_))));
        launch("notepad.exe", r#""C:\notes\to do.txt""#).unwrap();

        let focus = |program: &str, title: &str| {
            let mut c = button("A");
            c.kind = ControlKind::Button { action: Action::Focus { program: program.into(), title: title.into() } };
            lib(vec![c]).validate()
        };
        assert!(matches!(focus(" ", ""), Err(LibraryError::BadFocus(_))));
        assert!(matches!(focus("", &"a".repeat(MAX_TITLE_CHARS + 1)), Err(LibraryError::BadFocus(_))));
        focus("chrome.exe", "").unwrap();
        focus("", "Discord").unwrap();

        let mac = |steps: Vec<MacroStep>| {
            let mut c = button("A");
            c.kind = ControlKind::Macro { steps };
            lib(vec![c]).validate()
        };
        let hotkey = MacroStep::Action { action: Action::Hotkey { modifiers: vec![], key: "A".into() } };
        assert!(matches!(mac(vec![]), Err(LibraryError::BadMacro(_))));
        assert!(matches!(mac(vec![hotkey.clone(); MAX_MACRO_STEPS + 1]), Err(LibraryError::BadMacro(_))));
        assert!(matches!(mac(vec![MacroStep::Delay { ms: MAX_MACRO_DELAY_MS + 1 }]), Err(LibraryError::BadMacro(_))));
        assert!(matches!(
            mac(vec![MacroStep::Action { action: Action::Hotkey { modifiers: vec![], key: "Nope".into() } }]),
            Err(LibraryError::UnknownKey(_))
        ));
        assert!(matches!(mac(vec![MacroStep::ObsScene { scene: " ".into() }]), Err(LibraryError::BadObsName(_))));
        assert!(matches!(
            mac(vec![MacroStep::VmMute { target: VmTarget::bus(8), mode: SwitchMode::On }]),
            Err(LibraryError::BadTarget(_))
        ));
        mac(vec![
            hotkey,
            MacroStep::Delay { ms: 500 },
            MacroStep::ObsScene { scene: "BRB".into() },
            MacroStep::ObsMute { input: "Mic/Aux".into(), mode: SwitchMode::On },
            MacroStep::ObsRecord { mode: SwitchMode::Off },
        ])
        .unwrap();

        // `program` and `title` may each be left out.
        let action: Action = serde_json::from_str(r#"{"type":"focus","title":"Spotify"}"#).unwrap();
        assert_eq!(action, Action::Focus { program: String::new(), title: "Spotify".into() });
        assert_eq!(
            serde_json::to_value(&action).unwrap(),
            serde_json::json!({ "type": "focus", "program": "", "title": "Spotify" })
        );
    }
}
