import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:relay_protocol/relay_protocol.dart';

import 'control_tiles.dart';
import 'deck_grid.dart';

IconData controlIcon(ControlKind kind) => switch (kind) {
  ButtonKind(action: LaunchAction()) => Icons.launch,
  ButtonKind(action: FocusAction()) => Icons.flip_to_front,
  ButtonKind() => Icons.smart_button,
  VmGainKind() => Icons.tune,
  VmMuteKind() => Icons.volume_off,
  VmMeterKind() => Icons.graphic_eq,
  ObsSceneKind() => Icons.videocam_outlined,
  ObsRecordKind() => Icons.fiber_manual_record,
  ObsStreamKind() => Icons.sensors,
  ObsMuteKind() => Icons.mic_off,
  ObsVisibilityKind() => Icons.visibility_outlined,
  MacroKind() => Icons.playlist_play,
};

/// Colors offered for folders.
const folderColors = ['#F59E0B', '#3B82F6', '#22C55E', '#EF4444', '#8B5CF6', '#EC4899', '#14B8A6', '#6B7280'];

typedef FolderPath = List<({String folder, int page})>;

/// Edit mode, like rearranging an Android home screen: drag a widget to move
/// it, drag its corner handle to resize it, tap it for more, add widgets
/// from the drawer, and make folders. Nothing reaches the PC until Done.
class DeckEditor extends StatefulWidget {
  const DeckEditor({
    super.key,
    required this.initial,
    required this.library,
    this.initialPath = const [],
    required this.initialPage,
    required this.onSave,
    required this.onClose,
  });
  final Arrangement initial;
  final ControlLibrary library;

  /// The folders open when edit mode starts, outermost first.
  final FolderPath initialPath;
  final int initialPage;
  final Future<void> Function(Arrangement) onSave;

  /// Leaves edit mode, in the folders of [path], on [page].
  final void Function(FolderPath path, int page) onClose;

  @override
  State<DeckEditor> createState() => _DeckEditorState();
}

class _DeckEditorState extends State<DeckEditor> {
  late Arrangement _draft = widget.initial.retainControls({for (final c in widget.library.controls) c.id});
  late FolderPath _path = [
    for (final p in widget.initialPath)
      if (_draft.folder(p.folder) != null) p,
  ];
  late int _page = widget.initialPage.clamp(0, _view.pages.length - 1);
  late var _pages = PageController(initialPage: _page);
  var _saving = false;

  /// The folder being edited; null for the deck.
  String? get _folder => _path.lastOrNull?.folder;

  /// The pages being edited, as an arrangement of their own.
  Arrangement get _view => _draft.view(_folder);

  bool get _changed => jsonEncode(_draft.toJson()) != jsonEncode(widget.initial.toJson());

  @override
  void dispose() {
    _pages.dispose();
    super.dispose();
  }

  /// Replaces the whole arrangement.
  void _setAll(Arrangement a, {int? page}) {
    setState(() {
      _draft = a;
      _page = (page ?? _page).clamp(0, _view.pages.length - 1);
    });
    if (_pages.hasClients && _pages.page?.round() != _page) {
      _pages.animateToPage(_page, duration: const Duration(milliseconds: 250), curve: Curves.easeOut);
    }
  }

  /// Replaces the pages being edited with those of [view].
  void _set(Arrangement view, {int? page}) => _setAll(_draft.withPages(_folder, view.pages), page: page);

  void _goTo(int page) => _setAll(_draft, page: page);

  /// Shows other pages: those of a folder, or of the folder or deck around it.
  void _navigate(FolderPath path, int page) {
    // The page view keeps the old controller until it rebuilds.
    final old = _pages;
    WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
    setState(() {
      _path = path;
      _page = page;
      _pages = PageController(initialPage: page);
    });
  }

  void _openFolder(String id) => _navigate([..._path, (folder: id, page: _page)], 0);

  void _up() => _navigate(_path.sublist(0, _path.length - 1), _path.last.page);

  void _toast(String text) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text), duration: const Duration(seconds: 2)));
  }

  Future<void> _done() async {
    if (!_changed) return widget.onClose(_path, _page);
    setState(() => _saving = true);
    try {
      await widget.onSave(_draft);
      if (mounted) widget.onClose(_path, _page);
    } catch (e) {
      if (mounted) _toast('Could not save: $e');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _cancel() async {
    if (_changed) {
      final discard = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Discard changes?'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Keep editing')),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Discard')),
          ],
        ),
      );
      if (discard != true) return;
    }
    widget.onClose(widget.initialPath, widget.initialPage);
  }

  Future<void> _deletePage() async {
    if (_view.pages[_page].widgets.isNotEmpty) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text('Delete page ${_page + 1}?'),
          content: const Text('Its widgets, and the folders on it, are removed from this phone. The controls stay on the PC.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Delete')),
          ],
        ),
      );
      if (ok != true) return;
    }
    final next = _view.removePage(_page);
    if (next != null) _set(next, page: _page > 0 ? _page - 1 : 0);
  }

  void _addPage() {
    final next = _view.addPage();
    if (next == null) return _toast('There can be at most $maxPages pages');
    _set(next, page: next.pages.length - 1);
  }

  Future<void> _openDrawer() async {
    final control = await showModalBottomSheet<DeckControl>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (context) => WidgetDrawer(library: widget.library, arrangement: _draft),
    );
    if (control == null || !mounted) return;
    final placed = _view.place(control, startPage: _page);
    if (placed == null) return _toast('No room left: every page is full');
    HapticFeedback.lightImpact();
    _set(placed.$1, page: placed.$2);
    if (placed.$2 != _page) _toast('Added on page ${placed.$2 + 1}');
  }

  Future<void> _newFolder() async {
    final picked = await showDialog<(String, String)>(
      context: context,
      builder: (context) => FolderDialog(
        title: 'New folder',
        name: 'Folder',
        color: folderColors[_draft.folders.length % folderColors.length],
      ),
    );
    if (picked == null || !mounted) return;
    if (_draft.folders.length >= maxFolders) return _toast('There can be at most $maxFolders folders');
    final added = _draft.addFolder(name: picked.$1, color: picked.$2, inFolder: _folder, startPage: _page);
    if (added == null) return _toast('No room left: every page is full');
    HapticFeedback.lightImpact();
    _setAll(added.$1, page: added.$2);
  }

  Future<void> _editFolder(DeckFolder folder) async {
    final picked = await showDialog<(String, String)>(
      context: context,
      builder: (context) => FolderDialog(title: 'Edit folder', name: folder.name, color: folder.color),
    );
    if (picked == null || !mounted) return;
    _setAll(_draft.updateFolder(folder.id, name: picked.$1, color: picked.$2));
  }

  Future<void> _gridSize() async {
    final base = _draft;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (context) => _GridSizeSheet(
        cols: base.cols,
        rows: base.rows,
        onChanged: (c, r) => _setAll(base.resized(c, r)),
      ),
    );
  }

  /// The folders a widget can move into from here: those on the pages in
  /// view, and the folder or deck around them.
  List<(String?, String)> _moveTargets(PlacedWidget w) => [
    if (_path.isNotEmpty)
      switch (_path.length) {
        1 => (null, 'Move out of this folder'),
        _ => (_path[_path.length - 2].folder, 'Move out to ${_draft.folder(_path[_path.length - 2].folder)?.name ?? 'the folder'}'),
      },
    for (final p in _view.pages)
      for (final o in p.widgets)
        if (o.folderId case final f? when f != w.folderId && _draft.canMoveInto(w, f))
          (f, 'Move into ${_draft.folder(f)?.name ?? 'folder'}'),
  ];

  Future<void> _widgetOptions(PlacedWidget w) async {
    final folder = w.folderId == null ? null : _draft.folder(w.folderId!);
    final control = w.controlId == null ? null : widget.library.control(w.controlId!);
    final targets = _moveTargets(w);
    // Choices: page index; -1 remove; -2 open; -3 edit folder; -100 - i: move target i.
    final choice = await showModalBottomSheet<int>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                title: Text(folder?.name ?? control?.label ?? 'Widget', style: Theme.of(context).textTheme.titleMedium),
                subtitle: Text(
                  folder != null
                      ? 'Folder · ${folder.widgetCount} ${folder.widgetCount == 1 ? 'widget' : 'widgets'} · ${w.width}×${w.height}'
                      : '${control?.kind.describe() ?? ''} · ${w.width}×${w.height}',
                ),
              ),
              if (folder != null) ...[
                ListTile(
                  leading: const Icon(Icons.folder_open),
                  title: const Text('Open folder'),
                  onTap: () => Navigator.pop(context, -2),
                ),
                ListTile(
                  leading: const Icon(Icons.drive_file_rename_outline),
                  title: const Text('Rename or recolor'),
                  onTap: () => Navigator.pop(context, -3),
                ),
              ],
              for (var i = 0; i < _view.pages.length; i++)
                if (i != _page)
                  ListTile(
                    leading: const Icon(Icons.drive_file_move_outline),
                    title: Text('Move to page ${i + 1}'),
                    onTap: () => Navigator.pop(context, i),
                  ),
              if (_view.pages.length < maxPages)
                ListTile(
                  leading: const Icon(Icons.add_to_photos_outlined),
                  title: const Text('Move to a new page'),
                  onTap: () => Navigator.pop(context, _view.pages.length),
                ),
              for (final (i, t) in targets.indexed)
                ListTile(
                  leading: Icon(t.$1 == null || _path.isNotEmpty && i == 0 ? Icons.drive_folder_upload : Icons.folder_outlined),
                  title: Text(t.$2),
                  onTap: () => Navigator.pop(context, -100 - i),
                ),
              ListTile(
                leading: Icon(Icons.delete_outline, color: Theme.of(context).colorScheme.error),
                title: Text(folder == null ? 'Remove from this phone' : 'Remove folder and its widgets'),
                onTap: () => Navigator.pop(context, -1),
              ),
            ],
          ),
        ),
      ),
    );
    if (choice == null || !mounted) return;
    if (choice == -2) return _openFolder(folder!.id);
    if (choice == -3) return _editFolder(folder!);
    if (choice <= -100) {
      final target = targets[-100 - choice].$1;
      final moved = _draft.moveWidget(w, fromFolder: _folder, toFolder: target);
      if (moved == null) return _toast('No room for it there');
      HapticFeedback.lightImpact();
      _setAll(moved.$1);
      return _toast(target == null ? 'Moved to the deck' : 'Moved into ${_draft.folder(target)?.name ?? 'the folder'}');
    }
    if (choice == -1) {
      if (folder != null && folder.widgetCount > 0) {
        final ok = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text('Remove ${folder.name}?'),
            content: const Text('Its widgets are removed from this phone too. The controls stay on the PC.'),
            actions: [
              TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
              FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Remove')),
            ],
          ),
        );
        if (ok != true || !mounted) return;
      }
      return _set(_view.remove(w.id));
    }
    var a = _view;
    if (choice == a.pages.length) a = a.addPage()!;
    final spot = a.firstFree(choice, w.width, w.height);
    final moved = spot == null ? null : a.update(w.copyWith(col: spot.$1, row: spot.$2), toPage: choice);
    if (moved == null) return _toast('No room for it on page ${choice + 1}');
    _set(moved, page: choice);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final view = _view;
    final folder = _folder == null ? null : _draft.folder(_folder!);
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_path.isNotEmpty) return _up();
        _cancel();
      },
      child: Scaffold(
        appBar: AppBar(
          toolbarHeight: 48,
          leading: IconButton(tooltip: 'Cancel', icon: const Icon(Icons.close), onPressed: _saving ? null : _cancel),
          title: const Text('Edit widgets', style: TextStyle(fontSize: 18)),
          actions: [
            IconButton(tooltip: 'Grid size', icon: const Icon(Icons.grid_on), onPressed: _gridSize),
            IconButton(tooltip: 'Add page', icon: const Icon(Icons.add_to_photos_outlined), onPressed: _addPage),
            IconButton(
              tooltip: 'Delete page',
              icon: const Icon(Icons.delete_sweep_outlined),
              onPressed: view.pages.length > 1 ? _deletePage : null,
            ),
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: FilledButton(
                onPressed: _saving ? null : _done,
                child: _saving
                    ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Text('Done'),
              ),
            ),
          ],
        ),
        body: SafeArea(
          child: Column(
            children: [
              if (folder != null)
                Material(
                  color: Color(folder.argb).withValues(alpha: 0.18),
                  child: Row(
                    children: [
                      IconButton(tooltip: 'Back', icon: const Icon(Icons.arrow_back), onPressed: _up),
                      const Icon(Icons.folder_open, size: 20),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          folder.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                      ),
                      IconButton(
                        tooltip: 'Rename or recolor folder',
                        icon: const Icon(Icons.drive_file_rename_outline),
                        onPressed: () => _editFolder(folder),
                      ),
                    ],
                  ),
                ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.all(8),
                  child: PageView.builder(
                    key: ValueKey(_folder),
                    controller: _pages,
                    // Widgets are dragged in edit mode; pages change with the bar below.
                    physics: const NeverScrollableScrollPhysics(),
                    itemCount: view.pages.length,
                    itemBuilder: (context, i) => EditablePage(
                      arrangement: view,
                      page: i,
                      library: widget.library,
                      onChanged: _set,
                      onTapWidget: _widgetOptions,
                    ),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 0, 12, 8),
                child: Row(
                  children: [
                    IconButton(
                      tooltip: 'Previous page',
                      icon: const Icon(Icons.chevron_left),
                      onPressed: _page > 0 ? () => _goTo(_page - 1) : null,
                    ),
                    Flexible(
                      child: Text(
                        'Page ${_page + 1} of ${view.pages.length}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: scheme.onSurfaceVariant),
                      ),
                    ),
                    IconButton(
                      tooltip: 'Next page',
                      icon: const Icon(Icons.chevron_right),
                      onPressed: _page < view.pages.length - 1 ? () => _goTo(_page + 1) : null,
                    ),
                    const Spacer(),
                    IconButton.filledTonal(
                      tooltip: 'New folder',
                      icon: const Icon(Icons.create_new_folder_outlined),
                      onPressed: _newFolder,
                    ),
                    const SizedBox(width: 8),
                    FilledButton.tonalIcon(
                      onPressed: widget.library.controls.isEmpty ? null : _openDrawer,
                      icon: const Icon(Icons.add),
                      label: const Text('Add widget'),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Names a folder and picks its color. Pops `(name, color)`.
class FolderDialog extends StatefulWidget {
  const FolderDialog({super.key, required this.title, required this.name, required this.color});
  final String title;
  final String name;
  final String color;

  @override
  State<FolderDialog> createState() => _FolderDialogState();
}

class _FolderDialogState extends State<FolderDialog> {
  late final _name = TextEditingController(text: widget.name)
    ..selection = TextSelection(baseOffset: 0, extentOffset: widget.name.length);
  late var _color = widget.color;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _ok() => Navigator.pop(context, (_name.text.trim(), _color));

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Text(widget.title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _name,
            autofocus: true,
            maxLength: maxLabelChars,
            decoration: const InputDecoration(labelText: 'Name'),
            onSubmitted: (_) => _ok(),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final c in folderColors)
                Semantics(
                  label: 'Color $c',
                  selected: c == _color,
                  child: InkWell(
                    customBorder: const CircleBorder(),
                    onTap: () => setState(() => _color = c),
                    child: Container(
                      width: 32,
                      height: 32,
                      decoration: BoxDecoration(
                        color: Color(0xFF000000 | int.parse(c.substring(1), radix: 16)),
                        shape: BoxShape.circle,
                        border: c == _color ? Border.all(color: scheme.onSurface, width: 3) : null,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(onPressed: _ok, child: const Text('OK')),
      ],
    );
  }
}

/// One page in edit mode: the grid, its widgets, and the one being dragged.
class EditablePage extends StatefulWidget {
  const EditablePage({
    super.key,
    required this.arrangement,
    required this.page,
    required this.library,
    required this.onChanged,
    required this.onTapWidget,
  });
  final Arrangement arrangement;
  final int page;
  final ControlLibrary library;
  final ValueChanged<Arrangement> onChanged;
  final ValueChanged<PlacedWidget> onTapWidget;

  @override
  State<EditablePage> createState() => _EditablePageState();
}

class _EditablePageState extends State<EditablePage> {
  String? _active;
  var _resizing = false;
  var _drag = Offset.zero;

  Arrangement get _a => widget.arrangement;

  /// Where the active widget would land if released now.
  PlacedWidget _target(PlacedWidget w, GridGeometry g) {
    if (_resizing) {
      return w.copyWith(
        width: (w.width + _drag.dx / g.stepX).round().clamp(1, _a.cols - w.col),
        height: (w.height + _drag.dy / g.stepY).round().clamp(1, _a.rows - w.row),
      );
    }
    return w.copyWith(
      col: (w.col + _drag.dx / g.stepX).round().clamp(0, _a.cols - w.width),
      row: (w.row + _drag.dy / g.stepY).round().clamp(0, _a.rows - w.height),
    );
  }

  void _begin(PlacedWidget w, {required bool resize}) {
    HapticFeedback.selectionClick();
    setState(() {
      _active = w.id;
      _resizing = resize;
      _drag = Offset.zero;
    });
  }

  void _commit(PlacedWidget w, GridGeometry g) {
    final next = _a.update(_target(w, g));
    setState(() => _active = null);
    if (next == null) {
      HapticFeedback.heavyImpact();
    } else {
      widget.onChanged(next);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final page = _a.pages[widget.page];
    return LayoutBuilder(
      builder: (context, box) {
        final g = GridGeometry(box.biggest, _a.cols, _a.rows);
        final active = _active == null ? null : _a.widget(_active!);
        final target = active == null ? null : _target(active, g);
        final fits = target != null && _a.fits(widget.page, target);
        return Stack(
          children: [
            for (var r = 0; r < _a.rows; r++)
              for (var c = 0; c < _a.cols; c++)
                Positioned.fromRect(
                  rect: g.rect(c, r, 1, 1),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHigh.withValues(alpha: 0.35),
                      border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.5)),
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                ),
            if (page.widgets.isEmpty)
              Positioned.fill(
                child: Center(
                  child: Text('Empty page. Tap "Add widget".', style: TextStyle(color: scheme.onSurfaceVariant)),
                ),
              ),
            if (target != null)
              Positioned.fromRect(
                rect: g.widgetRect(target),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: (fits ? scheme.primary : scheme.error).withValues(alpha: 0.25),
                    border: Border.all(color: fits ? scheme.primary : scheme.error, width: 2),
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
              ),
            for (final w in page.widgets) _buildWidget(w, g, scheme),
          ],
        );
      },
    );
  }

  Widget _buildWidget(PlacedWidget w, GridGeometry g, ColorScheme scheme) {
    final control = w.controlId == null ? null : widget.library.control(w.controlId!);
    final folder = w.folderId == null ? null : _a.folder(w.folderId!);
    final isActive = w.id == _active;
    var rect = g.widgetRect(w);
    if (isActive && !_resizing) rect = rect.shift(_drag);
    if (isActive && _resizing) {
      rect = Rect.fromLTWH(
        rect.left,
        rect.top,
        (rect.width + _drag.dx).clamp(g.cellW, double.infinity),
        (rect.height + _drag.dy).clamp(g.cellH, double.infinity),
      );
    }
    return Positioned.fromRect(
      key: ValueKey(w.id),
      rect: rect,
      child: GestureDetector(
        // The tile itself ignores touches in edit mode; this detector takes them.
        behavior: HitTestBehavior.opaque,
        onTap: () => widget.onTapWidget(w),
        onPanStart: (_) => _begin(w, resize: false),
        onPanUpdate: (d) => setState(() => _drag += d.delta),
        onPanEnd: (_) => _commit(w, g),
        onPanCancel: () => setState(() => _active = null),
        child: AnimatedScale(
          scale: isActive && !_resizing ? 1.05 : 1,
          duration: const Duration(milliseconds: 100),
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (control != null) ControlTile(control: control, interactive: false),
              if (folder != null) IgnorePointer(child: FolderTile(folder: folder)),
              IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    border: Border.all(color: scheme.primary.withValues(alpha: isActive ? 1 : 0.6), width: 2),
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
              ),
              Positioned(
                right: 0,
                bottom: 0,
                child: Semantics(
                  label: 'Resize',
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onPanStart: (_) => _begin(w, resize: true),
                    onPanUpdate: (d) => setState(() => _drag += d.delta),
                    onPanEnd: (_) => _commit(w, g),
                    onPanCancel: () => setState(() => _active = null),
                    child: Padding(
                      padding: const EdgeInsets.all(4),
                      child: Container(
                        width: 22,
                        height: 22,
                        decoration: BoxDecoration(color: scheme.primary, shape: BoxShape.circle),
                        child: Icon(Icons.open_in_full, size: 13, color: scheme.onPrimary),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The controls the PC offers, to add to this phone.
class WidgetDrawer extends StatelessWidget {
  const WidgetDrawer({super.key, required this.library, required this.arrangement});
  final ControlLibrary library;
  final Arrangement arrangement;

  @override
  Widget build(BuildContext context) {
    final placed = <String, int>{};
    for (final p in [...arrangement.pages, for (final f in arrangement.folders) ...f.pages]) {
      for (final w in p.widgets) {
        if (w.controlId case final id?) placed[id] = (placed[id] ?? 0) + 1;
      }
    }
    final text = Theme.of(context).textTheme;
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.6,
      maxChildSize: 0.9,
      builder: (context, scroll) => ListView(
        controller: scroll,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text('Widgets', style: text.titleLarge),
          ),
          for (final c in library.controls)
            ListTile(
              leading: Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(color: Color(c.argb), borderRadius: BorderRadius.circular(10)),
                child: Icon(
                  controlIcon(c.kind),
                  color: Color(c.argb).computeLuminance() > 0.5 ? Colors.black87 : Colors.white,
                ),
              ),
              title: Text(c.label.isEmpty ? '(no label)' : c.label),
              subtitle: Text('${c.kind.describe()} · ${c.kind.defaultSize.$1}×${c.kind.defaultSize.$2}'),
              trailing: placed[c.id] == null
                  ? const Icon(Icons.add_circle_outline)
                  : Chip(label: Text(placed[c.id] == 1 ? 'Placed' : 'Placed ×${placed[c.id]}'), visualDensity: VisualDensity.compact),
              onTap: () => Navigator.pop(context, c),
            ),
          const SizedBox(height: 16),
        ],
      ),
    );
  }
}

class _GridSizeSheet extends StatefulWidget {
  const _GridSizeSheet({required this.cols, required this.rows, required this.onChanged});
  final int cols;
  final int rows;
  final void Function(int cols, int rows) onChanged;

  @override
  State<_GridSizeSheet> createState() => _GridSizeSheetState();
}

class _GridSizeSheetState extends State<_GridSizeSheet> {
  late int _cols = widget.cols;
  late int _rows = widget.rows;

  void _set(int cols, int rows) {
    setState(() {
      _cols = cols;
      _rows = rows;
    });
    widget.onChanged(cols, rows);
  }

  @override
  Widget build(BuildContext context) {
    Widget stepper(String label, int value, int min, int max, void Function(int) set) => ListTile(
      title: Text(label),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(tooltip: 'Fewer $label', onPressed: value > min ? () => set(value - 1) : null, icon: const Icon(Icons.remove)),
          SizedBox(width: 28, child: Text('$value', textAlign: TextAlign.center, style: Theme.of(context).textTheme.titleMedium)),
          IconButton(tooltip: 'More $label', onPressed: value < max ? () => set(value + 1) : null, icon: const Icon(Icons.add)),
        ],
      ),
    );
    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text('Grid size', style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 8),
          stepper('columns', _cols, minCols, maxCols, (v) => _set(v, _rows)),
          stepper('rows', _rows, minRows, maxRows, (v) => _set(_cols, v)),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
            child: Text(
              'Widgets that no longer fit move to the next free spot.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
        ],
      ),
    );
  }
}
