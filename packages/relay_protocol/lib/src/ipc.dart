/// GUI <-> core IPC types. Mirrors `core/crates/relay-model/src/ipc.rs`.
library;

import 'library.dart';

/// Largest IPC frame payload, in bytes.
const int maxIpcFrame = 1024 * 1024;

/// Base pipe name; the user's SID is appended: `RelayDeck.Core.<SID>`.
const String pipeBaseName = 'RelayDeck.Core';

abstract final class IpcMethods {
  static const getState = 'getState';
  static const getSupportedKeys = 'getSupportedKeys';
  static const saveLibrary = 'saveLibrary';
  static const testButton = 'testButton';
  static const startPairing = 'startPairing';
  static const cancelPairing = 'cancelPairing';
  static const removeDevice = 'removeDevice';
  static const renameServer = 'renameServer';
}

abstract final class IpcEvents {
  static const libraryChanged = 'libraryChanged';
  static const devicesChanged = 'devicesChanged';
  static const pairingCompleted = 'pairingCompleted';
  static const pairingClosed = 'pairingClosed';
  static const serverChanged = 'serverChanged';
  static const audioChanged = 'audioChanged';
}

class ServerInfo {
  const ServerInfo({required this.id, required this.name, required this.port, required this.thumbprint});
  final String id;
  final String name;
  final int port;
  final String thumbprint;

  factory ServerInfo.fromJson(Map<String, dynamic> j) => ServerInfo(
    id: j['id'] as String,
    name: j['name'] as String,
    port: j['port'] as int,
    thumbprint: j['thumbprint'] as String,
  );

  Map<String, dynamic> toJson() => {'id': id, 'name': name, 'port': port, 'thumbprint': thumbprint};
}

class DeviceInfo {
  const DeviceInfo({
    required this.id,
    required this.name,
    required this.platform,
    required this.pairedAt,
    this.lastSeen,
    required this.connected,
  });
  final String id;
  final String name;
  final String platform;

  /// Unix milliseconds.
  final int pairedAt;
  final int? lastSeen;
  final bool connected;

  factory DeviceInfo.fromJson(Map<String, dynamic> j) => DeviceInfo(
    id: j['id'] as String,
    name: j['name'] as String,
    platform: j['platform'] as String,
    pairedAt: j['pairedAt'] as int,
    lastSeen: j['lastSeen'] as int?,
    connected: j['connected'] as bool,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'platform': platform,
    'pairedAt': pairedAt,
    if (lastSeen != null) 'lastSeen': lastSeen,
    'connected': connected,
  };
}

class PairingInfo {
  const PairingInfo({required this.code, required this.qrPayload, required this.expiresAt});

  /// `XXXX-XXXX-XXXX-XXXX`.
  final String code;

  /// `relaydeck://pair?...`, rendered as a QR code.
  final String qrPayload;

  /// Unix milliseconds.
  final int expiresAt;

  factory PairingInfo.fromJson(Map<String, dynamic> j) => PairingInfo(
    code: j['code'] as String,
    qrPayload: j['qrPayload'] as String,
    expiresAt: j['expiresAt'] as int,
  );

  Map<String, dynamic> toJson() => {'code': code, 'qrPayload': qrPayload, 'expiresAt': expiresAt};
}

class StateSnapshot {
  const StateSnapshot({
    required this.library,
    required this.devices,
    required this.server,
    this.pairing,
    this.audio = AudioStatus.notInstalled,
  });
  final ControlLibrary library;
  final List<DeviceInfo> devices;
  final ServerInfo server;
  final PairingInfo? pairing;
  final AudioStatus audio;

  factory StateSnapshot.fromJson(Map<String, dynamic> j) => StateSnapshot(
    library: ControlLibrary.fromJson(j['library'] as Map<String, dynamic>),
    devices: [for (final d in j['devices'] as List) DeviceInfo.fromJson(d as Map<String, dynamic>)],
    server: ServerInfo.fromJson(j['server'] as Map<String, dynamic>),
    pairing: j['pairing'] == null ? null : PairingInfo.fromJson(j['pairing'] as Map<String, dynamic>),
    audio: AudioStatus.fromJson(j['audio'] as Map<String, dynamic>),
  );

  Map<String, dynamic> toJson() => {
    'library': library.toJson(),
    'devices': [for (final d in devices) d.toJson()],
    'server': server.toJson(),
    if (pairing != null) 'pairing': pairing!.toJson(),
    'audio': audio.toJson(),
  };
}

enum AudioState {
  /// The Voicemeeter remote API was not found.
  notInstalled,

  /// Installed, but Voicemeeter is not running.
  notRunning,
  connected;

  static AudioState fromJson(String s) =>
      AudioState.values.firstWhere((v) => v.name == s, orElse: () => throw FormatException('unknown audio state $s'));
}

enum VmEdition {
  standard('Voicemeeter'),
  banana('Voicemeeter Banana'),
  potato('Voicemeeter Potato');

  const VmEdition(this.label);
  final String label;

  static VmEdition fromJson(String s) =>
      VmEdition.values.firstWhere((v) => v.name == s, orElse: () => throw FormatException('unknown edition $s'));
}

/// One Voicemeeter strip or bus.
class AudioChannel {
  const AudioChannel({required this.index, required this.name, required this.label, required this.isVirtual});
  final int index;

  /// Voicemeeter's fixed name, e.g. `Input 1`, `VAIO`, `A1`.
  final String name;

  /// What the user typed in Voicemeeter, possibly empty.
  final String label;
  final bool isVirtual;

  /// `A1 · Speakers`, or just `A1` without a label.
  String get display => label.isEmpty ? name : '$name · $label';

  factory AudioChannel.fromJson(Map<String, dynamic> j) => AudioChannel(
    index: j['index'] as int,
    name: j['name'] as String,
    label: j['label'] as String,
    isVirtual: j['virtual'] as bool,
  );

  Map<String, dynamic> toJson() => {'index': index, 'name': name, 'label': label, 'virtual': isVirtual};
}

/// Whether Voicemeeter can be controlled, and its strips and buses.
class AudioStatus {
  const AudioStatus({required this.state, this.edition, this.strips = const [], this.buses = const []});

  static const notInstalled = AudioStatus(state: AudioState.notInstalled);

  final AudioState state;
  final VmEdition? edition;
  final List<AudioChannel> strips;
  final List<AudioChannel> buses;

  factory AudioStatus.fromJson(Map<String, dynamic> j) => AudioStatus(
    state: AudioState.fromJson(j['state'] as String),
    edition: j['edition'] == null ? null : VmEdition.fromJson(j['edition'] as String),
    strips: [for (final c in j['strips'] as List) AudioChannel.fromJson(c as Map<String, dynamic>)],
    buses: [for (final c in j['buses'] as List) AudioChannel.fromJson(c as Map<String, dynamic>)],
  );

  Map<String, dynamic> toJson() => {
    'state': state.name,
    if (edition != null) 'edition': edition!.name,
    'strips': [for (final c in strips) c.toJson()],
    'buses': [for (final c in buses) c.toJson()],
  };

  /// The strip or bus [target] points at, if Voicemeeter reported it.
  AudioChannel? channel(VmTarget target) {
    final list = target.kind == VmChannelKind.strip ? strips : buses;
    return target.index < list.length ? list[target.index] : null;
  }
}

/// One entry of `getSupportedKeys`.
class KeyInfo {
  const KeyInfo({required this.name, required this.group});
  final String name;
  final String group;

  factory KeyInfo.fromJson(Map<String, dynamic> j) => KeyInfo(name: j['name'] as String, group: j['group'] as String);
}
