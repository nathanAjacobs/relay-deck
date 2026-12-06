/// Request/response + event client for the Relay Deck core's IPC pipe.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:relay_protocol/relay_protocol.dart';

import 'win_pipe.dart';

class IpcEvent {
  const IpcEvent(this.event, this.data);
  final String event;
  final dynamic data;
}

class CoreException implements Exception {
  CoreException(this.message);
  final String message;
  @override
  String toString() => message;
}

class CoreClient {
  CoreClient._(this._pipe) {
    _sub = const FrameDecoder(endian: Endian.little, maxFrame: maxIpcFrame).bind(_pipe.incoming).listen(
      _onMessage,
      onError: (Object e) => _finish(e),
      onDone: () => _finish(null),
    );
  }

  final PipeConnection _pipe;
  late final StreamSubscription<Map<String, dynamic>> _sub;
  final _pending = <int, Completer<dynamic>>{};
  final _events = StreamController<IpcEvent>.broadcast();
  final _done = Completer<void>();
  var _nextId = 1;
  Object? _closeReason;

  /// Why the connection ended, if it ended with an error.
  Object? get closeReason => _closeReason;

  /// Events pushed by the core.
  Stream<IpcEvent> get events => _events.stream;

  /// Completes when the connection ends.
  Future<void> get done => _done.future;

  static String pipeName() => '$pipeBaseName.${currentUserSid()}';

  /// Connects to the core, starting it first if it isn't running.
  static Future<CoreClient> connect({Duration timeout = const Duration(seconds: 8)}) async {
    final name = pipeName();
    final deadline = DateTime.now().add(timeout);
    var spawned = false;
    while (true) {
      try {
        return CoreClient._(await PipeConnection.open(name));
      } on PipeException catch (e) {
        if (DateTime.now().isAfter(deadline)) {
          throw CoreException(
            spawned ? 'The Relay Deck core did not start. Check its log in %LOCALAPPDATA%\\RelayDeck\\logs.' : '$e',
          );
        }
        if (!spawned) {
          await _spawnCore();
          spawned = true;
        }
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
    }
  }

  /// The core executable: `RELAYDECK_CORE`, next to this app, or (for
  /// development) the Cargo build output in this repository.
  static String? findCoreExecutable() {
    const exe = 'relay-deck-core.exe';
    final env = Platform.environment['RELAYDECK_CORE'];
    if (env != null && File(env).existsSync()) return env;
    final appDir = p.dirname(Platform.resolvedExecutable);
    final beside = p.join(appDir, exe);
    if (File(beside).existsSync()) return beside;
    var dir = Directory(appDir);
    for (var i = 0; i < 10; i++) {
      for (final profile in ['release', 'debug']) {
        final candidate = p.join(dir.path, 'core', 'target', profile, exe);
        if (File(candidate).existsSync()) return candidate;
      }
      final parent = dir.parent;
      if (parent.path == dir.path) break;
      dir = parent;
    }
    return null;
  }

  static Future<void> _spawnCore() async {
    final exe = findCoreExecutable();
    if (exe == null) {
      throw CoreException('Cannot find relay-deck-core.exe. Build it with "cargo build" in the core folder.');
    }
    await Process.start(exe, const [], mode: ProcessStartMode.detached, workingDirectory: p.dirname(exe));
  }

  Future<dynamic> call(String method, [Object? params]) {
    if (_done.isCompleted) return Future.error(CoreException('Not connected to the Relay Deck core'));
    final id = _nextId++;
    final completer = Completer<dynamic>();
    _pending[id] = completer;
    try {
      _pipe.write(encodeFrame({'id': id, 'method': method, 'params': params}, endian: Endian.little));
    } catch (e) {
      _pending.remove(id);
      _finish(e);
      return Future.error(CoreException('Lost connection to the Relay Deck core ($e)'));
    }
    return completer.future.timeout(
      const Duration(seconds: 15),
      onTimeout: () {
        _pending.remove(id);
        throw CoreException('The Relay Deck core did not answer "$method"');
      },
    );
  }

  void _onMessage(Map<String, dynamic> msg) {
    // Frames still buffered after close() are dropped.
    if (_done.isCompleted) return;
    if (msg.containsKey('event')) {
      _events.add(IpcEvent(msg['event'] as String, msg['data']));
      return;
    }
    final completer = _pending.remove(msg['id']);
    if (completer == null) return;
    if (msg['error'] != null) {
      completer.completeError(CoreException(msg['error'] as String));
    } else {
      completer.complete(msg['result']);
    }
  }

  void _finish(Object? error) {
    if (_done.isCompleted) return;
    _closeReason = error;
    for (final c in _pending.values) {
      c.completeError(CoreException('Lost connection to the Relay Deck core${error == null ? '' : ' ($error)'}'));
    }
    _pending.clear();
    _events.close();
    _done.complete();
  }

  Future<void> close() async {
    _finish(null);
    // Closing the pipe ends `incoming`, which ends the frame decoder. Cancelling
    // the decoder first can wait forever while it is suspended on an idle pipe.
    await _pipe.close();
    unawaited(_sub.cancel());
  }
}
