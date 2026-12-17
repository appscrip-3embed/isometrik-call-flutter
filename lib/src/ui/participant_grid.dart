import 'dart:math' as math;

import 'package:flutter/widgets.dart';

/// How [IsometrikParticipantGrid] arranges a number of tiles.
///
/// Up to [maxFixedTiles] tiles share the screen with no scrolling, in rows
/// of two (portrait) or up to four (landscape); a short row goes on top so
/// the first tile is the biggest:
///
/// | tiles | portrait rows  | landscape rows |
/// |-------|----------------|----------------|
/// | 2     | 1, 1           | 2              |
/// | 3     | 1, 2           | 3              |
/// | 4     | 2, 2           | 2, 2           |
/// | 5     | 1, 2, 2        | 2, 3           |
/// | 6     | 2, 2, 2        | 3, 3           |
/// | 7     | 1, 2, 2, 2     | 3, 4           |
/// | 8     | 2, 2, 2, 2     | 4, 4           |
///
/// From nine tiles the grid scrolls ([scrollColumns] columns).
@immutable
class IsometrikGridLayout {
  const IsometrikGridLayout._({
    required this.rows,
    required this.scrollColumns,
  });

  /// Most tiles shown without scrolling.
  static const int maxFixedTiles = 8;

  /// Tiles per row, top to bottom. Empty when the grid scrolls.
  final List<int> rows;

  /// Columns of the scrolling grid; 0 when every tile fits on screen.
  final int scrollColumns;

  bool get scrolls => scrollColumns > 0;

  static IsometrikGridLayout compute(int count, {bool landscape = false}) {
    if (count <= 0) {
      return const IsometrikGridLayout._(rows: <int>[], scrollColumns: 0);
    }
    if (count > maxFixedTiles) {
      return IsometrikGridLayout._(
        rows: const <int>[],
        scrollColumns: landscape ? 4 : 2,
      );
    }
    final List<int> rows;
    if (!landscape) {
      rows = count <= 2 ? List<int>.filled(count, 1) : _split(count, 2);
    } else if (count <= 3) {
      rows = <int>[count];
    } else if (count == 4) {
      rows = const <int>[2, 2];
    } else if (count <= 6) {
      rows = _split(count, 3);
    } else {
      rows = _split(count, 4);
    }
    return IsometrikGridLayout._(rows: rows, scrollColumns: 0);
  }

  /// [count] tiles in rows of [columns], the short row first.
  static List<int> _split(int count, int columns) {
    final remainder = count % columns;
    return <int>[
      if (remainder != 0) remainder,
      for (var i = 0; i < count ~/ columns; i++) columns,
    ];
  }

  @override
  String toString() => scrolls
      ? 'IsometrikGridLayout(scroll, $scrollColumns columns)'
      : 'IsometrikGridLayout(rows: $rows)';
}

/// Fills its box with participant tiles laid out by [IsometrikGridLayout].
///
/// [pinned] (usually your own camera) is the last grid cell while everything
/// fits; once the grid scrolls it floats in the bottom-right corner instead,
/// so you always see yourself.
class IsometrikParticipantGrid extends StatelessWidget {
  const IsometrikParticipantGrid({
    super.key,
    required this.tiles,
    this.pinned,
    this.spacing = 6,
    this.scrollTileAspectRatio = 0.78,
    this.pinnedSize = const Size(96, 136),
    this.pinnedPadding = const EdgeInsets.all(10),
  });

  /// Everyone except [pinned], in display order.
  final List<Widget> tiles;
  final Widget? pinned;
  final double spacing;

  /// Width / height of tiles in the scrolling grid.
  final double scrollTileAspectRatio;

  /// Floating [pinned] tile while the grid scrolls.
  final Size pinnedSize;
  final EdgeInsets pinnedPadding;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final landscape = constraints.maxWidth > constraints.maxHeight;
        final all = <Widget>[...tiles, ?pinned];
        final layout = IsometrikGridLayout.compute(
          all.length,
          landscape: landscape,
        );
        if (all.isEmpty) return const SizedBox.shrink();
        if (!layout.scrolls) return _fixed(all, layout.rows);
        return _scrolling(layout.scrollColumns, constraints);
      },
    );
  }

  Widget _fixed(List<Widget> all, List<int> rows) {
    var index = 0;
    final rowWidgets = <Widget>[];
    for (var r = 0; r < rows.length; r++) {
      final cells = <Widget>[];
      for (var c = 0; c < rows[r]; c++) {
        if (c > 0) cells.add(SizedBox(width: spacing));
        cells.add(Expanded(child: all[index++]));
      }
      if (r > 0) rowWidgets.add(SizedBox(height: spacing));
      rowWidgets.add(
        Expanded(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: cells,
          ),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: rowWidgets,
    );
  }

  Widget _scrolling(int columns, BoxConstraints constraints) {
    final pinnedTile = pinned;
    // Leave room under the last row so the floating tile never hides it.
    final bottomGap = pinnedTile == null
        ? 0.0
        : pinnedSize.height + pinnedPadding.vertical;
    final pinnedWidth = math.min(pinnedSize.width, constraints.maxWidth / 3);
    final pinnedHeight = pinnedWidth * pinnedSize.height / pinnedSize.width;
    return Stack(
      children: <Widget>[
        Positioned.fill(
          child: GridView.builder(
            padding: EdgeInsets.only(bottom: bottomGap),
            itemCount: tiles.length,
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: columns,
              mainAxisSpacing: spacing,
              crossAxisSpacing: spacing,
              childAspectRatio: scrollTileAspectRatio,
            ),
            itemBuilder: (BuildContext context, int i) => tiles[i],
          ),
        ),
        if (pinnedTile != null)
          Positioned(
            right: pinnedPadding.right,
            bottom: pinnedPadding.bottom,
            width: pinnedWidth,
            height: pinnedHeight,
            child: pinnedTile,
          ),
      ],
    );
  }
}

/// A scrolling row (or column) of fixed-size participant tiles: the
/// filmstrip under a shared screen, so people stay visible while someone
/// presents.
///
/// [Axis.horizontal] lays the tiles out left to right at [tileSize];
/// [Axis.vertical] stacks them top to bottom (landscape, beside the screen).
/// More tiles than fit scroll along [axis].
class IsometrikParticipantStrip extends StatelessWidget {
  const IsometrikParticipantStrip({
    super.key,
    required this.tiles,
    this.axis = Axis.horizontal,
    this.tileSize = const Size(84, 112),
    this.spacing = 6,
  });

  /// In display order.
  final List<Widget> tiles;
  final Axis axis;
  final Size tileSize;
  final double spacing;

  /// Extent of the strip across [axis]: its height when horizontal, its
  /// width when vertical.
  double get crossExtent =>
      axis == Axis.horizontal ? tileSize.height : tileSize.width;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: axis == Axis.horizontal ? tileSize.height : null,
      width: axis == Axis.vertical ? tileSize.width : null,
      // Centred while every tile fits; scrolls from the start once they don't.
      child: Center(
        child: ListView.separated(
          scrollDirection: axis,
          shrinkWrap: true,
          padding: EdgeInsets.zero,
          itemCount: tiles.length,
          separatorBuilder: (BuildContext context, int i) => SizedBox(
            width: axis == Axis.horizontal ? spacing : null,
            height: axis == Axis.vertical ? spacing : null,
          ),
          itemBuilder: (BuildContext context, int i) =>
              SizedBox.fromSize(size: tileSize, child: tiles[i]),
        ),
      ),
    );
  }
}
