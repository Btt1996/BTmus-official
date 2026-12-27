import 'dart:async';
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:btmu/app/btt_motion.dart';
import 'package:btmu/app/btt_page_route.dart';
import 'package:btmu/app/perf/resource_mode.dart';
import 'package:btmu/app/providers/app_providers.dart';
import 'package:btmu/app/theme/bt_flow_tokens.dart';
import 'package:btmu/app/theme/btt_theme.dart';
import 'package:btmu/app/widgets/bt_controls_family.dart';
import 'package:btmu/app/widgets/bt_flow_controls.dart';
import 'package:btmu/app/widgets/btt_artwork.dart';
import 'package:btmu/app/widgets/bt_sea_widgets.dart';
import 'package:btmu/core/services/btt_audio_handler.dart';
import 'package:btmu/data/models/track.dart';
import 'package:btmu/features/audio_settings/audio_settings_screen.dart';
import 'package:btmu/data/models/audio_settings.dart';
import 'package:btmu/features/lyrics/lyrics_service.dart';
import 'package:btmu/features/lyrics/lyrics_view.dart';
import 'package:btmu/features/player/up_next_sheet.dart';
import 'package:btmu/features/scan_data/scan_data_sheet.dart';
// 4.3 Jam lane (item 6): BT Connect + Jam sheets. Separable — the
// options-container redesign only needs to keep the two rows below.
import 'package:btmu/features/connect/connect_providers.dart';
import 'package:btmu/features/connect/jam_options_sheet.dart';
import 'package:btmu/features/cloud_provider/cloud_provider_ui.dart';
import 'package:btmu/features/smart_remix/smart_remix_screen.dart';

enum _PlayerTab { player, lyrics }

/// Status-bar inset for the player's top controls (Ahmed fix 1,
/// 2026-12-27: Close under the time / More under the battery covered
/// both on iPhone XS Max). The player sheet is shown with
/// useSafeArea: false, which strips MediaQuery padding.top, so a
/// plain SafeArea inside sees 0 and the buttons ride into the status
/// bar. viewPadding is NOT stripped, so take the larger of the two.
/// The background stays fullscreen to the extreme top; only the
/// controls column is pushed below this inset.
@visibleForTesting
double btPlayerTopInset(MediaQueryData mq) =>
    math.max(mq.padding.top, mq.viewPadding.top);

class FullScreenPlayer extends ConsumerStatefulWidget {
  const FullScreenPlayer({super.key});

  @override
  ConsumerState<FullScreenPlayer> createState() => _FullScreenPlayerState();
}

class _FullScreenPlayerState extends ConsumerState<FullScreenPlayer>
    with TickerProviderStateMixin {
  _PlayerTab _tab = _PlayerTab.player;

  /// 4.2 (item 1): the volume bar opens under the one options list. It
  /// shows the plain volume (100%) and the 300% boost section together —
  /// same bar, with and without the boost.
  bool _volumeBarOpen = false;

  /// Ahmed 2026-12-25: Volume button far left, Lyrics right, same
  /// line. Tapping Volume shows a volume line parallel to the
  /// progress line, 0–300%; crossing 100% requires the Settings
  /// gate (AudioSettings.boostOver100Enabled).
  bool _volumeLineOpen = false;
  bool _volumeGateHint = false;
  final GlobalKey _volumeButtonKey = GlobalKey();
  final GlobalKey _volumeLineKey = GlobalKey();

  /// Item 8: tapping anywhere outside the volume symbol/bar hides
  /// the bar. Listener only observes — the tapped control still
  /// receives its tap.
  void _maybeCloseVolumeLine(Offset global) {
    if (!_volumeLineOpen) return;
    bool inside(GlobalKey key) {
      final box = key.currentContext?.findRenderObject() as RenderBox?;
      if (box == null || !box.hasSize) return false;
      final rect = box.localToGlobal(Offset.zero) & box.size;
      return rect.contains(global);
    }

    if (!inside(_volumeButtonKey) && !inside(_volumeLineKey)) {
      setState(() {
        _volumeLineOpen = false;
        _volumeGateHint = false;
      });
    }
  }

  // Created once per player lifetime; no provider registration exists for
  // lyrics yet (app_providers.dart is untouched by this change). Wiring a
  // lyricsServiceProvider there is a one-line follow-up for the coordinator.
  final LyricsService _lyricsService = LyricsService();

  /// Spring for snap-back and fling-out. Damping ratio
  /// ζ = 28 / (2·√300) ≈ 0.81: slightly underdamped, so it settles fast
  /// with no visible bounce — iOS-sheet-like, not springy.
  static const SpringDescription _kDismissSpring = SpringDescription(
    mass: 1.0,
    stiffness: 300.0,
    damping: 28.0,
  );

  /// Dismiss when the sheet has travelled 25% of its height, or the
  /// downward release velocity exceeds 500 px/s (Item 2).
  static const double _kDismissFraction = 0.25;
  static const double _kDismissVelocity = 500.0;

  /// Drag fraction (of sheet height) at which the drag visuals saturate
  /// (artwork scale 0.94, sheet opacity 0.85, dim, radius, tilt). 0.35 puts
  /// full feedback just past the 0.25 dismiss threshold, so the gesture
  /// reads clearly before the point of no return.
  static const double _kDragVisualSaturation = 0.35;

  /// Entrance: artwork 0.92 → 1.0 + fade-in, 350 ms, easeOutCubic.
  late final AnimationController _entranceController;

  /// Dismiss drag: value 0..1 = drag offset as a fraction of sheet height.
  /// Driven directly by the gesture; animated only via [SpringSimulation]
  /// (animateWith), so fling duration is velocity-aware by construction.
  late final AnimationController _dragController;

  /// One listenable for the artwork builder (entrance + drag).
  late final Listenable _artworkAnimations;

  bool _isDismissing = false;

  // Item 19: press-and-hold Next/Previous = fast-forward/rewind while
  // held, via repeated clamped seeks through the existing handler API
  // (no playback-speed change to restore, so release is always safe).
  Timer? _holdTimer;
  int _holdDirection = 0; // +1 forward, -1 rewind, 0 not holding
  double _holdTargetMs = 0;
  double _holdMaxMs = 0;
  String? _holdTrackId;
  DateTime? _holdStartedAt;
  bool _holdSeekInFlight = false;

  @override
  void initState() {
    super.initState();
    _entranceController = AnimationController(
      vsync: this,
      duration: BttMotion.entranceDuration,
    );
    // Duration is nominal: this controller is only ever driven with
    // animateWith(SpringSimulation), which ignores it.
    _dragController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 600),
    );
    _artworkAnimations =
        Listenable.merge([_entranceController, _dragController]);
    // Minimal experience: artwork is simply there, no entrance.
    if (BtResourceMode.low.value) {
      _entranceController.value = 1;
    } else {
      _entranceController.forward();
    }
    BtResourceMode.low.addListener(_onResourceModeChanged);
  }

  void _onResourceModeChanged() {
    if (BtResourceMode.low.value && _entranceController.value < 1) {
      _entranceController.value = 1;
    }
  }

  @override
  void dispose() {
    BtResourceMode.low.removeListener(_onResourceModeChanged);
    _holdTimer?.cancel();
    _entranceController.dispose();
    _dragController.dispose();
    super.dispose();
  }

  void _startHold(
    int direction,
    BttAudioHandler handler,
    double currentMs,
    double maxMs,
    String trackId,
  ) {
    _holdTimer?.cancel();
    HapticFeedback.mediumImpact();
    setState(() {
      _holdDirection = direction;
      _holdTargetMs = currentMs.clamp(0.0, maxMs);
      _holdMaxMs = maxMs;
      _holdTrackId = trackId;
      _holdStartedAt = DateTime.now();
      _holdSeekInFlight = false;
    });
    _holdTimer = Timer.periodic(const Duration(milliseconds: 120), (_) {
      if (!mounted || _holdDirection == 0) return;
      final started = _holdStartedAt;
      if (started == null) return;
      final heldSeconds =
          DateTime.now().difference(started).inMilliseconds / 1000.0;
      // Smooth ramp: 4x at first touch, +7x per second held, cap 30x.
      final rate = math.min(30.0, 4.0 + heldSeconds * 7.0);
      // Never seek to/past the end: that completes the track (iOS
      // handler guard) instead of fast-forwarding inside it.
      final ceiling = _holdMaxMs > 1200 ? _holdMaxMs - 600 : _holdMaxMs * 0.98;
      _holdTargetMs =
          (_holdTargetMs + _holdDirection * rate * 120).clamp(0.0, ceiling);
      // Coalesce: if a seek is still in flight, skip this tick; the
      // accumulated target is sought on the next tick. Rapid holds
      // can never stack up seek calls.
      if (_holdSeekInFlight) return;
      _holdSeekInFlight = true;
      unawaited(
        handler
            .seek(Duration(milliseconds: _holdTargetMs.round()))
            .then((_) => _holdSeekInFlight = false)
            .catchError((_) => _holdSeekInFlight = false),
      );
    });
  }

  void _endHold() {
    _holdTimer?.cancel();
    _holdTimer = null;
    _holdStartedAt = null;
    _holdTrackId = null;
    if (_holdDirection != 0 && mounted) {
      setState(() => _holdDirection = 0);
    } else {
      _holdDirection = 0;
    }
  }

  // Item 7: player is fullscreen — the sheet takes the whole screen
  // height (was 94%). Drag-dismiss still works from the top edge.
  double _sheetHeightOf(BuildContext context) =>
      MediaQuery.of(context).size.height;

  // -- Dismiss gesture --------------------------------------------------------

  void _onDragStart(DragStartDetails details) {
    // A fresh drag wins over a spring-back still in flight.
    _dragController.stop();
  }

  void _onDragUpdate(DragUpdateDetails details) {
    final height = _sheetHeightOf(context);
    if (height <= 0) return;
    _dragController.value =
        (_dragController.value + details.delta.dy / height).clamp(0.0, 1.0);
  }

  void _onDragEnd(DragEndDetails details) {
    if (_isDismissing) return;
    final height = _sheetHeightOf(context);
    final offset = _dragController.value * height;
    final velocity = details.primaryVelocity ?? 0.0;
    if (offset > height * _kDismissFraction || velocity > _kDismissVelocity) {
      _flingOut(velocity / height);
    } else if (_dragController.value > 0.0 || velocity < 0.0) {
      _springBack(velocity / height);
    }
  }

  void _onDragCancel() {
    if (!_isDismissing && _dragController.value > 0.0) _springBack(0.0);
  }

  Future<void> _flingOut(double velocity) async {
    if (_isDismissing) return;
    _isDismissing = true;
    HapticFeedback.mediumImpact();
    final simulation = SpringSimulation(
      _kDismissSpring,
      _dragController.value,
      1.0,
      velocity.clamp(-4.0, 4.0),
    );
    try {
      await _dragController.animateWith(simulation);
    } catch (_) {
      // Controller disposed mid-flight (e.g. barrier-tap dismiss): ignore.
    }
    if (mounted) Navigator.of(context).pop();
  }

  Future<void> _springBack(double velocity) async {
    final simulation = SpringSimulation(
      _kDismissSpring,
      _dragController.value,
      0.0,
      velocity.clamp(-4.0, 4.0),
    );
    try {
      await _dragController.animateWith(simulation);
    } catch (_) {
      // Disposed mid-flight: nothing to restore.
    }
  }

  /// Vertical-drag detector for the non-scrollable regions. The lyrics
  /// ListView is never wrapped in this: it must keep scrolling.
  Widget _buildDismissDetector({required Widget child}) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onVerticalDragStart: _onDragStart,
      onVerticalDragUpdate: _onDragUpdate,
      onVerticalDragEnd: _onDragEnd,
      onVerticalDragCancel: _onDragCancel,
      child: child,
    );
  }

  /// Hero flight shuttle: the island flies unclipped, so the blob
  /// outline itself grows from the mini-player thumb to the player
  /// cover with no rectangular mask cutting its corners.
  static Widget _artworkFlightShuttle(
    BuildContext flightContext,
    Animation<double> animation,
    HeroFlightDirection flightDirection,
    BuildContext fromHeroContext,
    BuildContext toHeroContext,
  ) {
    final hero = toHeroContext.widget as Hero;
    return Material(type: MaterialType.transparency, child: hero.child);
  }

  @override
  Widget build(BuildContext context) {
    final handler = ref.watch(audioHandlerProvider);
    final audioSettings = ref.watch(audioSettingsProvider);

    // The StreamBuilder subtree is passed as AnimatedBuilder.child so the
    // drag animation never rebuilds it — only the transform/opacity/dim
    // above it repaints each frame.
    return AnimatedBuilder(
      animation: _dragController,
      builder: (context, child) {
        final sheetHeight = _sheetHeightOf(context);
        final dragOffset = _dragController.value * sheetHeight;
        final dragProgress =
            (_dragController.value / _kDragVisualSaturation).clamp(0.0, 1.0);
        return SizedBox(
          height: sheetHeight,
          child: Stack(
            children: [
              // Drag-following dim: sits behind the sheet, so as the sheet
              // drops it darkens exactly the background being revealed.
              Positioned.fill(
                child: IgnorePointer(
                  child: ColoredBox(
                    color: Colors.black.withValues(alpha: 0.45 * dragProgress),
                  ),
                ),
              ),
              Opacity(
                opacity: 1.0 - 0.15 * dragProgress,
                child: Transform.translate(
                  offset: Offset(0, dragOffset),
                  child: Container(
                    height: sheetHeight,
                    decoration: BoxDecoration(
                      color: BttColors.bgObsidian,
                      borderRadius: BorderRadius.vertical(
                        // Fullscreen at rest (no radius, no letterbox
                        // band); radius eases in only as the sheet
                        // detaches during drag-dismiss.
                        top: Radius.circular(36.0 * dragProgress),
                      ),
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.vertical(
                        top: Radius.circular(36.0 * dragProgress),
                      ),
                      // 3.1: the gradient wash is gone. Flat matte ground;
                      // the BT gradient survives only as jewelry — the
                      // progress line Sharbon sits on.
                      child: SafeArea(
                        // Background fullscreen to the extreme top
                        // (+44 U-fix). Top inset is applied to the
                        // controls column only (btPlayerTopInset):
                        // the sheet strips padding.top, so SafeArea
                        // alone cannot clear the status bar.
                        top: false,
                        child: child!,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      },
      child: StreamBuilder<Track?>(
        stream: handler.currentTrackStream,
        initialData: handler.currentTrack,
        builder: (context, trackSnap) {
          final track = trackSnap.data;
          if (_holdDirection != 0 &&
              _holdTrackId != null &&
              track?.id != _holdTrackId) {
            _holdTimer?.cancel();
            _holdTimer = null;
            _holdDirection = 0;
            _holdTrackId = null;
          }
          if (track == null) {
            return const Center(child: Text('No track selected'));
          }

          return StreamBuilder<PlaybackState>(
            stream: handler.playbackState,
            builder: (context, stateSnap) {
              final state = stateSnap.data;
              final playing = state?.playing ?? false;
              final position = state?.updatePosition ?? Duration.zero;
              final totalSeconds = track.durationSeconds > 0
                  ? track.durationSeconds
                  : (handler.mediaItem.value?.duration?.inSeconds ?? 180);
              final maxMs =
                  (totalSeconds * 1000).toDouble().clamp(1000.0, 36000000.0);
              final currentMs =
                  position.inMilliseconds.toDouble().clamp(0.0, maxMs);

              // Design v2 (03/04): the song's liquids in the sea
              // behind a huge island cover, big Instrument Serif title,
              // scan pill, blue-to-terracotta stream with Sharbon
              // walking it, ivory disc between glass prev/next.
              return Listener(
                behavior: HitTestBehavior.translucent,
                onPointerDown: (e) => _maybeCloseVolumeLine(e.position),
                child: Stack(
                fit: StackFit.expand,
                children: [
                  BttArtworkRoom(
                    artworkPath: track.artworkPath,
                    artworkUrl: track.artworkUrl,
                    seed: track.id,
                  ),
                  Padding(
                    // Fix 1: handle + Close (left, under the time) +
                    // More (right, under the battery) sit fully
                    // below the status bar / notch.
                    padding: EdgeInsets.fromLTRB(
                        22, 10 + btPlayerTopInset(MediaQuery.of(context)), 22, 12),
                    child: Column(
                      children: [
                        _buildDismissDetector(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 44,
                                height: 5,
                                decoration: BoxDecoration(
                                  color: BttColors.textPrimary
                                      .withValues(alpha: 0.35),
                                  borderRadius: BorderRadius.circular(3),
                                ),
                              ),
                              const SizedBox(height: 10),
                              Row(
                                children: [
                                  BtOilButton(
                                    spec: BtOilSpec.topChevron,
                                    size: 48,
                                    semanticLabel: 'Close player',
                                    onTap: () =>
                                        Navigator.of(context).pop(),
                                    child: const Icon(
                                      Icons.keyboard_arrow_down_rounded,
                                      size: 26,
                                      color: Color(0xFFFAF9F5),
                                    ),
                                  ),
                                  Expanded(
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        const BtEyebrow('Now playing'),
                                        if (handler.queueSourceLabel != null &&
                                            handler
                                                .queueSourceLabel!.isNotEmpty)
                                          Padding(
                                            padding:
                                                const EdgeInsets.only(top: 3),
                                            child: Text(
                                              handler.queueSourceLabel!,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: Theme.of(context)
                                                  .textTheme
                                                  .bodyMedium
                                                  ?.copyWith(fontSize: 12),
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                  // Everything the old footer carried that is
                                  // not Lyrics / Equaliser / Queue.
                                  PopupMenuButton<String>(
                                    tooltip: 'More',
                                    color: BtFlowPalette.of(context).canvas,
                                    onSelected: (value) {
                                      Navigator.of(context).push(
                                        BttPageRoute<void>(
                                          builder: (_) => value == 'boost'
                                              ? const AudioSettingsScreen()
                                              : const SmartRemixScreen(),
                                        ),
                                      );
                                    },
                                    itemBuilder: (_) => [
                                      PopupMenuItem<String>(
                                        value: 'boost',
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            const Icon(
                                                Icons.graphic_eq_rounded,
                                                size: 18),
                                            const SizedBox(width: 10),
                                            Text(
                                                'Boost ${audioSettings.boostPercent}% & limiter'),
                                          ],
                                        ),
                                      ),
                                      const PopupMenuItem<String>(
                                        value: 'remix',
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Icon(Icons.auto_awesome_rounded,
                                                size: 18),
                                            SizedBox(width: 10),
                                            Text('Smart Remix'),
                                          ],
                                        ),
                                      ),
                                    ],
                                    child: const IgnorePointer(
                                      child: BtOilButton(
                                        spec: BtOilSpec.topMore,
                                        size: 48,
                                        semanticLabel: 'More',
                                        child: Icon(
                                          Icons.more_horiz_rounded,
                                          size: 24,
                                          color: Color(0xFFFAF9F5),
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 8),
                        if (_tab == _PlayerTab.player) ...[
                          Expanded(
                            // Player tab is fully non-scrollable: the whole
                            // sheet is a dismiss zone here.
                            child: _buildDismissDetector(
                              child: Column(
                                children: [
                                  Expanded(
                                    child: Center(
                                        child: _buildArtwork(track)),
                                  ),
                                  const SizedBox(height: 10),
                                  _buildTitle(context, track, playing),
                                  const SizedBox(height: 10),
                                  // Ahmed: Volume very left, Lyrics
                                  // right, same line.
                                  Row(
                                    children: [
                                      _buildVolumeRing(
                                          context, audioSettings),
                                      const Spacer(),
                                      _buildLyricsPill(context),
                                    ],
                                  ),
                                  if (_volumeLineOpen)
                                    _buildVolumeLine(
                                        context, handler, audioSettings),
                                  const SizedBox(height: 4),
                                  _buildSeekSection(context, handler, position,
                                      maxMs, currentMs, playing),
                                  const SizedBox(height: 4),
                                  _buildTransportRow(handler, playing,
                                      currentMs, maxMs, track.id),
                                  const SizedBox(height: 8),
                                  // Ahmed: ONE button only. Queue /
                                  // Lyrics / Equaliser / Volume appear
                                  // in a panel when it is pressed; the
                                  // closed player shows no options list.
                                  _buildOptionsButton(
                                      context, handler, state, track),
                                ],
                              ),
                            ),
                          ),
                        ] else ...[
                          // Lyrics load lazily: LyricsView is only built (and
                          // only fetches) once this tab is opened.
                          // NOTE: the lyrics ListView is deliberately NOT wrapped
                          // in the dismiss detector — it must keep scrolling.
                          Expanded(
                            child: LyricsView(
                              track: track,
                              position: position,
                              duration: Duration(seconds: totalSeconds),
                              onSeek: (target) => handler.seek(target),
                              lyricsService: _lyricsService,
                              onClose: () =>
                                  setState(() => _tab = _PlayerTab.player),
                            ),
                          ),
                          _buildDismissDetector(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const SizedBox(height: 10),
                                _buildSeekSection(context, handler, position,
                                    maxMs, currentMs, playing),
                                const SizedBox(height: 6),
                                _buildTransportRow(handler, playing, currentMs,
                                    maxMs, track.id),
                                const SizedBox(height: 6),
                              ],
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
                ),
              );
            },
          );
        },
      ),
    );
  }

  /// The huge liquid island (v2 03/04), centred, with the entrance
  /// (scale 0.92 → 1.0 + fade, 350 ms, easeOutCubic) and the drag
  /// feedback (scale → 0.94, restrained tilt and parallax lag)
  /// composed on one easing family so open, drag and dismiss feel
  /// like a single continuous motion. Playing, Sharbon rests at the
  /// island's lower-right edge; paused, he sleeps small on an ivory
  /// moon overlapping that edge — never a giant disc.
  Widget _buildArtwork(Track track) {
    // Item 7: cover properly big — it takes the whole slot the column
    // actually gives it (width AND height), never a fixed-formula
    // letterbox. BttArtwork fills with BoxFit.cover and caps decode
    // at display size (cacheWidth clamp 1200; smaller in low mode).
    return LayoutBuilder(
      builder: (context, constraints) {
        final low = BtResourceMode.low.value;
        // Item 8: cover a little bigger — options button gave back
        // vertical space (Expanded slot grows) and the cover may use
        // 14px of the side padding each side (8px screen margin
        // remains), so the gain reaches the cover even when it is
        // width-bound. Shape/style unchanged, only size.
        final size = math
            .min(constraints.maxWidth + 28, constraints.maxHeight)
            .clamp(120.0, low ? 420.0 : 560.0);
        return OverflowBox(
          maxWidth: size,
          maxHeight: size,
          child: _buildArtworkSized(track, size),
        );
      },
    );
  }

  Widget _buildArtworkSized(Track track, double size) {
    return AnimatedBuilder(
      animation: _artworkAnimations,
      builder: (context, child) {
        final easedEntrance =
            BttMotion.entranceCurve.transform(_entranceController.value);
        final entranceScale = 0.92 + 0.08 * easedEntrance;
        final dragProgress =
            (_dragController.value / _kDragVisualSaturation).clamp(0.0, 1.0);
        final dragScale = 1.0 - 0.06 * dragProgress;
        final dragOffset = _dragController.value * _sheetHeightOf(context);
        return Opacity(
          opacity: easedEntrance,
          child: Transform.scale(
            scale: entranceScale * dragScale,
            child: Transform.translate(
              // Parallax lag: the island trails the sheet by 6% of the
              // drag, so it feels weighted rather than glued on.
              offset: Offset(0, -dragOffset * 0.06),
              child: Transform.rotate(
                // Restrained tilt: 0.02 rad (~1.1°) at full drag.
                angle: 0.02 * dragProgress,
                child: child,
              ),
            ),
          ),
        );
      },
      child: SizedBox(
        width: size,
        height: size,
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            Hero(
              tag: 'artwork-${track.id}',
              flightShuttleBuilder: _artworkFlightShuttle,
              // Square cover: the artwork is never stretched.
              child: RepaintBoundary(
                child: BttArtwork(
                  artworkPath: track.artworkPath,
                  artworkUrl: track.artworkUrl,
                  seed: track.id,
                  size: size,
                  shadow: true,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Big Instrument Serif title on the left, artist muted under it
  /// (v2: "Terracotta Sky / Desert Lines · Liquid Sessions"), the
  /// heart kept as a glass circle on the right. Paused, the sub-line
  /// says so the v2 way: "… · Sharbon is sleeping".
  Widget _buildTitle(BuildContext context, Track track, bool playing) {
    final theme = Theme.of(context).textTheme;
    final sub = [
      track.artist,
      if (track.album.isNotEmpty && track.album != 'Single') track.album,
      if (!playing) 'Sharbon is sleeping',
    ].join('  ·  ');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Text(
                track.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.displayMedium?.copyWith(
                  fontFamily: 'InstrumentSerif',
                  fontSize: 40,
                  fontWeight: FontWeight.w400,
                  height: 1.05,
                  color: BttColors.textPrimary,
                ),
              ),
            ),
            const SizedBox(width: 12),
            BtOilButton(
              spec: BtOilSpec.likeRed,
              size: 48,
              semanticLabel:
                  track.isFavorite ? 'Remove favourite' : 'Favourite',
              // Item 8: always oily red. Not liked: ivory outline
              // heart, no red inside. Liked: heart itself red
              // (bright red on ivory edge, unmistakable on red oil).
              child: track.isFavorite
                  ? const Stack(
                      alignment: Alignment.center,
                      children: [
                        Icon(Icons.favorite_rounded,
                            size: 27, color: Color(0xFFFAF9F5)),
                        Icon(Icons.favorite_rounded,
                            size: 21, color: Color(0xFFE5484D)),
                      ],
                    )
                  : const Icon(Icons.favorite_border_rounded,
                      size: 24, color: Color(0xFFFAF9F5)),
              onTap: () async {
                await ref
                    .read(libraryRepositoryProvider)
                    .toggleFavorite(track.id, !track.isFavorite);
                ref.invalidate(libraryTracksProvider);
              },
            ),
          ],
        ),
        const SizedBox(height: 5),
        // Full width, so "… · Sharbon is sleeping" never truncates
        // against the heart.
        Text(
          sub,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.bodyMedium?.copyWith(
            fontSize: 14,
            color: BttColors.textPrimary.withValues(alpha: 0.82),
          ),
        ),
      ],
    );
  }

  /// Item 8 (Ahmed 2026-12-27): no "Volume 100%" pill, no text.
  /// Just a bigger speaker symbol surrounded by a ring that IS the
  /// percentage — 100% full circle, 50% half circle, 0% empty track.
  /// Boost over 100% (to 300%) draws a second inner lap in bright
  /// red: full outer ring + inner arc for the boost part, so boost
  /// is never faked as plain 100%. Tap shows/hides the volume bar;
  /// tapping outside also hides it (_maybeCloseVolumeLine).
  Widget _buildVolumeRing(BuildContext context, AudioSettings settings) {
    final percent = _unifiedVolumePercent(settings);
    return Semantics(
      button: true,
      expanded: _volumeLineOpen,
      label: 'Volume, $percent percent',
      child: GestureDetector(
        key: _volumeButtonKey,
        behavior: HitTestBehavior.opaque,
        onTap: () => setState(() {
          _volumeLineOpen = !_volumeLineOpen;
          _volumeGateHint = false;
        }),
        child: SizedBox(
          key: const ValueKey('player-volume-button'),
          width: 58,
          height: 58,
          child: CustomPaint(
            painter: _VolumeRingPainter(
              percent: percent,
              trackColor:
                  BttColors.textPrimary.withValues(alpha: 0.18),
            ),
            child: Center(
              child: Icon(
                percent == 0
                    ? Icons.volume_off_rounded
                    : percent <= 50
                        ? Icons.volume_down_rounded
                        : Icons.volume_up_rounded,
                size: 27,
                color: BttColors.textPrimary,
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// One number for the volume line: at or below 100% it is the
  /// plain playback volume; above 100% it is the boost multiplier.
  int _unifiedVolumePercent(AudioSettings settings) =>
      settings.volumeMultiplier > 1.0
          ? (settings.volumeMultiplier.clamp(1.0, 3.0) * 100).round()
          : (settings.playbackVolume.clamp(0.0, 1.0) * 100).round();

  /// The volume line, parallel to the progress line directly below
  /// it: 0–300% on one line. Crossing 100% requires the Settings
  /// gate; without it the line stops at 100% and says why.
  Widget _buildVolumeLine(
      BuildContext context, BttAudioHandler handler, AudioSettings settings) {
    final percent = _unifiedVolumePercent(settings);
    final unlocked = settings.boostOver100Enabled;
    return Padding(
      key: _volumeLineKey,
      padding: const EdgeInsets.only(top: 6),
      child: Column(
        key: const ValueKey('player-volume-line'),
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(Icons.volume_down_rounded,
                  size: 16, color: BttColors.textPrimary),
              Expanded(
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    // Volume quarters ramp, continuous while sliding.
                    activeTrackColor: btQuarterRamp(percent / 300),
                    inactiveTrackColor:
                        BttColors.textPrimary.withValues(alpha: 0.16),
                    thumbColor: btQuarterRamp(percent / 300),
                    overlayShape: SliderComponentShape.noOverlay,
                    trackHeight: 4,
                  ),
                  child: Slider(
                    key: const ValueKey('player-volume-slider'),
                    min: 0.0,
                    max: 3.0,
                    divisions: 60,
                    value: (percent / 100).clamp(0.0, 3.0),
                    onChanged: (v) {
                      if (v > 1.0 && !unlocked) {
                        // Gate: stop at 100%, explain, change nothing
                        // past it.
                        setState(() => _volumeGateHint = true);
                        if (percent != 100) {
                          final next = settings.copyWith(
                              playbackVolume: 1.0, volumeMultiplier: 1.0);
                          ref.read(audioSettingsProvider.notifier).state = next;
                          handler.applyAudioSettings(next);
                        }
                        return;
                      }
                      setState(() => _volumeGateHint = false);
                      final AudioSettings next;
                      if (v <= 1.0) {
                        next = settings.copyWith(
                            playbackVolume: v, volumeMultiplier: 1.0);
                      } else {
                        final preset = AudioSettings.boostPresets.reduce(
                            (a, b) => (a - v).abs() <= (b - v).abs() ? a : b);
                        next = settings.copyWith(
                            playbackVolume: 1.0, volumeMultiplier: preset);
                      }
                      ref.read(audioSettingsProvider.notifier).state = next;
                      handler.applyAudioSettings(next);
                    },
                  ),
                ),
              ),
              Icon(Icons.volume_up_rounded,
                  size: 16, color: BttColors.textPrimary),
              const SizedBox(width: 8),
              Text('$percent%',
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: percent > 100
                            ? BtFlowColors.crimsonBright
                            : BttColors.textPrimary,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                      )),
            ],
          ),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text('0%',
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: BttColors.textPrimary.withValues(alpha: 0.55),
                      fontSize: 11)),
              Text(
                  unlocked
                      ? '100% plain · boost to 300%'
                      : '100% max — enable over 100% in Settings',
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: _volumeGateHint
                          ? BtFlowColors.crimsonBright
                          : BttColors.textPrimary.withValues(alpha: 0.55),
                      fontSize: 11,
                      fontWeight:
                          _volumeGateHint ? FontWeight.w700 : FontWeight.w400)),
              Text('300%',
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: BttColors.textPrimary.withValues(alpha: 0.55),
                      fontSize: 11)),
            ],
          ),
        ],
      ),
    );
  }

  /// Item 8: Lyrics is deep green oil — visibly different from
  /// Like (red), chevron (deep blue) and three-dots (violet).
  Widget _buildLyricsPill(BuildContext context) {
    const ivory = Color(0xFFFAF9F5);
    return BtOilButton(
      key: const ValueKey('player-lyrics-button'),
      spec: BtOilSpec.lyricsGreen,
      shape: BtOilShape.pill,
      width: 132,
      height: 46,
      pressScale: 0.97,
      semanticLabel: 'Lyrics',
      onTap: () => setState(() => _tab = _PlayerTab.lyrics),
      child: const Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.music_note_rounded, size: 19, color: ivory),
          SizedBox(width: 7),
          Text(
            'Lyrics',
            style: TextStyle(
              fontFamily: 'PlusJakartaSans',
              fontSize: 15,
              fontWeight: FontWeight.w700,
              color: ivory,
            ),
          ),
        ],
      ),
    );
  }

  void _showSongData(BuildContext context, Track track) {
    final rows = <(String, String)>[
      ('Title', track.title),
      ('Artist', track.artist),
      if (track.album.isNotEmpty) ('Album', track.album),
      if (track.genre != null && track.genre!.isNotEmpty)
        ('Genre', track.genre!),
      if (track.format.isNotEmpty) ('Format', track.format.toUpperCase()),
      if (track.durationSeconds > 0)
        ('Duration', _fmt(Duration(seconds: track.durationSeconds))),
      if (track.fileSizeBytes > 0)
        (
          'File size',
          '${(track.fileSizeBytes / (1024 * 1024)).toStringAsFixed(1)} MB'
        ),
      if (track.bpm != null)
        (
          'Tempo',
          '${track.bpm!.round()} BPM'
              '${track.isAnalysisEstimated ? ' (estimated)' : ''}'
        ),
      if (track.energyScore != null)
        (
          'Energy',
          '${(track.energyScore! * 100).round()}%'
              '${track.isAnalysisEstimated ? ' (estimated)' : ''}'
        ),
      ('Plays', '${track.playCount}'),
      if (track.sourceProvider.isNotEmpty) ('Source', track.sourceProvider),
    ];
    showBtOilSheet<void>(
      context: context,
      builder: (sheetContext) => Container(
        padding: const EdgeInsets.fromLTRB(22, 20, 22, 22),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Song data',
              style: Theme.of(sheetContext).textTheme.titleLarge?.copyWith(
                    fontFamily: 'Inter',
                    fontWeight: FontWeight.w700,
                  ),
            ),
            const SizedBox(height: 3),
            Text(
              'Read from this song on your phone.',
              style: Theme.of(sheetContext).textTheme.bodyMedium?.copyWith(
                    fontSize: 12.5,
                    color: BttColors.textPrimary.withValues(alpha: 0.82),
                  ),
            ),
            const SizedBox(height: 14),
            for (final (label, value) in rows)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 5),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: 92,
                      child: Text(
                        label,
                        style: Theme.of(sheetContext)
                            .textTheme
                            .bodyMedium
                            ?.copyWith(
                              fontSize: 12.5,
                              color:
                                  BttColors.textPrimary.withValues(alpha: 0.55),
                            ),
                      ),
                    ),
                    Expanded(
                      child: Text(
                        value,
                        style: Theme.of(sheetContext)
                            .textTheme
                            .bodyMedium
                            ?.copyWith(
                              fontSize: 13.5,
                              color: BttColors.textPrimary,
                            ),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// The ONE player-options button (Ahmed): closed, the player shows
  /// only this pill — no four-option rectangle. Pressing it opens a
  /// bottom panel with Queue / Lyrics / Equaliser / Volume / Scan data, all
  /// functions unchanged; the volume bar opens inside the panel.
  Widget _buildOptionsButton(BuildContext context, BttAudioHandler handler,
      PlaybackState? state, Track track) {
    // Item 8: half width + reduced height (62 -> 48); the freed
    // vertical space goes to the cover via the Expanded artwork
    // slot. Still oily mostly-red, label readable.
    const ivory = Color(0xFFFAF9F5);
    return LayoutBuilder(
      builder: (context, constraints) => Center(
        child: BtOilButton(
          key: const ValueKey('player-options-button'),
          spec: BtOilSpec.options,
          shape: BtOilShape.pill,
          width: constraints.maxWidth * 0.5,
          height: 48,
          pressScale: 0.98,
          semanticLabel: 'Player options',
          onTap: () => _showOptionsPanel(context, handler, state, track),
          child: const Padding(
            padding: EdgeInsets.symmetric(horizontal: 12),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.tune_rounded, size: 20, color: ivory),
                  SizedBox(width: 8),
                  Text(
                    'Player options',
                    maxLines: 1,
                    style: TextStyle(
                      fontFamily: 'PlusJakartaSans',
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      color: ivory,
                    ),
                  ),
                  SizedBox(width: 6),
                  Icon(Icons.keyboard_arrow_up_rounded,
                      size: 22, color: ivory),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// U15 redesign (Ahmed 2026-12-27, "awful"): the menu pours out
  /// as an oil-and-water sheet (blue sea, red wave — showBtOilSheet,
  /// blueprint bottom-sheet law) and every option is its OWN
  /// separate oily button floating on it, staggered in like poured
  /// bubbles. No boxed gradient panel, no glass, minimum white:
  /// only text/symbols are ivory, never the oil. The list scrolls
  /// inside a capped height, so BT Connect + Jam (item 6) fit
  /// without cramping on small screens.
  void _showOptionsPanel(BuildContext context, BttAudioHandler handler,
      PlaybackState? state, Track track) {
    showBtOilSheet<void>(
      context: context,
      builder: (sheetContext) => StatefulBuilder(
        builder: (sheetContext, refreshSheet) => ConstrainedBox(
          key: const ValueKey('player-options-panel'),
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(sheetContext).height * 0.84,
          ),
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(18, 12, 18, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 44,
                  height: 5,
                  decoration: BoxDecoration(
                    // Handle is oil-coloured, not white (minimum
                    // white: text/symbols only).
                    color: BtFlowColors.crimsonBright.withValues(alpha: 0.85),
                    borderRadius: BorderRadius.circular(3),
                  ),
                ),
                const SizedBox(height: 14),
                const Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    'Player options',
                    style: TextStyle(
                      fontFamily: 'PlusJakartaSans',
                      color: Color(0xFFFAF9F5),
                      fontSize: 19,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                const SizedBox(height: 14),
                _buildOptionsList(
                  context,
                  handler,
                  state,
                  track,
                  closeSheet: () => Navigator.of(sheetContext).pop(),
                  refreshSheet: () => refreshSheet(() {}),
                ),
                if (_volumeBarOpen) ...[
                  const SizedBox(height: 2),
                  _buildVolumeBar(
                      context, handler, ref.read(audioSettingsProvider)),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Queue / Lyrics / Equaliser / Volume / Scan data / BT Connect /
  /// Jam — ONLY inside the options panel. The queue row still shows
  /// the real next track. Each option carries its own oil dominants
  /// (explicit spec per row, never cycled, so adding rows cannot
  /// recolour the others).
  Widget _buildOptionsList(BuildContext context, BttAudioHandler handler,
      PlaybackState? state, Track track,
      {VoidCallback? closeSheet, VoidCallback? refreshSheet}) {
    return StreamBuilder<List<Track>>(
      stream: handler.queueStream,
      initialData: handler.currentTracks,
      builder: (context, snap) {
        final queue = snap.data ?? handler.currentTracks;
        final index = state?.queueIndex ?? 0;
        Track? next;
        if (!handler.isShuffleEnabled) {
          if (index + 1 < queue.length) {
            next = queue[index + 1];
          } else if (handler.repeatMode == AudioServiceRepeatMode.all &&
              queue.isNotEmpty) {
            next = queue.first;
          }
        }
        final queueLine = queue.length < 2
            ? 'Queue'
            : next != null
                ? 'Next: ${next.title}'
                : '${queue.length} tracks${handler.isShuffleEnabled ? ' · shuffle' : ''}';

        const ivory = Color(0xFFFAF9F5);
        final reduceMotion = MediaQuery.disableAnimationsOf(context);
        var rowIndex = 0;
        Widget row(BtOilSpec spec, IconData icon, String label, String sub,
            VoidCallback onTap,
            {VoidCallback? onLongPress}) {
          final i = rowIndex++;
          return _OilOptionEntrance(
            index: i,
            reduceMotion: reduceMotion,
            child: Padding(
              padding: const EdgeInsets.only(bottom: 11),
              child: BtOilButton(
                spec: spec,
                shape: BtOilShape.pill,
                width: double.infinity,
                // One rhythm for every option (was 54/62 mixed).
                height: 64,
                // A wide pill shrinking to 0.92 read as a collapse;
                // options press gently (transport keeps 0.92).
                pressScale: 0.975,
                semanticLabel: label,
                onTap: onTap,
                // Long-press (song data) rides the hold callback; a
                // long press never also fires the tap.
                onHoldStart: onLongPress,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 18),
                  child: Row(
                    children: [
                      Icon(icon, color: ivory, size: 23),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontFamily: 'PlusJakartaSans',
                                color: ivory,
                                fontSize: 16,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              sub,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: ivory.withValues(alpha: 0.8),
                                fontSize: 12,
                              ),
                            ),
                          ],
                        ),
                      ),
                      Icon(Icons.chevron_right_rounded,
                          color: ivory.withValues(alpha: 0.85), size: 21),
                    ],
                  ),
                ),
              ),
            ),
          );
        }

        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            row(BtOilSpec.menuBlue, Icons.queue_music_rounded, 'Queue',
                queue.isEmpty ? 'Nothing queued yet' : queueLine, () {
              closeSheet?.call();
              showUpNextSheet(context);
            }),
            row(BtOilSpec.menuRed, Icons.music_note_rounded, 'Lyrics',
                'Words, in time with the song', () {
              closeSheet?.call();
              setState(() => _tab = _PlayerTab.lyrics);
            }),
            row(BtOilSpec.menuBright, Icons.tune_rounded, 'Equaliser',
                'EQ, boost and limiter', () {
              closeSheet?.call();
              Navigator.of(context).push(
                BttPageRoute<void>(builder: (_) => const AudioSettingsScreen()),
              );
            }),
            row(
              BtOilSpec.menuDeep,
              Icons.volume_up_rounded,
              'Volume',
              _volumeBarOpen
                  ? 'Plain 100%, boost to 300%'
                  : 'Tap to open the volume bar',
              () {
                setState(() => _volumeBarOpen = !_volumeBarOpen);
                refreshSheet?.call();
              },
            ),
            // Ahmed: Scan data is an option inside Player options,
            // not a pill on the player. Long-press keeps song data.
            row(BtOilSpec.menuSoftRed, Icons.gps_fixed_rounded,
                'Scan data of song', 'Cover, tags and song data', () {
              closeSheet?.call();
              showScanDataSheet(context, ref, track);
            }, onLongPress: () {
              closeSheet?.call();
              _showSongData(context, track);
            }),
            // Item 6 (4.3): BT Connect plays this song on a connected
            // phone; Jam is synchronised party mode. Handlers live in
            // jam_options_sheet.dart.
            row(BtOilSpec.menuConnect, Icons.bluetooth_connected_rounded,
                'BT Connect', 'Play this song on a connected phone', () {
              closeSheet?.call();
              unawaited(showBtConnectSendSheet(
                  context, ref.read(connectServiceProvider)));
            }),
            row(BtOilSpec.menuJam, Icons.groups_rounded, 'Jam',
                'Same song, same moment, on picked phones', () {
              closeSheet?.call();
              unawaited(
                  showJamSheet(context, ref.read(connectServiceProvider)));
            }),
            // Item 10 (4.3): send this song to Ahmed's cloud provider;
            // parts come back into the library. Source picker also
            // offers library/local/link when opened from Connect.
            row(BtOilSpec.menuDeep, Icons.cloud_upload_rounded,
                'Send to cloud provider',
                'Stems and parts from your own cloud', () {
              closeSheet?.call();
              unawaited(showSendToCloudSheet(context, ref,
                  preselectedTrack: track));
            }),
          ],
        );
      },
    );
  }

  /// 4.2 (item 1): volume bar with and without 300% boost. One continuous
  /// slider from 0..300% of the software gain; the 100% mark is the plain
  /// volume, everything past it is the soft-knee boost. The slider only
  /// commits the software AudioSettings multiplier (100–300% presets
  /// above 100%), never a fake hardware volume.
  Widget _buildVolumeBar(
      BuildContext context, BttAudioHandler handler, AudioSettings settings) {
    final theme = Theme.of(context).textTheme;
    final boost = settings.volumeMultiplier.clamp(1.0, 3.0);
    final percent = (boost * 100).round();
    return Container(
      // Oil ground, not glass (U15): crimson into deep sea, flow
      // shape with the tight bottom-left corner, no white fill.
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [BtFlowColors.crimsonDeep, BtFlowColors.deepSea],
        ),
        borderRadius: const BorderRadius.only(
          topLeft: Radius.circular(24),
          topRight: Radius.circular(24),
          bottomRight: Radius.circular(24),
          bottomLeft: Radius.circular(13),
        ),
        border: Border.all(
            color: const Color(0xFFFAF9F5).withValues(alpha: 0.10)),
      ),
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.volume_up_rounded,
                  color: Color(0xFFFAF9F5), size: 17),
              const SizedBox(width: 8),
              Text('Volume',
                  style: theme.bodyMedium?.copyWith(
                      color: BttColors.textPrimary,
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600)),
              const Spacer(),
              Text('$percent%',
                  style: theme.bodyMedium?.copyWith(
                      color: boost > 1.0
                          ? BtFlowColors.crimsonBright
                          : BttColors.textPrimary,
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700)),
            ],
          ),
          SliderTheme(
            data: SliderTheme.of(context).copyWith(
              activeTrackColor: btQuarterRamp(percent / 300),
              inactiveTrackColor: BttColors.textPrimary.withValues(alpha: 0.16),
              thumbColor: btQuarterRamp(percent / 300),
              overlayShape: SliderComponentShape.noOverlay,
              trackHeight: 4,
            ),
            child: Slider(
              min: 1.0,
              max: 3.0,
              divisions: 16,
              value: boost,
              onChanged: (v) {
                // Only real presets: 100, 125, 150, 200, 250, 300 — a
                // continuous slider rounds to the nearest Boost preset.
                final preset = AudioSettings.boostPresets
                    .reduce((a, b) => (a - v).abs() <= (b - v).abs() ? a : b);
                // Same preset while dragging: nothing to re-apply.
                if (preset == settings.volumeMultiplier) return;
                // Ahmed: crossing 100% requires the Settings gate.
                if (preset > 1.0 && !settings.boostOver100Enabled) return;
                ref.read(audioSettingsProvider.notifier).state =
                    settings.copyWith(volumeMultiplier: preset);
                handler.applyAudioSettings(
                    settings.copyWith(volumeMultiplier: preset));
              },
            ),
          ),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text('100% plain',
                  style: theme.bodyMedium?.copyWith(
                      color: BttColors.textPrimary.withValues(alpha: 0.55),
                      fontSize: 11)),
              Text('300% boost',
                  style: theme.bodyMedium?.copyWith(
                      color: BttColors.textPrimary.withValues(alpha: 0.55),
                      fontSize: 11)),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildSeekSection(
    BuildContext context,
    BttAudioHandler handler,
    Duration position,
    double maxMs,
    double currentMs,
    bool playing,
  ) {
    // The v2 stream: a blue-to-terracotta fill with a soft glow,
    // Sharbon walking along it while the song plays. SliderThemeData
    // has no gradient-track slot, so the fill is painted under a
    // transparent-track Slider spanning exactly the thumb-travel
    // range; the Slider still owns the seek gesture, and its thumb
    // is a small ivory droplet under Sharbon's feet.
    final progress = maxMs > 0 ? (currentMs / maxMs).clamp(0.0, 1.0) : 0.0;
    return Column(
      children: [
        LayoutBuilder(
          builder: (context, constraints) {
            const thumbRadius = 10.0;
            final trackWidth = (constraints.maxWidth - thumbRadius * 2)
                .clamp(0.0, double.infinity);
            return SizedBox(
              height: 52,
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  Positioned(
                    left: thumbRadius,
                    right: thumbRadius,
                    bottom: 13,
                    child: Container(
                      height: 6,
                      decoration: BoxDecoration(
                        color: BttColors.textPrimary.withValues(alpha: 0.17),
                        borderRadius: BorderRadius.circular(3),
                      ),
                    ),
                  ),
                  Positioned(
                    left: thumbRadius,
                    bottom: 13,
                    child: Container(
                      width: trackWidth * progress,
                      height: 6,
                      decoration: BoxDecoration(
                        // Seek heats blue -> red along the song.
                        gradient: const LinearGradient(
                          colors: [
                            BtFlowColors.blueCurrentBright,
                            BtFlowColors.blueBase,
                            BtFlowColors.crimsonBright,
                          ],
                          stops: [0, 0.55, 1],
                        ),
                        borderRadius: BorderRadius.circular(3),
                        boxShadow: [
                          BoxShadow(
                            color: BtFlowColors.blueCurrentBright
                                .withValues(alpha: 0.55),
                            blurRadius: 14,
                          ),
                          BoxShadow(
                            color: BtFlowColors.crimsonBright
                                .withValues(alpha: 0.35),
                            blurRadius: 22,
                          ),
                        ],
                      ),
                    ),
                  ),
                  // U11: ONE Charbon in player — the global ink
                  // overlay. No artwork/seek duplicate cats.
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: SliderTheme(
                      data: SliderTheme.of(context).copyWith(
                        activeTrackColor: Colors.transparent,
                        inactiveTrackColor: Colors.transparent,
                        thumbShape: _StreamDropletThumb(progress: progress),
                        overlayShape: SliderComponentShape.noOverlay,
                      ),
                      child: Slider(
                        value: currentMs,
                        min: 0.0,
                        max: maxMs,
                        onChanged: (v) =>
                            handler.seek(Duration(milliseconds: v.round())),
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
        ),
        const SizedBox(height: 2),
        Row(
          children: [
            Text(
              _fmt(position),
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                fontSize: 12,
                color: BttColors.textPrimary.withValues(alpha: 0.66),
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
            const Spacer(),
            Text(
              _fmt(Duration(milliseconds: maxMs.round())),
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                fontSize: 12,
                color: BttColors.textPrimary.withValues(alpha: 0.66),
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
      ],
    );
  }

  /// Item 9 transport: five BT oil buttons, all colours in every
  /// button, dominant pair differs per button (shuffle white+red,
  /// prev two blues, middle exact oil bubble, next blue+red, repeat
  /// soft+red). Middle a little smaller than the old 82 disc, still
  /// biggest. Shuffle/repeat keep the ORIGINAL app symbol shapes;
  /// prev/middle/next clean rounded. Item 19: hold next/previous to
  /// fast-forward/rewind (oil runs faster, icon shows FF/rewind);
  /// tap still skips.
  Widget _buildTransportRow(BttAudioHandler handler, bool playing,
      double currentMs, double maxMs, String trackId) {
    return LayoutBuilder(
      builder: (context, constraints) {
        // Preview proportions 54/66/76/66/54, scaled to fit narrow
        // screens instead of overflowing.
        final k = (constraints.maxWidth / 356).clamp(0.78, 1.05);
        final small = 54 * k;
        final mid = 66 * k;
        final gap = 8 * k;
        const ivory = Color(0xFFFAF9F5);
        return Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            BtOilButton(
              spec: BtOilSpec.shuffle,
              size: small,
              active: handler.isShuffleEnabled,
              semanticLabel: 'Shuffle',
              onTap: () {
                HapticFeedback.lightImpact();
                handler.setShuffleMode(
                  handler.isShuffleEnabled
                      ? AudioServiceShuffleMode.none
                      : AudioServiceShuffleMode.all,
                );
              },
              // Original app shuffle shape; crimson symbol on the
              // white-dominant oil (preview).
              child: Icon(Icons.shuffle,
                  size: 24 * k, color: BtFlowColors.crimson),
            ),
            SizedBox(width: gap),
            BtOilButton(
              spec: BtOilSpec.previous,
              size: mid,
              speedFactor: _holdDirection == -1 ? 3.2 : 1.0,
              semanticLabel: 'Previous, hold to rewind',
              onTap: () {
                HapticFeedback.lightImpact();
                handler.skipToPrevious();
              },
              onHoldStart: () =>
                  _startHold(-1, handler, currentMs, maxMs, trackId),
              onHoldEnd: _endHold,
              child: Icon(
                _holdDirection == -1
                    ? Icons.fast_rewind_rounded
                    : Icons.skip_previous_rounded,
                size: 30 * k,
                color: ivory,
              ),
            ),
            SizedBox(width: gap),
            BtOilButton(
              spec: BtOilSpec.bubble,
              shape: BtOilShape.bubble,
              size: 76 * k,
              playing: playing,
              // Pause tap: shockwave absorbed edges -> centre.
              absorbShock: playing,
              // Item 16: play/pause keeps animation in low mode.
              freezeInLow: false,
              semanticLabel: playing ? 'Pause' : 'Play',
              onTap: () {
                HapticFeedback.lightImpact();
                if (playing) {
                  handler.pause();
                } else {
                  handler.play();
                }
              },
              child: Icon(
                playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                size: 34 * k,
                color: ivory,
              ),
            ),
            SizedBox(width: gap),
            BtOilButton(
              spec: BtOilSpec.next,
              size: mid,
              speedFactor: _holdDirection == 1 ? 3.2 : 1.0,
              semanticLabel: 'Next, hold to fast-forward',
              onTap: () {
                HapticFeedback.lightImpact();
                handler.skipToNext();
              },
              onHoldStart: () =>
                  _startHold(1, handler, currentMs, maxMs, trackId),
              onHoldEnd: _endHold,
              child: Icon(
                _holdDirection == 1
                    ? Icons.fast_forward_rounded
                    : Icons.skip_next_rounded,
                size: 30 * k,
                color: ivory,
              ),
            ),
            SizedBox(width: gap),
            BtOilButton(
              spec: BtOilSpec.repeat,
              size: small,
              active: handler.repeatMode != AudioServiceRepeatMode.none,
              semanticLabel: 'Repeat',
              onTap: () {
                HapticFeedback.lightImpact();
                final next = switch (handler.repeatMode) {
                  AudioServiceRepeatMode.none => AudioServiceRepeatMode.all,
                  AudioServiceRepeatMode.all => AudioServiceRepeatMode.one,
                  _ => AudioServiceRepeatMode.none,
                };
                handler.setRepeatMode(next);
              },
              // Original app repeat shapes.
              child: Icon(
                handler.repeatMode == AudioServiceRepeatMode.one
                    ? Icons.repeat_one
                    : Icons.repeat,
                size: 24 * k,
                color: ivory,
              ),
            ),
          ],
        );
      },
    );
  }

  String _fmt(Duration d) {
    final m = d.inMinutes;
    final s = (d.inSeconds % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }
}

/// One-shot pour-in for an options row: rises and fades with a
/// small per-row delay, like bubbles surfacing in order. Reduced
/// motion renders the row settled immediately.
class _OilOptionEntrance extends StatelessWidget {
  const _OilOptionEntrance({
    required this.index,
    required this.reduceMotion,
    required this.child,
  });
  final int index;
  final bool reduceMotion;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (reduceMotion) return child;
    final start = (index * 0.08).clamp(0.0, 0.55);
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: 0, end: 1),
      duration: const Duration(milliseconds: 520),
      curve: Interval(start, 1, curve: Curves.easeOutCubic),
      builder: (context, t, child) => Opacity(
        opacity: t.clamp(0.0, 1.0),
        child: Transform.translate(
          offset: Offset(0, 18 * (1 - t)),
          child: child,
        ),
      ),
      child: child,
    );
  }
}

/// The stream's thumb: a small ivory droplet at Sharbon's feet, so
/// the seek point stays visible under the walking cat.
class _StreamDropletThumb extends SliderComponentShape {
  const _StreamDropletThumb({this.progress = 0});

  /// Song progress 0..1: the control circle is always the opposite
  /// colour of the seek fill (red core on blue start, blue on red end).
  final double progress;

  @override
  Size getPreferredSize(bool isEnabled, bool isDiscrete) => const Size(20, 20);

  @override
  void paint(
    PaintingContext context,
    Offset thumbCenter, {
    required Animation<double> activationAnimation,
    required Animation<double> enableAnimation,
    required bool isDiscrete,
    required TextPainter labelPainter,
    required RenderBox parentBox,
    required SliderThemeData sliderTheme,
    required TextDirection textDirection,
    required double value,
    required double textScaleFactor,
    required Size sizeWithOverflow,
  }) {
    final canvas = context.canvas;
    canvas.drawCircle(
      thumbCenter,
      9,
      Paint()..color = BtFlowColors.ivory.withValues(alpha: 0.14),
    );
    canvas.drawCircle(
      thumbCenter,
      5.5,
      Paint()
        ..color = Color.lerp(BtFlowColors.crimsonBright,
            BtFlowColors.blueCurrentBright, progress.clamp(0.0, 1.0))!,
    );
  }
}


/// Paints the volume ring: outer arc = plain volume 0–100% in the
/// oily quarters ramp (white -> soft blue 25% -> dark blue 50% ->
/// red 75%+), drawn over a faint full track with a dark edge so the
/// white start stays readable in light mode. Boost 100–300% adds a
/// second inner lap in bright red (arc = boost part / 200%).
class _VolumeRingPainter extends CustomPainter {
  _VolumeRingPainter({required this.percent, required this.trackColor});
  final int percent;
  final Color trackColor;

  @override
  void paint(Canvas canvas, Size size) {
    final centre = Offset(size.width / 2, size.height / 2);
    final outerR = size.shortestSide / 2 - 3;
    final track = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 5
      ..color = trackColor;
    canvas.drawCircle(centre, outerR, track);

    final plain = (percent.clamp(0, 100)) / 100.0;
    if (plain > 0) {
      final edge = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 7
        ..strokeCap = StrokeCap.round
        ..color = const Color(0xFF022644).withValues(alpha: 0.35);
      canvas.drawArc(Rect.fromCircle(center: centre, radius: outerR),
          -math.pi / 2, plain * 2 * math.pi, false, edge);
      final arc = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 5
        ..strokeCap = StrokeCap.round
        ..color = btQuarterRamp(plain);
      canvas.drawArc(Rect.fromCircle(center: centre, radius: outerR),
          -math.pi / 2, plain * 2 * math.pi, false, arc);
    }

    if (percent > 100) {
      final boost = ((percent - 100).clamp(0, 200)) / 200.0;
      final inner = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3.5
        ..strokeCap = StrokeCap.round
        ..color = const Color(0xFFE5484D);
      canvas.drawArc(
          Rect.fromCircle(center: centre, radius: outerR - 6),
          -math.pi / 2,
          boost * 2 * math.pi,
          false,
          inner);
    }
  }

  @override
  bool shouldRepaint(_VolumeRingPainter old) =>
      old.percent != percent || old.trackColor != trackColor;
}
