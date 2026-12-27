import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:btmu/core/networking/safe_url.dart';
import 'package:btmu/app/perf/resource_mode.dart';
import 'package:btmu/core/utilities/tag_writer/tag_writer.dart';
import 'package:btmu/data/repositories/library_repository.dart';
import 'package:btmu/features/provider/provider_models.dart';
import 'package:btmu/features/provider/provider_service.dart';

import 'youtube_client_profiles.dart';
import 'youtube_extractor.dart';
import 'youtube_url.dart';

/// Outcome of one YouTube import, ready for the screen to show.
class YoutubeImportOutcome {
  const YoutubeImportOutcome({
    required this.title,
    required this.artist,
    required this.alreadyInLibrary,
    required this.usedBackupRoute,
  });
  final String title;
  final String artist;
  final bool alreadyInLibrary;

  /// True only when every on-device route failed and the backup
  /// route delivered the song. The screen never names the backup.
  final bool usedBackupRoute;
}

class YoutubeImportException implements Exception {
  const YoutubeImportException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Orchestrates the built-in YouTube import (Ahmed, 2026-12-27):
///
/// 1. On-device extraction, profiles in order (VISIONOS, then
///    IOS_PRODUCER, or the Import-settings override list). Each
///    profile's best m4a stream is Range-validated past 1 MB
///    before committing; a refused/short stream falls through to
///    the next profile automatically.
/// 2. HLS audio from whichever profile answered, when no direct
///    stream was usable.
/// 3. Last resort only: backup route(s) through the existing
///    provider runtime — any youtubeProviders from Import settings
///    in order, then Ahmed's own provider. HTTP 503 means "still
///    preparing": retried by itself with a delay, bounded.
///    The user never sees a server/provider field.
///
/// The song file keeps its native m4a container; title, artist and
/// cover are written into the file (MP4 atoms via TagWriter) before
/// library import, so the library cover comes from the file itself
/// like every other import. Dedup is the library's SHA-256 dedup.
class YoutubeImportService {
  YoutubeImportService({
    required LibraryRepository library,
    ProviderService? providerService,
    Future<Directory> Function()? tempDir,
  })  : _library = library,
        _providerService = providerService ?? ProviderService(),
        _tempDir = tempDir ?? getTemporaryDirectory;

  final LibraryRepository _library;
  final ProviderService _providerService;
  final Future<Directory> Function() _tempDir;

  /// Ahmed's own provider — backup route only, never the main path
  /// and never shown as a configurable field.
  static final backupBaseUrl =
      Uri.parse('https://telegram-download-bot-fu2t.onrender.com');

  /// 503 = still preparing (free server waking / transcoding).
  /// Bounded: 18 tries, 10 s apart, cancel-aware.
  static const backupMaxAttempts = 18;
  static const backupRetryDelay = Duration(seconds: 10);

  Future<YoutubeImportOutcome> importFromLink(
    String input, {
    required YoutubeCancelToken cancelToken,
    void Function(String status)? onStatus,
    void Function(double? progress)? onProgress,
    Future<bool> Function(String host)? onBackupHostConfirmation,
  }) async {
    final videoId = YoutubeUrl.extractVideoId(input);
    if (videoId == null) {
      throw const YoutubeImportException(
          'That is not a YouTube video link. Paste a youtube.com, '
          'music.youtube.com or youtu.be link.');
    }
    final prefs = await SharedPreferences.getInstance();
    final profiles = YoutubeClientProfiles.resolve(
      settingsRaw: prefs.getString(YoutubeClientProfiles.settingsPrefsKey),
      modRaw: prefs.getString(YoutubeClientProfiles.modPrefsKey),
    );
    final extractor = YoutubeExtractor(
      visitorData: prefs.getString(YoutubeClientProfiles.visitorDataPrefsKey),
      onVisitorData: (value) {
        // Fire-and-forget persistence; the in-memory copy already
        // serves this import.
        unawaited(value == null
            ? prefs.remove(YoutubeClientProfiles.visitorDataPrefsKey)
            : prefs.setString(
                YoutubeClientProfiles.visitorDataPrefsKey, value));
      },
    );

    final failures = <String>[];
    YoutubeVideoInfo? hlsCandidate;

    for (final profile in profiles) {
      cancelToken.throwIfCancelled();
      onStatus?.call('Asking YouTube directly from this phone…');
      onProgress?.call(null);
      try {
        final info = await extractor.extractWithProfile(profile, videoId,
            cancelToken: cancelToken);
        if (info.hlsManifestUrl != null) hlsCandidate ??= info;
        final stream = selectBestAudio(info.streams);
        if (stream == null) {
          failures.add('${profile.clientName}: no m4a audio stream '
              'BTmus can play on this phone.');
          continue;
        }
        onStatus?.call('Checking the audio stream…');
        await extractor.validateStream(stream, profile,
            cancelToken: cancelToken);
        final file = await _tempFile(videoId, 'm4a');
        try {
          onStatus?.call('Downloading "${info.title}"…');
          await extractor.downloadStream(stream, profile, file,
              cancelToken: cancelToken,
              onProgress: (received, total) => onProgress?.call(
                  total == null || total <= 0 ? null : received / total));
          return await _tagAndImport(
            file: file,
            format: 'm4a',
            info: info,
            cancelToken: cancelToken,
            onStatus: onStatus,
            onProgress: onProgress,
            usedBackupRoute: false,
          );
        } finally {
          if (await file.exists()) await file.delete();
        }
      } on YoutubeCancelledException {
        rethrow;
      } on YoutubeExtractException catch (e) {
        failures.add('${profile.clientName}: ${e.message}');
        // Transient or profile-specific failure: next profile.
        continue;
      }
    }

    // HLS fallback from whichever profile answered.
    if (hlsCandidate != null) {
      cancelToken.throwIfCancelled();
      final info = hlsCandidate;
      final file = await _tempFile(videoId, 'm4a');
      try {
        onStatus?.call('Downloading "${info.title}" (HLS route)…');
        onProgress?.call(null);
        await extractor.downloadHlsAudio(info, file,
            cancelToken: cancelToken,
            onProgress: (done, total) => onProgress?.call(
                total == null || total <= 0 ? null : done / total));
        return await _tagAndImport(
          file: file,
          format: 'm4a',
          info: info,
          cancelToken: cancelToken,
          onStatus: onStatus,
          onProgress: onProgress,
          usedBackupRoute: false,
        );
      } on YoutubeCancelledException {
        rethrow;
      } on YoutubeExtractException catch (e) {
        failures.add('HLS: ${e.message}');
      } finally {
        if (await file.exists()) await file.delete();
      }
    }

    // Last resort: backup route(s). Never presented as a provider.
    cancelToken.throwIfCancelled();
    onStatus?.call('Trying backup route…');
    onProgress?.call(null);
    try {
      return await _importViaBackup(
        videoId,
        prefs: prefs,
        cancelToken: cancelToken,
        onStatus: onStatus,
        onProgress: onProgress,
        onHostConfirmation: onBackupHostConfirmation,
      );
    } on YoutubeCancelledException {
      rethrow;
    } on YoutubeImportException catch (e) {
      failures.add('Backup route: ${e.message}');
    }

    throw YoutubeImportException(
        'Could not get that song.\n${failures.join('\n')}');
  }

  Future<File> _tempFile(String videoId, String extension) async {
    final dir = await _tempDir();
    return File(p.join(dir.path,
        'btmus_youtube_${videoId}_${DateTime.now().microsecondsSinceEpoch}.$extension'));
  }

  /// Writes title/artist/cover into the file, then imports with
  /// library dedup. Tagging failure never loses the song: metadata
  /// then lives in the library row + artwork URL, like other
  /// imports whose format cannot hold tags.
  Future<YoutubeImportOutcome> _tagAndImport({
    required File file,
    required String format,
    required YoutubeVideoInfo info,
    required YoutubeCancelToken cancelToken,
    required bool usedBackupRoute,
    void Function(String status)? onStatus,
    void Function(double? progress)? onProgress,
  }) async {
    cancelToken.throwIfCancelled();
    final split = splitTitleArtist(info.title, info.author);
    onStatus?.call('Writing title, artist and cover into the song…');
    onProgress?.call(null);
    Uint8List? cover;
    String? coverMime;
    if (info.thumbnailUrl != null) {
      try {
        final fetched = await SafeFetcher().fetch(
          SafeUrl.validate(info.thumbnailUrl!),
          maxBytes: 2 * 1024 * 1024,
          timeout: const Duration(seconds: 15),
        );
        final bytes = Uint8List.fromList(fetched.bytes);
        coverMime = _imageMime(bytes);
        if (coverMime != null) cover = bytes;
      } catch (_) {
        cover = null; // A missing cover never blocks the song.
      }
    }
    try {
      await TagWriter.writeMetadata(
        file: file,
        format: format,
        title: split.title,
        artist: split.artist.isEmpty ? null : split.artist,
        cover: cover,
        coverMimeType: coverMime,
        keepBackup: false,
        maxFileBytes: BtResourceMode.low.value
            ? TagWriter.minimalMaxFileBytes
            : TagWriter.defaultMaxFileBytes,
      );
    } on TagWriterException {
      // DB + artwork URL carry the metadata instead.
    }
    cancelToken.throwIfCancelled();
    onStatus?.call('Adding to your library…');
    final result = await _library.importFile(
      sourceFile: file,
      rawTitle: split.title,
      rawArtist: split.artist.isEmpty ? null : split.artist,
      artworkUrl: info.thumbnailUrl?.toString(),
      durationSeconds: info.durationSeconds,
      sourceProvider: 'youtube',
      deleteSourceAfterCopy: true,
    );
    return switch (result) {
      Imported(:final track) => YoutubeImportOutcome(
          title: track.title,
          artist: track.artist,
          alreadyInLibrary: false,
          usedBackupRoute: usedBackupRoute,
        ),
      Duplicate(:final existingTrack) => YoutubeImportOutcome(
          title: existingTrack.title,
          artist: existingTrack.artist,
          alreadyInLibrary: true,
          usedBackupRoute: usedBackupRoute,
        ),
    };
  }

  static String? _imageMime(Uint8List bytes) {
    if (bytes.length >= 3 &&
        bytes[0] == 0xFF &&
        bytes[1] == 0xD8 &&
        bytes[2] == 0xFF) {
      return 'image/jpeg';
    }
    if (bytes.length >= 8 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      return 'image/png';
    }
    return null;
  }

  /// Backup routes in order: Import-settings youtubeProviders
  /// (when Ahmed configured any), then his own provider. Each is
  /// a BTmus-protocol link provider driven through the existing
  /// ProviderService resolve + download runtime.
  Future<YoutubeImportOutcome> _importViaBackup(
    String videoId, {
    required SharedPreferences prefs,
    required YoutubeCancelToken cancelToken,
    void Function(String status)? onStatus,
    void Function(double? progress)? onProgress,
    Future<bool> Function(String host)? onHostConfirmation,
  }) async {
    final bases = <Uri>[];
    final rawProviders = prefs.getString('btmu_youtube_providers');
    if (rawProviders != null) {
      try {
        final decoded = jsonDecode(rawProviders);
        if (decoded is List) {
          for (final entry in decoded) {
            if (entry is! Map) continue;
            final endpoint = Uri.tryParse('${entry['endpoint'] ?? ''}');
            if (endpoint != null && endpoint.host.isNotEmpty) {
              bases.add(endpoint);
            }
          }
        }
      } catch (_) {
        // Broken stored list: skip to Ahmed's own backup.
      }
    }
    if (!bases.contains(backupBaseUrl)) bases.add(backupBaseUrl);

    final watchUrl = YoutubeUrl.watchUrl(videoId);
    String? lastError;
    for (final base in bases) {
      cancelToken.throwIfCancelled();
      try {
        return await _importViaOneBackup(
          base,
          watchUrl: watchUrl,
          videoId: videoId,
          cancelToken: cancelToken,
          onStatus: onStatus,
          onProgress: onProgress,
          onHostConfirmation: onHostConfirmation,
        );
      } on YoutubeCancelledException {
        rethrow;
      } on YoutubeImportException catch (e) {
        lastError = e.message;
        continue;
      }
    }
    throw YoutubeImportException(lastError ?? 'Backup route failed.');
  }

  Future<YoutubeImportOutcome> _importViaOneBackup(
    Uri base, {
    required String watchUrl,
    required String videoId,
    required YoutubeCancelToken cancelToken,
    void Function(String status)? onStatus,
    void Function(double? progress)? onProgress,
    Future<bool> Function(String host)? onHostConfirmation,
  }) async {
    final provider = ConnectedProvider(
      id: 'youtube-backup:${base.host}',
      name: 'Backup route',
      baseUrl: base,
      manifest: ProviderManifest(
        id: 'youtube-backup',
        name: 'Backup route',
        mode: ProviderMode.link,
        resolvePath: '/resolve',
        resolveMethod: 'POST',
        resolveBody: const {'url': '{url}'},
        hosts: [base.host.toLowerCase()],
      ),
      createdAtMs: 0,
      lastUsedAtMs: 0,
    );

    // Resolve, auto-retrying 503 "still preparing" (and transport
    // timeouts while the free server wakes) with a bounded delay.
    ProviderItemPage? page;
    Object? lastResolveError;
    for (var attempt = 1; attempt <= backupMaxAttempts; attempt++) {
      cancelToken.throwIfCancelled();
      try {
        page = await _providerService.resolveLink(provider, watchUrl);
        break;
      } on ProviderException catch (e) {
        lastResolveError = e;
        final preparing = e.message.contains('HTTP 503') ||
            e.message.contains('HTTP 502') ||
            e.message.contains('timed out');
        if (!preparing || attempt == backupMaxAttempts) {
          throw YoutubeImportException(describeProviderError(e));
        }
        onStatus?.call(
            'Backup route is still preparing the song — waiting '
            'and retrying by itself ($attempt/$backupMaxAttempts)…');
        await _delay(backupRetryDelay, cancelToken);
      }
    }
    final items = page?.items ?? const <ProviderItem>[];
    if (items.isEmpty) {
      throw YoutubeImportException(lastResolveError == null
          ? 'Backup route answered with no song file.'
          : describeProviderError(lastResolveError));
    }
    final item = items.first;

    final safeToken = SafeCancelToken();
    cancelToken.addListener(safeToken.cancel);
    File file;
    try {
      onStatus?.call('Downloading "${item.title}"…');
      file = await _providerService.downloadItem(
        provider,
        item,
        approvedHosts: {base.host.toLowerCase()},
        cancelToken: safeToken,
        onProgress: (received, total) => onProgress?.call(
            total == null || total <= 0 ? null : received / total),
      );
    } on ProviderHostConfirmation catch (e) {
      final allow = await onHostConfirmation?.call(e.host) ?? false;
      if (!allow) {
        throw YoutubeImportException(
            'Backup route wanted to download from ${e.host}, which '
            'was not allowed.');
      }
      file = await _providerService.downloadItem(
        provider,
        item,
        approvedHosts: {base.host.toLowerCase(), e.host.toLowerCase()},
        cancelToken: safeToken,
        onProgress: (received, total) => onProgress?.call(
            total == null || total <= 0 ? null : received / total),
      );
    } on ProviderException catch (e) {
      if (cancelToken.isCancelled) {
        throw const YoutubeCancelledException();
      }
      throw YoutubeImportException(describeProviderError(e));
    }

    try {
      final info = YoutubeVideoInfo(
        videoId: videoId,
        title: item.title,
        artist: item.artist,
        durationSeconds: item.durationSeconds,
        thumbnailUrl: item.artworkUrl,
        streams: const [],
        hlsManifestUrl: null,
        profile: YoutubeClientProfiles.defaults.first,
      );
      return await _tagAndImport(
        file: file,
        format: item.extension,
        info: info,
        cancelToken: cancelToken,
        onStatus: onStatus,
        onProgress: onProgress,
        usedBackupRoute: true,
      );
    } finally {
      if (await file.exists()) await file.delete();
    }
  }

  Future<void> _delay(
      Duration duration, YoutubeCancelToken cancelToken) async {
    final deadline = DateTime.now().add(duration);
    while (DateTime.now().isBefore(deadline)) {
      cancelToken.throwIfCancelled();
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    cancelToken.throwIfCancelled();
  }
}
