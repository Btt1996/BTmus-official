import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:btmu/app/btt_motion.dart';
import 'package:btmu/app/perf/resource_mode.dart';
import 'package:btmu/app/perf/scroll_activity.dart';
import 'package:btmu/app/providers/app_providers.dart';
import 'package:btmu/app/theme/btt_theme.dart';
import 'package:btmu/app/widgets/cover_wash.dart';
import 'package:btmu/app/widgets/folding_nav_bar.dart';
import 'package:btmu/app/sea/cover_colour.dart' show CoverColourCache;
import 'package:btmu/app/sea/living_sea.dart';
import 'package:btmu/app/shell/opening_lockup.dart';
import 'package:btmu/app/user_name.dart';
import 'package:btmu/app/sharbon/charbon_ink_overlay.dart';
import 'package:btmu/app/sharbon/sharbon_signals.dart';
import 'package:btmu/app/sharbon/sharbon_engine.dart' show SharbonModSettings;
import 'package:btmu/app/sharbon/sharbon_overlay.dart' show sharbonModSettings;
import 'package:btmu/core/deep_link.dart';
import 'package:btmu/core/share_inbox.dart';
import 'package:btmu/data/repositories/video_repository.dart';
import 'package:btmu/features/videos/video_providers.dart';
import 'package:btmu/data/models/track.dart';
import 'package:btmu/data/repositories/library_repository.dart';
import 'package:btmu/features/connect/connect_offer_dialog.dart';
import 'package:btmu/features/connect/connect_providers.dart';
import 'package:btmu/features/home/home_screen.dart';
import 'package:btmu/features/import_center/import_center_screen.dart';
import 'package:btmu/features/library/library_screen.dart';
import 'package:btmu/features/player/full_screen_player.dart';
import 'package:btmu/features/player/mini_player.dart';
import 'package:btmu/features/settings/settings_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

class BttMusicApp extends ConsumerStatefulWidget {
  const BttMusicApp({super.key, this.showLaunchChoice = false});

  /// Item 12: the previous launch never finished starting, so main()
  /// provisionally enabled Minimal experience and this app first
  /// shows the launch choice instead of the heavy shell.
  final bool showLaunchChoice;

  @override
  ConsumerState<BttMusicApp> createState() => _BttMusicAppState();
}

class _BttMusicAppState extends ConsumerState<BttMusicApp>
    with WidgetsBindingObserver {
  /// Item 1: the header melts into every screen and hides ONLY over
  /// the fullscreen player. The observer flips this when that sheet
  /// is the top route.
  final ValueNotifier<bool> _playerSheetUp = ValueNotifier<bool>(false);
  late final _ChromeRouteObserver _chromeObserver =
      _ChromeRouteObserver(_playerSheetUp);
  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();
  final BtMemoryPressure _memoryPressure = BtMemoryPressure();
  Timer? _stableTimer;
  late bool _showLaunchChoice = widget.showLaunchChoice;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Theme choice loads here; Minimal experience is loaded in
    // main() BEFORE runApp (the launch guard may provisionally
    // enable it), so it must not be reloaded over that decision.
    unawaited(BtThemeChoice.load());
    // Minimal experience applies app-wide at once: one rebuild of
    // the shell on toggle, every surface re-reads the mode.
    BtResourceMode.low.addListener(_onResourceModeChanged);
    if (!_showLaunchChoice) _armStableTimer();
  }

  void _onResourceModeChanged() {
    if (BtResourceMode.low.value) CoverColourCache.instance.trimTo(32);
    if (mounted) setState(() {});
  }

  /// First frame + short stable period => this launch finished
  /// starting; clear the guard marker (item 12).
  void _armStableTimer() {
    _stableTimer?.cancel();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _showLaunchChoice) return;
      _stableTimer = Timer(BtLaunchGuard.stablePeriod, () {
        unawaited(BtLaunchGuard.markStable());
      });
    });
  }

  Future<void> _chooseLaunch({required bool minimal}) async {
    // Persist Ahmed's choice (main only set it provisionally).
    await BtResourceMode.setLow(minimal);
    if (!mounted) return;
    setState(() => _showLaunchChoice = false);
    _armStableTimer();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    BtResourceMode.low.removeListener(_onResourceModeChanged);
    _stableTimer?.cancel();
    _playerSheetUp.dispose();
    super.dispose();
  }

  @override
  void didChangePlatformBrightness() {
    // 'system' theme follows the phone live.
    if (mounted) setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_showLaunchChoice) return; // marker stays until he chooses
    switch (state) {
      case AppLifecycleState.resumed:
        unawaited(BtLaunchGuard.markForegrounded());
        _armStableTimer();
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
      case AppLifecycleState.detached:
        _stableTimer?.cancel();
        unawaited(BtLaunchGuard.markBackgrounded());
      case AppLifecycleState.inactive:
        break;
    }
  }

  /// iOS memory pressure (item 12): trim decoded-image and cover
  /// colour caches at once; if it repeats inside a minute, suggest
  /// Minimal experience once. Never interrupts playback.
  @override
  void didHaveMemoryPressure() {
    BtResourceMode.trimImageCache();
    CoverColourCache.instance.clear();
    final suggest = _memoryPressure.record(DateTime.now());
    if (!suggest || BtResourceMode.low.value || _showLaunchChoice) {
      return;
    }
    final context = _navigatorKey.currentState?.context;
    if (context == null || !mounted) return;
    unawaited(showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Memory is tight'),
        content: const Text(
          'iOS has warned BTmus about memory more than once just now. '
          'Minimal experience lowers animation and memory use. '
          'Your music keeps playing either way.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Not now'),
          ),
          FilledButton(
            onPressed: () {
              Navigator.of(dialogContext).pop();
              unawaited(BtResourceMode.setLow(true));
            },
            child: const Text('Use Minimal experience'),
          ),
        ],
      ),
    ));
  }

  @override
  Widget build(BuildContext context) {
    // v3.0.5, items 9 + 12: the theme (palette + layout) and the custom
    // font are live state — changing either in Settings rebuilds the app
    // immediately, no restart. applyVariant keeps the BttColors statics
    // (used directly by screens) in sync with the provider.
    final variant = ref.watch(themeVariantProvider);
    final customFontFamily = ref.watch(customFontFamilyProvider);
    if (_showLaunchChoice) {
      // Item 12: choice BEFORE the heavy shell — no sea, no
      // Charbon, no Connect, no tab screens until Ahmed picks.
      return MaterialApp(
        title: 'BTmus',
        debugShowCheckedModeBanner: false,
        theme: BttTheme.buildTheme(
          variant: variant,
          customFontFamily: customFontFamily,
          brightness: Brightness.dark,
        ),
        home: LaunchChoiceScreen(
          onLaunchMinimal: () => _chooseLaunch(minimal: true),
          onLaunchNormally: () => _chooseLaunch(minimal: false),
        ),
      );
    }
    return ValueListenableBuilder<String>(
      valueListenable: BtThemeChoice.choice,
      builder: (context, choice, __) {
        // Fix 3 (Ahmed, 2026-12-27): the sun/moon control works.
        // The 2026-12-25 dark gate is lifted — light ink was
        // audited app-wide (BttColors light palette + flipped
        // V2 glass/head/card copies + mini-player text), so pale
        // sea no longer means ivory-on-pale. 'system' resolves
        // against the phone's LIVE platform brightness:
        // didChangePlatformBrightness above setStates this state,
        // so a phone flip re-resolves here without a restart.
        final brightness = BtThemeChoice.resolveBrightness(
          choice,
          WidgetsBinding.instance.platformDispatcher.platformBrightness,
        );
        BttColors.applyVariant(variant, brightness: brightness);
        return MaterialApp(
          title: 'Btmus',
          debugShowCheckedModeBanner: false,
          navigatorKey: _navigatorKey,
          navigatorObservers: [_chromeObserver],
          theme: BttTheme.buildTheme(
            variant: variant,
            customFontFamily: customFontFamily,
            brightness: brightness,
          ),
          builder: (context, child) {
            // Btmus 4.0 shell: living sea behind everything, opening lockup
            // glides to the top corner and stays. Sea dominant follows tab.
            return Consumer(
              builder: (context, ref, _) {
                final tab = ref.watch(currentTabIndexProvider);
                final page = switch (tab) {
                  BttTab.library => SeaPage.library,
                  BttTab.importCenter => SeaPage.importPage,
                  BttTab.settings => SeaPage.settings,
                  _ => SeaPage.home,
                };
                // Sea wiring (2026-12-25): cover dominant colour while a
                // track is loaded, drift only while playing, whole field
                // inverted by the SYSTEM brightness (pale muted fluid in
                // light mode — never bright white/paper).
                final track = ref.watch(currentTrackProvider).value;
                final playing = ref.watch(isPlayingProvider).value ?? false;
                final coverColour = ref.watch(coverColourProvider).value;
                // Sea follows the CHOSEN brightness (item 18), so light
                // choice gets the pale sea even on a dark-mode phone.
                // Status-bar glyphs oppose the field too: dark icons
                // on the pale fluid, light icons on the deep fluid.
                return AnnotatedRegion<SystemUiOverlayStyle>(
                  value: brightness == Brightness.light
                      ? SystemUiOverlayStyle.dark
                      : SystemUiOverlayStyle.light,
                  child: Stack(
                    children: [
                      Positioned.fill(
                        child: ColoredBox(
                          // Field floor under the sea: deep-sea in
                          // dark, the pale in-between base in light
                          // (lightTokensFor bgObsidian) — never
                          // basic black/white.
                          color: brightness == Brightness.light
                              ? const Color(0xFF84A7C0)
                              : const Color(0xFF052138),
                        ),
                      ),
                      Positioned.fill(
                        child: LivingSea(
                          page: page,
                          coverColour: coverColour,
                          hasCurrentTrack: track != null,
                          playing: playing,
                          brightness: brightness,
                        ),
                      ),
                      // Item 7 (Ahmed 2026-12-27): the cover wash is a
                      // FULL-SCREEN shell layer, same field behind the
                      // header lockup, moon/RAM and the content. It used
                      // to live inside each tab screen below the shell's
                      // header clearance, so its top edge was a hard
                      // two-colour split passing through "Taboubi Ahmed".
                      // Colours unchanged — only where the field starts.
                      Positioned.fill(
                        child: RepaintBoundary(
                          child: CoverWash(track: track),
                        ),
                      ),
                      // Audit 5/6/7 (Ahmed 2026-12-27): RESERVED
                      // transparent header row ABOVE the Navigator,
                      // not an overlay floating over every route.
                      // The old overlay covered sub-screen AppBars
                      // (logo over the title start + back button,
                      // theme icon over the title end). Now the
                      // Navigator/content sits BELOW the header row,
                      // so every AppBar gets its own separate space
                      // and can never be overlapped; content no
                      // longer scrolls under the logo. The sea /
                      // cover field behind this Stack shows through
                      // the row — no board, band or line.
                      // Top padding is removed for the Navigator so
                      // AppBars/screens do not double-inset (the
                      // header row already owns the safe top);
                      // viewPadding is untouched, which is what the
                      // fullscreen player's top inset reads.
                      // Sheets/dialogs live inside the Navigator, so
                      // they appear below the header — intended —
                      // except the fullscreen player: while its
                      // sheet is up the header collapses to height
                      // 0 (short 220 ms animation, instant under
                      // reduced motion / Minimal) so the player
                      // stays truly fullscreen. The header stays
                      // mounted while collapsed (clipped, pointer-
                      // and semantics-excluded), so its RAM timer
                      // and the opening latch are undisturbed and
                      // the logo returns static, never replaying.
                      ValueListenableBuilder<bool>(
                        valueListenable: _playerSheetUp,
                        builder: (context, playerUp, _) {
                          final headerHeight =
                              MediaQuery.paddingOf(context).top +
                                  OpeningLockup.headerContentHeight;
                          final reduce =
                              MediaQuery.disableAnimationsOf(context) ||
                                  BtResourceMode.low.value;
                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              // AnimatedContainer, not AnimatedSize:
                              // AnimatedSize with Duration.zero
                              // (reduced motion / Minimal) mutated
                              // itself inside its own performLayout
                              // when the height collapsed (caught by
                              // header_row_test).
                              AnimatedContainer(
                                duration: reduce
                                    ? Duration.zero
                                    : const Duration(milliseconds: 220),
                                curve: Curves.easeOutCubic,
                                height: playerUp ? 0 : headerHeight,
                                child: ClipRect(
                                  child: OverflowBox(
                                    minHeight: headerHeight,
                                    maxHeight: headerHeight,
                                    alignment: Alignment.topCenter,
                                    child: IgnorePointer(
                                      ignoring: playerUp,
                                      child: ExcludeSemantics(
                                        excluding: playerUp,
                                        child: OpeningLockup(
                                          navigatorKey: _navigatorKey,
                                        ),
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
                          );
                        },
                      ),
                      // Onboarding above chrome: nothing may veil or
                      // block its field/button (Ahmed 2026-12-25 touch
                      // death). Charbon stays above it, body-box only.
                      const FirstUseNameOverlay(),
                      // Charbon (items 8+17): above the Navigator so he
                      // is on TOP inside the fullscreen player too,
                      // smaller there; hit-test only his body box.
                      if (ref.watch(sharbonEnabledProvider))
                        Positioned.fill(
                          child: ValueListenableBuilder<bool>(
                            valueListenable: _playerSheetUp,
                            builder: (context, playerUp, _) {
                              final target = playerUp ? 0.65 : 1.0;
                              if (charbonContextScale.value != target) {
                                WidgetsBinding.instance
                                    .addPostFrameCallback((_) {
                                  charbonContextScale.value = target;
                                });
                              }
                              return ValueListenableBuilder<SharbonModSettings>(
                                valueListenable: sharbonModSettings,
                                builder: (context, charbon, _) =>
                                    CharbonInkOverlay(
                                        sizeScale: charbon.sizeScale),
                              );
                            },
                          ),
                        ),
                    ],
                  ),
                );
              },
            );
          },
          home: const DeepLinkBootstrap(child: AppShell()),
        );
      },
    );
  }
}

/// Item 12 launch choice, shown instead of the shell when the
/// previous launch never finished starting. Honest wording: iOS
/// does not tell the app why the last launch died, so this never
/// claims a certain memory kill. BT oily: deep field, ivory text,
/// blue primary / red secondary oil pills, no white board.
class LaunchChoiceScreen extends StatelessWidget {
  const LaunchChoiceScreen({
    super.key,
    required this.onLaunchMinimal,
    required this.onLaunchNormally,
  });

  final VoidCallback onLaunchMinimal;
  final VoidCallback onLaunchNormally;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF052138),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(28, 32, 28, 32),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Spacer(),
              const Text(
                'BTmus did not finish starting last time',
                style: TextStyle(
                  color: Color(0xFFFAF9F5),
                  fontSize: 26,
                  fontWeight: FontWeight.w800,
                  height: 1.2,
                ),
              ),
              const SizedBox(height: 14),
              const Text(
                'It may have run out of memory, or it may have been '
                'closed while starting — iOS does not tell BTmus which. '
                'Minimal experience uses much less animation and memory. '
                'You can change it any time in Settings.',
                style: TextStyle(
                  color: Color(0xFFD8E4EC),
                  fontSize: 15.5,
                  height: 1.5,
                ),
              ),
              const Spacer(),
              FilledButton(
                onPressed: onLaunchMinimal,
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFF084A78),
                  foregroundColor: const Color(0xFFFAF9F5),
                  minimumSize: const Size.fromHeight(58),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(999),
                  ),
                ),
                child: const Text(
                  'Launch in Minimal experience',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                ),
              ),
              const SizedBox(height: 14),
              OutlinedButton(
                onPressed: onLaunchNormally,
                style: OutlinedButton.styleFrom(
                  foregroundColor: const Color(0xFFFAF9F5),
                  side: const BorderSide(color: Color(0xFF8B192E), width: 1.6),
                  minimumSize: const Size.fromHeight(54),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(999),
                  ),
                ),
                child: const Text(
                  'Launch normally',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Tracks the route stack so the chrome header can hide over the
/// fullscreen player only (item 1). The player is pushed as an
/// unnamed modal sheet by slice B; a route named
/// 'bt-fullscreen-player' is honoured first, otherwise the sheet's
/// builder result type decides (widget construction only, guarded).
class _ChromeRouteObserver extends NavigatorObserver {
  _ChromeRouteObserver(this.playerSheetUp);
  final ValueNotifier<bool> playerSheetUp;
  final List<Route<dynamic>> _stack = [];

  void _sync() {
    var up = false;
    if (_stack.isNotEmpty) {
      final top = _stack.last;
      if (top.settings.name == 'bt-fullscreen-player') {
        up = true;
      } else if (top is ModalBottomSheetRoute) {
        try {
          final ctx = top.navigator?.context;
          if (ctx != null) up = top.builder(ctx) is FullScreenPlayer;
        } catch (_) {
          up = false;
        }
      }
    }
    // Charbon never on clickables: any sheet/menu/dialog on top
    // (except the player itself) hides him until it closes.
    final sheetUp = !up &&
        _stack.isNotEmpty &&
        (_stack.last is ModalBottomSheetRoute ||
            _stack.last is DialogRoute ||
            _stack.last is PopupRoute);
    if (playerSheetUp.value != up) playerSheetUp.value = up;
    if (charbonSheetUp.value != sheetUp) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        charbonSheetUp.value = sheetUp;
      });
    }
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _stack.add(route);
    _sync();
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _stack.remove(route);
    _sync();
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _stack.remove(route);
    _sync();
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    if (oldRoute != null) _stack.remove(oldRoute);
    if (newRoute != null) _stack.add(newRoute);
    _sync();
  }
}

/// Handles every link that reaches the app from outside (v3.0.5, batch 2,
/// item 13): Siri deep links.
///
/// Deep links arrive through the native bridge as [BttDeepLinkAction]s
/// (see [parseBttDeepLink]); this widget consumes them one at a time and
/// performs the side effect — navigation or playback. Unknown links are
/// ignored. A Siri request for a playlist that does not exist does
/// nothing: playback is never faked.
class DeepLinkBootstrap extends ConsumerStatefulWidget {
  final Widget child;

  const DeepLinkBootstrap({super.key, required this.child});

  @override
  ConsumerState<DeepLinkBootstrap> createState() => _DeepLinkBootstrapState();
}

class _DeepLinkBootstrapState extends ConsumerState<DeepLinkBootstrap>
    with WidgetsBindingObserver {
  /// Item 11: one shared-inbox import at a time (cold launch + resume
  /// can race), and a file that failed this session is not retried or
  /// re-reported on every foreground — it stays in the inbox and is
  /// tried again next launch.
  bool _importingSharedInbox = false;
  final Set<String> _sharedInboxFailedThisSession = <String>{};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Instantiate the bridge (registers the onLink handler) and handle
    // a cold-launch link.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _handleInitialLink();
      unawaited(_importSharedInbox());
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // A file shared while BTmus was already open lands in the App
    // Group inbox when the app comes back to the foreground.
    if (state == AppLifecycleState.resumed) {
      unawaited(_importSharedInbox());
    }
  }

  /// Imports files the Share Extension dropped into the App Group
  /// inbox (group.com.ahmed.btmu/share_inbox), item 11:
  ///
  /// * audio (mp3/m4a/wav/flac/ogg/opus/aac) → Library through the
  ///   normal LibraryRepository path (magic bytes, SHA-256 dedup,
  ///   native metadata/artwork);
  /// * video (mov/mp4/m4v) → Videos through VideoRepository (its own
  ///   SHA-256 dedup) — never as an m4a audio track;
  /// * anything else → left in the inbox, failure reported.
  ///
  /// An inbox file is deleted ONLY after a successful import or a
  /// proven duplicate. Failures stay for the next launch and are
  /// surfaced in one summary snackbar, never swallowed silently.
  Future<void> _importSharedInbox() async {
    if (_importingSharedInbox) return;
    _importingSharedInbox = true;
    try {
      final bridge = ref.read(nativeBridgeProvider);
      final paths = await bridge.sharedInboxPaths();
      if (paths.isEmpty) return;
      var importedAudio = 0;
      var importedVideo = 0;
      var duplicates = 0;
      final failures = <String>[];
      for (final path in paths) {
        if (_sharedInboxFailedThisSession.contains(path)) continue;
        final file = File(path);
        if (!await file.exists()) continue;
        final originalName = sharedInboxOriginalName(path);
        try {
          switch (sharedInboxKindFor(path)) {
            case SharedInboxKind.audio:
              try {
                await ref.read(libraryRepositoryProvider).importFileIntoLibrary(
                      sourceFile: file,
                      rawTitle: sharedInboxTitle(path),
                      sourceProvider: 'share_extension',
                      // Deletes the inbox copy only after the library
                      // copy exists (or on proven duplicate, inside
                      // importFile); a validation failure leaves it.
                      deleteSourceAfterCopy: true,
                    );
                importedAudio++;
              } on DuplicateTrackFailure {
                if (await file.exists()) await file.delete();
                duplicates++;
              }
            case SharedInboxKind.video:
              final result = await ref.read(videoRepositoryProvider).importFile(
                    sourceFile: file,
                    originalFileName: originalName,
                  );
              // VideoRepository never deletes the source; the inbox
              // copy goes only now that the video is stored (or was
              // already stored, proven by SHA-256).
              if (await file.exists()) await file.delete();
              switch (result) {
                case VideoImported():
                  importedVideo++;
                case VideoDuplicate():
                  duplicates++;
              }
            case SharedInboxKind.unsupported:
              throw StateError(
                '"$originalName" is not an audio file or video BTmus '
                'can import',
              );
          }
        } catch (e) {
          _sharedInboxFailedThisSession.add(path);
          failures.add('$originalName: $e');
        }
      }
      if (importedAudio > 0 || duplicates > 0) {
        ref.invalidate(libraryTracksProvider);
      }
      if (importedVideo > 0 || duplicates > 0) {
        ref.invalidate(videosProvider);
      }
      final summary = sharedInboxSummary(
        importedAudio: importedAudio,
        importedVideo: importedVideo,
        duplicates: duplicates,
        failures: failures,
      );
      if (summary != null && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(summary)),
        );
      }
    } catch (_) {
      // App Group / channel unavailable (tests, Android): nothing to do.
    } finally {
      _importingSharedInbox = false;
    }
  }

  Future<void> _handleInitialLink() async {
    final raw = await ref.read(nativeBridgeProvider).getInitialLink();
    if (raw != null && raw.isNotEmpty && mounted) {
      ref.read(pendingDeepLinkActionProvider.notifier).state =
          parseBttDeepLink(raw);
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<BttDeepLinkAction?>(pendingDeepLinkActionProvider, (_, action) {
      if (action != null) {
        ref.read(pendingDeepLinkActionProvider.notifier).state = null;
        _handleAction(action);
      }
    });
    return widget.child;
  }

  Future<void> _handleAction(BttDeepLinkAction action) async {
    switch (action) {
      case SiriPlayDeepLink(:final shuffle):
        await _playSiri(shuffle: shuffle, playlistName: null);
      case SiriPlaylistDeepLink(:final playlistName):
        await _playSiri(shuffle: false, playlistName: playlistName);
      case UnknownDeepLink():
        break;
    }
  }

  Future<void> _playSiri({
    required bool shuffle,
    required String? playlistName,
  }) async {
    final handler = ref.read(audioHandlerProvider);
    if (playlistName != null) {
      final playlists =
          await ref.read(playlistRepositoryProvider).getAllPlaylists();
      final match = playlists
          .where((pl) =>
              pl.name.trim().toLowerCase() == playlistName.trim().toLowerCase())
          .toList();
      if (match.isEmpty) return;
      final ids = match.first.trackIds;
      if (ids.isEmpty) return;
      final all = await ref.read(libraryRepositoryProvider).getAllTracks();
      final byId = {for (final t in all) t.id: t};
      final tracks =
          [for (final id in ids) byId[id]].whereType<Track>().toList();
      if (tracks.isEmpty) return;
      if (shuffle) {
        await handler.setShuffleMode(AudioServiceShuffleMode.all);
      }
      await handler.setTrackQueueAndPlay(tracks, sourceLabel: playlistName);
      return;
    }
    if (shuffle) {
      await handler.setShuffleMode(AudioServiceShuffleMode.all);
    }
    if (handler.currentTrack != null) {
      await handler.play();
    } else if (handler.currentTracks.isNotEmpty) {
      await handler.playTrackAtIndex(0);
    }
  }
}

class AppShell extends ConsumerStatefulWidget {
  const AppShell({super.key});

  @override
  ConsumerState<AppShell> createState() => _AppShellState();
}

class _AppShellState extends ConsumerState<AppShell>
    with SingleTickerProviderStateMixin {
  // 4.0 v2: Home, Library, Import, Settings. Connect pushed.
  static const _screens = <Widget>[
    HomeScreen(),
    LibraryScreen(),
    ImportCenterScreen(),
    SettingsScreen(),
  ];

  /// Folding bar (3.2 deterministic): one state machine, one animation. The mini-player
  /// and the bar are driven by this same controller, so nothing jumps —
  /// the strip sinks and fades as the pill closes into its circle, and
  /// the circle carries the gradient playback arc.
  final FoldingBarController _folding = FoldingBarController();
  late final AnimationController _barAnimation;

  @override
  void initState() {
    super.initState();
    _barAnimation = AnimationController(
      vsync: this,
      value: 1.0, // first launch shows the navigation, never a mystery dot
      duration: BttMotion.foldDuration,
    );
    _folding.addListener(_syncBarAnimation);
    // Btmus Connect (3.1): start after the first frame, fully guarded.
    // A no-op without a permanent ID; never blocks the UI, never awaited
    // in main().
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_startConnect());
      unawaited(_loadSharbon());
    });
  }

  Future<void> _loadSharbon() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (mounted) {
        ref.read(sharbonEnabledProvider.notifier).state =
            prefs.getBool('sharbon_enabled') ?? true;
      }
    } catch (_) {}
  }

  Future<void> _startConnect() async {
    try {
      await ref.read(connectServiceProvider).startIfConfigured();
    } catch (_) {
      // Connect must never take the shell down with it.
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _folding.reducedMotion =
        MediaQuery.disableAnimationsOf(context) || BtResourceMode.low.value;
  }

  @override
  void dispose() {
    _folding.removeListener(_syncBarAnimation);
    _folding.dispose();
    _barAnimation.dispose();
    super.dispose();
  }

  void _syncBarAnimation() {
    final target = _folding.expanded ? 1.0 : 0.0;
    final duration = _folding.travelDuration;
    if (duration == Duration.zero) {
      _barAnimation.value = target; // reduced motion: instant, functional
      return;
    }
    final distance = (target - _barAnimation.value).abs();
    if (distance < 0.001) return;
    // Interruptible: a scroll mid-fold turns the bar around from where
    // it is, at the same speed, easeOutCubic, no bounce.
    _barAnimation.animateTo(
      target,
      duration: duration * distance,
      curve: BttMotion.foldCurve,
    );
  }

  @override
  Widget build(BuildContext context) {
    // Re-read every build so toggling Minimal applies at once.
    _folding.reducedMotion =
        MediaQuery.disableAnimationsOf(context) || BtResourceMode.low.value;
    final tabIdx =
        ref.watch(currentTabIndexProvider).clamp(0, _screens.length - 1);
    final songPlaying = ref.watch(isPlayingProvider).value ?? false;
    if (charbonSongPlaying.value != songPlaying) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        charbonSongPlaying.value = songPlaying;
      });
    }

    // 3.2 Connect push consent from anywhere: one listener around the
    // home scaffold (static guard in the dialog keeps it to one dialog
    // even though Connect screens mount their own). Backgrounded app =
    // the offer times out unanswered; no notification machinery in 3.2.
    return ConnectOfferListener(
      service: ref.watch(connectServiceProvider),
      child: Scaffold(
        body: Stack(
          children: [
            NotificationListener<ScrollNotification>(
              onNotification: (n) {
                noteScrollNotification(n);
                return handleFoldingBarScroll(_folding, n);
              },
              // Audit 5/6/7 (Ahmed 2026-12-27): the header is a
              // reserved transparent row above the Navigator (see
              // builder above) — still NO top board/bar/line, but
              // tab screens now live below that row and never
              // scroll under the logo; each screen's own top
              // scroll padding is just breathing room under it.
              // Minimal experience (item 12): only the selected tab
              // screen is mounted — the other three (lists, covers,
              // controllers) leave memory entirely. Tradeoff, stated
              // in Settings: tab scroll/state resets in Minimal.
              child: IndexedStack(
                index: tabIdx,
                children: BtResourceMode.low.value
                    ? [
                        for (var i = 0; i < _screens.length; i++)
                          i == tabIdx ? _screens[i] : const SizedBox.shrink(),
                      ]
                    : _screens,
              ),
            ),
            // Mini-player + folding bar, one controller. Both stay inside
            // AppShell (below the Navigator) so the Hero artwork morph to
            // FullScreenPlayer keeps working; the mini-player is never
            // removed from the tree, only folded away.
            Positioned(
              left: 0,
              right: 0,
              bottom: 12,
              child: AnimatedBuilder(
                animation: _barAnimation,
                child: MiniPlayer(
                  // Hold the bar open under the player sheet so the Hero
                  // always lands on a visible mini-player. On close it
                  // simply stays — no timer; the next scroll-stop folds it.
                  onPlayerOpened: _folding.holdExpanded,
                  onPlayerClosed: _folding.holdExpanded,
                ),
                builder: (context, miniPlayer) {
                  final t = _barAnimation.value.clamp(0.0, 1.0);
                  return Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // Item 12: the player bar is NOT part of the
                      // folding navigation — it stays always (while a
                      // track is loaded), whatever the nav does. Only
                      // swiping it out stops the music (mini_player,
                      // slice B); the nav below never swallows that
                      // gesture.
                      miniPlayer!,
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        child: _FoldingBarWithProgress(
                          expansion: t,
                          selectedIndex: tabIdx,
                          onSelected: (idx) {
                            // One light tick per real tab change only.
                            if (idx != tabIdx) HapticFeedback.selectionClick();
                            ref.read(currentTabIndexProvider.notifier).state =
                                idx;
                            _folding.onTabSelected();
                          },
                          onExpandTap: () {
                            // Haptic on expand only — never on scroll/fold.
                            HapticFeedback.lightImpact();
                            _folding.expandByTap();
                          },
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// The folding bar with the live playback progress for its folded arc,
/// read from the same handler streams as the mini-player.
class _FoldingBarWithProgress extends ConsumerWidget {
  final double expansion;
  final int selectedIndex;
  final ValueChanged<int> onSelected;
  final VoidCallback onExpandTap;

  const _FoldingBarWithProgress({
    required this.expansion,
    required this.selectedIndex,
    required this.onSelected,
    required this.onExpandTap,
  });

  // Pill order v2 Home / Library / (play) / Import / Settings.
  static const _destinations = <FoldingNavDestination>[
    // Item 12: each tab its own colour identity when selected
    // (V2 family: deep-sea blue, glide green, MAGO crimson, beige).
    FoldingNavDestination(
      tabIndex: BttTab.home,
      icon: Icons.home_outlined,
      selectedIcon: Icons.home_rounded,
      label: 'Home',
      identity: Color(0xFF0E5478),
    ),
    FoldingNavDestination(
      tabIndex: BttTab.library,
      icon: Icons.library_music_outlined,
      selectedIcon: Icons.library_music_rounded,
      label: 'Library',
      identity: Color(0xFF115C33),
    ),
    FoldingNavDestination(
      tabIndex: BttTab.importCenter,
      icon: Icons.download_outlined,
      selectedIcon: Icons.download_rounded,
      label: 'Import',
      identity: Color(0xFF6D172A),
    ),
    FoldingNavDestination(
      tabIndex: BttTab.settings,
      icon: Icons.wb_sunny_outlined,
      selectedIcon: Icons.wb_sunny_rounded,
      label: 'Settings',
      identity: Color(0xFFE5E1D6),
    ),
  ];

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final handler = ref.watch(audioHandlerProvider);
    return StreamBuilder<Track?>(
      stream: handler.currentTrackStream,
      initialData: handler.currentTrack,
      builder: (context, trackSnap) {
        final track = trackSnap.data;
        if (track == null) return _bar(null);
        return StreamBuilder<PlaybackState>(
          stream: handler.playbackState,
          builder: (context, stateSnap) => _bar(
            btmusPlaybackProgress(
              track: track,
              state: stateSnap.data,
              mediaDuration: handler.mediaItem.value?.duration,
            ),
          ),
        );
      },
    );
  }

  Widget _bar(double? progress) => FoldingNavBar(
        expansion: expansion,
        selectedIndex: selectedIndex,
        destinations: _destinations,
        onSelected: onSelected,
        onExpandTap: onExpandTap,
        playbackProgress: progress,
      );
}
