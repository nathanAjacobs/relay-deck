/// PC <-> phone messages. Mirrors `core/crates/relay-model/src/wire.rs`.
library;

import 'arrangement.dart';
import 'library.dart';

const int protocolVersion = 3;

/// Largest network frame payload, in bytes.
const int maxNetFrame = 256 * 1024;

sealed class NetMessage {
  const NetMessage();

  String get type;

  Map<String, dynamic> fields() => const {};

  Map<String, dynamic> toJson() => {'type': type, ...fields()};

  static NetMessage fromJson(Map<String, dynamic> j) => switch (j['type']) {
    'serverHello' => ServerHello(
      protocolVersion: j['protocolVersion'] as int,
      serverId: j['serverId'] as String,
      serverName: j['serverName'] as String,
      nonce: j['nonce'] as String,
    ),
    'pairRequest' => PairRequest(
      clientNonce: j['clientNonce'] as String,
      deviceName: j['deviceName'] as String,
      platform: j['platform'] as String,
    ),
    'pairChallenge' => PairChallenge(proof: j['proof'] as String),
    'pairConfirm' => PairConfirm(proof: j['proof'] as String),
    'pairResult' => PairResult(
      accepted: j['accepted'] as bool,
      deviceId: j['deviceId'] as String?,
      deviceSecret: j['deviceSecret'] as String?,
      error: j['error'] as String?,
    ),
    'auth' => Auth(deviceId: j['deviceId'] as String, mac: j['mac'] as String),
    'authOk' => const AuthOk(),
    'authFailed' => AuthFailed(reason: j['reason'] as String),
    'hello' => Hello(libraryVersion: j['libraryVersion'] as int, arrangementVersion: j['arrangementVersion'] as int),
    'library' => LibraryMessage(library: ControlLibrary.fromJson(j['library'] as Map<String, dynamic>)),
    'arrangement' => ArrangementMessage(arrangement: Arrangement.fromJson(j['arrangement'] as Map<String, dynamic>)),
    'saveArrangement' => SaveArrangement(arrangement: Arrangement.fromJson(j['arrangement'] as Map<String, dynamic>)),
    'saveArrangementResult' => SaveArrangementResult(ok: j['ok'] as bool, error: j['error'] as String?),
    'press' => Press(
      controlId: j['controlId'] as String,
      libraryVersion: j['libraryVersion'] as int,
      param: j['param'] as String?,
    ),
    'pressResult' => PressResult(
      controlId: j['controlId'] as String,
      ok: j['ok'] as bool,
      error: j['error'] as String?,
    ),
    'setValue' => SetValue(controlId: j['controlId'] as String, value: (j['value'] as num).toDouble()),
    'controlState' => ControlState(
      available: j['available'] as bool,
      obsAvailable: j['obsAvailable'] as bool? ?? false,
      values: {
        for (final e in (j['values'] as Map).entries)
          e.key as String: {
            for (final p in (e.value as Map).entries) p.key as String: (p.value as num).toDouble(),
          },
      },
    ),
    'watchMeters' => WatchMeters(controlIds: [for (final id in j['controlIds'] as List) id as String]),
    'meters' => Meters(
      levels: {
        for (final e in (j['levels'] as Map).entries)
          e.key as String: [for (final l in e.value as List) (l as num).toDouble()],
      },
    ),
    'ping' => const Ping(),
    'pong' => const Pong(),
    'error' => ErrorMessage(message: j['message'] as String),
    final t => throw FormatException('unknown message type $t'),
  };
}

Map<String, dynamic> _withoutNulls(Map<String, dynamic> m) => {
  for (final e in m.entries)
    if (e.value != null) e.key: e.value,
};

class ServerHello extends NetMessage {
  const ServerHello({required this.protocolVersion, required this.serverId, required this.serverName, required this.nonce});
  final int protocolVersion;
  final String serverId;
  final String serverName;

  /// base64, 32 bytes.
  final String nonce;
  @override
  String get type => 'serverHello';
  @override
  Map<String, dynamic> fields() =>
      {'protocolVersion': protocolVersion, 'serverId': serverId, 'serverName': serverName, 'nonce': nonce};
}

class PairRequest extends NetMessage {
  const PairRequest({required this.clientNonce, required this.deviceName, required this.platform});
  final String clientNonce;
  final String deviceName;
  final String platform;
  @override
  String get type => 'pairRequest';
  @override
  Map<String, dynamic> fields() => {'clientNonce': clientNonce, 'deviceName': deviceName, 'platform': platform};
}

class PairChallenge extends NetMessage {
  const PairChallenge({required this.proof});
  final String proof;
  @override
  String get type => 'pairChallenge';
  @override
  Map<String, dynamic> fields() => {'proof': proof};
}

class PairConfirm extends NetMessage {
  const PairConfirm({required this.proof});
  final String proof;
  @override
  String get type => 'pairConfirm';
  @override
  Map<String, dynamic> fields() => {'proof': proof};
}

class PairResult extends NetMessage {
  const PairResult({required this.accepted, this.deviceId, this.deviceSecret, this.error});
  final bool accepted;
  final String? deviceId;
  final String? deviceSecret;
  final String? error;
  @override
  String get type => 'pairResult';
  @override
  Map<String, dynamic> fields() =>
      _withoutNulls({'accepted': accepted, 'deviceId': deviceId, 'deviceSecret': deviceSecret, 'error': error});
}

class Auth extends NetMessage {
  const Auth({required this.deviceId, required this.mac});
  final String deviceId;
  final String mac;
  @override
  String get type => 'auth';
  @override
  Map<String, dynamic> fields() => {'deviceId': deviceId, 'mac': mac};
}

class AuthOk extends NetMessage {
  const AuthOk();
  @override
  String get type => 'authOk';
}

class AuthFailed extends NetMessage {
  const AuthFailed({required this.reason});
  final String reason;
  @override
  String get type => 'authFailed';
  @override
  Map<String, dynamic> fields() => {'reason': reason};
}

/// Phone -> PC after `authOk`: the versions the phone has cached (0 = none).
class Hello extends NetMessage {
  const Hello({required this.libraryVersion, required this.arrangementVersion});
  final int libraryVersion;
  final int arrangementVersion;
  @override
  String get type => 'hello';
  @override
  Map<String, dynamic> fields() => {'libraryVersion': libraryVersion, 'arrangementVersion': arrangementVersion};
}

/// PC -> phone: the control library, after `hello` or whenever it changes.
class LibraryMessage extends NetMessage {
  const LibraryMessage({required this.library});
  final ControlLibrary library;
  @override
  String get type => 'library';
  @override
  Map<String, dynamic> fields() => {'library': library.toJson()};
}

/// PC -> phone: this phone's arrangement, after `hello` or whenever it changes.
class ArrangementMessage extends NetMessage {
  const ArrangementMessage({required this.arrangement});
  final Arrangement arrangement;
  @override
  String get type => 'arrangement';
  @override
  Map<String, dynamic> fields() => {'arrangement': arrangement.toJson()};
}

/// Phone -> PC: store a new arrangement for this phone (`version` is ignored).
class SaveArrangement extends NetMessage {
  const SaveArrangement({required this.arrangement});
  final Arrangement arrangement;
  @override
  String get type => 'saveArrangement';
  @override
  Map<String, dynamic> fields() => {'arrangement': arrangement.toJson()};
}

class SaveArrangementResult extends NetMessage {
  const SaveArrangementResult({required this.ok, this.error});
  final bool ok;
  final String? error;
  @override
  String get type => 'saveArrangementResult';
  @override
  Map<String, dynamic> fields() => _withoutNulls({'ok': ok, 'error': error});
}

/// Phone -> PC: a button or toggle was tapped.
class Press extends NetMessage {
  const Press({required this.controlId, required this.libraryVersion, this.param});
  final String controlId;
  final int libraryVersion;

  /// Which button of a channel strip ([VmParam] key); null for buttons and mute toggles.
  final String? param;
  @override
  String get type => 'press';
  @override
  Map<String, dynamic> fields() =>
      _withoutNulls({'controlId': controlId, 'libraryVersion': libraryVersion, 'param': param});
}

class PressResult extends NetMessage {
  const PressResult({required this.controlId, required this.ok, this.error});
  final String controlId;
  final bool ok;
  final String? error;
  @override
  String get type => 'pressResult';
  @override
  Map<String, dynamic> fields() => _withoutNulls({'controlId': controlId, 'ok': ok, 'error': error});
}

/// Phone -> PC: a slider moved.
class SetValue extends NetMessage {
  const SetValue({required this.controlId, required this.value});
  final String controlId;
  final double value;
  @override
  String get type => 'setValue';
  @override
  Map<String, dynamic> fields() => {'controlId': controlId, 'value': value};
}

/// PC -> phone: live values (gain in dB, mute 0 or 1). The first after
/// `hello` carries every value; later ones only what changed.
class ControlState extends NetMessage {
  const ControlState({required this.available, this.obsAvailable = false, required this.values});

  /// False while Voicemeeter is not running.
  final bool available;

  /// False while the PC is not connected to OBS.
  final bool obsAvailable;

  /// By control id, then by [VmParam] or [ObsKeys] key: gain in dB, buttons
  /// 0 or 1. Only changed values, except in the first message after `hello`.
  final Map<String, Map<String, double>> values;
  @override
  String get type => 'controlState';
  @override
  Map<String, dynamic> fields() => {'available': available, 'obsAvailable': obsAvailable, 'values': values};
}

/// Phone -> PC: the meter controls currently on screen.
class WatchMeters extends NetMessage {
  const WatchMeters({required this.controlIds});
  final List<String> controlIds;
  @override
  String get type => 'watchMeters';
  @override
  Map<String, dynamic> fields() => {'controlIds': controlIds};
}

/// PC -> phone: levels of watched meters, in dB per channel (left, right).
class Meters extends NetMessage {
  const Meters({required this.levels});
  final Map<String, List<double>> levels;
  @override
  String get type => 'meters';
  @override
  Map<String, dynamic> fields() => {'levels': levels};
}

class Ping extends NetMessage {
  const Ping();
  @override
  String get type => 'ping';
}

class Pong extends NetMessage {
  const Pong();
  @override
  String get type => 'pong';
}

class ErrorMessage extends NetMessage {
  const ErrorMessage({required this.message});
  final String message;
  @override
  String get type => 'error';
  @override
  Map<String, dynamic> fields() => {'message': message};
}
