import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:btmu/app/perf/resource_mode.dart';
import 'package:btmu/app/providers/app_providers.dart';
import 'package:btmu/app/theme/btt_theme.dart';
import 'package:btmu/features/player/mini_player.dart';

import 'youtube/youtube_extractor.dart';
import 'youtube/youtube_import_service.dart';
import 'youtube/youtube_url.dart';

/// Built-in YouTube import (Ahmed, 2026-12-27). Paste a link, get
/// the song in the library with cover, title and artist.
///
/// Extraction runs on this phone (see youtube/youtube_extractor.dart):
/// no server/provider field, no addon, no install step. A backup
/// route exists only as a last resort and is never presented as a
/// configurable provider. Real progress, real error text, Cancel
/// that actually cancels.
class YoutubeImportScreen extends ConsumerStatefulWidget {
  const YoutubeImportScreen({super.key});

  @override
  ConsumerState<YoutubeImportScreen> createState() =>
      _YoutubeImportScreenState();
}

class _YoutubeImportScreenState extends ConsumerState<YoutubeImportScreen> {
  final _input = TextEditingController();
  bool _busy = false;
  String? _status;
  String? _error;
  String? _done;
  double? _progress;
  YoutubeCancelToken? _cancelToken;

  @override
  void dispose() {
    _cancelToken?.cancel();
    _input.dispose();
    super.dispose();
  }

  Future<void> _paste() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text?.trim() ?? '';
    if (text.isEmpty) {
      if (mounted) {
        setState(() => _error = 'Clipboard is empty — copy a YouTube '
            'link first.');
      }
      return;
    }
    _input.text = text;
    setState(() => _error = null);
  }

  Future<void> _get() async {
    if (_busy) return;
    final input = _input.text.trim();
    if (YoutubeUrl.extractVideoId(input) == null) {
      setState(() {
        _error = 'That is not a YouTube video link. Paste a '
            'youtube.com, music.youtube.com or youtu.be link.';
        _done = null;
      });
      return;
    }
    final token = YoutubeCancelToken();
    setState(() {
      _busy = true;
      _cancelToken = token;
      _error = null;
      _done = null;
      _status = 'Asking YouTube directly from this phone…';
      _progress = null;
    });
    try {
      final service = YoutubeImportService(
        library: ref.read(libraryRepositoryProvider),
      );
      final outcome = await service.importFromLink(
        input,
        cancelToken: token,
        onStatus: (status) {
          if (mounted) setState(() => _status = status);
        },
        onProgress: (progress) {
          if (mounted) setState(() => _progress = progress);
        },
        onBackupHostConfirmation: (host) async {
          if (!mounted) return false;
          final allow = await showDialog<bool>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: const Text('Backup route host'),
              content: Text('The backup route wants to download the '
                  'song from $host. Allow it this once?'),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx, false),
                  child: const Text('No'),
                ),
                TextButton(
                  onPressed: () => Navigator.pop(ctx, true),
                  child: const Text('Allow'),
                ),
              ],
            ),
          );
          return allow ?? false;
        },
      );
      ref.invalidate(libraryTracksProvider);
      ref.invalidate(storageStatsProvider);
      if (!mounted) return;
      setState(() {
        _done = outcome.alreadyInLibrary
            ? 'Already in your library: "${outcome.title}"'
                '${outcome.artist.isEmpty ? '' : ' by ${outcome.artist}'}.'
            : 'In your library: "${outcome.title}"'
                '${outcome.artist.isEmpty ? '' : ' by ${outcome.artist}'}.';
        _status = null;
        _progress = 1;
      });
    } on YoutubeCancelledException {
      if (mounted) {
        setState(() {
          _status = 'Cancelled. Nothing was added.';
          _progress = null;
        });
      }
    } on YoutubeImportException catch (e) {
      if (mounted) {
        setState(() {
          _error = e.message;
          _status = null;
          _progress = null;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = 'YouTube import failed: $e';
          _status = null;
          _progress = null;
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _cancelToken = null;
        });
      }
    }
  }

  void _cancel() => _cancelToken?.cancel();

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Scaffold(
      appBar: AppBar(title: const Text('YouTube')),
      bottomNavigationBar: const MiniPlayer(),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 120),
        children: [
          Container(
            padding: const EdgeInsets.all(18),
            decoration: BoxDecoration(
              color: BttColors.bgCard,
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: BttColors.borderSubtle),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.smart_display_rounded,
                        color: BttColors.accentPink, size: 28),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text('Put a song, get it.',
                          style: text.titleLarge),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  'Paste a YouTube link. BTmus fetches the song '
                  'directly on this phone and puts it in your '
                  'library with its cover, title and artist.',
                  style: text.bodyMedium,
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: _input,
                  enabled: !_busy,
                  keyboardType: TextInputType.url,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: InputDecoration(
                    hintText: 'YouTube link',
                    border: const OutlineInputBorder(),
                    suffixIcon: IconButton(
                      onPressed: _busy ? null : _paste,
                      icon: const Icon(Icons.content_paste_rounded),
                      tooltip: 'Paste link',
                    ),
                  ),
                  onSubmitted: (_) => _get(),
                ),
                const SizedBox(height: 14),
                if (!_busy)
                  FilledButton.icon(
                    onPressed: _get,
                    style: FilledButton.styleFrom(
                      minimumSize: const Size.fromHeight(52),
                    ),
                    icon: const Icon(Icons.download_rounded),
                    label: const Text('Get song'),
                  )
                else
                  OutlinedButton.icon(
                    onPressed: _cancel,
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size.fromHeight(52),
                    ),
                    icon: const Icon(Icons.close_rounded),
                    label: const Text('Cancel'),
                  ),
                if (_busy || _progress != null) ...[
                  const SizedBox(height: 16),
                  _OilyProgressBar(progress: _progress),
                  if (_progress != null) ...[
                    const SizedBox(height: 6),
                    Text(
                      '${(_progress! * 100).clamp(0, 100).round()}%',
                      style: text.labelSmall,
                    ),
                  ],
                ],
                if (_status != null) ...[
                  const SizedBox(height: 12),
                  Text(_status!, style: text.bodyMedium),
                ],
              ],
            ),
          ),
          if (_done != null) ...[
            const SizedBox(height: 14),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.check_circle_rounded,
                    color: BttColors.success, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(_done!,
                      style: text.bodyMedium
                          ?.copyWith(color: BttColors.success)),
                ),
              ],
            ),
          ],
          if (_error != null) ...[
            const SizedBox(height: 14),
            SelectableText(_error!,
                style: TextStyle(color: BttColors.danger)),
            const SizedBox(height: 10),
            OutlinedButton.icon(
              onPressed: _busy ? null : _get,
              icon: const Icon(Icons.refresh_rounded),
              label: const Text('Retry'),
            ),
          ],
        ],
      ),
    );
  }
}

/// BT oily progress: a rounded liquid bar in the accent gradient,
/// never a square Material line. Indeterminate state breathes by
/// sliding a soft highlight — drawn, not a glyph.
class _OilyProgressBar extends StatelessWidget {
  const _OilyProgressBar({required this.progress});

  /// 0..1, or null while the total is unknown.
  final double? progress;

  @override
  Widget build(BuildContext context) {
    final value = progress == null
        ? null
        : (progress! < 0 ? 0.0 : progress! > 1 ? 1.0 : progress!);
    return ClipRRect(
      borderRadius: BorderRadius.circular(999),
      child: Container(
        height: 12,
        color: BttColors.bgElevated,
        child: value == null
            ? const _OilyIndeterminate()
            : LayoutBuilder(
                builder: (context, constraints) => Align(
                  alignment: Alignment.centerLeft,
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 250),
                    curve: Curves.easeOut,
                    width: constraints.maxWidth * value,
                    decoration: BoxDecoration(
                      gradient: BttColors.accentGradient,
                      borderRadius: BorderRadius.circular(999),
                    ),
                  ),
                ),
              ),
      ),
    );
  }
}

class _OilyIndeterminate extends StatefulWidget {
  const _OilyIndeterminate();

  @override
  State<_OilyIndeterminate> createState() => _OilyIndeterminateState();
}

class _OilyIndeterminateState extends State<_OilyIndeterminate>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1400),
    );
    BtResourceMode.low.addListener(_sync);
    _sync();
  }

  void _sync() {
    if (!mounted) return;
    if (BtResourceMode.low.value) {
      // Minimal: static half-filled bar, no shimmer ticker. The
      // status text still reports real progress stages.
      _controller.stop();
      _controller.value = 0.5;
    } else if (!_controller.isAnimating) {
      _controller.repeat(reverse: true);
    }
  }

  @override
  void dispose() {
    BtResourceMode.low.removeListener(_sync);
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) => AnimatedBuilder(
        animation: _controller,
        builder: (context, _) {
          final width = constraints.maxWidth * 0.35;
          final left =
              (constraints.maxWidth - width) * _controller.value;
          return Stack(
            children: [
              Positioned(
                left: left,
                top: 0,
                bottom: 0,
                width: width,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: BttColors.accentGradient,
                    borderRadius: BorderRadius.circular(999),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}
