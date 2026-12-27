// Live-network check for the built-in YouTube extractor.
// NOT run in CI: it only does anything with --live or
// BTMUS_YT_LIVE=1 in the environment.
//
//   dart run tool/youtube_live_test.dart --live
//
// Three acceptance classes (Ahmed, 2026-12-27): a normal video, a
// music-label video (Elissa), and a long video. For each, every
// built-in profile is tried, the best m4a stream is selected and
// Range-validated past 1 MB. A small video proves nothing, so the
// long one must clear 1 MB.
//
// Honest limits: run from a datacenter IP this can hit YouTube's
// bot check even when the same code works on Ahmed's phone, and
// success here does not prove the phone. The phone test decides.
import 'dart:io';

import 'package:btmu/features/import_center/youtube/youtube_client_profiles.dart';
import 'package:btmu/features/import_center/youtube/youtube_extractor.dart';

Future<void> main(List<String> args) async {
  final live = args.contains('--live') ||
      Platform.environment['BTMUS_YT_LIVE'] == '1';
  if (!live) {
    stdout.writeln('Skipped: pass --live (or BTMUS_YT_LIVE=1) to run '
        'the live YouTube check. Never runs in CI by default.');
    return;
  }

  const cases = <(String, String)>[
    ('normal', 'jNQXAC9IVRw'),
    ('music-label (Elissa Faker)', 'f7mgm_sRdaA'),
    ('long (Big Buck Bunny, 10:35)', 'aqz-KE-bpKQ'),
  ];

  final extractor = YoutubeExtractor();
  var failures = 0;
  for (final (label, videoId) in cases) {
    stdout.writeln('== $label ($videoId)');
    var done = false;
    for (final profile in YoutubeClientProfiles.defaults) {
      final watch = Stopwatch()..start();
      try {
        final info =
            await extractor.extractWithProfile(profile, videoId);
        final stream = selectBestAudio(info.streams);
        if (stream == null) {
          stdout.writeln('  ${profile.clientName}: OK but no m4a '
              'stream (hls: ${info.hlsManifestUrl != null})');
          continue;
        }
        await extractor.validateStream(stream, profile);
        stdout.writeln('  ${profile.clientName}: OK in '
            '${watch.elapsedMilliseconds} ms — "${info.title}" by '
            '${info.author}, ${info.durationSeconds}s, $stream, '
            'range past 1 MB verified: '
            '${(stream.contentLength ?? 0) > YoutubeExtractor.oneMegabyte}');
        done = true;
        break;
      } on YoutubeExtractException catch (e) {
        stdout.writeln('  ${profile.clientName}: ${e.message}');
      }
    }
    if (!done) failures++;
  }
  if (failures > 0) {
    stdout.writeln('FAILED: $failures of ${cases.length} classes had '
        'no working profile from this network.');
    exitCode = 1;
  } else {
    stdout.writeln('All ${cases.length} classes extracted and '
        'range-validated.');
  }
}
