// Dev tool: connects to (or starts) the core and exercises the IPC pipe.
// Run from apps/desktop: dart run tool/ipc_smoke.dart
import 'dart:io';

import 'package:relay_deck_desktop/ipc/core_client.dart';
import 'package:relay_protocol/relay_protocol.dart';

Future<void> main() async {
  final client = await CoreClient.connect();
  final events = <String>[];
  client.events.listen((e) => events.add(e.event));

  final state = StateSnapshot.fromJson(await client.call(IpcMethods.getState) as Map<String, dynamic>);
  stdout.writeln('server: ${state.server.name} port ${state.server.port}, ${state.library.controls.length} controls');
  stdout.writeln('voicemeeter: ${state.audio.state.name} ${state.audio.edition?.label ?? ''}');

  final keys = (await client.call(IpcMethods.getSupportedKeys) as Map)['keys'] as List;
  stdout.writeln('keys: ${keys.length}');

  final saved = await client.call(IpcMethods.saveLibrary, {'library': state.library.toJson()}) as Map;
  stdout.writeln('saved version ${(saved['library'] as Map)['version']} (was ${state.library.version})');

  // Many concurrent requests over one pipe.
  final results = await Future.wait([for (var i = 0; i < 50; i++) client.call(IpcMethods.getState)]);
  stdout.writeln('concurrent: ${results.length} responses');

  try {
    await client.call('bogus');
  } on CoreException catch (e) {
    stdout.writeln('error path: $e');
  }

  final pairing = PairingInfo.fromJson(await client.call(IpcMethods.startPairing) as Map<String, dynamic>);
  stdout.writeln('pairing code ${pairing.code}');
  await client.call(IpcMethods.cancelPairing);
  await Future<void>.delayed(const Duration(milliseconds: 200));
  stdout.writeln('events: $events');
  await client.close();
}
