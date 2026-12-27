import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:btmu/app/perf/resource_mode.dart';
import 'package:btmu/app/shell/opening_lockup.dart';

// Audit 5/6/7 (2026-12-27): OpeningLockup is now a RESERVED
// transparent header row above the content (app.dart puts it in a
// Column over the Navigator), not a floating overlay. These tests
// mount it the same way: header row, then Expanded content below.
Widget _headerApp({bool reduce = false, Widget? content}) {
  return MaterialApp(
    home: MediaQuery(
      data: MediaQueryData(
        size: const Size(414, 896),
        padding: const EdgeInsets.only(top: 44),
        disableAnimations: reduce,
      ),
      child: Scaffold(
        body: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const OpeningLockup(),
            Expanded(child: content ?? const SizedBox()),
          ],
        ),
      ),
    ),
  );
}

void main() {
  // The opening glide plays once per app run (fix 2); each test
  // that wants the opening must reset that latch first.
  setUp(() {
    OpeningLockup.debugResetOpening();
    SharedPreferences.setMockInitialValues({});
    BtThemeChoice.choice.value = BtThemeChoice.dark;
    BtResourceMode.low.value = false;
  });

  testWidgets('lockup starts centre then glides to corner and stays',
      (t) async {
    await t.pumpWidget(_headerApp(content: const Text('content')));
    expect(find.byKey(const ValueKey('bt-lockup-centre')), findsOneWidget);
    // Intro: BT logo ONLY, no by-line.
    expect(find.textContaining('Taboubi Ahmed'), findsNothing);
    // The header space is reserved from the first frame: content
    // starts below safe-top 44 + 58 even while the logo glides.
    expect(t.getTopLeft(find.text('content')).dy, 102);
    await t.pump(const Duration(milliseconds: 400));
    await t.pump(const Duration(milliseconds: 900));
    expect(find.byKey(const ValueKey('bt-lockup-corner')), findsOneWidget);
    // Corner (U9/U14): Taboubi Ahmed small under BT, logo width.
    expect(find.textContaining('Taboubi Ahmed'), findsOneWidget);
    expect(find.byType(Image), findsOneWidget);
    final logo = t.getRect(find.byKey(const ValueKey('bt-lockup-corner')));
    expect(logo.topLeft, const Offset(14, 50)); // 14 in, safe 44 + 6
    expect(logo.width, closeTo(84, 1));
    final name = t.getRect(find.text('Taboubi Ahmed'));
    expect(name.width, closeTo(logo.width, 1),
        reason: 'name exactly the logo width');
    expect(name.bottom, lessThanOrEqualTo(102),
        reason: 'lockup ends inside the reserved header row');
    // Content never moved during the glide.
    expect(t.getTopLeft(find.text('content')).dy, 102);
  });

  testWidgets('reduce motion: corner immediately, header reserved', (t) async {
    await t.pumpWidget(_headerApp(reduce: true));
    expect(find.byKey(const ValueKey('bt-lockup-corner')), findsOneWidget);
    expect(find.byType(AnimatedPositioned), findsNothing);
    final header = t.getRect(find.byKey(const ValueKey('bt-header-row')));
    expect(header.height, 102); // safe top 44 + 58
    expect(header.top, 0);
  });

  testWidgets('opening logo never blocks touches to content', (t) async {
    var taps = 0;
    await t.pumpWidget(_headerApp(
      content: Center(
        child:
            ElevatedButton(onPressed: () => taps++, child: const Text('under')),
      ),
    ));
    // The centred opening logo is IgnorePointer: the button under
    // it still receives the tap.
    await t.tap(find.text('under'), warnIfMissed: false);
    await t.pump();
    expect(taps, 1);
  });

  // Regression 2026-12-25 (ParentDataWidget grey veil) in the new
  // structure: header row in a Column above the content must mount
  // clean, logo visible, content touches live.
  testWidgets('header row layout: no ParentData error, touches live',
      (t) async {
    var taps = 0;
    await t.pumpWidget(_headerApp(
      content: Center(
        child:
            ElevatedButton(onPressed: () => taps++, child: const Text('under')),
      ),
    ));
    expect(t.takeException(), isNull);
    expect(find.byKey(const ValueKey('bt-lockup-centre')), findsOneWidget);
    await t.tap(find.text('under'), warnIfMissed: false);
    await t.pump();
    expect(taps, 1);
  });

  // Fix 2 (Ahmed 2026-12-27): after the opening, the logo must not
  // move/animate when switching screens or remounting (the header
  // collapses over the fullscreen player and comes back): a
  // remount renders the corner lockup static at once — no centre
  // replay, no AnimatedPositioned/AnimatedSwitcher/AnimatedOpacity.
  testWidgets('remount after opening: corner static, no replay', (t) async {
    await t.pumpWidget(_headerApp());
    await t.pump(const Duration(milliseconds: 400));
    await t.pump(const Duration(milliseconds: 900));
    expect(find.byKey(const ValueKey('bt-lockup-corner')), findsOneWidget);
    final cornerBefore =
        t.getTopLeft(find.byKey(const ValueKey('bt-lockup-corner')));
    await t.pumpWidget(const MaterialApp(home: Scaffold(body: SizedBox())));
    await t.pumpWidget(_headerApp());
    expect(find.byKey(const ValueKey('bt-lockup-centre')), findsNothing);
    expect(find.byKey(const ValueKey('bt-lockup-corner')), findsOneWidget);
    expect(find.byType(AnimatedPositioned), findsNothing);
    expect(find.byType(AnimatedSwitcher), findsNothing);
    expect(find.byType(AnimatedOpacity), findsNothing);
    expect(t.getTopLeft(find.byKey(const ValueKey('bt-lockup-corner'))),
        cornerBefore);
    await t.pump(const Duration(seconds: 2));
    expect(t.getTopLeft(find.byKey(const ValueKey('bt-lockup-corner'))),
        cornerBefore);
  });

  // Audit 5/6/7: settled header is a transparent reserved row —
  // no board, no band, no fade. The only decorated box allowed is
  // the selected mode button's 36px oily disc.
  testWidgets('settled header: transparent row, no board or band', (t) async {
    await t.pumpWidget(_headerApp(reduce: true));
    expect(find.textContaining('Taboubi Ahmed'), findsOneWidget);
    for (final box in find.byType(DecoratedBox).evaluate()) {
      final rect = t.getRect(find.byWidget(box.widget));
      expect(rect.width, lessThanOrEqualTo(36),
          reason: 'no full-width board/band behind the header row');
    }
  });

  // Audit item 7: THREE separate mode buttons, each directly
  // setting its mode (no cycling), persisted via BtThemeChoice.
  testWidgets('three mode buttons set light/dark/system directly', (t) async {
    final semantics = t.ensureSemantics();
    await t.pumpWidget(_headerApp(reduce: true));
    expect(find.byKey(const ValueKey('theme-light-button')), findsOneWidget);
    expect(find.byKey(const ValueKey('theme-dark-button')), findsOneWidget);
    expect(find.byKey(const ValueKey('theme-system-button')), findsOneWidget);
    expect(find.byKey(const ValueKey('ram-chip')), findsOneWidget);
    // Semantic labels name each mode.
    expect(find.bySemanticsLabel('Light mode'), findsOneWidget);
    expect(find.bySemanticsLabel('Dark mode'), findsOneWidget);
    expect(find.bySemanticsLabel('Custom (system) mode'), findsOneWidget);

    bool selected(String key) {
      final semantics = t.widget<Semantics>(
        find
            .ancestor(
              of: find.byKey(ValueKey(key)),
              matching: find.byType(Semantics),
            )
            .first,
      );
      return semantics.properties.selected ?? false;
    }

    expect(selected('theme-dark-button'), isTrue);
    expect(selected('theme-light-button'), isFalse);

    await t.tap(find.byKey(const ValueKey('theme-light-button')));
    await t.pump();
    expect(BtThemeChoice.choice.value, 'light');
    expect(selected('theme-light-button'), isTrue);
    expect(selected('theme-dark-button'), isFalse);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(BtThemeChoice.prefsKey), 'light');

    await t.tap(find.byKey(const ValueKey('theme-system-button')));
    await t.pump();
    expect(BtThemeChoice.choice.value, 'system');
    expect(selected('theme-system-button'), isTrue);

    await t.tap(find.byKey(const ValueKey('theme-dark-button')));
    await t.pump();
    expect(BtThemeChoice.choice.value, 'dark');
    expect(selected('theme-dark-button'), isTrue);
    semantics.dispose();
  });
}
