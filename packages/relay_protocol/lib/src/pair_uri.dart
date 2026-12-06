/// The `relaydeck://pair?...` URI shown as a QR code by the desktop app.
library;

import 'crypto.dart';

class PairUri {
  const PairUri({required this.hosts, required this.port, required this.thumbprint, required this.code, required this.name});

  final List<String> hosts;
  final int port;

  /// PC certificate thumbprint (uppercase hex) to pin.
  final String thumbprint;

  /// Normalized pairing code.
  final String code;
  final String name;

  /// Parses a scanned QR payload; returns null if it isn't a valid Relay Deck pairing URI.
  static PairUri? tryParse(String text) {
    final uri = Uri.tryParse(text.trim());
    if (uri == null || uri.scheme != 'relaydeck' || uri.host != 'pair') return null;
    final q = uri.queryParameters;
    if (q['v'] != '1') return null;
    final port = int.tryParse(q['p'] ?? '');
    final code = normalizePairingCode(q['c'] ?? '');
    final fp = (q['fp'] ?? '').toUpperCase();
    final hosts = (q['h'] ?? '').split(',').where((h) => h.isNotEmpty).toList();
    if (port == null || port <= 0 || port > 65535 || code == null || hosts.isEmpty) return null;
    if (!RegExp(r'^[0-9A-F]{64}$').hasMatch(fp)) return null;
    return PairUri(hosts: hosts, port: port, thumbprint: fp, code: code, name: q['n'] ?? 'PC');
  }
}
