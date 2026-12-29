import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:btmu/app/perf/resource_mode.dart';
import 'package:btmu/app/theme/btt_theme.dart';
import 'package:btmu/app/theme/btt_theme_variant.dart';

// Fix 3 (Ahmed, 2026-12-27): sun/moon control — tap cycles
// crescent moon (dark) -> sun (light) -> half-and-half (system),
// persists, and resolves to the effective brightness app-wide.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('BtThemeChoice cycling', () {
    test('tap order is light -> dark -> system -> light', () {
      expect(BtThemeChoice.nextChoice('light'), 'dark');
      expect(BtThemeChoice.nextChoice('dark'), 'system');
      expect(BtThemeChoice.nextChoice('system'), 'light');
    });

    test('unknown values normalize to dark and cycle from there', () {
      expect(BtThemeChoice.normalize(null), 'dark');
      expect(BtThemeChoice.normalize(''), 'dark');
      expect(BtThemeChoice.normalize('sepia'), 'dark');
      expect(BtThemeChoice.nextChoice('sepia'), 'system');
    });
  });

  group('BtThemeChoice brightness resolution', () {
    test('dark and light pin the mode whatever the phone says', () {
      expect(BtThemeChoice.resolveBrightness('dark', Brightness.light),
          Brightness.dark);
      expect(BtThemeChoice.resolveBrightness('dark', Brightness.dark),
          Brightness.dark);
      expect(BtThemeChoice.resolveBrightness('light', Brightness.dark),
          Brightness.light);
      expect(BtThemeChoice.resolveBrightness('light', Brightness.light),
          Brightness.light);
    });

    test('system follows the phone brightness live', () {
      expect(BtThemeChoice.resolveBrightness('system', Brightness.dark),
          Brightness.dark);
      expect(BtThemeChoice.resolveBrightness('system', Brightness.light),
          Brightness.light);
    });
  });

  group('BtThemeChoice persistence', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      BtThemeChoice.choice.value = BtThemeChoice.dark;
    });

    test('cycle advances and persists each state', () async {
      await BtThemeChoice.cycle();
      expect(BtThemeChoice.choice.value, 'system');
      await BtThemeChoice.cycle();
      expect(BtThemeChoice.choice.value, 'light');
      await BtThemeChoice.cycle();
      expect(BtThemeChoice.choice.value, 'dark');

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(BtThemeChoice.prefsKey), 'dark');
    });

    test('load restores the saved choice across restarts', () async {
      SharedPreferences.setMockInitialValues(
          {BtThemeChoice.prefsKey: 'system'});
      await BtThemeChoice.load();
      expect(BtThemeChoice.choice.value, 'system');
    });

    test('load falls back to dark on a corrupt saved value', () async {
      SharedPreferences.setMockInitialValues(
          {BtThemeChoice.prefsKey: 'neon'});
      BtThemeChoice.choice.value = 'light';
      await BtThemeChoice.load();
      expect(BtThemeChoice.choice.value, 'dark');
    });
  });

  group('light palette readability', () {
    tearDown(() => BttColors.applyVariant(BttThemeVariant.signature));

    test('light ink is dark on pale surfaces, never ivory-on-pale', () {
      BttColors.applyVariant(BttThemeVariant.signature,
          brightness: Brightness.light);
      expect(BttColors.isLight, isTrue);
      expect(BttColors.textPrimary.computeLuminance(), lessThan(0.1));
      expect(BttColors.bgCard.computeLuminance(), greaterThan(0.5));
      // Pale fluid in-between, never basic white/paper.
      expect(BttColors.bgObsidian, isNot(Colors.white));
      expect(BttColors.bgObsidian.computeLuminance(), lessThan(0.6));
    });

    test('dark palette is the approved signature look, unchanged', () {
      BttColors.applyVariant(BttThemeVariant.signature,
          brightness: Brightness.dark);
      final sig = tokensFor(BttThemeVariant.signature);
      expect(BttColors.isLight, isFalse);
      expect(BttColors.textPrimary, sig.textPrimary);
      expect(BttColors.bgCard, sig.bgCard);
      expect(BttColors.bgObsidian, sig.bgObsidian);
    });
  });
}
