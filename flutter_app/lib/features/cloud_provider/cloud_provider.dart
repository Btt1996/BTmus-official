// Cloud providers (4.3 item 10, Ahmed 2026-12-27): a generic way for
// BTmus to send a song to a heavy service Ahmed runs on HIS cloud and
// receive the resulting parts back. Demucs stem separation is only the
// example Ahmed gave — nothing Demucs-specific is bundled in the app,
// and no service is deployed by BTmus. Ahmed deploys a small wrapper
// later and pastes its link here. Protocol: docs/CLOUD_PROVIDER_PROTOCOL.md
//
// Sources (Ahmed): any library song, a local file, or a pasted link.
// Link jobs go to the provider as JSON when its manifest declares link
// support; otherwise BTmus fetches the link itself first (direct audio
// link, or a YouTube link through the built-in on-device extractor,
// item 5) and uploads the file.
//
// Jobs are persistent (secure storage seam, same as Connect secrets):
// state survives app restart and polling/downloads resume on reopen.
// Honest background limit: BTmus has no background URLSession transfer
// infra, so iOS may pause transfers while the app is suspended. The
// job is never shown as "working" while suspended — it resumes, with
// its real stage and progress, when the app returns. Provider tokens
// live in secure storage only: never plain prefs, never in backup.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../../app/perf/resource_mode.dart';
import '../../data/models/track.dart';
import '../../data/repositories/library_repository.dart';
import '../connect/connect_identity.dart';
import '../connect/connect_store.dart';
import '../import_center/youtube/youtube_client_profiles.dart';
import '../import_center/youtube/youtube_extractor.dart';
import '../import_center/youtube/youtube_url.dart';

/// Well-known capabilities. The list is extensible: a manifest may
/// declare any capability string; these two get friendly labels.
abstract final class CloudCapability {
  static const String stems = 'stems';
  static const String generic = 'generic';
  static const String link = 'link';

  static String label(String capability) => switch (capability) {
        stems => 'Stems / parts',
        generic => 'Generic files',
        link => 'Accepts links',
        _ => capability,
      };

  /// Capabilities Ahmed can pick for a job (link is a transport
  /// ability, not a job capability).
  static const List<String> jobCapabilities = [stems, generic];
}

enum CloudPresence { unknown, reachable, unreachable, unauthorized }

extension CloudPresenceLabel on CloudPresence {
  String get label => switch (this) {
        CloudPresence.unknown => 'Not checked yet',
        CloudPresence.reachable => 'Reachable',
        CloudPresence.unreachable => 'Unreachable',
        CloudPresence.unauthorized => 'Token refused',
      };
}

class CloudProviderException implements Exception {
  const CloudProviderException(this.message);
  final String message;
  @override
  String toString() => message;
}

class CloudCancelToken {
  bool _cancelled = false;
  final List<void Function()> _listeners = [];
  bool get isCancelled => _cancelled;
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final l in List.of(_listeners)) {
      l();
    }
    _listeners.clear();
  }

  void onCancel(void Function() listener) {
    if (_cancelled) {
      listener();
    } else {
      _listeners.add(listener);
    }
  }

  void throwIfCancelled() {
    if (_cancelled) {
      throw const CloudProviderException('Cancelled.');
    }
  }
}

/// Normalises what Ahmed pasted as a provider link: adds https:// to
/// a bare host, strips trailing slash. A path is kept (a provider may
/// live under https://host/btmus-cloud). Returns null when unusable.
String? normalizeCloudBaseUrl(String raw) {
  var s = raw.trim();
  if (s.isEmpty) return null;
  if (!s.contains('://')) s = 'https://$s';
  final uri = Uri.tryParse(s);
  if (uri == null || uri.host.isEmpty) return null;
  if (uri.scheme != 'http' && uri.scheme != 'https') return null;
  var path = uri.path;
  while (path.endsWith('/')) {
    path = path.substring(0, path.length - 1);
  }
  final port = uri.hasPort ? ':${uri.port}' : '';
  return '${uri.scheme}://${uri.host}$port$path';
}

bool cloudBaseIsPlainHttp(String baseUrl) =>
    baseUrl.toLowerCase().startsWith('http://');

class CloudManifest {
  const CloudManifest({
    required this.id,
    required this.name,
    required this.capabilities,
    required this.version,
    required this.auth,
    required this.supportsLink,
  });

  final String id;
  final String name;
  final List<String> capabilities;
  final String version;

  /// 'none' or 'bearer'.
  final String auth;
  final bool supportsLink;
}

/// Parses GET {base}/btmus/cloud-provider.json. Null when the body is
/// not a manifest (the provider may still work with manual settings).
CloudManifest? parseCloudManifest(String body) {
  try {
    final data = jsonDecode(body);
    if (data is! Map) return null;
    final caps = <String>[
      if (data['capabilities'] is List)
        for (final c in data['capabilities'] as List)
          if (c is String && c.trim().isNotEmpty) c.trim(),
    ];
    final name = data['name'] is String ? (data['name'] as String).trim() : '';
    if (name.isEmpty && caps.isEmpty && data['id'] == null) return null;
    return CloudManifest(
      id: data['id'] is String ? data['id'] as String : '',
      name: name,
      capabilities: caps,
      version: data['version']?.toString() ?? '',
      auth: data['auth'] == 'bearer' ? 'bearer' : 'none',
      supportsLink: data['supportsLink'] == true ||
          caps.contains(CloudCapability.link),
    );
  } catch (_) {
    return null;
  }
}

class CloudProviderEntry {
  CloudProviderEntry({
    required this.id,
    required this.baseUrl,
    required this.name,
    this.token,
    List<String>? capabilities,
    this.auth = 'none',
    this.version = '',
    this.supportsLink = false,
    this.presence = CloudPresence.unknown,
    this.lastSeenMs,
  }) : capabilities = capabilities ?? [CloudCapability.stems];

  final String id;
  final String baseUrl;
  String name;

  /// Bearer token, secure storage only. Never shown back in full.
  String? token;
  List<String> capabilities;
  String auth;
  String version;
  bool supportsLink;
  CloudPresence presence;
  int? lastSeenMs;

  String get hostLabel => Uri.parse(baseUrl).host;
  bool get plainHttp => cloudBaseIsPlainHttp(baseUrl);

  Map<String, Object?> toJson() => {
        'id': id,
        'baseUrl': baseUrl,
        'name': name,
        'token': token,
        'capabilities': capabilities,
        'auth': auth,
        'version': version,
        'supportsLink': supportsLink,
        'lastSeenMs': lastSeenMs,
      };

  static CloudProviderEntry? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final base = raw['baseUrl'];
    if (base is! String || base.isEmpty) return null;
    return CloudProviderEntry(
      id: raw['id'] is String ? raw['id'] as String : base,
      baseUrl: base,
      name: raw['name'] is String && (raw['name'] as String).isNotEmpty
          ? raw['name'] as String
          : Uri.parse(base).host,
      token: raw['token'] is String && (raw['token'] as String).isNotEmpty
          ? raw['token'] as String
          : null,
      capabilities: [
        if (raw['capabilities'] is List)
          for (final c in raw['capabilities'] as List)
            if (c is String && c.isNotEmpty) c,
      ],
      auth: raw['auth'] == 'bearer' ? 'bearer' : 'none',
      version: raw['version']?.toString() ?? '',
      supportsLink: raw['supportsLink'] == true,
      lastSeenMs: raw['lastSeenMs'] is int ? raw['lastSeenMs'] as int : null,
    );
  }
}

class CloudPart {
  const CloudPart({
    required this.name,
    required this.url,
    this.format = '',
    this.sizeBytes,
  });

  final String name;

  /// Absolute URL (relative part urls resolved against the provider).
  final String url;
  final String format;
  final int? sizeBytes;

  Map<String, Object?> toJson() =>
      {'name': name, 'url': url, 'format': format, 'size': sizeBytes};

  static CloudPart? fromJson(Object? raw, {String? baseUrl}) {
    if (raw is! Map) return null;
    final url = raw['url'];
    if (url is! String || url.isEmpty) return null;
    final resolved = baseUrl == null
        ? url
        : Uri.parse(baseUrl).resolve(url).toString();
    final name = raw['name'] is String && (raw['name'] as String).trim().isNotEmpty
        ? (raw['name'] as String).trim()
        : p.basenameWithoutExtension(Uri.parse(resolved).path);
    return CloudPart(
      name: name,
      url: resolved,
      format: raw['format']?.toString() ?? '',
      sizeBytes: raw['size'] is int ? raw['size'] as int : null,
    );
  }
}

enum CloudRemoteState { queued, processing, ready, failed, unknown }

class CloudJobStatus {
  const CloudJobStatus({
    required this.state,
    this.progress,
    this.message = '',
    this.parts = const [],
  });

  final CloudRemoteState state;

  /// 0..100 as the provider reports it, null when it does not.
  final int? progress;
  final String message;
  final List<CloudPart> parts;
}

CloudJobStatus parseCloudJobStatus(String body, {required String baseUrl}) {
  final Object? data;
  try {
    data = jsonDecode(body);
  } on FormatException {
    // Malformed JSON is the provider answering unreadably, same as
    // a non-object body below — typed, never a raw FormatException
    // leaking to the poller's generic handler.
    throw const CloudProviderException(
        'Cloud provider answered with something unreadable.');
  }
  if (data is! Map) {
    throw const CloudProviderException(
        'Cloud provider answered with something unreadable.');
  }
  final stateRaw = '${data['state'] ?? ''}'.toLowerCase();
  final state = switch (stateRaw) {
    'queued' || 'pending' || 'waiting' => CloudRemoteState.queued,
    'processing' || 'running' || 'working' => CloudRemoteState.processing,
    'ready' || 'done' || 'complete' || 'completed' => CloudRemoteState.ready,
    'failed' || 'error' => CloudRemoteState.failed,
    _ => CloudRemoteState.unknown,
  };
  final progressRaw = data['progress'];
  return CloudJobStatus(
    state: state,
    progress: progressRaw is num
        ? progressRaw.round().clamp(0, 100)
        : null,
    message: '${data['message'] ?? data['error'] ?? ''}'.trim(),
    parts: [
      if (data['parts'] is List)
        for (final part in data['parts'] as List)
          if (CloudPart.fromJson(part, baseUrl: baseUrl) case final parsed?)
            parsed,
    ],
  );
}

/// Extracts the provider's real error text from an error body.
String cloudErrorText(int statusCode, String body) {
  try {
    final data = jsonDecode(body);
    if (data is Map) {
      final msg = '${data['error'] ?? data['message'] ?? ''}'.trim();
      if (msg.isNotEmpty) return msg;
    }
  } catch (_) {}
  final trimmed = body.trim();
  if (trimmed.isNotEmpty && trimmed.length <= 240) return trimmed;
  return 'Cloud provider answered HTTP $statusCode.';
}

enum CloudJobStage {
  queued,
  fetchingLink,
  uploading,
  processing,
  downloadingParts,
  ready,
  failed,
  cancelled,
}

extension CloudJobStageLabel on CloudJobStage {
  String get label => switch (this) {
        CloudJobStage.queued => 'Waiting',
        CloudJobStage.fetchingLink => 'Fetching the link on this phone',
        CloudJobStage.uploading => 'Sending the song to your cloud',
        CloudJobStage.processing => 'Working on your cloud',
        CloudJobStage.downloadingParts => 'Receiving the parts',
        CloudJobStage.ready => 'Parts ready in your library',
        CloudJobStage.failed => 'Failed',
        CloudJobStage.cancelled => 'Cancelled',
      };

  bool get isTerminal =>
      this == CloudJobStage.ready ||
      this == CloudJobStage.failed ||
      this == CloudJobStage.cancelled;
}

/// One overall bar from the stages: fetching 0–15, uploading 15–40,
/// cloud processing 40–75, receiving parts 75–100. [stageProgress] is
/// 0..1 inside the stage, null when the stage cannot measure itself.
double cloudOverallProgress(CloudJobStage stage, double? stageProgress) {
  final t = (stageProgress ?? 0).clamp(0.0, 1.0);
  return switch (stage) {
    CloudJobStage.queued => 0,
    CloudJobStage.fetchingLink => 0.15 * t,
    CloudJobStage.uploading => 0.15 + 0.25 * t,
    CloudJobStage.processing => 0.40 + 0.35 * t,
    CloudJobStage.downloadingParts => 0.75 + 0.25 * t,
    CloudJobStage.ready => 1,
    CloudJobStage.failed || CloudJobStage.cancelled => 0,
  };
}

enum CloudSourceKind { library, localFile, link }

/// What Ahmed chose to send: a library song, a local file, or a link.
class CloudJobSource {
  const CloudJobSource({
    required this.kind,
    required this.title,
    this.artist = '',
    this.filename = '',
    this.filePath,
    this.sourceUrl,
    this.originalTrackId,
    this.artworkPath,
    this.artworkUrl,
  });

  final CloudSourceKind kind;
  final String title;
  final String artist;
  final String filename;
  final String? filePath;
  final String? sourceUrl;
  final String? originalTrackId;
  final String? artworkPath;
  final String? artworkUrl;

  factory CloudJobSource.fromTrack(Track track) => CloudJobSource(
        kind: CloudSourceKind.library,
        title: track.title,
        artist: track.artist,
        filename: p.basename(track.localFilePath),
        filePath: track.localFilePath,
        originalTrackId: track.id,
        artworkPath: track.artworkPath,
        artworkUrl: track.artworkUrl,
      );

  factory CloudJobSource.fromLocalFile(String path) => CloudJobSource(
        kind: CloudSourceKind.localFile,
        title: p.basenameWithoutExtension(path),
        filename: p.basename(path),
        filePath: path,
      );

  factory CloudJobSource.fromLink(String url) {
    final uri = Uri.tryParse(url.trim());
    final last = uri == null || uri.pathSegments.isEmpty
        ? ''
        : uri.pathSegments.last;
    return CloudJobSource(
      kind: CloudSourceKind.link,
      title: last.isEmpty ? 'Linked song' : p.basenameWithoutExtension(last),
      filename: last,
      sourceUrl: url.trim(),
    );
  }
}

class CloudJob {
  CloudJob({
    required this.id,
    required this.providerId,
    required this.providerName,
    required this.capability,
    required this.sourceKind,
    required this.title,
    this.artist = '',
    this.filename = '',
    this.filePath,
    this.sourceUrl,
    this.originalTrackId,
    this.artworkPath,
    this.artworkUrl,
    this.remoteJobId,
    this.stage = CloudJobStage.queued,
    this.stageProgress,
    this.message = '',
    List<CloudPart>? parts,
    Map<String, String>? partTrackIds,
    required this.createdAtMs,
    required this.updatedAtMs,
  })  : parts = parts ?? [],
        partTrackIds = partTrackIds ?? {};

  final String id;
  final String providerId;
  String providerName;
  final String capability;
  final CloudSourceKind sourceKind;
  String title;
  String artist;
  String filename;

  /// Local file to upload (library/local path, or the link BTmus
  /// fetched into app storage). Null for provider-fetched link jobs.
  String? filePath;
  final String? sourceUrl;
  final String? originalTrackId;
  String? artworkPath;
  String? artworkUrl;
  String? remoteJobId;
  CloudJobStage stage;
  double? stageProgress;
  String message;
  List<CloudPart> parts;

  /// part name -> library track id, so resume/retry never re-imports.
  Map<String, String> partTrackIds;
  final int createdAtMs;
  int updatedAtMs;

  double get overallProgress =>
      cloudOverallProgress(stage, stageProgress);

  String get stageLine {
    final pct = stageProgress == null
        ? ''
        : ' ${(stageProgress! * 100).round()}%';
    final base = '${stage.label}$pct';
    return message.isEmpty ? base : '$base — $message';
  }

  Map<String, Object?> toJson() => {
        'id': id,
        'providerId': providerId,
        'providerName': providerName,
        'capability': capability,
        'sourceKind': sourceKind.name,
        'title': title,
        'artist': artist,
        'filename': filename,
        'filePath': filePath,
        'sourceUrl': sourceUrl,
        'originalTrackId': originalTrackId,
        'artworkPath': artworkPath,
        'artworkUrl': artworkUrl,
        'remoteJobId': remoteJobId,
        'stage': stage.name,
        'stageProgress': stageProgress,
        'message': message,
        'parts': [for (final part in parts) part.toJson()],
        'partTrackIds': partTrackIds,
        'createdAtMs': createdAtMs,
        'updatedAtMs': updatedAtMs,
      };

  static CloudJob? fromJson(Object? raw) {
    if (raw is! Map || raw['id'] is! String) return null;
    CloudJobStage stage = CloudJobStage.queued;
    for (final s in CloudJobStage.values) {
      if (s.name == raw['stage']) stage = s;
    }
    CloudSourceKind kind = CloudSourceKind.library;
    for (final k in CloudSourceKind.values) {
      if (k.name == raw['sourceKind']) kind = k;
    }
    return CloudJob(
      id: raw['id'] as String,
      providerId: '${raw['providerId'] ?? ''}',
      providerName: '${raw['providerName'] ?? 'Cloud provider'}',
      capability: '${raw['capability'] ?? CloudCapability.stems}',
      sourceKind: kind,
      title: '${raw['title'] ?? 'Song'}',
      artist: '${raw['artist'] ?? ''}',
      filename: '${raw['filename'] ?? ''}',
      filePath: raw['filePath'] as String?,
      sourceUrl: raw['sourceUrl'] as String?,
      originalTrackId: raw['originalTrackId'] as String?,
      artworkPath: raw['artworkPath'] as String?,
      artworkUrl: raw['artworkUrl'] as String?,
      remoteJobId: raw['remoteJobId'] as String?,
      stage: stage,
      stageProgress: (raw['stageProgress'] as num?)?.toDouble(),
      message: '${raw['message'] ?? ''}',
      parts: [
        if (raw['parts'] is List)
          for (final part in raw['parts'] as List)
            if (CloudPart.fromJson(part) case final parsed?) parsed,
      ],
      partTrackIds: {
        if (raw['partTrackIds'] is Map)
          for (final e in (raw['partTrackIds'] as Map).entries)
            '${e.key}': '${e.value}',
      },
      createdAtMs: raw['createdAtMs'] is int ? raw['createdAtMs'] as int : 0,
      updatedAtMs: raw['updatedAtMs'] is int ? raw['updatedAtMs'] as int : 0,
    );
  }
}

/// Transport seam so tests run against a fake cloud, never a live one.
abstract interface class CloudTransport {
  /// Manifest JSON body, or null when absent/unreachable. Throws
  /// [CloudProviderException] with the real reason on auth refusal.
  Future<String?> fetchManifest(CloudProviderEntry provider);

  /// POST /jobs multipart. Returns the remote job id.
  Future<String> createJobFromFile(
    CloudProviderEntry provider, {
    required File file,
    required String capability,
    required String filename,
    required String title,
    required String artist,
    void Function(double progress)? onProgress,
    CloudCancelToken? cancelToken,
  });

  /// POST /jobs JSON {sourceUrl,...} for link-capable providers.
  Future<String> createJobFromLink(
    CloudProviderEntry provider, {
    required String sourceUrl,
    required String capability,
    required String title,
    required String artist,
    CloudCancelToken? cancelToken,
  });

  Future<CloudJobStatus> fetchJob(
      CloudProviderEntry provider, String remoteJobId);

  /// Downloads one part to [dest] with byte progress.
  Future<void> downloadPart(
    CloudProviderEntry provider,
    CloudPart part,
    File dest, {
    void Function(double progress)? onProgress,
    CloudCancelToken? cancelToken,
  });

  /// Best-effort DELETE /jobs/{id}; failure is not an error.
  Future<void> cancelRemoteJob(
      CloudProviderEntry provider, String remoteJobId);
}

Map<String, String> _authHeaders(CloudProviderEntry provider) => {
      if (provider.token != null && provider.token!.isNotEmpty)
        'Authorization': 'Bearer ${provider.token}',
    };

class HttpCloudTransport implements CloudTransport {
  HttpClient _client(CloudCancelToken? cancelToken) {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    cancelToken?.onCancel(() => client.close(force: true));
    return client;
  }

  Future<({int status, String body})> _readJson(
      HttpClientResponse resp) async {
    // Manifest/status/error JSON is small; cap the read (item 12)
    // so a broken provider cannot stream unbounded bytes into RAM.
    final builder = BytesBuilder(copy: false);
    await for (final chunk in resp) {
      builder.add(chunk);
      if (builder.length > 1024 * 1024) {
        throw const CloudProviderException(
            'Cloud provider answered with too much data.');
      }
    }
    return (
      status: resp.statusCode,
      body: utf8.decode(builder.takeBytes(), allowMalformed: true)
    );
  }

  String _jobIdFrom(int status, String body) {
    if (status < 200 || status >= 300) {
      throw CloudProviderException(cloudErrorText(status, body));
    }
    try {
      final data = jsonDecode(body);
      if (data is Map) {
        final id = data['jobId'] ?? data['id'];
        if (id != null && '$id'.isNotEmpty) return '$id';
      }
    } catch (_) {}
    throw const CloudProviderException(
        'Cloud provider accepted the song but returned no job id.');
  }

  @override
  Future<String?> fetchManifest(CloudProviderEntry provider) async {
    final client = _client(null);
    try {
      final req = await client.getUrl(
          Uri.parse('${provider.baseUrl}/btmus/cloud-provider.json'));
      _authHeaders(provider).forEach(req.headers.set);
      final resp = await req.close().timeout(const Duration(seconds: 15));
      final r = await _readJson(resp);
      if (r.status == 401 || r.status == 403) {
        throw CloudProviderException(cloudErrorText(r.status, r.body));
      }
      if (r.status != 200) return null;
      return r.body;
    } on CloudProviderException {
      rethrow;
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<String> createJobFromFile(
    CloudProviderEntry provider, {
    required File file,
    required String capability,
    required String filename,
    required String title,
    required String artist,
    void Function(double progress)? onProgress,
    CloudCancelToken? cancelToken,
  }) async {
    final boundary = 'btmus-cloud-${DateTime.now().microsecondsSinceEpoch}';
    String field(String name, String value) =>
        '--$boundary\r\nContent-Disposition: form-data; '
        'name="$name"\r\n\r\n$value\r\n';
    final head = utf8.encode(
      field('capability', capability) +
          field('filename', filename) +
          field('title', title) +
          field('artist', artist) +
          '--$boundary\r\nContent-Disposition: form-data; name="file"; '
              'filename="${filename.replaceAll('"', '')}"\r\n'
              'Content-Type: application/octet-stream\r\n\r\n',
    );
    final tail = utf8.encode('\r\n--$boundary--\r\n');
    final fileLength = await file.length();
    final total = head.length + fileLength + tail.length;
    final client = _client(cancelToken);
    try {
      final req =
          await client.postUrl(Uri.parse('${provider.baseUrl}/jobs'));
      _authHeaders(provider).forEach(req.headers.set);
      req.headers.set('Content-Type', 'multipart/form-data; boundary=$boundary');
      req.headers.contentLength = total;
      var sent = 0;
      void report(int n) {
        sent += n;
        onProgress?.call(total <= 0 ? 0 : (sent / total).clamp(0.0, 1.0));
      }

      req.add(head);
      report(head.length);
      var sinceFlush = 0;
      await for (final chunk in file.openRead()) {
        cancelToken?.throwIfCancelled();
        req.add(chunk);
        report(chunk.length);
        // Backpressure (item 12): disk reads outrun the network;
        // without flushing, HttpClientRequest queues the whole
        // song in RAM. Flush every ~1 MB.
        sinceFlush += chunk.length;
        if (sinceFlush >= 1024 * 1024) {
          sinceFlush = 0;
          await req.flush();
        }
      }
      req.add(tail);
      report(tail.length);
      final resp = await req.close().timeout(const Duration(minutes: 10));
      final r = await _readJson(resp);
      return _jobIdFrom(r.status, r.body);
    } on CloudProviderException {
      rethrow;
    } catch (e) {
      if (cancelToken?.isCancelled ?? false) {
        throw const CloudProviderException('Cancelled.');
      }
      throw CloudProviderException(
          'Could not send the song to ${provider.name}. ($e)');
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<String> createJobFromLink(
    CloudProviderEntry provider, {
    required String sourceUrl,
    required String capability,
    required String title,
    required String artist,
    CloudCancelToken? cancelToken,
  }) async {
    final client = _client(cancelToken);
    try {
      final req =
          await client.postUrl(Uri.parse('${provider.baseUrl}/jobs'));
      _authHeaders(provider).forEach(req.headers.set);
      req.headers.contentType = ContentType.json;
      req.add(utf8.encode(jsonEncode({
        'sourceUrl': sourceUrl,
        'capability': capability,
        'title': title,
        'artist': artist,
      })));
      final resp = await req.close().timeout(const Duration(seconds: 60));
      final r = await _readJson(resp);
      return _jobIdFrom(r.status, r.body);
    } on CloudProviderException {
      rethrow;
    } catch (e) {
      if (cancelToken?.isCancelled ?? false) {
        throw const CloudProviderException('Cancelled.');
      }
      throw CloudProviderException(
          'Could not send the link to ${provider.name}. ($e)');
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<CloudJobStatus> fetchJob(
      CloudProviderEntry provider, String remoteJobId) async {
    final client = _client(null);
    try {
      final req = await client
          .getUrl(Uri.parse('${provider.baseUrl}/jobs/$remoteJobId'));
      _authHeaders(provider).forEach(req.headers.set);
      final resp = await req.close().timeout(const Duration(seconds: 30));
      final r = await _readJson(resp);
      if (r.status < 200 || r.status >= 300) {
        throw CloudProviderException(cloudErrorText(r.status, r.body));
      }
      return parseCloudJobStatus(r.body, baseUrl: provider.baseUrl);
    } on CloudProviderException {
      rethrow;
    } catch (e) {
      throw CloudProviderException(
          'Lost contact with ${provider.name} while checking the job. ($e)');
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<void> downloadPart(
    CloudProviderEntry provider,
    CloudPart part,
    File dest, {
    void Function(double progress)? onProgress,
    CloudCancelToken? cancelToken,
  }) async {
    final client = _client(cancelToken);
    IOSink? sink;
    try {
      final req = await client.getUrl(Uri.parse(part.url));
      // Only send the token to the provider's own host.
      if (Uri.parse(part.url).host == Uri.parse(provider.baseUrl).host) {
        _authHeaders(provider).forEach(req.headers.set);
      }
      final resp = await req.close().timeout(const Duration(minutes: 10));
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        final r = await _readJson(resp);
        throw CloudProviderException(cloudErrorText(r.status, r.body));
      }
      final total = resp.contentLength > 0
          ? resp.contentLength
          : (part.sizeBytes ?? 0);
      await dest.parent.create(recursive: true);
      sink = dest.openWrite();
      var received = 0;
      var sinceFlush = 0;
      await for (final chunk in resp) {
        cancelToken?.throwIfCancelled();
        sink.add(chunk);
        received += chunk.length;
        sinceFlush += chunk.length;
        if (sinceFlush >= 512 * 1024) {
          sinceFlush = 0;
          await sink.flush();
        }
        if (total > 0) {
          onProgress?.call((received / total).clamp(0.0, 1.0));
        }
      }
      await sink.flush();
      await sink.close();
      sink = null;
      if (received == 0) {
        throw CloudProviderException(
            'Part "${part.name}" arrived empty from ${provider.name}.');
      }
    } on CloudProviderException {
      rethrow;
    } catch (e) {
      if (cancelToken?.isCancelled ?? false) {
        throw const CloudProviderException('Cancelled.');
      }
      throw CloudProviderException(
          'Could not receive part "${part.name}". ($e)');
    } finally {
      await sink?.close();
      client.close(force: true);
    }
  }

  @override
  Future<void> cancelRemoteJob(
      CloudProviderEntry provider, String remoteJobId) async {
    final client = _client(null);
    try {
      final req = await client
          .deleteUrl(Uri.parse('${provider.baseUrl}/jobs/$remoteJobId'));
      _authHeaders(provider).forEach(req.headers.set);
      final resp = await req.close().timeout(const Duration(seconds: 10));
      await resp.drain<void>();
    } catch (_) {
      // Best effort only; local cancellation already happened.
    } finally {
      client.close(force: true);
    }
  }
}

const String cloudProvidersStoreKey = 'cloud_providers_v1';
const String cloudJobsStoreKey = 'cloud_jobs_v1';

/// Imports one downloaded part file into the library. Injectable so
/// tests never touch the real library database.
typedef CloudPartImporter = Future<Track> Function(
    File file, CloudJob job, CloudPart part);

class CloudProviderService extends ChangeNotifier {
  CloudProviderService({
    ConnectKeyValueStore? store,
    CloudTransport? transport,
    LibraryRepository? library,
    CloudPartImporter? partImporter,
    Future<Directory> Function()? workDir,
    Duration pollBase = const Duration(seconds: 3),
  })  : _store = store ?? SecureConnectStore(),
        _transport = transport ?? HttpCloudTransport(),
        _library = library,
        _partImporter = partImporter,
        _workDir = workDir ?? getApplicationSupportDirectory,
        _pollBase = pollBase;

  final ConnectKeyValueStore _store;
  final CloudTransport _transport;
  final LibraryRepository? _library;
  final CloudPartImporter? _partImporter;
  final Future<Directory> Function() _workDir;
  final Duration _pollBase;

  List<CloudProviderEntry> _providers = const [];
  List<CloudJob> _jobs = const [];
  bool _loaded = false;
  bool _disposed = false;
  bool _engineRunning = false;
  final Map<String, CloudCancelToken> _cancelTokens = {};

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  /// The provider wiring calls this on dispose (ref.onDispose). The
  /// service owns no timers/sockets, but its engine loop and cancel
  /// tokens must stop: a rebuilt provider resumes the same jobs, and
  /// two engines polling one job would double-send/double-import.
  @override
  void dispose() {
    _disposed = true;
    for (final token in _cancelTokens.values) {
      token.cancel();
    }
    _cancelTokens.clear();
    super.dispose();
  }

  List<CloudProviderEntry> get providers => List.unmodifiable(_providers);
  List<CloudJob> get jobs => List.unmodifiable(_jobs);
  bool get loaded => _loaded;

  CloudProviderEntry? providerById(String id) {
    for (final provider in _providers) {
      if (provider.id == id) return provider;
    }
    return null;
  }

  /// Loads providers + jobs and resumes unfinished jobs. A job that
  /// was mid-flight when the app closed keeps its stage; the engine
  /// picks it up from the last honest point (poll if the cloud has
  /// it, receive remaining parts, or re-send if it never left).
  Future<void> load({bool checkPresence = true}) async {
    try {
      final rawProviders = await _store.read(cloudProvidersStoreKey);
      if (rawProviders != null && rawProviders.isNotEmpty) {
        final list = jsonDecode(rawProviders);
        if (list is List) {
          _providers = [
            for (final e in list)
              if (CloudProviderEntry.fromJson(e) case final entry?) entry,
          ];
        }
      }
      final rawJobs = await _store.read(cloudJobsStoreKey);
      if (rawJobs != null && rawJobs.isNotEmpty) {
        final list = jsonDecode(rawJobs);
        if (list is List) {
          _jobs = [
            for (final e in list)
              if (CloudJob.fromJson(e) case final job?) job,
          ];
        }
      }
    } catch (_) {
      _providers = const [];
      _jobs = const [];
    }
    _loaded = true;
    notifyListeners();
    if (checkPresence) {
      for (final provider in List.of(_providers)) {
        unawaited(testProvider(provider));
      }
    }
    unawaited(_runEngine());
  }

  Future<void> _saveProviders() async {
    await _store.write(cloudProvidersStoreKey,
        jsonEncode([for (final e in _providers) e.toJson()]));
    notifyListeners();
  }

  Future<void> _saveJobs() async {
    await _store.write(
        cloudJobsStoreKey, jsonEncode([for (final j in _jobs) j.toJson()]));
    notifyListeners();
  }

  void _touch(CloudJob job) {
    job.updatedAtMs = DateTime.now().millisecondsSinceEpoch;
    notifyListeners();
  }

  /// Adds (or updates) a provider from Ahmed's link. Fetches the
  /// manifest when the service offers one; a missing manifest is not
  /// a refusal — manual name/capability stand. Returns problem or null.
  Future<String?> addProvider({
    required String link,
    String name = '',
    String token = '',
    String capability = CloudCapability.stems,
    CloudProviderEntry? editing,
  }) async {
    final base = normalizeCloudBaseUrl(link);
    if (base == null) {
      return 'That link does not look right. Paste the full cloud '
          'provider address, like https://your-service.example.com';
    }
    final entry = editing ??
        CloudProviderEntry(
          id: const Uuid().v4(),
          baseUrl: base,
          name: name.trim().isEmpty ? Uri.parse(base).host : name.trim(),
        );
    // Editing may move the provider to a new link.
    final effective = CloudProviderEntry(
      id: entry.id,
      baseUrl: base,
      name: name.trim().isEmpty ? entry.name : name.trim(),
      token: token.trim().isEmpty ? entry.token : token.trim(),
      capabilities: entry.capabilities,
      auth: entry.auth,
      version: entry.version,
      supportsLink: entry.supportsLink,
      presence: entry.presence,
      lastSeenMs: entry.lastSeenMs,
    );
    if (!effective.capabilities.contains(capability)) {
      effective.capabilities = [...effective.capabilities, capability];
    }
    try {
      final manifestBody = await _transport.fetchManifest(effective);
      final manifest =
          manifestBody == null ? null : parseCloudManifest(manifestBody);
      if (manifest != null) {
        if (name.trim().isEmpty && manifest.name.isNotEmpty) {
          effective.name = manifest.name;
        }
        if (manifest.capabilities.isNotEmpty) {
          effective.capabilities = manifest.capabilities;
        }
        effective.auth = manifest.auth;
        effective.version = manifest.version;
        effective.supportsLink = manifest.supportsLink;
        effective.presence = CloudPresence.reachable;
        effective.lastSeenMs = DateTime.now().millisecondsSinceEpoch;
      } else {
        effective.presence = CloudPresence.unknown;
      }
    } on CloudProviderException catch (e) {
      return e.message;
    }
    _providers = [
      for (final e in _providers)
        if (e.id != effective.id) e,
      effective,
    ];
    await _saveProviders();
    return null;
  }

  Future<CloudPresence> testProvider(CloudProviderEntry provider) async {
    CloudPresence presence;
    try {
      final body = await _transport.fetchManifest(provider);
      final manifest = body == null ? null : parseCloudManifest(body);
      if (manifest != null) {
        provider.capabilities = manifest.capabilities.isEmpty
            ? provider.capabilities
            : manifest.capabilities;
        provider.auth = manifest.auth;
        provider.version = manifest.version;
        provider.supportsLink = manifest.supportsLink;
        presence = CloudPresence.reachable;
      } else {
        // No manifest: reachable only if something answered at all is
        // unknowable from here — say so honestly.
        presence = CloudPresence.unknown;
      }
    } on CloudProviderException {
      presence = CloudPresence.unauthorized;
    } catch (_) {
      presence = CloudPresence.unreachable;
    }
    provider.presence = presence;
    if (presence == CloudPresence.reachable) {
      provider.lastSeenMs = DateTime.now().millisecondsSinceEpoch;
      await _saveProviders();
    } else {
      notifyListeners();
    }
    return presence;
  }

  Future<void> removeProvider(CloudProviderEntry provider) async {
    _providers = [for (final e in _providers) if (e.id != provider.id) e];
    await _saveProviders();
  }

  /// Queues a job. Sending the same library song to the same provider
  /// for the same capability while a job is already running returns
  /// that job instead of duplicating work on Ahmed's cloud.
  Future<CloudJob> enqueue({
    required CloudProviderEntry provider,
    required CloudJobSource source,
    String capability = CloudCapability.stems,
  }) async {
    if (source.originalTrackId != null) {
      for (final job in _jobs) {
        if (!job.stage.isTerminal &&
            job.providerId == provider.id &&
            job.capability == capability &&
            job.originalTrackId == source.originalTrackId) {
          return job;
        }
      }
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final job = CloudJob(
      id: const Uuid().v4(),
      providerId: provider.id,
      providerName: provider.name,
      capability: capability,
      sourceKind: source.kind,
      title: source.title,
      artist: source.artist,
      filename: source.filename,
      filePath: source.filePath,
      sourceUrl: source.sourceUrl,
      originalTrackId: source.originalTrackId,
      artworkPath: source.artworkPath,
      artworkUrl: source.artworkUrl,
      createdAtMs: now,
      updatedAtMs: now,
    );
    _jobs = [job, ..._jobs];
    await _saveJobs();
    unawaited(_runEngine());
    return job;
  }

  Future<void> cancelJob(CloudJob job) async {
    _cancelTokens[job.id]?.cancel();
    job.stage = CloudJobStage.cancelled;
    job.message = 'Cancelled by you. Parts already received stay.';
    _touch(job);
    await _saveJobs();
    final provider = providerById(job.providerId);
    if (provider != null && job.remoteJobId != null) {
      unawaited(_transport.cancelRemoteJob(provider, job.remoteJobId!));
    }
  }

  Future<void> retryJob(CloudJob job) async {
    if (job.stage == CloudJobStage.ready) return;
    // A remote job that failed on the cloud must be re-sent; a job
    // that failed while receiving parts keeps its remote id and
    // resumes receiving what is missing.
    if (job.parts.isEmpty) job.remoteJobId = null;
    job.stage = CloudJobStage.queued;
    job.stageProgress = null;
    job.message = '';
    _touch(job);
    await _saveJobs();
    unawaited(_runEngine());
  }

  Future<void> removeJob(CloudJob job) async {
    if (!job.stage.isTerminal) await cancelJob(job);
    _jobs = [for (final j in _jobs) if (j.id != job.id) j];
    await _saveJobs();
  }

  /// Sequential engine: one job at a time, oldest unfinished first,
  /// so progress Ahmed sees is real and his cloud is not flooded.
  Future<void> _runEngine() async {
    if (_disposed || _engineRunning || !_loaded) return;
    _engineRunning = true;
    try {
      while (true) {
        CloudJob? next;
        for (final job in _jobs.reversed) {
          if (!job.stage.isTerminal) {
            next = job;
            break;
          }
        }
        if (next == null || _disposed) break;
        await _runJob(next);
      }
    } finally {
      _engineRunning = false;
    }
  }

  Future<void> _runJob(CloudJob job) async {
    final provider = providerById(job.providerId);
    if (provider == null) {
      job.stage = CloudJobStage.failed;
      job.message = 'This cloud provider was removed from Connect.';
      _touch(job);
      await _saveJobs();
      return;
    }
    final cancelToken = CloudCancelToken();
    _cancelTokens[job.id] = cancelToken;
    try {
      if (job.remoteJobId == null) {
        await _submit(job, provider, cancelToken);
      }
      if (job.parts.isEmpty) {
        await _pollUntilReady(job, provider, cancelToken);
      }
      await _receiveParts(job, provider, cancelToken);
      cancelToken.throwIfCancelled();
      job.stage = CloudJobStage.ready;
      job.stageProgress = 1;
      job.message =
          '${job.partTrackIds.length} part(s) in your library, '
          'grouped under "${job.title} (parts)".';
      _touch(job);
      await _saveJobs();
    } on CloudProviderException catch (e) {
      // Disposed mid-job (provider rebuilt): leave the persisted
      // stage untouched so the new service resumes this job instead
      // of finding it cancelled/failed by our own teardown.
      if (_disposed) return;
      if (cancelToken.isCancelled || job.stage == CloudJobStage.cancelled) {
        job.stage = CloudJobStage.cancelled;
      } else {
        job.stage = CloudJobStage.failed;
        job.message = e.message;
      }
      _touch(job);
      await _saveJobs();
    } catch (e) {
      if (_disposed) return;
      job.stage = cancelToken.isCancelled
          ? CloudJobStage.cancelled
          : CloudJobStage.failed;
      if (job.stage == CloudJobStage.failed) job.message = '$e';
      _touch(job);
      await _saveJobs();
    } finally {
      _cancelTokens.remove(job.id);
    }
  }

  Future<void> _submit(CloudJob job, CloudProviderEntry provider,
      CloudCancelToken cancelToken) async {
    // Link source + link-capable provider: the cloud fetches it.
    if (job.sourceKind == CloudSourceKind.link &&
        job.sourceUrl != null &&
        provider.supportsLink) {
      job.stage = CloudJobStage.uploading;
      job.stageProgress = null;
      job.message = 'Sending the link to ${provider.name}';
      _touch(job);
      await _saveJobs();
      job.remoteJobId = await _transport.createJobFromLink(
        provider,
        sourceUrl: job.sourceUrl!,
        capability: job.capability,
        title: job.title,
        artist: job.artist,
        cancelToken: cancelToken,
      );
      return;
    }
    // Link source, provider cannot fetch: BTmus fetches first.
    if (job.sourceKind == CloudSourceKind.link &&
        (job.filePath == null || !await File(job.filePath!).exists())) {
      await _fetchLinkOnPhone(job, cancelToken);
    }
    final path = job.filePath;
    if (path == null || !await File(path).exists()) {
      throw const CloudProviderException(
          'The song file is missing on this phone, so there is '
          'nothing to send.');
    }
    job.stage = CloudJobStage.uploading;
    job.stageProgress = 0;
    job.message = 'Sending "${job.title}" to ${provider.name}';
    _touch(job);
    await _saveJobs();
    job.remoteJobId = await _transport.createJobFromFile(
      provider,
      file: File(path),
      capability: job.capability,
      filename: job.filename.isEmpty ? p.basename(path) : job.filename,
      title: job.title,
      artist: job.artist,
      onProgress: (progress) {
        job.stageProgress = progress;
        _touch(job);
      },
      cancelToken: cancelToken,
    );
    job.stageProgress = 1;
    _touch(job);
    await _saveJobs();
  }

  /// Fetches a pasted link on the phone: YouTube through the built-in
  /// extractor (item 5), anything else as a direct audio download.
  Future<void> _fetchLinkOnPhone(
      CloudJob job, CloudCancelToken cancelToken) async {
    final url = job.sourceUrl!;
    job.stage = CloudJobStage.fetchingLink;
    job.stageProgress = null;
    job.message = 'This provider cannot fetch links, so BTmus '
        'downloads the song first, then sends it.';
    _touch(job);
    await _saveJobs();

    final dir = Directory(p.join(
        (await _workDir()).path, 'cloud_provider_jobs', job.id));
    await dir.create(recursive: true);

    final videoId = YoutubeUrl.extractVideoId(url);
    if (videoId != null) {
      final file = File(p.join(dir.path, 'source.m4a'));
      final info = await _downloadYoutubeAudio(
          videoId, file, job, cancelToken);
      job.title = info.title;
      job.artist = info.artist;
      job.filename = '${info.title}.m4a';
      job.artworkUrl = info.thumbnailUrl?.toString() ?? job.artworkUrl;
      job.filePath = file.path;
    } else {
      final uri = Uri.tryParse(url);
      if (uri == null ||
          (uri.scheme != 'http' && uri.scheme != 'https')) {
        throw const CloudProviderException(
            'That link is not an http(s) audio link or a YouTube link.');
      }
      final ext = p.extension(uri.path).toLowerCase();
      final file = File(p.join(
          dir.path, 'source${ext.isEmpty ? '.mp3' : ext}'));
      await _downloadDirect(uri, file, job, cancelToken);
      job.filePath = file.path;
      if (job.filename.isEmpty) job.filename = p.basename(uri.path);
    }
    job.stageProgress = 1;
    _touch(job);
    await _saveJobs();
  }

  Future<({String title, String artist, Uri? thumbnailUrl})>
      _downloadYoutubeAudio(String videoId, File file, CloudJob job,
          CloudCancelToken cancelToken) async {
    final prefs = await SharedPreferences.getInstance();
    final profiles = YoutubeClientProfiles.resolve(
      settingsRaw: prefs.getString(YoutubeClientProfiles.settingsPrefsKey),
      modRaw: prefs.getString(YoutubeClientProfiles.modPrefsKey),
    );
    final extractor = YoutubeExtractor(
      visitorData: prefs.getString(YoutubeClientProfiles.visitorDataPrefsKey),
      onVisitorData: (value) {
        unawaited(value == null
            ? prefs.remove(YoutubeClientProfiles.visitorDataPrefsKey)
            : prefs.setString(
                YoutubeClientProfiles.visitorDataPrefsKey, value));
      },
    );
    final ytCancel = YoutubeCancelToken();
    cancelToken.onCancel(ytCancel.cancel);
    final failures = <String>[];
    for (final profile in profiles) {
      cancelToken.throwIfCancelled();
      try {
        final info = await extractor.extractWithProfile(profile, videoId,
            cancelToken: ytCancel);
        final stream = selectBestAudio(info.streams);
        if (stream == null) {
          failures.add('${profile.clientName}: no playable audio stream.');
          continue;
        }
        await extractor.validateStream(stream, profile,
            cancelToken: ytCancel);
        await extractor.downloadStream(stream, profile, file,
            cancelToken: ytCancel,
            onProgress: (received, total) {
              job.stageProgress =
                  total == null || total <= 0 ? null : received / total;
              _touch(job);
            });
        final split = splitTitleArtist(info.title, info.author);
        return (
          title: split.title,
          artist: split.artist,
          thumbnailUrl: info.thumbnailUrl,
        );
      } on YoutubeCancelledException {
        throw const CloudProviderException('Cancelled.');
      } on YoutubeExtractException catch (e) {
        failures.add('${profile.clientName}: ${e.message}');
      }
    }
    throw CloudProviderException(
        'Could not fetch that YouTube link on this phone.\n'
        '${failures.join('\n')}');
  }

  Future<void> _downloadDirect(Uri uri, File file, CloudJob job,
      CloudCancelToken cancelToken) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    cancelToken.onCancel(() => client.close(force: true));
    IOSink? sink;
    try {
      final req = await client.getUrl(uri);
      final resp = await req.close().timeout(const Duration(minutes: 10));
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        throw CloudProviderException(
            'The link answered HTTP ${resp.statusCode}.');
      }
      final total = resp.contentLength;
      sink = file.openWrite();
      var received = 0;
      var sinceFlush = 0;
      await for (final chunk in resp) {
        cancelToken.throwIfCancelled();
        sink.add(chunk);
        received += chunk.length;
        sinceFlush += chunk.length;
        if (sinceFlush >= 512 * 1024) {
          sinceFlush = 0;
          await sink.flush();
        }
        job.stageProgress = total > 0 ? received / total : null;
        _touch(job);
      }
      await sink.flush();
      await sink.close();
      sink = null;
      if (received == 0) {
        throw const CloudProviderException('That link gave an empty file.');
      }
    } on CloudProviderException {
      rethrow;
    } catch (e) {
      if (cancelToken.isCancelled) {
        throw const CloudProviderException('Cancelled.');
      }
      throw CloudProviderException('Could not download that link. ($e)');
    } finally {
      await sink?.close();
      client.close(force: true);
    }
  }

  Future<void> _pollUntilReady(CloudJob job, CloudProviderEntry provider,
      CloudCancelToken cancelToken) async {
    job.stage = CloudJobStage.processing;
    job.stageProgress = null;
    job.message = '${provider.name} is working on "${job.title}"';
    _touch(job);
    await _saveJobs();
    var doublings = 0;
    var consecutiveErrors = 0;
    // Minimal experience polls at half rate (item 12), read live
    // each round so toggling applies to a running job.
    Duration delay() => BtResourceMode.cloudPollDelay(_pollBase, doublings);
    while (true) {
      cancelToken.throwIfCancelled();
      CloudJobStatus status;
      try {
        status = await _transport.fetchJob(provider, job.remoteJobId!);
        consecutiveErrors = 0;
      } on CloudProviderException catch (e) {
        consecutiveErrors++;
        if (consecutiveErrors >= 5) rethrow;
        job.message = 'Checking again… (${e.message})';
        _touch(job);
        await Future<void>.delayed(delay());
        doublings++;
        continue;
      }
      switch (status.state) {
        case CloudRemoteState.ready:
          if (status.parts.isEmpty) {
            throw CloudProviderException(
                '${provider.name} said ready but returned no parts.');
          }
          job.parts = status.parts;
          job.stageProgress = 1;
          job.message = '${status.parts.length} part(s) ready to receive';
          _touch(job);
          await _saveJobs();
          return;
        case CloudRemoteState.failed:
          throw CloudProviderException(status.message.isEmpty
              ? '${provider.name} failed this job.'
              : status.message);
        case CloudRemoteState.queued:
        case CloudRemoteState.processing:
        case CloudRemoteState.unknown:
          job.stageProgress = status.progress == null
              ? null
              : status.progress! / 100;
          job.message = status.message.isEmpty
              ? '${provider.name} is working on "${job.title}"'
              : status.message;
          _touch(job);
          await Future<void>.delayed(delay());
          doublings++;
      }
    }
  }

  Future<void> _receiveParts(CloudJob job, CloudProviderEntry provider,
      CloudCancelToken cancelToken) async {
    job.stage = CloudJobStage.downloadingParts;
    _touch(job);
    await _saveJobs();
    final total = job.parts.length;
    for (var i = 0; i < total; i++) {
      final part = job.parts[i];
      if (job.partTrackIds.containsKey(part.name)) continue;
      cancelToken.throwIfCancelled();
      final ext = part.format.isNotEmpty
          ? '.${part.format.replaceAll('.', '')}'
          : p.extension(Uri.parse(part.url).path);
      final dir = Directory(p.join(
          (await _workDir()).path, 'cloud_provider_jobs', job.id));
      await dir.create(recursive: true);
      final file = File(p.join(dir.path,
          'part_${i}_${part.name.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_')}${ext.isEmpty ? '.mp3' : ext}'));
      job.message = 'Receiving "${part.name}" (${i + 1} of $total)';
      job.stageProgress = i / total;
      _touch(job);
      await _transport.downloadPart(
        provider,
        part,
        file,
        onProgress: (progress) {
          job.stageProgress = (i + progress) / total;
          _touch(job);
        },
        cancelToken: cancelToken,
      );
      final track = await _importPart(file, job, part);
      job.partTrackIds[part.name] = track.id;
      job.stageProgress = (i + 1) / total;
      _touch(job);
      await _saveJobs();
      if (await file.exists()) await file.delete();
    }
  }

  Future<Track> _importPart(File file, CloudJob job, CloudPart part) async {
    if (_partImporter != null) return _partImporter(file, job, part);
    final library = _library;
    if (library == null) {
      throw const CloudProviderException(
          'Library is not available to receive parts.');
    }
    final result = await library.importFile(
      sourceFile: file,
      rawTitle: '${job.title} — ${part.name}',
      rawArtist: job.artist.isEmpty ? null : job.artist,
      rawAlbum: '${job.title} (parts)',
      artworkUrl: job.artworkUrl,
      sourceProvider: 'cloud:${job.capability}',
      deleteSourceAfterCopy: false,
    );
    final track = switch (result) {
      Imported(:final track) => track,
      Duplicate(:final existingTrack) => existingTrack,
    };
    // Cover inherited from the original song when the part file
    // carried none of its own.
    if (track.artworkPath == null &&
        job.artworkPath != null &&
        await File(job.artworkPath!).exists()) {
      final updated = track.copyWith(artworkPath: job.artworkPath);
      await library.updateTrackMetadata(updated);
      return updated;
    }
    return track;
  }
}
