import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:relay_protocol/client.dart';
import 'package:relay_protocol/relay_protocol.dart';

import 'discovery.dart';
import 'live_state.dart';
import 'store.dart';

enum DeckStatus { unpaired, connecting, online, offline }

/// Keeps one authenticated session to the paired PC, reconnecting with
/// backoff, and exposes the synced library, this phone's arrangement and the
/// live control values.
class DeckClient extends ChangeNotifier {
  DeckClient({
    required this.store,
    required this.discovery,
    this.openSession = DeckSession.open,
    this.sendInterval = const Duration(milliseconds: 40),
  });

  final DeckStore store;
  final PcDiscovery discovery;
  final Future<DeckConnection> Function(PairedServer server, {List<String>? hosts}) openSession;

  /// Slider moves are sent at most this often; the last one always goes out.
  final Duration sendInterval;

  PairedServer? server;
  ControlLibrary? library;
  Arrangement? arrangement;
  DeckStatus status = DeckStatus.unpaired;
  String? lastError;
  final live = LiveState();

  DeckConnection? _session;
  bool _running = false;
  bool _paused = false;
  Completer<void> _wake = Completer();
  /// Presses awaiting their result, oldest first, by control id. The PC
  /// answers a session's presses in order.
  final _pending = <String, List<Completer<PressResult>>>{};
  Completer<SaveArrangementResult>? _pendingSave;
  bool _disposed = false;

  /// Meter controls on screen.
  Set<String> _watched = const {};

  /// Slider values waiting to be sent, and the last ones sent.
  final _unsent = <String, double>{};
  Timer? _throttle;

  Future<void> init() async {
    server = await store.loadServer();
    library = await store.loadLibrary();
    arrangement = await store.loadArrangement();
    if (server != null) {
      status = DeckStatus.connecting;
      _run();
    }
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  // ------------------------------------------------------------ pairing

  Future<void> pair({
    required List<String> hosts,
    required int port,
    required String code,
    String? thumbprint,
    required String deviceName,
    required String platform,
  }) async {
    final paired = await pairWithServer(
      hosts: hosts,
      port: port,
      code: code,
      expectedThumbprint: thumbprint,
      deviceName: deviceName,
      platform: platform,
    );
    await _closeSession();
    server = paired;
    library = null;
    arrangement = null;
    live.reset();
    lastError = null;
    await store.saveServer(paired);
    status = DeckStatus.connecting;
    _notify();
    _run();
    _poke();
  }

  /// Forgets the PC on this phone (the PC still lists it until removed there).
  Future<void> forget() async {
    server = null;
    library = null;
    arrangement = null;
    live.reset();
    status = DeckStatus.unpaired;
    await _closeSession();
    await store.clear();
    _poke();
    _notify();
  }

  // ------------------------------------------------------------ lifecycle

  /// App went to the background: drop the connection.
  void pause() {
    _paused = true;
    _closeSession();
  }

  /// App came back: reconnect right away.
  void resume() {
    _paused = false;
    _poke();
  }

  void _poke() {
    if (!_wake.isCompleted) _wake.complete();
  }

  Future<void> _sleep(Duration d) async {
    _wake = Completer();
    await Future.any([Future<void>.delayed(d), _wake.future]);
  }

  Future<void> _closeSession() async {
    final s = _session;
    _session = null;
    await s?.close();
  }

  Future<void> _run() async {
    if (_running) return;
    _running = true;
    var backoff = const Duration(seconds: 1);
    try {
      while (!_disposed && server != null) {
        if (_paused) {
          await _sleep(const Duration(days: 1));
          continue;
        }
        status = DeckStatus.connecting;
        _notify();
        final ok = await _connectOnce();
        if (server == null || _disposed) break;
        if (status == DeckStatus.unpaired) break;
        if (ok) backoff = const Duration(seconds: 1);
        status = DeckStatus.offline;
        _notify();
        await _sleep(backoff);
        backoff = backoff * 2 > const Duration(seconds: 15) ? const Duration(seconds: 15) : backoff * 2;
      }
    } finally {
      _running = false;
    }
  }

  /// One connection attempt and, if it succeeds, the session until it ends.
  /// Returns whether a session was established.
  Future<bool> _connectOnce() async {
    final srv = server!;
    DeckConnection session;
    try {
      session = await _open(srv);
    } on RelayException catch (e) {
      lastError = e.message;
      if (e.authRejected) {
        status = DeckStatus.unpaired;
        lastError = 'This phone was removed on the PC. Pair again to continue.';
        server = null;
        await store.clear();
        _notify();
      }
      return false;
    } catch (e) {
      lastError = '$e';
      return false;
    }

    _session = session;
    lastError = null;
    if (session.host != srv.hosts.first || session.serverName != srv.serverName) {
      server = srv.preferHost(session.host).copyWith(serverName: session.serverName);
      await store.saveServer(server!);
    }
    status = DeckStatus.online;
    _notify();
    session.send(Hello(libraryVersion: library?.version ?? 0, arrangementVersion: arrangement?.version ?? 0));
    if (_watched.isNotEmpty) session.send(WatchMeters(controlIds: [..._watched]));

    final ping = Timer.periodic(const Duration(seconds: 15), (_) {
      try {
        session.send(const Ping());
      } catch (_) {}
    });
    try {
      while (true) {
        final msg = await session.next(timeout: const Duration(seconds: 45));
        if (msg == null) break;
        switch (msg) {
          case LibraryMessage(:final library):
            live.forget(changedControls(this.library, library));
            this.library = library;
            _notify();
            await store.saveLibrary(library);
          case ArrangementMessage(:final arrangement):
            this.arrangement = arrangement;
            _notify();
            await store.saveArrangement(arrangement);
          case ControlState(:final available, :final obsAvailable, :final values):
            live.applyState(available, obsAvailable, values);
          case Meters(:final levels):
            live.applyLevels(levels);
          case PressResult():
            final waiting = _pending[msg.controlId];
            if (waiting != null && waiting.isNotEmpty) waiting.removeAt(0).complete(msg);
          case SaveArrangementResult():
            _pendingSave?.complete(msg);
            _pendingSave = null;
          case ErrorMessage(:final message):
            lastError = message;
          default:
            break;
        }
      }
    } catch (_) {
      // Timeout or socket error: reconnect.
    } finally {
      ping.cancel();
      for (final c in _pending.values.expand((q) => q)) {
        c.completeError(RelayException('Lost connection to the PC'));
      }
      _pending.clear();
      _pendingSave?.completeError(RelayException('Lost connection to the PC'));
      _pendingSave = null;
      live.disconnected();
      if (identical(_session, session)) _session = null;
      await session.close();
    }
    return true;
  }

  /// Tries the remembered addresses, then whatever mDNS currently reports.
  Future<DeckConnection> _open(PairedServer srv) async {
    try {
      return await openSession(srv);
    } on RelayException catch (e) {
      if (e.authRejected) rethrow;
      await discovery.acquire();
      try {
        // Give mDNS a moment to answer.
        for (var i = 0; i < 6 && discovery.byServerId(srv.serverId) == null; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 500));
        }
        final found = discovery.byServerId(srv.serverId);
        if (found == null) rethrow;
        final updated = srv.copyWith(port: found.port);
        final session = await openSession(updated, hosts: found.hosts);
        server = updated.preferHost(session.host);
        await store.saveServer(server!);
        return session;
      } finally {
        await discovery.release();
      }
    }
  }

  // ------------------------------------------------------------ controls

  DeckConnection _online() {
    final session = _session;
    if (session == null || status != DeckStatus.online) throw RelayException('Not connected to the PC');
    return session;
  }

  /// Taps a button or toggle on the PC, or for a channel strip the button
  /// [param] names ([VmParam] key). Throws [RelayException] on failure.
  Future<void> press(DeckControl control, {String? param}) async {
    final session = _online();
    final completer = Completer<PressResult>();
    final queue = _pending.putIfAbsent(control.id, () => []);
    queue.add(completer);
    session.send(Press(controlId: control.id, libraryVersion: library?.version ?? 0, param: param));
    final result = await completer.future.timeout(
      const Duration(seconds: 5),
      onTimeout: () {
        queue.remove(completer);
        throw RelayException('The PC did not answer');
      },
    );
    if (!result.ok) throw RelayException(result.error ?? 'The PC could not run that control');
  }

  /// Moves a slider. Sends right away, then at most every [sendInterval]
  /// while it keeps moving; the final position is always sent.
  void setValue(String controlId, double value) {
    if (_session == null || status != DeckStatus.online) return;
    _unsent[controlId] = value;
    if (_throttle != null) return;
    _flush();
    _throttle = Timer.periodic(sendInterval, (t) {
      if (!_flush()) {
        t.cancel();
        _throttle = null;
      }
    });
  }

  /// Sends the waiting slider values; returns whether there were any.
  bool _flush() {
    if (_unsent.isEmpty) return false;
    final session = _session;
    for (final e in _unsent.entries) {
      session?.send(SetValue(controlId: e.key, value: e.value));
    }
    _unsent.clear();
    return true;
  }

  /// Tells the PC which meters are on screen, so it streams only those.
  void watchMeters(Set<String> controlIds) {
    if (setEquals(controlIds, _watched)) return;
    _watched = controlIds;
    if (status == DeckStatus.online) _session?.send(WatchMeters(controlIds: [...controlIds]));
  }

  /// Stores [draft] as this phone's arrangement on the PC.
  Future<void> saveArrangement(Arrangement draft) async {
    final session = _online();
    _pendingSave?.completeError(RelayException('Saved again'));
    final completer = Completer<SaveArrangementResult>();
    _pendingSave = completer;
    session.send(SaveArrangement(arrangement: draft));
    final result = await completer.future.timeout(
      const Duration(seconds: 5),
      onTimeout: () {
        if (identical(_pendingSave, completer)) _pendingSave = null;
        throw RelayException('The PC did not answer');
      },
    );
    if (!result.ok) throw RelayException(result.error ?? 'The PC refused the arrangement');
    // The PC also sends the stored copy with its new version; show the draft
    // until then, unless that copy is already here.
    if ((arrangement?.version ?? 0) <= draft.version) {
      arrangement = draft;
      _notify();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _throttle?.cancel();
    _poke();
    _closeSession();
    super.dispose();
  }
}

/// Ids of controls in [old] that [next] removed or redefined.
Set<String> changedControls(ControlLibrary? old, ControlLibrary next) {
  if (old == null) return {};
  final now = {for (final c in next.controls) c.id: jsonEncode(c.kind.toJson())};
  return {
    for (final c in old.controls)
      if (now[c.id] != jsonEncode(c.kind.toJson())) c.id,
  };
}
