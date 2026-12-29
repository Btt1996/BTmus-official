import 'dart:ui' show Brightness;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show PaintingBinding;
import 'package:shared_preferences/shared_preferences.dart';

/// Ahmed item 12 (2026-12-27): "Minimal experience" — the Settings
/// option with exactly that name. Low animation, low consumption.
///
/// One shared switch every animated/heavy surface reads. When [low]
/// is true (Minimal experience ON):
///   * LivingSea ticker off, colours snap, raster at quarter size,
///     shader never loaded;
///   * oil buttons frozen (only play/pause keeps animating, slower —
///     Ahmed's law), flow/press/route/entrance motion instant,
///     scroll-linked item effect off, eq bars / idle cat / progress
///     shimmer static, opening glide skipped;
///   * Charbon is one static sitting frame (single extracted frame,
///     no sprite sheet resident), no ticker;
///   * cover decode halved, no blurred shadow/room blur, image cache
///     capped at [minimalImageCacheBytes] / [minimalImageCacheCount];
///   * RAM readout timer paused (one read on toggle only);
///   * Jam/cloud/connect polling slowed (see interval getters);
///   * only the selected tab screen is mounted (others unmount);
///   * fingerprint indexing reads 60 s of PCM instead of 180 s.
/// Persisted under [prefsKey] (the pre-existing low-resources key, so
/// anyone who already had it on keeps it on). Applies app-wide at
/// once: app.dart rebuilds the shell on toggle and every surface
/// either listens to [low] or reads it in build.
class BtResourceMode {
  BtResourceMode._();

  static const String prefsKey = 'bt_low_resources';

  /// The exact Settings label Ahmed asked for.
  static const String settingsLabel = 'Minimal experience';

  /// True = Minimal experience ON.
  static final ValueNotifier<bool> low = ValueNotifier<bool>(false);

  static bool get minimal => low.value;

  // -- Decoded-image cache caps (item 12 memory audit) ----------------
  // Flutter's default is 100 MB / 1000 images. On Ahmed's iPhone XS
  // Max (4 GB) that alone can push the app into memory pressure
  // during a library scroll. Covers already decode at display size
  // (btt_artwork.dart), so the visible set is a few MB; these caps
  // are headroom, not a working set. Minimal shrinks both so a long
  // scroll cannot grow RSS: evicted covers simply re-decode small.
  static const int normalImageCacheBytes = 24 * 1024 * 1024;
  static const int normalImageCacheCount = 100;
  static const int minimalImageCacheBytes = 8 * 1024 * 1024;
  static const int minimalImageCacheCount = 40;

  static int get imageCacheBytes =>
      low.value ? minimalImageCacheBytes : normalImageCacheBytes;
  static int get imageCacheCount =>
      low.value ? minimalImageCacheCount : normalImageCacheCount;

  /// Apply the caps for the current mode. Safe before runApp and in
  /// tests (binding may not exist yet in pure unit tests).
  static void applyImageCacheCaps() {
    try {
      PaintingBinding.instance.imageCache
        ..maximumSize = imageCacheCount
        ..maximumSizeBytes = imageCacheBytes;
    } catch (_) {
      // No binding yet: main() calls this again after ensureInitialized.
    }
  }

  /// Drop decoded images now (memory pressure, or entering Minimal
  /// so big normal-mode covers do not linger). Live (on-screen)
  /// images stay; they re-decode at the smaller cap when replaced.
  static void trimImageCache() {
    try {
      PaintingBinding.instance.imageCache.clear();
    } catch (_) {}
  }

  // -- Polling intervals ---------------------------------------------
  // Jam sync is the one place slower polling is felt: drift checks
  // go 2 s -> 4 s in Minimal (correction threshold is 120 ms, so a
  // check every 4 s still catches drift before it is audible as an
  // echo; the host snapshot poll goes 500 ms -> 1 s). Cloud job
  // polling doubles its backoff base and cap. Connect state
  // broadcast 2 s -> 4 s, discovery re-browse 25 s -> 50 s. The
  // Connect heartbeat (10 s, dead-after 30 s) deliberately does NOT
  // slow down: it is protocol liveness, and stretching it would
  // disconnect peers, not save meaningful memory.
  static Duration get jamHostPollInterval => low.value
      ? const Duration(seconds: 1)
      : const Duration(milliseconds: 500);
  static Duration get jamDriftCheckInterval =>
      low.value ? const Duration(seconds: 4) : const Duration(seconds: 2);
  static Duration get connectStateInterval =>
      low.value ? const Duration(seconds: 4) : const Duration(seconds: 2);
  static Duration get connectRebrowseInterval =>
      low.value ? const Duration(seconds: 50) : const Duration(seconds: 25);
  static Duration cloudPollDelay(Duration base, int doublings) {
    final start = low.value ? base * 2 : base;
    final capMs = low.value ? 30000 : 15000;
    var ms = start.inMilliseconds;
    for (var i = 0; i < doublings && ms < capMs; i++) {
      ms *= 2;
    }
    return Duration(milliseconds: ms > capMs ? capMs : ms);
  }

  static Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      low.value = prefs.getBool(prefsKey) ?? false;
    } catch (_) {
      // Never let a prefs failure kill startup.
    }
    applyImageCacheCaps();
  }

  static Future<void> setLow(bool value) async {
    final changed = low.value != value;
    low.value = value;
    applyImageCacheCaps();
    // Entering Minimal: drop the big decoded covers immediately so
    // the saving is real now, not after the cache slowly evicts.
    if (changed && value) trimImageCache();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(prefsKey, value);
    } catch (_) {}
  }
}

/// Item 12 launch guard: honest iOS crash/memory detection.
///
/// iOS gives an app no reliable "you were killed for memory" signal
/// after the fact. What BTmus CAN know: whether the previous launch
/// finished starting. A marker is written at the very start of
/// main() and cleared once the first frame has been up for a short
/// stable period (and whenever the app backgrounds cleanly). If the
/// next launch finds the marker still set, the previous launch died
/// during startup — possibly memory, possibly a crash or a force
/// quit in the first seconds; the UI says exactly that and never
/// claims a certain out-of-memory kill. The user then chooses
/// "Launch in Minimal experience" or "Launch normally" before the
/// heavy shell (sea, Charbon, Connect, tab screens) is built.
class BtLaunchGuard {
  BtLaunchGuard._();

  static const String markerKey = 'bt_launch_in_progress';
  static const String markerAtKey = 'bt_launch_started_at_ms';

  /// How long the first frame must stay up before the launch counts
  /// as finished. Short on purpose: a longer window would blame
  /// innocent force-quits on memory.
  static const Duration stablePeriod = Duration(seconds: 2);

  /// Call first in main(). Returns true when the previous launch
  /// never finished starting (marker found set). Always (re)arms
  /// the marker for this launch.
  static Future<bool> beginLaunch() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final previousUnclean = prefs.getBool(markerKey) ?? false;
      await prefs.setBool(markerKey, true);
      await prefs.setInt(
          markerAtKey, DateTime.now().millisecondsSinceEpoch);
      return previousUnclean;
    } catch (_) {
      return false;
    }
  }

  /// The launch finished (first frame + [stablePeriod], gate choice
  /// made): clear the marker so the next launch opens normally.
  static Future<void> markStable() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(markerKey, false);
    } catch (_) {}
  }

  /// Clean backgrounding is not a failed launch: clear the marker.
  /// (A crash while backgrounded with music playing is therefore
  /// not reported as a failed launch — the guard covers startup,
  /// which is what Ahmed asked about.)
  static Future<void> markBackgrounded() => markStable();

  /// Back to the foreground: re-arm so a foreground death in the
  /// first seconds after resume is also caught, then the caller
  /// clears it again after [stablePeriod].
  static Future<void> markForegrounded() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(markerKey, true);
      await prefs.setInt(
          markerAtKey, DateTime.now().millisecondsSinceEpoch);
    } catch (_) {}
  }
}

/// Counts iOS memory-pressure callbacks (didHaveMemoryPressure).
/// One callback: trim caches quietly. Repeated callbacks inside
/// [window]: the app is struggling, so suggest Minimal experience
/// (once per session — nagging helps nobody).
class BtMemoryPressure {
  BtMemoryPressure({this.window = const Duration(seconds: 60)});

  final Duration window;
  final List<DateTime> _hits = [];
  bool _suggested = false;

  /// Record one pressure callback at [now]. Returns true exactly
  /// once per session: when this is at least the second hit inside
  /// [window] and Minimal has not been suggested yet.
  bool record(DateTime now) {
    _hits.removeWhere((t) => now.difference(t) > window);
    _hits.add(now);
    if (_hits.length >= 2 && !_suggested) {
      _suggested = true;
      return true;
    }
    return false;
  }

  int get hitsInWindow => _hits.length;
}

/// Ahmed audit 2026-12-25, item 18 + fix 3 (2026-12-27): theme
/// choice from the top-right sun/moon control. Three states, tap
/// cycles dark -> light -> system -> dark:
///   * 'dark'   crescent moon — night, dark fluid background;
///   * 'light'  sun — pale fluid in-between background (never
///     bright/paper, never basic white);
///   * 'system' half moon / half sun — follows the phone's
///     brightness live (see [resolveBrightness]).
/// Stored as 'dark' | 'light' | 'system' under [prefsKey]; the
/// choice persists across restarts and applies app-wide at once
/// (app.dart resolves it into the MaterialApp theme, the
/// BttColors statics and the LivingSea brightness).
class BtThemeChoice {
  BtThemeChoice._();

  static const String prefsKey = 'bt_theme_choice';

  static const String dark = 'dark';
  static const String light = 'light';
  static const String system = 'system';

  /// Tap-cycle order (Ahmed 2026-12-29, one button in ALL themes):
  /// sun (light) -> moon (dark) -> half (system) -> sun.
  static const List<String> cycleOrder = [light, dark, system];

  static final ValueNotifier<String> choice =
      ValueNotifier<String>(dark);

  /// Any unknown / missing stored value falls back to dark, the
  /// approved BTmus look — never a crash, never a washed-out open.
  static String normalize(String? value) =>
      cycleOrder.contains(value) ? value! : dark;

  /// The state one tap moves to from [current].
  static String nextChoice(String current) {
    final i = cycleOrder.indexOf(normalize(current));
    return cycleOrder[(i + 1) % cycleOrder.length];
  }

  /// Effective brightness for [choiceValue]: dark/light pin the
  /// mode, system follows [platformBrightness] (the phone's live
  /// setting, re-read on every platform-brightness change).
  static Brightness resolveBrightness(
    String choiceValue,
    Brightness platformBrightness,
  ) =>
      switch (normalize(choiceValue)) {
        'light' => Brightness.light,
        'system' => platformBrightness,
        _ => Brightness.dark,
      };

  static Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      choice.value = normalize(prefs.getString(prefsKey));
    } catch (_) {}
  }

  static Future<void> setChoice(String value) async {
    final normalized = normalize(value);
    choice.value = normalized;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(prefsKey, normalized);
    } catch (_) {}
  }

  /// One tap on the sun/moon control: advance and persist.
  static Future<void> cycle() => setChoice(nextChoice(choice.value));
}
