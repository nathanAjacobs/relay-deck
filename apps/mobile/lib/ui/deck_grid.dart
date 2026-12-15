import 'dart:math';

import 'package:material_ui/material_ui.dart';
import 'package:relay_protocol/relay_protocol.dart';

import 'control_tiles.dart';

/// Cell sizes of a page that fills [size] with a [cols] x [rows] grid.
class GridGeometry {
  GridGeometry(this.size, this.cols, this.rows, {this.gap = 8})
    : cellW = max(1, (size.width - gap * (cols - 1)) / cols),
      cellH = max(1, (size.height - gap * (rows - 1)) / rows);

  final Size size;
  final int cols;
  final int rows;
  final double gap;
  final double cellW;
  final double cellH;

  /// Distance from one cell's start to the next.
  double get stepX => cellW + gap;
  double get stepY => cellH + gap;

  Rect rect(int col, int row, int width, int height) =>
      Rect.fromLTWH(col * stepX, row * stepY, width * cellW + (width - 1) * gap, height * cellH + (height - 1) * gap);

  Rect widgetRect(PlacedWidget w) => rect(w.col, w.row, w.width, w.height);

  /// The cell under [p], clamped to the grid.
  (int, int) cellAt(Offset p) =>
      ((p.dx / stepX).floor().clamp(0, cols - 1), (p.dy / stepY).floor().clamp(0, rows - 1));
}

/// One page of live widgets.
class LivePage extends StatelessWidget {
  const LivePage({
    super.key,
    required this.page,
    required this.arrangement,
    required this.library,
    required this.onOpenFolder,
  });
  final ArrangementPage page;

  /// For the grid size and the folders the page's widgets open.
  final Arrangement arrangement;
  final ControlLibrary library;
  final ValueChanged<DeckFolder> onOpenFolder;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, box) {
        final g = GridGeometry(box.biggest, arrangement.cols, arrangement.rows);
        Widget? tile(PlacedWidget w) {
          if (w.folderId case final id?) {
            final folder = arrangement.folder(id);
            return folder == null ? null : FolderTile(folder: folder, onOpen: () => onOpenFolder(folder));
          }
          final control = library.control(w.controlId!);
          return control == null ? null : ControlTile(control: control);
        }

        return Stack(
          children: [
            for (final w in page.widgets)
              if (tile(w) case final child?) Positioned.fromRect(key: ValueKey(w.id), rect: g.widgetRect(w), child: child),
          ],
        );
      },
    );
  }
}

/// Page position dots.
class PageDots extends StatelessWidget {
  const PageDots({super.key, required this.count, required this.current, this.onTap});
  final int count;
  final int current;
  final ValueChanged<int>? onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        for (var i = 0; i < count; i++)
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap == null ? null : () => onTap!(i),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 200),
                width: i == current ? 18 : 7,
                height: 7,
                decoration: BoxDecoration(
                  color: i == current ? scheme.primary : scheme.outlineVariant,
                  borderRadius: BorderRadius.circular(4),
                ),
              ),
            ),
          ),
      ],
    );
  }
}
