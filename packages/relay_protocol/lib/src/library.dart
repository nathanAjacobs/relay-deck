/// The control library the PC offers. Mirrors `core/crates/relay-model/src/library.rs`.
library;

const int maxControls = 200;
const int maxLabelChars = 64;

/// Highest strip or bus index any Voicemeeter edition has.
const int vmMaxIndex = 7;

/// Voicemeeter's fader range, in dB.
const double gainMinDb = -60;
const double gainMaxDb = 12;

/// Longest program path or working folder a launch button may name.
const int maxPathChars = 1024;

/// Longest argument string a launch button may pass.
const int maxArgumentsChars = 8192;

/// Longest window title text a focus button may look for.
const int maxTitleChars = 256;

/// Longest OBS scene or source name a control may name.
const int maxObsNameChars = 256;

/// Most steps a macro may have.
const int maxMacroSteps = 50;

/// Longest wait, in milliseconds, one macro step may hold.
const int maxMacroDelayMs = 60000;

enum Modifier {
  ctrl('Ctrl'),
  alt('Alt'),
  shift('Shift'),
  win('Win');

  const Modifier(this.label);

  /// Display name.
  final String label;

  static Modifier fromJson(String s) =>
      Modifier.values.firstWhere((m) => m.name == s, orElse: () => throw FormatException('unknown modifier $s'));
}

/// What a button does: press a hotkey, start a program or bring a window to
/// the front.
sealed class ButtonAction {
  const ButtonAction();

  Map<String, dynamic> toJson();

  String describe();

  static ButtonAction fromJson(Map<String, dynamic> json) => switch (json['type']) {
    'hotkey' => HotkeyAction(
      modifiers: [for (final m in json['modifiers'] as List) Modifier.fromJson(m as String)],
      key: json['key'] as String,
    ),
    'launch' => LaunchAction(
      program: json['program'] as String,
      arguments: json['arguments'] as String? ?? '',
      workingDir: json['workingDir'] as String? ?? '',
    ),
    'focus' => FocusAction(program: json['program'] as String? ?? '', title: json['title'] as String? ?? ''),
    final t => throw FormatException('unknown action type $t'),
  };
}

class HotkeyAction extends ButtonAction {
  const HotkeyAction({this.modifiers = const [], required this.key});

  final List<Modifier> modifiers;

  /// Key name from the core's key table, e.g. `A`, `F5`, `VolumeUp`.
  final String key;

  /// Modifiers in the canonical Ctrl, Alt, Shift, Win order.
  List<Modifier> get sortedModifiers => [...modifiers]..sort((a, b) => a.index.compareTo(b.index));

  @override
  String describe() => [...sortedModifiers.map((m) => m.label), key].join(' + ');

  @override
  Map<String, dynamic> toJson() => {'type': 'hotkey', 'modifiers': [for (final m in modifiers) m.name], 'key': key};

  HotkeyAction copyWith({List<Modifier>? modifiers, String? key}) =>
      HotkeyAction(modifiers: modifiers ?? this.modifiers, key: key ?? this.key);

  @override
  bool operator ==(Object other) =>
      other is HotkeyAction &&
      other.key == key &&
      other.modifiers.length == modifiers.length &&
      other.sortedModifiers.indexed.every((e) => e.$2 == sortedModifiers[e.$1]);

  @override
  int get hashCode => Object.hash(key, Object.hashAll(sortedModifiers));
}

/// Starts a program on the PC, as the Run dialog would: an executable, a
/// document, a shortcut or a URL.
class LaunchAction extends ButtonAction {
  const LaunchAction({required this.program, this.arguments = '', this.workingDir = ''});

  /// A path, or a bare name found on `PATH`, e.g. `notepad`.
  final String program;

  /// Passed as typed, quotes and all.
  final String arguments;

  /// The folder it starts in. Empty means the program's own folder.
  final String workingDir;

  /// The file name without its folder, e.g. `obs64.exe`.
  String get programName {
    final p = program.trim().replaceAll('"', '');
    final i = p.lastIndexOf(RegExp(r'[\\/]'));
    return i < 0 || p.contains('://') ? p : p.substring(i + 1);
  }

  @override
  String describe() => arguments.trim().isEmpty ? 'Run $programName' : 'Run $programName ${arguments.trim()}';

  @override
  Map<String, dynamic> toJson() => {'type': 'launch', 'program': program, 'arguments': arguments, 'workingDir': workingDir};

  LaunchAction copyWith({String? program, String? arguments, String? workingDir}) => LaunchAction(
    program: program ?? this.program,
    arguments: arguments ?? this.arguments,
    workingDir: workingDir ?? this.workingDir,
  );

  @override
  bool operator ==(Object other) =>
      other is LaunchAction && other.program == program && other.arguments == arguments && other.workingDir == workingDir;

  @override
  int get hashCode => Object.hash(program, arguments, workingDir);
}

/// Brings a window on the PC to the front, restoring it if minimized. A
/// window matches when its process is [program] and its title contains
/// [title], both ignoring case; an empty one matches any. Pressing it while a
/// match is already in front brings the next match forward.
class FocusAction extends ButtonAction {
  const FocusAction({this.program = '', this.title = ''});

  /// An executable name like `chrome.exe` (`.exe` optional) or a full path.
  final String program;

  /// Text the window's title contains.
  final String title;

  /// Whether it names something to look for.
  bool get isComplete => program.trim().isNotEmpty || title.trim().isNotEmpty;

  /// The file name without its folder, e.g. `chrome.exe`.
  String get programName {
    final p = program.trim().replaceAll('"', '');
    return p.substring(p.lastIndexOf(RegExp(r'[\\/]')) + 1);
  }

  @override
  String describe() => switch ((programName, title.trim())) {
    ('', '') => 'Bring a window to the front',
    (final p, '') => 'Bring $p to the front',
    ('', final t) => 'Bring "$t" to the front',
    (final p, final t) => 'Bring "$t" ($p) to the front',
  };

  @override
  Map<String, dynamic> toJson() => {'type': 'focus', 'program': program, 'title': title};

  FocusAction copyWith({String? program, String? title}) =>
      FocusAction(program: program ?? this.program, title: title ?? this.title);

  @override
  bool operator ==(Object other) => other is FocusAction && other.program == program && other.title == title;

  @override
  int get hashCode => Object.hash(program, title);
}

enum VmChannelKind {
  strip('Strip'),
  bus('Bus');

  const VmChannelKind(this.label);
  final String label;

  static VmChannelKind fromJson(String s) =>
      VmChannelKind.values.firstWhere((k) => k.name == s, orElse: () => throw FormatException('unknown channel $s'));
}

/// A Voicemeeter input strip or output bus.
class VmTarget {
  const VmTarget(this.kind, this.index);
  const VmTarget.strip(this.index) : kind = VmChannelKind.strip;
  const VmTarget.bus(this.index) : kind = VmChannelKind.bus;

  final VmChannelKind kind;

  /// 0-based, as in Voicemeeter's `Strip[i]` / `Bus[i]`.
  final int index;

  factory VmTarget.fromJson(Map<String, dynamic> j) =>
      VmTarget(VmChannelKind.fromJson(j['kind'] as String), j['index'] as int);

  Map<String, dynamic> toJson() => {'kind': kind.name, 'index': index};

  @override
  bool operator ==(Object other) => other is VmTarget && other.kind == kind && other.index == index;

  @override
  int get hashCode => Object.hash(kind, index);

  @override
  String toString() => '${kind.label} ${index + 1}';
}

/// Keys of a channel strip's values and buttons, as in `controlState`.
abstract final class VmParam {
  static const gain = 'gain';
  static const mute = 'mute';
  static const solo = 'solo';
  static const mono = 'mono';

  /// Whether [key] is a routing button: `A1`..`A5`, `B1`..`B3`.
  static bool isRoute(String key) => RegExp(r'^[AB][1-5]$').hasMatch(key);

  /// Routing keys in Voicemeeter's order: A1, A2, .., B1, B2, ..
  static List<String> routes(Iterable<String> keys) => keys.where(isRoute).toList()..sort();
}

/// What a control is.
sealed class ControlKind {
  const ControlKind();

  String get type;

  Map<String, dynamic> fields();

  Map<String, dynamic> toJson() => {'type': type, ...fields()};

  /// The size (columns, rows) a new widget gets on a phone.
  (int, int) get defaultSize;

  /// Short description for lists, e.g. `Ctrl + C` or `Strip 1 gain`.
  String describe();

  static ControlKind fromJson(Map<String, dynamic> j) => switch (j['type']) {
    'button' => ButtonKind(ButtonAction.fromJson(j['action'] as Map<String, dynamic>)),
    'vmGain' => VmGainKind(VmTarget.fromJson(j['target'] as Map<String, dynamic>), meter: j['meter'] as bool),
    'vmMute' => VmMuteKind(VmTarget.fromJson(j['target'] as Map<String, dynamic>)),
    'vmMeter' => VmMeterKind(VmTarget.fromJson(j['target'] as Map<String, dynamic>)),
    'obsScene' => ObsSceneKind(j['scene'] as String),
    'obsRecord' => const ObsRecordKind(),
    'obsStream' => const ObsStreamKind(),
    'obsMute' => ObsMuteKind(j['input'] as String),
    'obsVisibility' => ObsVisibilityKind(j['scene'] as String, j['source'] as String),
    'macro' => MacroKind([for (final s in j['steps'] as List) MacroStep.fromJson(s as Map<String, dynamic>)]),
    final t => throw FormatException('unknown control type $t'),
  };
}

/// A button that runs an action when tapped.
class ButtonKind extends ControlKind {
  const ButtonKind(this.action);
  final ButtonAction action;

  @override
  String get type => 'button';
  @override
  Map<String, dynamic> fields() => {'action': action.toJson()};
  @override
  (int, int) get defaultSize => (1, 1);
  @override
  String describe() => action.describe();
}

/// Controls bound to a Voicemeeter strip or bus.
sealed class VmKind extends ControlKind {
  const VmKind(this.target);
  final VmTarget target;
}

/// A channel strip: a gain fader with the strip's or bus's buttons (mute,
/// solo, mono and routing, as the running edition offers them), optionally
/// with a level meter.
class VmGainKind extends VmKind {
  const VmGainKind(super.target, {this.meter = true});
  final bool meter;

  @override
  String get type => 'vmGain';
  @override
  Map<String, dynamic> fields() => {'target': target.toJson(), 'meter': meter};
  @override
  (int, int) get defaultSize => (2, 4);
  @override
  String describe() => '$target channel strip';
}

/// A mute toggle showing the live mute state.
class VmMuteKind extends VmKind {
  const VmMuteKind(super.target);

  @override
  String get type => 'vmMute';
  @override
  Map<String, dynamic> fields() => {'target': target.toJson()};
  @override
  (int, int) get defaultSize => (1, 1);
  @override
  String describe() => '$target mute';
}

/// A level meter.
class VmMeterKind extends VmKind {
  const VmMeterKind(super.target);

  @override
  String get type => 'vmMeter';
  @override
  Map<String, dynamic> fields() => {'target': target.toJson()};
  @override
  (int, int) get defaultSize => (1, 2);
  @override
  String describe() => '$target level';
}

/// Keys of OBS controls' values, as in `controlState`.
abstract final class ObsKeys {
  /// 1 while the scene is on program, or while recording or live.
  static const active = 'active';

  /// 1 while the audio source is muted.
  static const mute = 'mute';

  /// 1 while the source or group is shown.
  static const visible = 'visible';
}

/// Controls that act on OBS Studio.
sealed class ObsKind extends ControlKind {
  const ObsKind();

  @override
  (int, int) get defaultSize => (1, 1);
}

/// Switches OBS to a scene; lit while it is the program scene.
class ObsSceneKind extends ObsKind {
  const ObsSceneKind(this.scene);
  final String scene;

  @override
  String get type => 'obsScene';
  @override
  Map<String, dynamic> fields() => {'scene': scene};
  @override
  String describe() => 'OBS scene "$scene"';
}

/// Starts or stops recording; lit while recording.
class ObsRecordKind extends ObsKind {
  const ObsRecordKind();

  @override
  String get type => 'obsRecord';
  @override
  Map<String, dynamic> fields() => const {};
  @override
  String describe() => 'OBS recording';
}

/// Starts or stops streaming; lit while live.
class ObsStreamKind extends ObsKind {
  const ObsStreamKind();

  @override
  String get type => 'obsStream';
  @override
  Map<String, dynamic> fields() => const {};
  @override
  String describe() => 'OBS streaming';
}

/// Toggles an OBS audio source's mute, showing the live state.
class ObsMuteKind extends ObsKind {
  const ObsMuteKind(this.input);
  final String input;

  @override
  String get type => 'obsMute';
  @override
  Map<String, dynamic> fields() => {'input': input};
  @override
  String describe() => 'OBS mute "$input"';
}

/// Shows or hides a source or group at the top level of a scene, showing the
/// live state.
class ObsVisibilityKind extends ObsKind {
  const ObsVisibilityKind(this.scene, this.source);
  final String scene;
  final String source;

  @override
  String get type => 'obsVisibility';
  @override
  Map<String, dynamic> fields() => {'scene': scene, 'source': source};
  @override
  String describe() => 'OBS show/hide "$source" in "$scene"';
}

/// Keys of a macro's values, as in `controlState`.
abstract final class MacroKeys {
  /// 1 while the macro runs.
  static const running = 'running';
}

/// Runs its steps in order, one after another, when tapped.
class MacroKind extends ControlKind {
  const MacroKind(this.steps);
  final List<MacroStep> steps;

  @override
  String get type => 'macro';
  @override
  Map<String, dynamic> fields() => {'steps': [for (final s in steps) s.toJson()]};
  @override
  (int, int) get defaultSize => (1, 1);
  @override
  String describe() => switch (steps) {
    [] => 'Macro with no steps',
    [final only] => only.describe(),
    [final first, ...] => '${first.describe()}, then ${steps.length - 1} more',
  };

  /// Whether every step is filled in, so the macro can be saved and tested.
  bool get isComplete => steps.isNotEmpty && steps.length <= maxMacroSteps && steps.every((s) => s.isComplete);

  /// Whether it presses a hotkey, which a test should hold back a moment for.
  bool get hasHotkey => steps.any((s) => s is ActionStep && s.action is HotkeyAction);
}

/// What a macro step does to something that is on or off. Turning on what is
/// already on, or off what is already off, does nothing.
enum SwitchMode {
  toggle,
  on,
  off;

  static SwitchMode fromJson(String? s) =>
      SwitchMode.values.firstWhere((m) => m.name == s, orElse: () => throw FormatException('unknown mode $s'));
}

/// One step of a macro.
sealed class MacroStep {
  const MacroStep();

  String get type;

  Map<String, dynamic> fields();

  Map<String, dynamic> toJson() => {'type': type, ...fields()};

  /// Short description, e.g. `Wait 0.5 s` or `Mute "Mic/Aux"`.
  String describe();

  /// Whether it is filled in enough to run.
  bool get isComplete => true;

  static MacroStep fromJson(Map<String, dynamic> j) => switch (j['type']) {
    'action' => ActionStep(ButtonAction.fromJson(j['action'] as Map<String, dynamic>)),
    'delay' => DelayStep(j['ms'] as int),
    'obsScene' => ObsSceneStep(j['scene'] as String),
    'obsRecord' => ObsRecordStep(SwitchMode.fromJson(j['mode'] as String?)),
    'obsStream' => ObsStreamStep(SwitchMode.fromJson(j['mode'] as String?)),
    'obsMute' => ObsMuteStep(j['input'] as String, SwitchMode.fromJson(j['mode'] as String?)),
    'obsVisibility' => ObsVisibilityStep(
      j['scene'] as String,
      j['source'] as String,
      SwitchMode.fromJson(j['mode'] as String?),
    ),
    'vmMute' => VmMuteStep(VmTarget.fromJson(j['target'] as Map<String, dynamic>), SwitchMode.fromJson(j['mode'] as String?)),
    final t => throw FormatException('unknown macro step $t'),
  };

  @override
  bool operator ==(Object other) =>
      other is MacroStep && other.type == type && _jsonEquals(other.toJson(), toJson());

  @override
  int get hashCode => Object.hash(type, toJson().toString());
}

bool _jsonEquals(Object? a, Object? b) => switch ((a, b)) {
  (Map a, Map b) => a.length == b.length && a.keys.every((k) => b.containsKey(k) && _jsonEquals(a[k], b[k])),
  (List a, List b) => a.length == b.length && a.indexed.every((e) => _jsonEquals(e.$2, b[e.$1])),
  _ => a == b,
};

/// Does what a button would: press a hotkey, start a program or bring a
/// window to the front.
class ActionStep extends MacroStep {
  const ActionStep(this.action);
  final ButtonAction action;

  @override
  String get type => 'action';
  @override
  Map<String, dynamic> fields() => {'action': action.toJson()};
  @override
  String describe() => action.describe();
  @override
  bool get isComplete => switch (action) {
    LaunchAction(:final program) => program.trim().isNotEmpty,
    FocusAction(:final isComplete) => isComplete,
    HotkeyAction() => true,
  };
}

/// Waits before the next step.
class DelayStep extends MacroStep {
  const DelayStep(this.ms);
  final int ms;

  @override
  String get type => 'delay';
  @override
  Map<String, dynamic> fields() => {'ms': ms};
  @override
  String describe() => 'Wait ${formatDelay(ms)}';
  @override
  bool get isComplete => ms >= 0 && ms <= maxMacroDelayMs;

  /// `250 ms`, `1 s`, `1.5 s`.
  static String formatDelay(int ms) {
    if (ms < 1000) return '$ms ms';
    final s = ms / 1000;
    return '${s == s.roundToDouble() ? s.toInt() : s} s';
  }
}

/// Switches OBS to a scene.
class ObsSceneStep extends MacroStep {
  const ObsSceneStep(this.scene);
  final String scene;

  @override
  String get type => 'obsScene';
  @override
  Map<String, dynamic> fields() => {'scene': scene};
  @override
  String describe() => 'Switch OBS to "$scene"';
  @override
  bool get isComplete => scene.trim().isNotEmpty;
}

/// Starts or stops recording in OBS.
class ObsRecordStep extends MacroStep {
  const ObsRecordStep([this.mode = SwitchMode.toggle]);
  final SwitchMode mode;

  @override
  String get type => 'obsRecord';
  @override
  Map<String, dynamic> fields() => {'mode': mode.name};
  @override
  String describe() => switch (mode) {
    SwitchMode.toggle => 'Start or stop recording',
    SwitchMode.on => 'Start recording',
    SwitchMode.off => 'Stop recording',
  };
}

/// Starts or stops streaming in OBS.
class ObsStreamStep extends MacroStep {
  const ObsStreamStep([this.mode = SwitchMode.toggle]);
  final SwitchMode mode;

  @override
  String get type => 'obsStream';
  @override
  Map<String, dynamic> fields() => {'mode': mode.name};
  @override
  String describe() => switch (mode) {
    SwitchMode.toggle => 'Start or stop streaming',
    SwitchMode.on => 'Start streaming',
    SwitchMode.off => 'Stop streaming',
  };
}

/// Mutes or unmutes an OBS audio source.
class ObsMuteStep extends MacroStep {
  const ObsMuteStep(this.input, [this.mode = SwitchMode.toggle]);
  final String input;
  final SwitchMode mode;

  @override
  String get type => 'obsMute';
  @override
  Map<String, dynamic> fields() => {'input': input, 'mode': mode.name};
  @override
  String describe() => '${_muteVerb(mode)} OBS "$input"';
  @override
  bool get isComplete => input.trim().isNotEmpty;
}

/// Shows or hides a top-level source or group of an OBS scene.
class ObsVisibilityStep extends MacroStep {
  const ObsVisibilityStep(this.scene, this.source, [this.mode = SwitchMode.toggle]);
  final String scene;
  final String source;
  final SwitchMode mode;

  @override
  String get type => 'obsVisibility';
  @override
  Map<String, dynamic> fields() => {'scene': scene, 'source': source, 'mode': mode.name};
  @override
  String describe() => '${switch (mode) {
    SwitchMode.toggle => 'Show/hide',
    SwitchMode.on => 'Show',
    SwitchMode.off => 'Hide',
  }} "$source" in "$scene"';
  @override
  bool get isComplete => scene.trim().isNotEmpty && source.trim().isNotEmpty;
}

/// Mutes or unmutes a Voicemeeter strip or bus.
class VmMuteStep extends MacroStep {
  const VmMuteStep(this.target, [this.mode = SwitchMode.toggle]);
  final VmTarget target;
  final SwitchMode mode;

  @override
  String get type => 'vmMute';
  @override
  Map<String, dynamic> fields() => {'target': target.toJson(), 'mode': mode.name};
  @override
  String describe() => '${_muteVerb(mode)} $target';
}

String _muteVerb(SwitchMode mode) => switch (mode) {
  SwitchMode.toggle => 'Mute/unmute',
  SwitchMode.on => 'Mute',
  SwitchMode.off => 'Unmute',
};

class DeckControl {
  const DeckControl({required this.id, required this.label, required this.color, required this.kind});

  final String id;
  final String label;

  /// `#RRGGBB`.
  final String color;
  final ControlKind kind;

  factory DeckControl.fromJson(Map<String, dynamic> j) => DeckControl(
    id: j['id'] as String,
    label: j['label'] as String,
    color: j['color'] as String,
    kind: ControlKind.fromJson(j['kind'] as Map<String, dynamic>),
  );

  Map<String, dynamic> toJson() => {'id': id, 'label': label, 'color': color, 'kind': kind.toJson()};

  DeckControl copyWith({String? label, String? color, ControlKind? kind}) =>
      DeckControl(id: id, label: label ?? this.label, color: color ?? this.color, kind: kind ?? this.kind);

  /// The color as an ARGB int (opaque).
  int get argb => 0xFF000000 | (int.tryParse(color.substring(1), radix: 16) ?? 0x808080);

  /// Whether watching this control's meter makes sense.
  bool get hasMeter => switch (kind) {
    VmGainKind(:final meter) => meter,
    VmMeterKind() => true,
    _ => false,
  };
}

class ControlLibrary {
  const ControlLibrary({required this.version, required this.controls});

  static const empty = ControlLibrary(version: 0, controls: []);

  /// Assigned by the core; increases on every save.
  final int version;
  final List<DeckControl> controls;

  factory ControlLibrary.fromJson(Map<String, dynamic> j) => ControlLibrary(
    version: j['version'] as int,
    controls: [for (final c in j['controls'] as List) DeckControl.fromJson(c as Map<String, dynamic>)],
  );

  Map<String, dynamic> toJson() => {'version': version, 'controls': [for (final c in controls) c.toJson()]};

  DeckControl? control(String id) {
    for (final c in controls) {
      if (c.id == id) return c;
    }
    return null;
  }

  ControlLibrary copyWith({int? version, List<DeckControl>? controls}) =>
      ControlLibrary(version: version ?? this.version, controls: controls ?? this.controls);
}
