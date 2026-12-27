/// YouTube link parsing for the built-in import. Pure functions —
/// no network, fully unit-tested.
abstract final class YoutubeUrl {
  static final _videoIdRe = RegExp(r'^[A-Za-z0-9_-]{11}$');

  static bool isVideoId(String text) => _videoIdRe.hasMatch(text.trim());

  static const _hosts = {
    'youtube.com',
    'www.youtube.com',
    'm.youtube.com',
    'music.youtube.com',
    'youtube-nocookie.com',
    'www.youtube-nocookie.com',
    'youtu.be',
    'www.youtu.be',
  };

  /// Extracts the strict 11-character video id from anything Ahmed
  /// might paste: watch / shorts / live / embed / music links,
  /// youtu.be short links, schemeless links, a bare id, or share
  /// text with the link inside it. Null when there is no YouTube
  /// video link in the input.
  static String? extractVideoId(String input) {
    final text = input.trim();
    if (text.isEmpty) return null;
    if (isVideoId(text)) return text;
    // Share text: "Song name https://youtu.be/… via @YouTube".
    for (final token in text.split(RegExp(r'\s+'))) {
      final id = _fromToken(token);
      if (id != null) return id;
    }
    return null;
  }

  static String? _fromToken(String token) {
    var candidate = token.trim();
    // Strip wrapping punctuation from share text.
    candidate = candidate.replaceAll(RegExp(r'^[<(\[]+|[>)\].,]+$'), '');
    if (candidate.isEmpty) return null;
    if (!candidate.contains('://')) {
      final lower = candidate.toLowerCase();
      final looksYoutube = _hosts.any(
          (h) => lower == h || lower.startsWith('$h/') || lower.startsWith('$h?'));
      if (!looksYoutube) return null;
      candidate = 'https://$candidate';
    }
    final uri = Uri.tryParse(candidate);
    if (uri == null) return null;
    final host = uri.host.toLowerCase();
    if (!_hosts.contains(host)) return null;

    String? valid(String? id) =>
        (id != null && _videoIdRe.hasMatch(id)) ? id : null;

    final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    if (host == 'youtu.be' || host == 'www.youtu.be') {
      return segments.isEmpty ? null : valid(segments.first);
    }
    if (segments.isEmpty) return null;
    switch (segments.first) {
      case 'watch':
        return valid(uri.queryParameters['v']);
      case 'shorts' || 'live' || 'embed' || 'v' || 'clip':
        // /clip/ ids are not video ids; only the first four carry one.
        if (segments.first == 'clip') return null;
        return segments.length < 2 ? null : valid(segments[1]);
      default:
        return null;
    }
  }

  /// Canonical watch link, used for the backup route and records.
  static String watchUrl(String videoId) =>
      'https://www.youtube.com/watch?v=$videoId';
}
