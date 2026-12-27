/// Pure rules for files the iOS Share Extension drops into the App
/// Group inbox (`group.com.ahmed.btmu`/share_inbox), item 11 (4.3.0).
///
/// The extension names every inbox file
/// `btmus-share-<UUID>__<original name>` so the original filename —
/// and therefore the library title and the audio/video routing — can
/// be recovered exactly. The pre-4.3 form was `<UUID>-<name>`; a UUID
/// contains hyphens, so splitting on the first hyphen corrupted the
/// title. That legacy form is still recognised here so a file shared
/// before the update imports with its real name.
///
/// No I/O in this file: classification and naming are unit-tested in
/// `test/share_inbox_test.dart`; the import itself lives in
/// `DeepLinkBootstrap` (`lib/app/app.dart`).
library;

/// Where a shared file belongs once imported.
enum SharedInboxKind {
  /// Library track (LibraryRepository: magic bytes, SHA-256 dedup,
  /// native metadata/artwork).
  audio,

  /// Videos room entry (VideoRepository: its own SHA-256 dedup).
  /// A shared MP4/MOV must never be imported as an m4a audio track
  /// just because its ftyp box also passes the audio validator.
  video,

  /// Neither: the file stays in the inbox and the failure is
  /// reported, never silently dropped or deleted.
  unsupported,
}

/// Audio extensions the Share Extension accepts and the library can
/// import (opus arrives in an Ogg container, which AudioValidator
/// recognises by magic bytes).
const Set<String> sharedAudioExtensions = {
  'mp3',
  'm4a',
  'wav',
  'flac',
  'ogg',
  'opus',
  'aac',
};

/// Video extensions offered on iOS (AVPlayer: mp4/mov/m4v — the same
/// list as `videoExtensionsEverywhere` in video_formats.dart).
const Set<String> sharedVideoExtensions = {'mov', 'mp4', 'm4v'};

final RegExp _uuidPattern = RegExp(
  r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-'
  r'[0-9a-fA-F]{4}-[0-9a-fA-F]{12}[-_]',
);

/// The original filename the user shared, recovered from an inbox
/// path or bare inbox filename. Unknown shapes are returned as-is
/// (basename only), so nothing is ever renamed into nonsense.
String sharedInboxOriginalName(String path) {
  final base = path.split('/').last.split(r'\').last;
  const prefix = 'btmus-share-';
  if (base.startsWith(prefix)) {
    final rest = base.substring(prefix.length);
    final separator = rest.indexOf('__');
    if (separator >= 0 && separator + 2 < rest.length) {
      return rest.substring(separator + 2);
    }
    return base;
  }
  final legacy = _uuidPattern.firstMatch(base);
  if (legacy != null && legacy.end < base.length) {
    return base.substring(legacy.end);
  }
  return base;
}

/// Lowercase extension of [fileName] without the dot, or '' when the
/// name has none. Only the last dot counts.
String sharedInboxExtension(String fileName) {
  final base = fileName.split('/').last.split(r'\').last.trim();
  final dot = base.lastIndexOf('.');
  if (dot <= 0 || dot == base.length - 1) return '';
  return base.substring(dot + 1).toLowerCase();
}

/// Routing for one inbox file, decided by its original extension.
SharedInboxKind sharedInboxKindFor(String path) {
  final extension = sharedInboxExtension(sharedInboxOriginalName(path));
  if (sharedVideoExtensions.contains(extension)) {
    return SharedInboxKind.video;
  }
  if (sharedAudioExtensions.contains(extension)) {
    return SharedInboxKind.audio;
  }
  return SharedInboxKind.unsupported;
}

/// Library title for a shared audio file: original name without its
/// extension. Native embedded metadata still wins inside
/// LibraryRepository when the file carries a real title.
String sharedInboxTitle(String path) {
  final name = sharedInboxOriginalName(path);
  final dot = name.lastIndexOf('.');
  final title = (dot >= 0 ? name.substring(0, dot) : name).trim();
  return title.isEmpty ? 'Shared audio' : title;
}

/// One honest sentence summarising a shared-inbox import run, or null
/// when nothing happened and nothing should be shown. Failures are
/// named with the first real error; failed files stay in the inbox
/// for the next launch, which the sentence says.
String? sharedInboxSummary({
  required int importedAudio,
  required int importedVideo,
  required int duplicates,
  required List<String> failures,
}) {
  final parts = <String>[];
  if (importedAudio > 0) {
    parts.add(importedAudio == 1
        ? '1 shared song added to your Library'
        : '$importedAudio shared songs added to your Library');
  }
  if (importedVideo > 0) {
    parts.add(importedVideo == 1
        ? '1 shared video added to Videos'
        : '$importedVideo shared videos added to Videos');
  }
  if (duplicates > 0) {
    parts.add(duplicates == 1
        ? '1 shared file was already in BTmus'
        : '$duplicates shared files were already in BTmus');
  }
  if (failures.isNotEmpty) {
    parts.add(failures.length == 1
        ? '1 shared file could not be imported (${failures.first}) '
            'and stays in the inbox for the next launch'
        : '${failures.length} shared files could not be imported '
            '(${failures.first}) and stay in the inbox for the next launch');
  }
  if (parts.isEmpty) return null;
  return '${parts.join('. ')}.';
}
