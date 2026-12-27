import 'package:flutter_test/flutter_test.dart';
import 'package:btmu/core/share_inbox.dart';

// Item 11 (4.3.0): shared-inbox naming, audio/video routing and the
// import summary. The extension writes
// `btmus-share-<UUID>__<original name>`; these rules recover the
// original name exactly (the pre-4.3 `<UUID>-<name>` form corrupted
// titles because a UUID contains hyphens) and route video to Videos,
// never into the audio library as an m4a.

const _uuid = '123E4567-E89B-12D3-A456-426614174000';

void main() {
  group('sharedInboxOriginalName', () {
    test('recovers the original name from the 4.3 inbox form', () {
      expect(
        sharedInboxOriginalName(
          '/group/share_inbox/btmus-share-$_uuid'
          '__Elissa - Aayshalak.mp3',
        ),
        'Elissa - Aayshalak.mp3',
      );
    });

    test('keeps hyphens and double underscores inside the name', () {
      expect(
        sharedInboxOriginalName('btmus-share-$_uuid'
            '__my__song-final.MOV'),
        'my__song-final.MOV',
      );
    });

    test('recovers the name from the legacy UUID-hyphen form', () {
      expect(
        sharedInboxOriginalName('$_uuid-Voice Memo.m4a'),
        'Voice Memo.m4a',
      );
    });

    test('unknown shapes pass through as the basename', () {
      expect(sharedInboxOriginalName('/tmp/plain.flac'), 'plain.flac');
      expect(sharedInboxOriginalName('no-extension'), 'no-extension');
    });
  });

  group('sharedInboxKindFor', () {
    test('audio extensions route to the Library', () {
      for (final ext in ['mp3', 'm4a', 'wav', 'flac', 'ogg', 'opus', 'aac']) {
        expect(
          sharedInboxKindFor('btmus-share-$_uuid'
              '__song.$ext'),
          SharedInboxKind.audio,
          reason: ext,
        );
      }
    });

    test('video extensions route to Videos, case-insensitively', () {
      for (final ext in ['mov', 'mp4', 'm4v', 'MOV', 'Mp4']) {
        expect(
          sharedInboxKindFor('btmus-share-$_uuid'
              '__clip.$ext'),
          SharedInboxKind.video,
          reason: ext,
        );
      }
    });

    test('images, text, archives and extensionless files are refused', () {
      for (final name in ['photo.jpg', 'notes.txt', 'pack.zip', 'README']) {
        expect(
          sharedInboxKindFor('btmus-share-$_uuid'
              '__$name'),
          SharedInboxKind.unsupported,
          reason: name,
        );
      }
    });
  });

  group('sharedInboxTitle', () {
    test('title is the original name without its extension', () {
      expect(
        sharedInboxTitle('btmus-share-$_uuid'
            '__Oum Kalthoum - Enta Omri.m4a'),
        'Oum Kalthoum - Enta Omri',
      );
    });

    test('a nameless file still gets a title', () {
      expect(sharedInboxTitle('.mp3'), 'Shared audio');
    });
  });

  group('sharedInboxSummary', () {
    test('nothing happened shows nothing', () {
      expect(
        sharedInboxSummary(
          importedAudio: 0,
          importedVideo: 0,
          duplicates: 0,
          failures: const [],
        ),
        isNull,
      );
    });

    test('imports and duplicates are counted honestly', () {
      final summary = sharedInboxSummary(
        importedAudio: 2,
        importedVideo: 1,
        duplicates: 1,
        failures: const [],
      );
      expect(summary, contains('2 shared songs added to your Library'));
      expect(summary, contains('1 shared video added to Videos'));
      expect(summary, contains('1 shared file was already in BTmus'));
    });

    test('failures name the first real error and the inbox retry', () {
      final summary = sharedInboxSummary(
        importedAudio: 0,
        importedVideo: 0,
        duplicates: 0,
        failures: const ['bad.mp3: Unrecognized header'],
      );
      expect(summary, contains('could not be imported'));
      expect(summary, contains('bad.mp3: Unrecognized header'));
      expect(summary, contains('stays in the inbox'));
    });
  });
}
