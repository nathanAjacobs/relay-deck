import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:relay_protocol/relay_protocol.dart';
import 'package:window_manager/window_manager.dart';

import '../state/core_controller.dart';
import 'controls_editor.dart';
import 'devices_page.dart';
import 'obs_page.dart';

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  var _page = 0;

  @override
  Widget build(BuildContext context) {
    final c = context.watch<CoreController>();
    final online = c.devices.where((d) => d.connected).length;
    return DragToResizeArea(
      child: Scaffold(
        body: Column(
          children: [
            const _TitleBar(),
            Expanded(
              child: Row(
                children: [
                  NavigationRail(
                    selectedIndex: _page,
                    onDestinationSelected: (i) => setState(() => _page = i),
                    labelType: NavigationRailLabelType.all,
                    leading: const Padding(
                      padding: EdgeInsets.symmetric(vertical: 12),
                      child: Icon(Icons.grid_view_rounded, size: 32),
                    ),
                    destinations: [
                      const NavigationRailDestination(
                        icon: Icon(Icons.dashboard_customize_outlined),
                        label: Text('Controls'),
                      ),
                      NavigationRailDestination(
                        icon: Badge(
                          isLabelVisible: online > 0,
                          label: Text('$online'),
                          child: const Icon(Icons.phone_android),
                        ),
                        label: const Text('Devices'),
                      ),
                      NavigationRailDestination(
                        icon: Badge(
                          isLabelVisible: c.obs.state == ObsState.authFailed,
                          smallSize: 8,
                          child: const Icon(Icons.videocam_outlined),
                        ),
                        label: const Text('OBS'),
                      ),
                    ],
                  ),
                  const VerticalDivider(width: 1),
                  Expanded(
                    child: switch (c.status) {
                      CoreStatus.connected => switch (_page) {
                        0 => const ControlsEditor(),
                        1 => const DevicesPage(),
                        _ => const ObsPage(),
                      },
                      _ => _CoreUnavailable(controller: c),
                    },
                  ),
                ],
              ),
            ),
            _StatusBar(controller: c),
          ],
        ),
      ),
    );
  }
}

/// Replaces the system title bar: drag it to move the window, double-click it
/// to maximize, and use the caption buttons on the right.
class _TitleBar extends StatelessWidget {
  const _TitleBar();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SizedBox(
      height: kWindowCaptionHeight,
      child: WindowCaption(
        brightness: theme.brightness,
        backgroundColor: theme.scaffoldBackgroundColor,
        title: Row(
          children: [
            Icon(Icons.grid_view_rounded, size: 16, color: theme.colorScheme.primary),
            const SizedBox(width: 8),
            Text('Relay Deck', style: theme.textTheme.bodyMedium),
          ],
        ),
      ),
    );
  }
}

class _CoreUnavailable extends StatelessWidget {
  const _CoreUnavailable({required this.controller});
  final CoreController controller;

  @override
  Widget build(BuildContext context) {
    final connecting = controller.status == CoreStatus.connecting;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (connecting) const CircularProgressIndicator() else const Icon(Icons.power_off, size: 48),
            const SizedBox(height: 16),
            Text(
              connecting ? 'Starting the Relay Deck service…' : 'The Relay Deck service is not running',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            if (!connecting && controller.connectionError != null) ...[
              const SizedBox(height: 8),
              Text(controller.connectionError!, textAlign: TextAlign.center),
            ],
            if (!connecting) ...[const SizedBox(height: 8), const Text('Retrying automatically.')],
          ],
        ),
      ),
    );
  }
}

class _StatusBar extends StatelessWidget {
  const _StatusBar({required this.controller});
  final CoreController controller;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final (color, text) = switch (controller.status) {
      CoreStatus.connected => (Colors.green, 'Service running'),
      CoreStatus.connecting => (Colors.amber, 'Connecting to service…'),
      CoreStatus.disconnected => (scheme.error, 'Service not running'),
    };
    final server = controller.server;
    return Container(
      height: 28,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      color: scheme.surfaceContainerHighest,
      child: Row(
        children: [
          Icon(Icons.circle, size: 10, color: color),
          const SizedBox(width: 8),
          Text(text, style: Theme.of(context).textTheme.bodySmall),
          const Spacer(),
          if (controller.status == CoreStatus.connected && controller.audio.state != AudioState.notInstalled) ...[
            _AudioStatusLabel(audio: controller.audio),
            const SizedBox(width: 16),
          ],
          if (controller.status == CoreStatus.connected && controller.obs.state != ObsState.disabled) ...[
            _ObsStatusLabel(obs: controller.obs),
            const SizedBox(width: 16),
          ],
          if (server != null && controller.status == CoreStatus.connected)
            Text('${server.name} · port ${server.port}', style: Theme.of(context).textTheme.bodySmall),
        ],
      ),
    );
  }
}

class _AudioStatusLabel extends StatelessWidget {
  const _AudioStatusLabel({required this.audio});
  final AudioStatus audio;

  @override
  Widget build(BuildContext context) {
    final connected = audio.state == AudioState.connected;
    return Row(
      children: [
        Icon(Icons.graphic_eq, size: 14, color: connected ? Colors.green : Theme.of(context).colorScheme.outline),
        const SizedBox(width: 6),
        Text(
          connected ? '${audio.edition?.label ?? 'Voicemeeter'} connected' : 'Voicemeeter not running',
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ],
    );
  }
}

class _ObsStatusLabel extends StatelessWidget {
  const _ObsStatusLabel({required this.obs});
  final ObsStatus obs;

  @override
  Widget build(BuildContext context) {
    final connected = obs.state == ObsState.connected;
    return Row(
      children: [
        Icon(Icons.videocam, size: 14, color: connected ? Colors.green : Theme.of(context).colorScheme.outline),
        const SizedBox(width: 6),
        Text(connected ? 'OBS connected' : 'OBS not connected', style: Theme.of(context).textTheme.bodySmall),
      ],
    );
  }
}
