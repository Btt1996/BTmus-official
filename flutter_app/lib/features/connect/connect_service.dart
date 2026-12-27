// Btmus Connect service — same-Wi-Fi peer-to-peer, zero server.
//
// Discovery is the official stacks through bonsoir 7.1.5 (source-checked
// 2026-12-15): iOS NWBrowser + DNSServiceRegister (system Bonjour, one
// declared type `_btmus._tcp`, no restricted multicast entitlement),
// Android NSD with the plugin's own WifiManager.MulticastLock (needed on
// Android 11). Then direct TCP (dart:io), IPv4, ephemeral port.
//
// Advertised: a generic random per-launch instance name only. No ID, no
// hash of the ID, no device name, no identifying TXT (bonsoir's default
// generic `lib=bonsoir` attribute stays, because the plugin documents
// non-empty attributes as required — it identifies the library, not the
// phone or the user). Authentication happens after connect; a stranger's
// Btmus on a shared network simply fails it and is backed off.
//
// Off until an ID exists. First discovery should be triggered from the
// visible Connect screen so iOS shows its Local Network prompt in the
// foreground (TN3179: a first background operation is silently denied,
// and the triggering operation may be denied before the user answers —
// hence the retries here).
import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:audio_service/audio_service.dart';
import 'package:bonsoir/bonsoir.dart';
import 'package:flutter/widgets.dart';

import '../../app/perf/resource_mode.dart';
import '../../core/services/btt_audio_handler.dart';
import '../../data/models/audio_settings.dart';
import '../../data/models/track.dart';
import '../../data/repositories/library_repository.dart';
import '../../data/repositories/playlist_repository.dart';
import 'connect_identity.dart';
import 'connect_library.dart';
import 'connect_library_engine.dart';
import 'connect_local_host.dart';
import 'connect_node.dart';
import 'connect_protocol.dart';
import 'connect_store.dart';
import 'connect_transport.dart';
import 'jam.dart';

const String connectServiceType = '_btmus._tcp';

class ConnectService extends ChangeNotifier with WidgetsBindingObserver {
  ConnectService(this._handler,
      {required LibraryRepository library,
      required PlaylistRepository playlists,
      ConnectIdentity? identity})
      : _identity = identity ?? ConnectIdentity(SecureConnectStore()),
        _library = library,
        _host = ConnectLocalHost(_handler, library, playlists);

  final BttAudioHandler _handler;
  final LibraryRepository _library;
  final ConnectLocalHost _host;
  final ConnectIdentity _identity;
  final Random _random = Random.secure();

  String? _connectId;
  bool _loaded = false;
  bool _starting = false;
  String? _status;
  String _deviceName = Platform.isIOS ? 'iPhone' : 'Android';

  ConnectNode? _node;
  ConnectLibraryEngine? _engine;
  StreamSubscription<void>? _engineSub;
  bool _shareLibrary = true; // default ON; loaded before the node starts
  ServerSocket? _server;
  BonsoirBroadcast? _broadcast;
  BonsoirDiscovery? _discovery;
  StreamSubscription<BonsoirDiscoveryEvent>? _discoverySub;
  StreamSubscription<void>? _nodeSub;
  final List<StreamSubscription<Object?>> _handlerSubs = [];
  Timer? _stateTimer;
  Timer? _retryTimer;
  Timer? _rebrowseTimer;
  Timer? _debounce;
  String? _instanceName;
  bool _disposed = false;
  String _lastSignature = '';
  int _startFailures = 0;

  /// instance name → (next attempt, failures). IPs are never stored as
  /// truth; rediscovery is the reconnect path.
  final Map<String, ({DateTime next, int failures})> _backoff = {};
  final Map<String, String> _instancePeer = {};
  final Set<String> _dialling = {};

  bool get loaded => _loaded;
  bool get configured => _connectId != null;

  /// For the Connect screen's show/copy only. Never log this.
  String? get connectId => _connectId;
  bool get running => _node != null;
  String? get status => _status;
  String get deviceName => _deviceName;
  List<ConnectPeer> get peers => _node?.peers ?? const [];

  /// Playing track, for sending its file to a BTshare (item 9).
  Track? get currentTrackForShare => _handler.currentTrack;
  ConnectPeer? peer(String deviceId) => _node?.peer(deviceId);

  bool sendCommand(String peerDeviceId, ConnectCommand command) =>
      _node?.sendCommand(peerDeviceId, command) ?? false;

  // ── 3.2 library + transfer (engine exists while the node runs) ──

  bool get shareLibrary => _shareLibrary;
  ConnectPendingOffer? get pendingOffer => _engine?.pendingOffer;
  List<ConnectTransferInfo> get transfers => _engine?.transfers ?? const [];
  ConnectTransferInfo? transferFor(String peerId) =>
      _engine?.transferFor(peerId);

  /// Bumped after a received import; connect_providers listens and
  /// refreshes the library providers.
  int get libraryRevision => _engine?.libraryRevision ?? 0;

  ConnectLibraryEngine get _requireEngine {
    final engine = _engine;
    if (engine == null) {
      throw const ConnectFeatureException(
          'unreachable', 'Connect is not running on this phone yet.');
    }
    return engine;
  }

  Future<ConnectLibraryIndex> fetchIndex(String peerId) =>
      _requireEngine.fetchIndex(peerId);

  Future<ConnectLibraryPage> fetchPage(String peerId,
          {String source = 'library',
          String? playlistId,
          String query = '',
          int page = 0,
          String? snapshot}) =>
      _requireEngine.fetchPage(peerId,
          source: source,
          playlistId: playlistId,
          query: query,
          page: page,
          snapshot: snapshot);

  Future<void> playOnPeer(String peerId, ConnectRemoteTrack track,
          {String source = 'library',
          String? playlistId,
          String query = '',
          int? queueIndex}) =>
      _requireEngine.playOnPeer(peerId, track,
          source: source,
          playlistId: playlistId,
          query: query,
          queueIndex: queueIndex);

  Future<void> queueOnPeer(String peerId, ConnectRemoteTrack track,
          {required bool next}) =>
      _requireEngine.queueOnPeer(peerId, track, next: next);

  Future<List<ConnectTransferOutcome>> pullMany(
          String peerId, List<ConnectRemoteTrack> tracks,
          {bool confirmedLarge = false}) =>
      _requireEngine.pullMany(peerId, tracks, confirmedLarge: confirmedLarge);

  Future<ConnectTransferOutcome> pushTrack(String peerId, String trackId) =>
      _requireEngine.push(peerId, trackId);

  Future<void> cancelTransfer(String peerId) async {
    await _engine?.cancelTransfer(peerId);
  }

  Future<ConnectTransferOutcome> acceptPendingOffer() =>
      _requireEngine.acceptPendingOffer();

  void declinePendingOffer() => _engine?.declinePendingOffer();

  /// This phone's tracks, for "Send from this phone".
  Future<List<ConnectLocalTrack>> localTracks({String query = ''}) =>
      _host.tracks(query: query);

  /// Hashes already here, for the browse badge.
  Future<Set<String>> localSha256s() async => {
        for (final t in await _host.tracks())
          if (t.sha256.isNotEmpty) t.sha256,
      };

  Future<void> setShareLibrary(bool value) async {
    _shareLibrary = value;
    await _identity.saveShareLibrary(value);
    _engine?.setSharing(value); // re-advertises caps immediately
    notifyListeners();
  }

  /// Guarded startup: no-op without a saved ID, safe to call repeatedly
  /// (after first frame, on resume, from the Connect screen).
  Future<void> startIfConfigured() async {
    if (_disposed || _starting || _node != null) return;
    _starting = true;
    try {
      _connectId = await _identity.loadId();
      _deviceName = await _identity.deviceName() ??
          (Platform.isIOS ? 'iPhone' : 'Android');
      _shareLibrary = await _identity.shareLibrary();
      _loaded = true;
      notifyListeners();
      final id = _connectId;
      if (id == null) return;
      await _start(id);
      _startFailures = 0;
      _status = null;
    } catch (_) {
      // Local Network denial, no Wi-Fi, plugin failure: stay honest and
      // retry with backoff — TN3179's deny-the-triggering-operation case
      // is exactly a retry-then-works situation.
      await _teardownNetwork();
      _status = 'Connect could not start on this network yet. '
          'Check Wi-Fi and the Local Network permission, then try again.';
      _scheduleRetry();
    } finally {
      _starting = false;
      notifyListeners();
    }
  }

  void _scheduleRetry() {
    if (_disposed) return;
    _retryTimer?.cancel();
    final seconds = min(30, 2 << min(_startFailures++, 4));
    _retryTimer = Timer(Duration(seconds: seconds), () {
      unawaited(startIfConfigured());
    });
  }

  Future<void> _start(String id) async {
    final deviceId = await _identity.deviceId();
    final engine = ConnectLibraryEngine(
      host: _host,
      stagingDirectory: connectStagingDirectory,
      sharing: _shareLibrary,
    );
    _engine = engine;
    _engineSub = engine.changes.listen((_) => notifyListeners());
    final node = ConnectNode(
      deviceId: deviceId,
      connectId: id,
      deviceName: _deviceName,
      platform: Platform.isIOS ? 'iOS' : 'Android',
      stateProvider: _localState,
      onCommand: _execute,
      extension: _JamExtension(engine, this),
    );
    _node = node;
    _nodeSub = node.changes.listen((_) => notifyListeners());

    // Both phones listen. IPv4 only in 3.1, ephemeral port.
    final server = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
    _server = server;
    server.listen((socket) {
      if (_node != node || node.pendingCount >= 8) {
        socket.destroy();
        return;
      }
      node.attachResponder(SocketConnectChannel(socket));
    }, onError: (_) {});

    _instanceName =
        'btmus-${List.generate(8, (_) => 'abcdefghjkmnpqrstuvwxyz23456789'[_random.nextInt(31)]).join()}';
    final broadcast = BonsoirBroadcast(
      printLogs: false,
      service: BonsoirService(
        name: _instanceName!,
        type: connectServiceType,
        port: server.port,
      ),
    );
    _broadcast = broadcast;
    await broadcast.initialize();
    await broadcast.start();
    await _startDiscovery();

    WidgetsBinding.instance.addObserver(this);
    _handlerSubs.addAll([
      _handler.playbackState.listen((_) => _stateMaybeChanged()),
      _handler.currentTrackStream.listen((_) => _stateMaybeChanged()),
      _handler.settingsStream.listen((_) => _stateMaybeChanged()),
    ]);
    // State on change (above) + every ~2 s while playing (4 s in
    // Minimal experience, item 12 — skip alternate ticks so toggling
    // applies immediately); the controller extrapolates between updates.
    var stateTicks = 0;
    _stateTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      stateTicks++;
      if (BtResourceMode.low.value && stateTicks.isOdd) return;
      if (_handler.playbackState.value.playing) _node?.broadcastState();
    });
    // A quiet re-browse while unconnected: covers the iOS prompt having
    // denied the first browse, router/IP changes and stale records.
    // Minimal: every other tick (50 s).
    var rebrowseTicks = 0;
    _rebrowseTimer = Timer.periodic(const Duration(seconds: 25), (_) {
      rebrowseTicks++;
      if (BtResourceMode.low.value && rebrowseTicks.isOdd) return;
      if (_node != null && peers.isEmpty) unawaited(_restartDiscovery());
    });
  }

  Future<void> _startDiscovery() async {
    final discovery =
        BonsoirDiscovery(type: connectServiceType, printLogs: false);
    _discovery = discovery;
    await discovery.initialize();
    _discoverySub = discovery.eventStream?.listen((event) {
      switch (event) {
        case BonsoirDiscoveryServiceFoundEvent(:final service):
          if (service.name != _instanceName) {
            // resolveService is FutureOr<void> in bonsoir 7.1.5.
            unawaited(Future<void>.sync(
                    () => discovery.serviceResolver.resolveService(service))
                .onError((_, __) {}));
          }
        case BonsoirDiscoveryServiceResolvedEvent(:final service):
          _maybeDial(service);
        case BonsoirDiscoveryServiceUpdatedEvent(:final service):
          _maybeDial(service);
        default:
          break;
      }
    }, onError: (_) {});
    await discovery.start();
  }

  Future<void> _restartDiscovery() async {
    try {
      await _discoverySub?.cancel();
      await _discovery?.stop();
      if (_node != null) await _startDiscovery();
    } catch (_) {
      // Next rebrowse tick or a manual search tries again.
    }
  }

  /// Manual "search again" from the Connect screen (also the foreground
  /// retry after the iOS Local Network alert).
  Future<void> searchAgain() async {
    _backoff.clear();
    if (_node == null) {
      await startIfConfigured();
    } else {
      await _restartDiscovery();
    }
    notifyListeners();
  }

  void _maybeDial(BonsoirService service) {
    final node = _node;
    if (node == null || service.name == _instanceName) return;
    final knownPeer = _instancePeer[service.name];
    if (knownPeer != null && node.peer(knownPeer) != null) return;
    if (_dialling.contains(service.name) || node.pendingCount >= 4) return;
    final backoff = _backoff[service.name];
    if (backoff != null && DateTime.now().isBefore(backoff.next)) return;
    // IPv4 only in 3.1; bonsoir may also report IPv6 addresses.
    final ipv4 = service.hostAddresses
        .where((a) =>
            InternetAddress.tryParse(a)?.type == InternetAddressType.IPv4)
        .firstOrNull;
    if (ipv4 == null || service.port <= 0) return;
    _dialling.add(service.name);
    unawaited(_dial(node, service.name, ipv4, service.port));
  }

  Future<void> _dial(
      ConnectNode node, String instance, String host, int port) async {
    try {
      final socket =
          await Socket.connect(host, port, timeout: const Duration(seconds: 4));
      if (_node != node) {
        socket.destroy();
        return;
      }
      final connection = node.attachInitiator(
        SocketConnectChannel(socket),
        onAuthenticated: (deviceId) {
          _instancePeer[instance] = deviceId;
          _backoff.remove(instance);
        },
      );
      unawaited(connection.done.then((_) {
        // Failed auth (a stranger's Btmus, or a different ID) and dead
        // sockets both back off per instance: 1 s → 30 s with jitter.
        final failures = (_backoff[instance]?.failures ?? 0) + 1;
        final seconds = min(30, 1 << min(failures - 1, 5));
        _backoff[instance] = (
          next: DateTime.now().add(
              Duration(seconds: seconds, milliseconds: _random.nextInt(500))),
          failures: failures,
        );
      }));
    } catch (_) {
      final failures = (_backoff[instance]?.failures ?? 0) + 1;
      _backoff[instance] = (
        next: DateTime.now()
            .add(Duration(seconds: min(30, 1 << min(failures - 1, 5)))),
        failures: failures,
      );
    } finally {
      _dialling.remove(instance);
    }
  }

  // ── Local playback: state out, commands in. Zero handler changes. ──

  ConnectPlaybackState _localState() {
    final playback = _handler.playbackState.value;
    final track = _handler.currentTrack;
    final durationMs = _handler.mediaItem.value?.duration?.inMilliseconds ??
        (track == null ? 0 : track.durationSeconds * 1000);
    return ConnectPlaybackState(
      playing: playback.playing,
      title: track?.title,
      artist: track?.artist,
      durationMs: durationMs,
      positionMs: playback.position.inMilliseconds,
      positionAtMs: DateTime.now().millisecondsSinceEpoch,
      shuffle: _handler.isShuffleEnabled,
      repeat: switch (_handler.repeatMode) {
        AudioServiceRepeatMode.one => 'one',
        AudioServiceRepeatMode.all || AudioServiceRepeatMode.group => 'all',
        AudioServiceRepeatMode.none => 'none',
      },
      boost: _handler.audioSettings.volumeMultiplier.clamp(1.0, 3.0),
      volume: _handler.audioSettings.playbackVolume.clamp(0.0, 1.0),
      index: playback.queueIndex ?? -1,
      queueLength: _handler.currentTracks.length,
    );
  }

  void _stateMaybeChanged() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 250), () {
      final s = _localState();
      // Position alone is not a change; the 2 s tick covers it.
      final signature = '${s.playing}|${s.title}|${s.artist}|'
          '${s.durationMs}|${s.shuffle}|${s.repeat}|${s.boost}|${s.volume}|'
          '${s.index}|${s.queueLength}';
      if (signature != _lastSignature) {
        _lastSignature = signature;
        _node?.broadcastState();
      }
    });
  }

  Future<bool> _execute(ConnectCommand command) async {
    switch (command.name) {
      case 'play':
        await _handler.play();
      case 'pause':
        await _handler.pause();
      case 'next':
        await _handler.skipToNext();
      case 'previous':
        await _handler.skipToPrevious();
      case 'seek':
        final seekMs = command.seekMs;
        if (seekMs == null) return false;
        final durationMs = _localState().durationMs;
        final maxMs = durationMs > 500 ? durationMs - 500 : durationMs;
        await _handler
            .seek(Duration(milliseconds: seekMs.clamp(0, max(0, maxMs))));
      case 'shuffle':
        final on = command.shuffle;
        if (on == null) return false;
        await _handler.setShuffleMode(
            on ? AudioServiceShuffleMode.all : AudioServiceShuffleMode.none);
      case 'repeat':
        final repeat = command.repeat;
        if (repeat == null) return false;
        await _handler.setRepeatMode(switch (repeat) {
          'one' => AudioServiceRepeatMode.one,
          'all' => AudioServiceRepeatMode.all,
          _ => AudioServiceRepeatMode.none,
        });
      case 'boost':
        final boost = command.boost;
        if (boost == null) return false;
        // Btmus software Boost presets only, 100–300%. Never a fake
        // system volume, never below the phone's own volume.
        final preset = AudioSettings.boostPresets
            .reduce((a, b) => (a - boost).abs() <= (b - boost).abs() ? a : b);
        await _handler.applyAudioSettings(
            _handler.audioSettings.copyWith(volumeMultiplier: preset));
      case 'volume':
        // 4.2 (item 2): remote volume. 0.0..1.0 of the peer's plain
        // playback volume (software attenuation on top of Boost). The
        // peer's Boost preset is left untouched.
        final volume = command.volume;
        if (volume == null) return false;
        await _handler.applyAudioSettings(_handler.audioSettings
            .copyWith(playbackVolume: volume.clamp(0.0, 1.0)));
      case 'jamSync':
        // 4.2 Jam (item 3): leader asks — just broadcast our state so the
        // leader's checker sees our real position.
        _node?.broadcastState();
      case 'jamFix':
        // 4.2 Jam (item 3): [seekMs] is the target the leader computed
        // (leader position + hop lead). Seek there like any normal seek.
        final targetMs = command.seekMs;
        if (targetMs == null) return false;
        final localMax = _localState().durationMs;
        final maxMs = localMax > 500 ? localMax - 500 : localMax;
        await _handler
            .seek(Duration(milliseconds: targetMs.clamp(0, max(0, maxMs))));
      case 'jamStart':
        // 4.2 Jam (item 3): play the SAME song here too, so two or more
        // phones start it together. Match the leader's track in OUR own
        // library by track id first, then by title (the two phones' ids
        // differ — the same file was imported separately).
        final tracks = await _library.getAllTracks();
        if (tracks.isEmpty) return false;
        final local = _matchJamTrack(tracks, command);
        if (local < 0) return false;
        await _handler.setTrackQueueAndPlay(tracks, initialIndex: local);
        if (command.seekMs != null && command.seekMs! > 0) {
          await _handler.seek(Duration(milliseconds: command.seekMs!));
        }
        _legacyJamActive = true;
        notifyListeners();
      default:
        return false;
    }
    return true;
  }

  /// Match a jamStart command against this phone's library: exact track
  /// id first, then a normalised title (+ artist if both present).
  /// Returns the index or -1.
  int _matchJamTrack(List<Track> tracks, ConnectCommand command) {
    final id = command.trackId;
    if (id != null && id.isNotEmpty) {
      final byId = tracks.indexWhere((t) => t.id == id);
      if (byId >= 0) return byId;
    }
    final wanted = (command.title ?? '').trim().toLowerCase();
    if (wanted.isEmpty) return -1;
    final exact = tracks.indexWhere((t) => t.title.trim().toLowerCase() == wanted);
    if (exact >= 0) return exact;
    // Loose: one title contains the other (e.g. "Song (Remaster)").
    return tracks.indexWhere((t) {
      final title = t.title.trim().toLowerCase();
      return title.isNotEmpty && (title.contains(wanted) || wanted.contains(title));
    });
  }

  // ── Jam (4.3, Ahmed item 6): real party mode ─────────────────────────
  //
  // Host: pick connected phones → each is clock-measured, invited, and
  // (if it lacks the song) sent the file through the existing Connect
  // transfer — the receiving phone still taps accept, that consent
  // boundary is not bypassed — then everyone plays the same song at a
  // shared scheduled instant. The host never interrupts its own
  // playback: guests seek to where the host WILL be at the start
  // instant. A 500 ms poller classifies host play/pause/seek/track
  // changes (jamClassifyHostChange) and broadcasts them; a 2 s checker
  // measures real drift per guest and seeks only past the hysteresis
  // thresholds in jam.dart. Jam is not tied to one song: queue advance
  // broadcasts the next track (prefetch attempted during the current
  // song), and the session lives until the host exits or a guest
  // leaves. Pause propagates and pauses everyone; it does not end the
  // session — pressing play resumes all phones together.
  //
  // Exit semantics (chosen, documented): host exits → guests are told
  // to pause, host keeps playing. Guest leaves → that guest pauses
  // itself and stops obeying; the rest keep jamming. Host disconnects
  // → guest keeps playing the current song to its end and Jam is over
  // there (no fake "still in sync").
  //
  // Guest: obeys jam.control whatever screen is showing. Local pause
  // while in a Jam is overridden by the next checker pass (the host
  // re-sends play) — leaving is the way out, and the UI says so.
  //
  // Scope, honestly: same Wi-Fi only. Connect discovery is local
  // (Bonjour/NSD); there is no server and Jam does not cross the
  // internet in this build.

  JamRole _jamRole = JamRole.none;
  String? _jamSessionId;
  final Map<String, JamPeerStatus> _jamPeers = {};
  final Map<String, JamClockEstimate> _jamClocks = {};
  final Map<String, int> _jamLastFixAtMs = {};
  final Set<String> _jamAcceptedTransfer = {};
  final Set<String> _jamEnsuring = {};
  Timer? _jamTimer; // checker
  Timer? _jamPollTimer; // host event poller
  JamHostSnapshot? _jamLastSnapshot;
  bool _jamStarting = false;

  // Guest side.
  String? _jamGuestHostId;
  String _jamGuestHostName = '';
  int _jamGuestOffsetMs = 0; // guestClock − hostClock, from join timing
  Timer? _jamGuestTimer;
  bool _legacyJamActive = false;

  JamRole get jamRole => _jamRole;
  bool get jamActive => _jamRole != JamRole.none || _legacyJamActive;
  bool get jamHosting => _jamRole == JamRole.host;
  bool get jamGuest => _jamRole == JamRole.guest;
  String get jamGuestHostName => _jamGuestHostName;
  List<JamPeerStatus> get jamPeers => List.unmodifiable(_jamPeers.values);

  /// Kept for the old checker UI contract; the 4.3 screen reads
  /// [jamPeers] (per-phone drift) instead.
  JamCheckResult? lastJamCheck;
  DateTime? _lastJamCheckAt;
  int? get jamAgeMs => _lastJamCheckAt == null
      ? null
      : DateTime.now().difference(_lastJamCheckAt!).inMilliseconds;

  JamTrackRef _refOf(Track t) => JamTrackRef(
        title: t.title,
        artist: t.artist,
        sha256: t.sha256,
        durationMs: t.durationSeconds * 1000,
      );

  JamTrackRef? get _jamCurrentRef {
    final t = _handler.currentTrack;
    return t == null ? null : _refOf(t);
  }

  JamTrackRef? get _jamNextRef {
    final queue = _handler.currentTracks;
    final index = _handler.playbackState.value.queueIndex ?? -1;
    return jamNextTrackRef(
      [for (final t in queue) _refOf(t)],
      index,
      repeatAll: _handler.repeatMode == AudioServiceRepeatMode.all ||
          _handler.repeatMode == AudioServiceRepeatMode.group,
      shuffle: _handler.isShuffleEnabled,
    );
  }

  void _setJamPeer(JamPeerStatus status) {
    _jamPeers[status.peerId] = status;
    notifyListeners();
  }

  /// Start hosting a Jam with [peerIds]. Phones that cannot join are
  /// reported per-phone in [jamPeers] with the real reason; the Jam
  /// runs with whoever joined. Returns true if at least one joined.
  Future<bool> startJamWith(Set<String> peerIds) async {
    final node = _node;
    if (node == null || _jamStarting || peerIds.isEmpty) return false;
    if (_jamRole == JamRole.guest) return false;
    final track = _handler.currentTrack;
    if (track == null) return false;
    _jamStarting = true;
    _jamRole = JamRole.host;
    _jamSessionId =
        'jam-${DateTime.now().microsecondsSinceEpoch}-${_random.nextInt(1 << 30)}';
    _jamPeers.clear();
    _jamClocks.clear();
    _jamLastFixAtMs.clear();
    _jamAcceptedTransfer.clear();
    notifyListeners();
    try {
      // Invite everyone in parallel; each phone's outcome is its own.
      await Future.wait([
        for (final peerId in peerIds) _jamInvite(peerId),
      ]);
      final joined = _jamPeers.values.where((p) => p.isJoined).length;
      if (joined == 0) {
        _jamRole = JamRole.none;
        _jamSessionId = null;
        notifyListeners();
        return false;
      }
      _jamLastSnapshot = _jamSnapshot();
      // Minimal experience (item 12): host poll 500 ms -> 1 s and
      // drift check 2 s -> 4 s by skipping alternate ticks, so
      // toggling mid-Jam applies at once. See BtResourceMode
      // interval getters for the stated numbers.
      _jamPollTimer?.cancel();
      var jamPollTicks = 0;
      _jamPollTimer =
          Timer.periodic(const Duration(milliseconds: 500), (_) {
        jamPollTicks++;
        if (BtResourceMode.low.value && jamPollTicks.isOdd) return;
        _jamPollHost();
      });
      _jamTimer?.cancel();
      var jamCheckTicks = 0;
      _jamTimer = Timer.periodic(const Duration(seconds: 2), (_) {
        jamCheckTicks++;
        if (BtResourceMode.low.value && jamCheckTicks.isOdd) return;
        unawaited(_jamCheckAll());
      });
      unawaited(_jamCheckAll());
      // Prefetch the next song where it is missing (only auto-sends to
      // a phone that already accepted a transfer this Jam; otherwise
      // the UI offers the send so no consent dialog ambushes anyone
      // mid-song).
      unawaited(_jamPrefetchNext());
      notifyListeners();
      return true;
    } finally {
      _jamStarting = false;
    }
  }

  Future<void> _jamInvite(String peerId) async {
    final node = _node;
    final peer = node?.peer(peerId);
    if (node == null || peer == null) {
      _setJamPeer(JamPeerStatus(
          peerId: peerId,
          name: 'Phone',
          phase: JamPeerPhase.notJoined,
          reason: 'not connected'));
      return;
    }
    final name = peer.name;
    void fail(String reason) => _setJamPeer(JamPeerStatus(
        peerId: peerId,
        name: name,
        phase: JamPeerPhase.notJoined,
        reason: reason));
    if (!peer.caps.contains(connectCapJam)) {
      // 4.2 or older: it would silently ignore jam.* — say so instead
      // of pretending. Remote control still works on that phone.
      fail('update BTmus on $name to 4.3 to Jam');
      return;
    }
    _setJamPeer(JamPeerStatus(
        peerId: peerId, name: name, phase: JamPeerPhase.checkingClock));
    final clockOk = await _jamMeasureClock(peerId, samples: 3);
    if (!clockOk) {
      fail('could not measure its clock — keep BTmus open there');
      return;
    }
    _setJamPeer(JamPeerStatus(
        peerId: peerId, name: name, phase: JamPeerPhase.joining));
    var result = await _jamSendJoin(peerId);
    if (result == 'missing') {
      // Transfer first, then join. The other phone taps accept.
      final track = _handler.currentTrack;
      if (track == null) {
        fail('nothing playing here');
        return;
      }
      _setJamPeer(JamPeerStatus(
          peerId: peerId, name: name, phase: JamPeerPhase.transferring));
      final outcome = await pushTrack(peerId, track.id);
      if (!outcome.ok) {
        fail(outcome.message.isEmpty
            ? 'transfer ${outcome.code}'
            : outcome.message);
        return;
      }
      _jamAcceptedTransfer.add(peerId);
      _setJamPeer(JamPeerStatus(
          peerId: peerId, name: name, phase: JamPeerPhase.joining));
      result = await _jamSendJoin(peerId);
    }
    if (result == 'ok') {
      _setJamPeer(JamPeerStatus(
          peerId: peerId, name: name, phase: JamPeerPhase.joined));
    } else {
      fail(result);
    }
  }

  /// Sends jam.join with a fresh scheduled start. Returns 'ok',
  /// 'missing', or a human error string.
  Future<String> _jamSendJoin(String peerId) async {
    final node = _node;
    final sessionId = _jamSessionId;
    final ref = _jamCurrentRef;
    if (node == null || sessionId == null || ref == null) {
      return 'Jam is not running';
    }
    final state = _localState();
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final startAt = nowMs + jamScheduleLeadMs;
    final positionAtStart =
        state.positionMs + (state.playing ? jamScheduleLeadMs : 0);
    try {
      final m = await node.request(
        peerId,
        'jam.join',
        JamJoinRequest(
          sessionId: sessionId,
          hostName: _deviceName,
          track: ref,
          nextTrack: _jamNextRef,
          positionMs: positionAtStart,
          startAtHostMs: startAt,
          playing: state.playing,
        ).toJson(),
        timeout: const Duration(seconds: 10),
      );
      if (m.body['ok'] == true) return 'ok';
      final code = m.body['code'];
      if (code == 'missing') return 'missing';
      final message = m.body['message'];
      return message is String && message.isNotEmpty
          ? message
          : 'that phone refused the Jam (${code ?? 'error'})';
    } on TimeoutException {
      return 'that phone did not answer — keep BTmus open there';
    } catch (_) {
      return 'that phone is not reachable on this Wi-Fi';
    }
  }

  /// NTP-style clock measurement. Returns false if no usable sample.
  Future<bool> _jamMeasureClock(String peerId, {int samples = 1}) async {
    final node = _node;
    if (node == null) return false;
    final estimate = _jamClocks.putIfAbsent(peerId, JamClockEstimate.new);
    var got = false;
    for (var i = 0; i < samples; i++) {
      final t0 = DateTime.now().millisecondsSinceEpoch;
      try {
        final m = await node.request(
          peerId,
          'jam.clock',
          {'t0': t0},
          timeout: const Duration(seconds: 3),
        );
        final t3 = DateTime.now().millisecondsSinceEpoch;
        final t1 = m.body['t1'];
        final t2 = m.body['t2'];
        if (t1 is num && t2 is num) {
          final sample = jamClockSample(
              t0: t0, t1: t1.toInt(), t2: t2.toInt(), t3: t3);
          if (sample != null) {
            estimate.add(sample);
            got = true;
          }
        }
      } catch (_) {
        // One lost ping is not fatal; the checker retries every cycle.
      }
    }
    return got || estimate.hasSample;
  }

  JamHostSnapshot _jamSnapshot() {
    final state = _localState();
    return JamHostSnapshot(
      trackKey: _jamCurrentRef?.key ?? '',
      playing: state.playing,
      positionMs: state.positionMs,
      atMs: DateTime.now().millisecondsSinceEpoch,
    );
  }

  /// Host poller: classify what Ahmed just did and broadcast it.
  void _jamPollHost() {
    if (_jamRole != JamRole.host) return;
    final now = _jamSnapshot();
    final prev = _jamLastSnapshot;
    _jamLastSnapshot = now;
    if (prev == null) return;
    final event = jamClassifyHostChange(prev, now);
    if (event == JamHostEvent.none) return;
    final sessionId = _jamSessionId;
    if (sessionId == null) return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final JamControl control;
    switch (event) {
      case JamHostEvent.pause:
        control = JamControl(
            sessionId: sessionId, action: 'pause', positionMs: now.positionMs);
      case JamHostEvent.play:
        control = JamControl(
          sessionId: sessionId,
          action: 'play',
          positionMs: now.positionMs + 900,
          startAtHostMs: nowMs + 900,
          track: _jamCurrentRef,
          nextTrack: _jamNextRef,
        );
      case JamHostEvent.seek:
        control = JamControl(
          sessionId: sessionId,
          action: 'seek',
          positionMs: now.positionMs + (now.playing ? 700 : 0),
          startAtHostMs: nowMs + 700,
          track: _jamCurrentRef,
          nextTrack: _jamNextRef,
        );
      case JamHostEvent.trackChange:
        control = JamControl(
          sessionId: sessionId,
          action: 'track',
          positionMs: now.positionMs + (now.playing ? 900 : 0),
          startAtHostMs: nowMs + 900,
          track: _jamCurrentRef,
          nextTrack: _jamNextRef,
        );
        // New song: yesterday's drift numbers are meaningless, and the
        // next-next song may need prefetching.
        for (final p in _jamPeers.values.toList()) {
          if (p.isJoined) {
            _jamPeers[p.peerId] =
                p.copyWith(phase: JamPeerPhase.joined, clearDrift: true);
          }
        }
        unawaited(_jamPrefetchNext());
      case JamHostEvent.none:
        return;
    }
    _jamBroadcast(control);
    notifyListeners();
  }

  void _jamBroadcast(JamControl control) {
    final node = _node;
    if (node == null) return;
    for (final p in _jamPeers.values) {
      if (p.isJoined) node.sendTo(p.peerId, 'jam.control', control.toJson());
    }
  }

  /// Checker: measure every joined guest's real drift, correct past
  /// the hysteresis thresholds, re-assert play/pause/track if a guest
  /// diverged (local pause, missed broadcast, early queue advance).
  Future<void> _jamCheckAll() async {
    final node = _node;
    final sessionId = _jamSessionId;
    if (node == null || sessionId == null || _jamRole != JamRole.host) return;
    final host = _localState();
    final hostRef = _jamCurrentRef;
    final samples = <JamDriftSample>[];
    for (final status in _jamPeers.values.toList()) {
      if (!status.isJoined) continue;
      final peerId = status.peerId;
      unawaited(_jamMeasureClock(peerId));
      try {
        final m = await node.request(
          peerId,
          'jam.position',
          {'sessionId': sessionId},
          timeout: const Duration(seconds: 3),
        );
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        final estimate = _jamClocks[peerId];
        final offset = estimate?.offsetMs(nowMs);
        final rtt = estimate?.rttMs(nowMs) ?? 0;
        final peerPos = m.body['positionMs'];
        final peerAt = m.body['atMs'];
        final peerPlaying = m.body['playing'] == true;
        final peerTitle = m.body['title'];
        if (offset == null || peerPos is! num || peerAt is! num) continue;
        final hostNow = _localState();
        final drift = jamDriftMs(
          peerPositionMs: peerPos.toInt(),
          peerAtMs: peerAt.toInt(),
          offsetMs: offset,
          hostNowMs: nowMs,
          hostPositionMs: hostNow.positionMs,
          playing: peerPlaying,
          durationMs: hostNow.durationMs,
        );
        samples.add(JamDriftSample(
          peerId: peerId,
          label: status.name,
          // drift already includes the clock-offset correction;
          // JamDriftSample.driftMs subtracts half the RTT, so add it
          // back here or the legacy sample under-reports by rtt/2.
          peerPositionMs: hostNow.positionMs + drift + (rtt ~/ 2),
          leaderPositionMs: hostNow.positionMs,
          rttMs: rtt,
        ));
        // Diverged state beats drift maths: wrong song or wrong
        // play/pause gets a full control, not a seek.
        final wrongTrack = hostRef != null &&
            peerTitle is String &&
            peerTitle.isNotEmpty &&
            peerTitle.trim().toLowerCase() !=
                hostRef.title.trim().toLowerCase();
        if (wrongTrack || peerPlaying != hostNow.playing) {
          // Catch-up is a seek too: at most once per cooldown per
          // peer, or a guest that stays diverged (local pause,
          // buffering) gets reloaded/seeked every 2 s checker cycle.
          if (nowMs - (_jamLastFixAtMs[peerId] ?? 0) >=
              jamFixCooldownMs) {
            _jamLastFixAtMs[peerId] = nowMs;
            _jamSendCatchUp(peerId);
          }
          if (wrongTrack) unawaited(_jamEnsureCurrent(peerId));
          _setJamPeer(status.copyWith(
              phase: JamPeerPhase.catchingUp,
              driftMs: drift,
              rttMs: rtt,
              reason: wrongTrack ? 'wrong song' : 'play state differed'));
          continue;
        }
        final decision = jamCorrectionDecision(
          driftMs: drift,
          hostPositionMs: hostNow.positionMs,
          rttMs: rtt,
          msSinceLastFix: nowMs - (_jamLastFixAtMs[peerId] ?? 0),
          playing: hostNow.playing,
          durationMs: hostNow.durationMs,
        );
        if (decision.action == JamCorrection.seek) {
          _jamLastFixAtMs[peerId] = nowMs;
          // The +500 scheduling lead must not re-overshoot the end
          // the decision just clamped to (seek past duration =
          // guest completes/advances early).
          var seekTargetMs = decision.targetMs + 500;
          if (hostNow.durationMs > 0 &&
              seekTargetMs > hostNow.durationMs) {
            seekTargetMs = hostNow.durationMs;
          }
          node.sendTo(
            peerId,
            'jam.control',
            JamControl(
              sessionId: sessionId,
              action: 'seek',
              positionMs: seekTargetMs,
              startAtHostMs: nowMs + 500,
              track: hostRef,
              nextTrack: _jamNextRef,
            ).toJson(),
          );
        }
        _setJamPeer(status.copyWith(
          phase: status.phase == JamPeerPhase.needsNextFile
              ? JamPeerPhase.needsNextFile
              : JamPeerPhase.joined,
          driftMs: drift,
          rttMs: rtt,
          reason: '',
        ));
      } catch (_) {
        // Silence this cycle: keep the last honest numbers, the
        // disconnect path marks it if the socket actually died.
      }
    }
    lastJamCheck = JamCheckResult(
      leaderPositionMs: host.positionMs,
      samples: samples,
      atMs: DateTime.now().millisecondsSinceEpoch,
    );
    _lastJamCheckAt = DateTime.now();
    notifyListeners();
  }

  /// Full re-sync for one guest (wrong song / play state / just got
  /// the file): scheduled start at where the host will be.
  void _jamSendCatchUp(String peerId) {
    final node = _node;
    final sessionId = _jamSessionId;
    final ref = _jamCurrentRef;
    if (node == null || sessionId == null || ref == null) return;
    final state = _localState();
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    node.sendTo(
      peerId,
      'jam.control',
      JamControl(
        sessionId: sessionId,
        action: state.playing ? 'track' : 'pause',
        positionMs: state.positionMs + (state.playing ? 900 : 0),
        startAtHostMs: nowMs + 900,
        track: ref,
        nextTrack: _jamNextRef,
      ).toJson(),
    );
  }

  /// If a joined phone is on the wrong song because it lacks the
  /// current file (prefetch missed / transfer declined earlier), send
  /// it now — consent dialog on that phone — then re-sync it. Guarded
  /// so the 2 s checker cannot stack transfers. The Jam continues on
  /// the other phones meanwhile; this one shows catching-up.
  Future<void> _jamEnsureCurrent(String peerId) async {
    final node = _node;
    final ref = _jamCurrentRef;
    final track = _handler.currentTrack;
    if (node == null || ref == null || track == null) return;
    if (!_jamEnsuring.add(peerId)) return;
    try {
      final m = await node.request(
        peerId,
        'jam.has',
        {'track': ref.toJson()},
        timeout: const Duration(seconds: 5),
      );
      if (m.body['has'] == true) return;
      final status = _jamPeers[peerId];
      if (status != null) {
        _setJamPeer(status.copyWith(
            phase: JamPeerPhase.catchingUp,
            reason: 'receiving this song'));
      }
      final outcome = await pushTrack(peerId, track.id);
      if (outcome.ok) {
        _jamAcceptedTransfer.add(peerId);
        _jamSendCatchUp(peerId);
      } else if (status != null) {
        _setJamPeer(status.copyWith(
            phase: JamPeerPhase.catchingUp,
            reason: outcome.message.isEmpty
                ? 'transfer ${outcome.code}'
                : outcome.message));
      }
    } catch (_) {
      // Checker retries next cycle; status already shows catching-up.
    } finally {
      _jamEnsuring.remove(peerId);
    }
  }

  /// During the current song, make sure joined phones have the next
  /// one. Auto-sends only to a phone that already accepted a transfer
  /// this Jam; others are flagged needsNextFile for a manual send, so
  /// no accept dialog ambushes anyone mid-song. At the track change
  /// itself, a still-missing phone is flagged catchingUp and the file
  /// is sent then (consent dialog on that phone), after which it
  /// re-syncs — the Jam continues on the rest meanwhile.
  Future<void> _jamPrefetchNext() async {
    final node = _node;
    if (node == null || _jamRole != JamRole.host) return;
    final next = _jamNextRef;
    if (next == null) return;
    final nextTrack = _handler.currentTracks
        .where((t) => _refOf(t).key == next.key)
        .firstOrNull;
    for (final status in _jamPeers.values.toList()) {
      if (!status.isJoined) continue;
      final peerId = status.peerId;
      bool? has;
      try {
        final m = await node.request(
          peerId,
          'jam.has',
          {'track': next.toJson()},
          timeout: const Duration(seconds: 5),
        );
        has = m.body['has'] == true;
      } catch (_) {
        has = null;
      }
      if (has == null || has) continue;
      if (_jamAcceptedTransfer.contains(peerId) && nextTrack != null) {
        final outcome = await pushTrack(peerId, nextTrack.id);
        if (!outcome.ok) {
          _setJamPeer(status.copyWith(
              phase: JamPeerPhase.needsNextFile, reason: outcome.message));
        }
      } else {
        _setJamPeer(status.copyWith(phase: JamPeerPhase.needsNextFile));
      }
    }
  }

  /// Manual "send next song" for a needsNextFile phone (UI button).
  Future<void> jamSendNextTo(String peerId) async {
    final next = _jamNextRef;
    final status = _jamPeers[peerId];
    if (next == null || status == null) return;
    final nextTrack = _handler.currentTracks
        .where((t) => _refOf(t).key == next.key)
        .firstOrNull;
    if (nextTrack == null) return;
    _setJamPeer(status.copyWith(phase: JamPeerPhase.transferring));
    final outcome = await pushTrack(peerId, nextTrack.id);
    if (outcome.ok) {
      _jamAcceptedTransfer.add(peerId);
      _setJamPeer(status.copyWith(phase: JamPeerPhase.joined, reason: ''));
    } else {
      _setJamPeer(status.copyWith(
          phase: JamPeerPhase.needsNextFile, reason: outcome.message));
    }
  }

  /// Host exit: guests pause, host keeps playing. Guest leave: this
  /// phone pauses and stops obeying. Either way the role clears.
  void stopJam() {
    final node = _node;
    final sessionId = _jamSessionId;
    if (_jamRole == JamRole.host && node != null && sessionId != null) {
      for (final p in _jamPeers.values) {
        if (p.isJoined) {
          node.sendTo(p.peerId, 'jam.leave', {'sessionId': sessionId});
        }
      }
    } else if (_jamRole == JamRole.guest &&
        node != null &&
        sessionId != null &&
        _jamGuestHostId != null) {
      node.sendTo(_jamGuestHostId!, 'jam.leave', {'sessionId': sessionId});
      unawaited(_handler.pause());
    }
    _jamTimer?.cancel();
    _jamPollTimer?.cancel();
    _jamGuestTimer?.cancel();
    _jamRole = JamRole.none;
    _jamSessionId = null;
    _jamPeers.clear();
    _jamGuestHostId = null;
    _jamGuestHostName = '';
    _legacyJamActive = false;
    notifyListeners();
  }

  void _onPeerDisconnected(String peerId) {
    if (_jamRole == JamRole.host) {
      final status = _jamPeers[peerId];
      if (status != null && status.isJoined) {
        _setJamPeer(status.copyWith(
            phase: JamPeerPhase.disconnected, clearDrift: true));
      }
    } else if (_jamRole == JamRole.guest && peerId == _jamGuestHostId) {
      // Host vanished: keep playing this song to its end, Jam is over.
      _jamGuestTimer?.cancel();
      _jamRole = JamRole.none;
      _jamSessionId = null;
      _jamGuestHostId = null;
      _jamGuestHostName = '';
      notifyListeners();
    }
  }

  // ── BT Connect send-to-phone (4.3 item 6A) ───────────────────────────
  //
  // While a song plays here, send it to a connected phone and it plays
  // THERE from the same position. This phone keeps playing too (send,
  // not move) — the sheet says so. If that phone lacks the file it is
  // transferred first (existing Connect transfer, receiver accepts),
  // then played. A 4.2 phone has no send.play, so the fallback uses
  // its library browse + play-on-peer, then a seek; position there is
  // approximate and the result says so.

  /// [onState] receives honest progress lines: connecting /
  /// transferring / playing / failed with the real error text.
  Future<({bool ok, String message})> sendCurrentTrackToPeer(
    String peerId, {
    void Function(String state)? onState,
  }) async {
    final node = _node;
    final peer = node?.peer(peerId);
    final track = _handler.currentTrack;
    if (node == null || peer == null) {
      return (ok: false, message: 'That phone is not connected.');
    }
    if (track == null) return (ok: false, message: 'Nothing is playing.');
    onState?.call('Connecting to ${peer.name}');
    if (peer.caps.contains(connectCapJam)) {
      var result = await _sendPlayRequest(peerId, track);
      if (result == 'missing') {
        onState?.call(
            'Sending the song to ${peer.name} — accept it on that phone');
        final outcome = await pushTrack(peerId, track.id);
        if (!outcome.ok) {
          return (
            ok: false,
            message: outcome.message.isEmpty
                ? 'Transfer ${outcome.code}.'
                : outcome.message
          );
        }
        onState?.call('Starting it on ${peer.name}');
        result = await _sendPlayRequest(peerId, track);
      }
      if (result == 'ok') {
        return (ok: true, message: 'Playing on ${peer.name}');
      }
      return (ok: false, message: result);
    }
    // 4.2 fallback: browse that phone for the same song, play it
    // there; transfer first if it is not there.
    if (!peer.caps.contains(connectCapLibrary)) {
      return (
        ok: false,
        message:
            'Update BTmus on ${peer.name}, or turn on library sharing there.'
      );
    }
    try {
      onState?.call('Looking for the song on ${peer.name}');
      var remote = await _findOnPeer(peerId, track);
      if (remote == null) {
        onState?.call(
            'Sending the song to ${peer.name} — accept it on that phone');
        final outcome = await pushTrack(peerId, track.id);
        if (!outcome.ok) {
          return (
            ok: false,
            message: outcome.message.isEmpty
                ? 'Transfer ${outcome.code}.'
                : outcome.message
          );
        }
        remote = await _findOnPeer(peerId, track);
        if (remote == null) {
          return (
            ok: false,
            message: 'Sent, but ${peer.name} does not list it yet. '
                'Open its library there and tap it.'
          );
        }
      }
      onState?.call('Starting it on ${peer.name}');
      await playOnPeer(peerId, remote);
      // Best-effort position: seek once that phone reports the song.
      final targetMs = _localState().positionMs;
      for (var i = 0; i < 12; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
        final s = node.peer(peerId)?.state;
        if (s != null &&
            s.title?.trim().toLowerCase() ==
                track.title.trim().toLowerCase()) {
          node.sendCommand(
              peerId, ConnectCommand('seek', seekMs: targetMs));
          break;
        }
      }
      return (
        ok: true,
        message: 'Playing on ${peer.name} (position approximate on 4.2)'
      );
    } on ConnectFeatureException catch (e) {
      return (ok: false, message: e.message);
    } catch (e) {
      return (ok: false, message: 'Failed: $e');
    }
  }

  Future<String> _sendPlayRequest(String peerId, Track track) async {
    final node = _node;
    if (node == null) return 'Connect is not running.';
    try {
      final m = await node.request(
        peerId,
        'send.play',
        {
          'track': _refOf(track).toJson(),
          'positionMs': _localState().positionMs,
        },
        timeout: const Duration(seconds: 10),
      );
      if (m.body['ok'] == true) return 'ok';
      if (m.body['code'] == 'missing') return 'missing';
      final message = m.body['message'];
      return message is String && message.isNotEmpty
          ? message
          : 'That phone could not play it (${m.body['code'] ?? 'error'}).';
    } on TimeoutException {
      return 'That phone did not answer — keep BTmus open there.';
    } catch (_) {
      return 'That phone is not reachable on this Wi-Fi.';
    }
  }

  Future<ConnectRemoteTrack?> _findOnPeer(
      String peerId, Track track) async {
    final page = await fetchPage(peerId, query: track.title, page: 0);
    for (final t in page.tracks) {
      if (track.sha256.isNotEmpty && t.sha256 == track.sha256) return t;
    }
    for (final t in page.tracks) {
      if (t.title.trim().toLowerCase() == track.title.trim().toLowerCase() &&
          (track.artist.isEmpty ||
              t.artist.trim().toLowerCase() ==
                  track.artist.trim().toLowerCase())) {
        return t;
      }
    }
    return null;
  }

  // ── Guest side: incoming jam.* / send.* ──────────────────────────────

  Future<void> _handleJamMessage(ConnectPeer peer, ConnectMessage m) async {
    final node = _node;
    if (node == null) return;
    final body = m.body;
    final req = body['req'];
    void reply(String type, Map<String, Object?> result) {
      if (req is String) node.sendTo(peer.deviceId, type, {...result, 'req': req});
    }

    switch (m.type) {
      case 'jam.clock':
        final t1 = DateTime.now().millisecondsSinceEpoch;
        reply('jam.clock.result', {
          't0': body['t0'],
          't1': t1,
          't2': DateTime.now().millisecondsSinceEpoch,
        });
      case 'jam.has':
        final ref = JamTrackRef.fromJson(body['track']);
        reply('jam.has.result',
            {'has': ref != null && await _jamFindLocal(ref) != null});
      case 'jam.join':
        final join = JamJoinRequest.fromJson(body);
        if (join == null) {
          reply('jam.join.result',
              {'ok': false, 'code': 'bad_request', 'message': 'Bad Jam invite.'});
          return;
        }
        if (_jamRole == JamRole.host) {
          reply('jam.join.result', {
            'ok': false,
            'code': 'busy',
            'message': 'That phone is hosting its own Jam.'
          });
          return;
        }
        final local = await _jamFindLocal(join.track);
        if (local == null) {
          reply('jam.join.result', {'ok': false, 'code': 'missing'});
          return;
        }
        _jamRole = JamRole.guest;
        _jamSessionId = join.sessionId;
        _jamGuestHostId = peer.deviceId;
        _jamGuestHostName = join.hostName;
        // Offset estimate from the scheduled start: the host sent
        // this about one network hop ago, so this estimate is off by
        // roughly that hop (a few ms to a few tens of ms on Wi-Fi).
        // The host's drift checker measures the offset properly
        // (jam.clock) and is the authority; it fixes residual error
        // with seeks past the hysteresis threshold.
        _jamGuestOffsetMs = (DateTime.now().millisecondsSinceEpoch +
                jamScheduleLeadMs) -
            join.startAtHostMs;
        notifyListeners();
        reply('jam.join.result', {'ok': true});
        await _jamGuestLoad(
          track: local,
          nextRef: join.nextTrack,
          positionMs: join.positionMs,
          startAtHostMs: join.startAtHostMs,
          playing: join.playing,
        );
      case 'jam.control':
        final control = JamControl.fromJson(body);
        if (control == null ||
            _jamRole != JamRole.guest ||
            control.sessionId != _jamSessionId ||
            peer.deviceId != _jamGuestHostId) {
          return; // Not our session: ignore, never obey a stranger Jam.
        }
        await _jamGuestControl(control);
      case 'jam.position':
        if (_jamRole != JamRole.guest || body['sessionId'] != _jamSessionId) {
          reply('jam.position.result', {
            'positionMs': 0,
            'atMs': DateTime.now().millisecondsSinceEpoch,
            'playing': false,
            'title': '',
          });
          return;
        }
        final state = _localState();
        reply('jam.position.result', {
          'positionMs': state.positionMs,
          'atMs': DateTime.now().millisecondsSinceEpoch,
          'playing': state.playing,
          'title': state.title ?? '',
        });
      case 'jam.leave':
        if (_jamRole == JamRole.host && body['sessionId'] == _jamSessionId) {
          final status = _jamPeers[peer.deviceId];
          if (status != null) {
            _setJamPeer(status.copyWith(
                phase: JamPeerPhase.left, clearDrift: true));
          }
        } else if (_jamRole == JamRole.guest &&
            body['sessionId'] == _jamSessionId &&
            peer.deviceId == _jamGuestHostId) {
          // Host exited: pause here, host keeps playing there.
          _jamGuestTimer?.cancel();
          await _handler.pause();
          _jamRole = JamRole.none;
          _jamSessionId = null;
          _jamGuestHostId = null;
          _jamGuestHostName = '';
          notifyListeners();
        }
      case 'send.play':
        final ref = JamTrackRef.fromJson(body['track']);
        if (ref == null) {
          reply('send.play.result',
              {'ok': false, 'code': 'bad_request', 'message': 'Bad send request.'});
          return;
        }
        final local = await _jamFindLocal(ref);
        if (local == null) {
          reply('send.play.result', {'ok': false, 'code': 'missing'});
          return;
        }
        try {
          await _handler.setTrackQueueAndPlay([local],
              sourceLabel: 'BT Connect');
          final pos = body['positionMs'];
          if (pos is num && pos.toInt() > 0) {
            await _handler.seek(
                Duration(milliseconds: _jamClampMs(pos.toInt(), local)));
          }
          reply('send.play.result', {'ok': true});
        } catch (e) {
          reply('send.play.result',
              {'ok': false, 'code': 'error', 'message': 'Could not play: $e'});
        }
      default:
        // Unknown jam.* from a newer phone: ignore, never fatal.
        return;
    }
  }

  /// Match a Jam track reference in this phone's library: exact
  /// sha256 first, then title+artist, then title alone.
  Future<Track?> _jamFindLocal(JamTrackRef ref) async {
    if (ref.sha256.isNotEmpty) {
      final bySha = await _library.findBySha256(ref.sha256);
      if (bySha != null) return bySha;
    }
    final tracks = await _library.getAllTracks();
    final title = ref.title.trim().toLowerCase();
    final artist = ref.artist.trim().toLowerCase();
    for (final t in tracks) {
      if (t.title.trim().toLowerCase() == title &&
          (artist.isEmpty || t.artist.trim().toLowerCase() == artist)) {
        return t;
      }
    }
    for (final t in tracks) {
      if (t.title.trim().toLowerCase() == title) return t;
    }
    return null;
  }

  /// Clamp a Jam seek target to the local track's duration when it
  /// is known: host-scheduled positions carry 700-1500 ms leads, so
  /// near the end of a song they overshoot, and a seek to/past the
  /// duration completes the track on this phone early.
  int _jamClampMs(int positionMs, Track? track) {
    final durationMs = (track?.durationSeconds ?? 0) * 1000;
    if (positionMs < 0) return 0;
    if (durationMs > 0 && positionMs > durationMs) return durationMs;
    return positionMs;
  }

  /// Guest: load [track] (queue primed with the next song when it is
  /// already here, so a late broadcast still advances), seek to
  /// [positionMs], and play at the shared start instant. The handler
  /// has no load-paused API, so a track change can blip briefly before
  /// the pause lands — stated honestly; the checker fixes timing.
  Future<void> _jamGuestLoad({
    required Track track,
    required JamTrackRef? nextRef,
    required int positionMs,
    required int startAtHostMs,
    required bool playing,
  }) async {
    _jamGuestTimer?.cancel();
    final queue = <Track>[track];
    if (nextRef != null) {
      final next = await _jamFindLocal(nextRef);
      if (next != null && next.id != track.id) queue.add(next);
    }
    final alreadyCurrent = _handler.currentTrack?.id == track.id &&
        _handler.currentTracks.length == queue.length;
    if (!alreadyCurrent) {
      await _handler.pause();
      await _handler.setTrackQueueAndPlay(queue, sourceLabel: 'Jam');
      await _handler.pause();
    }
    await _handler
        .seek(Duration(milliseconds: _jamClampMs(positionMs, track)));
    if (!playing) return;
    final startAtGuestMs = startAtHostMs + _jamGuestOffsetMs;
    final delayMs =
        startAtGuestMs - DateTime.now().millisecondsSinceEpoch;
    if (delayMs <= 0) {
      // Start instant already passed (slow load): play now and seek to
      // where the song should already be.
      await _handler.seek(Duration(
          milliseconds: _jamClampMs(positionMs - delayMs, track)));
      await _handler.play();
    } else {
      _jamGuestTimer = Timer(Duration(milliseconds: delayMs), () {
        if (_jamRole == JamRole.guest) unawaited(_handler.play());
      });
    }
  }

  Future<void> _jamGuestControl(JamControl control) async {
    switch (control.action) {
      case 'pause':
        _jamGuestTimer?.cancel();
        await _handler.pause();
        if (control.positionMs > 0) {
          await _handler.seek(Duration(
              milliseconds:
                  _jamClampMs(control.positionMs, _handler.currentTrack)));
        }
      case 'play':
      case 'seek':
      case 'track':
        final ref = control.track;
        if (ref == null) {
          // Position-only control on the current song.
          _jamGuestTimer?.cancel();
          await _handler.seek(Duration(
              milliseconds:
                  _jamClampMs(control.positionMs, _handler.currentTrack)));
          if (control.action != 'seek' || _localState().playing) {
            final delayMs = control.startAtHostMs +
                _jamGuestOffsetMs -
                DateTime.now().millisecondsSinceEpoch;
            if (delayMs <= 0) {
              await _handler.play();
            } else {
              await _handler.pause();
              _jamGuestTimer =
                  Timer(Duration(milliseconds: delayMs), () {
                if (_jamRole == JamRole.guest) unawaited(_handler.play());
              });
            }
          }
          return;
        }
        final local = await _jamFindLocal(ref);
        if (local == null) {
          // Song not here (transfer declined / prefetch missed): pause
          // rather than play the wrong thing. The host checker sees
          // the title mismatch, flags catching-up and sends the file.
          _jamGuestTimer?.cancel();
          await _handler.pause();
          return;
        }
        final playing = control.action != 'seek' || _localState().playing;
        await _jamGuestLoad(
          track: local,
          nextRef: control.nextTrack,
          positionMs: control.positionMs,
          startAtHostMs: control.startAtHostMs,
          playing: playing,
        );
    }
  }

  // ── Deliberate ID / name changes (Connect screen only) ──

  Future<void> setId(String id) async {
    await _identity.saveId(id);
    _connectId = id.trim();
    await _teardownNetwork();
    _backoff.clear();
    _instancePeer.clear();
    await startIfConfigured();
  }

  Future<void> removeId() async {
    await _identity.removeId();
    _connectId = null;
    _status = null;
    await _teardownNetwork();
    notifyListeners();
  }

  Future<void> setDeviceName(String name) async {
    await _identity.saveDeviceName(name);
    _deviceName =
        await _identity.deviceName() ?? (Platform.isIOS ? 'iPhone' : 'Android');
    _node?.deviceName = _deviceName;
    _node?.broadcastPresence();
    notifyListeners();
  }

  Future<void> _teardownNetwork() async {
    _retryTimer?.cancel();
    _stateTimer?.cancel();
    _rebrowseTimer?.cancel();
    _debounce?.cancel();
    _jamTimer?.cancel();
    _jamPollTimer?.cancel();
    _jamGuestTimer?.cancel();
    _jamRole = JamRole.none;
    _jamSessionId = null;
    _jamPeers.clear();
    _jamGuestHostId = null;
    _jamGuestHostName = '';
    WidgetsBinding.instance.removeObserver(this);
    for (final sub in _handlerSubs) {
      await sub.cancel();
    }
    _handlerSubs.clear();
    await _discoverySub?.cancel();
    _discoverySub = null;
    try {
      await _discovery?.stop();
    } catch (_) {}
    try {
      await _broadcast?.stop();
    } catch (_) {}
    _discovery = null;
    _broadcast = null;
    await _server?.close();
    _server = null;
    await _nodeSub?.cancel();
    _nodeSub = null;
    await _node?.close(); // closes the engine with it
    _node = null;
    await _engineSub?.cancel();
    _engineSub = null;
    _engine = null;
    _instanceName = null;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      // Rediscovery, not stored IPs. No user input, no re-pairing.
      if (_node == null) {
        unawaited(startIfConfigured());
      } else if (peers.isEmpty) {
        unawaited(_restartDiscovery());
      }
    }
  }

  @override
  void notifyListeners() {
    // Async work (startup, teardown, jam checks) can finish after
    // dispose; notifying a disposed ChangeNotifier throws.
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _retryTimer?.cancel();
    unawaited(_teardownNetwork());
    super.dispose();
  }
}

/// Routes jam.* / send.* to the service and everything else to the
/// library/transfer engine, advertising the Jam capability alongside
/// the engine's. The engine itself is untouched: unknown types were
/// already non-fatal there, and a 4.2 peer simply never advertises
/// [connectCapJam], so it is never sent a Jam message.
class _JamExtension implements ConnectNodeExtension {
  _JamExtension(this._inner, this._service);
  final ConnectLibraryEngine _inner;
  final ConnectService _service;

  @override
  List<String> get caps => [..._inner.caps, connectCapJam];

  @override
  void attach(ConnectNode node) => _inner.attach(node);

  @override
  Future<void> handle(ConnectPeer peer, ConnectMessage message) {
    if (message.type.startsWith('jam.') ||
        message.type.startsWith('send.')) {
      return _service._handleJamMessage(peer, message);
    }
    return _inner.handle(peer, message);
  }

  @override
  void peerDisconnected(String peerId) {
    _inner.peerDisconnected(peerId);
    _service._onPeerDisconnected(peerId);
  }

  @override
  Future<void> close() => _inner.close();
}
