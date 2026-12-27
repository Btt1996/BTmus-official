import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:btmu/core/utilities/tag_writer/tag_writer.dart';
import 'package:flutter_test/flutter_test.dart';

/// The YouTube import writes title/artist/cover into the native
/// m4a before library import (MP4 atoms via TagWriter). This proves
/// the round-trip on a minimal m4a shaped like a YouTube download:
/// ftyp + moov (with a trak/stco) + mdat, Arabic title included.
Uint8List atom(String type, List<int> payload) {
  final size = payload.length + 8;
  return Uint8List.fromList([
    (size >> 24) & 0xff,
    (size >> 16) & 0xff,
    (size >> 8) & 0xff,
    size & 0xff,
    ...latin1.encode(type),
    ...payload,
  ]);
}

Uint8List minimalM4a() {
  final ftyp = atom('ftyp', [
    ...ascii.encode('M4A '),
    0, 0, 0, 0,
    ...ascii.encode('M4A '),
    ...ascii.encode('mp42'),
  ]);
  Uint8List trak(int chunkOffset) {
    final stco = atom('stco', [
      0, 0, 0, 0, // version/flags
      0, 0, 0, 1, // entry count
      (chunkOffset >> 24) & 0xff,
      (chunkOffset >> 16) & 0xff,
      (chunkOffset >> 8) & 0xff,
      chunkOffset & 0xff,
    ]);
    return atom('trak', atom('mdia', atom('minf', atom('stbl', stco))));
  }

  final moovSize = atom('moov', trak(0)).length;
  final chunkOffset = ftyp.length + moovSize + 8; // + mdat header
  final mdat = atom('mdat', List.generate(512, (i) => (i % 16) + 1));
  return Uint8List.fromList(
      [...ftyp, ...atom('moov', trak(chunkOffset)), ...mdat]);
}

void main() {
  test('m4a: title, artist and cover embed and read back', () async {
    final dir = await Directory.systemTemp.createTemp('btmus_yt_meta');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/song.m4a');
    await file.writeAsBytes(minimalM4a());

    final cover = Uint8List.fromList([
      0xff, 0xd8, 0xff, 0xe0,
      ...List.generate(300, (i) => (i * 13 + 7) % 60),
      0xff, 0xd9,
    ]);
    final result = await TagWriter.writeMetadata(
      file: file,
      format: 'm4a',
      title: 'Faker / فاكر',
      artist: 'Elissa',
      cover: cover,
      coverMimeType: 'image/jpeg',
      keepBackup: false,
    );
    expect(result.embeddedInFile, isTrue);

    final bytes = await file.readAsBytes();
    final tags = TagWriter.extractTags(bytes, 'm4a');
    expect(tags.title, 'Faker / فاكر');
    expect(tags.artist, 'Elissa');
    expect(TagWriter.extractCover(bytes, 'm4a'), cover);
    // No backup sibling left behind for a fresh download.
    expect(await File('${dir.path}/.song.m4a.btmu-backup').exists(),
        isFalse);
  });
}
