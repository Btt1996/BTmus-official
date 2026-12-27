// Cloud provider wiring (item 10): one service for the app, loaded
// (and unfinished jobs resumed) the first time anything reads it.
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers/app_providers.dart';
import 'cloud_provider.dart';

final cloudProviderServiceProvider = Provider<CloudProviderService>((ref) {
  final service = CloudProviderService(
    library: ref.watch(libraryRepositoryProvider),
  );
  var seenReadyParts = 0;
  void onServiceChange() {
    final readyParts = service.jobs.fold<int>(
        0, (sum, job) => sum + job.partTrackIds.length);
    if (readyParts != seenReadyParts) {
      seenReadyParts = readyParts;
      ref.invalidate(libraryTracksProvider);
      ref.invalidate(storageStatsProvider);
    }
  }

  service.addListener(onServiceChange);
  ref.onDispose(() {
    service.removeListener(onServiceChange);
    service.dispose();
  });
  unawaited(service.load());
  return service;
});
