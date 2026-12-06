import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../services/deck_client.dart';
import '../services/settings.dart';

class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final settings = context.watch<DisplaySettings>();
    final client = context.watch<DeckClient>();
    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        children: [
          const _Header('Display'),
          SwitchListTile(
            title: const Text('Hide system bars'),
            subtitle: const Text('Hide the status bar and navigation bar. Swipe in from an edge to show them briefly.'),
            value: settings.hideSystemBars,
            onChanged: settings.setHideSystemBars,
          ),
          SwitchListTile(
            title: const Text('Hide top bar'),
            subtitle: const Text('Hide the PC name and connection status above the deck. Settings stay in a small corner button.'),
            value: settings.hideTopBar,
            onChanged: settings.setHideTopBar,
          ),
          if (client.server case final server?) ...[
            const _Header('Paired PC'),
            ListTile(
              leading: const Icon(Icons.computer),
              title: Text(server.serverName),
              subtitle: Text(statusLabel(client.status)),
            ),
            ListTile(
              leading: const Icon(Icons.link_off),
              title: const Text('Forget this PC'),
              onTap: () => _confirmForget(context, client),
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _confirmForget(BuildContext context, DeckClient client) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Forget this PC?'),
        content: const Text('You will need to pair again. To revoke this phone completely, also remove it on the PC.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Forget')),
        ],
      ),
    );
    if (ok != true || !context.mounted) return;
    Navigator.of(context).pop();
    await client.forget();
  }
}

String statusLabel(DeckStatus status) => switch (status) {
  DeckStatus.online => 'Connected',
  DeckStatus.connecting => 'Connecting',
  DeckStatus.offline => 'Offline',
  DeckStatus.unpaired => 'Not paired',
};

Color statusColor(DeckStatus status) => switch (status) {
  DeckStatus.online => Colors.green,
  DeckStatus.connecting => Colors.amber,
  DeckStatus.offline => Colors.red,
  DeckStatus.unpaired => Colors.grey,
};

class _Header extends StatelessWidget {
  const _Header(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 20, 16, 4),
    child: Text(text, style: Theme.of(context).textTheme.titleSmall?.copyWith(color: Theme.of(context).colorScheme.primary)),
  );
}
