import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:relay_protocol/relay_protocol.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../services/deck_client.dart';
import '../services/settings.dart';
import 'deck_editor.dart';
import 'deck_grid.dart';
import 'settings_screen.dart';

/// The live deck: pages of widgets to swipe between, and edit mode.
class DeckScreen extends StatefulWidget {
  const DeckScreen({super.key});

  @override
  State<DeckScreen> createState() => _DeckScreenState();
}

class _DeckScreenState extends State<DeckScreen> {
  var _editing = false;
  var _page = 0;
  var _pages = PageController();

  @override
  void initState() {
    super.initState();
    WakelockPlus.enable().catchError((_) {});
  }

  @override
  void dispose() {
    WakelockPlus.disable().catchError((_) {});
    _pages.dispose();
    super.dispose();
  }

  void _edit() {
    HapticFeedback.mediumImpact();
    setState(() => _editing = true);
  }

  void _closeEditor(int page) {
    _pages.dispose();
    setState(() {
      _editing = false;
      _page = page;
      _pages = PageController(initialPage: page);
    });
  }

  /// Streams levels only for meters on the page in view.
  void _watchMeters(DeckClient client, ControlLibrary? library, Arrangement? arrangement) {
    final ids = <String>{};
    if (!_editing && library != null && arrangement != null && _page < arrangement.pages.length) {
      for (final w in arrangement.pages[_page].widgets) {
        if (library.control(w.controlId)?.hasMeter ?? false) ids.add(w.controlId);
      }
    }
    client.watchMeters(ids);
  }

  @override
  Widget build(BuildContext context) {
    final client = context.watch<DeckClient>();
    final hideTopBar = context.select<DisplaySettings, bool>((s) => s.hideTopBar);
    final library = client.library;
    final arrangement = client.arrangement;
    final online = client.status == DeckStatus.online;
    if (arrangement != null && _page >= arrangement.pages.length) _page = arrangement.pages.length - 1;
    _watchMeters(client, library, arrangement);

    if (_editing && library != null && arrangement != null) {
      return DeckEditor(
        initial: arrangement,
        library: library,
        initialPage: _page,
        onSave: client.saveArrangement,
        onClose: _closeEditor,
      );
    }

    final Widget body;
    if (library == null || arrangement == null) {
      body = Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(),
            const SizedBox(height: 16),
            Text(online ? 'Loading your deck…' : 'Connecting to ${client.server?.serverName ?? 'your PC'}…'),
            if (client.lastError != null && !online) ...[
              const SizedBox(height: 8),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 32),
                child: Text(client.lastError!, textAlign: TextAlign.center),
              ),
            ],
          ],
        ),
      );
    } else {
      body = Column(
        children: [
          Expanded(
            child: PageView.builder(
              controller: _pages,
              itemCount: arrangement.pages.length,
              onPageChanged: (i) => setState(() => _page = i),
              itemBuilder: (context, i) => Padding(
                padding: const EdgeInsets.all(8),
                child: Stack(
                  children: [
                    // Long-press on empty space enters edit mode, as on a home screen.
                    Positioned.fill(
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onLongPress: online ? _edit : null,
                        child: arrangement.pages[i].widgets.isEmpty
                            ? Center(
                                child: Padding(
                                  padding: const EdgeInsets.all(32),
                                  child: Text(
                                    library.controls.isEmpty
                                        ? 'No controls yet. Add some in Relay Deck on your PC.'
                                        : 'Long-press here to add widgets.',
                                    textAlign: TextAlign.center,
                                    style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant),
                                  ),
                                ),
                              )
                            : null,
                      ),
                    ),
                    Positioned.fill(
                      child: LivePage(
                        page: arrangement.pages[i],
                        library: library,
                        cols: arrangement.cols,
                        rows: arrangement.rows,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          if (arrangement.pages.length > 1)
            PageDots(
              count: arrangement.pages.length,
              current: _page,
              onTap: (i) => _pages.animateToPage(i, duration: const Duration(milliseconds: 250), curve: Curves.easeOut),
            ),
        ],
      );
    }
    final canEdit = online && library != null && arrangement != null;
    return Scaffold(
      appBar: hideTopBar
          ? null
          : AppBar(
              toolbarHeight: 48,
              title: Text(client.server?.serverName ?? 'Relay Deck', style: const TextStyle(fontSize: 18)),
              actions: [
                _StatusChip(status: client.status),
                IconButton(tooltip: 'Edit widgets', icon: const Icon(Icons.edit), onPressed: canEdit ? _edit : null),
                IconButton(tooltip: 'Settings', icon: const Icon(Icons.settings), onPressed: () => _openSettings(context)),
              ],
            ),
      body: SafeArea(
        child: hideTopBar
            ? Stack(
                children: [
                  Positioned.fill(child: body),
                  Positioned(
                    top: 4,
                    right: 4,
                    child: _CornerButtons(
                      status: client.status,
                      onEdit: canEdit ? _edit : null,
                      onSettings: () => _openSettings(context),
                    ),
                  ),
                ],
              )
            : body,
      ),
    );
  }

  void _openSettings(BuildContext context) =>
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const SettingsScreen()));
}

class _StatusChip extends StatelessWidget {
  const _StatusChip({required this.status});
  final DeckStatus status;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: Row(
        children: [
          Icon(Icons.circle, size: 10, color: statusColor(status)),
          const SizedBox(width: 6),
          Text(statusLabel(status), style: Theme.of(context).textTheme.bodySmall),
        ],
      ),
    );
  }
}

/// Shown instead of the top bar: the connection dot, edit mode and Settings.
class _CornerButtons extends StatelessWidget {
  const _CornerButtons({required this.status, required this.onEdit, required this.onSettings});
  final DeckStatus status;
  final VoidCallback? onEdit;
  final VoidCallback onSettings;

  @override
  Widget build(BuildContext context) {
    Widget button(String tooltip, IconData icon, VoidCallback? onPressed, {Widget? lead}) => Tooltip(
      message: tooltip,
      child: InkWell(
        customBorder: const StadiumBorder(),
        onTap: onPressed,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              ?lead,
              Icon(icon, size: 18, color: onPressed == null ? Theme.of(context).disabledColor : null),
            ],
          ),
        ),
      ),
    );
    return Material(
      color: Theme.of(context).colorScheme.surfaceContainerHighest.withValues(alpha: 0.6),
      shape: const StadiumBorder(),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          button('Edit widgets', Icons.edit, onEdit),
          button(
            'Settings (${statusLabel(status)})',
            Icons.settings,
            onSettings,
            lead: Padding(
              padding: const EdgeInsets.only(right: 6),
              child: Icon(Icons.circle, size: 8, color: statusColor(status)),
            ),
          ),
        ],
      ),
    );
  }
}
