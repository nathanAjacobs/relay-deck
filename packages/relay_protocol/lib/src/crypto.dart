/// Pairing codes, pairing proofs and device-auth MACs.
/// Mirrors `core/crates/relay-net/src/crypto.rs`; both are tested against
/// `protocol/fixtures/crypto_vectors.json`.
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

const int nonceSize = 32;
const String _codeAlphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
const String _pairContext = 'relaydeck-pair-v1';
const String _authContext = 'relaydeck-auth-v1';
const String _pairingIdContext = 'relaydeck-pairing-v1:';

enum ProofRole { server, client }

Uint8List randomBytes(int n) {
  final rng = Random.secure();
  return Uint8List.fromList(List.generate(n, (_) => rng.nextInt(256)));
}

String hexUpper(List<int> bytes) => bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join().toUpperCase();

/// SHA-256 of a DER certificate, uppercase hex.
String thumbprint(List<int> der) => hexUpper(sha256.convert(der).bytes);

/// Strips dashes and whitespace and uppercases; null unless 16 alphabet chars.
String? normalizePairingCode(String input) {
  final s = input.replaceAll(RegExp(r'[\s-]'), '').toUpperCase();
  if (s.length != 16 || !s.split('').every(_codeAlphabet.contains)) return null;
  return s;
}

/// `XXXX-XXXX-XXXX-XXXX` from a normalized code.
String formatPairingCode(String normalized) =>
    [for (var i = 0; i < normalized.length; i += 4) normalized.substring(i, min(i + 4, normalized.length))].join('-');

/// Public id of a code, advertised over mDNS (TXT `pid`) while pairing is open.
String pairingId(String normalizedCode) =>
    hexUpper(sha256.convert(utf8.encode('$_pairingIdContext$normalizedCode')).bytes.sublist(0, 8));

Uint8List _framed(List<List<int>> fields) {
  final b = BytesBuilder();
  for (final f in fields) {
    final len = ByteData(4)..setUint32(0, f.length, Endian.little);
    b.add(len.buffer.asUint8List());
    b.add(f);
  }
  return b.toBytes();
}

List<int> pairingProof(
  String normalizedCode,
  ProofRole role,
  String serverThumbprint,
  List<int> clientNonce,
  List<int> serverNonce,
) {
  final msg = _framed([
    utf8.encode(_pairContext),
    utf8.encode(role.name),
    utf8.encode(serverThumbprint.toUpperCase()),
    clientNonce,
    serverNonce,
  ]);
  return Hmac(sha256, utf8.encode(normalizedCode)).convert(msg).bytes;
}

bool verifyPairingProof(
  String normalizedCode,
  ProofRole role,
  String serverThumbprint,
  List<int> clientNonce,
  List<int> serverNonce,
  List<int> proof,
) => constantTimeEquals(pairingProof(normalizedCode, role, serverThumbprint, clientNonce, serverNonce), proof);

List<int> authMac(List<int> secret, String serverThumbprint, List<int> nonce, String deviceId) {
  final msg = _framed([
    utf8.encode(_authContext),
    utf8.encode(serverThumbprint.toUpperCase()),
    nonce,
    utf8.encode(deviceId),
  ]);
  return Hmac(sha256, secret).convert(msg).bytes;
}

bool constantTimeEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}
