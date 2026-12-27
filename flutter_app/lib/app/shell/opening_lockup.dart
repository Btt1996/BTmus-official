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

/// Btmus opening + permanent chrome header (Ahmed items 1/14/18,
/// 2026-12-25).
///
/// The BT lockup starts centred over a curtain, glides to the top-left
/// corner and STAYS: logo with "by Taboubi Ahmed ©" small beneath it,
/// inside the logo's own frame (beginning/end aligned), NO coloured
/// lines, no band, no separating line — it melts into the screen
/// (transparent, ink follows the effective brightness). Total height
/// stays well under 10% of the screen. The shell hides it only while
/// the fullscreen player sheet is up (see app.dart observer).
///
/// Top-right (item 18): a drawn sun/moon theme control (dark / light /
/// system, wired to [BtThemeChoice]) and, beside it, a drawn RAM chip
/// showing live memory use, refreshed every 3 s, paused in
/// light-on-resources mode; tapping it offers clear-cache.
class OpeningLockup extends StatefulWidget {
  const OpeningLockup(
      {super.key,
      this.glideDelay = const Duration(milliseconds: 350),
      this.curtain = true});

  /// Fix 2 (Ahmed 2026-12-27): the opening glide plays ONCE per app
  /// run. The shell hides this header over the fullscreen player
  /// with Visibility(maintainState: false), which unmounts it; on
  /// return a fresh State replayed centre -> corner, so the logo
  /// moved when switching screens. This flag survives remounts:
  /// after the first settle the corner lockup renders static
  /// (plain Positioned, no AnimatedPositioned/AnimatedSwitcher)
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
    if (MediaQuery.disableAnimationsOf(context) ||
        BtResourceMode.low.value) {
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
    final size = MediaQuery.sizeOf(context);
    final safe = MediaQuery.paddingOf(context);
    final top = safe.top + 6;
    final cornerLeft = safe.left + 14;
    final light = Theme.of(context).brightness == Brightness.light;
    // Plain Stack, NOT Positioned.fill: caller owns positioning.
    // Returning Positioned from here broke when wrapped in
    // IgnorePointer/Visibility (ParentDataWidget -> grey error veil).
    return Stack(
        children: [
          // Item 7 (Ahmed 2026-12-27): no top board/bar. The lockup
          // and moon/RAM float pinned over scrolling content; this
          // soft fluid fade (field colour dissolving to transparent)
          // is the only thing behind them, so text scrolling under
          // fades softly — never a hard two-colour split, never a
          // boundary crossing text. Pointer-transparent.
          if (settled)
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              height: safe.top + 92,
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      stops: const [0, 0.55, 1],
                      colors: [
                        (light
                                ? const Color(0xFF84A7C0)
                                : const Color(0xFF052138))
                            .withValues(alpha: 0.52),
                        (light
                                ? const Color(0xFF84A7C0)
                                : const Color(0xFF052138))
                            .withValues(alpha: 0.26),
                        (light
                                ? const Color(0xFF84A7C0)
                                : const Color(0xFF052138))
                            .withValues(alpha: 0),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          if (_static || reduce)
            // Settled for good: plain Positioned, no animation
            // widgets at all — tab switches, scroll, rebuilds and
            // remounts cannot move the logo.
            Positioned(
              left: cornerLeft,
              top: top,
              width: 96,
              child: IgnorePointer(
                child: Align(
                  alignment: Alignment.topLeft,
                  child: _Lockup(compact: true, light: light),
                ),
              ),
            )
          else
            AnimatedPositioned(
              duration: const Duration(milliseconds: 800),
              curve: Curves.easeOutCubic,
              left: settled ? cornerLeft : size.width / 2 - 115,
              top: settled ? top : size.height / 2 - 55,
              width: settled ? 96 : 230,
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
          // Item 18 top-right controls, only once settled so the
          // opening composition stays clean.
          Positioned(
            top: top,
            right: safe.right + 10,
            child: AnimatedOpacity(
              opacity: settled ? 1.0 : 0.0,
              duration:
                  reduce ? Duration.zero : const Duration(milliseconds: 400),
              child: IgnorePointer(
                ignoring: !settled,
                child: _TopRightControls(light: light),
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
    final w = height * 900 / 431;
    return SizedBox(
      width: w,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          logo,
          const SizedBox(height: 2),
          FittedBox(
            fit: BoxFit.fitWidth,
            child: Text(
              'Taboubi Ahmed',
              maxLines: 1,
              style: TextStyle(
                fontFamily: 'Inter',
                fontSize: 10,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.4,
                decoration: TextDecoration.none,
                color: light
                    ? const Color(0xFF141413)
                    : const Color(0xFFFAF9F5),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Item 18: theme (sun/moon) + RAM, top-right, melted into the screen
/// (no container, no band). Drawn icons only.
class _TopRightControls extends StatefulWidget {
  const _TopRightControls({required this.light});
  final bool light;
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
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (sheetContext) => _RamSheet(
        rssBytes: _rssBytes,
        light: widget.light,
      ),
    );
    _readRss();
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<String>(
      valueListenable: BtThemeChoice.choice,
      builder: (context, choice, _) {
        final kind = switch (choice) {
          'light' => _ChromeIconKind.sun,
          'system' => _ChromeIconKind.system,
          _ => _ChromeIconKind.moon,
        };
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Semantics(
              button: true,
              // Fix 3: one tap cycles moon -> sun -> half-and-half.
              label:
                  'Theme: $choice. Tap for ${BtThemeChoice.nextChoice(choice)}',
              child: InkWell(
                onTap: () {
                  HapticFeedback.selectionClick();
                  unawaited(BtThemeChoice.cycle());
                },
                borderRadius: BorderRadius.circular(999),
                child: Padding(
                  padding: const EdgeInsets.all(9),
                  // Real drawn icon per state (Ahmed: no emoji, no
                  // glyph, no icon-font substitute).
                  child: CustomPaint(
                    size: const Size(23, 23),
                    painter: _ChromeIconPainter(kind: kind, color: _ink),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 2),
            Semantics(
              button: true,
              label: 'Memory use $_ramLabel. Tap for cache options',
              child: InkWell(
                onTap: _openRamSheet,
                borderRadius: BorderRadius.circular(999),
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.memory_rounded, size: 20, color: _ink),
                      const SizedBox(width: 5),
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

/// Drawn theme icons (Ahmed fix 3: real drawn icon per state, never
/// emoji/glyph/icon-font). Moon = thick crescent (~75% moon, never
/// a full disc), sun = disc with rays, system = half crescent moon
/// (left) / half sun with rays (right).
class _ChromeIconPainter extends CustomPainter {
  const _ChromeIconPainter({required this.kind, required this.color});
  final _ChromeIconKind kind;
  final Color color;

  /// Crescent: outer disc minus an offset bite disc. The small
  /// offset keeps ~75% of the moon — a fat crescent, not a sliver
  /// and not a full moon.
  Path _crescent(Offset c, double r) {
    final outer = Path()
      ..addOval(Rect.fromCircle(center: c, radius: r * 0.86));
    final bite = Path()
      ..addOval(Rect.fromCircle(
        center: c + Offset(r * 0.46, -r * 0.34),
        radius: r * 0.70,
      ));
    return Path.combine(PathOperation.difference, outer, bite);
  }

  void _sun(Canvas canvas, Offset c, double r, Paint fill, Paint ray,
      {bool rightHalfOnly = false}) {
    canvas.drawCircle(c, r * 0.40, fill);
    for (var i = 0; i < 8; i++) {
      final a = i * math.pi / 4;
      // Right half keeps the rays pointing right/up-right/down-right
      // (and the verticals, clipped by the caller's half clip).
      if (rightHalfOnly && math.cos(a) < -0.01) continue;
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
        // Left half: crescent moon. Right half: sun. One vertical
        // seam through the centre so it reads half-and-half.
        canvas.save();
        canvas.clipRect(Rect.fromLTRB(0, 0, c.dx, size.height));
        canvas.drawPath(_crescent(c, r), fill);
        canvas.restore();
        canvas.save();
        canvas.clipRect(Rect.fromLTRB(c.dx, 0, size.width, size.height));
        _sun(canvas, c, r, fill, ray, rightHalfOnly: true);
        canvas.restore();
    }
  }

  @override
  bool shouldRepaint(_ChromeIconPainter old) =>
      old.kind != kind || old.color != color;
}
