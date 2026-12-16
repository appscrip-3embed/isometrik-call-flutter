import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:isometrik_flutter_call/isometrik_flutter_call.dart';

void main() {
  group('IsometrikCallTheme', () {
    test('avatar colour is stable per name and ignores case / spaces', () {
      const theme = IsometrikCallTheme();
      expect(theme.avatarColorFor('Ana'), theme.avatarColorFor(' ana '));
      expect(theme.avatarPalette, contains(theme.avatarColorFor('Bob')));
    });

    test('empty palette falls back to the surface colour', () {
      const theme = IsometrikCallTheme(avatarPalette: <Color>[]);
      expect(theme.avatarColorFor('x'), theme.surfaceColor);
    });

    test('fromColorScheme picks up the app accent and error colours', () {
      final scheme = ColorScheme.fromSeed(seedColor: Colors.indigo);
      final theme = IsometrikCallTheme.fromColorScheme(
        scheme,
        fontFamily: 'Inter',
      );
      expect(theme.accentColor, scheme.primary);
      expect(theme.dangerColor, scheme.error);
      expect(theme.resolvedTitleStyle.fontFamily, 'Inter');
      expect(theme.resolvedBodyStyle.fontFamily, 'Inter');
    });

    test('copyWith overrides only what is given', () {
      const base = IsometrikCallTheme();
      final copy = base.copyWith(tileRadius: 4, accentColor: Colors.pink);
      expect(copy.tileRadius, 4);
      expect(copy.accentColor, Colors.pink);
      expect(copy.dangerColor, base.dangerColor);
      expect(copy.controlButtonSize, base.controlButtonSize);
    });
  });

  group('IsometrikCallStrings', () {
    test('English defaults with name templates', () {
      const s = IsometrikCallStrings();
      expect(s.videoUpgradeRequest('Ana'), contains('Ana'));
      expect(s.participantJoined('Bob'), contains('Bob'));
      expect(s.connectedCount(3), contains('3'));
      expect(s.noSearchResults('zed'), contains('zed'));
    });

    test('can be localized', () {
      final s = IsometrikCallStrings(
        calling: 'Appel…',
        participantLeft: (String n) => '$n est parti',
      );
      expect(s.calling, 'Appel…');
      expect(s.participantLeft('Ana'), 'Ana est parti');
    });
  });

  group('IsometrikCallThemeScope', () {
    testWidgets('defaults without a scope', (tester) async {
      late IsometrikCallTheme theme;
      late IsometrikCallStrings strings;
      await tester.pumpWidget(
        Builder(
          builder: (context) {
            theme = IsometrikCallThemeScope.of(context);
            strings = IsometrikCallThemeScope.stringsOf(context);
            return const SizedBox();
          },
        ),
      );
      expect(theme.accentColor, const IsometrikCallTheme().accentColor);
      expect(strings.calling, const IsometrikCallStrings().calling);
    });

    testWidgets('wrap provides theme + strings, font and capped text scale', (
      tester,
    ) async {
      const theme = IsometrikCallTheme(
        accentColor: Colors.orange,
        fontFamily: 'Inter',
        maxTextScale: 1.2,
      );
      late IsometrikCallTheme seen;
      late IsometrikCallStrings seenStrings;
      late double scale;
      late TextStyle style;
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(2)),
          child: IsometrikCallThemeScope.wrap(
            theme: theme,
            strings: const IsometrikCallStrings(calling: 'Dialling'),
            child: Builder(
              builder: (context) {
                seen = IsometrikCallThemeScope.of(context);
                seenStrings = IsometrikCallThemeScope.stringsOf(context);
                scale = MediaQuery.textScalerOf(context).scale(10) / 10;
                style = DefaultTextStyle.of(context).style;
                return const SizedBox();
              },
            ),
          ),
        ),
      );
      expect(seen.accentColor, Colors.orange);
      expect(seenStrings.calling, 'Dialling');
      expect(scale, closeTo(1.2, 0.001));
      expect(style.fontFamily, 'Inter');
    });
  });
}
