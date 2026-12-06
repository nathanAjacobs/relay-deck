import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:provider/provider.dart';
import 'package:relay_protocol/relay_protocol.dart';

import '../services/deck_client.dart';
import '../services/discovery.dart';

Future<String> _deviceName() async {
  try {
    final info = DeviceInfoPlugin();
    if (Platform.isAndroid) {
      final a = await info.androidInfo;
      final brand = a.manufacturer.isEmpty ? '' : '${a.manufacturer[0].toUpperCase()}${a.manufacturer.substring(1)} ';
      return '$brand${a.model}'.trim();
    }
    if (Platform.isIOS) return (await info.iosInfo).name;
  } catch (_) {}
  return 'Phone';
}

String get _platform => Platform.isIOS ? 'ios' : 'android';

class PairScreen extends StatelessWidget {
  const PairScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final client = context.watch<DeckClient>();
    final text = Theme.of(context).textTheme;
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.grid_view_rounded, size: 72),
                  const SizedBox(height: 16),
                  Text('Relay Deck', style: text.headlineMedium),
                  const SizedBox(height: 8),
                  const Text(
                    'On your PC, open Relay Deck → Devices → Pair a phone. Then scan the code it shows, or type it in.',
                    textAlign: TextAlign.center,
                  ),
                  if (client.lastError != null) ...[
                    const SizedBox(height: 16),
                    Text(client.lastError!, textAlign: TextAlign.center, style: TextStyle(color: Theme.of(context).colorScheme.error)),
                  ],
                  const SizedBox(height: 32),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed: () => Navigator.push(context, MaterialPageRoute<void>(builder: (_) => const ScanScreen())),
                      icon: const Icon(Icons.qr_code_scanner),
                      label: const Text('Scan QR code'),
                    ),
                  ),
                  const SizedBox(height: 12),
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      onPressed: () => Navigator.push(context, MaterialPageRoute<void>(builder: (_) => const CodeScreen())),
                      icon: const Icon(Icons.keyboard),
                      label: const Text('Enter code'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Shows a progress dialog while pairing; pops back to the root on success.
Future<void> _runPairing(
  BuildContext context, {
  required List<String> hosts,
  required int port,
  required String code,
  String? thumbprint,
}) async {
  final client = context.read<DeckClient>();
  final navigator = Navigator.of(context);
  final messenger = ScaffoldMessenger.of(context);
  showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => const AlertDialog(
      content: Row(children: [CircularProgressIndicator(), SizedBox(width: 20), Expanded(child: Text('Pairing…'))]),
    ),
  );
  try {
    await client.pair(
      hosts: hosts,
      port: port,
      code: code,
      thumbprint: thumbprint,
      deviceName: await _deviceName(),
      platform: _platform,
    );
    navigator.popUntil((r) => r.isFirst);
  } catch (e) {
    navigator.pop();
    messenger.showSnackBar(SnackBar(content: Text('$e'), duration: const Duration(seconds: 6)));
  }
}

class ScanScreen extends StatefulWidget {
  const ScanScreen({super.key});

  @override
  State<ScanScreen> createState() => _ScanScreenState();
}

class _ScanScreenState extends State<ScanScreen> {
  final _controller = MobileScannerController(formats: const [BarcodeFormat.qrCode]);
  var _handled = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _onDetect(BarcodeCapture capture) async {
    if (_handled) return;
    for (final b in capture.barcodes) {
      final uri = b.rawValue == null ? null : PairUri.tryParse(b.rawValue!);
      if (uri == null) continue;
      _handled = true;
      await _controller.stop();
      if (!mounted) return;
      await _runPairing(context, hosts: uri.hosts, port: uri.port, code: uri.code, thumbprint: uri.thumbprint);
      if (mounted) {
        _handled = false;
        await _controller.start();
      }
      return;
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Scan the code on your PC')),
      body: Stack(
        children: [
          MobileScanner(controller: _controller, onDetect: _onDetect),
          Center(
            child: Container(
              width: 260,
              height: 260,
              decoration: BoxDecoration(
                border: Border.all(color: Colors.white70, width: 3),
                borderRadius: BorderRadius.circular(20),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class CodeScreen extends StatefulWidget {
  const CodeScreen({super.key});

  @override
  State<CodeScreen> createState() => _CodeScreenState();
}

class _CodeScreenState extends State<CodeScreen> {
  final _code = TextEditingController();
  final _host = TextEditingController();
  late final PcDiscovery _discovery;

  @override
  void initState() {
    super.initState();
    _discovery = context.read<PcDiscovery>()..acquire();
  }

  @override
  void dispose() {
    _discovery.release();
    _code.dispose();
    _host.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final code = normalizePairingCode(_code.text);
    final messenger = ScaffoldMessenger.of(context);
    if (code == null) {
      messenger.showSnackBar(const SnackBar(content: Text('The code has 16 letters and digits, like ABCD-EFGH-JKMN-PQRS.')));
      return;
    }
    var hosts = <String>[];
    var port = 47130;
    final manual = _host.text.trim();
    if (manual.isNotEmpty) {
      final parts = manual.split(':');
      hosts = [parts.first];
      if (parts.length == 2) port = int.tryParse(parts[1]) ?? port;
    } else {
      final pc = _discovery.byPairingId(pairingId(code));
      if (pc == null) {
        messenger.showSnackBar(
          const SnackBar(content: Text('No PC with that code was found on this network. Check the code, or enter the PC\'s address.')),
        );
        return;
      }
      hosts = pc.hosts;
      port = pc.port;
    }
    await _runPairing(context, hosts: hosts, port: port, code: code);
  }

  @override
  Widget build(BuildContext context) {
    final pcs = context.watch<PcDiscovery>().pcs;
    final pairing = pcs.where((p) => p.pairingId != null).toList();
    return Scaffold(
      appBar: AppBar(title: const Text('Enter pairing code')),
      body: ListView(
        padding: const EdgeInsets.all(24),
        children: [
          TextField(
            controller: _code,
            autofocus: true,
            textCapitalization: TextCapitalization.characters,
            autocorrect: false,
            style: const TextStyle(fontSize: 22, letterSpacing: 2, fontFamily: 'monospace'),
            decoration: const InputDecoration(
              labelText: 'Code shown on the PC',
              hintText: 'XXXX-XXXX-XXXX-XXXX',
              border: OutlineInputBorder(),
            ),
            onSubmitted: (_) => _submit(),
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              const Icon(Icons.wifi_find, size: 18),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  pairing.isEmpty
                      ? 'Looking for a PC that is ready to pair…'
                      : 'Ready to pair: ${pairing.map((p) => p.name).join(', ')}',
                ),
              ),
            ],
          ),
          const SizedBox(height: 24),
          ExpansionTile(
            tilePadding: EdgeInsets.zero,
            title: const Text('PC not found?'),
            children: [
              TextField(
                controller: _host,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(
                  labelText: 'PC address (optional)',
                  hintText: '192.168.1.20 or 192.168.1.20:47130',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 8),
            ],
          ),
          const SizedBox(height: 24),
          FilledButton(onPressed: _submit, child: const Text('Pair')),
        ],
      ),
    );
  }
}
