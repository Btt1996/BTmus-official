// Cloud providers UI (4.3 item 10): Connect section, add/edit flow,
// send-song source picker (library / local file / link), and the
// persistent job list with a real staged progress bar. BT oily:
// deep-sea/violet oil surfaces, ivory text, drawn icons only.
import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers/app_providers.dart';
import '../../app/theme/btt_theme.dart';
import '../../data/models/track.dart';
import 'cloud_provider.dart';
import 'cloud_provider_providers.dart';

void _snack(BuildContext context, String message) {
  if (!context.mounted) return;
  ScaffoldMessenger.of(context)
      .showSnackBar(SnackBar(content: Text(message)));
}

BoxDecoration _oilCard() => BoxDecoration(
      gradient: LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [
          const Color(0xFF3B2160).withValues(alpha: 0.55),
          const Color(0xFF052138).withValues(alpha: 0.72),
        ],
      ),
      borderRadius: const BorderRadius.only(
        topLeft: Radius.circular(24),
        topRight: Radius.circular(24),
        bottomRight: Radius.circular(24),
        bottomLeft: Radius.circular(13),
      ),
      border: Border.all(
          color: const Color(0xFFFAF9F5).withValues(alpha: 0.10)),
    );

/// Oily progress bar: blue flowing to red as the job advances, like
/// the seek bar. Indeterminate stages show a soft moving wash via
/// the framework indicator tinted to the same ramp.
class CloudJobProgressBar extends StatelessWidget {
  const CloudJobProgressBar({super.key, required this.job});
  final CloudJob job;

  @override
  Widget build(BuildContext context) {
    final indeterminate =
        !job.stage.isTerminal && job.stageProgress == null;
    return ClipRRect(
      borderRadius: BorderRadius.circular(99),
      child: SizedBox(
        height: 8,
        child: Stack(
          children: [
            Container(
                color: BttColors.textPrimary.withValues(alpha: 0.14)),
            if (indeterminate)
              const LinearProgressIndicator(
                minHeight: 8,
                backgroundColor: Colors.transparent,
                valueColor: AlwaysStoppedAnimation(Color(0xFF5E93B8)),
              )
            else
              FractionallySizedBox(
                widthFactor: job.overallProgress.clamp(0.0, 1.0),
                child: Container(
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(colors: [
                      Color(0xFF1D6FB8),
                      Color(0xFF7A4FD0),
                      Color(0xFFC1272D),
                    ]),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// The Connect "Cloud providers" section, under BT ecosystem.
class CloudProvidersSection extends ConsumerWidget {
  const CloudProvidersSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final service = ref.watch(cloudProviderServiceProvider);
    return ListenableBuilder(
      listenable: service,
      builder: (context, _) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('CLOUD PROVIDERS',
              style: TextStyle(
                  color: BttColors.textMuted,
                  fontSize: 11.5,
                  letterSpacing: 2.4,
                  fontWeight: FontWeight.w500)),
          const SizedBox(height: BttSpacing.s8),
          Text(
            'Your heavy work can live on your own cloud. Add its link '
            'once, send a song from your library, a local file, or a '
            'link, and BTmus receives every part back into your '
            'library. Nothing heavy runs inside the app.',
            style: TextStyle(
                color: BttColors.textSecondary, fontSize: 13.5, height: 1.45),
          ),
          const SizedBox(height: BttSpacing.s12),
          if (service.loaded)
            for (final provider in service.providers)
              _ProviderRow(provider: provider),
          Wrap(spacing: 8, runSpacing: 8, children: [
            OutlinedButton.icon(
              onPressed: () => unawaited(
                  showAddCloudProviderDialog(context, ref)),
              icon: const Icon(Icons.cloud_upload_rounded, size: 18),
              label: Text(service.providers.isEmpty
                  ? 'Add cloud provider'
                  : 'Add another cloud provider'),
            ),
            if (service.providers.isNotEmpty)
              FilledButton.icon(
                onPressed: () =>
                    unawaited(showSendToCloudSheet(context, ref)),
                icon: const Icon(Icons.send_rounded, size: 18),
                label: const Text('Send song'),
              ),
          ]),
          if (service.jobs.isNotEmpty) ...[
            const SizedBox(height: BttSpacing.s16),
            Text('CLOUD JOBS',
                style: TextStyle(
                    color: BttColors.textMuted,
                    fontSize: 11.5,
                    letterSpacing: 2.4,
                    fontWeight: FontWeight.w500)),
            const SizedBox(height: BttSpacing.s8),
            for (final job in service.jobs) _JobRow(job: job),
          ],
        ],
      ),
    );
  }
}

class _ProviderRow extends ConsumerWidget {
  const _ProviderRow({required this.provider});
  final CloudProviderEntry provider;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final service = ref.read(cloudProviderServiceProvider);
    final reachable = provider.presence == CloudPresence.reachable;
    final caps = provider.capabilities
        .map(CloudCapability.label)
        .join(' · ');
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(16),
      decoration: _oilCard(),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  gradient: const LinearGradient(colors: [
                    Color(0xFF7A4FD0),
                    Color(0xFF1D6FB8),
                    Color(0xFFC1272D),
                  ]),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: const Icon(Icons.cloud_rounded,
                    color: Color(0xFFFAF9F5), size: 24),
              ),
              const SizedBox(width: BttSpacing.s16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(provider.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            color: BttColors.textPrimary,
                            fontSize: 16,
                            fontWeight: FontWeight.w700)),
                    const SizedBox(height: 4),
                    Text(
                      '${provider.presence.label} · ${provider.hostLabel}'
                      '${caps.isEmpty ? '' : ' · $caps'}'
                      '${provider.supportsLink ? ' · accepts links' : ''}'
                      '${provider.plainHttp ? ' · plain http link' : ''}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          color: BttColors.textSecondary, fontSize: 12.5),
                    ),
                  ],
                ),
              ),
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                    color: reachable
                        ? BttColors.success
                        : BttColors.textMuted,
                    shape: BoxShape.circle),
              ),
            ],
          ),
          const SizedBox(height: BttSpacing.s12),
          Wrap(spacing: 8, runSpacing: 8, children: [
            FilledButton.icon(
              onPressed: () => unawaited(showSendToCloudSheet(context, ref,
                  provider: provider)),
              icon: const Icon(Icons.send_rounded, size: 17),
              label: const Text('Send song'),
            ),
            OutlinedButton.icon(
              onPressed: () async {
                final presence = await service.testProvider(provider);
                if (context.mounted) {
                  _snack(context, '${provider.name}: ${presence.label}');
                }
              },
              icon: const Icon(Icons.wifi_tethering_rounded, size: 17),
              label: const Text('Test'),
            ),
            OutlinedButton.icon(
              onPressed: () => unawaited(showAddCloudProviderDialog(
                  context, ref,
                  editing: provider)),
              icon: const Icon(Icons.edit_rounded, size: 17),
              label: const Text('Edit'),
            ),
            TextButton(
              onPressed: () async {
                final ok = await showDialog<bool>(
                  context: context,
                  builder: (context) => AlertDialog(
                    title: Text('Remove ${provider.name}?'),
                    content: const Text(
                        'BTmus forgets this cloud provider and its '
                        'token. The service itself is untouched.'),
                    actions: [
                      TextButton(
                          onPressed: () => Navigator.pop(context, false),
                          child: const Text('Cancel')),
                      TextButton(
                          onPressed: () => Navigator.pop(context, true),
                          child: Text('Remove',
                              style: TextStyle(color: BttColors.danger))),
                    ],
                  ),
                );
                if (ok == true) await service.removeProvider(provider);
              },
              child:
                  Text('Remove', style: TextStyle(color: BttColors.danger)),
            ),
          ]),
        ],
      ),
    );
  }
}

class _JobRow extends ConsumerWidget {
  const _JobRow({required this.job});
  final CloudJob job;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final service = ref.read(cloudProviderServiceProvider);
    final tracks = ref.watch(libraryTracksProvider).valueOrNull ?? const [];
    Track? trackById(String id) {
      for (final t in tracks) {
        if (t.id == id) return t;
      }
      return null;
    }

    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(16),
      decoration: _oilCard(),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                job.stage == CloudJobStage.ready
                    ? Icons.check_circle_rounded
                    : job.stage == CloudJobStage.failed
                        ? Icons.error_rounded
                        : Icons.cloud_sync_rounded,
                color: BttColors.textPrimary,
                size: 20,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  '${job.title} → ${job.providerName} '
                  '(${CloudCapability.label(job.capability)})',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      color: BttColors.textPrimary,
                      fontSize: 14.5,
                      fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          CloudJobProgressBar(job: job),
          const SizedBox(height: 8),
          Text(job.stageLine,
              style: TextStyle(
                  color: job.stage == CloudJobStage.failed
                      ? BttColors.danger
                      : BttColors.textSecondary,
                  fontSize: 12.5,
                  height: 1.4)),
          if (!job.stage.isTerminal)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                'Keeps its place if you leave: iOS may pause transfers '
                'while BTmus is in the background, and the job resumes '
                'from here when you return.',
                style: TextStyle(
                    color: BttColors.textMuted, fontSize: 11.5, height: 1.4),
              ),
            ),
          if (job.partTrackIds.isNotEmpty) ...[
            const SizedBox(height: 10),
            for (final entry in job.partTrackIds.entries)
              ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                leading: Icon(Icons.music_note_rounded,
                    color: BttColors.textPrimary, size: 19),
                title: Text('${job.title} — ${entry.key}',
                    maxLines: 1, overflow: TextOverflow.ellipsis),
                trailing: IconButton(
                  icon: const Icon(Icons.play_arrow_rounded),
                  tooltip: 'Play part',
                  onPressed: () {
                    final track = trackById(entry.value);
                    if (track == null) {
                      _snack(context,
                          'That part is in your library under '
                          '"${job.title} (parts)".');
                      return;
                    }
                    unawaited(ref
                        .read(audioHandlerProvider)
                        .setTrackQueueAndPlay([track],
                            sourceLabel: 'Cloud parts'));
                  },
                ),
              ),
          ],
          Wrap(spacing: 8, children: [
            if (!job.stage.isTerminal)
              TextButton.icon(
                onPressed: () => unawaited(service.cancelJob(job)),
                icon: const Icon(Icons.stop_circle_outlined, size: 17),
                label: const Text('Cancel'),
              ),
            if (job.stage == CloudJobStage.failed ||
                job.stage == CloudJobStage.cancelled)
              TextButton.icon(
                onPressed: () => unawaited(service.retryJob(job)),
                icon: const Icon(Icons.replay_rounded, size: 17),
                label: const Text('Retry'),
              ),
            if (job.stage.isTerminal)
              TextButton(
                onPressed: () => unawaited(service.removeJob(job)),
                child: const Text('Clear'),
              ),
          ]),
        ],
      ),
    );
  }
}

/// Add/edit a cloud provider: link, optional name/token, capability.
/// Test connection runs as part of saving (manifest fetch) and the
/// honest result is shown — a provider without a manifest can still
/// be added with manual settings.
Future<void> showAddCloudProviderDialog(BuildContext context, WidgetRef ref,
    {CloudProviderEntry? editing}) async {
  final service = ref.read(cloudProviderServiceProvider);
  final link = TextEditingController(text: editing?.baseUrl ?? '');
  final name = TextEditingController(text: editing?.name ?? '');
  final token = TextEditingController();
  var capability = editing != null &&
          editing.capabilities.contains(CloudCapability.generic) &&
          !editing.capabilities.contains(CloudCapability.stems)
      ? CloudCapability.generic
      : CloudCapability.stems;
  String? problem;
  var busy = false;
  final done = await showDialog<bool>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setLocal) => AlertDialog(
        title: Text(
            editing == null ? 'Add cloud provider' : 'Edit cloud provider'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Paste the link of your cloud service. BTmus asks it '
                'who it is; if it answers with a manifest, its name '
                'and abilities fill in by themselves.',
                style: TextStyle(
                    color: BttColors.textSecondary, fontSize: 13.5),
              ),
              const SizedBox(height: BttSpacing.s16),
              TextField(
                controller: link,
                autocorrect: false,
                enableSuggestions: false,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(
                  labelText: 'Cloud provider link',
                  hintText: 'https://your-service.example.com',
                ),
                onChanged: (_) => setLocal(() {}),
              ),
              if (cloudBaseIsPlainHttp(link.text.trim())) ...[
                const SizedBox(height: 8),
                Text(
                  'Plain http link: songs and token travel unencrypted. '
                  'https is the safe choice.',
                  style:
                      TextStyle(color: BttColors.warning, fontSize: 12.5),
                ),
              ],
              const SizedBox(height: BttSpacing.s12),
              TextField(
                controller: name,
                decoration: const InputDecoration(
                    labelText: 'Name (optional)',
                    hintText: 'My stems cloud'),
              ),
              const SizedBox(height: BttSpacing.s12),
              TextField(
                controller: token,
                autocorrect: false,
                enableSuggestions: false,
                obscureText: true,
                decoration: InputDecoration(
                  labelText: editing?.token != null
                      ? 'Token (leave empty to keep saved)'
                      : 'Token (optional)',
                  hintText: 'Bearer token, kept in secure storage',
                ),
              ),
              const SizedBox(height: BttSpacing.s16),
              Text('It does',
                  style: TextStyle(
                      color: BttColors.textSecondary, fontSize: 13)),
              const SizedBox(height: 8),
              Wrap(spacing: 8, children: [
                for (final cap in CloudCapability.jobCapabilities)
                  ChoiceChip(
                    label: Text(CloudCapability.label(cap)),
                    selected: capability == cap,
                    onSelected: (_) => setLocal(() => capability = cap),
                  ),
              ]),
              if (problem != null) ...[
                const SizedBox(height: BttSpacing.s12),
                Text(problem!,
                    style:
                        TextStyle(color: BttColors.danger, fontSize: 13)),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
              onPressed: busy ? null : () => Navigator.pop(context, false),
              child: const Text('Cancel')),
          TextButton(
            onPressed: busy
                ? null
                : () async {
                    setLocal(() {
                      busy = true;
                      problem = null;
                    });
                    final result = await service.addProvider(
                      link: link.text,
                      name: name.text,
                      token: token.text,
                      capability: capability,
                      editing: editing,
                    );
                    if (!context.mounted) return;
                    if (result == null) {
                      Navigator.pop(context, true);
                    } else {
                      setLocal(() {
                        busy = false;
                        problem = result;
                      });
                    }
                  },
            child: Text(busy ? 'Testing…' : 'Test & save'),
          ),
        ],
      ),
    ),
  );
  if (done == true && context.mounted) {
    _snack(context, 'Cloud provider saved in Connect.');
  }
}

/// Send-song sheet. Source picker offers all three Ahmed asked for:
/// from library, a local file, or a pasted link. [preselectedTrack]
/// (player/library action) starts on that song. Provider and
/// capability are chosen here when not fixed by the entry point.
Future<void> showSendToCloudSheet(
  BuildContext context,
  WidgetRef ref, {
  CloudProviderEntry? provider,
  Track? preselectedTrack,
}) async {
  final service = ref.read(cloudProviderServiceProvider);
  if (service.providers.isEmpty) {
    _snack(context,
        'Add a cloud provider in Connect first, then send songs to it.');
    return;
  }
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: BttColors.bgElevated,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
    ),
    builder: (sheetContext) => _SendToCloudSheet(
      service: service,
      initialProvider: provider,
      preselectedTrack: preselectedTrack,
    ),
  );
}

class _SendToCloudSheet extends ConsumerStatefulWidget {
  const _SendToCloudSheet({
    required this.service,
    this.initialProvider,
    this.preselectedTrack,
  });

  final CloudProviderService service;
  final CloudProviderEntry? initialProvider;
  final Track? preselectedTrack;

  @override
  ConsumerState<_SendToCloudSheet> createState() =>
      _SendToCloudSheetState();
}

class _SendToCloudSheetState extends ConsumerState<_SendToCloudSheet> {
  late CloudProviderEntry _provider;
  late String _capability;
  late CloudSourceKind _kind;
  Track? _track;
  String? _localPath;
  final TextEditingController _link = TextEditingController();
  final TextEditingController _search = TextEditingController();
  bool _sending = false;

  @override
  void initState() {
    super.initState();
    _provider = widget.initialProvider ?? widget.service.providers.first;
    _capability = _provider.capabilities
            .where(CloudCapability.jobCapabilities.contains)
            .firstOrNull ??
        CloudCapability.stems;
    _track = widget.preselectedTrack;
    _kind = CloudSourceKind.library;
  }

  @override
  void dispose() {
    _link.dispose();
    _search.dispose();
    super.dispose();
  }

  CloudJobSource? get _source => switch (_kind) {
        CloudSourceKind.library =>
          _track == null ? null : CloudJobSource.fromTrack(_track!),
        CloudSourceKind.localFile => _localPath == null
            ? null
            : CloudJobSource.fromLocalFile(_localPath!),
        CloudSourceKind.link => _link.text.trim().isEmpty
            ? null
            : CloudJobSource.fromLink(_link.text),
      };

  Future<void> _pickLocal() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: const [
        'mp3', 'm4a', 'aac', 'wav', 'flac', 'ogg', 'opus', 'mp4',
      ],
    );
    final path = result?.files.single.path;
    if (path != null && mounted) setState(() => _localPath = path);
  }

  Future<void> _send() async {
    final source = _source;
    if (source == null) return;
    setState(() => _sending = true);
    final job = await widget.service.enqueue(
      provider: _provider,
      source: source,
      capability: _capability,
    );
    if (!mounted) return;
    Navigator.pop(context);
    _snack(
        context,
        'Sending "${job.title}" to ${_provider.name}. '
        'Watch the bar in Connect → Cloud jobs.');
  }

  @override
  Widget build(BuildContext context) {
    final tracks = ref.watch(libraryTracksProvider).valueOrNull ?? const [];
    final query = _search.text.trim().toLowerCase();
    final shownTracks = query.isEmpty
        ? tracks
        : tracks
            .where((t) =>
                t.title.toLowerCase().contains(query) ||
                t.artist.toLowerCase().contains(query))
            .toList();
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(
            22, 18, 22, 22 + MediaQuery.viewInsetsOf(context).bottom),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Send to cloud provider',
                style: TextStyle(
                    color: BttColors.textPrimary,
                    fontSize: 19,
                    fontWeight: FontWeight.w700)),
            const SizedBox(height: 6),
            Text(
              'The song goes to your cloud, the parts come back into '
              'your library. Only the song you pick is sent, only to '
              'the provider you added.',
              style: TextStyle(
                  color: BttColors.textSecondary, fontSize: 13, height: 1.4),
            ),
            const SizedBox(height: BttSpacing.s16),
            Wrap(spacing: 8, runSpacing: 8, children: [
              for (final provider in widget.service.providers)
                ChoiceChip(
                  avatar: const Icon(Icons.cloud_rounded, size: 16),
                  label: Text(provider.name),
                  selected: provider.id == _provider.id,
                  onSelected: (_) => setState(() {
                    _provider = provider;
                    _capability = provider.capabilities
                            .where(CloudCapability.jobCapabilities.contains)
                            .firstOrNull ??
                        CloudCapability.stems;
                  }),
                ),
            ]),
            const SizedBox(height: BttSpacing.s12),
            Wrap(spacing: 8, children: [
              for (final cap in CloudCapability.jobCapabilities)
                ChoiceChip(
                  label: Text(CloudCapability.label(cap)),
                  selected: _capability == cap,
                  onSelected: (_) => setState(() => _capability = cap),
                ),
            ]),
            const SizedBox(height: BttSpacing.s16),
            SegmentedButton<CloudSourceKind>(
              segments: const [
                ButtonSegment(
                    value: CloudSourceKind.library,
                    icon: Icon(Icons.library_music_rounded, size: 17),
                    label: Text('Library')),
                ButtonSegment(
                    value: CloudSourceKind.localFile,
                    icon: Icon(Icons.folder_open_rounded, size: 17),
                    label: Text('Local file')),
                ButtonSegment(
                    value: CloudSourceKind.link,
                    icon: Icon(Icons.link_rounded, size: 17),
                    label: Text('Link')),
              ],
              selected: {_kind},
              onSelectionChanged: (s) => setState(() => _kind = s.first),
            ),
            const SizedBox(height: BttSpacing.s16),
            if (_kind == CloudSourceKind.library) ...[
              TextField(
                controller: _search,
                decoration: const InputDecoration(
                  hintText: 'Search your library',
                  prefixIcon: Icon(Icons.search_rounded),
                ),
                onChanged: (_) => setState(() {}),
              ),
              const SizedBox(height: 8),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 260),
                child: shownTracks.isEmpty
                    ? Text('No songs match.',
                        style:
                            TextStyle(color: BttColors.textSecondary))
                    : ListView.builder(
                        shrinkWrap: true,
                        itemCount: shownTracks.length,
                        itemBuilder: (context, i) {
                          final track = shownTracks[i];
                          final selected = track.id == _track?.id;
                          return ListTile(
                            dense: true,
                            leading: Icon(
                              selected
                                  ? Icons.check_circle_rounded
                                  : Icons.music_note_rounded,
                              color: BttColors.textPrimary,
                            ),
                            title: Text(track.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis),
                            subtitle: Text(track.artist,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis),
                            onTap: () => setState(() => _track = track),
                          );
                        },
                      ),
              ),
            ] else if (_kind == CloudSourceKind.localFile) ...[
              OutlinedButton.icon(
                onPressed: () => unawaited(_pickLocal()),
                icon: const Icon(Icons.folder_open_rounded, size: 18),
                label: Text(_localPath == null
                    ? 'Pick an audio file'
                    : File(_localPath!).uri.pathSegments.last),
              ),
            ] else ...[
              TextField(
                controller: _link,
                autocorrect: false,
                enableSuggestions: false,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(
                  labelText: 'Song link',
                  hintText: 'https://… audio link or YouTube link',
                ),
                onChanged: (_) => setState(() {}),
              ),
              const SizedBox(height: 8),
              Text(
                _provider.supportsLink
                    ? '${_provider.name} accepts links, so BTmus sends '
                        'the link and your cloud fetches the song.'
                    : '${_provider.name} does not fetch links, so BTmus '
                        'downloads the song on this phone first '
                        '(YouTube links included), then sends the file.',
                style: TextStyle(
                    color: BttColors.textSecondary, fontSize: 12.5),
              ),
            ],
            const SizedBox(height: BttSpacing.s16),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: _source == null || _sending
                    ? null
                    : () => unawaited(_send()),
                icon: const Icon(Icons.cloud_upload_rounded, size: 19),
                label: Text(_sending ? 'Sending…' : 'Send song'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
