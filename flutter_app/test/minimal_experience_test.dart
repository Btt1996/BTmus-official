import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:btmu/app/app.dart' show LaunchChoiceScreen;
import 'package:btmu/app/perf/resource_mode.dart';
import 'package:btmu/app/sharbon/charbon_ink_overlay.dart'
    show charbonDecodedSheetBytes, charbonSheetBudgetBytes,
        charbonSheetTargetWidth;
import 'package:btmu/features/settings/settings_screen.dart'
    show MinimalExperienceCard;

// Item 12 (Ahmed, 2026-12-27): Minimal experience + memory.
// Settings option named exactly "Minimal experience", persisted,
// immediate; launch marker offers it after a failed start; memory
// pressure suggests it when repeated; Charbon sheets are
// byte-budgeted so they cannot eat the phone.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    BtResourceMode.low.value = false;
  });

  group('Minimal experience persistence', () {
    test('label is exactly what Ahmed asked for', () {
      expect(BtResourceMode.settingsLabel, 'Minimal experience');
    });

    test('setLow persists and load restores across restarts', () async {
      await BtResourceMode.setLow(true);
      expect(BtResourceMode.low.value, isTrue);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(BtResourceMode.prefsKey), isTrue);

      BtResourceMode.low.value = false;
      await BtResourceMode.load();
      expect(BtResourceMode.low.value, isTrue);
    });

    test('image cache caps shrink in Minimal', () {
      expect(BtResourceMode.imageCacheBytes,
          BtResourceMode.normalImageCacheBytes);
      BtResourceMode.low.value = true;
      expect(BtResourceMode.imageCacheBytes,
          BtResourceMode.minimalImageCacheBytes);
      expect(BtResourceMode.minimalImageCacheBytes,
          lessThan(BtResourceMode.normalImageCacheBytes));
      expect(BtResourceMode.minimalImageCacheCount,
          lessThan(BtResourceMode.normalImageCacheCount));
    });

    test('polling slows in Minimal, heartbeat numbers stated', () {
      expect(BtResourceMode.jamHostPollInterval,
          const Duration(milliseconds: 500));
      expect(BtResourceMode.jamDriftCheckInterval,
          const Duration(seconds: 2));
      BtResourceMode.low.value = true;
      expect(BtResourceMode.jamHostPollInterval,
          const Duration(seconds: 1));
      expect(BtResourceMode.jamDriftCheckInterval,
          const Duration(seconds: 4));
      expect(
          BtResourceMode.cloudPollDelay(const Duration(seconds: 3), 0),
          const Duration(seconds: 6));
      expect(
          BtResourceMode.cloudPollDelay(const Duration(seconds: 3), 10),
          const Duration(seconds: 30));
    });
  });

  group('launch marker', () {
    test('first launch is clean, unfinished launch is caught', () async {
      expect(await BtLaunchGuard.beginLaunch(), isFalse);
      // Simulate death during startup: marker still set.
      expect(await BtLaunchGuard.beginLaunch(), isTrue);
    });

    test('stable launch clears the marker', () async {
      await BtLaunchGuard.beginLaunch();
      await BtLaunchGuard.markStable();
      expect(await BtLaunchGuard.beginLaunch(), isFalse);
    });

    test('clean backgrounding is not a failed launch', () async {
      await BtLaunchGuard.beginLaunch();
      await BtLaunchGuard.markBackgrounded();
      expect(await BtLaunchGuard.beginLaunch(), isFalse);
    });

    test('foreground death after resume is caught', () async {
      await BtLaunchGuard.beginLaunch();
      await BtLaunchGuard.markStable();
      await BtLaunchGuard.markForegrounded();
      expect(await BtLaunchGuard.beginLaunch(), isTrue);
    });
  });

  group('memory pressure suggestion', () {
    test('suggests once, only on repeated pressure in the window', () {
      final tracker = BtMemoryPressure();
      final t0 = DateTime(2026, 12, 27, 12);
      expect(tracker.record(t0), isFalse);
      expect(tracker.record(t0.add(const Duration(seconds: 10))), isTrue);
      // Never nags twice in one session.
      expect(tracker.record(t0.add(const Duration(seconds: 20))), isFalse);
    });

    test('hits outside the window do not count', () {
      final tracker = BtMemoryPressure();
      final t0 = DateTime(2026, 12, 27, 12);
      expect(tracker.record(t0), isFalse);
      expect(tracker.record(t0.add(const Duration(minutes: 5))), isFalse);
    });
  });

  group('Charbon sheet byte budget', () {
    // Real atlas dimensions from assets/charbon_ink/*.json.
    const sheets = <String, double>{
      'sit_idle': 7200,
      'enter_side': 7500,
      'groom': 4500,
      'leave_side': 5100,
      'walk': 1200,
      'sleep': 3600,
    };
    test('every sheet decodes inside the budget', () {
      for (final entry in sheets.entries) {
        final target = charbonSheetTargetWidth(
          sheetWidth: 2880,
          sheetHeight: entry.value,
          frameTargetPx: 300,
        );
        final bytes = charbonDecodedSheetBytes(
          sheetWidth: 2880,
          sheetHeight: entry.value,
          targetWidth: target,
        );
        expect(bytes, lessThanOrEqualTo(charbonSheetBudgetBytes),
            reason: '${entry.key} decoded to $bytes bytes');
      }
    });

    test('tall sheets no longer decode to tens of MiB', () {
      // Old cap: 2400 px wide -> sit_idle 54.9 MiB resident.
      final target = charbonSheetTargetWidth(
        sheetWidth: 2880,
        sheetHeight: 7200,
        frameTargetPx: 300,
      );
      expect(target, lessThan(1200));
    });

    test('short sheets stay sharp', () {
      final target = charbonSheetTargetWidth(
        sheetWidth: 2880,
        sheetHeight: 1200,
        frameTargetPx: 300,
      );
      expect(target, greaterThan(2000));
    });
  });

  testWidgets('launch choice offers Minimal before the shell',
      (tester) async {
    var choice = '';
    await tester.pumpWidget(MaterialApp(
      home: LaunchChoiceScreen(
        onLaunchMinimal: () => choice = 'minimal',
        onLaunchNormally: () => choice = 'normal',
      ),
    ));
    expect(find.text('Launch in Minimal experience'), findsOneWidget);
    expect(find.text('Launch normally'), findsOneWidget);
    // Honest wording: never claims a certain memory kill.
    expect(find.textContaining('may have run out of memory'),
        findsOneWidget);
    await tester.tap(find.text('Launch in Minimal experience'));
    expect(choice, 'minimal');
  });

  testWidgets('settings card is Minimal experience and toggles the mode',
      (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: MinimalExperienceCard()),
    ));
    expect(find.text('Minimal experience'), findsOneWidget);
    expect(BtResourceMode.low.value, isFalse);
    await tester.tap(find.byType(Switch));
    await tester.pump();
    expect(BtResourceMode.low.value, isTrue);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool(BtResourceMode.prefsKey), isTrue);
  });
}
