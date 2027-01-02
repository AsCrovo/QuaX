import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:pref/pref.dart';
import 'package:quax/constants.dart';
import 'package:quax/sync/sync_http_server.dart';
import 'package:quax/sync/sync_models.dart';

/// Operating role of this QuaX Mod installation.
enum SyncRole {
  /// Default native mode: zero sync overhead, direct X requests.
  standalone,

  /// Collector device: runs background collection, LAN HTTP server, and optional WS relay tunnel.
  server,

  /// Primary reader device: pulls group feeds strictly from collector (zero direct X feed requests)
  /// and optionally proxies details, profiles, and day search.
  client,
}

/// Collector quiet-window preference stored in [PrefService].
enum SyncQuietSetting {
  slowDown,
  pause,
  off,
}

SyncRole parseSyncRole(String? raw) => SyncRole.values.asNameMap()[raw] ?? SyncRole.standalone;

SyncQuietSetting parseSyncQuietSetting(String? raw) =>
    SyncQuietSetting.values.asNameMap()[raw] ?? SyncQuietSetting.slowDown;

/// Default [PrefService] values registered at startup.
const Map<String, Object> syncPrefDefaults = {
  optionSyncRole: 'standalone',
  optionSyncServerPort: defaultSyncServerPort,
  optionSyncServerToken: '',
  optionSyncServerRequestIntervalSeconds: SyncCollectorConfig.defaultRequestIntervalSeconds,
  optionSyncServerRoundIntervalMinutes: SyncCollectorConfig.defaultRoundIntervalMinutes,
  optionSyncServerQuietStartHour: SyncCollectorConfig.defaultQuietStartHour,
  optionSyncServerQuietEndHour: SyncCollectorConfig.defaultQuietEndHour,
  optionSyncServerQuietMode: 'slowDown',
  optionSyncServerRetentionDays: 14,
  optionSyncServerAutoStart: true,
  optionSyncServerRelayEnabled: false,
  optionSyncServerRelayUrl: '',
  optionSyncClientLanUrl: '',
  optionSyncClientRemoteUrl: '',
  optionSyncClientToken: '',
  optionSyncClientAutoSync: true,
  optionSyncClientPreferProxy: false,
  optionSyncClientLastSeq: 0,
};

/// Generates a cryptographically secure 32-byte (64 hex chars) Bearer token.
String generateSyncToken({Random? random}) {
  final rng = random ?? Random.secure();
  final buffer = StringBuffer();
  for (var i = 0; i < 32; i++) {
    buffer.write(rng.nextInt(256).toRadixString(16).padLeft(2, '0'));
  }
  return buffer.toString();
}

/// Returns true when read-only endpoints (details, profiles, day browse) should route through the collector proxy.
bool shouldUseSyncProxy({
  required SyncRole role,
  required bool preferProxy,
  required bool hasLocalAccount,
}) => role == SyncRole.client && (!hasLocalAccount || preferProxy);

/// Immutable snapshot of all sync-related preferences.
class SyncSettingsData {
  final SyncRole role;
  final int serverPort;
  final String serverToken;
  final int requestIntervalSeconds;
  final int roundIntervalMinutes;
  final int quietStartHour;
  final int quietEndHour;
  final SyncQuietSetting quietSetting;
  final int retentionDays;
  final bool serverAutoStart;
  final bool relayEnabled;
  final String relayUrl;

  final String clientLanUrl;
  final String clientRemoteUrl;
  final String clientToken;
  final bool clientAutoSync;
  final bool clientPreferProxy;
  final int clientLastSeq;

  const SyncSettingsData({
    this.role = SyncRole.standalone,
    this.serverPort = defaultSyncServerPort,
    this.serverToken = '',
    this.requestIntervalSeconds = SyncCollectorConfig.defaultRequestIntervalSeconds,
    this.roundIntervalMinutes = SyncCollectorConfig.defaultRoundIntervalMinutes,
    this.quietStartHour = SyncCollectorConfig.defaultQuietStartHour,
    this.quietEndHour = SyncCollectorConfig.defaultQuietEndHour,
    this.quietSetting = SyncQuietSetting.slowDown,
    this.retentionDays = 14,
    this.serverAutoStart = true,
    this.relayEnabled = false,
    this.relayUrl = '',
    this.clientLanUrl = '',
    this.clientRemoteUrl = '',
    this.clientToken = '',
    this.clientAutoSync = true,
    this.clientPreferProxy = false,
    this.clientLastSeq = 0,
  });

  factory SyncSettingsData.fromPrefs(BasePrefService prefs) => SyncSettingsData(
    role: parseSyncRole(prefs.get<String>(optionSyncRole)),
    serverPort: (prefs.get<int>(optionSyncServerPort) ?? defaultSyncServerPort).clamp(1024, 65535),
    serverToken: (prefs.get<String>(optionSyncServerToken) ?? '').trim(),
    requestIntervalSeconds: (prefs.get<int>(optionSyncServerRequestIntervalSeconds) ??
            SyncCollectorConfig.defaultRequestIntervalSeconds)
        .clamp(
          SyncCollectorConfig.minAllowedRequestIntervalSeconds,
          SyncCollectorConfig.maxAllowedRequestIntervalSeconds,
        ),
    roundIntervalMinutes: (prefs.get<int>(optionSyncServerRoundIntervalMinutes) ??
            SyncCollectorConfig.defaultRoundIntervalMinutes)
        .clamp(
          SyncCollectorConfig.minAllowedRoundIntervalMinutes,
          SyncCollectorConfig.maxAllowedRoundIntervalMinutes,
        ),
    quietStartHour: (prefs.get<int>(optionSyncServerQuietStartHour) ?? SyncCollectorConfig.defaultQuietStartHour)
        .clamp(0, 23),
    quietEndHour: (prefs.get<int>(optionSyncServerQuietEndHour) ?? SyncCollectorConfig.defaultQuietEndHour)
        .clamp(0, 23),
    quietSetting: parseSyncQuietSetting(prefs.get<String>(optionSyncServerQuietMode)),
    retentionDays: (prefs.get<int>(optionSyncServerRetentionDays) ?? 14).clamp(1, 365),
    serverAutoStart: prefs.get<bool>(optionSyncServerAutoStart) ?? true,
    relayEnabled: prefs.get<bool>(optionSyncServerRelayEnabled) ?? false,
    relayUrl: (prefs.get<String>(optionSyncServerRelayUrl) ?? '').trim(),
    clientLanUrl: normalizeSyncBaseUrl(prefs.get<String>(optionSyncClientLanUrl) ?? ''),
    clientRemoteUrl: normalizeSyncBaseUrl(prefs.get<String>(optionSyncClientRemoteUrl) ?? ''),
    clientToken: (prefs.get<String>(optionSyncClientToken) ?? '').trim(),
    clientAutoSync: prefs.get<bool>(optionSyncClientAutoSync) ?? true,
    clientPreferProxy: prefs.get<bool>(optionSyncClientPreferProxy) ?? false,
    clientLastSeq: max(0, prefs.get<int>(optionSyncClientLastSeq) ?? 0),
  );

  bool get hasClientConfig =>
      clientToken.isNotEmpty && (clientLanUrl.isNotEmpty || clientRemoteUrl.isNotEmpty);

  SyncCollectorConfig toCollectorConfig() => SyncCollectorConfig(
    minRequestIntervalSeconds: requestIntervalSeconds,
    roundIntervalMinutes: roundIntervalMinutes,
    quietStartHour: quietSetting == SyncQuietSetting.off ? 0 : quietStartHour,
    quietEndHour: quietSetting == SyncQuietSetting.off ? 0 : quietEndHour,
    quietMode: quietSetting == SyncQuietSetting.pause ? SyncQuietMode.pause : SyncQuietMode.slowDown,
  );
}

/// Normalizes a user-supplied base URL (strips trailing slashes and surrounding whitespace).
String normalizeSyncBaseUrl(String raw) {
  var value = raw.trim();
  if (value.isEmpty) return '';
  while (value.endsWith('/')) {
    value = value.substring(0, value.length - 1);
  }
  return value;
}

/// Derives the client HTTPS/HTTP sync base URL from a collector WSS/WS relay URL.
///
/// Example: `wss://relay.example.com/quax-sync/tunnel` -> `https://relay.example.com/quax-sync`.
String deriveRemoteBaseUrlFromRelayUrl(String rawRelayUrl) {
  final trimmed = rawRelayUrl.trim();
  if (trimmed.isEmpty) return '';
  final uri = Uri.tryParse(trimmed);
  if (uri == null || uri.host.isEmpty) return '';
  final scheme = switch (uri.scheme.toLowerCase()) {
    'wss' => 'https',
    'ws' => 'http',
    'https' => 'https',
    'http' => 'http',
    _ => '',
  };
  if (scheme.isEmpty) return '';
  var path = uri.path;
  while (path.endsWith('/')) {
    path = path.substring(0, path.length - 1);
  }
  if (path.endsWith('/tunnel')) {
    path = path.substring(0, path.length - '/tunnel'.length);
  }
  final built = Uri(
    scheme: scheme,
    userInfo: uri.userInfo,
    host: uri.host,
    port: uri.hasPort ? uri.port : null,
    path: path,
  ).toString();
  return normalizeSyncBaseUrl(built);
}

/// Discovers non-loopback IPv4 addresses on this device, prioritizing typical private LAN subnets.
Future<List<String>> discoverLocalIpv4Addresses() async {
  try {
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
      includeLoopback: false,
      includeLinkLocal: false,
    );
    final addresses = <String>{};
    for (final interface in interfaces) {
      for (final address in interface.addresses) {
        final ip = address.address.trim();
        if (ip.isEmpty || ip.startsWith('127.') || ip.startsWith('169.254.')) continue;
        addresses.add(ip);
      }
    }
    final sorted = addresses.toList()..sort((a, b) => _lanPriority(a).compareTo(_lanPriority(b)));
    return sorted;
  } catch (_) {
    return const [];
  }
}

int _lanPriority(String ip) {
  if (ip.startsWith('192.168.')) return 0;
  if (ip.startsWith('10.')) return 1;
  if (RegExp(r'^172\.(1[6-9]|2\d|3[01])\.').hasMatch(ip)) return 2;
  return 3;
}

/// Exportable/importable pairing bundle exchanged between collector phone and primary reader phone.
class SyncPairingPayload {
  final String lanUrl;
  final String remoteUrl;
  final String token;

  const SyncPairingPayload({
    this.lanUrl = '',
    this.remoteUrl = '',
    required this.token,
  });

  Map<String, dynamic> toJson() => {
    'v': 1,
    if (lanUrl.isNotEmpty) 'lanUrl': normalizeSyncBaseUrl(lanUrl),
    if (remoteUrl.isNotEmpty) 'remoteUrl': normalizeSyncBaseUrl(remoteUrl),
    'token': token.trim(),
  };

  /// Encodes as compact JSON (human-readable) or base64url when [base64] is true.
  String encode({bool base64 = false}) {
    final json = jsonEncode(toJson());
    if (!base64) return json;
    return base64UrlEncode(utf8.encode(json));
  }

  /// Parses either raw JSON or base64/base64url-encoded JSON.
  /// Throws [FormatException] when invalid or missing required fields.
  factory SyncPairingPayload.parse(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('Pairing payload is empty');
    }
    String jsonText = trimmed;
    if (!trimmed.startsWith('{')) {
      try {
        final padded = base64Url.normalize(trimmed);
        jsonText = utf8.decode(base64Url.decode(padded));
      } catch (_) {
        try {
          final padded = base64.normalize(trimmed);
          jsonText = utf8.decode(base64.decode(padded));
        } catch (_) {
          throw const FormatException('Invalid pairing JSON or Base64');
        }
      }
    }
    final decoded = jsonDecode(jsonText);
    if (decoded is! Map) {
      throw const FormatException('Pairing payload must be a JSON object');
    }
    final lanUrl = normalizeSyncBaseUrl((decoded['lanUrl'] ?? decoded['lan_url'] ?? '').toString());
    final remoteUrl = normalizeSyncBaseUrl((decoded['remoteUrl'] ?? decoded['remote_url'] ?? '').toString());
    final token = (decoded['token'] ?? '').toString().trim();
    if (token.isEmpty) {
      throw const FormatException('Pairing payload is missing token');
    }
    if (lanUrl.isEmpty && remoteUrl.isEmpty) {
      throw const FormatException('Pairing payload must include lanUrl or remoteUrl');
    }
    return SyncPairingPayload(lanUrl: lanUrl, remoteUrl: remoteUrl, token: token);
  }
}
