// Amber Core (4.4.0, Ahmed 2026-12-29): new theme beside the old
// three, old themes untouched/selectable, persistence, two-colour
// cover extraction for the seek blend, Charbon sheet signal.
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:btmu/app/sea/cover_colour.dart';
import 'package:btmu/app/sharbon/sharbon_signals.dart';
import 'package:btmu/app/theme/btt_theme_variant.dart';
import 'package:btmu/core/storage/secure_credentials_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Amber Core theme variant', () {
    test('exists beside BT Sea, Mono and Aurora', () {
      expect(BttThemeVariant.values.length, 4);
      expect(BttThemeVariant.amberCore.displayName, 'Amber Core');
      expect(BttThemeVariant.signature.displayName, 'BT Sea');
      expect(BttThemeVariant.mono.displayName, 'Mono');
      expect(BttThemeVariant.aurora.displayName, 'Aurora');
    });

    test('fromId round-trips every theme, unknown falls back to BT Sea', () {
      for (final v in BttThemeVariant.values) {
        expect(BttThemeVariant.fromId(v.id), v);
      }
      expect(BttThemeVariant.fromId('amberCore'),
          BttThemeVariant.amberCore);
      expect(BttThemeVariant.fromId(null), BttThemeVariant.signature);
      expect(BttThemeVariant.fromId('nope'), BttThemeVariant.signature);
    });

    test('every variant has tokens', () {
      for (final v in BttThemeVariant.values) {
        expect(tokensFor(v).variant, v);
      }
    });

    test('choice persists and old theme can be re-chosen', () async {
      SharedPreferences.setMockInitialValues({});
      final store = SecureCredentialsStore();
      await store.setThemeVariant(BttThemeVariant.amberCore);
      expect(await store.getThemeVariant(), BttThemeVariant.amberCore);
      await store.setThemeVariant(BttThemeVariant.signature);
      expect(await store.getThemeVariant(), BttThemeVariant.signature);
      await store.setThemeVariant(BttThemeVariant.mono);
      expect(await store.getThemeVariant(), BttThemeVariant.mono);
      await store.setThemeVariant(BttThemeVariant.aurora);
      expect(await store.getThemeVariant(), BttThemeVariant.aurora);
    });
  });

  group('two dominant cover colours', () {
    List<int> rgba(List<(int, int, int, int)> pixels) => [
          for (final (r, g, b, count) in pixels)
            for (var i = 0; i < count; i++) ...[r, g, b, 255],
        ];

    test('red/black cover yields red then a dark second colour', () {
      final pair = twoDominantFromRgba(rgba([
        (200, 20, 30, 600),
        (10, 10, 12, 400),
        (210, 30, 40, 100),
      ]));
      expect(pair, isNotNull);
      expect(pair!.$1.r, greaterThan(150));
      expect(pair.$2.r, lessThan(pair.$1.r));
    });

    test('single-colour cover falls back to a darkened shade', () {
      final pair = twoDominantFromRgba(rgba([(30, 90, 180, 500)]));
      expect(pair, isNotNull);
      expect(pair!.$2.luminance, lessThan(pair.$1.luminance));
    });

    test('empty buffer yields null', () {
      expect(twoDominantFromRgba(const []), isNull);
    });
  });

  test('Charbon sheet signal starts down', () {
    expect(charbonSheetUp.value, isFalse);
  });
}
