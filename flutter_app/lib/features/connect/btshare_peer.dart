// BTshare in Connect (4.3 item 9, Ahmed 2026-12-27): BTmus knows
// BTshare, the other app in the BT ecosystem, and can add/pair it.
//
// Real BTshare API (bt-tv-home/server.py, checked 2026-12-27 — nothing
// invented here):
//   POST /pair {code}            -> {ok, token}; wrong code ok:false.
//        Code is BTshare's OWN pairing code (BT-XXXX-… x5), shown under
//        the QR on BTTv, separate from the BTmus Connect code.
//   POST /presence  X-BT-Pair    -> {ok:true}; 401 when unpaired.
//   POST /share/upload (multipart, X-BT-Pair) -> {saved:n}; 401 unpaired.
//   POST /clipboard {text} X-BT-Pair -> {ok:true}; GET /clipboard.
//   GET  /share/files  X-BT-Pair -> [{name,size}]; 401 unpaired.
//   App shell: {base}/share-app/ ; QR encodes {base}/share-app/#pair=CODE
//   where base is the Cloudflare tunnel URL or https://<lan>:18766.
//   Plain HTTP twin on LAN port 18765. Keychain closed -> 403
//   {error:"cloud_closed"} for cloud/LAN access.
// BTshare cannot play music or Jam: it receives files/clipboard and
// remote-controls the TV. BTmus labels it honestly as file receiver.
//
// Peers (including the pairing token) live in secure storage through
// the same ConnectKeyValueStore seam as the Connect ID — never plain
// prefs, never in .btmu backup (backup packs settings allowlist only).
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import 'connect_identity.dart';
import 'connect_store.dart';

enum BtsharePresence { unknown, reachable, unreachable, unpaired, closed }

extension BtsharePresenceLabel on BtsharePresence {
  String get label => switch (this) {
        BtsharePresence.unknown => 'Not checked yet',
        BtsharePresence.reachable => 'Reachable',
        BtsharePresence.unreachable => 'Unreachable',
        BtsharePresence.unpaired => 'Pairing refused — re-pair',
        BtsharePresence.closed => 'Cloud access closed on BTshare',
      };
}

/// Presence is a fact from a real /presence answer, never assumed.
BtsharePresence btsharePresenceForStatus(int? statusCode, String body) {
  if (statusCode == null) return BtsharePresence.unreachable;
  if (statusCode == 200) return BtsharePresence.reachable;
  if (statusCode == 401) return BtsharePresence.unpaired;
  if (statusCode == 403 && body.contains('cloud_closed')) {
    return BtsharePresence.closed;
  }
  return BtsharePresence.unreachable;
}

class BtsharePeer {
  const BtsharePeer({
    required this.baseUrl,
    required this.token,
    this.name = 'BTshare',
    this.lastSeenMs,
    this.presence = BtsharePresence.unknown,
  });

  /// Normalised origin, e.g. https://xyz.trycloudflare.com or
  /// http://192.168.1.10:18765. No trailing slash, no path.
  final String baseUrl;
  final String token;
  final String name;
  final int? lastSeenMs;
  final BtsharePresence presence;

  String get id => baseUrl;
  String get appUrl => '$baseUrl/share-app/';
  String get hostLabel => Uri.parse(baseUrl).host;

  BtsharePeer copyWith({
    String? token,
    String? name,
    int? lastSeenMs,
    BtsharePresence? presence,
  }) =>
      BtsharePeer(
        baseUrl: baseUrl,
        token: token ?? this.token,
        name: name ?? this.name,
        lastSeenMs: lastSeenMs ?? this.lastSeenMs,
        presence: presence ?? this.presence,
      );

  Map<String, Object?> toJson() => {
        'app': 'BTshare',
        'baseUrl': baseUrl,
        'token': token,
        'name': name,
        'lastSeenMs': lastSeenMs,
      };

  static BtsharePeer? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final base = raw['baseUrl'];
    final token = raw['token'];
    if (base is! String || token is! String || base.isEmpty) return null;
    return BtsharePeer(
      baseUrl: base,
      token: token,
      name: raw['name'] is String ? raw['name'] as String : 'BTshare',
      lastSeenMs: raw['lastSeenMs'] is int ? raw['lastSeenMs'] as int : null,
    );
  }
}

/// What Ahmed typed/pasted in the Add BTshare flow.
class BtshareAddInput {
  const BtshareAddInput({required this.baseUrl, required this.code});
  final String baseUrl;
  final String code;
}

/// Accepts: a pasted QR link ({base}/share-app/#pair=CODE), a full
/// base URL, or a bare host/IP (LAN default port 18765 added), plus
/// the pairing code typed separately. Returns null + reason via
/// [problem] when unusable.
({BtshareAddInput? input, String? problem}) parseBtshareAddInput(
    String address, String code) {
  var addr = address.trim();
  var pairCode = code.trim().toUpperCase();
  if (addr.isEmpty) {
    return (input: null, problem: 'Enter the BTshare address or paste its QR link.');
  }
  // Pasted QR link carries both base and code.
  final hash = addr.indexOf('#pair=');
  if (hash >= 0) {
    if (pairCode.isEmpty) {
      pairCode = Uri.decodeComponent(addr.substring(hash + 6)).trim().toUpperCase();
    }
    addr = addr.substring(0, hash);
  }
  addr = addr.replaceFirst(RegExp(r'/share-app/?$'), '');
  addr = addr.replaceFirst(RegExp(r'/$'), '');
  if (!addr.contains('://')) addr = 'http://$addr';
  final uri = Uri.tryParse(addr);
  if (uri == null || uri.host.isEmpty) {
    return (input: null, problem: 'That address does not look right.');
  }
  var base = '${uri.scheme}://${uri.host}';
  if (uri.hasPort) {
    base = '$base:${uri.port}';
  } else if (uri.scheme == 'http') {
    // Bare LAN host: BTshare's plain-HTTP twin.
    base = '$base:18765';
  }
  if (pairCode.isEmpty) {
    return (
      input: null,
      problem: 'Enter the BTshare code shown under the QR on BTTv.'
    );
  }
  return (input: BtshareAddInput(baseUrl: base, code: pairCode), problem: null);
}

/// Parses POST /pair's answer. Wrong code is {ok:false, token:""}.
({String? token, String? problem}) parseBtsharePairResponse(
    int statusCode, String body) {
  if (statusCode == 403 && body.contains('cloud_closed')) {
    return (
      token: null,
      problem: 'Cloud access is closed on BTshare. Open the keychain there first.'
    );
  }
  try {
    final data = jsonDecode(body);
    if (data is Map && data['ok'] == true && data['token'] is String &&
        (data['token'] as String).isNotEmpty) {
      return (token: data['token'] as String, problem: null);
    }
  } catch (_) {
    // fall through to the honest refusal below
  }
  return (
    token: null,
    problem: 'Wrong code. Check the BTshare code under the QR on BTTv — '
        'it is not your BTmus Connect code.'
  );
}

class BtshareHttpResponse {
  const BtshareHttpResponse(this.statusCode, this.body);
  final int statusCode;
  final String body;
}

typedef BtshareTransport = Future<BtshareHttpResponse> Function(
  String method,
  Uri uri, {
  Map<String, String> headers,
  List<int>? body,
  Stream<List<int>>? bodyStream,
  int? contentLength,
});

Future<BtshareHttpResponse> _ioTransport(
  String method,
  Uri uri, {
  Map<String, String> headers = const {},
  List<int>? body,
  Stream<List<int>>? bodyStream,
  int? contentLength,
}) async {
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 8);
  try {
    final req = await client.openUrl(method, uri);
    headers.forEach(req.headers.set);
    if (bodyStream != null) {
      // Item 12: stream the song from disk. addStream applies
      // backpressure; the file is never held whole in RAM (the old
      // path read it whole, then copied it again into the body).
      if (contentLength != null) req.headers.contentLength = contentLength;
      await req.addStream(bodyStream);
    } else if (body != null) {
      req.headers.contentLength = body.length;
      req.add(body);
    }
    // Uploads (streamed body) get minutes; pair/presence stay snappy.
    final resp = await req.close().timeout(bodyStream != null
        ? const Duration(minutes: 5)
        : const Duration(seconds: 20));
    // Pair/presence/upload answers are tiny JSON; cap the read so a
    // broken peer cannot stream unbounded bytes into memory.
    final builder = BytesBuilder(copy: false);
    await for (final chunk in resp) {
      builder.add(chunk);
      if (builder.length > 64 * 1024) {
        throw StateError('BTshare answered with too much data.');
      }
    }
    return BtshareHttpResponse(
        resp.statusCode, utf8.decode(builder.takeBytes(), allowMalformed: true));
  } finally {
    client.close(force: true);
  }
}

class BtshareClient {
  BtshareClient({BtshareTransport? transport})
      : _transport = transport ?? _ioTransport;
  final BtshareTransport _transport;

  Future<({String? token, String? problem})> pair(
      String baseUrl, String code) async {
    try {
      final r = await _transport(
        'POST',
        Uri.parse('$baseUrl/pair'),
        headers: {'Content-Type': 'application/json'},
        body: utf8.encode(jsonEncode({'code': code})),
      );
      return parseBtsharePairResponse(r.statusCode, r.body);
    } catch (e) {
      return (
        token: null,
        problem: 'Could not reach BTshare at $baseUrl. Same Wi-Fi, '
            'or is the tunnel address still current? ($e)'
      );
    }
  }

  Future<BtsharePresence> presence(BtsharePeer peer) async {
    try {
      final r = await _transport(
        'POST',
        Uri.parse('${peer.baseUrl}/presence'),
        headers: {'X-BT-Pair': peer.token},
      );
      return btsharePresenceForStatus(r.statusCode, r.body);
    } catch (_) {
      return BtsharePresence.unreachable;
    }
  }

  /// POST /share/upload multipart; returns saved count or throws with
  /// the real reason. 401 means the pairing token was refused.
  Future<int> uploadFile(BtsharePeer peer, File file, String filename) async {
    final boundary =
        'btmus-btshare-${DateTime.now().microsecondsSinceEpoch}';
    final head = utf8.encode('--$boundary\r\n'
        'Content-Disposition: form-data; name="file"; '
        'filename="${filename.replaceAll('"', '')}"\r\n'
        'Content-Type: application/octet-stream\r\n\r\n');
    final tail = utf8.encode('\r\n--$boundary--\r\n');
    final fileLength = await file.length();
    Stream<List<int>> body() async* {
      yield head;
      yield* file.openRead();
      yield tail;
    }

    final r = await _transport(
      'POST',
      Uri.parse('${peer.baseUrl}/share/upload'),
      headers: {
        'X-BT-Pair': peer.token,
        'Content-Type': 'multipart/form-data; boundary=$boundary',
      },
      bodyStream: body(),
      contentLength: head.length + fileLength + tail.length,
    );
    if (r.statusCode == 401) {
      throw StateError('BTshare refused the pairing. Re-pair it in Connect.');
    }
    if (r.statusCode != 200) {
      throw StateError('BTshare upload failed (HTTP ${r.statusCode}).');
    }
    try {
      final data = jsonDecode(r.body);
      if (data is Map && data['saved'] is int) return data['saved'] as int;
    } catch (_) {}
    throw StateError('BTshare answered but saved nothing readable: ${r.body}');
  }

  Future<void> sendClipboard(BtsharePeer peer, String text) async {
    final r = await _transport(
      'POST',
      Uri.parse('${peer.baseUrl}/clipboard'),
      headers: {
        'X-BT-Pair': peer.token,
        'Content-Type': 'application/json',
      },
      body: utf8.encode(jsonEncode({'text': text})),
    );
    if (r.statusCode == 401) {
      throw StateError('BTshare refused the pairing. Re-pair it in Connect.');
    }
    if (r.statusCode != 200) {
      throw StateError('BTshare clipboard failed (HTTP ${r.statusCode}).');
    }
  }
}

const String btsharePeersStoreKey = 'btshare_peers_v1';

class BtshareService extends ChangeNotifier {
  BtshareService({ConnectKeyValueStore? store, BtshareClient? client})
      : _store = store ?? SecureConnectStore(),
        _client = client ?? BtshareClient();

  final ConnectKeyValueStore _store;
  final BtshareClient _client;
  List<BtsharePeer> _peers = const [];
  bool _loaded = false;

  List<BtsharePeer> get peers => List.unmodifiable(_peers);
  bool get loaded => _loaded;

  Future<void> load({bool checkPresence = true}) async {
    try {
      final raw = await _store.read(btsharePeersStoreKey);
      if (raw != null && raw.isNotEmpty) {
        final list = jsonDecode(raw);
        if (list is List) {
          _peers = [
            for (final e in list)
              if (BtsharePeer.fromJson(e) case final p?) p,
          ];
        }
      }
    } catch (_) {
      _peers = const [];
    }
    _loaded = true;
    notifyListeners();
    if (checkPresence) {
      for (final p in List.of(_peers)) {
        unawaited(refreshPresence(p));
      }
    }
  }

  Future<void> _save() async {
    await _store.write(
      btsharePeersStoreKey,
      jsonEncode([for (final p in _peers) p.toJson()]),
    );
    notifyListeners();
  }

  /// Pair + add (or re-pair the same base). Returns problem or null.
  Future<String?> add(String address, String code) async {
    final parsed = parseBtshareAddInput(address, code);
    if (parsed.input == null) return parsed.problem;
    final input = parsed.input!;
    final result = await _client.pair(input.baseUrl, input.code);
    if (result.token == null) return result.problem;
    final peer = BtsharePeer(
      baseUrl: input.baseUrl,
      token: result.token!,
      lastSeenMs: DateTime.now().millisecondsSinceEpoch,
      presence: BtsharePresence.reachable,
    );
    _peers = [
      for (final p in _peers)
        if (p.baseUrl != peer.baseUrl) p,
      peer,
    ];
    await _save();
    return null;
  }

  Future<BtsharePresence> refreshPresence(BtsharePeer peer) async {
    final presence = await _client.presence(peer);
    _peers = [
      for (final p in _peers)
        if (p.baseUrl == peer.baseUrl)
          p.copyWith(
            presence: presence,
            lastSeenMs: presence == BtsharePresence.reachable
                ? DateTime.now().millisecondsSinceEpoch
                : p.lastSeenMs,
          )
        else
          p,
    ];
    if (presence == BtsharePresence.reachable) {
      await _save();
    } else {
      notifyListeners();
    }
    return presence;
  }

  Future<void> remove(BtsharePeer peer) async {
    _peers = [for (final p in _peers) if (p.baseUrl != peer.baseUrl) p];
    await _save();
  }

  Future<int> sendFile(BtsharePeer peer, File file, String filename) =>
      _client.uploadFile(peer, file, filename);

  Future<void> sendClipboard(BtsharePeer peer, String text) =>
      _client.sendClipboard(peer, text);
}
