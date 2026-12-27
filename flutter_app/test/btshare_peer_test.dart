// BTshare in Connect (4.3 item 9): model/storage, pairing parsing,
// presence mapping, add-input parsing against BTshare's real API
// shapes (bt-tv-home/server.py).
import 'dart:convert';
import 'dart:io';

import 'package:btmu/features/connect/btshare_peer.dart';
import 'package:btmu/features/connect/connect_identity.dart';
import 'package:flutter_test/flutter_test.dart';

class _MapStore implements ConnectKeyValueStore {
  final Map<String, String> data = {};
  @override
  Future<String?> read(String key) async => data[key];
  @override
  Future<void> write(String key, String value) async => data[key] = value;
  @override
  Future<void> delete(String key) async => data.remove(key);
}

void main() {
  group('parseBtshareAddInput', () {
    test('pasted QR link carries base and code', () {
      final r = parseBtshareAddInput(
          'https://abc.trycloudflare.com/share-app/#pair=BT-AAAA-BBBB', '');
      expect(r.problem, isNull);
      expect(r.input!.baseUrl, 'https://abc.trycloudflare.com');
      expect(r.input!.code, 'BT-AAAA-BBBB');
    });

    test('bare LAN host gets http + 18765', () {
      final r = parseBtshareAddInput('192.168.1.10', 'bt-aaaa');
      expect(r.input!.baseUrl, 'http://192.168.1.10:18765');
      expect(r.input!.code, 'BT-AAAA');
    });

    test('explicit port kept, missing code refused', () {
      expect(parseBtshareAddInput('http://10.0.0.2:9999', 'BT-X').input!.baseUrl,
          'http://10.0.0.2:9999');
      expect(parseBtshareAddInput('192.168.1.10', '').problem, isNotNull);
      expect(parseBtshareAddInput('', 'BT-X').problem, isNotNull);
    });
  });

  group('parseBtsharePairResponse', () {
    test('ok + token pairs', () {
      final r = parseBtsharePairResponse(
          200, jsonEncode({'ok': true, 'token': 'abc123'}));
      expect(r.token, 'abc123');
      expect(r.problem, isNull);
    });

    test('wrong code refused with real reason', () {
      final r = parseBtsharePairResponse(
          200, jsonEncode({'ok': false, 'token': ''}));
      expect(r.token, isNull);
      expect(r.problem, contains('Wrong code'));
    });

    test('cloud_closed explained', () {
      final r = parseBtsharePairResponse(
          403, jsonEncode({'ok': false, 'error': 'cloud_closed'}));
      expect(r.problem, contains('closed'));
    });
  });

  group('presence mapping', () {
    test('status codes map honestly', () {
      expect(btsharePresenceForStatus(200, '{"ok":true}'),
          BtsharePresence.reachable);
      expect(btsharePresenceForStatus(401, ''), BtsharePresence.unpaired);
      expect(
          btsharePresenceForStatus(403, '{"error":"cloud_closed"}'),
          BtsharePresence.closed);
      expect(btsharePresenceForStatus(500, ''), BtsharePresence.unreachable);
      expect(btsharePresenceForStatus(null, ''), BtsharePresence.unreachable);
    });
  });

  group('BtshareService storage', () {
    test('add pairs via transport and persists in secure seam', () async {
      final store = _MapStore();
      final client = BtshareClient(
        transport: (method, uri, {headers = const {}, body, bodyStream, contentLength}) async {
          expect(uri.path, '/pair');
          expect(jsonDecode(utf8.decode(body!))['code'], 'BT-AAAA');
          return BtshareHttpResponse(
              200, jsonEncode({'ok': true, 'token': 'tok1'}));
        },
      );
      final service = BtshareService(store: store, client: client);
      final problem = await service.add('192.168.1.10', 'BT-AAAA');
      expect(problem, isNull);
      expect(service.peers.single.baseUrl, 'http://192.168.1.10:18765');
      expect(service.peers.single.token, 'tok1');
      expect(store.data[btsharePeersStoreKey], contains('BTshare'));

      final reloaded = BtshareService(store: store, client: client);
      await reloaded.load(checkPresence: false);
      expect(reloaded.peers.single.token, 'tok1');
      expect(reloaded.peers.single.presence, BtsharePresence.unknown);

      await reloaded.remove(reloaded.peers.single);
      expect(reloaded.peers, isEmpty);
    });

    test('wrong code adds nothing', () async {
      final store = _MapStore();
      final client = BtshareClient(
        transport: (method, uri, {headers = const {}, body, bodyStream, contentLength}) async =>
            BtshareHttpResponse(200, jsonEncode({'ok': false, 'token': ''})),
      );
      final service = BtshareService(store: store, client: client);
      expect(await service.add('192.168.1.10', 'BT-WRONG'), contains('Wrong'));
      expect(service.peers, isEmpty);
    });

    test('presence refresh updates state and last seen only when reachable',
        () async {
      final store = _MapStore();
      var status = 401;
      final client = BtshareClient(
        transport: (method, uri, {headers = const {}, body, bodyStream, contentLength}) async {
          if (uri.path == '/pair') {
            return BtshareHttpResponse(
                200, jsonEncode({'ok': true, 'token': 'tok'}));
          }
          expect(headers['X-BT-Pair'], 'tok');
          return BtshareHttpResponse(status, '{"ok":true}');
        },
      );
      final service = BtshareService(store: store, client: client);
      await service.add('192.168.1.10', 'BT-AAAA');
      final seenAtAdd = service.peers.single.lastSeenMs;
      expect(await service.refreshPresence(service.peers.single),
          BtsharePresence.unpaired);
      expect(service.peers.single.lastSeenMs, seenAtAdd);
      status = 200;
      expect(await service.refreshPresence(service.peers.single),
          BtsharePresence.reachable);
      expect(service.peers.single.lastSeenMs, greaterThanOrEqualTo(seenAtAdd!));
    });

    test('upload streams the file, never whole in memory', () async {
      // Item 12: body arrives as a stream with exact contentLength;
      // the client must not pass a whole-file byte body.
      final dir = await Directory.systemTemp.createTemp('btshare-test');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/song.mp3');
      final payload = List<int>.generate(300000, (i) => i & 0xff);
      await file.writeAsBytes(payload);
      late List<int> received;
      late int? declaredLength;
      final client = BtshareClient(
        transport: (method, uri,
            {headers = const {}, body, bodyStream, contentLength}) async {
          expect(body, isNull);
          expect(bodyStream, isNotNull);
          declaredLength = contentLength;
          received = await bodyStream!
              .fold(<int>[], (all, chunk) => all..addAll(chunk));
          return BtshareHttpResponse(200, jsonEncode({'saved': 1}));
        },
      );
      const peer = BtsharePeer(baseUrl: 'http://10.0.0.2:18765', token: 'tok');
      expect(await client.uploadFile(peer, file, 'song.mp3'), 1);
      expect(declaredLength, received.length);
      expect(received.length, greaterThan(payload.length));
      // Payload bytes appear verbatim inside the multipart body.
      final start = received.indexOf(payload[0]);
      expect(received.sublist(start, start + 1000), payload.sublist(0, 1000));
    });
  });
}
