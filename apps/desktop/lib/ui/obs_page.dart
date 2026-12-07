import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:relay_protocol/relay_protocol.dart';

import '../state/core_controller.dart';

/// Connection settings for OBS Studio, and what the core sees of it.
class ObsPage extends StatelessWidget {
  const ObsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final c = context.watch<CoreController>();
    final text = Theme.of(context).textTheme;
    final obs = c.obs;
    return ListView(
      padding: const EdgeInsets.all(24),
      children: [
        Text('OBS Studio', style: text.titleLarge),
        const SizedBox(height: 4),
        Text(
          'Switch scenes, start and stop recording or streaming, and mute audio sources from your phone.',
          style: text.bodyMedium,
        ),
        const SizedBox(height: 16),
        _StatusCard(obs: obs),
        const SizedBox(height: 16),
        // Keyed by the saved settings, so the form resets when they change elsewhere.
        _SettingsForm(key: ValueKey((obs.enabled, obs.host, obs.port, obs.hasPassword)), controller: c),
        const SizedBox(height: 24),
        Text('Setting up OBS', style: text.titleSmall),
        const SizedBox(height: 8),
        Text(
          '1. In OBS (version 28 or later), open Tools → WebSocket Server Settings.\n'
          '2. Tick "Enable WebSocket server".\n'
          '3. Choose "Show Connect Info" and copy the server port and password here.\n'
          '4. Turn on "Connect to OBS" and save.',
          style: text.bodyMedium,
        ),
        const SizedBox(height: 8),
        Text(
          'Then add OBS controls under Controls. Relay Deck keeps trying to connect while OBS is closed.',
          style: text.bodySmall,
        ),
      ],
    );
  }
}

class _StatusCard extends StatelessWidget {
  const _StatusCard({required this.obs});
  final ObsStatus obs;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final (icon, color, title) = switch (obs.state) {
      ObsState.connected => (Icons.check_circle, Colors.green, 'Connected to OBS'),
      ObsState.disconnected => (Icons.sync, Colors.amber, 'Waiting for OBS'),
      ObsState.authFailed => (Icons.lock_outline, scheme.error, 'OBS refused the connection'),
      ObsState.disabled => (Icons.power_settings_new, scheme.outline, 'Not connected to OBS'),
    };
    final detail = switch (obs.state) {
      ObsState.connected => '${obs.scenes.length} scenes · ${obs.inputs.length} audio sources',
      ObsState.disabled => 'Turn on "Connect to OBS" below.',
      _ => obs.error ?? 'Start OBS and turn on its WebSocket server.',
    };
    return Card(
      child: ListTile(
        leading: Icon(icon, color: color),
        title: Text(title),
        subtitle: Text(detail),
      ),
    );
  }
}

class _SettingsForm extends StatefulWidget {
  const _SettingsForm({super.key, required this.controller});
  final CoreController controller;

  @override
  State<_SettingsForm> createState() => _SettingsFormState();
}

class _SettingsFormState extends State<_SettingsForm> {
  late final ObsStatus _saved = widget.controller.obs;
  late bool _enabled = _saved.enabled;
  late final _host = TextEditingController(text: _saved.host);
  late final _port = TextEditingController(text: '${_saved.port}');
  final _password = TextEditingController();
  var _clearPassword = false;
  var _showPassword = false;
  var _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    for (final f in [_host, _port, _password]) {
      f.addListener(() => setState(() {}));
    }
  }

  @override
  void dispose() {
    _host.dispose();
    _port.dispose();
    _password.dispose();
    super.dispose();
  }

  int? get _portValue {
    final p = int.tryParse(_port.text.trim());
    return p != null && p > 0 && p <= 65535 ? p : null;
  }

  bool get _dirty =>
      _enabled != _saved.enabled ||
      _host.text.trim() != _saved.host ||
      _portValue != _saved.port ||
      _password.text.isNotEmpty ||
      _clearPassword;

  Future<void> _save() async {
    final port = _portValue;
    if (port == null || _host.text.trim().isEmpty) {
      setState(() => _error = 'Enter a host and a port from 1 to 65535.');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.controller.setObsSettings(
        enabled: _enabled,
        host: _host.text.trim(),
        port: port,
        password: _password.text.isNotEmpty ? _password.text : (_clearPassword ? '' : null),
      );
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final hasPassword = _saved.hasPassword && !_clearPassword;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Connect to OBS'),
              subtitle: const Text('Through the WebSocket server built into OBS.'),
              value: _enabled,
              onChanged: (v) => setState(() => _enabled = v),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  flex: 3,
                  child: TextField(
                    controller: _host,
                    decoration: const InputDecoration(
                      labelText: 'Host',
                      helperText: '127.0.0.1 when OBS runs on this PC',
                      border: OutlineInputBorder(),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: TextField(
                    controller: _port,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(labelText: 'Port', border: OutlineInputBorder()),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _password,
              obscureText: !_showPassword,
              decoration: InputDecoration(
                labelText: 'Password',
                hintText: hasPassword ? 'Saved; type to replace it' : 'None',
                helperText: 'Stored encrypted for your Windows account.',
                border: const OutlineInputBorder(),
                suffixIcon: IconButton(
                  tooltip: _showPassword ? 'Hide' : 'Show',
                  icon: Icon(_showPassword ? Icons.visibility_off : Icons.visibility),
                  onPressed: () => setState(() => _showPassword = !_showPassword),
                ),
              ),
            ),
            if (_saved.hasPassword)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: _clearPassword ? null : () => setState(() => _clearPassword = true),
                  child: Text(_clearPassword ? 'The saved password will be removed' : 'Remove saved password'),
                ),
              ),
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
            ],
            const SizedBox(height: 12),
            Align(
              alignment: Alignment.centerRight,
              child: FilledButton.icon(
                onPressed: _dirty && !_saving ? _save : null,
                icon: const Icon(Icons.save),
                label: const Text('Save'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
