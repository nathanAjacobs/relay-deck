import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:relay_protocol/relay_protocol.dart';

import '../state/core_controller.dart';
import 'pairing_dialog.dart';

class DevicesPage extends StatelessWidget {
  const DevicesPage({super.key});

  @override
  Widget build(BuildContext context) {
    final c = context.watch<CoreController>();
    final server = c.server!;
    final text = Theme.of(context).textTheme;
    return ListView(
      padding: const EdgeInsets.all(24),
      children: [
        Row(
          children: [
            Text('Devices', style: text.titleLarge),
            const Spacer(),
            FilledButton.icon(
              onPressed: () => showPairingDialog(context, c),
              icon: const Icon(Icons.qr_code_2),
              label: const Text('Pair a phone'),
            ),
          ],
        ),
        const SizedBox(height: 16),
        Card(
          child: ListTile(
            leading: const Icon(Icons.computer),
            title: Text(server.name),
            subtitle: Text(
              'Phones see this PC under this name · port ${server.port}\n'
              'Certificate ${_groups(server.thumbprint.substring(0, 16))}…',
            ),
            isThreeLine: true,
            trailing: IconButton(
              tooltip: 'Rename this PC',
              icon: const Icon(Icons.edit),
              onPressed: () => _rename(context, c, server.name),
            ),
          ),
        ),
        const SizedBox(height: 16),
        if (c.devices.isEmpty)
          const Padding(
            padding: EdgeInsets.all(32),
            child: Center(child: Text('No phones paired yet. Choose "Pair a phone" and scan the code with the Relay Deck app.')),
          ),
        for (final d in c.devices) _DeviceTile(device: d, controller: c),
      ],
    );
  }

  static String _groups(String hex) =>
      [for (var i = 0; i < hex.length; i += 4) hex.substring(i, i + 4)].join(' ');

  Future<void> _rename(BuildContext context, CoreController c, String current) async {
    final field = TextEditingController(text: current);
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Rename this PC'),
        content: TextField(
          controller: field,
          autofocus: true,
          maxLength: 64,
          onSubmitted: (v) => Navigator.pop(context, v),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, field.text), child: const Text('Rename')),
        ],
      ),
    );
    if (name == null || name.trim().isEmpty || !context.mounted) return;
    try {
      await c.renameServer(name);
    } catch (e) {
      if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e')));
    }
  }
}

class _DeviceTile extends StatelessWidget {
  const _DeviceTile({required this.device, required this.controller});
  final DeviceInfo device;
  final CoreController controller;

  @override
  Widget build(BuildContext context) {
    final d = device;
    final status = d.connected
        ? 'Connected'
        : d.lastSeen == null
        ? 'Never connected'
        : 'Last seen ${_ago(d.lastSeen!)}';
    return Card(
      child: ListTile(
        leading: Icon(
          d.platform == 'ios' ? Icons.phone_iphone : Icons.phone_android,
          color: d.connected ? Colors.green : null,
        ),
        title: Text(d.name),
        subtitle: Text('$status · paired ${_date(d.pairedAt)}'),
        trailing: TextButton(onPressed: () => _remove(context), child: const Text('Remove')),
      ),
    );
  }

  Future<void> _remove(BuildContext context) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Remove ${device.name}?'),
        content: const Text('The phone will be disconnected and must be paired again to use this PC.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Remove')),
        ],
      ),
    );
    if (ok == true) await controller.removeDevice(device.id);
  }

  static String _date(int ms) {
    final t = DateTime.fromMillisecondsSinceEpoch(ms);
    return '${t.year}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')}';
  }

  static String _ago(int ms) {
    final d = DateTime.now().difference(DateTime.fromMillisecondsSinceEpoch(ms));
    if (d.inMinutes < 1) return 'just now';
    if (d.inHours < 1) return '${d.inMinutes} min ago';
    if (d.inDays < 1) return '${d.inHours} h ago';
    return _date(ms);
  }
}
