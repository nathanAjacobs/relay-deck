import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:relay_protocol/client.dart';
import 'package:relay_protocol/relay_protocol.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Where the phone keeps its pairing (secure storage: it holds the device
/// secret) and the last library and arrangement it received (plain
/// preferences), so the deck shows right away while it reconnects.
abstract interface class DeckStore {
  Future<PairedServer?> loadServer();
  Future<void> saveServer(PairedServer server);
  Future<void> clear();
  Future<ControlLibrary?> loadLibrary();
  Future<void> saveLibrary(ControlLibrary library);
  Future<Arrangement?> loadArrangement();
  Future<void> saveArrangement(Arrangement arrangement);
}

class DeviceDeckStore implements DeckStore {
  static const _serverKey = 'relaydeck.server';
  static const _libraryKey = 'relaydeck.library';
  static const _arrangementKey = 'relaydeck.arrangement';

  /// The v1 button grid; dropped, the PC sends the migrated library.
  static const _legacyLayoutKey = 'relaydeck.layout';
  final _secure = const FlutterSecureStorage();

  @override
  Future<PairedServer?> loadServer() async {
    final raw = await _secure.read(key: _serverKey);
    if (raw == null) return null;
    try {
      return PairedServer.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> saveServer(PairedServer server) => _secure.write(key: _serverKey, value: jsonEncode(server.toJson()));

  @override
  Future<void> clear() async {
    await _secure.delete(key: _serverKey);
    final prefs = await SharedPreferences.getInstance();
    for (final key in [_libraryKey, _arrangementKey, _legacyLayoutKey]) {
      await prefs.remove(key);
    }
  }

  Future<T?> _load<T>(String key, T Function(Map<String, dynamic>) parse) async {
    final raw = (await SharedPreferences.getInstance()).getString(key);
    if (raw == null) return null;
    try {
      return parse(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      return null;
    }
  }

  Future<void> _save(String key, Map<String, dynamic> json) async =>
      (await SharedPreferences.getInstance()).setString(key, jsonEncode(json));

  @override
  Future<ControlLibrary?> loadLibrary() => _load(_libraryKey, ControlLibrary.fromJson);

  @override
  Future<void> saveLibrary(ControlLibrary library) => _save(_libraryKey, library.toJson());

  @override
  Future<Arrangement?> loadArrangement() => _load(_arrangementKey, Arrangement.fromJson);

  @override
  Future<void> saveArrangement(Arrangement arrangement) => _save(_arrangementKey, arrangement.toJson());
}
