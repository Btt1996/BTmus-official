import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:btmu/core/networking/safe_url.dart';

import 'youtube_client_profiles.dart';

/// BTmus's own thin InnerTube client (Ahmed, 2026-12-27).
///
/// Extraction runs on the phone: one POST to YouTube's player
/// endpoint wearing a real client profile (VISIONOS first,
/// IOS_PRODUCER fallback), then one download YouTube -> phone.
/// No server in the middle, no MP3 transcode: the native m4a/AAC
/// stream is kept as-is. Client profiles are facts and are
/// updateable through Import settings; this code is ours.
///
/// Verified live 2026-12-27 (even from a datacenter IP): the first
/// answer may be LOGIN_REQUIRED "sign in to confirm you're not a
/// bot" carrying a visitorData; sending that visitorData back on
/// the retry turns it into a normal OK answer with direct URLs.

/// Cooperative cancellation with listeners, so an in-flight HTTP
/// request can be aborted the moment Ahmed taps Cancel.
class YoutubeCancelToken {
  bool _cancelled = false;
  final List<void Function()> _listeners = [];

  bool get isCancelled => _cancelled;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final listener in List.of(_listeners)) {
      listener();
    }
    _listeners.clear();
  }

  void addListener(void Function() listener) {
    if (_cancelled) {
      listener();
    } else {
      _listeners.add(listener);
    }
  }

  void throwIfCancelled() {
    if (_cancelled) throw const YoutubeCancelledException();
  }
}

class YoutubeCancelledException implements Exception {
  const YoutubeCancelledException();
  @override
  String toString() => 'Cancelled.';
}

enum YoutubeErrorKind {
  botCheck,
  unplayable,
  live,
  noAudioStream,
  streamRefused,
  network,
  badResponse,
}

class YoutubeExtractException implements Exception {
  const YoutubeExtractException(this.kind, this.message);
  final YoutubeErrorKind kind;

  /// Real, human-readable reason — never a bare code.
  final String message;
  @override
  String toString() => message;
}

/// One adaptive format from the player answer.
class YoutubeStream {
  const YoutubeStream({
    required this.itag,
    required this.mimeType,
    required this.bitrate,
    required this.url,
    this.contentLength,
    this.isDefaultAudioTrack = true,
    this.audioTrackId,
  });

  final int itag;
  final String mimeType;
  final int bitrate;

  /// Direct googlevideo URL. Formats that only carry a ciphered
  /// signature are dropped at parse time — BTmus does not solve
  /// signatures, it uses clients that answer with direct URLs.
  final Uri url;
  final int? contentLength;

  /// Multi-language videos carry several audio tracks; only the
  /// default one is the song Ahmed asked for.
  final bool isDefaultAudioTrack;
  final String? audioTrackId;

  bool get isAudio => mimeType.startsWith('audio/');
  bool get isM4a =>
      mimeType.startsWith('audio/mp4') && mimeType.contains('mp4a');

  @override
  String toString() =>
      'itag $itag $mimeType ${bitrate ~/ 1000}kbps '
      '${contentLength ?? -1} bytes';
}

/// What one profile's player answer gave us.
class YoutubeVideoInfo {
  const YoutubeVideoInfo({
    required this.videoId,
    required this.title,
    required this.author,
    required this.durationSeconds,
    required this.thumbnailUrl,
    required this.streams,
    required this.hlsManifestUrl,
    required this.profile,
  });

  final String videoId;
  final String title;
  final String author;
  final int durationSeconds;
  final Uri? thumbnailUrl;
  final List<YoutubeStream> streams;
  final Uri? hlsManifestUrl;

  /// The profile that produced this answer. Its user agent must be
  /// used for the media download (affinity).
  final YoutubeClientProfile profile;
}

/// Picks the audio stream BTmus will keep.
///
/// Only m4a/AAC: BTmus plays through AVFoundation on iOS, which
/// does not play WebM/Opus — an Opus file in the library would be
/// a song that cannot play. Highest bitrate m4a wins, default
/// audio track only when the video has several, DRC (dynamic
/// range compressed, itag 6xx) only when nothing else exists.
YoutubeStream? selectBestAudio(List<YoutubeStream> streams) {
  var candidates = streams.where((s) => s.isM4a).toList();
  if (candidates.isEmpty) return null;
  final defaults = candidates.where((s) => s.isDefaultAudioTrack).toList();
  if (defaults.isNotEmpty) candidates = defaults;
  final nonDrc = candidates.where((s) => s.itag < 600).toList();
  if (nonDrc.isNotEmpty) candidates = nonDrc;
  candidates.sort((a, b) => b.bitrate.compareTo(a.bitrate));
  return candidates.first;
}

/// Splits "Artist - Song" titles when the channel is an auto
/// generated "Artist - Topic" channel (music-label uploads).
/// Otherwise the video title and channel name stand as they are.
({String title, String artist}) splitTitleArtist(
    String rawTitle, String rawAuthor) {
  final title = rawTitle.trim();
  var author = rawAuthor.trim();
  if (author.endsWith(' - Topic')) {
    author = author.substring(0, author.length - ' - Topic'.length).trim();
    final dash = title.indexOf(' - ');
    if (dash > 0) {
      final maybeArtist = title.substring(0, dash).trim();
      final rest = title.substring(dash + 3).trim();
      if (rest.isNotEmpty &&
          maybeArtist.toLowerCase() == author.toLowerCase()) {
        return (title: rest, artist: author);
      }
    }
  }
  return (title: title, artist: author);
}

/// Pure parse of a player answer. Throws [YoutubeExtractException]
/// with the real reason YouTube gave when the video cannot play.
YoutubeVideoInfo parsePlayerResponse(
  Map<String, Object?> json, {
  required String videoId,
  required YoutubeClientProfile profile,
}) {
  final status = json['playabilityStatus'];
  final statusMap = status is Map ? status : const {};
  final state = '${statusMap['status'] ?? ''}';
  final reason = '${statusMap['reason'] ?? ''}'.trim();
  if (state != 'OK') {
    final lower = reason.toLowerCase();
    if (state == 'LOGIN_REQUIRED' || lower.contains('not a bot')) {
      throw YoutubeExtractException(
        YoutubeErrorKind.botCheck,
        'YouTube asked this phone to sign in to confirm it is not '
        'a bot${reason.isEmpty ? '' : ' ("$reason")'}.',
      );
    }
    if (lower.contains('live') || state == 'LIVE_STREAM_OFFLINE') {
      throw YoutubeExtractException(
        YoutubeErrorKind.live,
        'That is a live stream, not a finished video'
        '${reason.isEmpty ? '' : ' ("$reason")'}.',
      );
    }
    throw YoutubeExtractException(
      YoutubeErrorKind.unplayable,
      reason.isEmpty
          ? 'YouTube will not play that video ($state). It may be '
              'private, removed, or restricted in this country.'
          : 'YouTube will not play that video: $reason',
    );
  }

  final details = json['videoDetails'];
  final detailsMap = details is Map ? details : const {};
  if (detailsMap['isLive'] == true ||
      (detailsMap['isLiveContent'] == true &&
          detailsMap['isUpcoming'] == true)) {
    throw const YoutubeExtractException(
      YoutubeErrorKind.live,
      'That is a live stream, not a finished video.',
    );
  }
  final title = '${detailsMap['title'] ?? ''}'.trim();
  final author = '${detailsMap['author'] ?? ''}'.trim();
  final duration =
      int.tryParse('${detailsMap['lengthSeconds'] ?? ''}') ?? 0;

  Uri? thumbnail;
  var bestThumbArea = -1;
  final thumb = detailsMap['thumbnail'];
  final thumbs = thumb is Map ? thumb['thumbnails'] : null;
  if (thumbs is List) {
    for (final t in thumbs) {
      if (t is! Map) continue;
      final url = Uri.tryParse('${t['url'] ?? ''}');
      if (url == null || !url.hasScheme) continue;
      final area =
          ((t['width'] as num?)?.toInt() ?? 0) *
              ((t['height'] as num?)?.toInt() ?? 0);
      if (area > bestThumbArea) {
        bestThumbArea = area;
        thumbnail = url;
      }
    }
  }
  thumbnail ??= Uri.parse('https://i.ytimg.com/vi/$videoId/hqdefault.jpg');

  final streaming = json['streamingData'];
  final streamingMap = streaming is Map ? streaming : const {};
  final streams = <YoutubeStream>[];
  final formats = streamingMap['adaptiveFormats'];
  if (formats is List) {
    for (final f in formats) {
      if (f is! Map) continue;
      final mime = '${f['mimeType'] ?? ''}';
      if (!mime.startsWith('audio/')) continue;
      final rawUrl = f['url'];
      if (rawUrl is! String || rawUrl.isEmpty) continue; // ciphered
      final url = Uri.tryParse(rawUrl);
      if (url == null || url.host.isEmpty) continue;
      final track = f['audioTrack'];
      final trackMap = track is Map ? track : const {};
      streams.add(YoutubeStream(
        itag: (f['itag'] as num?)?.toInt() ?? 0,
        mimeType: mime,
        bitrate: (f['bitrate'] as num?)?.toInt() ?? 0,
        url: url,
        contentLength: int.tryParse('${f['contentLength'] ?? ''}'),
        isDefaultAudioTrack: trackMap['isDefault'] != false,
        audioTrackId: trackMap['id'] as String?,
      ));
    }
  }
  final hlsRaw = streamingMap['hlsManifestUrl'];
  final hls = hlsRaw is String && hlsRaw.isNotEmpty
      ? Uri.tryParse(hlsRaw)
      : null;

  return YoutubeVideoInfo(
    videoId: videoId,
    title: title.isEmpty ? 'YouTube song' : title,
    author: author,
    durationSeconds: duration,
    thumbnailUrl: thumbnail,
    streams: streams,
    hlsManifestUrl: hls,
    profile: profile,
  );
}

/// visitorData from a player answer, when YouTube sent one.
String? visitorDataOf(Map<String, Object?> json) {
  final ctx = json['responseContext'];
  if (ctx is Map) {
    final v = ctx['visitorData'];
    if (v is String && v.isNotEmpty) return v;
  }
  return null;
}

/// One HLS variant/rendition choice from a master playlist.
class HlsAudioChoice {
  const HlsAudioChoice(this.playlistUrl, this.bandwidth);
  final Uri playlistUrl;
  final int bandwidth;
}

/// Pure HLS master parse: the best audio-only m4a variant, else
/// the best EXT-X-MEDIA audio rendition. Null when neither exists.
HlsAudioChoice? parseHlsMaster(String master, Uri base) {
  final lines = master.split('\n').map((l) => l.trim()).toList();
  HlsAudioChoice? bestVariant;
  HlsAudioChoice? bestRendition;
  Map<String, String> attrs(String line) {
    final out = <String, String>{};
    final body = line.substring(line.indexOf(':') + 1);
    for (final part in RegExp(r'([A-Z0-9-]+)=("[^"]*"|[^,]*)')
        .allMatches(body)) {
      out[part.group(1)!] =
          part.group(2)!.replaceAll('"', '').trim();
    }
    return out;
  }

  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    if (line.startsWith('#EXT-X-MEDIA:')) {
      final a = attrs(line);
      if (a['TYPE'] == 'AUDIO' && (a['URI'] ?? '').isNotEmpty) {
        final choice =
            HlsAudioChoice(base.resolve(a['URI']!), 0);
        if (a['DEFAULT'] == 'YES' || bestRendition == null) {
          bestRendition = choice;
        }
      }
    } else if (line.startsWith('#EXT-X-STREAM-INF:')) {
      final a = attrs(line);
      final codecs = a['CODECS'] ?? '';
      final isAudioOnly = !a.containsKey('RESOLUTION');
      if (!isAudioOnly || !codecs.contains('mp4a')) continue;
      // Next non-empty, non-tag line is the variant URI.
      for (var j = i + 1; j < lines.length; j++) {
        if (lines[j].isEmpty || lines[j].startsWith('#')) continue;
        final bandwidth = int.tryParse(a['BANDWIDTH'] ?? '') ?? 0;
        if (bestVariant == null || bandwidth > bestVariant.bandwidth) {
          bestVariant = HlsAudioChoice(base.resolve(lines[j]), bandwidth);
        }
        break;
      }
    }
  }
  return bestVariant ?? bestRendition;
}

/// Pure HLS media playlist parse: init segment (EXT-X-MAP) first,
/// then media segments in order.
List<Uri> parseHlsMediaPlaylist(String playlist, Uri base) {
  final out = <Uri>[];
  for (final raw in playlist.split('\n')) {
    final line = raw.trim();
    if (line.startsWith('#EXT-X-MAP:')) {
      final m = RegExp(r'URI="([^"]+)"').firstMatch(line);
      if (m != null) out.add(base.resolve(m.group(1)!));
    } else if (line.isNotEmpty && !line.startsWith('#')) {
      out.add(base.resolve(line));
    }
  }
  return out;
}

/// Network half: player requests, stream validation, downloads.
/// Every request wears the extracting profile's user agent.
class YoutubeExtractor {
  YoutubeExtractor({
    String? visitorData,
    void Function(String? visitorData)? onVisitorData,
    HttpClient Function()? clientFactory,
  })  : _visitorData = visitorData,
        _onVisitorData = onVisitorData,
        _clientFactory = clientFactory ?? HttpClient.new;

  String? _visitorData;
  final void Function(String? visitorData)? _onVisitorData;
  final HttpClient Function() _clientFactory;

  static const playerEndpoint =
      'https://www.youtube.com/youtubei/v1/player?prettyPrint=false';
  static const int oneMegabyte = 1024 * 1024;
  static const int _chunkBytes = 4 * 1024 * 1024;
  static const int _maxDownloadBytes = 512 * 1024 * 1024;

  void _rememberVisitor(String? value) {
    if (value == null || value == _visitorData) return;
    _visitorData = value;
    _onVisitorData?.call(value);
  }

  void _forgetVisitor() {
    if (_visitorData == null) return;
    _visitorData = null;
    _onVisitorData?.call(null);
  }

  /// One profile, with the visitorData bootstrap retry: when the
  /// first answer is not OK but carries a fresh visitorData, ask
  /// again with it before giving up on this profile.
  Future<YoutubeVideoInfo> extractWithProfile(
    YoutubeClientProfile profile,
    String videoId, {
    YoutubeCancelToken? cancelToken,
  }) async {
    YoutubeExtractException? lastError;
    for (var attempt = 0; attempt < 2; attempt++) {
      cancelToken?.throwIfCancelled();
      final sentVisitor = _visitorData;
      final json = await _playerRequest(profile, videoId,
          cancelToken: cancelToken);
      final freshVisitor = visitorDataOf(json);
      _rememberVisitor(freshVisitor);
      try {
        return parsePlayerResponse(json,
            videoId: videoId, profile: profile);
      } on YoutubeExtractException catch (e) {
        lastError = e;
        final learnedVisitor =
            freshVisitor != null && freshVisitor != sentVisitor;
        if (attempt == 0 && learnedVisitor) continue;
        if (e.kind == YoutubeErrorKind.botCheck) {
          // Stored visitorData went stale: forget it so the next
          // profile (or next import) bootstraps a fresh one.
          _forgetVisitor();
        }
        rethrow;
      }
    }
    throw lastError ??
        const YoutubeExtractException(
            YoutubeErrorKind.badResponse, 'YouTube sent no answer.');
  }

  Future<Map<String, Object?>> _playerRequest(
    YoutubeClientProfile profile,
    String videoId, {
    YoutubeCancelToken? cancelToken,
  }) async {
    final client = _clientFactory();
    try {
      final request = await client
          .postUrl(Uri.parse(playerEndpoint))
          .timeout(const Duration(seconds: 20));
      cancelToken?.addListener(request.abort);
      request.headers
        ..set(HttpHeaders.contentTypeHeader, 'application/json')
        ..set(HttpHeaders.userAgentHeader, profile.userAgent)
        ..set('X-YouTube-Client-Name', '${profile.clientId}')
        ..set('X-YouTube-Client-Version', profile.clientVersion)
        ..set('Origin', 'https://www.youtube.com');
      if (_visitorData != null) {
        request.headers.set('X-Goog-Visitor-Id', _visitorData!);
      }
      request.write(jsonEncode({
        'context': {
          'client': profile.clientContext(visitorData: _visitorData),
        },
        'videoId': videoId,
        'playbackContext': {
          'contentPlaybackContext': {
            'html5Preference': 'HTML5_PREF_WANTS',
          },
        },
        'racyCheckOk': true,
        'contentCheckOk': true,
      }));
      final response =
          await request.close().timeout(const Duration(seconds: 20));
      final bytes = await _readCapped(response, 4 * 1024 * 1024,
          cancelToken: cancelToken);
      if (response.statusCode != HttpStatus.ok) {
        throw YoutubeExtractException(
          YoutubeErrorKind.network,
          'YouTube answered HTTP ${response.statusCode} for the '
          '${profile.clientName} client.',
        );
      }
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! Map) {
        throw const YoutubeExtractException(
            YoutubeErrorKind.badResponse,
            'YouTube sent an answer BTmus could not read.');
      }
      return Map<String, Object?>.from(decoded);
    } on YoutubeExtractException {
      rethrow;
    } on YoutubeCancelledException {
      rethrow;
    } on TimeoutException {
      throw const YoutubeExtractException(YoutubeErrorKind.network,
          'YouTube did not answer in time. Check the connection.');
    } on SocketException catch (e) {
      if (cancelToken?.isCancelled ?? false) {
        throw const YoutubeCancelledException();
      }
      throw YoutubeExtractException(YoutubeErrorKind.network,
          'Could not reach YouTube: ${e.message}');
    } on HttpException catch (e) {
      if (cancelToken?.isCancelled ?? false) {
        throw const YoutubeCancelledException();
      }
      throw YoutubeExtractException(YoutubeErrorKind.network,
          'Could not reach YouTube: ${e.message}');
    } on FormatException {
      throw const YoutubeExtractException(YoutubeErrorKind.badResponse,
          'YouTube sent an answer BTmus could not read.');
    } finally {
      client.close(force: true);
    }
  }

  Future<List<int>> _readCapped(
    HttpClientResponse response,
    int maxBytes, {
    YoutubeCancelToken? cancelToken,
  }) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk
        in response.timeout(const Duration(seconds: 30))) {
      cancelToken?.throwIfCancelled();
      builder.add(chunk);
      if (builder.length > maxBytes) {
        throw const YoutubeExtractException(
            YoutubeErrorKind.badResponse,
            'YouTube sent an unexpectedly large answer.');
      }
    }
    return builder.toBytes();
  }

  /// Range validation before committing to a stream: ask for bytes
  /// past 1 MB (or the whole declared length when the song itself
  /// is smaller) under the extracting client's user agent. A 403,
  /// a short answer, or a total that contradicts the declared
  /// length means this profile's URL is broken — fall through to
  /// the next profile instead of downloading a dead file.
  Future<void> validateStream(
    YoutubeStream stream,
    YoutubeClientProfile profile, {
    YoutubeCancelToken? cancelToken,
  }) async {
    final declared = stream.contentLength;
    final probeStart =
        (declared != null && declared > oneMegabyte) ? oneMegabyte : 0;
    final probeEnd = probeStart + 64 * 1024 - 1;
    final client = _clientFactory();
    try {
      await SafeUrl.resolveAndValidate(stream.url);
      final request = await client
          .getUrl(stream.url)
          .timeout(const Duration(seconds: 20));
      cancelToken?.addListener(request.abort);
      request.headers
        ..set(HttpHeaders.userAgentHeader, profile.userAgent)
        ..set(HttpHeaders.rangeHeader, 'bytes=$probeStart-$probeEnd');
      final response =
          await request.close().timeout(const Duration(seconds: 20));
      if (response.statusCode == HttpStatus.forbidden ||
          response.statusCode == HttpStatus.unauthorized) {
        await _discard(response);
        throw YoutubeExtractException(
          YoutubeErrorKind.streamRefused,
          'YouTube refused the audio stream (HTTP '
          '${response.statusCode}) for the ${profile.clientName} '
          'client.',
        );
      }
      if (response.statusCode == HttpStatus.partialContent) {
        final range =
            response.headers.value(HttpHeaders.contentRangeHeader) ?? '';
        final total = int.tryParse(range.split('/').last.trim());
        await _discard(response);
        if (total != null && declared != null && total != declared) {
          throw YoutubeExtractException(
            YoutubeErrorKind.streamRefused,
            'The audio stream size changed ($total bytes, expected '
            '$declared) — not trusting this route.',
          );
        }
        if (probeStart > 0 && total != null && total <= oneMegabyte) {
          throw const YoutubeExtractException(
            YoutubeErrorKind.streamRefused,
            'The audio stream ends before 1 MB — not trusting '
            'this route.',
          );
        }
        return;
      }
      if (response.statusCode == HttpStatus.ok) {
        // Range ignored: only trust it when the declared length
        // itself proves the file continues past 1 MB (or matches
        // the stream's declared length for a small song).
        final length = response.contentLength;
        await _discard(response);
        if (length > oneMegabyte ||
            (declared != null && length == declared && length > 0)) {
          return;
        }
        throw const YoutubeExtractException(
          YoutubeErrorKind.streamRefused,
          'The audio stream would not prove its full size — not '
          'trusting this route.',
        );
      }
      await _discard(response);
      throw YoutubeExtractException(
        YoutubeErrorKind.streamRefused,
        'YouTube answered HTTP ${response.statusCode} for the '
        'audio stream.',
      );
    } on YoutubeExtractException {
      rethrow;
    } on SafeUrlException catch (e) {
      throw YoutubeExtractException(
          YoutubeErrorKind.streamRefused, e.message);
    } on TimeoutException {
      throw const YoutubeExtractException(YoutubeErrorKind.network,
          'The audio stream did not answer in time.');
    } on SocketException catch (e) {
      if (cancelToken?.isCancelled ?? false) {
        throw const YoutubeCancelledException();
      }
      throw YoutubeExtractException(YoutubeErrorKind.network,
          'Could not reach the audio stream: ${e.message}');
    } on HttpException catch (e) {
      if (cancelToken?.isCancelled ?? false) {
        throw const YoutubeCancelledException();
      }
      throw YoutubeExtractException(YoutubeErrorKind.network,
          'Could not reach the audio stream: ${e.message}');
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _discard(HttpClientResponse response) async {
    try {
      await response.drain<void>().timeout(const Duration(seconds: 5));
    } catch (_) {
      // Discarding a probe body; the client is force-closed anyway.
    }
  }

  /// Downloads [stream] to [out] in Range chunks under the
  /// extracting profile's user agent. Chunked ranges also avoid
  /// YouTube pacing single huge requests. Returns bytes written.
  Future<int> downloadStream(
    YoutubeStream stream,
    YoutubeClientProfile profile,
    File out, {
    void Function(int received, int? total)? onProgress,
    YoutubeCancelToken? cancelToken,
  }) async {
    try {
      await SafeUrl.resolveAndValidate(stream.url);
    } on SafeUrlException catch (e) {
      throw YoutubeExtractException(
          YoutubeErrorKind.streamRefused, e.message);
    }
    final total = stream.contentLength;
    if (total != null && total > _maxDownloadBytes) {
      throw const YoutubeExtractException(
        YoutubeErrorKind.streamRefused,
        'That audio is larger than 512 MB — BTmus will not '
        'download it as a song.',
      );
    }
    final sink = out.openWrite();
    var received = 0;
    try {
      if (total == null || total <= 0) {
        received = await _downloadWhole(stream.url, profile, sink,
            onProgress: onProgress, cancelToken: cancelToken);
      } else {
        while (received < total) {
          cancelToken?.throwIfCancelled();
          final end = (received + _chunkBytes - 1).clamp(0, total - 1);
          final written = await _downloadRange(
            stream.url,
            profile,
            sink,
            start: received,
            end: end,
            isFirstChunk: received == 0,
            onChunkProgress: (n) =>
                onProgress?.call(received + n, total),
            cancelToken: cancelToken,
          );
          if (written <= 0) {
            throw const YoutubeExtractException(
              YoutubeErrorKind.streamRefused,
              'The audio stream stopped early — not keeping a '
              'half song.',
            );
          }
          received += written;
          onProgress?.call(received, total);
          // A 200 answer to the first range request means the
          // server sent the whole file; _downloadRange wrote it.
          if (received > total) break;
        }
        if (received != total) {
          throw YoutubeExtractException(
            YoutubeErrorKind.streamRefused,
            'Downloaded $received of $total bytes — not keeping a '
            'half song.',
          );
        }
      }
    } finally {
      await sink.close();
    }
    return received;
  }

  Future<int> _downloadRange(
    Uri url,
    YoutubeClientProfile profile,
    IOSink sink, {
    required int start,
    required int end,
    required bool isFirstChunk,
    void Function(int written)? onChunkProgress,
    YoutubeCancelToken? cancelToken,
  }) async {
    final client = _clientFactory();
    try {
      final request =
          await client.getUrl(url).timeout(const Duration(seconds: 20));
      cancelToken?.addListener(request.abort);
      request.headers
        ..set(HttpHeaders.userAgentHeader, profile.userAgent)
        ..set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
      final response =
          await request.close().timeout(const Duration(seconds: 20));
      if (response.statusCode == HttpStatus.ok && !isFirstChunk) {
        await _discard(response);
        throw const YoutubeExtractException(
          YoutubeErrorKind.streamRefused,
          'The audio stream ignored a range request mid-download.',
        );
      }
      if (response.statusCode != HttpStatus.partialContent &&
          response.statusCode != HttpStatus.ok) {
        await _discard(response);
        throw YoutubeExtractException(
          YoutubeErrorKind.streamRefused,
          'YouTube answered HTTP ${response.statusCode} while '
          'downloading the audio.',
        );
      }
      var written = 0;
      var sinceFlush = 0;
      await for (final chunk
          in response.timeout(const Duration(seconds: 30))) {
        cancelToken?.throwIfCancelled();
        sink.add(chunk);
        written += chunk.length;
        // Backpressure (item 12): never queue a whole song in the
        // sink; flush to disk every ~1 MB.
        sinceFlush += chunk.length;
        if (sinceFlush >= 1024 * 1024) {
          sinceFlush = 0;
          await sink.flush();
        }
        onChunkProgress?.call(written);
      }
      await sink.flush();
      return written;
    } on YoutubeExtractException {
      rethrow;
    } on TimeoutException {
      throw const YoutubeExtractException(YoutubeErrorKind.network,
          'The download stalled. Check the connection and retry.');
    } on SocketException catch (e) {
      if (cancelToken?.isCancelled ?? false) {
        throw const YoutubeCancelledException();
      }
      throw YoutubeExtractException(YoutubeErrorKind.network,
          'Download interrupted: ${e.message}');
    } on HttpException catch (e) {
      if (cancelToken?.isCancelled ?? false) {
        throw const YoutubeCancelledException();
      }
      throw YoutubeExtractException(YoutubeErrorKind.network,
          'Download interrupted: ${e.message}');
    } finally {
      client.close(force: true);
    }
  }

  Future<int> _downloadWhole(
    Uri url,
    YoutubeClientProfile profile,
    IOSink sink, {
    void Function(int received, int? total)? onProgress,
    YoutubeCancelToken? cancelToken,
  }) async {
    try {
      SafeUrl.validate(url);
    } on SafeUrlException catch (e) {
      throw YoutubeExtractException(
          YoutubeErrorKind.streamRefused, e.message);
    }
    final client = _clientFactory();
    try {
      final request =
          await client.getUrl(url).timeout(const Duration(seconds: 20));
      cancelToken?.addListener(request.abort);
      request.headers.set(HttpHeaders.userAgentHeader, profile.userAgent);
      final response =
          await request.close().timeout(const Duration(seconds: 20));
      if (response.statusCode != HttpStatus.ok) {
        await _discard(response);
        throw YoutubeExtractException(
          YoutubeErrorKind.streamRefused,
          'YouTube answered HTTP ${response.statusCode} while '
          'downloading the audio.',
        );
      }
      final total =
          response.contentLength > 0 ? response.contentLength : null;
      var received = 0;
      var sinceFlush = 0;
      await for (final chunk
          in response.timeout(const Duration(seconds: 30))) {
        cancelToken?.throwIfCancelled();
        received += chunk.length;
        if (received > _maxDownloadBytes) {
          throw const YoutubeExtractException(
            YoutubeErrorKind.streamRefused,
            'That audio is larger than 512 MB — BTmus will not '
            'download it as a song.',
          );
        }
        sink.add(chunk);
        sinceFlush += chunk.length;
        if (sinceFlush >= 1024 * 1024) {
          sinceFlush = 0;
          await sink.flush();
        }
        onProgress?.call(received, total);
      }
      await sink.flush();
      return received;
    } on YoutubeExtractException {
      rethrow;
    } on TimeoutException {
      throw const YoutubeExtractException(YoutubeErrorKind.network,
          'The download stalled. Check the connection and retry.');
    } on SocketException catch (e) {
      if (cancelToken?.isCancelled ?? false) {
        throw const YoutubeCancelledException();
      }
      throw YoutubeExtractException(YoutubeErrorKind.network,
          'Download interrupted: ${e.message}');
    } on HttpException catch (e) {
      if (cancelToken?.isCancelled ?? false) {
        throw const YoutubeCancelledException();
      }
      throw YoutubeExtractException(YoutubeErrorKind.network,
          'Download interrupted: ${e.message}');
    } finally {
      client.close(force: true);
    }
  }

  /// HLS fallback: master -> audio playlist -> init + segments
  /// concatenated into one fragmented m4a. Used only when no
  /// profile gave a usable direct stream.
  Future<int> downloadHlsAudio(
    YoutubeVideoInfo info,
    File out, {
    void Function(int received, int? total)? onProgress,
    YoutubeCancelToken? cancelToken,
  }) async {
    final manifestUrl = info.hlsManifestUrl;
    if (manifestUrl == null) {
      throw const YoutubeExtractException(
          YoutubeErrorKind.noAudioStream,
          'YouTube offered no audio stream for that video.');
    }
    final master = await _fetchText(manifestUrl, info.profile,
        cancelToken: cancelToken);
    final choice = parseHlsMaster(master, manifestUrl);
    if (choice == null) {
      throw const YoutubeExtractException(
          YoutubeErrorKind.noAudioStream,
          'The HLS manifest carried no m4a audio BTmus can keep.');
    }
    final playlist = await _fetchText(choice.playlistUrl, info.profile,
        cancelToken: cancelToken);
    final segments = parseHlsMediaPlaylist(playlist, choice.playlistUrl);
    if (segments.isEmpty || segments.length > 10000) {
      throw const YoutubeExtractException(
          YoutubeErrorKind.noAudioStream,
          'The HLS audio playlist was empty or implausibly large.');
    }
    final sink = out.openWrite();
    var received = 0;
    try {
      for (var i = 0; i < segments.length; i++) {
        cancelToken?.throwIfCancelled();
        received += await _downloadWhole(segments[i], info.profile, sink,
            cancelToken: cancelToken);
        if (received > _maxDownloadBytes) {
          throw const YoutubeExtractException(
            YoutubeErrorKind.streamRefused,
            'That audio is larger than 512 MB — BTmus will not '
            'download it as a song.',
          );
        }
        // Segment-count progress: byte total is unknown up front.
        onProgress?.call(i + 1, segments.length);
      }
    } finally {
      await sink.close();
    }
    return received;
  }

  Future<String> _fetchText(
    Uri url,
    YoutubeClientProfile profile, {
    YoutubeCancelToken? cancelToken,
  }) async {
    await SafeUrl.resolveAndValidate(url);
    final client = _clientFactory();
    try {
      final request =
          await client.getUrl(url).timeout(const Duration(seconds: 20));
      cancelToken?.addListener(request.abort);
      request.headers.set(HttpHeaders.userAgentHeader, profile.userAgent);
      final response =
          await request.close().timeout(const Duration(seconds: 20));
      if (response.statusCode != HttpStatus.ok) {
        await _discard(response);
        throw YoutubeExtractException(
          YoutubeErrorKind.streamRefused,
          'YouTube answered HTTP ${response.statusCode} for the '
          'HLS manifest.',
        );
      }
      final bytes = await _readCapped(response, 2 * 1024 * 1024,
          cancelToken: cancelToken);
      return utf8.decode(bytes, allowMalformed: true);
    } on YoutubeExtractException {
      rethrow;
    } on SafeUrlException catch (e) {
      throw YoutubeExtractException(
          YoutubeErrorKind.streamRefused, e.message);
    } on TimeoutException {
      throw const YoutubeExtractException(YoutubeErrorKind.network,
          'The HLS manifest did not answer in time.');
    } on SocketException catch (e) {
      if (cancelToken?.isCancelled ?? false) {
        throw const YoutubeCancelledException();
      }
      throw YoutubeExtractException(YoutubeErrorKind.network,
          'Could not reach the HLS manifest: ${e.message}');
    } on HttpException catch (e) {
      if (cancelToken?.isCancelled ?? false) {
        throw const YoutubeCancelledException();
      }
      throw YoutubeExtractException(YoutubeErrorKind.network,
          'Could not reach the HLS manifest: ${e.message}');
    } finally {
      client.close(force: true);
    }
  }
}
