// Cloud provider (item 10): protocol parsing, progress mapping,
// provider/job storage, and a full fake-cloud job flow. No live cloud.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:btmu/data/models/track.dart';
import 'package:btmu/features/cloud_provider/cloud_provider.dart';
import 'package:btmu/features/connect/connect_identity.dart';

class _MapStore implements ConnectKeyValueStore {
  final Map<String, String> values = {};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
  @override
  Future<void> delete(String key) async => values.remove(key);
}

class _FakeCloud implements CloudTransport {
  String? manifestBody = jsonEncode({
    'id': 'fake-stems',
    'name': 'Fake stems cloud',
    'capabilities': ['stems', 'link'],
    'version': '1.0.0',
    'auth': 'bearer',
    'supportsLink': true,
  });
  final List<String> calls = [];
  int polls = 0;

  @override
  Future<String?> fetchManifest(CloudProviderEntry provider) async {
    calls.add('manifest');
    return manifestBody;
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
    calls.add('file:$capability:$filename:$title:$artist');
    onProgress?.call(0.5);
    onProgress?.call(1);
    return 'job-1';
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
    calls.add('link:$sourceUrl');
    return 'job-2';
  }

  @override
  Future<CloudJobStatus> fetchJob(
      CloudProviderEntry provider, String remoteJobId) async {
    calls.add('poll:$remoteJobId');
    polls++;
    if (polls == 1) {
      return const CloudJobStatus(
          state: CloudRemoteState.processing, progress: 40);
    }
    return parseCloudJobStatus(
      jsonEncode({
        'state': 'ready',
        'progress': 100,
        'parts': [
          {'name': 'vocals', 'url': '/jobs/job-1/parts/vocals.wav',
           'format': 'wav', 'size': 3},
          {'name': 'drums', 'url': 'https://cdn.example.com/drums.wav',
           'format': 'wav', 'size': 3},
        ],
      }),
      baseUrl: provider.baseUrl,
    );
  }

  @override
  Future<void> downloadPart(
    CloudProviderEntry provider,
    CloudPart part,
    File dest, {
    void Function(double progress)? onProgress,
    CloudCancelToken? cancelToken,
  }) async {
    calls.add('part:${part.name}:${part.url}');
    await dest.parent.create(recursive: true);
    await dest.writeAsBytes([1, 2, 3]);
    onProgress?.call(1);
  }

  @override
  Future<void> cancelRemoteJob(
      CloudProviderEntry provider, String remoteJobId) async {
    calls.add('cancel:$remoteJobId');
  }
}

Track _fakeTrack(String id, String title) => Track(
      id: id,
      title: title,
      artist: 'Artist',
      album: 'Song (parts)',
      durationSeconds: 10,
      localFilePath: '/tmp/$id.wav',
      format: 'WAV',
      fileSizeBytes: 3,
      sha256: 'hash-$id',
      sourceProvider: 'cloud:stems',
      addedAtMs: 0,
    );

void main() {
  group('protocol parsing', () {
    test('manifest with link support', () {
      final manifest = parseCloudManifest(jsonEncode({
        'id': 'x',
        'name': 'Stems',
        'capabilities': ['stems', 'link'],
        'version': '2',
        'auth': 'bearer',
      }))!;
      expect(manifest.name, 'Stems');
      expect(manifest.supportsLink, isTrue);
      expect(manifest.auth, 'bearer');
    });

    test('non-manifest bodies parse to null', () {
      expect(parseCloudManifest('<html>hello</html>'), isNull);
      expect(parseCloudManifest('{"unrelated": true}'), isNull);
    });

    test('job status resolves relative part urls', () {
      final status = parseCloudJobStatus(
        jsonEncode({
          'state': 'done',
          'progress': 100,
          'parts': [
            {'name': 'bass', 'url': 'parts/bass.wav'},
          ],
        }),
        baseUrl: 'https://cloud.example.com/btmus',
      );
      expect(status.state, CloudRemoteState.ready);
      expect(status.parts.single.url,
          'https://cloud.example.com/parts/bass.wav');
    });

    test('malformed job status body is a typed unreadable error', () {
      expect(
        () => parseCloudJobStatus('<html>nope</html>',
            baseUrl: 'https://cloud.example.com'),
        throwsA(isA<CloudProviderException>()),
      );
      expect(
        () => parseCloudJobStatus('[1,2,3]',
            baseUrl: 'https://cloud.example.com'),
        throwsA(isA<CloudProviderException>()),
      );
    });

    test('error text prefers provider reason', () {
      expect(cloudErrorText(500, '{"error":"GPU out of memory"}'),
          'GPU out of memory');
      expect(cloudErrorText(502, ''), contains('502'));
    });

    test('base url normalisation and http warning', () {
      expect(normalizeCloudBaseUrl('stems.example.com/'),
          'https://stems.example.com');
      expect(normalizeCloudBaseUrl('https://h.example.com/cloud/'),
          'https://h.example.com/cloud');
      expect(normalizeCloudBaseUrl('ftp://x'), isNull);
      expect(cloudBaseIsPlainHttp('http://192.168.1.5:8080'), isTrue);
      expect(cloudBaseIsPlainHttp('https://x.example.com'), isFalse);
    });
  });

  group('progress mapping', () {
    test('stages fill one bar in order', () {
      expect(cloudOverallProgress(CloudJobStage.queued, null), 0);
      expect(cloudOverallProgress(CloudJobStage.fetchingLink, 1), 0.15);
      expect(cloudOverallProgress(CloudJobStage.uploading, 0), 0.15);
      expect(cloudOverallProgress(CloudJobStage.uploading, 1), 0.40);
      expect(cloudOverallProgress(CloudJobStage.processing, 0.5),
          closeTo(0.575, 0.001));
      expect(cloudOverallProgress(CloudJobStage.downloadingParts, 1), 1);
      expect(cloudOverallProgress(CloudJobStage.ready, null), 1);
    });
  });

  group('service with fake cloud', () {
    late Directory tempDir;
    late _MapStore store;
    late _FakeCloud cloud;
    late CloudProviderService service;
    final imported = <String>[];

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('cloud_test');
      store = _MapStore();
      cloud = _FakeCloud();
      imported.clear();
      service = CloudProviderService(
        store: store,
        transport: cloud,
        workDir: () async => tempDir,
        pollBase: const Duration(milliseconds: 1),
        partImporter: (file, job, part) async {
          imported.add('${job.title} — ${part.name}');
          return _fakeTrack('track-${part.name}', part.name);
        },
      );
      await service.load(checkPresence: false);
    });

    tearDown(() async {
      service.dispose();
      await tempDir.delete(recursive: true);
    });

    test('add provider reads manifest, token in secure store only',
        () async {
      final problem = await service.addProvider(
        link: 'cloud.example.com',
        token: 'secret-token',
      );
      expect(problem, isNull);
      final provider = service.providers.single;
      expect(provider.name, 'Fake stems cloud');
      expect(provider.supportsLink, isTrue);
      expect(provider.presence, CloudPresence.reachable);
      expect(store.values[cloudProvidersStoreKey],
          contains('secret-token'));
    });

    test('library song job runs upload, poll, parts, ready', () async {
      await service.addProvider(link: 'https://cloud.example.com');
      final song = File('${tempDir.path}/song.m4a')
        ..writeAsBytesSync([9, 9, 9]);
      final job = await service.enqueue(
        provider: service.providers.single,
        source: CloudJobSource(
          kind: CloudSourceKind.library,
          title: 'Song',
          artist: 'Artist',
          filename: 'song.m4a',
          filePath: song.path,
          originalTrackId: 'original-1',
        ),
      );
      // Engine is async; wait for terminal state.
      for (var i = 0; i < 200 && !job.stage.isTerminal; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(job.stage, CloudJobStage.ready);
      expect(job.partTrackIds.keys, containsAll(['vocals', 'drums']));
      expect(imported, ['Song — vocals', 'Song — drums']);
      expect(
          cloud.calls,
          containsAllInOrder([
            'file:stems:song.m4a:Song:Artist',
            'poll:job-1',
            'part:vocals:https://cloud.example.com/jobs/job-1/parts/vocals.wav',
          ]));
      // Persisted for restart.
      final saved = jsonDecode(store.values[cloudJobsStoreKey]!) as List;
      expect((saved.single as Map)['stage'], 'ready');
    });

    test('link job goes as JSON to a link-capable provider', () async {
      await service.addProvider(link: 'https://cloud.example.com');
      final job = await service.enqueue(
        provider: service.providers.single,
        source: CloudJobSource.fromLink('https://example.com/song.mp3'),
      );
      for (var i = 0; i < 200 && !job.stage.isTerminal; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(cloud.calls, contains('link:https://example.com/song.mp3'));
      expect(job.stage, CloudJobStage.ready);
    });

    test('duplicate active library job is not duplicated', () async {
      await service.addProvider(link: 'https://cloud.example.com');
      final song = File('${tempDir.path}/song.m4a')
        ..writeAsBytesSync([9]);
      CloudJobSource source() => CloudJobSource(
            kind: CloudSourceKind.library,
            title: 'Song',
            filename: 'song.m4a',
            filePath: song.path,
            originalTrackId: 'original-1',
          );
      final first = await service.enqueue(
          provider: service.providers.single, source: source());
      final second = await service.enqueue(
          provider: service.providers.single, source: source());
      expect(second.id, first.id);
      expect(service.jobs.length, 1);
    });

    test('job json round-trips stage, parts and part tracks', () {
      final job = CloudJob(
        id: 'j1',
        providerId: 'p1',
        providerName: 'Cloud',
        capability: 'stems',
        sourceKind: CloudSourceKind.link,
        title: 'Song',
        sourceUrl: 'https://example.com/song.mp3',
        remoteJobId: 'remote-1',
        stage: CloudJobStage.downloadingParts,
        stageProgress: 0.5,
        parts: const [
          CloudPart(name: 'vocals', url: 'https://x/v.wav'),
        ],
        partTrackIds: {'vocals': 't1'},
        createdAtMs: 1,
        updatedAtMs: 2,
      );
      final restored = CloudJob.fromJson(
          jsonDecode(jsonEncode(job.toJson())))!;
      expect(restored.stage, CloudJobStage.downloadingParts);
      expect(restored.remoteJobId, 'remote-1');
      expect(restored.parts.single.name, 'vocals');
      expect(restored.partTrackIds['vocals'], 't1');
      expect(restored.sourceKind, CloudSourceKind.link);
    });
  });
}
