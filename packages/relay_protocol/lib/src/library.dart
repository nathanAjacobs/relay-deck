/// The control library the PC offers. Mirrors `core/crates/relay-model/src/library.rs`.
library;

const int maxControls = 200;
const int maxLabelChars = 64;

/// Highest strip or bus index any Voicemeeter edition has.
const int vmMaxIndex = 7;

/// Voicemeeter's fader range, in dB.
const double gainMinDb = -60;
const double gainMaxDb = 12;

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

/// What a button does. Only hotkeys for now.
sealed class ButtonAction {
  const ButtonAction();

  Map<String, dynamic> toJson();

  String describe();

  static ButtonAction fromJson(Map<String, dynamic> json) => switch (json['type']) {
    'hotkey' => HotkeyAction(
      modifiers: [for (final m in json['modifiers'] as List) Modifier.fromJson(m as String)],
      key: json['key'] as String,
    ),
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
