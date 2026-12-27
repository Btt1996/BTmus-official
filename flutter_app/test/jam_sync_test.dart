// 4.3 Jam sync maths (item 6): clock offset, drift, correction
// hysteresis, host-event classification, queue advance. Pure logic
// from jam.dart — no sockets, no player.
import 'package:btmu/features/connect/jam.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('clock sample', () {
    test('offset and rtt from four timestamps', () {
      // Peer clock is 5000 ms ahead of host; 20 ms each way, 2 ms there.
      final s = jamClockSample(t0: 1000, t1: 6020, t2: 6022, t3: 1042);
      expect(s, isNotNull);
      expect(s!.rttMs, 40);
      expect(s.offsetMs, 5000);
    });

    test('absurd or negative rtt is dropped, never averaged', () {
      expect(jamClockSample(t0: 1000, t1: 900000, t2: 900001, t3: 1005),
          isNull);
      expect(
          jamClockSample(t0: 0, t1: 99999, t2: 99999, t3: 20000), isNull);
      expect(jamClockSample(t0: 0, t1: 100, t2: 50, t3: 60), isNull);
    });

    test('estimate keeps the lowest-rtt recent sample', () {
      final e = JamClockEstimate();
      e.add(const JamClockSample(offsetMs: 5100, rttMs: 200, atHostMs: 1000));
      e.add(const JamClockSample(offsetMs: 5005, rttMs: 30, atHostMs: 2000));
      e.add(const JamClockSample(offsetMs: 5200, rttMs: 90, atHostMs: 3000));
      expect(e.offsetMs(3000), 5005);
      expect(e.rttMs(3000), 30);
      // Stale samples (>30 s) are forgotten.
      expect(e.offsetMs(100000), isNull);
    });
  });

  group('drift', () {
    test('guest ahead is positive, behind is negative', () {
      // Host at 60000 now; guest reported 60500 at its clock instant
      // that maps to host now (offset 5000, peerAt = hostNow + 5000).
      final ahead = jamDriftMs(
        peerPositionMs: 60500,
        peerAtMs: 105000,
        offsetMs: 5000,
        hostNowMs: 100000,
        hostPositionMs: 60000,
        playing: true,
      );
      expect(ahead, 500);
      final behind = jamDriftMs(
        peerPositionMs: 59500,
        peerAtMs: 105000,
        offsetMs: 5000,
        hostNowMs: 100000,
        hostPositionMs: 60000,
        playing: true,
      );
      expect(behind, -500);
    });

    test('playing guest position extrapolates, paused does not', () {
      final playing = jamPeerPositionAtHostNow(
        peerPositionMs: 10000,
        peerAtMs: 50000,
        offsetMs: 0,
        hostNowMs: 52000,
        playing: true,
      );
      expect(playing, 12000);
      final paused = jamPeerPositionAtHostNow(
        peerPositionMs: 10000,
        peerAtMs: 50000,
        offsetMs: 0,
        hostNowMs: 52000,
        playing: false,
      );
      expect(paused, 10000);
    });
  });

  group('correction decision', () {
    test('in-sync drift is never corrected', () {
      final d = jamCorrectionDecision(
        driftMs: 60,
        hostPositionMs: 60000,
        rttMs: 40,
        msSinceLastFix: 99999,
        playing: true,
      );
      expect(d.action, JamCorrection.none);
    });

    test('drift past threshold seeks with hop lead', () {
      final d = jamCorrectionDecision(
        driftMs: -300,
        hostPositionMs: 60000,
        rttMs: 40,
        msSinceLastFix: 99999,
        playing: true,
      );
      expect(d.action, JamCorrection.seek);
      expect(d.targetMs, 60000 + 20 + 30);
    });

    test('cooldown prevents oscillation unless drift is huge', () {
      final held = jamCorrectionDecision(
        driftMs: 200,
        hostPositionMs: 60000,
        rttMs: 40,
        msSinceLastFix: 1000,
        playing: true,
      );
      expect(held.action, JamCorrection.none);
      final huge = jamCorrectionDecision(
        driftMs: 900,
        hostPositionMs: 60000,
        rttMs: 40,
        msSinceLastFix: 1000,
        playing: true,
      );
      expect(huge.action, JamCorrection.seek);
    });

    test('correction target never overshoots the song duration', () {
      // Host 200 ms from the end, hop lead alone would aim past it;
      // a guest seek past duration completes/advances early.
      final d = jamCorrectionDecision(
        driftMs: -300,
        hostPositionMs: 198000,
        rttMs: 400,
        msSinceLastFix: 99999,
        playing: true,
        durationMs: 198200,
      );
      expect(d.action, JamCorrection.seek);
      expect(d.targetMs, 198200);
      // Unknown duration keeps the uncapped lead behaviour.
      final uncapped = jamCorrectionDecision(
        driftMs: -300,
        hostPositionMs: 198000,
        rttMs: 400,
        msSinceLastFix: 99999,
        playing: true,
      );
      expect(uncapped.targetMs, 198000 + 200 + 30);
    });

    test('no correction while paused', () {
      final d = jamCorrectionDecision(
        driftMs: 5000,
        hostPositionMs: 60000,
        rttMs: 40,
        msSinceLastFix: 99999,
        playing: false,
      );
      expect(d.action, JamCorrection.none);
    });
  });

  group('host event classification', () {
    JamHostSnapshot snap(String key, bool playing, int pos, int at) =>
        JamHostSnapshot(
            trackKey: key, playing: playing, positionMs: pos, atMs: at);

    test('steady playback is none', () {
      expect(
        jamClassifyHostChange(
            snap('a', true, 10000, 0), snap('a', true, 10500, 500)),
        JamHostEvent.none,
      );
    });

    test('pause and play propagate', () {
      expect(
        jamClassifyHostChange(
            snap('a', true, 10000, 0), snap('a', false, 10500, 500)),
        JamHostEvent.pause,
      );
      expect(
        jamClassifyHostChange(
            snap('a', false, 10000, 0), snap('a', true, 10100, 500)),
        JamHostEvent.play,
      );
    });

    test('seek is a position jump the clock cannot explain', () {
      expect(
        jamClassifyHostChange(
            snap('a', true, 10000, 0), snap('a', true, 40000, 500)),
        JamHostEvent.seek,
      );
      // Repeat-one restart: same track back to ~0.
      expect(
        jamClassifyHostChange(
            snap('a', true, 200000, 0), snap('a', true, 300, 500)),
        JamHostEvent.seek,
      );
    });

    test('queue advance is a track change and wins over seek', () {
      expect(
        jamClassifyHostChange(
            snap('a', true, 200000, 0), snap('b', true, 200, 500)),
        JamHostEvent.trackChange,
      );
    });
  });

  group('queue advance / prefetch target', () {
    const a = JamTrackRef(title: 'A');
    const b = JamTrackRef(title: 'B');
    const c = JamTrackRef(title: 'C');

    test('next in queue', () {
      expect(
          jamNextTrackRef([a, b, c], 0, repeatAll: false, shuffle: false),
          b);
      expect(
          jamNextTrackRef([a, b, c], 2, repeatAll: false, shuffle: false),
          isNull);
    });

    test('repeat-all wraps, shuffle is honestly unknown', () {
      expect(
          jamNextTrackRef([a, b, c], 2, repeatAll: true, shuffle: false), a);
      expect(
          jamNextTrackRef([a, b, c], 0, repeatAll: true, shuffle: true),
          isNull);
    });
  });

  group('peer status labels are honest', () {
    test('joined without a measurement does not claim in sync', () {
      const s = JamPeerStatus(
          peerId: 'p', name: 'Galaxy', phase: JamPeerPhase.joined);
      expect(s.label, contains('not measured'));
    });

    test('drift is shown in ms with direction', () {
      const s = JamPeerStatus(
          peerId: 'p',
          name: 'Galaxy',
          phase: JamPeerPhase.joined,
          driftMs: -240);
      expect(s.label, contains('240 ms behind'));
    });

    test('not joined carries the reason', () {
      const s = JamPeerStatus(
          peerId: 'p',
          name: 'Galaxy',
          phase: JamPeerPhase.notJoined,
          reason: 'update BTmus on Galaxy to 4.3 to Jam');
      expect(s.label, contains('not joined'));
      expect(s.label, contains('update BTmus'));
      expect(s.isJoined, isFalse);
    });
  });
}
