import 'package:btmu/features/import_center/youtube/youtube_url.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('YoutubeUrl.extractVideoId', () {
    const id = 'f7mgm_sRdaA';

    test('watch links', () {
      expect(
          YoutubeUrl.extractVideoId(
              'https://www.youtube.com/watch?v=$id'),
          id);
      expect(
          YoutubeUrl.extractVideoId(
              'https://www.youtube.com/watch?v=$id&list=RD$id&index=2'),
          id);
      expect(YoutubeUrl.extractVideoId('https://youtube.com/watch?v=$id'),
          id);
      expect(
          YoutubeUrl.extractVideoId('https://m.youtube.com/watch?v=$id'),
          id);
    });

    test('music links', () {
      expect(
          YoutubeUrl.extractVideoId(
              'https://music.youtube.com/watch?v=$id&si=abc'),
          id);
    });

    test('short links', () {
      expect(YoutubeUrl.extractVideoId('https://youtu.be/$id'), id);
      expect(
          YoutubeUrl.extractVideoId('https://youtu.be/$id?si=xyz&t=42'),
          id);
    });

    test('shorts, live, embed', () {
      expect(
          YoutubeUrl.extractVideoId('https://www.youtube.com/shorts/$id'),
          id);
      expect(
          YoutubeUrl.extractVideoId(
              'https://www.youtube.com/shorts/$id?feature=share'),
          id);
      expect(
          YoutubeUrl.extractVideoId('https://www.youtube.com/live/$id'),
          id);
      expect(
          YoutubeUrl.extractVideoId(
              'https://www.youtube-nocookie.com/embed/$id'),
          id);
      expect(
          YoutubeUrl.extractVideoId('https://www.youtube.com/embed/$id'),
          id);
    });

    test('schemeless, bare id, share text', () {
      expect(YoutubeUrl.extractVideoId('youtube.com/watch?v=$id'), id);
      expect(YoutubeUrl.extractVideoId('youtu.be/$id'), id);
      expect(YoutubeUrl.extractVideoId(id), id);
      expect(
          YoutubeUrl.extractVideoId(
              'Elissa - Faker https://youtu.be/$id via @YouTube'),
          id);
    });

    test('rejects non-YouTube and malformed ids', () {
      expect(YoutubeUrl.extractVideoId(''), isNull);
      expect(YoutubeUrl.extractVideoId('hello world'), isNull);
      expect(
          YoutubeUrl.extractVideoId('https://vimeo.com/$id'), isNull);
      expect(
          YoutubeUrl.extractVideoId(
              'https://www.youtube.com/watch?v=short'),
          isNull);
      expect(
          YoutubeUrl.extractVideoId(
              'https://www.youtube.com/watch?v=${id}extra'),
          isNull);
      expect(
          YoutubeUrl.extractVideoId(
              'https://www.youtube.com/channel/UCxxxxxxxx'),
          isNull);
      expect(
          YoutubeUrl.extractVideoId(
              'https://evil-youtube.com/watch?v=$id'),
          isNull);
      expect(
          YoutubeUrl.extractVideoId(
              'https://youtube.com.evil.com/watch?v=$id'),
          isNull);
    });
  });
}
