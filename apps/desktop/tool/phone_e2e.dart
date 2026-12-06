// Dev tool: acts as a phone against the real core on this PC.
// Opens a pairing window over IPC, pairs over TLS (Dart's TLS stack against
// rustls), authenticates, syncs the library and its arrangement, places and
// presses a harmless button (F24), then unpairs and restores the library.
// Run from apps/desktop: dart run tool/phone_e2e.dart
import 'dart:io';

import 'package:relay_deck_desktop/ipc/core_client.dart';
import 'package:relay_protocol/client.dart';
import 'package:relay_protocol/relay_protocol.dart';

Future<void> main() async {
  final core = await CoreClient.connect();
  final state = StateSnapshot.fromJson(await core.call(IpcMethods.getState) as Map<String, dynamic>);
  final port = state.server.port;
  final original = state.library;

  // 1. Wrong certificate pin is refused before anything is sent.
  try {
    await FrameConnection.connect('127.0.0.1', port, pin: '00' * 32);
    throw StateError('pin was not enforced');
  } on RelayException catch (e) {
    stdout.writeln('ok  wrong pin refused: $e');
  }

  // 2. Pair via the QR path.
  final pairing = PairingInfo.fromJson(await core.call(IpcMethods.startPairing) as Map<String, dynamic>);
  final uri = PairUri.tryParse(pairing.qrPayload)!;
  stdout.writeln('ok  QR payload parsed: hosts ${uri.hosts}, port ${uri.port}');
  try {
    await pairWithServer(
      hosts: ['127.0.0.1'], port: port, code: normalizePairingCode('AAAA-AAAA-AAAA-AAAA')!,
      expectedThumbprint: uri.thumbprint, deviceName: 'E2E', platform: 'test');
    throw StateError('wrong code accepted');
  } on RelayException catch (e) {
    stdout.writeln('ok  wrong code refused: $e');
  }
  final server = await pairWithServer(
    hosts: ['127.0.0.1'], port: port, code: uri.code,
    expectedThumbprint: uri.thumbprint, deviceName: 'E2E test phone', platform: 'test');
  stdout.writeln('ok  paired as ${server.deviceId} with "${server.serverName}"');

  // 3. Authenticate and sync.
  final session = await DeckSession.open(server.copyWith(hosts: ['127.0.0.1']));
  Future<T> next<T extends NetMessage>() async {
    while (true) {
      final m = await session.next(timeout: const Duration(seconds: 5));
      if (m is T) return m;
      if (m is! ControlState && m is! Meters) throw StateError('expected $T, got ${m?.type}');
    }
  }

  session.send(const Hello(libraryVersion: 0, arrangementVersion: 0));
  final library = (await next<LibraryMessage>()).library;
  final arrangement = (await next<ArrangementMessage>()).arrangement;
  final state0 = await next<ControlState>();
  stdout.writeln('ok  got library v${library.version} (${library.controls.length} controls), '
      'arrangement v${arrangement.version} (${arrangement.pages.length} pages), '
      'Voicemeeter ${state0.available ? 'available' : 'unavailable'}');

  // 4. Add a harmless F24 button on the PC; the phone receives the library.
  final testButton = DeckControl(
    id: newUuid(), label: 'E2E', color: '#000000', kind: const ButtonKind(HotkeyAction(key: 'F24')));
  await core.call(IpcMethods.saveLibrary, {
    'library': library.copyWith(controls: [...library.controls, testButton]).toJson(),
  });
  final pushed = (await next<LibraryMessage>()).library;
  stdout.writeln('ok  push received: v${pushed.version}, ${pushed.controls.last.label}');

  // 5. Place it from the phone; the PC stores and echoes the arrangement.
  final (placed, page) = arrangement.place(testButton)!;
  session.send(SaveArrangement(arrangement: placed));
  final saveResult = await next<SaveArrangementResult>();
  final stored = (await next<ArrangementMessage>()).arrangement;
  stdout.writeln('${saveResult.ok ? 'ok ' : 'ERR'} arrangement saved: v${stored.version}, E2E on page ${page + 1}');

  // 6. Press it.
  session.send(Press(controlId: testButton.id, libraryVersion: pushed.version));
  final result = await next<PressResult>();
  stdout.writeln('${result.ok ? 'ok ' : 'ERR'} press result ok=${result.ok} ${result.error ?? ''}');

  session.send(const Ping());
  stdout.writeln('ok  ${(await next<Pong>()).type}');

  // 7. Unpair on the PC: the session drops and auth is refused afterwards.
  await core.call(IpcMethods.removeDevice, {'deviceId': server.deviceId});
  NetMessage? after;
  do {
    after = await session.next(timeout: const Duration(seconds: 5));
  } while (after is ControlState || after is Meters);
  stdout.writeln('ok  session closed after removal: ${after == null}');
  await session.close();
  try {
    await DeckSession.open(server.copyWith(hosts: ['127.0.0.1']));
    throw StateError('removed device still authenticated');
  } on RelayException catch (e) {
    stdout.writeln('ok  removed device refused (authRejected=${e.authRejected}): $e');
  }

  // Restore the library that was there before.
  await core.call(IpcMethods.saveLibrary, {'library': original.toJson()});
  await core.close();
  stdout.writeln('done');
}
