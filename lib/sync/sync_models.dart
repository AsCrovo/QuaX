import 'dart:convert';

import 'package:crypto/crypto.dart';

/// Behavior during the collector quiet window.
enum SyncQuietMode { slowDown, pause }

/// High-level lifecycle phase of [SyncCollectorService].
enum SyncCollectorPhase {
  idle,
  running,
  sleeping,
  rateLimited,
  pausedQuietHours,
  circuitBroken,
  stopped,
}

/// Configurable pacing and safety limits for the collector service.
class SyncCollectorConfig {
  static const int minAllowedRequestIntervalSeconds = 60;
  static const int maxAllowedRequestIntervalSeconds = 300;
  static const int minAllowedRoundIntervalMinutes = 10;
  static const int maxAllowedRoundIntervalMinutes = 60;
  static const int defaultRequestIntervalSeconds = 90;
  static const int defaultRoundIntervalMinutes = 20;
  static const int defaultQuietStartHour = 2;
  static const int defaultQuietEndHour = 7;
  static const int defaultQuietRoundIntervalMinutes = 60;
  static const int defaultMaxBackfillPages = 5;
  static const int defaultJitterMaxSeconds = 15;

  final int minRequestIntervalSeconds;
  final int roundIntervalMinutes;
  final int quietStartHour;
  final int quietEndHour;
  final SyncQuietMode quietMode;
  final int quietRoundIntervalMinutes;
  final int maxBackfillPages;
  final int jitterMaxSeconds;

  SyncCollectorConfig({
    int minRequestIntervalSeconds = defaultRequestIntervalSeconds,
    int roundIntervalMinutes = defaultRoundIntervalMinutes,
    this.quietStartHour = defaultQuietStartHour,
    this.quietEndHour = defaultQuietEndHour,
    this.quietMode = SyncQuietMode.slowDown,
    int quietRoundIntervalMinutes = defaultQuietRoundIntervalMinutes,
    int maxBackfillPages = defaultMaxBackfillPages,
    int jitterMaxSeconds = defaultJitterMaxSeconds,
  }) : minRequestIntervalSeconds = minRequestIntervalSeconds.clamp(
         minAllowedRequestIntervalSeconds,
         maxAllowedRequestIntervalSeconds,
       ),
       roundIntervalMinutes = roundIntervalMinutes.clamp(
         minAllowedRoundIntervalMinutes,
         maxAllowedRoundIntervalMinutes,
       ),
       quietRoundIntervalMinutes = quietRoundIntervalMinutes.clamp(15, 180),
       maxBackfillPages = maxBackfillPages.clamp(0, 10),
       jitterMaxSeconds = jitterMaxSeconds.clamp(0, 60);

  Duration get minRequestInterval => Duration(seconds: minRequestIntervalSeconds);

  Duration get roundInterval => Duration(minutes: roundIntervalMinutes);

  Duration get quietRoundInterval => Duration(minutes: quietRoundIntervalMinutes);

  /// Returns true when [time]'s local hour falls within `[quietStartHour, quietEndHour)`.
  /// Supports both same-day windows (e.g. 2..7) and wrap-around windows (e.g. 23..7).
  bool isQuietHour(DateTime time) {
    if (quietStartHour == quietEndHour) return false;
    final hour = time.hour;
    if (quietStartHour < quietEndHour) {
      return hour >= quietStartHour && hour < quietEndHour;
    }
    return hour >= quietStartHour || hour < quietEndHour;
  }

  /// Duration from [time] until the current quiet window ends, or [Duration.zero] if not quiet.
  Duration durationUntilQuietEnd(DateTime time) {
    if (!isQuietHour(time)) return Duration.zero;
    var end = DateTime(time.year, time.month, time.day, quietEndHour);
    if (!end.isAfter(time)) {
      end = end.add(const Duration(days: 1));
    }
    return end.difference(time);
  }
}

/// Immutable status snapshot reported by [SyncCollectorService].
class SyncCollectorStatus {
  final bool enabled;
  final SyncCollectorPhase phase;
  final DateTime? lastPollAt;
  final DateTime? nextPollAt;
  final String? lastError;
  final String? alertCode;
  final String? alertMessage;
  final int totalChunks;
  final int completedChunksInRound;
  final int gapCount;
  final int collectedToday;
  final int latestSeq;
  final int minAvailableSeq;
  final String accountHealth;

  const SyncCollectorStatus({
    this.enabled = false,
    this.phase = SyncCollectorPhase.idle,
    this.lastPollAt,
    this.nextPollAt,
    this.lastError,
    this.alertCode,
    this.alertMessage,
    this.totalChunks = 0,
    this.completedChunksInRound = 0,
    this.gapCount = 0,
    this.collectedToday = 0,
    this.latestSeq = 0,
    this.minAvailableSeq = 0,
    this.accountHealth = 'unknown',
  });

  SyncCollectorStatus copyWith({
    bool? enabled,
    SyncCollectorPhase? phase,
    DateTime? lastPollAt,
    DateTime? nextPollAt,
    bool clearNextPollAt = false,
    String? lastError,
    bool clearError = false,
    String? alertCode,
    String? alertMessage,
    bool clearAlert = false,
    int? totalChunks,
    int? completedChunksInRound,
    int? gapCount,
    int? collectedToday,
    int? latestSeq,
    int? minAvailableSeq,
    String? accountHealth,
  }) => SyncCollectorStatus(
    enabled: enabled ?? this.enabled,
    phase: phase ?? this.phase,
    lastPollAt: lastPollAt ?? this.lastPollAt,
    nextPollAt: clearNextPollAt ? null : (nextPollAt ?? this.nextPollAt),
    lastError: clearError ? null : (lastError ?? this.lastError),
    alertCode: clearAlert ? null : (alertCode ?? this.alertCode),
    alertMessage: clearAlert ? null : (alertMessage ?? this.alertMessage),
    totalChunks: totalChunks ?? this.totalChunks,
    completedChunksInRound: completedChunksInRound ?? this.completedChunksInRound,
    gapCount: gapCount ?? this.gapCount,
    collectedToday: collectedToday ?? this.collectedToday,
    latestSeq: latestSeq ?? this.latestSeq,
    minAvailableSeq: minAvailableSeq ?? this.minAvailableSeq,
    accountHealth: accountHealth ?? this.accountHealth,
  );

  Map<String, dynamic> toJson() => {
    'enabled': enabled,
    'phase': phase.name,
    'last_poll_at': lastPollAt?.millisecondsSinceEpoch,
    'next_poll_at': nextPollAt?.millisecondsSinceEpoch,
    'last_error': lastError,
    'alert_code': alertCode,
    'alert_message': alertMessage,
    'total_chunks': totalChunks,
    'completed_chunks_in_round': completedChunksInRound,
    'gap_count': gapCount,
    'collected_today': collectedToday,
    'latest_seq': latestSeq,
    'min_available_seq': minAvailableSeq,
    'account_health': accountHealth,
  };
}

/// Bounded in-memory TTL cache for read-only proxy endpoints to avoid redundant X API calls.
class SyncProxyCache {
  final Duration ttl;
  final int maxEntries;
  final DateTime Function() _now;
  final Map<String, ({DateTime expiresAt, Map<String, dynamic> payload})> _entries = {};

  SyncProxyCache({
    this.ttl = const Duration(seconds: 60),
    this.maxEntries = 100,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  Map<String, dynamic>? get(String key) {
    final entry = _entries[key];
    if (entry == null) return null;
    if (!_now().isBefore(entry.expiresAt)) {
      _entries.remove(key);
      return null;
    }
    return entry.payload;
  }

  void put(String key, Map<String, dynamic> payload) {
    if (maxEntries <= 0) return;
    _entries.remove(key);
    while (_entries.length >= maxEntries) {
      _entries.remove(_entries.keys.first);
    }
    _entries[key] = (expiresAt: _now().add(ttl), payload: payload);
  }

  void clear() => _entries.clear();
}

/// Constant-time comparison for bearer tokens and relay credentials.
bool constantTimeEquals(String a, String b) {
  final digestA = sha256.convert(utf8.encode(a)).bytes;
  final digestB = sha256.convert(utf8.encode(b)).bytes;
  var diff = a.length ^ b.length;
  for (var i = 0; i < digestA.length; i++) {
    diff |= digestA[i] ^ digestB[i];
  }
  return diff == 0;
}

/// Normalizes a request path by stripping an optional deployment prefix (e.g. `/quax-sync`).
///
/// For example, `/quax-sync/v1/sync` with prefix `/quax-sync` becomes `/v1/sync`.
/// Also handles trailing slashes cleanly on prefixes.
String normalizeSyncPath(String rawPath, {String basePathPrefix = ''}) {
  final path = rawPath.startsWith('/') ? rawPath : '/$rawPath';
  final normalizedPrefix = _normalizePrefix(basePathPrefix);
  if (normalizedPrefix.isNotEmpty) {
    if (path == normalizedPrefix) return '/';
    if (path.startsWith('$normalizedPrefix/')) {
      return path.substring(normalizedPrefix.length);
    }
  }
  return path;
}

String _normalizePrefix(String prefix) {
  var value = prefix.trim();
  if (value.isEmpty || value == '/') return '';
  if (!value.startsWith('/')) value = '/$value';
  while (value.length > 1 && value.endsWith('/')) {
    value = value.substring(0, value.length - 1);
  }
  return value;
}
