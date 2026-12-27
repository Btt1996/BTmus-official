// Btmus Connect Jam (4.2, Ahmed item 3): play the same song on two or more
// connected phones with a sync CHECKER (how far apart are they?) and a
// FIXER (nudge the drifting phone back onto the leader's clock).
//
// Pure Dart, no Flutter/plugins/dart:io — unit-testable.
//
// How it works on the wire (all over the existing authenticated Connect
// v1 channel, no new port, no new handshake):
//   leader → peers: ConnectCommand('jamSync', seekMs: leaderPositionMs)
//   peer   → leader: ConnectPlaybackState (its own positionMs sampled at
//                    positionAtMs) — the leader compares the peer's
//                    reported position against its own, correcting for
//                    the RTT the message spent on the wire.
//   leader → peer: ConnectCommand('jamFix', seekMs: targetMs) when the
//                  drift is above [jamFixThresholdMs].
//
// The "fix" is an ordinary seek on the peer (already implemented and
// honest): it never invents a measurement. Drift reported by the checker
// is the real difference between the two reported positions, minus the
// half-RTT estimate; nothing is faked.

/// Drift below this is inaudible in practice and left alone (no seek
/// thrash). ~80 ms is roughly one syllable — the checker reports it as
/// "in sync" under this threshold.
const int jamFixThresholdMs = 80;

/// A single checker sample: how far apart the two phones are.
class JamDriftSample {
  const JamDriftSample({
    required this.peerId,
    required this.peerPositionMs,
    required this.leaderPositionMs,
    required this.rttMs,
    this.label = '',
  });

  final String peerId;

  /// Peer's reported position extrapolated to now (on the leader's clock).
  final int peerPositionMs;

  /// Leader's own position at the same instant.
  final int leaderPositionMs;

  /// Round-trip time of the ping/state exchange, ms.
  final int rttMs;

  /// Display name of the peer (optional).
  final String label;

  /// Signed drift: positive = peer is AHEAD of the leader.
  /// Half the RTT is removed because the peer's position was sampled
  /// mid-flight.
  int get driftMs =>
      (peerPositionMs - leaderPositionMs) - (rttMs ~/ 2);

  bool get inSync => driftMs.abs() <= jamFixThresholdMs;
  bool get needsFix => !inSync;
}

/// Result of one checker pass.
class JamCheckResult {
  const JamCheckResult({
    required this.leaderPositionMs,
    required this.samples,
    this.atMs = 0,
  });

  final int leaderPositionMs;
  final List<JamDriftSample> samples;
  final int atMs;

  int get inSyncCount => samples.where((s) => s.inSync).length;
  int get driftedCount => samples.where((s) => s.needsFix).length;
  bool get allInSync => samples.isNotEmpty && driftedCount == 0;

  /// Worst absolute drift across the peers, ms (0 when no samples).
  int get worstDriftMs => samples.isEmpty
      ? 0
      : samples
          .map((s) => s.driftMs.abs())
          .reduce((a, b) => a > b ? a : b);
}

/// The pure decision used by the fixer: where each peer should seek to
/// land on the leader's clock. A tiny lead ([leadMs]) compensates for the
/// network hop the seek command itself needs.
class JamFixPlan {
  const JamFixPlan({required this.targets, this.leadMs = 40});
  final Map<String, int> targets; // peerId -> seek target ms
  final int leadMs;
  bool get isEmpty => targets.isEmpty;
}

/// Builds the fixer's per-peer targets from a checker pass. Peers already
/// in sync (under the threshold) are NOT touched — no needless seeks.
JamFixPlan planJamFix(JamCheckResult check, {int leadMs = 40}) {
  final targets = <String, int>{};
  for (final s in check.samples) {
    if (!s.needsFix) continue;
    // Aim at the leader's current position plus the small lead so the
    // peer lands on the beat rather than behind it by one hop.
    targets[s.peerId] = (check.leaderPositionMs + leadMs).clamp(0, 1 << 40);
  }
  return JamFixPlan(targets: targets, leadMs: leadMs);
}

/// Formats a checker line for the UI ("iPhone · +120 ms ahead").
String jamDriftLabel(JamDriftSample s) {
  final d = s.driftMs;
  if (s.inSync) {
    return '${s.label.isEmpty ? 'Phone' : s.label} · in sync (${d.abs()} ms)';
  }
  final dir = d > 0 ? 'ahead' : 'behind';
  return '${s.label.isEmpty ? 'Phone' : s.label} · ${d.abs()} ms $dir';
}

// ─────────────────────────────────────────────────────────────────────────
// 4.3 Jam (Ahmed item 6): real party mode over the same authenticated
// Connect v1 channel. Everything below is pure Dart (no Flutter, no
// sockets, no player) so the sync maths, the wire codec and the host
// event classification are unit-testable; connect_service.dart owns the
// timers, the node and the audio handler.
//
// Wire messages (authenticated frames, additive types — a 4.2 peer
// ignores unknown types, which is exactly why capability negotiation
// matters: the host never sends jam.* to a peer without [connectCapJam]
// in its presence caps, it tells the user to update that phone instead):
//   jam.clock          req  {t0}                 host → peer
//   jam.clock.result        {t0, t1, t2}         peer → host
//   jam.join           req  JamJoinRequest       host → peer
//   jam.join.result         {ok, code, message}  peer → host
//   jam.has            req  {track}              host → peer
//   jam.has.result          {has}                peer → host
//   jam.control             JamControl           host → peer (no reply)
//   jam.position       req  {sessionId}          host → peer
//   jam.position.result     {positionMs, atMs, playing, title}
//   jam.leave               {sessionId}          either direction
//   send.play          req  {track, positionMs}  BT Connect send-to-phone
//   send.play.result        {ok, code, message}
// All of it rides the existing HMAC session; no new server, no new port.
// Scope, honestly: same Wi-Fi only (Connect discovery is Bonjour/NSD on
// the local network). Jam does not work over the internet in this build.

/// Presence capability: this phone speaks the 4.3 Jam protocol.
/// Advertised always (Jam exposes no library; file transfer still needs
/// the xfer1 cap, i.e. library sharing on, at the receiving phone).
const String connectCapJam = 'jam1';

/// How far ahead scheduled starts are placed, so every phone has time
/// to load/seek before the shared start instant. Host keeps playing
/// through it; guests seek to the position the host will be at then.
const int jamScheduleLeadMs = 1500;

/// Drift at or below this is reported as in sync and never corrected.
const int jamInSyncMs = 60;

/// Drift above this earns a corrective seek on the guest.
const int jamFixMs = 120;

/// After a corrective seek, wait this long before another one (unless
/// drift is huge) so corrections cannot oscillate.
const int jamFixCooldownMs = 4000;

/// During cooldown, only drift above this still earns a seek.
const int jamFixCooldownOverrideMs = 400;

/// A track as Jam names it on the wire: metadata only, never a path.
/// [sha256] is the exact-match key when present; title+artist is the
/// fallback (the same file imported separately has different ids).
class JamTrackRef {
  const JamTrackRef({
    required this.title,
    this.artist = '',
    this.sha256 = '',
    this.durationMs = 0,
  });

  final String title;
  final String artist;
  final String sha256;
  final int durationMs;

  /// Identity key for change detection (sha when known, else title).
  String get key => sha256.isNotEmpty
      ? 'sha:$sha256'
      : 'title:${title.trim().toLowerCase()}|${artist.trim().toLowerCase()}';

  Map<String, Object?> toJson() => {
        'title': title,
        'artist': artist,
        'sha256': sha256,
        'durationMs': durationMs,
      };

  /// Null for anything malformed; strings are length-capped so a buggy
  /// peer cannot push unbounded text into the UI or the database.
  static JamTrackRef? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final j = raw.cast<String, Object?>();
    String clean(Object? v, int max) {
      if (v is! String) return '';
      final t = v.trim();
      return t.length <= max ? t : t.substring(0, max);
    }

    final title = clean(j['title'], 300);
    if (title.isEmpty) return null;
    final sha = j['sha256'];
    return JamTrackRef(
      title: title,
      artist: clean(j['artist'], 300),
      sha256: sha is String && RegExp(r'^[0-9a-f]{64}$').hasMatch(sha)
          ? sha
          : '',
      durationMs:
          j['durationMs'] is num ? (j['durationMs'] as num).toInt().clamp(0, 1 << 40) : 0,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is JamTrackRef &&
      other.title == title &&
      other.artist == artist &&
      other.sha256 == sha256 &&
      other.durationMs == durationMs;

  @override
  int get hashCode => Object.hash(title, artist, sha256, durationMs);
}

/// One NTP-style clock sample. [offsetMs] = peerClock − hostClock, so
/// hostTime + offsetMs = the same instant on the peer's clock.
class JamClockSample {
  const JamClockSample({
    required this.offsetMs,
    required this.rttMs,
    required this.atHostMs,
  });
  final int offsetMs;
  final int rttMs;
  final int atHostMs;
}

/// Builds a sample from the four timestamps: host sent at [t0] (host
/// clock), peer received at [t1] and replied at [t2] (peer clock), host
/// received at [t3] (host clock). Null when the numbers cannot be real
/// (negative or absurd RTT) — a bad sample is dropped, never averaged in.
JamClockSample? jamClockSample({
  required int t0,
  required int t1,
  required int t2,
  required int t3,
}) {
  final rtt = (t3 - t0) - (t2 - t1);
  if (rtt < 0 || rtt > 10000 || t2 < t1) return null;
  final offset = ((t1 - t0) + (t2 - t3)) ~/ 2;
  // Clocks more than a minute apart cannot be trusted for sync.
  if (offset.abs() > 60000) return null;
  return JamClockSample(offsetMs: offset, rttMs: rtt, atHostMs: t3);
}

/// Keeps the best (lowest-RTT) recent sample: on Wi-Fi the minimum-RTT
/// sample is the one least polluted by queueing, so its offset is the
/// most trustworthy. Samples older than 30 s are forgotten.
class JamClockEstimate {
  final List<JamClockSample> _samples = [];

  void add(JamClockSample sample) {
    _samples.add(sample);
    if (_samples.length > 12) _samples.removeRange(0, _samples.length - 12);
  }

  JamClockSample? best(int nowHostMs) {
    JamClockSample? best;
    for (final s in _samples) {
      if (nowHostMs - s.atHostMs > 30000) continue;
      if (best == null || s.rttMs < best.rttMs) best = s;
    }
    return best;
  }

  int? offsetMs(int nowHostMs) => best(nowHostMs)?.offsetMs;
  int? rttMs(int nowHostMs) => best(nowHostMs)?.rttMs;
  bool get hasSample => _samples.isNotEmpty;
}

/// The guest's playback position extrapolated to [hostNowMs] (host
/// clock), using the clock offset. [peerAtMs] is on the peer's clock.
int jamPeerPositionAtHostNow({
  required int peerPositionMs,
  required int peerAtMs,
  required int offsetMs,
  required int hostNowMs,
  required bool playing,
  int durationMs = 0,
}) {
  final peerNowMs = hostNowMs + offsetMs;
  var pos = peerPositionMs + (playing ? peerNowMs - peerAtMs : 0);
  if (pos < 0) pos = 0;
  if (durationMs > 0 && pos > durationMs) pos = durationMs;
  return pos;
}

/// Signed drift: positive = guest is AHEAD of the host.
int jamDriftMs({
  required int peerPositionMs,
  required int peerAtMs,
  required int offsetMs,
  required int hostNowMs,
  required int hostPositionMs,
  required bool playing,
  int durationMs = 0,
}) =>
    jamPeerPositionAtHostNow(
      peerPositionMs: peerPositionMs,
      peerAtMs: peerAtMs,
      offsetMs: offsetMs,
      hostNowMs: hostNowMs,
      playing: playing,
      durationMs: durationMs,
    ) -
    hostPositionMs;

enum JamCorrection { none, seek }

/// Pure correction decision with hysteresis. Rate nudging is NOT used:
/// the handler's speed is the user's own playback-speed setting and Jam
/// must not fight it, so correction is a seek — only past [jamFixMs],
/// at most once per [jamFixCooldownMs] unless drift is huge. The seek
/// target leads the host position by half the RTT plus a small margin
/// so the guest lands on the beat, not behind it by one hop.
({JamCorrection action, int targetMs}) jamCorrectionDecision({
  required int driftMs,
  required int hostPositionMs,
  required int rttMs,
  required int msSinceLastFix,
  required bool playing,
  int durationMs = 0,
}) {
  const none = (action: JamCorrection.none, targetMs: 0);
  if (!playing) return none;
  final abs = driftMs.abs();
  if (abs <= jamFixMs) return none;
  if (msSinceLastFix < jamFixCooldownMs && abs <= jamFixCooldownOverrideMs) {
    return none;
  }
  var target = hostPositionMs + (rttMs ~/ 2) + 30;
  if (target < 0) target = 0;
  // Never aim past the end of the song (Vishnu/Luna audit): near the
  // end the hop lead alone overshoots, and a guest seek to/past the
  // duration completes the track and advances the queue while the
  // host is still finishing it. Unknown duration (0) = no cap.
  if (durationMs > 0 && target > durationMs) target = durationMs;
  return (action: JamCorrection.seek, targetMs: target);
}

/// Where one invited phone stands in a Jam session, shown honestly in
/// the UI — never a fake "in sync".
enum JamPeerPhase {
  connecting,
  checkingClock,
  transferring,
  joining,
  joined,
  catchingUp,
  needsNextFile,
  notJoined,
  left,
  disconnected,
}

class JamPeerStatus {
  const JamPeerStatus({
    required this.peerId,
    required this.name,
    required this.phase,
    this.driftMs,
    this.rttMs,
    this.reason = '',
  });

  final String peerId;
  final String name;
  final JamPeerPhase phase;

  /// Last measured signed drift (guest − host), null before a check.
  final int? driftMs;
  final int? rttMs;

  /// Human reason for notJoined / catchingUp / needsNextFile.
  final String reason;

  bool get isJoined =>
      phase == JamPeerPhase.joined ||
      phase == JamPeerPhase.catchingUp ||
      phase == JamPeerPhase.needsNextFile;

  JamPeerStatus copyWith({
    JamPeerPhase? phase,
    int? driftMs,
    int? rttMs,
    String? reason,
    bool clearDrift = false,
  }) =>
      JamPeerStatus(
        peerId: peerId,
        name: name,
        phase: phase ?? this.phase,
        driftMs: clearDrift ? null : (driftMs ?? this.driftMs),
        rttMs: rttMs ?? this.rttMs,
        reason: reason ?? this.reason,
      );

  /// One honest line for the UI.
  String get label {
    switch (phase) {
      case JamPeerPhase.connecting:
        return '$name · connecting';
      case JamPeerPhase.checkingClock:
        return '$name · measuring clock';
      case JamPeerPhase.transferring:
        return '$name · receiving the song';
      case JamPeerPhase.joining:
        return '$name · joining';
      case JamPeerPhase.joined:
        final d = driftMs;
        if (d == null) return '$name · joined, sync not measured yet';
        if (d.abs() <= jamInSyncMs) return '$name · in sync (${d.abs()} ms)';
        return '$name · ${d.abs()} ms ${d > 0 ? 'ahead' : 'behind'}';
      case JamPeerPhase.catchingUp:
        return '$name · catching up${reason.isEmpty ? '' : ' — $reason'}';
      case JamPeerPhase.needsNextFile:
        return '$name · playing, next song not on that phone yet';
      case JamPeerPhase.notJoined:
        return '$name · not joined${reason.isEmpty ? '' : ' — $reason'}';
      case JamPeerPhase.left:
        return '$name · left the Jam';
      case JamPeerPhase.disconnected:
        return '$name · disconnected';
    }
  }
}

enum JamRole { none, host, guest }

/// Host → guest playback control. [startAtHostMs] is the shared start
/// instant on the HOST clock; the guest converts with its clock offset
/// (guestClock = hostClock + offset). [positionMs] is the position at
/// that instant. For pause, startAtHostMs is 0 (immediate).
class JamControl {
  const JamControl({
    required this.sessionId,
    required this.action,
    this.positionMs = 0,
    this.startAtHostMs = 0,
    this.track,
    this.nextTrack,
  });

  final String sessionId;

  /// play | pause | seek | track
  final String action;
  final int positionMs;
  final int startAtHostMs;
  final JamTrackRef? track;
  final JamTrackRef? nextTrack;

  static const Set<String> actions = {'play', 'pause', 'seek', 'track'};

  Map<String, Object?> toJson() => {
        'sessionId': sessionId,
        'action': action,
        'positionMs': positionMs,
        'startAtHostMs': startAtHostMs,
        if (track != null) 'track': track!.toJson(),
        if (nextTrack != null) 'nextTrack': nextTrack!.toJson(),
      };

  /// Null for unknown actions / malformed bodies: ignored, never fatal
  /// (forward compatibility with a newer host).
  static JamControl? fromJson(Map<String, Object?> j) {
    final sessionId = j['sessionId'];
    final action = j['action'];
    if (sessionId is! String || sessionId.isEmpty || sessionId.length > 64) {
      return null;
    }
    if (action is! String || !actions.contains(action)) return null;
    int asInt(Object? v) =>
        v is num ? v.toInt().clamp(0, 1 << 40) : 0;
    return JamControl(
      sessionId: sessionId,
      action: action,
      positionMs: asInt(j['positionMs']),
      startAtHostMs: asInt(j['startAtHostMs']),
      track: JamTrackRef.fromJson(j['track']),
      nextTrack: JamTrackRef.fromJson(j['nextTrack']),
    );
  }
}

/// Host → guest join invitation carrying everything the guest needs to
/// start together: current track, the one after it (so its queue can
/// advance on its own if a broadcast is late), position and the shared
/// start instant. [playing] false = load paused at [positionMs].
class JamJoinRequest {
  const JamJoinRequest({
    required this.sessionId,
    required this.hostName,
    required this.track,
    this.nextTrack,
    this.positionMs = 0,
    this.startAtHostMs = 0,
    this.playing = false,
  });

  final String sessionId;
  final String hostName;
  final JamTrackRef track;
  final JamTrackRef? nextTrack;
  final int positionMs;
  final int startAtHostMs;
  final bool playing;

  Map<String, Object?> toJson() => {
        'sessionId': sessionId,
        'hostName': hostName,
        'track': track.toJson(),
        if (nextTrack != null) 'nextTrack': nextTrack!.toJson(),
        'positionMs': positionMs,
        'startAtHostMs': startAtHostMs,
        'playing': playing,
      };

  static JamJoinRequest? fromJson(Map<String, Object?> j) {
    final sessionId = j['sessionId'];
    final track = JamTrackRef.fromJson(j['track']);
    if (sessionId is! String || sessionId.isEmpty || sessionId.length > 64) {
      return null;
    }
    if (track == null) return null;
    final hostName = j['hostName'];
    int asInt(Object? v) => v is num ? v.toInt().clamp(0, 1 << 40) : 0;
    return JamJoinRequest(
      sessionId: sessionId,
      hostName: hostName is String && hostName.trim().isNotEmpty
          ? hostName.trim().substring(0, hostName.trim().length.clamp(0, 40))
          : 'Phone',
      track: track,
      nextTrack: JamTrackRef.fromJson(j['nextTrack']),
      positionMs: asInt(j['positionMs']),
      startAtHostMs: asInt(j['startAtHostMs']),
      playing: j['playing'] == true,
    );
  }
}

/// The track after [index] in the host queue, for prefetch / guest
/// queue priming. Shuffle order lives inside the handler and is not
/// predictable here, so under shuffle this honestly returns null and
/// the track-change broadcast carries the guest instead.
JamTrackRef? jamNextTrackRef(
  List<JamTrackRef> queue,
  int index, {
  required bool repeatAll,
  required bool shuffle,
}) {
  if (queue.isEmpty || shuffle) return null;
  if (index + 1 < queue.length) return queue[index + 1];
  if (repeatAll && queue.isNotEmpty) return queue.first;
  return null;
}

/// A snapshot of host playback, sampled by the service poller.
class JamHostSnapshot {
  const JamHostSnapshot({
    required this.trackKey,
    required this.playing,
    required this.positionMs,
    required this.atMs,
  });
  final String trackKey;
  final bool playing;
  final int positionMs;
  final int atMs;
}

enum JamHostEvent { none, play, pause, seek, trackChange }

/// Classifies what the host just did, from two snapshots. Track change
/// wins over everything (queue advance, next/previous, repeat-one
/// restart is a seek to ~0 on the same track). A seek is a position
/// jump the clock cannot explain. Pure, so the propagation rules are
/// testable without a player.
JamHostEvent jamClassifyHostChange(JamHostSnapshot prev, JamHostSnapshot now) {
  if (now.trackKey != prev.trackKey) {
    return now.trackKey.isEmpty ? JamHostEvent.none : JamHostEvent.trackChange;
  }
  if (now.trackKey.isEmpty) return JamHostEvent.none;
  final elapsed = now.atMs - prev.atMs;
  final expected = prev.positionMs + (prev.playing ? elapsed : 0);
  final jump = (now.positionMs - expected).abs();
  if (prev.playing != now.playing) {
    // A pause right after a big jump is still a pause; the pause
    // control carries the final position, so guests land correctly.
    return now.playing ? JamHostEvent.play : JamHostEvent.pause;
  }
  if (jump > 800) return JamHostEvent.seek;
  return JamHostEvent.none;
}
