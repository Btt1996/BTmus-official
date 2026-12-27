import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:btmu/app/perf/resource_mode.dart';
import 'package:btmu/app/shell/opening_lockup.dart';

// Audit 5/6/7 (Ahmed 2026-12-27): the header is a reserved
// transparent row ABOVE the Navigator. This harness mirrors the
// app.dart MaterialApp.builder structure exactly: Column[
// AnimatedContainer-collapsing OpeningLockup, Expanded(Navigator with
// top padding removed) ], header given the Navigator key so its
// RAM sheet can present. The home route is a sub-screen with an
// AppBar (the Audio Engine & Boost case that the old overlay
// covered: logo over title start + back button, theme icon over
// title end).
Widget _shell({
  required GlobalKey<NavigatorState> navigatorKey,
  required ValueNotifier<bool> playerUp,
  bool reduce = false,
}) {
  return MaterialApp(
    navigatorKey: navigatorKey,
    builder: (context, child) {
      return ValueListenableBuilder<bool>(
        valueListenable: playerUp,
        builder: (context, up, _) {
          final headerHeight = MediaQuery.paddingOf(context).top +
              OpeningLockup.headerContentHeight;
          final media = MediaQuery.of(context);
          return MediaQuery(
            data: media.copyWith(disableAnimations: reduce),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                AnimatedContainer(
                  key: const ValueKey('header-collapse'),
                  duration: reduce
                      ? Duration.zero
                      : const Duration(milliseconds: 220),
                  curve: Curves.easeOutCubic,
                  height: up ? 0 : headerHeight,
                  child: ClipRect(
                    child: OverflowBox(
                      minHeight: headerHeight,
                      maxHeight: headerHeight,
                      alignment: Alignment.topCenter,
                      child: IgnorePointer(
                        ignoring: up,
                        child: ExcludeSemantics(
                          excluding: up,
                          child: OpeningLockup(navigatorKey: navigatorKey),
                        ),
                      ),
                    ),
                  ),
                ),
                Expanded(
                  child: MediaQuery.removePadding(
                    context: context,
                    removeTop: true,
                    child: child ?? const SizedBox.shrink(),
                  ),
                ),
              ],
            ),
          );
        },
      );
    },
    home: Scaffold(
      appBar: AppBar(
        leading: IconButton(
          key: const ValueKey('sub-back-button'),
          icon: const Icon(Icons.arrow_back),
          onPressed: () {},
        ),
        title: const Text('Audio Engine & Boost'),
      ),
      body: const Text('sub-screen body'),
    ),
  );
}

void _setView(WidgetTester t, double width) {
  t.view.physicalSize = Size(width, 896);
  t.view.devicePixelRatio = 1.0;
  // iPhone XS Max style notch inset.
  t.view.padding = const FakeViewPadding(top: 44, bottom: 34);
  addTearDown(t.view.reset);
}

void main() {
  setUp(() {
    OpeningLockup.debugResetOpening();
    SharedPreferences.setMockInitialValues({});
    BtThemeChoice.choice.value = BtThemeChoice.dark;
    BtResourceMode.low.value = false;
  });

  testWidgets(
      'sub-screen AppBar title and back button sit below the header, '
      'never overlapped', (t) async {
    _setView(t, 414);
    final navKey = GlobalKey<NavigatorState>();
    final playerUp = ValueNotifier<bool>(false);
    await t.pumpWidget(_shell(navigatorKey: navKey, playerUp: playerUp));
    // Let the one opening glide finish; header is static after.
    await t.pump(const Duration(milliseconds: 400));
    await t.pump(const Duration(milliseconds: 900));
    expect(t.takeException(), isNull);

    final header = t.getRect(find.byKey(const ValueKey('bt-header-row')));
    expect(header.height, 102); // safe top 44 + 58
    expect(header.bottom, 102);

    final appBar = t.getRect(find.byType(AppBar));
    expect(appBar.top, greaterThanOrEqualTo(header.bottom),
        reason: 'AppBar has its own space below the header row');
    expect(appBar.top, closeTo(header.bottom, 0.5),
        reason: 'no double safe-top inset under the header');

    final title = t.getRect(find.text('Audio Engine & Boost'));
    expect(title.top, greaterThanOrEqualTo(header.bottom),
        reason: 'title start/end cannot be covered by logo/controls');

    final back = t.getRect(find.byKey(const ValueKey('sub-back-button')));
    expect(back.top, greaterThanOrEqualTo(header.bottom),
        reason: 'back button fully below the header row');

    final logo = t.getRect(find.byKey(const ValueKey('bt-lockup-corner')));
    expect(logo.bottom, lessThanOrEqualTo(back.top));
    expect(logo.left, 14);

    // All three mode buttons + RAM chip live inside the row.
    for (final key in [
      'theme-light-button',
      'theme-dark-button',
      'theme-system-button',
      'ram-chip',
    ]) {
      final rect = t.getRect(find.byKey(ValueKey(key)));
      expect(rect.top, greaterThanOrEqualTo(44), reason: key);
      expect(rect.bottom, lessThanOrEqualTo(header.bottom), reason: key);
      expect(rect.right, lessThanOrEqualTo(414), reason: key);
    }
  });

  testWidgets('header row fits 414 / 390 / 360 widths, no overflow', (t) async {
    for (final width in [414.0, 390.0, 360.0]) {
      OpeningLockup.debugResetOpening();
      _setView(t, width);
      final navKey = GlobalKey<NavigatorState>();
      final playerUp = ValueNotifier<bool>(false);
      await t.pumpWidget(_shell(
        navigatorKey: navKey,
        playerUp: playerUp,
        reduce: true,
      ));
      await t.pump();
      expect(t.takeException(), isNull, reason: 'width $width');
      final logo = t.getRect(find.byKey(const ValueKey('bt-lockup-corner')));
      final ram = t.getRect(find.byKey(const ValueKey('ram-chip')));
      expect(logo.left, 14, reason: 'width $width');
      expect(ram.right, lessThanOrEqualTo(width), reason: 'width $width');
      expect(logo.right, lessThan(ram.left),
          reason: 'lockup and controls never collide at $width');
      for (final key in [
        'theme-light-button',
        'theme-dark-button',
        'theme-system-button',
      ]) {
        final rect = t.getRect(find.byKey(ValueKey(key)));
        expect(rect.width, 36, reason: '$key at $width');
        expect(rect.height, 36, reason: '$key at $width');
      }
      await t.pumpWidget(const SizedBox());
    }

    // Large text scale at the narrowest width: the RAM label
    // grows, controls scale down to fit — no overflow, no
    // collision with the lockup.
    OpeningLockup.debugResetOpening();
    _setView(t, 360);
    t.platformDispatcher.textScaleFactorTestValue = 2.0;
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    final navKey = GlobalKey<NavigatorState>();
    final playerUp = ValueNotifier<bool>(false);
    await t.pumpWidget(_shell(
      navigatorKey: navKey,
      playerUp: playerUp,
      reduce: true,
    ));
    await t.pump();
    expect(t.takeException(), isNull);
    final logo = t.getRect(find.byKey(const ValueKey('bt-lockup-corner')));
    final ram = t.getRect(find.byKey(const ValueKey('ram-chip')));
    expect(ram.right, lessThanOrEqualTo(360));
    expect(logo.right, lessThan(ram.left));
  });

  testWidgets(
      'header collapses to 0 while the player sheet is up and '
      'returns static', (t) async {
    _setView(t, 414);
    final navKey = GlobalKey<NavigatorState>();
    final playerUp = ValueNotifier<bool>(false);
    await t.pumpWidget(_shell(
      navigatorKey: navKey,
      playerUp: playerUp,
      reduce: true,
    ));
    await t.pump();
    expect(
        t.getRect(find.byKey(const ValueKey('header-collapse'))).height, 102);
    expect(t.getRect(find.byType(AppBar)).top, 102);

    playerUp.value = true;
    await t.pump();
    expect(t.takeException(), isNull);
    expect(t.getRect(find.byKey(const ValueKey('header-collapse'))).height, 0,
        reason: 'player sheet gets the full height');
    expect(t.getRect(find.byType(AppBar)).top, 0,
        reason: 'content expands to the top under the player');

    playerUp.value = false;
    await t.pump();
    expect(
        t.getRect(find.byKey(const ValueKey('header-collapse'))).height, 102);
    expect(t.getRect(find.byType(AppBar)).top, 102);
    // Logo back in its corner, static: no glide replay.
    expect(find.byType(AnimatedPositioned), findsNothing);
    expect(t.getTopLeft(find.byKey(const ValueKey('bt-lockup-corner'))),
        const Offset(14, 50));

    // Non-reduced motion: the collapse is a short animation, not
    // an instant jump (content settles as the sheet slides).
    await t.pumpWidget(_shell(navigatorKey: navKey, playerUp: playerUp));
    await t.pump();
    playerUp.value = true;
    await t.pump(); // frame that starts the animation
    await t.pump(const Duration(milliseconds: 110));
    final mid = t.getRect(find.byKey(const ValueKey('header-collapse'))).height;
    expect(mid, greaterThan(0));
    expect(mid, lessThan(102));
    await t.pump(const Duration(milliseconds: 300));
    expect(t.takeException(), isNull);
    expect(t.getRect(find.byKey(const ValueKey('header-collapse'))).height, 0);
  });

  testWidgets('RAM chip opens its sheet through the app Navigator', (t) async {
    _setView(t, 414);
    final navKey = GlobalKey<NavigatorState>();
    final playerUp = ValueNotifier<bool>(false);
    await t.pumpWidget(_shell(
      navigatorKey: navKey,
      playerUp: playerUp,
      reduce: true,
    ));
    await t.pump();
    // The header context is above the Navigator; without the
    // navigator key this tap threw instead of presenting.
    await t.tap(find.byKey(const ValueKey('ram-chip')));
    await t.pump();
    await t.pump(const Duration(milliseconds: 400));
    expect(t.takeException(), isNull);
    expect(find.text('Memory'), findsOneWidget);
    expect(find.text('Clear cache'), findsOneWidget);
    // Sheet lives inside the Navigator, below the header row.
    final sheetTop = t.getTopLeft(find.text('Memory')).dy;
    expect(sheetTop, greaterThan(102));
    navKey.currentState!.pop();
    await t.pumpAndSettle();
    expect(find.text('Clear cache'), findsNothing);
  });
}
