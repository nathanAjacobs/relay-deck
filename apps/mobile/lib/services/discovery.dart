import 'dart:async';

import 'package:bonsoir/bonsoir.dart';
import 'package:flutter/foundation.dart';

/// A Relay Deck PC found over mDNS (`_relaydeck._tcp`).
class DiscoveredPc {
  const DiscoveredPc({required this.name, required this.serverId, required this.hosts, required this.port, this.pairingId});
  final String name;
  final String serverId;
  final List<String> hosts;
  final int port;

  /// Present while the PC has a pairing window open; derived from the code.
  final String? pairingId;
}

/// Browses for PCs on the local network while started.
class PcDiscovery extends ChangeNotifier {
  static const serviceType = '_relaydeck._tcp';

  BonsoirDiscovery? _discovery;
  StreamSubscription<BonsoirDiscoveryEvent>? _sub;
  final _found = <String, DiscoveredPc>{};
  var _users = 0;

  List<DiscoveredPc> get pcs => _found.values.toList();

  DiscoveredPc? byServerId(String id) => _found.values.where((p) => p.serverId == id).firstOrNull;
  DiscoveredPc? byPairingId(String pid) => _found.values.where((p) => p.pairingId == pid).firstOrNull;

  /// Starts browsing; pair every call with [release].
  Future<void> acquire() async {
    if (_users++ > 0) return;
    try {
      final d = BonsoirDiscovery(type: serviceType);
      await d.initialize();
      _sub = d.eventStream?.listen((event) {
        switch (event) {
          case BonsoirDiscoveryServiceFoundEvent(:final service):
            d.serviceResolver.resolveService(service);
          case BonsoirDiscoveryServiceResolvedEvent(:final service) ||
              BonsoirDiscoveryServiceUpdatedEvent(:final service):
            _onResolved(service);
          case BonsoirDiscoveryServiceLostEvent(:final service):
            if (_found.remove(service.name) != null) notifyListeners();
          default:
            break;
        }
      });
      await d.start();
      _discovery = d;
    } catch (e) {
      debugPrint('mDNS discovery unavailable: $e');
    }
  }

  void _onResolved(BonsoirService? service) {
    if (service == null) return;
    final a = service.attributes;
    final sid = a['sid'];
    if (sid == null) return;
    final hosts = service.hostAddresses.where((h) => !h.contains(':')).toList(); // IPv4 first-class
    if (hosts.isEmpty) hosts.addAll(service.hostAddresses);
    if (hosts.isEmpty) return;
    _found[service.name] = DiscoveredPc(
      name: a['name'] ?? service.name,
      serverId: sid,
      hosts: hosts,
      port: service.port,
      pairingId: a['pid'],
    );
    notifyListeners();
  }

  Future<void> release() async {
    if (_users == 0 || --_users > 0) return;
    await _sub?.cancel();
    await _discovery?.stop();
    _discovery = null;
    _found.clear();
  }
}
