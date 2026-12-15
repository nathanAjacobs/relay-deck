/// Where one phone has placed controls: pages of a snap grid, and folders
/// that open pages of their own. Mirrors
/// `core/crates/relay-model/src/arrangement.rs`, plus the editing helpers the
/// phone uses. Every helper returns a new value; nothing is mutated.
library;

import 'ids.dart';
import 'library.dart';

const int minCols = 2;
const int maxCols = 8;
const int minRows = 2;
const int maxRows = 12;
const int maxPages = 10;
const int defaultCols = 4;
const int defaultRows = 6;
const int maxFolders = 50;

/// A control or a folder placed on a page: exactly one of [controlId] and
/// [folderId] is set.
class PlacedWidget {
  const PlacedWidget({
    required this.id,
    this.controlId,
    this.folderId,
    required this.col,
    required this.row,
    required this.width,
    required this.height,
  });

  final String id;
  final String? controlId;
  final String? folderId;
  final int col;
  final int row;
  final int width;
  final int height;

  factory PlacedWidget.fromJson(Map<String, dynamic> j) => PlacedWidget(
    id: j['id'] as String,
    controlId: j['controlId'] as String?,
    folderId: j['folderId'] as String?,
    col: j['col'] as int,
    row: j['row'] as int,
    width: j['width'] as int,
    height: j['height'] as int,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'controlId': ?controlId,
    'folderId': ?folderId,
    'col': col,
    'row': row,
    'width': width,
    'height': height,
  };

  PlacedWidget copyWith({int? col, int? row, int? width, int? height}) => PlacedWidget(
    id: id,
    controlId: controlId,
    folderId: folderId,
    col: col ?? this.col,
    row: row ?? this.row,
    width: width ?? this.width,
    height: height ?? this.height,
  );

  bool overlaps(PlacedWidget o) =>
      col < o.col + o.width && o.col < col + width && row < o.row + o.height && o.row < row + height;
}

class ArrangementPage {
  const ArrangementPage({this.widgets = const []});
  final List<PlacedWidget> widgets;

  factory ArrangementPage.fromJson(Map<String, dynamic> j) =>
      ArrangementPage(widgets: [for (final w in j['widgets'] as List) PlacedWidget.fromJson(w as Map<String, dynamic>)]);

  Map<String, dynamic> toJson() => {'widgets': [for (final w in widgets) w.toJson()]};
}

/// A widget that opens pages of its own, like a folder on a home screen.
class DeckFolder {
  const DeckFolder({required this.id, required this.name, required this.color, required this.pages});

  final String id;
  final String name;

  /// `#RRGGBB`.
  final String color;
  final List<ArrangementPage> pages;

  factory DeckFolder.fromJson(Map<String, dynamic> j) => DeckFolder(
    id: j['id'] as String,
    name: j['name'] as String,
    color: j['color'] as String,
    pages: [for (final p in j['pages'] as List) ArrangementPage.fromJson(p as Map<String, dynamic>)],
  );

  Map<String, dynamic> toJson() => {'id': id, 'name': name, 'color': color, 'pages': [for (final p in pages) p.toJson()]};

  DeckFolder copyWith({String? name, String? color, List<ArrangementPage>? pages}) =>
      DeckFolder(id: id, name: name ?? this.name, color: color ?? this.color, pages: pages ?? this.pages);

  /// The color as an ARGB int (opaque).
  int get argb => 0xFF000000 | (int.tryParse(color.substring(1), radix: 16) ?? 0x808080);

  /// How many widgets its pages hold.
  int get widgetCount => pages.fold(0, (n, p) => n + p.widgets.length);
}

class Arrangement {
  const Arrangement({
    required this.version,
    required this.cols,
    required this.rows,
    required this.pages,
    this.folders = const [],
  });

  /// Assigned by the core; increases on every save.
  final int version;
  final int cols;
  final int rows;
  final List<ArrangementPage> pages;

  /// Each placed by exactly one widget, on [pages] or in another folder.
  final List<DeckFolder> folders;

  factory Arrangement.fromJson(Map<String, dynamic> j) => Arrangement(
    version: j['version'] as int,
    cols: j['cols'] as int,
    rows: j['rows'] as int,
    pages: [for (final p in j['pages'] as List) ArrangementPage.fromJson(p as Map<String, dynamic>)],
    folders: [for (final f in j['folders'] as List? ?? const []) DeckFolder.fromJson(f as Map<String, dynamic>)],
  );

  Map<String, dynamic> toJson() => {
    'version': version,
    'cols': cols,
    'rows': rows,
    'pages': [for (final p in pages) p.toJson()],
    if (folders.isNotEmpty) 'folders': [for (final f in folders) f.toJson()],
  };

  Arrangement copyWith({int? version, int? cols, int? rows, List<ArrangementPage>? pages, List<DeckFolder>? folders}) =>
      Arrangement(
        version: version ?? this.version,
        cols: cols ?? this.cols,
        rows: rows ?? this.rows,
        pages: pages ?? this.pages,
        folders: folders ?? this.folders,
      );

  // ------------------------------------------------------------ folders

  DeckFolder? folder(String id) {
    for (final f in folders) {
      if (f.id == id) return f;
    }
    return null;
  }

  /// The pages of [folderId], or the deck's when it is null. Empty for a
  /// folder that does not exist.
  List<ArrangementPage> pagesOf(String? folderId) => folderId == null ? pages : folder(folderId)?.pages ?? const [];

  /// This arrangement seen from inside [folderId] (the deck when null): its
  /// pages are the folder's, so the page helpers below act on them. Write
  /// the result back with [withPages].
  Arrangement view(String? folderId) => folderId == null ? this : copyWith(pages: pagesOf(folderId));

  /// Puts [newPages] in place of the pages of [folderId] (the deck's when
  /// null), and drops folders no widget opens any more.
  Arrangement withPages(String? folderId, List<ArrangementPage> newPages) {
    final next = folderId == null
        ? copyWith(pages: newPages)
        : copyWith(folders: [for (final f in folders) f.id == folderId ? f.copyWith(pages: newPages) : f]);
    return next._pruned();
  }

  /// Ids of the folders inside [folderId], at any depth, and the folder itself.
  Set<String> _subtree(String folderId) {
    final out = <String>{};
    final todo = [folderId];
    while (todo.isNotEmpty) {
      final id = todo.removeLast();
      if (!out.add(id)) continue;
      for (final p in pagesOf(id)) {
        for (final w in p.widgets) {
          if (w.folderId case final f?) todo.add(f);
        }
      }
    }
    return out;
  }

  /// Without the folders that cannot be reached from the deck.
  Arrangement _pruned() {
    final reachable = <String>{};
    for (final p in pages) {
      for (final w in p.widgets) {
        if (w.folderId case final f?) reachable.addAll(_subtree(f));
      }
    }
    if (reachable.length == folders.length) return this;
    return copyWith(folders: [for (final f in folders) if (reachable.contains(f.id)) f]);
  }

  /// Adds an empty folder, opened by a 1x1 widget in [inFolder] (the deck
  /// when null) at the first free spot from [startPage]. Returns the new
  /// arrangement, the page the widget landed on and the folder's id, or null
  /// when there is no room.
  (Arrangement, int, String)? addFolder({required String name, required String color, String? inFolder, int startPage = 0}) {
    if (folders.length >= maxFolders) return null;
    final id = newUuid();
    final placed = view(inFolder)._placeSized(1, 1, (col, row, w, h) =>
        PlacedWidget(id: newUuid(), folderId: id, col: col, row: row, width: w, height: h), startPage: startPage);
    if (placed == null) return null;
    final folder = DeckFolder(id: id, name: name, color: color, pages: const [ArrangementPage()]);
    final withFolder = copyWith(folders: [...folders, folder]);
    return (withFolder.withPages(inFolder, placed.$1.pages), placed.$2, id);
  }

  Arrangement updateFolder(String id, {String? name, String? color}) =>
      copyWith(folders: [for (final f in folders) f.id == id ? f.copyWith(name: name, color: color) : f]);

  /// Whether the widget [w] may move into [folderId]: not a folder into itself or one inside it.
  bool canMoveInto(PlacedWidget w, String? folderId) =>
      folderId == null || w.folderId == null || !_subtree(w.folderId!).contains(folderId);

  /// Moves widget [w] from [fromFolder] into [toFolder] (null for the deck),
  /// at the first free spot of its pages, on a new page if needed. Returns
  /// the arrangement and the page it landed on, or null when it cannot.
  (Arrangement, int)? moveWidget(PlacedWidget w, {String? fromFolder, String? toFolder}) {
    if (fromFolder == toFolder || !canMoveInto(w, toFolder)) return null;
    if (toFolder != null && folder(toFolder) == null) return null;
    final target = view(toFolder)._placeSized(w.width, w.height, (col, row, _, _) => w.copyWith(col: col, row: row));
    if (target == null) return null;
    // Remove first, so the widget is never placed twice; pruning could not
    // drop the folder it moves, as it is placed again right after.
    final removed = view(fromFolder).remove(w.id).pages;
    final a = copyWith(
      pages: fromFolder == null ? removed : toFolder == null ? target.$1.pages : pages,
      folders: [
        for (final f in folders)
          f.id == fromFolder
              ? f.copyWith(pages: removed)
              : f.id == toFolder
              ? f.copyWith(pages: target.$1.pages)
              : f,
      ],
    );
    return (a._pruned(), target.$2);
  }

  // ------------------------------------------------------------ pages

  /// The page holding widget [id], or -1.
  int pageOf(String id) => pages.indexWhere((p) => p.widgets.any((w) => w.id == id));

  PlacedWidget? widget(String id) {
    for (final p in pages) {
      for (final w in p.widgets) {
        if (w.id == id) return w;
      }
    }
    return null;
  }

  /// Whether [w] lies inside the grid and overlaps nothing on [page] except itself.
  bool fits(int page, PlacedWidget w) =>
      w.col >= 0 &&
      w.row >= 0 &&
      w.width >= 1 &&
      w.height >= 1 &&
      w.col + w.width <= cols &&
      w.row + w.height <= rows &&
      pages[page].widgets.every((o) => o.id == w.id || !o.overlaps(w));

  /// The top-left (col, row) of the first free [width] x [height] area on [page], row by row.
  (int, int)? firstFree(int page, int width, int height) {
    for (var row = 0; row + height <= rows; row++) {
      for (var col = 0; col + width <= cols; col++) {
        final probe = PlacedWidget(id: '', controlId: '', col: col, row: row, width: width, height: height);
        if (fits(page, probe)) return (col, row);
      }
    }
    return null;
  }

  List<ArrangementPage> _replacePage(int page, List<PlacedWidget> widgets) =>
      [for (final (i, p) in pages.indexed) i == page ? ArrangementPage(widgets: widgets) : p];

  /// Adds [control] at its default size at the first free spot, trying
  /// [startPage] first, then later pages, then a new page. Returns the new
  /// arrangement and the page it landed on, or null when there is no room.
  (Arrangement, int)? place(DeckControl control, {int startPage = 0}) {
    final (dw, dh) = control.kind.defaultSize;
    return _placeSized(dw, dh, (col, row, w, h) =>
        PlacedWidget(id: newUuid(), controlId: control.id, col: col, row: row, width: w, height: h), startPage: startPage);
  }

  (Arrangement, int)? _placeSized(
    int width,
    int height,
    PlacedWidget Function(int col, int row, int width, int height) make, {
    int startPage = 0,
  }) {
    final (w, h) = (width.clamp(1, cols), height.clamp(1, rows));
    final order = [for (var i = 0; i < pages.length; i++) (startPage + i) % pages.length];
    for (final page in order) {
      final spot = firstFree(page, w, h);
      if (spot == null) continue;
      return (copyWith(pages: _replacePage(page, [...pages[page].widgets, make(spot.$1, spot.$2, w, h)])), page);
    }
    if (pages.length >= maxPages) return null;
    return (copyWith(pages: [...pages, ArrangementPage(widgets: [make(0, 0, w, h)])]), pages.length);
  }

  /// Moves or resizes a widget on its page, or onto [toPage]. Returns null if it would not fit.
  Arrangement? update(PlacedWidget w, {int? toPage}) {
    final from = pageOf(w.id);
    if (from < 0) return null;
    final to = toPage ?? from;
    if (to < 0 || to >= pages.length || !fits(to, w)) return null;
    final without = [
      for (final (i, p) in pages.indexed)
        ArrangementPage(widgets: [for (final o in p.widgets) if (o.id != w.id || i != from) o]),
    ];
    return copyWith(
      pages: [
        for (final (i, p) in without.indexed) i == to ? ArrangementPage(widgets: [...p.widgets, w]) : p,
      ],
    );
  }

  Arrangement remove(String widgetId) => copyWith(
    pages: [for (final p in pages) ArrangementPage(widgets: [for (final w in p.widgets) if (w.id != widgetId) w])],
  );

  Arrangement? addPage() => pages.length >= maxPages ? null : copyWith(pages: [...pages, const ArrangementPage()]);

  /// Removes a page and its widgets. The last page cannot be removed.
  Arrangement? removePage(int page) =>
      pages.length <= 1 ? null : copyWith(pages: [for (final (i, p) in pages.indexed) if (i != page) p]);

  /// Drops widgets whose control is not in [ids], on the deck and in folders.
  Arrangement retainControls(Set<String> ids) {
    List<ArrangementPage> keep(List<ArrangementPage> pages) => [
      for (final p in pages)
        ArrangementPage(widgets: [for (final w in p.widgets) if (w.controlId == null || ids.contains(w.controlId)) w]),
    ];
    return copyWith(pages: keep(pages), folders: [for (final f in folders) f.copyWith(pages: keep(f.pages))]);
  }

  /// Changes the grid size, of the deck and of every folder. Widgets keep
  /// their spot where they still fit (shrunk if needed); the others move to
  /// the first free spot, on a new page if necessary. Widgets that find no
  /// room at all are dropped, and with them any folder they opened.
  Arrangement resized(int newCols, int newRows) {
    final c = newCols.clamp(minCols, maxCols);
    final r = newRows.clamp(minRows, maxRows);
    return copyWith(
      cols: c,
      rows: r,
      pages: _resizePages(pages, c, r),
      folders: [for (final f in folders) f.copyWith(pages: _resizePages(f.pages, c, r))],
    )._pruned();
  }

  static List<ArrangementPage> _resizePages(List<ArrangementPage> pages, int c, int r) {
    var out = Arrangement(version: 0, cols: c, rows: r, pages: [for (final _ in pages) const ArrangementPage()]);
    final homeless = <(int, PlacedWidget)>[];
    for (final (i, p) in pages.indexed) {
      for (final w in p.widgets) {
        final shrunk = w.copyWith(width: w.width.clamp(1, c), height: w.height.clamp(1, r));
        final kept = out.fits(i, shrunk)
            ? ArrangementPage(widgets: [...out.pages[i].widgets, shrunk])
            : null;
        if (kept != null) {
          out = out.copyWith(pages: out._replacePage(i, kept.widgets));
        } else {
          homeless.add((i, shrunk));
        }
      }
    }
    for (final (page, w) in homeless) {
      var placed = false;
      for (var i = page; i < out.pages.length && !placed; i++) {
        final spot = out.firstFree(i, w.width, w.height);
        if (spot != null) {
          out = out.copyWith(pages: out._replacePage(i, [...out.pages[i].widgets, w.copyWith(col: spot.$1, row: spot.$2)]));
          placed = true;
        }
      }
      if (!placed && out.pages.length < maxPages) {
        out = out.copyWith(pages: [...out.pages, ArrangementPage(widgets: [w.copyWith(col: 0, row: 0)])]);
      }
    }
    return out.pages;
  }
}
