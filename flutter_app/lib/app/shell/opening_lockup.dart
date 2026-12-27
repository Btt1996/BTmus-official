import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:btmu/app/perf/resource_mode.dart';
import 'package:btmu/app/theme/font_scope.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

/// BTmus opening + permanent chrome header (Ahmed items 1/14/18,
/// 2026-12-25; audit items 5/6/7, 2026-12-27).
///
/// RESERVED header row, not an overlay: app.dart places this widget
/// in a Column ABOVE the Navigator, so sub-screen AppBars (back
/// button + title) get their own separate space below it and can
/// never be covered by the logo or the controls — the old floating
/// overlay hid exactly those. The row itself is fully transparent
/// (the living sea / cover field shows through): NO board, NO band,
/// NO line, NO fade. Height is the top safe inset +
/// [headerContentHeight]; content below never scrolls under it.
/// The shell collapses the row to height 0 only while the
/// fullscreen player sheet is up (see app.dart observer), so the
/// player stays fullscreen.
///
/// The BT lockup starts centred, glides once to the top-left corner
/// of the row and STAYS static forever (logo ~84 wide with
/// "Taboubi Ahmed" small beneath it, exactly the logo's width).
///
/// Top-right: THREE separate drawn mode buttons — sun = light,
/// moon = dark, half-filled circle = custom (system) — wired to
/// [BtThemeChoice.setChoice] and persisted there, the selected one
/// on a filled oily disc; beside them the RAM chip showing live
/// memory use, refreshed every 3 s, paused in light-on-resources
/// mode; tapping it offers clear-cache.
class OpeningLockup extends StatefulWidget {
  const OpeningLockup(
      {super.key,
      this.glideDelay = const Duration(milliseconds: 350),
      this.curtain = true,
      this.navigatorKey});

  /// Header row content height below the top safe inset. The row's
  /// total height is `MediaQuery.padding.top + headerContentHeight`.
  static const double headerContentHeight = 58;

  /// The header lives in MaterialApp.builder, ABOVE the Navigator,
  /// so its own context has no Navigator ancestor: the RAM sheet
  /// must be shown through the app Navigator (which also puts the
  /// sheet below the header row, as intended). Null in isolated
  /// widget tests, where the header sits inside a Navigator already
  /// and its own context is used.
  final GlobalKey<NavigatorState>? navigatorKey;

  /// Fix 2 (Ahmed 2026-12-27): the opening glide plays ONCE per app
  /// run. This flag survives remounts (the header row collapses
  /// over the fullscreen player and any remount must not replay
  /// centre -> corner): after the first settle the corner lockup
  /// renders static — no AnimatedPositioned/AnimatedSwitcher —
  /// forever, whatever tab/screen is shown. Opening unchanged.
  static bool _openingPlayed = false;

  @visibleForTesting
  static void debugResetOpening() => _openingPlayed = false;
  final Duration glideDelay;

  /// The curtain that hides the app until the BT animation has
  /// played. Tests can pass false to render just the lockup.
  final bool curtain;
  @override
  State<OpeningLockup> createState() => _OpeningLockupState();
}

class _OpeningLockupState extends State<OpeningLockup> {
  bool _settled = OpeningLockup._openingPlayed;

  /// True once the glide has finished (or on any remount after it):
  /// the logo is then plain-positioned and can never animate again.
  bool _static = OpeningLockup._openingPlayed;
  Timer? _timer;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      try {
        FontScope.load(ProviderScope.containerOf(context));
      } on StateError {
        // No ProviderScope above (isolated widget tests): the saved
        // font scope simply stays at its default.
      }
    });
    if (!_settled) {
      _timer = Timer(widget.glideDelay, () {
        OpeningLockup._openingPlayed = true;
        if (mounted) setState(() => _settled = true);
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Reduced motion settles instantly; record it as played so
    // turning animations back on cannot replay the glide.
    if (MediaQuery.disableAnimationsOf(context) || BtResourceMode.low.value) {
      // Minimal experience: no opening glide, logo starts settled.
      OpeningLockup._openingPlayed = true;
      _settled = true;
      _static = true;
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reduce =
        MediaQuery.disableAnimationsOf(context) || BtResourceMode.low.value;
    final settled = _settled || reduce;
    final isStatic = _static || reduce;
    final size = MediaQuery.sizeOf(context);
    final safe = MediaQuery.paddingOf(context);
    final top = safe.top + 6;
    final cornerLeft = safe.left + 14;
    final light = Theme.of(context).brightness == Brightness.light;
    final controls = _TopRightControls(
      light: light,
      navigatorKey: widget.navigatorKey,
    );
    // Reserved transparent header ROW (audit 5/6): [lockup] ...
    // [sun][moon][custom][RAM]. No decoration at all — the sea /
    // field behind the shell Column shows through. The lockup slot
    // keeps its width during the opening glide (placeholder), so
    // the row geometry never changes when the logo lands.
    final headerRow = SizedBox(
      key: const ValueKey('bt-header-row'),
      height: safe.top + OpeningLockup.headerContentHeight,
      child: Padding(
        padding: EdgeInsets.fromLTRB(cornerLeft, top, safe.right + 10, 0),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: _Lockup.compactWidth,
              child: isStatic
                  // Settled for good: plain static lockup, no
                  // animation widgets at all — tab switches,
                  // scroll, rebuilds and remounts cannot move it.
                  ? IgnorePointer(
                      child: _Lockup(compact: true, light: light),
                    )
                  : const SizedBox.shrink(),
            ),
            // Top-right controls fade in once settled so the
            // opening composition stays clean; static afterwards.
            // Expanded + scaleDown: at large text scales the RAM
            // label grows; the controls shrink to fit the row
            // instead of overflowing it or colliding with the
            // lockup. At normal scale nothing is scaled.
            Expanded(
              child: Align(
                alignment: Alignment.topRight,
                child: Padding(
                  padding: const EdgeInsets.only(top: 5),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerRight,
                    child: isStatic
                        ? controls
                        : AnimatedOpacity(
                            opacity: settled ? 1.0 : 0.0,
                            duration: reduce
                                ? Duration.zero
                                : const Duration(milliseconds: 400),
                            child: IgnorePointer(
                              ignoring: !settled,
                              child: controls,
                            ),
                          ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
    if (isStatic) return headerRow;
    // Opening only: the big logo starts screen-centre and glides
    // into the row's corner slot. It paints outside the row's
    // bounds (Clip.none) over the content below, exactly like the
    // old overlay did, but only for this one glide; the row space
    // is reserved from the first frame, so nothing underneath
    // shifts when it lands. Coordinates are screen coordinates
    // because the header row sits at the very top of the shell.
    return Stack(
      clipBehavior: Clip.none,
      children: [
        headerRow,
        AnimatedPositioned(
          duration: const Duration(milliseconds: 800),
          curve: Curves.easeOutCubic,
          left: settled ? cornerLeft : size.width / 2 - 115,
          top: settled ? top : size.height / 2 - 55,
          width: settled ? _Lockup.compactWidth : 230,
          onEnd: () {
            if (settled && mounted) setState(() => _static = true);
          },
          child: IgnorePointer(
            child: Align(
              alignment: Alignment.topLeft,
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 500),
                child: KeyedSubtree(
                  key: ValueKey(settled),
                  child: _Lockup(compact: settled, light: light),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _Lockup extends StatelessWidget {
  const _Lockup({required this.compact, required this.light});
  final bool compact;
  final bool light;

  /// Compact logo width: 40 tall at the mark's 900x431 ratio.
  static const double compactWidth = 40 * 900 / 431;

  String get _logo => light
      ? 'assets/images/bt_logo_black.png'
      : 'assets/images/bt_logo_white.png';

  @override
  Widget build(BuildContext context) {
    // Ahmed 2026-12-25: intro/splash is the BT LOGO ONLY — the real
    // split-B/bold-T mark, no typed BT, no by-line text, no icon.
    // Compact corner keeps the same mark, smaller.
    final height = compact ? 40.0 : 110.0;
    final logo = Image.asset(
      _logo,
      key: ValueKey(compact ? 'bt-lockup-corner' : 'bt-lockup-centre'),
      height: height,
      width: height * 900 / 431,
      // Decode at display size, never the native sheet (item 12).
      cacheWidth: (height * 900 / 431 * 3).round(),
      fit: BoxFit.contain,
      gaplessPlayback: true,
      // Logo must never be an empty intro: if the asset ever fails,
      // draw the BT mark as text in ivory instead of nothing.
      errorBuilder: (_, __, ___) => Text(
        'BT',
        style: TextStyle(
          fontFamily: 'Inter',
          fontSize: height * 0.72,
          fontWeight: FontWeight.w800,
          color: light ? const Color(0xFF141413) : const Color(0xFFFAF9F5),
          height: 1,
        ),
      ),
    );
    if (!compact) return logo; // intro: BT logo ONLY
    // Corner (U9/U14): "Taboubi Ahmed" small under BT, exactly the
    // logo's width, integrated — no band, no separate area.
    // Total height 40 + 2 + 10 = 52, so with the row's 6 top offset
    // the lockup ends exactly at the reserved row's bottom edge
    // (headerContentHeight 58) and never touches content below.
    final w = height * 900 / 431;
    return SizedBox(
      width: w,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          logo,
          const SizedBox(height: 2),
          SizedBox(
            height: 10,
            child: FittedBox(
              fit: BoxFit.fitWidth,
              alignment: Alignment.topCenter,
              child: Text(
                'Taboubi Ahmed',
                maxLines: 1,
                style: TextStyle(
                  fontFamily: 'Inter',
                  fontSize: 10,
                  fontWeight: FontWeight.w600,
                  letterSpacing: 0.4,
                  decoration: TextDecoration.none,
                  color:
                      light ? const Color(0xFF141413) : const Color(0xFFFAF9F5),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Audit item 7: THREE separate mode buttons (sun = light, moon =
/// dark, half-filled circle = custom/system) + RAM chip, top-right
/// of the reserved header row. No container, no band; the selected
/// mode sits on a filled oily disc, the others are muted ink.
/// Drawn icons only.
class _TopRightControls extends StatefulWidget {
  const _TopRightControls({required this.light, this.navigatorKey});
  final bool light;
  final GlobalKey<NavigatorState>? navigatorKey;
  @override
  State<_TopRightControls> createState() => _TopRightControlsState();
}

class _TopRightControlsState extends State<_TopRightControls> {
  Timer? _ramTimer;
  int? _rssBytes;

  Color get _ink =>
      widget.light ? const Color(0xFF052138) : const Color(0xFFFAF9F5);

  @override
  void initState() {
    super.initState();
    BtResourceMode.low.addListener(_syncRamTimer);
    _syncRamTimer();
  }

  @override
  void dispose() {
    BtResourceMode.low.removeListener(_syncRamTimer);
    _ramTimer?.cancel();
    super.dispose();
  }

  /// Cheap readout: one RSS read every 3 s, paused entirely in
  /// light-on-resources mode (item 16/18).
  void _syncRamTimer() {
    _ramTimer?.cancel();
    _ramTimer = null;
    _readRss(); // always one read: chip must never sit at — MB (U3)
    if (BtResourceMode.low.value) return;
    _ramTimer = Timer.periodic(
      const Duration(seconds: 3),
      (_) => _readRss(),
    );
  }

  void _readRss() {
    try {
      final rss = ProcessInfo.currentRss;
      if (mounted && rss != _rssBytes) setState(() => _rssBytes = rss);
    } catch (_) {
      // Platform without RSS (tests/web): chip shows a dash, no crash.
    }
  }

  String get _ramLabel {
    final rss = _rssBytes;
    if (rss == null) return '— MB';
    return '${(rss / (1024 * 1024)).round()} MB';
  }

  Future<void> _openRamSheet() async {
    _readRss();
    // The header is above the Navigator (MaterialApp.builder), so
    // this context alone cannot present a sheet; go through the
    // app Navigator when the shell gave us its key. The sheet then
    // lives inside the Navigator, below the header row.
    final sheetContext = widget.navigatorKey?.currentContext ?? context;
    await showModalBottomSheet<void>(
      context: sheetContext,
      backgroundColor: Colors.transparent,
      builder: (sheetContext) => _RamSheet(
        rssBytes: _rssBytes,
        light: widget.light,
      ),
    );
    _readRss();
  }

  /// One 36px mode button. Selected: filled oily disc (deep blue
  /// flowing to crimson at the rim, BT oil family) with ivory ink;
  /// unselected: no disc, muted ink. Symbol only on screen; the
  /// semantic label names the mode and its selected state.
  Widget _modeButton({
    required String choiceValue,
    required String keyName,
    required String label,
    required _ChromeIconKind kind,
    required bool selected,
  }) {
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      child: InkWell(
        key: ValueKey(keyName),
        onTap: () {
          HapticFeedback.selectionClick();
          unawaited(BtThemeChoice.setChoice(choiceValue));
        },
        customBorder: const CircleBorder(),
        child: Container(
          width: 36,
          height: 36,
          decoration: selected
              ? const BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    stops: [0, 0.62, 1],
                    colors: [
                      Color(0xFF14648F),
                      Color(0xFF052138),
                      Color(0xFF8B192E),
                    ],
                  ),
                )
              : null,
          child: Center(
            child: CustomPaint(
              size: const Size(20, 20),
              painter: _ChromeIconPainter(
                kind: kind,
                color: selected
                    ? const Color(0xFFFAF9F5)
                    : _ink.withValues(alpha: 0.55),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<String>(
      valueListenable: BtThemeChoice.choice,
      builder: (context, choice, _) {
        final selected = BtThemeChoice.normalize(choice);
        // Material ancestor for the InkWells: the header sits in
        // MaterialApp.builder above the Navigator, where no route
        // Scaffold provides one. Transparency keeps the row melted
        // into the sea — no board appears.
        return Material(
          type: MaterialType.transparency,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              _modeButton(
                choiceValue: BtThemeChoice.light,
                keyName: 'theme-light-button',
                label: 'Light mode',
                kind: _ChromeIconKind.sun,
                selected: selected == BtThemeChoice.light,
              ),
              _modeButton(
                choiceValue: BtThemeChoice.dark,
                keyName: 'theme-dark-button',
                label: 'Dark mode',
                kind: _ChromeIconKind.moon,
                selected: selected == BtThemeChoice.dark,
              ),
              _modeButton(
                choiceValue: BtThemeChoice.system,
                keyName: 'theme-system-button',
                label: 'Custom (system) mode',
                kind: _ChromeIconKind.system,
                selected: selected == BtThemeChoice.system,
              ),
              const SizedBox(width: 2),
              Semantics(
                button: true,
                label: 'Memory use $_ramLabel. Tap for cache options',
                child: InkWell(
                  key: const ValueKey('ram-chip'),
                  onTap: _openRamSheet,
                  borderRadius: BorderRadius.circular(999),
                  child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.memory_rounded, size: 19, color: _ink),
                        const SizedBox(width: 4),
                        Text(
                          _ramLabel,
                          style: TextStyle(
                            fontFamily: 'Inter',
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            decoration: TextDecoration.none,
                            color: _ink.withValues(alpha: 0.9),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// RAM detail + clear cache. Clearing is real and safe: decoded
/// images leave the image cache, and temp cover/artwork/thumb files
/// are deleted. Library artwork files are NOT touched — they are the
/// user's covers, not cache.
class _RamSheet extends StatefulWidget {
  const _RamSheet({required this.rssBytes, required this.light});
  final int? rssBytes;
  final bool light;
  @override
  State<_RamSheet> createState() => _RamSheetState();
}

class _RamSheetState extends State<_RamSheet> {
  bool _clearing = false;
  String? _result;

  Future<void> _clearCache() async {
    setState(() {
      _clearing = true;
      _result = null;
    });
    var removed = 0;
    try {
      final cache = PaintingBinding.instance.imageCache;
      cache.clear();
      cache.clearLiveImages();
    } catch (_) {}
    try {
      final temp = await getTemporaryDirectory();
      await for (final entry in temp.list(followLinks: false)) {
        final name =
            entry.path.split(Platform.pathSeparator).last.toLowerCase();
        if (name.contains('cover') ||
            name.contains('artwork') ||
            name.contains('thumb')) {
          try {
            await entry.delete(recursive: true);
            removed++;
          } catch (_) {}
        }
      }
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _clearing = false;
      _result = removed == 0
          ? 'Image cache cleared.'
          : 'Image cache cleared, $removed temp cover file(s) removed.';
    });
  }

  @override
  Widget build(BuildContext context) {
    final ink =
        widget.light ? const Color(0xFF052138) : const Color(0xFFFAF9F5);
    final rss = widget.rssBytes;
    final imageBytes = PaintingBinding.instance.imageCache.currentSizeBytes;
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      padding: const EdgeInsets.fromLTRB(22, 20, 22, 22),
      decoration: BoxDecoration(
        color: widget.light ? const Color(0xFFF3EDDD) : const Color(0xFF052138),
        borderRadius: BorderRadius.circular(28),
        border: Border.all(color: ink.withValues(alpha: 0.16)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Memory',
              style: TextStyle(
                  fontFamily: 'Inter',
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                  color: ink)),
          const SizedBox(height: 8),
          Text(
            rss == null
                ? 'Memory use is not available on this device.'
                : 'Btmus is using ${(rss / (1024 * 1024)).toStringAsFixed(0)} MB of RAM. '
                    'Decoded covers hold ${(imageBytes / (1024 * 1024)).toStringAsFixed(1)} MB of it.',
            style: TextStyle(
                fontFamily: 'Inter',
                fontSize: 13.5,
                height: 1.45,
                color: ink.withValues(alpha: 0.82)),
          ),
          if (_result != null) ...[
            const SizedBox(height: 10),
            Text(_result!,
                style: TextStyle(
                    fontFamily: 'Inter',
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: ink)),
          ],
          const SizedBox(height: 18),
          SizedBox(
            width: double.infinity,
            child: FilledButton(
              onPressed: _clearing ? null : _clearCache,
              child: Text(_clearing ? 'Clearing…' : 'Clear cache'),
            ),
          ),
        ],
      ),
    );
  }
}

enum _ChromeIconKind { sun, moon, system }

/// Drawn mode icons (never emoji/glyph/icon-font). Sun = disc with
/// rays (light), moon = thick crescent (~75% moon, never a full
/// disc; dark), system/custom = a ring whose left half is filled
/// — the classic auto/contrast mark, distinct from both sun and
/// moon at 20px (the old half-moon/half-sun only existed as the
/// single cycling button Ahmed rejected).
class _ChromeIconPainter extends CustomPainter {
  const _ChromeIconPainter({required this.kind, required this.color});
  final _ChromeIconKind kind;
  final Color color;

  /// Crescent: outer disc minus an offset bite disc. The small
  /// offset keeps ~75% of the moon — a fat crescent, not a sliver
  /// and not a full moon.
  Path _crescent(Offset c, double r) {
    final outer = Path()..addOval(Rect.fromCircle(center: c, radius: r * 0.86));
    final bite = Path()
      ..addOval(Rect.fromCircle(
        center: c + Offset(r * 0.46, -r * 0.34),
        radius: r * 0.70,
      ));
    return Path.combine(PathOperation.difference, outer, bite);
  }

  void _sun(Canvas canvas, Offset c, double r, Paint fill, Paint ray) {
    canvas.drawCircle(c, r * 0.40, fill);
    for (var i = 0; i < 8; i++) {
      final a = i * math.pi / 4;
      final dir = Offset(math.cos(a), math.sin(a));
      canvas.drawLine(c + dir * r * 0.58, c + dir * r * 0.90, ray);
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero);
    final r = size.width / 2;
    final fill = Paint()..color = color;
    final ray = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = size.width * 0.095
      ..strokeCap = StrokeCap.round;
    switch (kind) {
      case _ChromeIconKind.sun:
        _sun(canvas, c, r, fill, ray);
      case _ChromeIconKind.moon:
        canvas.drawPath(_crescent(c, r), fill);
      case _ChromeIconKind.system:
        // Custom/system: ring with the left half filled. The
        // filled semicircle is drawn first, then the ring stroke
        // over it, so the outline stays one clean circle.
        final ringRadius = r * 0.78;
        canvas.drawArc(
          Rect.fromCircle(center: c, radius: ringRadius),
          math.pi / 2, // start at the bottom…
          math.pi, // …sweep through the left side to the top
          true,
          fill,
        );
        canvas.drawCircle(
          c,
          ringRadius,
          Paint()
            ..color = color
            ..style = PaintingStyle.stroke
            ..strokeWidth = size.width * 0.09,
        );
    }
  }

  @override
  bool shouldRepaint(_ChromeIconPainter old) =>
      old.kind != kind || old.color != color;
}
