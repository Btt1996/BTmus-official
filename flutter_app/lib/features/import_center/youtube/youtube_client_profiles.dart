import 'dart:convert';

/// InnerTube client profiles for the built-in YouTube import
/// (Ahmed, 2026-12-27). A profile is only facts about a real
/// YouTube client — its name, version, numeric id and user agent —
/// the same facts every YouTube app sends about itself. BTmus's
/// extractor is our own thin client; no third-party extractor code.
///
/// Profiles are updateable without a new build: Import settings key
/// `youtubeClientProfiles` (or a mod `youtube` module) replaces this
/// list after strict validation, so a YouTube client change can be
/// fixed by a settings zip instead of a new IPA.
class YoutubeClientProfile {
  const YoutubeClientProfile({
    required this.clientName,
    required this.clientId,
    required this.clientVersion,
    required this.userAgent,
    this.deviceMake,
    this.deviceModel,
    this.osName,
    this.osVersion,
    this.androidSdkVersion,
  });

  /// InnerTube `clientName`, e.g. `VISIONOS`.
  final String clientName;

  /// Numeric id sent as `X-YouTube-Client-Name`.
  final int clientId;

  final String clientVersion;

  /// Sent on the player request AND on every media download from
  /// this profile (client-to-media user-agent affinity: googlevideo
  /// refuses media fetched under a different client's agent).
  final String userAgent;

  final String? deviceMake;
  final String? deviceModel;
  final String? osName;
  final String? osVersion;
  final int? androidSdkVersion;

  /// The `context.client` object for the player request.
  Map<String, Object?> clientContext({String? visitorData}) => {
        'clientName': clientName,
        'clientVersion': clientVersion,
        if (deviceMake != null) 'deviceMake': deviceMake,
        if (deviceModel != null) 'deviceModel': deviceModel,
        'userAgent': userAgent,
        if (osName != null) 'osName': osName,
        if (osVersion != null) 'osVersion': osVersion,
        if (androidSdkVersion != null)
          'androidSdkVersion': androidSdkVersion,
        'hl': 'en',
        'gl': 'US',
        'utcOffsetMinutes': 0,
        if (visitorData != null && visitorData.isNotEmpty)
          'visitorData': visitorData,
      };

  Map<String, Object?> toJson() => {
        'clientName': clientName,
        'clientId': clientId,
        'clientVersion': clientVersion,
        'userAgent': userAgent,
        if (deviceMake != null) 'deviceMake': deviceMake,
        if (deviceModel != null) 'deviceModel': deviceModel,
        if (osName != null) 'osName': osName,
        if (osVersion != null) 'osVersion': osVersion,
        if (androidSdkVersion != null)
          'androidSdkVersion': androidSdkVersion,
      };

  @override
  bool operator ==(Object other) =>
      other is YoutubeClientProfile &&
      other.clientName == clientName &&
      other.clientId == clientId &&
      other.clientVersion == clientVersion &&
      other.userAgent == userAgent &&
      other.deviceMake == deviceMake &&
      other.deviceModel == deviceModel &&
      other.osName == osName &&
      other.osVersion == osVersion &&
      other.androidSdkVersion == androidSdkVersion;

  @override
  int get hashCode => Object.hash(clientName, clientId, clientVersion,
      userAgent, deviceMake, deviceModel, osName, osVersion,
      androidSdkVersion);

  @override
  String toString() => '$clientName/$clientVersion';
}

/// Built-in fallback order, verified live 2026-12-27:
/// VISIONOS answers with direct stream URLs and an HLS manifest, no
/// PO token and no signature solving; IOS_PRODUCER answers with
/// H.264 + AAC only, which is exactly what BTmus wants for audio.
abstract final class YoutubeClientProfiles {
  /// SharedPreferences key written by Import settings.
  static const settingsPrefsKey = 'btmu_youtube_client_profiles';

  /// SharedPreferences key written by a mod `youtube` module.
  /// Settings override wins over mod, mod wins over defaults.
  static const modPrefsKey = 'btmu_youtube_client_profiles_mod';

  /// Last visitorData YouTube handed this phone. Sending it back is
  /// what turns the first "sign in to confirm you're not a bot"
  /// answer into a normal one, so it is kept between imports.
  static const visitorDataPrefsKey = 'btmu_youtube_visitor_data';

  static const maxProfiles = 6;

  static const defaults = <YoutubeClientProfile>[
    YoutubeClientProfile(
      clientName: 'VISIONOS',
      clientId: 101,
      clientVersion: '1.02',
      userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) '
          'AppleWebKit/605.1.15 (KHTML, like Gecko) '
          'Version/26.0 Safari/605.1.15',
      deviceMake: 'Apple',
      deviceModel: 'RealityDevice14,1',
      osName: 'visionOS',
      osVersion: '26.0.23M336',
    ),
    YoutubeClientProfile(
      clientName: 'IOS_PRODUCER',
      clientId: 92,
      clientVersion: '0.147.945',
      userAgent: 'com.google.ios.youtubeproducer/0.147.945 '
          '(iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)',
      deviceMake: 'Apple',
      deviceModel: 'iPhone16,2',
      osName: 'iPhone',
      osVersion: '18.3.2.22D82',
    ),
  ];

  static final _clientNameRe = RegExp(r'^[A-Z][A-Z0-9_]{1,31}$');
  static final _versionRe = RegExp(r'^[0-9][0-9A-Za-z.\-]{0,31}$');
  static final _controlRe = RegExp(r'[\x00-\x1F\x7F]');

  static const _allowedKeys = {
    'clientName',
    'clientId',
    'clientVersion',
    'userAgent',
    'deviceMake',
    'deviceModel',
    'osName',
    'osVersion',
    'androidSdkVersion',
  };

  /// Strictly validates an override list from Import settings or a
  /// mod. Throws [FormatException] with a human reason on the first
  /// problem — a half-valid list is never applied, because a broken
  /// profile list would silently kill the whole YouTube import.
  /// No secrets: unknown keys (tokens, keys, cookies) are rejected.
  static List<YoutubeClientProfile> parseOverride(Object? raw) {
    if (raw is! List) {
      throw const FormatException(
          'youtubeClientProfiles must be a list of client profiles.');
    }
    if (raw.isEmpty || raw.length > maxProfiles) {
      throw FormatException(
          'youtubeClientProfiles must hold 1 to $maxProfiles profiles.');
    }
    final out = <YoutubeClientProfile>[];
    final seen = <String>{};
    for (var i = 0; i < raw.length; i++) {
      final entry = raw[i];
      final where = 'youtubeClientProfiles[$i]';
      if (entry is! Map) {
        throw FormatException('$where must be an object.');
      }
      for (final key in entry.keys) {
        if (!_allowedKeys.contains(key)) {
          throw FormatException(
              '$where has unknown key "$key" — only client facts '
              '(name, id, version, user agent, device, OS) are '
              'allowed, never secrets.');
        }
      }
      String reqString(String key, int maxLength) {
        final v = entry[key];
        if (v is! String || v.trim().isEmpty) {
          throw FormatException('$where.$key must be a non-empty string.');
        }
        final text = v.trim();
        if (text.length > maxLength || _controlRe.hasMatch(text)) {
          throw FormatException(
              '$where.$key is too long or contains control characters.');
        }
        return text;
      }

      String? optString(String key, int maxLength) {
        if (entry[key] == null) return null;
        return reqString(key, maxLength);
      }

      final clientName = reqString('clientName', 32);
      if (!_clientNameRe.hasMatch(clientName)) {
        throw FormatException(
            '$where.clientName "$clientName" is not a client name '
            '(uppercase letters, digits and underscores).');
      }
      if (!seen.add(clientName)) {
        throw FormatException(
            '$where.clientName "$clientName" is listed twice.');
      }
      final clientId = entry['clientId'];
      if (clientId is! int || clientId < 1 || clientId > 999) {
        throw FormatException(
            '$where.clientId must be a number from 1 to 999.');
      }
      final clientVersion = reqString('clientVersion', 32);
      if (!_versionRe.hasMatch(clientVersion)) {
        throw FormatException(
            '$where.clientVersion "$clientVersion" is not a version.');
      }
      final userAgent = reqString('userAgent', 300);
      if (userAgent.length < 10) {
        throw FormatException('$where.userAgent is too short.');
      }
      final sdk = entry['androidSdkVersion'];
      if (sdk != null && (sdk is! int || sdk < 1 || sdk > 999)) {
        throw FormatException(
            '$where.androidSdkVersion must be a number from 1 to 999.');
      }
      out.add(YoutubeClientProfile(
        clientName: clientName,
        clientId: clientId,
        clientVersion: clientVersion,
        userAgent: userAgent,
        deviceMake: optString('deviceMake', 64),
        deviceModel: optString('deviceModel', 64),
        osName: optString('osName', 64),
        osVersion: optString('osVersion', 32),
        androidSdkVersion: sdk as int?,
      ));
    }
    return out;
  }

  /// Encodes profiles for SharedPreferences.
  static String encode(List<YoutubeClientProfile> profiles) =>
      jsonEncode([for (final p in profiles) p.toJson()]);

  /// Decodes a stored override. Null when absent or invalid — the
  /// caller falls back to the next source instead of failing the
  /// import over a stale stored list.
  static List<YoutubeClientProfile>? tryDecodeStored(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    try {
      return parseOverride(jsonDecode(raw));
    } catch (_) {
      return null;
    }
  }

  /// Settings override, else mod override, else built-in defaults.
  static List<YoutubeClientProfile> resolve({
    String? settingsRaw,
    String? modRaw,
  }) =>
      tryDecodeStored(settingsRaw) ??
      tryDecodeStored(modRaw) ??
      defaults;
}
