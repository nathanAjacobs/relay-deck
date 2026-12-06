/// Where one phone has placed controls: pages of a snap grid. Mirrors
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

class PlacedWidget {
  const PlacedWidget({
    required this.id,
    required this.controlId,
    required this.col,
    required this.row,
    required this.width,
    required this.height,
  });

  final String id;
  final String controlId;
  final int col;
  final int row;
  final int width;
  final int height;

  factory PlacedWidget.fromJson(Map<String, dynamic> j) => PlacedWidget(
    id: j['id'] as String,
    controlId: j['controlId'] as String,
    col: j['col'] as int,
    row: j['row'] as int,
    width: j['width'] as int,
    height: j['height'] as int,
  );

  Map<String, dynamic> toJson() =>
      {'id': id, 'controlId': controlId, 'col': col, 'row': row, 'width': width, 'height': height};

  PlacedWidget copyWith({int? col, int? row, int? width, int? height}) => PlacedWidget(
    id: id,
    controlId: controlId,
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

class Arrangement {
  const Arrangement({required this.version, required this.cols, required this.rows, required this.pages});

  /// Assigned by the core; increases on every save.
  final int version;
  final int cols;
  final int rows;
  final List<ArrangementPage> pages;

  factory Arrangement.fromJson(Map<String, dynamic> j) => Arrangement(
    version: j['version'] as int,
    cols: j['cols'] as int,
    rows: j['rows'] as int,
    pages: [for (final p in j['pages'] as List) ArrangementPage.fromJson(p as Map<String, dynamic>)],
  );

  Map<String, dynamic> toJson() =>
      {'version': version, 'cols': cols, 'rows': rows, 'pages': [for (final p in pages) p.toJson()]};

  Arrangement copyWith({int? version, int? cols, int? rows, List<ArrangementPage>? pages}) => Arrangement(
    version: version ?? this.version,
    cols: cols ?? this.cols,
    rows: rows ?? this.rows,
    pages: pages ?? this.pages,
  );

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
    final (w, h) = (dw.clamp(1, cols), dh.clamp(1, rows));
    final order = [for (var i = 0; i < pages.length; i++) (startPage + i) % pages.length];
    for (final page in order) {
      final spot = firstFree(page, w, h);
      if (spot == null) continue;
      final placed = PlacedWidget(id: newUuid(), controlId: control.id, col: spot.$1, row: spot.$2, width: w, height: h);
      return (copyWith(pages: _replacePage(page, [...pages[page].widgets, placed])), page);
    }
    if (pages.length >= maxPages) return null;
    final placed = PlacedWidget(id: newUuid(), controlId: control.id, col: 0, row: 0, width: w, height: h);
    return (copyWith(pages: [...pages, ArrangementPage(widgets: [placed])]), pages.length);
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

  /// Drops widgets whose control is not in [ids].
  Arrangement retainControls(Set<String> ids) => copyWith(
    pages: [for (final p in pages) ArrangementPage(widgets: [for (final w in p.widgets) if (ids.contains(w.controlId)) w])],
  );

  /// Changes the grid size. Widgets keep their spot where they still fit
  /// (shrunk if needed); the others move to the first free spot, on a new page
  /// if necessary. Widgets that find no room at all are dropped.
  Arrangement resized(int newCols, int newRows) {
    final c = newCols.clamp(minCols, maxCols);
    final r = newRows.clamp(minRows, maxRows);
    var out = Arrangement(version: version, cols: c, rows: r, pages: [for (final _ in pages) const ArrangementPage()]);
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
    return out;
  }
}
