import 'package:btmu/features/import_center/youtube/youtube_client_profiles.dart';
import 'package:btmu/features/import_center/youtube/youtube_extractor.dart';
import 'package:flutter_test/flutter_test.dart';

YoutubeStream stream({
  required int itag,
  required String mime,
  required int bitrate,
  bool isDefault = true,
  int? contentLength = 5000000,
}) =>
    YoutubeStream(
      itag: itag,
      mimeType: mime,
      bitrate: bitrate,
      url: Uri.parse('https://rr1.googlevideo.com/videoplayback?itag=$itag'),
      contentLength: contentLength,
      isDefaultAudioTrack: isDefault,
    );

void main() {
  group('selectBestAudio', () {
    test('prefers m4a over higher-bitrate opus (iOS cannot play opus)',
        () {
      final best = selectBestAudio([
        stream(
            itag: 251,
            mime: 'audio/webm; codecs="opus"',
            bitrate: 160000),
        stream(
            itag: 140,
            mime: 'audio/mp4; codecs="mp4a.40.2"',
            bitrate: 130000),
      ]);
      expect(best?.itag, 140);
    });

    test('highest m4a bitrate wins', () {
      final best = selectBestAudio([
        stream(
            itag: 139,
            mime: 'audio/mp4; codecs="mp4a.40.5"',
            bitrate: 50000),
        stream(
            itag: 141,
            mime: 'audio/mp4; codecs="mp4a.40.2"',
            bitrate: 256000),
        stream(
            itag: 140,
            mime: 'audio/mp4; codecs="mp4a.40.2"',
            bitrate: 130000),
      ]);
      expect(best?.itag, 141);
    });

    test('default audio track beats a louder dubbed track', () {
      final best = selectBestAudio([
        stream(
            itag: 140,
            mime: 'audio/mp4; codecs="mp4a.40.2"',
            bitrate: 130000,
            isDefault: false),
        stream(
            itag: 139,
            mime: 'audio/mp4; codecs="mp4a.40.5"',
            bitrate: 50000),
      ]);
      expect(best?.itag, 139);
    });

    test('DRC only when nothing else exists', () {
      final best = selectBestAudio([
        stream(
            itag: 677,
            mime: 'audio/mp4; codecs="mp4a.40.2"',
            bitrate: 130000),
        stream(
            itag: 139,
            mime: 'audio/mp4; codecs="mp4a.40.5"',
            bitrate: 50000),
      ]);
      expect(best?.itag, 139);
      expect(
          selectBestAudio([
            stream(
                itag: 677,
                mime: 'audio/mp4; codecs="mp4a.40.2"',
                bitrate: 130000),
          ])?.itag,
          677);
    });

    test('null when no m4a exists', () {
      expect(
          selectBestAudio([
            stream(
                itag: 251,
                mime: 'audio/webm; codecs="opus"',
                bitrate: 160000),
          ]),
          isNull);
      expect(selectBestAudio([]), isNull);
    });
  });

  group('parsePlayerResponse', () {
    final profile = YoutubeClientProfiles.defaults.first;

    Map<String, Object?> okAnswer() => {
          'playabilityStatus': {'status': 'OK'},
          'videoDetails': {
            'title': 'Elissa - Faker (Audio)',
            'author': 'Elissa',
            'lengthSeconds': '343',
            'thumbnail': {
              'thumbnails': [
                {'url': 'https://i.ytimg.com/vi/x/default.jpg', 'width': 120, 'height': 90},
                {'url': 'https://i.ytimg.com/vi/x/hq.jpg', 'width': 480, 'height': 360},
              ],
            },
          },
          'streamingData': {
            'hlsManifestUrl': 'https://manifest.googlevideo.com/hls',
            'adaptiveFormats': [
              {
                'itag': 140,
                'mimeType': 'audio/mp4; codecs="mp4a.40.2"',
                'bitrate': 130736,
                'contentLength': '5547479',
                'url': 'https://rr1.googlevideo.com/videoplayback?a=1',
              },
              {
                'itag': 251,
                'mimeType': 'audio/webm; codecs="opus"',
                'bitrate': 160000,
                'signatureCipher': 's=abc&sp=sig&url=https://x',
              },
              {
                'itag': 137,
                'mimeType': 'video/mp4; codecs="avc1"',
                'bitrate': 4000000,
                'url': 'https://rr1.googlevideo.com/videoplayback?v=1',
              },
            ],
          },
          'responseContext': {'visitorData': 'visitor-xyz'},
        };

    test('parses details, keeps direct audio only, largest thumb', () {
      final info = parsePlayerResponse(okAnswer(),
          videoId: 'f7mgm_sRdaA', profile: profile);
      expect(info.title, 'Elissa - Faker (Audio)');
      expect(info.author, 'Elissa');
      expect(info.durationSeconds, 343);
      expect(info.thumbnailUrl.toString(), contains('hq.jpg'));
      expect(info.hlsManifestUrl, isNotNull);
      // Ciphered opus and the video format are dropped.
      expect(info.streams.map((s) => s.itag), [140]);
      expect(info.streams.first.contentLength, 5547479);
      expect(visitorDataOf(okAnswer()), 'visitor-xyz');
    });

    test('bot check carries the real reason', () {
      expect(
        () => parsePlayerResponse({
          'playabilityStatus': {
            'status': 'LOGIN_REQUIRED',
            'reason': "Sign in to confirm you're not a bot",
          },
        }, videoId: 'jNQXAC9IVRw', profile: profile),
        throwsA(isA<YoutubeExtractException>()
            .having((e) => e.kind, 'kind', YoutubeErrorKind.botCheck)
            .having((e) => e.message, 'message', contains('not a bot'))),
      );
    });

    test('unplayable carries the real reason', () {
      expect(
        () => parsePlayerResponse({
          'playabilityStatus': {
            'status': 'UNPLAYABLE',
            'reason': 'This video is private',
          },
        }, videoId: 'jNQXAC9IVRw', profile: profile),
        throwsA(isA<YoutubeExtractException>()
            .having((e) => e.message, 'message', contains('private'))),
      );
    });
  });

  group('splitTitleArtist', () {
    test('Topic channel splits Artist - Song', () {
      final split =
          splitTitleArtist('Elissa - Faker', 'Elissa - Topic');
      expect(split.title, 'Faker');
      expect(split.artist, 'Elissa');
    });

    test('normal channel keeps title and author', () {
      final split = splitTitleArtist('Me at the zoo', 'jawed');
      expect(split.title, 'Me at the zoo');
      expect(split.artist, 'jawed');
    });

    test('Topic channel with different title artist keeps title', () {
      final split =
          splitTitleArtist('Someone Else - Song', 'Elissa - Topic');
      expect(split.title, 'Someone Else - Song');
      expect(split.artist, 'Elissa');
    });
  });

  group('HLS parsing', () {
    final base = Uri.parse('https://manifest.googlevideo.com/hls/master.m3u8');

    test('master: best audio-only m4a variant wins', () {
      const master = '''
#EXTM3U
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio",NAME="Default",DEFAULT=YES,URI="audio/index.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=50000,CODECS="mp4a.40.5"
139/index.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=130000,CODECS="mp4a.40.2"
140/index.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=4000000,RESOLUTION=1920x1080,CODECS="avc1.640028,mp4a.40.2"
137/index.m3u8
''';
      final choice = parseHlsMaster(master, base);
      expect(choice?.playlistUrl.toString(),
          'https://manifest.googlevideo.com/hls/140/index.m3u8');
      expect(choice?.bandwidth, 130000);
    });

    test('master: audio rendition when no audio variant', () {
      const master = '''
#EXTM3U
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio",NAME="Default",DEFAULT=YES,URI="audio/index.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=4000000,RESOLUTION=1920x1080,CODECS="avc1.640028,mp4a.40.2"
137/index.m3u8
''';
      expect(parseHlsMaster(master, base)?.playlistUrl.toString(),
          'https://manifest.googlevideo.com/hls/audio/index.m3u8');
    });

    test('media playlist: init segment first, then segments', () {
      const playlist = '''
#EXTM3U
#EXT-X-MAP:URI="init.mp4"
#EXTINF:5.0,
seg1.m4s
#EXTINF:5.0,
seg2.m4s
#EXT-X-ENDLIST
''';
      final segments = parseHlsMediaPlaylist(
          playlist, Uri.parse('https://x.googlevideo.com/hls/140/index.m3u8'));
      expect(segments.map((u) => u.pathSegments.last),
          ['init.mp4', 'seg1.m4s', 'seg2.m4s']);
    });
  });
}
