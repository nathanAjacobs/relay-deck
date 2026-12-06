/// Phone-side protocol client: pairing and authenticated sessions over TLS
/// with a pinned certificate. Pure `dart:io`, so it also runs on the desktop
/// (tests and dev tools drive the real core with it).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'relay_protocol.dart';

/// Alias so classes with a `thumbprint` field can still call the function.
const _thumbprintOf = thumbprint;

/// Everything a phone keeps about the PC it paired with.
class PairedServer {
  const PairedServer({
    required this.serverId,
    required this.serverName,
    required this.thumbprint,
    required this.deviceId,
    required this.deviceSecret,
    required this.hosts,
    required this.port,
  });

  final String serverId;
  final String serverName;

  /// PC certificate SHA-256, uppercase hex. Pinned on every connection.
  final String thumbprint;
  final String deviceId;

  /// base64, 32 bytes.
  final String deviceSecret;

  /// Addresses to try, most recently working first.
  final List<String> hosts;
  final int port;

  PairedServer copyWith({String? serverName, List<String>? hosts, int? port}) => PairedServer(
    serverId: serverId,
    serverName: serverName ?? this.serverName,
    thumbprint: thumbprint,
    deviceId: deviceId,
    deviceSecret: deviceSecret,
    hosts: hosts ?? this.hosts,
    port: port ?? this.port,
  );

  /// Moves [host] to the front of [hosts].
  PairedServer preferHost(String host) => copyWith(hosts: [host, ...hosts.where((h) => h != host)]);

  factory PairedServer.fromJson(Map<String, dynamic> j) => PairedServer(
    serverId: j['serverId'] as String,
    serverName: j['serverName'] as String,
    thumbprint: j['thumbprint'] as String,
    deviceId: j['deviceId'] as String,
    deviceSecret: j['deviceSecret'] as String,
    hosts: [for (final h in j['hosts'] as List) h as String],
    port: j['port'] as int,
  );

  Map<String, dynamic> toJson() => {
    'serverId': serverId,
    'serverName': serverName,
    'thumbprint': thumbprint,
    'deviceId': deviceId,
    'deviceSecret': deviceSecret,
    'hosts': hosts,
    'port': port,
  };
}

class RelayException implements Exception {
  RelayException(this.message, {this.authRejected = false});
  final String message;

  /// The PC no longer recognizes this phone (it was removed on the PC).
  final bool authRejected;

  @override
  String toString() => message;
}

/// One TLS connection carrying framed [NetMessage]s.
class FrameConnection {
  FrameConnection._(this._socket, this.thumbprint, this.host)
    : _frames = StreamIterator(const FrameDecoder(maxFrame: maxNetFrame).bind(_socket));

  final SecureSocket _socket;
  final StreamIterator<Map<String, dynamic>> _frames;

  /// Thumbprint of the certificate the PC presented on this connection.
  final String thumbprint;
  final String host;

  /// Connects to [host]:[port]. With [pin], only a certificate with that
  /// thumbprint is accepted; without it any certificate is (the manual-code
  /// pairing path, where the pairing proof authenticates the PC instead).
  static Future<FrameConnection> connect(
    String host,
    int port, {
    String? pin,
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final expected = pin?.toUpperCase();
    // The PC's certificate is self-signed, so the platform's chain check
    // always fails and this callback decides.
    bool check(X509Certificate cert) => expected == null || _thumbprintOf(cert.der) == expected;
    final SecureSocket socket;
    try {
      socket = await SecureSocket.connect(host, port, onBadCertificate: check, timeout: timeout);
    } on HandshakeException {
      throw RelayException('That PC presented a different certificate than the one this phone paired with.');
    } on SocketException catch (e) {
      throw RelayException('Cannot reach $host:$port (${e.osError?.message ?? e.message})');
    } on TimeoutException {
      throw RelayException('Timed out connecting to $host:$port');
    }
    socket.setOption(SocketOption.tcpNoDelay, true);
    final cert = socket.peerCertificate;
    final tp = cert == null ? '' : _thumbprintOf(cert.der);
    if (cert == null || (expected != null && tp != expected)) {
      socket.destroy();
      throw RelayException('That PC presented a different certificate than the one this phone paired with.');
    }
    return FrameConnection._(socket, tp, host);
  }

  void send(NetMessage m) => _socket.add(encodeFrame(m.toJson()));

  /// The next message, or null if the connection closed.
  Future<NetMessage?> next({Duration? timeout}) async {
    final moved = timeout == null ? _frames.moveNext() : _frames.moveNext().timeout(timeout);
    if (!await moved) return null;
    return NetMessage.fromJson(_frames.current);
  }

  Future<void> close() async {
    try {
      await _socket.close();
    } catch (_) {}
    _socket.destroy();
  }
}

const _step = Duration(seconds: 10);

Future<FrameConnection> _connectAny(List<String> hosts, int port, {String? pin}) async {
  RelayException? last;
  for (final host in hosts) {
    try {
      return await FrameConnection.connect(host, port, pin: pin, timeout: const Duration(seconds: 4));
    } on RelayException catch (e) {
      last = e;
    }
  }
  throw last ?? RelayException('No address to connect to');
}

/// Pairs with a PC that has a pairing window open.
///
/// [code] is the normalized pairing code. With [expectedThumbprint] (from the
/// QR code) the certificate is pinned from the start; either way the PC must
/// prove it knows the code for the certificate this phone observed.
Future<PairedServer> pairWithServer({
  required List<String> hosts,
  required int port,
  required String code,
  String? expectedThumbprint,
  required String deviceName,
  required String platform,
}) async {
  final conn = await _connectAny(hosts, port, pin: expectedThumbprint);
  try {
    final hello = await conn.next(timeout: _step);
    if (hello is! ServerHello) throw RelayException('Unexpected reply from the PC');
    if (hello.protocolVersion != protocolVersion) {
      throw RelayException('This PC runs an incompatible version of Relay Deck');
    }
    final serverNonce = base64.decode(hello.nonce);
    final clientNonce = randomBytes(nonceSize);
    conn.send(PairRequest(clientNonce: base64.encode(clientNonce), deviceName: deviceName, platform: platform));

    final challenge = await conn.next(timeout: _step);
    if (challenge is PairResult) throw RelayException(challenge.error ?? 'The PC refused to pair');
    if (challenge is! PairChallenge) throw RelayException('Unexpected reply from the PC');
    final ok = verifyPairingProof(
      code, ProofRole.server, conn.thumbprint, clientNonce, serverNonce, base64.decode(challenge.proof));
    if (!ok) {
      // Wrong code, or something between us and the PC (a different certificate).
      throw RelayException('Pairing failed: check the code and that the phone is on the same network as the PC.');
    }
    conn.send(PairConfirm(proof: base64.encode(pairingProof(code, ProofRole.client, conn.thumbprint, clientNonce, serverNonce))));

    final result = await conn.next(timeout: _step);
    if (result is! PairResult) throw RelayException('Unexpected reply from the PC');
    if (!result.accepted || result.deviceId == null || result.deviceSecret == null) {
      throw RelayException(result.error ?? 'The PC refused to pair');
    }
    return PairedServer(
      serverId: hello.serverId,
      serverName: hello.serverName,
      thumbprint: conn.thumbprint,
      deviceId: result.deviceId!,
      deviceSecret: result.deviceSecret!,
      hosts: [conn.host, ...hosts.where((h) => h != conn.host)],
      port: port,
    );
  } finally {
    await conn.close();
  }
}

/// What the phone app needs from a session, so tests can substitute one.
abstract interface class DeckConnection {
  /// The address that answered.
  String get host;
  String get serverName;
  void send(NetMessage m);

  /// The next message, or null when the connection closed.
  Future<NetMessage?> next({Duration? timeout});
  Future<void> close();
}

/// An authenticated connection to a paired PC.
class DeckSession implements DeckConnection {
  DeckSession._(this._conn, this.serverName);

  final FrameConnection _conn;
  @override
  final String serverName;

  @override
  String get host => _conn.host;

  /// Connects to the first reachable host, verifies the pinned certificate
  /// and authenticates with the device secret.
  static Future<DeckSession> open(PairedServer server, {List<String>? hosts}) async {
    final conn = await _connectAny(hosts ?? server.hosts, server.port, pin: server.thumbprint);
    try {
      final hello = await conn.next(timeout: _step);
      if (hello is! ServerHello) throw RelayException('Unexpected reply from the PC');
      if (hello.serverId != server.serverId) throw RelayException('A different Relay Deck PC answered');
      if (hello.protocolVersion != protocolVersion) {
        throw RelayException('This PC runs a different version of Relay Deck. Update the app on the PC and on this phone.');
      }
      final mac = authMac(base64.decode(server.deviceSecret), server.thumbprint, base64.decode(hello.nonce), server.deviceId);
      conn.send(Auth(deviceId: server.deviceId, mac: base64.encode(mac)));
      final reply = await conn.next(timeout: _step);
      if (reply is AuthFailed) throw RelayException(reply.reason, authRejected: true);
      if (reply is! AuthOk) throw RelayException('Unexpected reply from the PC');
      return DeckSession._(conn, hello.serverName);
    } catch (_) {
      await conn.close();
      rethrow;
    }
  }

  @override
  void send(NetMessage m) => _conn.send(m);

  @override
  Future<NetMessage?> next({Duration? timeout}) => _conn.next(timeout: timeout);

  @override
  Future<void> close() => _conn.close();
}
