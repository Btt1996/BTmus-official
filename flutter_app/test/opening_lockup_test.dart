import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:btmu/app/shell/opening_lockup.dart';

void main() {
  // The opening glide plays once per app run (fix 2); each test
  // that wants the opening must reset that latch first.
  setUp(OpeningLockup.debugResetOpening);
  testWidgets('lockup starts centre then glides to corner and stays',
      (t) async {
    await t.pumpWidget(const MaterialApp(
        home: Scaffold(
            body: Stack(
                children: [Positioned.fill(child: OpeningLockup())]))));
    expect(find.byKey(const ValueKey('bt-lockup-centre')), findsOneWidget);
    // Intro: BT logo ONLY, no by-line.
    expect(find.textContaining('Taboubi Ahmed'), findsNothing);
    await t.pump(const Duration(milliseconds: 400));
    await t.pump(const Duration(milliseconds: 900));
    expect(find.byKey(const ValueKey('bt-lockup-corner')), findsOneWidget);
    // Corner (U9/U14): Taboubi Ahmed small under BT, logo width.
    expect(find.textContaining('Taboubi Ahmed'), findsOneWidget);
    expect(find.byType(Image), findsOneWidget);
  });

  testWidgets('reduce motion: corner immediately', (t) async {
    await t.pumpWidget(const MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(disableAnimations: true),
        child: Scaffold(
            body: Stack(
                children: [Positioned.fill(child: OpeningLockup())])),
      ),
    ));
    expect(find.byKey(const ValueKey('bt-lockup-corner')), findsOneWidget);
  });

  testWidgets('lockup never blocks touches to content under it', (t) async {
    var taps = 0;
    await t.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Stack(children: [
      Center(
          child: ElevatedButton(
              onPressed: () => taps++, child: const Text('under'))),
      const Positioned.fill(child: OpeningLockup()),
    ]))));
    await t.tap(find.text('under'), warnIfMissed: false);
    await t.pump();
    expect(taps, 1);
  });

  // Regression 2026-12-25: OpeningLockup returned Positioned.fill
  // while app.dart wrapped it in IgnorePointer/Visibility inside a
  // Stack -> ParentDataWidget misuse -> release RenderErrorBox pale
  // grey veil absorbing every touch, logo never rendering. This
  // mounts the EXACT app.dart layout; on the old structure it throws.
  testWidgets('exact app layout: no ParentData error, logo, touches live',
      (t) async {
    var taps = 0;
    final playerUp = ValueNotifier<bool>(false);
    await t.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Stack(children: [
      Center(
          child: ElevatedButton(
              onPressed: () => taps++, child: const Text('under'))),
      ValueListenableBuilder<bool>(
        valueListenable: playerUp,
        builder: (context, up, _) => Positioned.fill(
          child: IgnorePointer(
            ignoring: up,
            child: Visibility(
              visible: !up,
              child: const OpeningLockup(),
            ),
          ),
        ),
      ),
    ]))));
    expect(t.takeException(), isNull);
    expect(find.byKey(const ValueKey('bt-lockup-centre')), findsOneWidget);
    await t.tap(find.text('under'), warnIfMissed: false);
    await t.pump();
    expect(taps, 1);
    playerUp.value = true;
    await t.pump();
    expect(t.takeException(), isNull);
  });

  // Fix 2 (Ahmed 2026-12-27): after the opening, the logo must not
  // move/animate when switching screens. The shell unmounts the
  // header over the fullscreen player (Visibility maintainState
  // false); a remount must render the corner lockup static at once
  // — no centre replay, no AnimatedPositioned/AnimatedSwitcher.
  testWidgets('remount after opening: corner static, no replay',
      (t) async {
    Widget app() => const MaterialApp(
        home: Scaffold(
            body: Stack(
                children: [Positioned.fill(child: OpeningLockup())])));
    await t.pumpWidget(app());
    await t.pump(const Duration(milliseconds: 400));
    await t.pump(const Duration(milliseconds: 900));
    expect(find.byKey(const ValueKey('bt-lockup-corner')), findsOneWidget);
    final cornerBefore =
        t.getTopLeft(find.byKey(const ValueKey('bt-lockup-corner')));
    await t.pumpWidget(const MaterialApp(home: Scaffold(body: SizedBox())));
    await t.pumpWidget(app());
    expect(find.byKey(const ValueKey('bt-lockup-centre')), findsNothing);
    expect(find.byKey(const ValueKey('bt-lockup-corner')), findsOneWidget);
    expect(find.byType(AnimatedPositioned), findsNothing);
    expect(find.byType(AnimatedSwitcher), findsNothing);
    expect(t.getTopLeft(find.byKey(const ValueKey('bt-lockup-corner'))),
        cornerBefore);
    await t.pump(const Duration(seconds: 2));
    expect(t.getTopLeft(find.byKey(const ValueKey('bt-lockup-corner'))),
        cornerBefore);
  });

  // Item 7 (Ahmed 2026-12-27): no top board/bar. Settled header is
  // floating logo + controls over a soft fade whose gradient ends
  // fully transparent — no opaque band, no hard colour split that
  // could pass through "Taboubi Ahmed".
  testWidgets('settled header: soft fade to transparent, no board',
      (t) async {
    await t.pumpWidget(const MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(disableAnimations: true),
        child: Scaffold(
            body: Stack(
                children: [Positioned.fill(child: OpeningLockup())])),
      ),
    ));
    expect(find.textContaining('Taboubi Ahmed'), findsOneWidget);
    final fades = t
        .widgetList<DecoratedBox>(find.byType(DecoratedBox))
        .map((d) => d.decoration)
        .whereType<BoxDecoration>()
        .where((d) => d.gradient is LinearGradient)
        .toList();
    expect(fades, isNotEmpty);
    for (final d in fades) {
      final g = d.gradient! as LinearGradient;
      expect(g.colors.last.a, 0,
          reason: 'header fade must dissolve, never end in an edge');
      expect(d.color, isNull, reason: 'no solid board colour');
    }
  });
}
