import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:relay_protocol/relay_protocol.dart';

import '../ipc/core_client.dart';

/// The part of [CoreClient] the controller uses, so tests can fake it.
abstract interface class CoreApi {
  Future<dynamic> call(String method, [Object? params]);
  Stream<IpcEvent> get events;
  Future<void> get done;
  Future<void> close();
}

class _ClientApi implements CoreApi {
  _ClientApi(this.client);
  final CoreClient client;
  @override
  Future<dynamic> call(String method, [Object? params]) => client.call(method, params);
  @override
  Stream<IpcEvent> get events => client.events;
  @override
  Future<void> get done => client.done;
  @override
  Future<void> close() => client.close();
}

Future<CoreApi> connectToCore() async => _ClientApi(await CoreClient.connect());

enum CoreStatus { connecting, connected, disconnected }

sealed class PairingEvent {}

class PairingSucceeded extends PairingEvent {
  PairingSucceeded(this.deviceName);
  final String deviceName;
}

class PairingEnded extends PairingEvent {}

const defaultButtonColors = [
  '#3B82F6', '#6366F1', '#8B5CF6', '#EC4899', '#EF4444',
  '#F97316', '#EAB308', '#22C55E', '#14B8A6', '#6B7280',
];

/// App state: connection to the core, the saved control library and the editor's draft.
class CoreController extends ChangeNotifier {
  CoreController({Future<CoreApi> Function() connect = connectToCore, VoidCallback onQuit = _exitApp})
    : _connect = connect, // ignore: prefer_initializing_formals
      _onQuit = onQuit; // ignore: prefer_initializing_formals

  final Future<CoreApi> Function() _connect;

  /// Runs when the user quits Relay Deck from the core's tray icon.
  final VoidCallback _onQuit;

  static void _exitApp() => exit(0);
  CoreApi? _api;
  StreamSubscription<IpcEvent>? _eventSub;
  bool _disposed = false;

  CoreStatus status = CoreStatus.connecting;
  String? connectionError;

  ServerInfo? server;
  List<DeviceInfo> devices = const [];
  PairingInfo? pairing;
  List<KeyInfo> keys = const [];
  AudioStatus audio = AudioStatus.notInstalled;
  ObsStatus obs = ObsStatus.disabled;

  ControlLibrary saved = ControlLibrary.empty;
  ControlLibrary draft = ControlLibrary.empty;
  String? selectedId;

  final _pairingEvents = StreamController<PairingEvent>.broadcast();
  Stream<PairingEvent> get pairingEvents => _pairingEvents.stream;

  bool get dirty => _libraryKey(saved) != _libraryKey(draft);

  DeckControl? get selected => selectedId == null ? null : draft.control(selectedId!);

  static String _libraryKey(ControlLibrary l) => jsonEncode(l.copyWith(version: 0).toJson());

  // ------------------------------------------------------------ connection

  /// Connects (starting the core if needed) and keeps reconnecting.
  Future<void> start() async {
    while (!_disposed) {
      _set(() {
        status = CoreStatus.connecting;
      });
      try {
        final api = await _connect();
        if (_disposed) {
          await api.close();
          return;
        }
        _api = api;
        _eventSub = api.events.listen(_onEvent);
        await _refresh();
        _set(() {
          status = CoreStatus.connected;
          connectionError = null;
        });
        await api.done;
      } catch (e) {
        connectionError = '$e';
      }
      await _eventSub?.cancel();
      _api = null;
      if (_disposed) return;
      _set(() {
        status = CoreStatus.disconnected;
        pairing = null;
      });
      await Future<void>.delayed(const Duration(seconds: 2));
    }
  }

  Future<dynamic> _call(String method, [Object? params]) {
    final api = _api;
    if (api == null) return Future.error(CoreException('Not connected to the Relay Deck core'));
    return api.call(method, params);
  }

  Future<void> _refresh() async {
    final state = StateSnapshot.fromJson(await _call(IpcMethods.getState) as Map<String, dynamic>);
    final keyList = (await _call(IpcMethods.getSupportedKeys) as Map<String, dynamic>)['keys'] as List;
    _set(() {
      final hadEdits = dirty;
      server = state.server;
      devices = state.devices;
      pairing = state.pairing;
      keys = [for (final k in keyList) KeyInfo.fromJson(k as Map<String, dynamic>)];
      audio = state.audio;
      obs = state.obs;
      saved = state.library;
      if (!hadEdits) draft = state.library;
    });
  }

  void _onEvent(IpcEvent e) {
    final data = e.data;
    switch (e.event) {
      case IpcEvents.libraryChanged:
        final library = ControlLibrary.fromJson((data as Map<String, dynamic>)['library'] as Map<String, dynamic>);
        _set(() {
          final hadEdits = dirty;
          saved = library;
          if (!hadEdits) draft = library;
        });
      case IpcEvents.audioChanged:
        _set(() => audio = AudioStatus.fromJson(data as Map<String, dynamic>));
      case IpcEvents.obsChanged:
        _set(() => obs = ObsStatus.fromJson(data as Map<String, dynamic>));
      case IpcEvents.devicesChanged:
        _set(() {
          devices = [
            for (final d in (data as Map<String, dynamic>)['devices'] as List) DeviceInfo.fromJson(d as Map<String, dynamic>),
          ];
        });
      case IpcEvents.pairingCompleted:
        _pairingEvents.add(PairingSucceeded((data as Map<String, dynamic>)['name'] as String));
      case IpcEvents.pairingClosed:
        _set(() => pairing = null);
        _pairingEvents.add(PairingEnded());
      case IpcEvents.serverChanged:
        _set(() => server = ServerInfo.fromJson(data as Map<String, dynamic>));
      case IpcEvents.shuttingDown:
        // Stop reconnecting, which would start the core again, and exit.
        _disposed = true;
        _onQuit();
    }
  }

  void _set(VoidCallback change) {
    change();
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _eventSub?.cancel();
    _api?.close();
    _pairingEvents.close();
    super.dispose();
  }

  // ------------------------------------------------------------ editing

  void select(String? id) => _set(() => selectedId = id);

  void _edit(ControlLibrary library) => _set(() => draft = library);

  /// A label for a new control: for Voicemeeter, the strip's or bus's name as
  /// Voicemeeter shows it, if it is running; for OBS, the scene or source.
  String defaultLabel(ControlKind kind) => switch (kind) {
    ButtonKind(action: HotkeyAction()) => 'New hotkey',
    ButtonKind(action: LaunchAction()) => 'New program',
    ButtonKind(action: FocusAction(:final program, :final title)) => switch ((program.trim(), title.trim())) {
      (_, final t) when t.isNotEmpty => t,
      ('', _) => 'New window',
      _ => () {
        final name = (FocusAction(program: program)).programName;
        return name.toLowerCase().endsWith('.exe') ? name.substring(0, name.length - 4) : name;
      }(),
    },
    ObsSceneKind(:final scene) => scene,
    ObsRecordKind() => 'Record',
    ObsStreamKind() => 'Go live',
    ObsMuteKind(:final input) => '$input mute',
    ObsVisibilityKind(:final source) => source,
    MacroKind() => 'New macro',
    VmKind(:final target) => () {
      final channel = audio.channel(target);
      final name = channel == null ? '$target' : (channel.label.isEmpty ? channel.name : channel.label);
      return switch (kind) {
        VmMuteKind() => '$name mute',
        _ => name,
      };
    }(),
  };

  DeckControl addControl(ControlKind kind) {
    final control = DeckControl(
      id: newUuid(),
      label: defaultLabel(kind),
      color: switch (kind) {
        VmMuteKind() || ObsRecordKind() || ObsMuteKind() => '#EF4444',
        ObsStreamKind() => '#EC4899',
        _ => defaultButtonColors[draft.controls.length % defaultButtonColors.length],
      },
      kind: kind,
    );
    _edit(draft.copyWith(controls: [...draft.controls, control]));
    select(control.id);
    return control;
  }

  void updateControl(DeckControl control) =>
      _edit(draft.copyWith(controls: [for (final c in draft.controls) c.id == control.id ? control : c]));

  void deleteControl(String id) {
    _edit(draft.copyWith(controls: draft.controls.where((c) => c.id != id).toList()));
    if (selectedId == id) select(null);
  }

  /// Moves a control within the list (the order phones see in their drawer).
  /// [newIndex] is its position after the move.
  void moveControl(int oldIndex, int newIndex) {
    final list = [...draft.controls];
    final c = list.removeAt(oldIndex);
    list.insert(newIndex, c);
    _edit(draft.copyWith(controls: list));
  }

  void revert() => _set(() {
    draft = saved;
    if (selected == null) selectedId = null;
  });

  Future<void> save() async {
    final result = await _call(IpcMethods.saveLibrary, {'library': draft.toJson()}) as Map<String, dynamic>;
    final library = ControlLibrary.fromJson(result['library'] as Map<String, dynamic>);
    _set(() {
      saved = library;
      draft = library;
    });
  }

  Future<void> test(ButtonAction action) => _call(IpcMethods.testButton, {'action': action.toJson()});

  /// Runs a macro's steps on this PC; completes when the last has run.
  Future<void> testMacro(List<MacroStep> steps) =>
      _call(IpcMethods.testMacro, {'steps': [for (final s in steps) s.toJson()]});

  /// The windows open on this PC, front first, for a focus button to pick.
  Future<List<WindowInfo>> listWindows() async {
    final windows = (await _call(IpcMethods.listWindows) as Map<String, dynamic>)['windows'] as List;
    return [for (final w in windows) WindowInfo.fromJson(w as Map<String, dynamic>)];
  }

  // ------------------------------------------------------------ devices

  Future<PairingInfo> startPairing() async {
    final info = PairingInfo.fromJson(await _call(IpcMethods.startPairing) as Map<String, dynamic>);
    _set(() => pairing = info);
    return info;
  }

  Future<void> cancelPairing() async {
    await _call(IpcMethods.cancelPairing);
    _set(() => pairing = null);
  }

  Future<void> removeDevice(String id) => _call(IpcMethods.removeDevice, {'deviceId': id});

  Future<void> renameServer(String name) => _call(IpcMethods.renameServer, {'name': name});

  // ------------------------------------------------------------ OBS

  /// Saves the OBS connection settings; the core reconnects and reports the
  /// outcome as [obs]. A null [password] keeps the saved one; empty clears it.
  Future<void> setObsSettings({required bool enabled, required String host, required int port, String? password}) =>
      _call(IpcMethods.setObsSettings, {
        'enabled': enabled,
        'host': host,
        'port': port,
        'password': ?password,
      });

  /// A new OBS control for the add menu: the first scene or audio source
  /// OBS reported, if it is connected.
  ObsSceneKind newSceneKind() => ObsSceneKind(obs.scenes.firstOrNull ?? 'Scene');

  ObsMuteKind newMuteKind() => ObsMuteKind(obs.inputs.firstOrNull ?? 'Mic/Aux');

  /// The first source of the first scene that has one.
  ObsVisibilityKind newVisibilityKind() {
    for (final scene in obs.scenes) {
      final source = obs.sceneSources[scene]?.firstOrNull;
      if (source != null) return ObsVisibilityKind(scene, source.name);
    }
    return ObsVisibilityKind(obs.scenes.firstOrNull ?? 'Scene', 'Webcam');
  }
}
