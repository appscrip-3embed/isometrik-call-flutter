import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call.dart';

List<Widget> _tiles(int n) => <Widget>[
  for (var i = 0; i < n; i++)
    ColoredBox(key: ValueKey<String>('tile$i'), color: Colors.grey),
];

Future<void> _pump(
  WidgetTester tester, {
  required int tiles,
  bool pinned = true,
  Size size = const Size(390, 700),
}) {
  return tester.pumpWidget(
    Directionality(
      textDirection: TextDirection.ltr,
      child: Center(
        child: SizedBox.fromSize(
          size: size,
          child: IsometrikParticipantGrid(
            tiles: _tiles(tiles),
            pinned: pinned
                ? const ColoredBox(
                    key: ValueKey<String>('me'),
                    color: Colors.red,
                  )
                : null,
          ),
        ),
      ),
    ),
  );
}

void main() {
  group('IsometrikGridLayout portrait', () {
    final expected = <int, List<int>>{
      1: <int>[1],
      2: <int>[1, 1],
      3: <int>[1, 2],
      4: <int>[2, 2],
      5: <int>[1, 2, 2],
      6: <int>[2, 2, 2],
      7: <int>[1, 2, 2, 2],
      8: <int>[2, 2, 2, 2],
    };
    expected.forEach((count, rows) {
      test('$count tiles → $rows', () {
        final layout = IsometrikGridLayout.compute(count);
        expect(layout.rows, rows);
        expect(layout.scrolls, isFalse);
        expect(layout.rows.fold<int>(0, (a, b) => a + b), count);
      });
    });

    test('9+ tiles scroll in two columns', () {
      for (final count in <int>[9, 12, 32]) {
        final layout = IsometrikGridLayout.compute(count);
        expect(layout.scrolls, isTrue);
        expect(layout.scrollColumns, 2);
        expect(layout.rows, isEmpty);
      }
    });

    test('no tiles → empty layout', () {
      final layout = IsometrikGridLayout.compute(0);
      expect(layout.rows, isEmpty);
      expect(layout.scrolls, isFalse);
    });
  });

  group('IsometrikGridLayout landscape', () {
    final expected = <int, List<int>>{
      2: <int>[2],
      3: <int>[3],
      4: <int>[2, 2],
      5: <int>[2, 3],
      6: <int>[3, 3],
      7: <int>[3, 4],
      8: <int>[4, 4],
    };
    expected.forEach((count, rows) {
      test('$count tiles → $rows', () {
        expect(IsometrikGridLayout.compute(count, landscape: true).rows, rows);
      });
    });

    test('9+ tiles scroll in four columns', () {
      final layout = IsometrikGridLayout.compute(10, landscape: true);
      expect(layout.scrollColumns, 4);
      expect(layout.toString(), contains('scroll'));
    });
  });

  group('IsometrikParticipantGrid', () {
    testWidgets('2 people: stacked halves, both visible', (tester) async {
      await _pump(tester, tiles: 1);
      final other = tester.getRect(find.byKey(const ValueKey<String>('tile0')));
      final me = tester.getRect(find.byKey(const ValueKey<String>('me')));
      expect(other.width, closeTo(390, 0.1));
      expect(me.top, greaterThan(other.bottom));
      expect(other.height, closeTo(me.height, 0.1));
    });

    testWidgets('3 people: one big tile on top of two', (tester) async {
      await _pump(tester, tiles: 2);
      final top = tester.getRect(find.byKey(const ValueKey<String>('tile0')));
      final left = tester.getRect(find.byKey(const ValueKey<String>('tile1')));
      final me = tester.getRect(find.byKey(const ValueKey<String>('me')));
      expect(top.width, greaterThan(left.width * 1.9));
      expect(left.top, closeTo(me.top, 0.1));
      expect(me.left, greaterThan(left.right));
    });

    testWidgets('4–8 people fit without scrolling', (tester) async {
      for (var others = 3; others <= 7; others++) {
        await _pump(tester, tiles: others);
        expect(find.byType(Scrollable), findsNothing, reason: '$others');
        for (var i = 0; i < others; i++) {
          expect(find.byKey(ValueKey<String>('tile$i')), findsOneWidget);
        }
        expect(find.byKey(const ValueKey<String>('me')), findsOneWidget);
      }
    });

    testWidgets('9+ people scroll; your tile floats bottom-right', (
      tester,
    ) async {
      await _pump(tester, tiles: 12);
      expect(find.byType(GridView), findsOneWidget);
      final me = tester.getRect(find.byKey(const ValueKey<String>('me')));
      final box = tester.getRect(find.byType(IsometrikParticipantGrid));
      expect(me.right, closeTo(box.right - 10, 0.1));
      expect(me.bottom, closeTo(box.bottom - 10, 0.1));
      // Later tiles are reached by scrolling.
      expect(find.byKey(const ValueKey<String>('tile11')), findsNothing);
      await tester.dragUntilVisible(
        find.byKey(const ValueKey<String>('tile11')),
        find.byType(GridView),
        const Offset(0, -300),
      );
      expect(find.byKey(const ValueKey<String>('tile11')), findsOneWidget);
    });

    testWidgets('landscape uses rows of up to four', (tester) async {
      await _pump(tester, tiles: 3, size: const Size(800, 400));
      final a = tester.getRect(find.byKey(const ValueKey<String>('tile0')));
      final b = tester.getRect(find.byKey(const ValueKey<String>('tile1')));
      expect(a.top, closeTo(b.top, 0.1));
    });

    testWidgets('nothing to show → empty', (tester) async {
      await _pump(tester, tiles: 0, pinned: false);
      expect(find.byType(Row), findsNothing);
    });
  });
}
