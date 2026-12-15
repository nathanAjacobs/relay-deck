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

/// The live deck: pages of widgets to swipe between, folders to open, and
/// edit mode.
class DeckScreen extends StatefulWidget {
  const DeckScreen({super.key});

  @override
  State<DeckScreen> createState() => _DeckScreenState();
}

class _DeckScreenState extends State<DeckScreen> {
  var _editing = false;
  var _page = 0;
  var _pages = PageController();

  /// The open folders, outermost first, each with the page it was opened
  /// from. Empty on the deck itself.
  var _path = <({String folder, int page})>[];

  String? get _folder => _path.lastOrNull?.folder;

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

  /// Shows [page] of the pages in view, without animating.
  void _jumpTo(int page) {
    // The page view keeps the old controller until it rebuilds.
    final old = _pages;
    WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
    _page = page;
    _pages = PageController(initialPage: page);
  }

  void _closeEditor(List<({String folder, int page})> path, int page) {
    setState(() {
      _editing = false;
      _path = path;
      _jumpTo(page);
    });
  }

  void _openFolder(DeckFolder folder) {
    setState(() {
      _path = [..._path, (folder: folder.id, page: _page)];
      _jumpTo(0);
    });
  }

  /// Back to the page the open folder was opened from.
  void _closeFolder() {
    if (_path.isEmpty) return;
    setState(() {
      final page = _path.last.page;
      _path = _path.sublist(0, _path.length - 1);
      _jumpTo(page);
    });
  }

  /// Drops open folders that the arrangement no longer has, as after an
  /// edit on the PC or another device removed one.
  void _checkPath(Arrangement arrangement) {
    final keep = _path.indexWhere((p) => arrangement.folder(p.folder) == null);
    if (keep < 0) return;
    final page = _path[keep].page;
    _path = _path.sublist(0, keep);
    _page = page;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _pages.hasClients) _pages.jumpToPage(page);
    });
  }

  /// Streams levels only for meters on the page in view.
  void _watchMeters(DeckClient client, ControlLibrary? library, Arrangement? arrangement) {
    final ids = <String>{};
    final pages = arrangement?.pagesOf(_folder) ?? const [];
    if (!_editing && library != null && _page < pages.length) {
      for (final w in pages[_page].widgets) {
        final id = w.controlId;
        if (id != null && (library.control(id)?.hasMeter ?? false)) ids.add(id);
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
    if (arrangement != null) _checkPath(arrangement);
    final folder = arrangement == null || _folder == null ? null : arrangement.folder(_folder!);
    final pages = arrangement?.pagesOf(_folder) ?? const <ArrangementPage>[];
    if (pages.isNotEmpty && _page >= pages.length) _page = pages.length - 1;
    _watchMeters(client, library, arrangement);

    if (_editing && library != null && arrangement != null) {
      return DeckEditor(
        initial: arrangement,
        library: library,
        initialPath: _path,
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
              key: ValueKey(_folder),
              controller: _pages,
              itemCount: pages.length,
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
                        child: pages[i].widgets.isEmpty
                            ? Center(
                                child: Padding(
                                  padding: const EdgeInsets.all(32),
                                  child: Text(
                                    library.controls.isEmpty
                                        ? 'No controls yet. Add some in Relay Deck on your PC.'
                                        : folder != null
                                        ? 'This folder is empty. Long-press here to add widgets.'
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
                        page: pages[i],
                        arrangement: arrangement,
                        library: library,
                        onOpenFolder: _openFolder,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          if (pages.length > 1)
            PageDots(
              count: pages.length,
              current: _page,
              onTap: (i) => _pages.animateToPage(i, duration: const Duration(milliseconds: 250), curve: Curves.easeOut),
            ),
        ],
      );
    }
    final canEdit = online && library != null && arrangement != null;
    final back = folder == null
        ? null
        : IconButton(tooltip: 'Back', icon: const Icon(Icons.arrow_back), onPressed: _closeFolder);
    final scaffold = Scaffold(
      appBar: hideTopBar
          ? null
          : AppBar(
              toolbarHeight: 48,
              leading: back,
              automaticallyImplyLeading: false,
              title: Text(folder?.name ?? client.server?.serverName ?? 'Relay Deck', style: const TextStyle(fontSize: 18)),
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
                  if (folder != null)
                    Positioned(
                      top: 4,
                      left: 4,
                      child: Material(
                        color: Theme.of(context).colorScheme.surfaceContainerHighest.withValues(alpha: 0.6),
                        shape: const StadiumBorder(),
                        child: InkWell(
                          customBorder: const StadiumBorder(),
                          onTap: _closeFolder,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(Icons.arrow_back, size: 18),
                                const SizedBox(width: 6),
                                Text(folder.name, style: Theme.of(context).textTheme.labelLarge),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              )
            : body,
      ),
    );
    // The system back gesture leaves a folder before it leaves the app.
    return PopScope(
      canPop: folder == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _closeFolder();
      },
      child: scaffold,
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
