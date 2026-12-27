// 4.3 Jam wire codec (item 6): encode/decode round-trips, unknown
// message tolerance (forward/backward compatibility), defensive
// parsing of peer-supplied bodies. Pure logic from jam.dart.
import 'dart:convert';

import 'package:btmu/features/connect/jam.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, Object?> wire(Map<String, Object?> body) =>
    (jsonDecode(jsonEncode(body)) as Map).cast<String, Object?>();

void main() {
  const track = JamTrackRef(
    title: 'Midnight',
    artist: 'Someone',
    sha256:
        'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
    durationMs: 200000,
  );

  group('JamTrackRef', () {
    test('round-trips through JSON', () {
      final back = JamTrackRef.fromJson(wire(track.toJson()));
      expect(back, track);
      expect(back!.key, 'sha:${track.sha256}');
    });

    test('malformed refs are null, bad sha is dropped not trusted', () {
      expect(JamTrackRef.fromJson(null), isNull);
      expect(JamTrackRef.fromJson('Midnight'), isNull);
      expect(JamTrackRef.fromJson({'title': ''}), isNull);
      final ref = JamTrackRef.fromJson(
          {'title': 'X', 'sha256': '../../etc/passwd', 'durationMs': -5});
      expect(ref!.sha256, '');
      expect(ref.durationMs, 0);
      expect(ref.key, 'title:x|');
    });

    test('long peer text is capped', () {
      final ref = JamTrackRef.fromJson({'title': 'x' * 5000});
      expect(ref!.title.length, 300);
    });
  });

  group('JamControl', () {
    test('round-trips every action', () {
      for (final action in JamControl.actions) {
        final control = JamControl(
          sessionId: 'jam-1',
          action: action,
          positionMs: 42000,
          startAtHostMs: 123456789,
          track: track,
          nextTrack: const JamTrackRef(title: 'Next'),
        );
        final back = JamControl.fromJson(wire(control.toJson()));
        expect(back, isNotNull, reason: action);
        expect(back!.action, action);
        expect(back.positionMs, 42000);
        expect(back.startAtHostMs, 123456789);
        expect(back.track, track);
        expect(back.nextTrack!.title, 'Next');
      }
    });

    test('unknown action from a newer host is ignored, not fatal', () {
      expect(
        JamControl.fromJson(
            {'sessionId': 'jam-1', 'action': 'teleport', 'positionMs': 1}),
        isNull,
      );
      expect(JamControl.fromJson({'action': 'play'}), isNull);
      expect(
          JamControl.fromJson({'sessionId': '', 'action': 'play'}), isNull);
    });

    test('negative numbers clamp to zero', () {
      final back = JamControl.fromJson({
        'sessionId': 'jam-1',
        'action': 'seek',
        'positionMs': -100,
        'startAtHostMs': -1,
      });
      expect(back!.positionMs, 0);
      expect(back.startAtHostMs, 0);
    });
  });

  group('JamJoinRequest', () {
    test('round-trips with next track and scheduled start', () {
      const join = JamJoinRequest(
        sessionId: 'jam-9',
        hostName: 'iPhone',
        track: track,
        nextTrack: JamTrackRef(title: 'Next'),
        positionMs: 61500,
        startAtHostMs: 999000,
        playing: true,
      );
      final back = JamJoinRequest.fromJson(wire(join.toJson()));
      expect(back, isNotNull);
      expect(back!.sessionId, 'jam-9');
      expect(back.hostName, 'iPhone');
      expect(back.track, track);
      expect(back.nextTrack!.title, 'Next');
      expect(back.positionMs, 61500);
      expect(back.playing, isTrue);
    });

    test('invite without a track is rejected', () {
      expect(
          JamJoinRequest.fromJson({'sessionId': 'jam-9', 'playing': true}),
          isNull);
      expect(JamJoinRequest.fromJson({'track': track.toJson()}), isNull);
    });
  });

  group('capability negotiation', () {
    test('jam cap is a distinct presence capability', () {
      // A 4.2 peer advertises library1/xfer1 only; the host checks for
      // this exact string and never sends jam.* without it.
      expect(connectCapJam, 'jam1');
      const caps42 = {'library1', 'xfer1'};
      expect(caps42.contains(connectCapJam), isFalse);
      const caps43 = {'library1', 'xfer1', connectCapJam};
      expect(caps43.contains(connectCapJam), isTrue);
    });
  });

  group('legacy 4.2 drift checker still works', () {
    test('sample + fix plan unchanged', () {
      const sample = JamDriftSample(
        peerId: 'p',
        peerPositionMs: 61000,
        leaderPositionMs: 60000,
        rttMs: 0,
        label: 'Galaxy',
      );
      expect(sample.driftMs, 1000);
      expect(sample.needsFix, isTrue);
      final plan = planJamFix(
          const JamCheckResult(leaderPositionMs: 60000, samples: [sample]));
      expect(plan.targets['p'], 60040);
    });
  });
}
