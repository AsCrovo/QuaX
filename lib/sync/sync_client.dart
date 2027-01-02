import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:quax/catcher/exceptions.dart'
    show NoAccountAvailableException, NotFoundException, RateLimitedException;
import 'package:quax/client/client.dart';
import 'package:quax/group/feed_cache.dart';
import 'package:quax/profile/profile_model.dart';
import 'package:quax/sync/sync_archive_store.dart';
import 'package:quax/sync/sync_backfill_store.dart';
import 'package:quax/sync/sync_config.dart';
import 'package:quax/sync/sync_config_service.dart';
import 'package:quax/tweet/refresh_scroll_anchor.dart';
import 'package:quax/user.dart';

/// Active transport route chosen by [SyncClient].
enum SyncChannelKind { lan, remote }

/// Diagnostics describing which endpoint served a sync request.
class SyncRouteInfo {
  final SyncChannelKind channel;
  final String baseUrl;
  final int latencyMs;

  const SyncRouteInfo({
    required this.channel,
    required this.baseUrl,
    required this.latencyMs,
  });
}

/// Typed exception surfaced by [SyncClient] when a request fails or returns a sync-level error.
class SyncException implements Exception {
  final String message;
  final int? statusCode;
  final String? errorCode;
  final DateTime? availableAt;

  const SyncException(
    this.message, {
    this.statusCode,
    this.errorCode,
    this.availableAt,
  });

  bool get isUnauthorized => statusCode == HttpStatus.unauthorized || errorCode == 'unauthorized';

  @override
  String toString() => errorCode == null ? message : '[$errorCode] $message';
}

/// Parsed response from `GET /v1/status`.
class SyncClientStatus {
  final bool ok;
  final String version;
  final int uptimeSeconds;
  final int latestSeq;
  final int minAvailableSeq;
  final int totalRows;
  final int collectedToday;
  final int totalChunks;
  final int gapCount;
  final String collectorPhase;
  final DateTime? lastPollAt;
  final String? lastError;
  final String? alertCode;
  final String? alertMessage;
  final String accountHealth;
  final String tunnelState;
  final bool tunnelConnected;
  final SyncRouteInfo route;

  const SyncClientStatus({
    required this.ok,
    required this.version,
    required this.uptimeSeconds,
    required this.latestSeq,
    required this.minAvailableSeq,
    required this.totalRows,
    required this.collectedToday,
    required this.totalChunks,
    required this.gapCount,
    required this.collectorPhase,
    this.lastPollAt,
    this.lastError,
    this.alertCode,
    this.alertMessage,
    required this.accountHealth,
    required this.tunnelState,
    required this.tunnelConnected,
    required this.route,
  });

  factory SyncClientStatus.fromJson(Map<String, dynamic> json, SyncRouteInfo route) {
    final collector = (json['collector'] is Map)
        ? Map<String, dynamic>.from(json['collector'] as Map)
        : const <String, dynamic>{};
    final tunnel = (json['tunnel'] is Map)
        ? Map<String, dynamic>.from(json['tunnel'] as Map)
        : const <String, dynamic>{};
    final lastPollMs = (collector['last_poll_at'] as num?)?.toInt();
    return SyncClientStatus(
      ok: json['ok'] == true,
      version: (json['version'] ?? '').toString(),
      uptimeSeconds: (json['uptime_seconds'] as num?)?.toInt() ?? 0,
      latestSeq: (json['latest_seq'] as num?)?.toInt() ?? 0,
      minAvailableSeq: (json['min_available_seq'] as num?)?.toInt() ?? 0,
      totalRows: (json['total_rows'] as num?)?.toInt() ?? 0,
      collectedToday: (json['collected_today'] as num?)?.toInt() ?? 0,
      totalChunks: (json['total_chunks'] as num?)?.toInt() ?? 0,
      gapCount: (json['gap_count'] as num?)?.toInt() ?? 0,
      collectorPhase: (collector['phase'] ?? 'idle').toString(),
      lastPollAt: lastPollMs == null ? null : DateTime.fromMillisecondsSinceEpoch(lastPollMs),
      lastError: collector['last_error']?.toString(),
      alertCode: collector['alert_code']?.toString(),
      alertMessage: collector['alert_message']?.toString(),
      accountHealth: (collector['account_health'] ?? 'unknown').toString(),
      tunnelState: (tunnel['state'] ?? 'disconnected').toString(),
      tunnelConnected: tunnel['connected'] == true,
      route: route,
    );
  }
}

/// One decoded entry returned by `GET /v1/sync`.
class SyncClientEntry {
  final int seq;
  final String chunkHash;
  final TweetChain chain;
  final bool isBackfill;

  const SyncClientEntry({
    required this.seq,
    required this.chunkHash,
    required this.chain,
    this.isBackfill = false,
  });

  static SyncClientEntry? fromJson(Map<String, dynamic> json) {
    final seq = (json['seq'] as num?)?.toInt();
    final chunkHash = json['chunk_hash']?.toString() ?? '';
    final rawChain = json['chain'];
    if (seq == null || chunkHash.isEmpty || rawChain is! Map) return null;
    final chain = TweetChain.fromJson(Map<String, dynamic>.from(rawChain));
    final isBackfill = json['is_backfill'] == true || json['is_backfill'] == 1;
    return SyncClientEntry(
      seq: seq,
      chunkHash: chunkHash,
      chain: chain,
      isBackfill: isBackfill,
    );
  }
}

/// Parsed response from `GET /v1/sync`.
class SyncClientPage {
  final List<SyncClientEntry> items;
  final int nextSeq;
  final int latestSeq;
  final int minAvailableSeq;
  final bool truncated;
  final bool hasMore;
  final List<SyncChunkState> gaps;
  final List<SyncChunkState> chunkStates;
  final SyncRouteInfo route;

  const SyncClientPage({
    required this.items,
    required this.nextSeq,
    required this.latestSeq,
    required this.minAvailableSeq,
    required this.truncated,
    required this.hasMore,
    required this.gaps,
    this.chunkStates = const [],
    required this.route,
  });

  factory SyncClientPage.fromJson(Map<String, dynamic> json, SyncRouteInfo route) {
    final rawItems = json['items'];
    final items = <SyncClientEntry>[];
    if (rawItems is List) {
      for (final raw in rawItems) {
        if (raw is Map) {
          final parsed = SyncClientEntry.fromJson(Map<String, dynamic>.from(raw));
          if (parsed != null) items.add(parsed);
        }
      }
    }
    final rawGaps = json['gaps'];
    final gaps = <SyncChunkState>[];
    if (rawGaps is List) {
      for (final raw in rawGaps) {
        if (raw is Map) {
          gaps.add(SyncChunkState.fromMap(Map<String, Object?>.from(raw)));
        }
      }
    }
    final rawStates = json['chunk_states'];
    final chunkStates = <SyncChunkState>[];
    if (rawStates is List) {
      for (final raw in rawStates) {
        if (raw is Map) {
          chunkStates.add(SyncChunkState.fromMap(Map<String, Object?>.from(raw)));
        }
      }
    }
    return SyncClientPage(
      items: items,
      nextSeq: (json['next_seq'] as num?)?.toInt() ?? 0,
      latestSeq: (json['latest_seq'] as num?)?.toInt() ?? 0,
      minAvailableSeq: (json['min_available_seq'] as num?)?.toInt() ?? 0,
      truncated: json['truncated'] == true,
      hasMore: json['has_more'] == true,
      gaps: gaps,
      chunkStates: chunkStates,
      route: route,
    );
  }
}

/// Summary returned after [SyncClient.syncAll] completes.
class SyncRunResult {
  final int addedPosts;
  final int addedBackfillPosts;
  final Set<String> backfillPostKeys;
  final int fetchedItems;
  final int pagesFetched;
  final int lastSyncedSeq;
  final int latestSeq;
  final int minAvailableSeq;
  final bool truncated;
  final List<SyncChunkState> gaps;
  final Set<String> unmatchedChunkHashes;
  final SyncRouteInfo route;

  const SyncRunResult({
    required this.addedPosts,
    this.addedBackfillPosts = 0,
    this.backfillPostKeys = const {},
    required this.fetchedItems,
    required this.pagesFetched,
    required this.lastSyncedSeq,
    required this.latestSeq,
    required this.minAvailableSeq,
    required this.truncated,
    required this.gaps,
    this.unmatchedChunkHashes = const {},
    required this.route,
  });

  int get addedRegularPosts => addedPosts > addedBackfillPosts ? addedPosts - addedBackfillPosts : 0;

  bool get isBackfillOnly => addedPosts > 0 && addedRegularPosts == 0;
}

/// Raw HTTP result produced by the injectable transport.
class _RawHttpResult {
  final int statusCode;
  final List<int> bodyBytes;

  const _RawHttpResult(this.statusCode, this.bodyBytes);
}

/// Dual-address (LAN-first with automatic HTTPS relay fallback) HTTP sync & read-only proxy client.
class SyncClient {
  static const Duration defaultLanTimeout = Duration(seconds: 2);
  static const Duration defaultRemoteTimeout = Duration(seconds: 15);
  static const Duration defaultChannelCacheTtl = Duration(minutes: 2);

  final String lanUrl;
  final String remoteUrl;
  final String bearerToken;
  final Duration lanTimeout;
  final Duration remoteTimeout;
  final Duration channelCacheTtl;
  final DateTime Function() _now;
  final HttpClient Function() _httpClientFactory;

  SyncChannelKind? _cachedChannel;
  DateTime? _cachedChannelAt;

  SyncClient({
    required String lanUrl,
    required String remoteUrl,
    required String bearerToken,
    this.lanTimeout = defaultLanTimeout,
    this.remoteTimeout = defaultRemoteTimeout,
    this.channelCacheTtl = defaultChannelCacheTtl,
    DateTime Function()? now,
    HttpClient Function()? httpClientFactory,
  }) : lanUrl = normalizeSyncBaseUrl(lanUrl),
       remoteUrl = normalizeSyncBaseUrl(remoteUrl),
       bearerToken = bearerToken.trim(),
       _now = now ?? DateTime.now,
       _httpClientFactory = httpClientFactory ?? HttpClient.new;

  bool get hasLan => lanUrl.isNotEmpty;

  bool get hasRemote => remoteUrl.isNotEmpty;

  bool get isConfigured => bearerToken.isNotEmpty && (hasLan || hasRemote);

  SyncChannelKind? get cachedChannel => _cachedChannel;

  /// Clears cached route selection so the next request immediately re-probes the LAN endpoint.
  void clearRouteCache() {
    _cachedChannel = null;
    _cachedChannelAt = null;
  }

  /// Queries collector health, archive counters, tunnel state, and circuit-breaker alerts.
  Future<SyncClientStatus> getStatus({bool forceReprobeLan = false}) async {
    final result = await _requestJson(
      method: 'GET',
      endpoint: '/v1/status',
      forceReprobeLan: forceReprobeLan,
    );
    return SyncClientStatus.fromJson(result.json, result.route);
  }

  /// Fetches non-sensitive subscription, group, and muted-repost config from the collector.
  Future<Map<String, dynamic>> getConfig() async {
    final result = await _requestJson(method: 'GET', endpoint: '/v1/config');
    final clean = Map<String, dynamic>.from(result.json);
    for (final forbidden in forbiddenSyncConfigKeys) {
      clean.remove(forbidden);
    }
    return clean;
  }

  /// Uploads non-sensitive subscription, group, and muted-repost config to the collector.
  /// Strictly rejects any credential/account/cookie/settings field before hitting the network.
  Future<SyncRouteInfo> putConfig(Map<String, dynamic> payload) async {
    validateSyncConfigPayload(payload);
    final result = await _requestJson(
      method: 'PUT',
      endpoint: '/v1/config',
      bodyBytes: utf8.encode(jsonEncode(payload)),
    );
    return result.route;
  }

  /// Fetches a single incremental page from `/v1/sync`.
  Future<SyncClientPage> fetchSyncPage({
    required int sinceSeq,
    int limit = defaultSyncPageLimit,
    Set<String>? chunkHashes,
    bool forceReprobeLan = false,
  }) async {
    final safeSince = sinceSeq < 0 ? 0 : sinceSeq;
    final safeLimit = limit.clamp(1, maxSyncPageLimit);
    final query = <String, String>{
      'since_seq': '$safeSince',
      'limit': '$safeLimit',
      if (chunkHashes != null && chunkHashes.isNotEmpty) 'chunks': chunkHashes.join(','),
    };
    final result = await _requestJson(
      method: 'GET',
      endpoint: '/v1/sync',
      queryParameters: query,
      forceReprobeLan: forceReprobeLan,
    );
    return SyncClientPage.fromJson(result.json, result.route);
  }

  /// Paginates through all available updates after [sinceSeq], merges them into [feedCache] without the
  /// 100-post trim cap, and advances [persistLastSeq] ONLY after every page has been persisted.
  Future<SyncRunResult> syncAll({
    required FeedCache feedCache,
    required int sinceSeq,
    required Future<void> Function(int nextSeq) persistLastSeq,
    int limit = defaultSyncPageLimit,
    Set<String>? chunkHashes,
    bool forceReprobeLan = false,
  }) async {
    var cursor = sinceSeq < 0 ? 0 : sinceSeq;
    var pagesFetched = 0;
    var fetchedItems = 0;
    var matchedItems = 0;
    var syntheticItems = 0;
    var unmatchedItems = 0;
    var addedPosts = 0;
    var addedBackfillPosts = 0;
    var truncated = false;
    var didResetCursor = false;
    var latestSeq = cursor;
    var minAvailableSeq = 0;
    final gapsByHash = <String, SyncChunkState>{};
    final statesByHash = <String, SyncChunkState>{};
    final unmatchedChunkHashes = <String>{};
    final backfillPostKeys = <String>{};
    final liveHashes = feedCache.liveHashes;
    late SyncRouteInfo lastRoute;

    while (true) {
      final page = await fetchSyncPage(
        sinceSeq: cursor,
        limit: limit,
        chunkHashes: chunkHashes,
        forceReprobeLan: forceReprobeLan && pagesFetched == 0,
      );
      pagesFetched++;
      lastRoute = page.route;
      latestSeq = page.latestSeq;
      minAvailableSeq = page.minAvailableSeq;
      if (page.truncated) truncated = true;
      for (final gap in page.gaps) {
        gapsByHash[gap.chunkHash] = gap;
      }
      for (final chunkState in page.chunkStates) {
        final existing = statesByHash[chunkState.chunkHash];
        final nextTime = chunkState.lastPolledAt;
        final prevTime = existing?.lastPolledAt;
        if (existing == null || (nextTime != null && (prevTime == null || nextTime.isAfter(prevTime)))) {
          statesByHash[chunkState.chunkHash] = chunkState;
        }
      }

      // Self-heal when the collector archive was reset/rebuilt and its highest seq is behind our cursor.
      if (!didResetCursor &&
          pagesFetched == 1 &&
          sinceSeq > 0 &&
          page.latestSeq > 0 &&
          sinceSeq > page.latestSeq) {
        didResetCursor = true;
        truncated = true;
        cursor = 0;
        continue;
      }

      if (page.items.isNotEmpty) {
        fetchedItems += page.items.length;
        final groupedRegular = <String, List<TweetChain>>{};
        final groupedBackfill = <String, List<TweetChain>>{};
        for (final entry in page.items) {
          if (isBackfillSyntheticHash(entry.chunkHash)) {
            // Standalone user/list backfill archives are viewed inside the task results screen,
            // never merged into group feeds or flagged as unmatched chunk hashes.
            syntheticItems++;
            continue;
          }
          if (entry.isBackfill) {
            groupedBackfill.putIfAbsent(entry.chunkHash, () => <TweetChain>[]).add(entry.chain);
          } else {
            groupedRegular.putIfAbsent(entry.chunkHash, () => <TweetChain>[]).add(entry.chain);
          }
        }
        final allGroupHashes = {...groupedRegular.keys, ...groupedBackfill.keys};
        for (final hash in allGroupHashes) {
          final regular = groupedRegular[hash] ?? const <TweetChain>[];
          final backfill = groupedBackfill[hash] ?? const <TweetChain>[];
          if (liveHashes != null && !liveHashes.contains(hash)) {
            unmatchedChunkHashes.add(hash);
            unmatchedItems += regular.length + backfill.length;
            continue;
          }
          if (backfill.isNotEmpty) {
            matchedItems += backfill.length;
            for (final chain in backfill) {
              backfillPostKeys.addAll(chainIdentityKeys(chain));
            }
            final added = await feedCache.mergeSyncedChains(hash, backfill);
            addedPosts += added;
            addedBackfillPosts += added;
          }
          if (regular.isNotEmpty) {
            matchedItems += regular.length;
            addedPosts += await feedCache.mergeSyncedChains(hash, regular);
          }
        }
      }

      final nextCursor = page.nextSeq;
      if (!page.hasMore || page.items.isEmpty || nextCursor <= cursor) {
        if (nextCursor > cursor) cursor = nextCursor;
        break;
      }
      cursor = nextCursor;
    }

    // Keep local feed_group_chunk_refresh timestamps up to date even when polled chunks had 0 new posts.
    for (final chunkState in statesByHash.values) {
      final polledAt = chunkState.lastPolledAt;
      if (polledAt == null) continue;
      if (liveHashes != null && !liveHashes.contains(chunkState.chunkHash)) continue;
      await feedCache.recordSyncedRefreshed(chunkState.chunkHash, polledAt);
    }

    final allUnmatched = matchedItems == 0 && syntheticItems == 0 && unmatchedItems > 0;
    final effectiveBase = didResetCursor ? 0 : sinceSeq;
    final finalSeq = allUnmatched
        ? sinceSeq
        : (cursor > effectiveBase ? cursor : (latestSeq > effectiveBase ? latestSeq : effectiveBase));
    if (finalSeq != sinceSeq) {
      await persistLastSeq(finalSeq);
    }

    return SyncRunResult(
      addedPosts: addedPosts,
      addedBackfillPosts: addedBackfillPosts,
      backfillPostKeys: Set.unmodifiable(backfillPostKeys),
      fetchedItems: fetchedItems,
      pagesFetched: pagesFetched,
      lastSyncedSeq: finalSeq,
      latestSeq: latestSeq,
      minAvailableSeq: minAvailableSeq,
      truncated: truncated,
      gaps: gapsByHash.values.toList(),
      unmatchedChunkHashes: Set.unmodifiable(unmatchedChunkHashes),
      route: lastRoute,
    );
  }

  /// Lists all backfill tasks stored on the collector server.
  Future<List<SyncBackfillTask>> listBackfillTasks() async {
    final result = await _requestJson(method: 'GET', endpoint: '/v1/backfill/tasks');
    final raw = result.json['tasks'];
    if (raw is! List) return const [];
    return [
      for (final item in raw)
        if (item is Map) SyncBackfillTask.fromJson(Map<String, dynamic>.from(item)),
    ];
  }

  /// Creates a new backfill task on the collector server (never executes locally on client).
  Future<SyncBackfillTask> createBackfillTask(SyncBackfillCreateRequest request) async {
    request.validate();
    final result = await _requestJson(
      method: 'POST',
      endpoint: '/v1/backfill/tasks',
      bodyBytes: utf8.encode(jsonEncode(request.toJson())),
    );
    final raw = result.json['task'];
    if (raw is! Map) {
      throw const SyncException('Malformed backfill task payload');
    }
    return SyncBackfillTask.fromJson(Map<String, dynamic>.from(raw));
  }

  Future<SyncBackfillTask> pauseBackfillTask(String id) async {
    final result = await _requestJson(
      method: 'POST',
      endpoint: '/v1/backfill/tasks/${Uri.encodeComponent(id)}/pause',
    );
    return SyncBackfillTask.fromJson(Map<String, dynamic>.from(result.json['task'] as Map));
  }

  Future<SyncBackfillTask> resumeBackfillTask(String id) async {
    final result = await _requestJson(
      method: 'POST',
      endpoint: '/v1/backfill/tasks/${Uri.encodeComponent(id)}/resume',
    );
    return SyncBackfillTask.fromJson(Map<String, dynamic>.from(result.json['task'] as Map));
  }

  Future<SyncBackfillTask> cancelBackfillTask(String id) async {
    final result = await _requestJson(
      method: 'POST',
      endpoint: '/v1/backfill/tasks/${Uri.encodeComponent(id)}/cancel',
    );
    return SyncBackfillTask.fromJson(Map<String, dynamic>.from(result.json['task'] as Map));
  }

  Future<void> deleteBackfillTask(String id) async {
    await _requestJson(
      method: 'DELETE',
      endpoint: '/v1/backfill/tasks/${Uri.encodeComponent(id)}',
    );
  }

  /// Fetches paginated offline results for a standalone user or list backfill task.
  Future<SyncBackfillResultsPage> fetchBackfillResults(
    String id, {
    int limit = 200,
    int offset = 0,
  }) async {
    final result = await _requestJson(
      method: 'GET',
      endpoint: '/v1/backfill/tasks/${Uri.encodeComponent(id)}/results',
      queryParameters: {
        'limit': '${limit.clamp(1, maxSyncPageLimit)}',
        'offset': '${offset < 0 ? 0 : offset}',
      },
    );
    return SyncBackfillResultsPage.fromJson(result.json);
  }

  /// Proxies a tweet conversation detail request through the collector.
  Future<TweetStatus> getTweet(String id, {String? cursor}) async {
    final result = await _requestJson(
      method: 'GET',
      endpoint: '/v1/proxy/tweet',
      queryParameters: {
        'id': id,
        if (cursor != null && cursor.isNotEmpty) 'cursor': cursor,
      },
    );
    return _decodeTweetStatus(result.json);
  }

  /// Proxies a profile lookup by screen name through the collector.
  Future<Profile> getProfileByScreenName(String screenName) async {
    final normalized = screenName.startsWith('@') ? screenName.substring(1) : screenName;
    final result = await _requestJson(
      method: 'GET',
      endpoint: '/v1/proxy/profile',
      queryParameters: {'screen_name': normalized},
    );
    final rawUser = result.json['user'];
    if (rawUser is! Map) {
      throw const SyncException('Malformed profile proxy payload');
    }
    final user = UserWithExtra.fromJson(Map<String, dynamic>.from(rawUser));
    final rawPinned = result.json['pinnedTweets'];
    final pinned = rawPinned is List ? rawPinned.map((e) => e.toString()).toList() : const <String>[];
    final postsHidden = result.json['postsHidden'] == true;
    return Profile(user, pinned, postsHidden: postsHidden);
  }

  /// Proxies a user's Tweets or Replies timeline through the collector.
  Future<TweetStatus> getProfileTweets(
    String userId, {
    required bool includeReplies,
    String? cursor,
  }) async {
    final result = await _requestJson(
      method: 'GET',
      endpoint: '/v1/proxy/profile/tweets',
      queryParameters: {
        'user_id': userId,
        'include_replies': includeReplies ? 'true' : 'false',
        if (cursor != null && cursor.isNotEmpty) 'cursor': cursor,
      },
    );
    return _decodeTweetStatus(result.json);
  }

  /// Proxies a read-only search query (used by DayBrowseScreen) through the collector.
  Future<TweetStatus> searchTweets(
    String query, {
    String? cursor,
    int limit = 20,
  }) async {
    final result = await _requestJson(
      method: 'GET',
      endpoint: '/v1/proxy/search',
      queryParameters: {
        'q': query,
        'limit': '${limit.clamp(1, 50)}',
        if (cursor != null && cursor.isNotEmpty) 'cursor': cursor,
      },
    );
    return _decodeTweetStatus(result.json);
  }

  TweetStatus _decodeTweetStatus(Map<String, dynamic> json) {
    final rawChains = json['chains'];
    final chains = <TweetChain>[];
    if (rawChains is List) {
      for (final raw in rawChains) {
        if (raw is Map) {
          chains.add(TweetChain.fromJson(Map<String, dynamic>.from(raw)));
        }
      }
    }
    return TweetStatus(
      chains: chains,
      cursorBottom: json['cursorBottom'] as String?,
      cursorTop: json['cursorTop'] as String?,
    );
  }

  List<SyncChannelKind> _candidateChannels({required bool forceReprobeLan}) {
    if (hasLan && !hasRemote) return const [SyncChannelKind.lan];
    if (!hasLan && hasRemote) return const [SyncChannelKind.remote];
    if (!hasLan && !hasRemote) return const [];

    if (forceReprobeLan) {
      return const [SyncChannelKind.lan, SyncChannelKind.remote];
    }

    final cached = _cachedChannel;
    final cachedAt = _cachedChannelAt;
    final cacheValid = cached != null && cachedAt != null && _now().difference(cachedAt) < channelCacheTtl;
    if (cacheValid && cached == SyncChannelKind.remote) {
      return const [SyncChannelKind.remote, SyncChannelKind.lan];
    }
    return const [SyncChannelKind.lan, SyncChannelKind.remote];
  }

  Future<({Map<String, dynamic> json, SyncRouteInfo route})> _requestJson({
    required String method,
    required String endpoint,
    Map<String, String> queryParameters = const {},
    List<int>? bodyBytes,
    bool forceReprobeLan = false,
  }) async {
    if (bearerToken.isEmpty) {
      throw const SyncException('Bearer token is not configured', errorCode: 'missing_token');
    }
    final candidates = _candidateChannels(forceReprobeLan: forceReprobeLan);
    if (candidates.isEmpty) {
      throw const SyncException('No sync server URL configured', errorCode: 'missing_url');
    }

    Object? lastTransportError;
    String? lanFailureSummary;
    for (var i = 0; i < candidates.length; i++) {
      final channel = candidates[i];
      final baseUrl = channel == SyncChannelKind.lan ? lanUrl : remoteUrl;
      final timeout = channel == SyncChannelKind.lan ? lanTimeout : remoteTimeout;
      final uri = buildSyncUri(baseUrl, endpoint, queryParameters: queryParameters);
      final stopwatch = Stopwatch()..start();

      try {
        final raw = await _send(method, uri, timeout: timeout, bodyBytes: bodyBytes);
        stopwatch.stop();

        // Retry on the alternate route if the relay/proxy itself is temporarily unreachable or collector is offline.
        final isGatewayDown =
            raw.statusCode == HttpStatus.badGateway || raw.statusCode == HttpStatus.gatewayTimeout;
        if (isGatewayDown) {
          if (channel == SyncChannelKind.remote) _clearRemoteCache();
          if (i < candidates.length - 1) {
            lastTransportError = SyncException('Gateway unavailable (${raw.statusCode})', statusCode: raw.statusCode);
            continue;
          }
        }

        final decoded = _decodeJsonOrThrow(raw);
        final isCollectorOffline = channel == SyncChannelKind.remote &&
            raw.statusCode == HttpStatus.serviceUnavailable &&
            decoded['error']?.toString() == 'collector_offline';
        if (isCollectorOffline) {
          _clearRemoteCache();
          if (i < candidates.length - 1) {
            lastTransportError = _mapErrorResponse(raw.statusCode, decoded);
            continue;
          }
          final message = lanFailureSummary == null
              ? (decoded['message']?.toString() ?? 'collector_offline')
              : '${decoded['message'] ?? 'collector_offline'} (LAN: $lanFailureSummary)';
          throw SyncException(
            message,
            statusCode: raw.statusCode,
            errorCode: 'collector_offline',
          );
        }

        if (raw.statusCode >= 200 && raw.statusCode < 300) {
          _cachedChannel = channel;
          _cachedChannelAt = _now();
          final route = SyncRouteInfo(
            channel: channel,
            baseUrl: baseUrl,
            latencyMs: stopwatch.elapsedMilliseconds,
          );
          return (json: decoded, route: route);
        }
        throw _mapErrorResponse(raw.statusCode, decoded);
      } on TimeoutException catch (error) {
        stopwatch.stop();
        lastTransportError = error;
        if (channel == SyncChannelKind.lan) lanFailureSummary = 'timeout (${timeout.inSeconds}s)';
        if (i < candidates.length - 1) continue;
        throw SyncException('Request timed out ($baseUrl)', errorCode: 'timeout');
      } on SocketException catch (error) {
        stopwatch.stop();
        lastTransportError = error;
        if (channel == SyncChannelKind.lan) lanFailureSummary = error.message;
        if (i < candidates.length - 1) continue;
        throw SyncException('Network unreachable: ${error.message}', errorCode: 'network_error');
      } on HandshakeException catch (error) {
        stopwatch.stop();
        lastTransportError = error;
        if (channel == SyncChannelKind.lan) lanFailureSummary = 'TLS: ${error.message}';
        if (i < candidates.length - 1) continue;
        throw SyncException('TLS error: ${error.message}', errorCode: 'tls_error');
      } on HttpException catch (error) {
        // dart:io HttpException (e.g. broken pipe / connection closed before full header)
        stopwatch.stop();
        lastTransportError = error;
        if (channel == SyncChannelKind.lan) lanFailureSummary = error.message;
        if (i < candidates.length - 1) continue;
        throw SyncException('Connection failed: ${error.message}', errorCode: 'connection_error');
      }
    }

    throw SyncException(
      lastTransportError?.toString() ?? 'Unable to reach sync server',
      errorCode: 'unreachable',
    );
  }

  void _clearRemoteCache() {
    if (_cachedChannel == SyncChannelKind.remote) {
      _cachedChannel = null;
      _cachedChannelAt = null;
    }
  }

  Future<_RawHttpResult> _send(
    String method,
    Uri uri, {
    required Duration timeout,
    List<int>? bodyBytes,
  }) async {
    final client = _httpClientFactory();
    client.autoUncompress = true;
    client.connectionTimeout = timeout;
    try {
      final request = await client.openUrl(method, uri).timeout(timeout);
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $bearerToken');
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'gzip');
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      if (bodyBytes != null) {
        request.headers.contentType = ContentType.json;
        request.contentLength = bodyBytes.length;
        request.add(bodyBytes);
      }
      final response = await request.close().timeout(timeout);
      final bytes = await _readAllBytes(response).timeout(timeout);
      return _RawHttpResult(response.statusCode, bytes);
    } finally {
      client.close(force: false);
    }
  }

  Future<List<int>> _readAllBytes(HttpClientResponse response) async {
    final chunks = <int>[];
    await for (final chunk in response) {
      chunks.addAll(chunk);
    }
    return chunks;
  }

  Map<String, dynamic> _decodeJsonOrThrow(_RawHttpResult raw) {
    if (raw.bodyBytes.isEmpty) return <String, dynamic>{};
    try {
      final decoded = jsonDecode(utf8.decode(raw.bodyBytes));
      if (decoded is Map<String, dynamic>) return decoded;
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
      throw SyncException('Unexpected response payload type', statusCode: raw.statusCode);
    } on FormatException {
      throw SyncException(
        'Invalid JSON response (HTTP ${raw.statusCode})',
        statusCode: raw.statusCode,
        errorCode: 'invalid_json',
      );
    }
  }

  Exception _mapErrorResponse(int statusCode, Map<String, dynamic> body) {
    final errorCode = body['error']?.toString();
    final message = body['message']?.toString() ?? errorCode ?? 'HTTP $statusCode';
    if (statusCode == HttpStatus.tooManyRequests || errorCode == 'rate_limited') {
      final availableAtMs = (body['available_at'] as num?)?.toInt();
      return RateLimitedException(
        availableAtMs == null ? null : DateTime.fromMillisecondsSinceEpoch(availableAtMs),
      );
    }
    if (statusCode == HttpStatus.notFound || errorCode == 'not_found') {
      return NotFoundException();
    }
    if (errorCode == 'no_account') {
      return NoAccountAvailableException();
    }
    return SyncException(message, statusCode: statusCode, errorCode: errorCode);
  }
}

/// Joins [baseUrl] (preserving any deployment path prefix such as `/quax-sync`) with an API [endpoint].
Uri buildSyncUri(
  String baseUrl,
  String endpoint, {
  Map<String, String> queryParameters = const {},
}) {
  final normalizedBase = normalizeSyncBaseUrl(baseUrl);
  final parsed = Uri.parse(normalizedBase);
  final cleanEndpoint = endpoint.startsWith('/') ? endpoint : '/$endpoint';
  var basePath = parsed.path;
  while (basePath.endsWith('/')) {
    basePath = basePath.substring(0, basePath.length - 1);
  }
  return parsed.replace(
    path: '$basePath$cleanEndpoint',
    queryParameters: queryParameters.isEmpty ? null : queryParameters,
  );
}
