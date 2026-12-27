import 'dart:convert';

import 'package:btmu/features/import_center/youtube/youtube_client_profiles.dart';
import 'package:btmu/features/settings/settings_import.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('built-in defaults', () {
    test('VISIONOS first, IOS_PRODUCER fallback', () {
      expect(YoutubeClientProfiles.defaults.map((p) => p.clientName),
          ['VISIONOS', 'IOS_PRODUCER']);
      expect(YoutubeClientProfiles.defaults.first.clientId, 101);
      expect(YoutubeClientProfiles.defaults.last.clientId, 92);
    });

    test('client context carries facts and visitorData', () {
      final ctx = YoutubeClientProfiles.defaults.first
          .clientContext(visitorData: 'visitor-123');
      expect(ctx['clientName'], 'VISIONOS');
      expect(ctx['visitorData'], 'visitor-123');
      expect(ctx['userAgent'], contains('Safari'));
    });
  });

  group('parseOverride strict validation', () {
    Map<String, Object?> good() => {
          'clientName': 'VISIONOS',
          'clientId': 101,
          'clientVersion': '1.03',
          'userAgent': 'Mozilla/5.0 (Macintosh) Safari/605.1.15',
          'deviceMake': 'Apple',
          'osName': 'visionOS',
          'osVersion': '26.1.0',
        };

    test('accepts a valid list and preserves order', () {
      final profiles = YoutubeClientProfiles.parseOverride([
        good(),
        {
          'clientName': 'IOS_PRODUCER',
          'clientId': 92,
          'clientVersion': '0.148.0',
          'userAgent': 'com.google.ios.youtubeproducer/0.148.0',
        },
      ]);
      expect(profiles.map((p) => p.clientName),
          ['VISIONOS', 'IOS_PRODUCER']);
      expect(profiles.first.clientVersion, '1.03');
    });

    test('rejects secrets and unknown keys', () {
      expect(
          () => YoutubeClientProfiles.parseOverride([
                {...good(), 'token': 'abc'}
              ]),
          throwsFormatException);
      expect(
          () => YoutubeClientProfiles.parseOverride([
                {...good(), 'apiKey': 'abc'}
              ]),
          throwsFormatException);
      expect(
          () => YoutubeClientProfiles.parseOverride([
                {...good(), 'cookie': 'abc'}
              ]),
          throwsFormatException);
    });

    test('rejects bad shapes and bounds', () {
      expect(() => YoutubeClientProfiles.parseOverride('nope'),
          throwsFormatException);
      expect(() => YoutubeClientProfiles.parseOverride([]),
          throwsFormatException);
      expect(
          () => YoutubeClientProfiles.parseOverride(
              List.generate(7, (_) => good())),
          throwsFormatException);
      expect(
          () => YoutubeClientProfiles.parseOverride([good(), good()]),
          throwsFormatException); // duplicate clientName
      expect(
          () => YoutubeClientProfiles.parseOverride([
                {...good(), 'clientName': 'visionos'}
              ]),
          throwsFormatException);
      expect(
          () => YoutubeClientProfiles.parseOverride([
                {...good(), 'clientId': 0}
              ]),
          throwsFormatException);
      expect(
          () => YoutubeClientProfiles.parseOverride([
                {...good(), 'clientId': '101'}
              ]),
          throwsFormatException);
      expect(
          () => YoutubeClientProfiles.parseOverride([
                {...good(), 'clientVersion': 'v1; rm -rf'}
              ]),
          throwsFormatException);
      expect(
          () => YoutubeClientProfiles.parseOverride([
                {...good(), 'userAgent': 'x' * 301}
              ]),
          throwsFormatException);
      expect(
          () => YoutubeClientProfiles.parseOverride([
                {...good(), 'userAgent': 'bad\r\nInjected: 1'}
              ]),
          throwsFormatException);
    });
  });

  group('resolve precedence', () {
    String encodeOne(String version) =>
        YoutubeClientProfiles.encode([
          YoutubeClientProfile(
            clientName: 'VISIONOS',
            clientId: 101,
            clientVersion: version,
            userAgent: 'Mozilla/5.0 (Macintosh) Safari/605.1.15',
          ),
        ]);

    test('settings beats mod beats defaults', () {
      expect(
          YoutubeClientProfiles.resolve(
                  settingsRaw: encodeOne('9.9'), modRaw: encodeOne('8.8'))
              .first
              .clientVersion,
          '9.9');
      expect(
          YoutubeClientProfiles.resolve(modRaw: encodeOne('8.8'))
              .first
              .clientVersion,
          '8.8');
      expect(YoutubeClientProfiles.resolve().first.clientName, 'VISIONOS');
    });

    test('broken stored override falls back instead of failing', () {
      expect(
          YoutubeClientProfiles.resolve(settingsRaw: '{broken')
              .first
              .clientName,
          'VISIONOS');
      expect(
          YoutubeClientProfiles.resolve(
                  settingsRaw: '[{"clientName":"x"}]',
                  modRaw: encodeOne('8.8'))
              .first
              .clientVersion,
          '8.8');
    });
  });

  group('Import settings allowlist', () {
    test('youtubeClientProfiles applies and persists', () async {
      SharedPreferences.setMockInitialValues({});
      final report = await SettingsImport.applyJson(jsonEncode({
        'btmusSettings': 1,
        'settings': {
          'youtubeClientProfiles': [
            {
              'clientName': 'VISIONOS',
              'clientId': 101,
              'clientVersion': '1.03',
              'userAgent': 'Mozilla/5.0 (Macintosh) Safari/605.1.15',
            },
          ],
        },
      }));
      expect(report.applied, contains('youtubeClientProfiles'));
      final prefs = await SharedPreferences.getInstance();
      final stored =
          prefs.getString(YoutubeClientProfiles.settingsPrefsKey);
      expect(
          YoutubeClientProfiles.tryDecodeStored(stored)?.first.clientVersion,
          '1.03');
    });

    test('invalid profiles are rejected whole, defaults stay', () async {
      SharedPreferences.setMockInitialValues({});
      final report = await SettingsImport.applyJson(jsonEncode({
        'btmusSettings': 1,
        'settings': {
          'youtubeClientProfiles': [
            {
              'clientName': 'VISIONOS',
              'clientId': 101,
              'clientVersion': '1.03',
              'userAgent': 'Mozilla/5.0 (Macintosh) Safari/605.1.15',
              'token': 'secret',
            },
          ],
        },
      }));
      expect(report.applied, isNot(contains('youtubeClientProfiles')));
      expect(report.rejected.join(), contains('youtubeClientProfiles'));
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(YoutubeClientProfiles.settingsPrefsKey),
          isNull);
    });
  });
}
