import 'dart:convert';
import 'dart:io' show HttpStatus, gzip;

import 'package:quax/catcher/exceptions.dart';
import 'package:quax/client/client.dart';
import 'package:quax/profile/profile_model.dart';
import 'package:quax/sync/sync_archive_store.dart';
import 'package:quax/sync/sync_backfill_store.dart';
import 'package:quax/sync/sync_config_service.dart';
import 'package:quax/sync/sync_models.dart';

/// Transport-agnostic incoming HTTP request passed to [SyncApiRouter].
class SyncHttpRequest {
  final String method;
  final String path;
  final Map<String, String> queryParameters;
  final Map<String, String> headers;
  final List<int> bodyBytes;

  const SyncHttpRequest({
    required this.method,
    required this.path,
    this.queryParameters = const {},
    this.headers = const {},
    this.bodyBytes = const [],
  });

  String? header(String name) {
    final target = name.toLowerCase();
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == target) return entry.value;
    }
    return null;
  }
}

/// Transport-agnostic outgoing HTTP response returned by [SyncApiRouter].
class SyncHttpResponse {
  final int statusCode;
  final Map<String, String> headers;
  final List<int> bodyBytes;

  const SyncHttpResponse({
    required this.statusCode,
    this.headers = const {},
    this.bodyBytes = const [],
  });

  factory SyncHttpResponse.json(
    Map<String, dynamic> payload, {
    int statusCode = HttpStatus.ok,
    Map<String, String> extraHeaders = const {},
  }) => SyncHttpResponse(
    statusCode: statusCode,
    headers: {
      'content-type': 'application/json; charset=utf-8',
      ...extraHeaders,
    },
    bodyBytes: utf8.encode(jsonEncode(payload)),
  );
}

/// Read-only proxy adapter for secondary devices without an X account (or isolating the collector account).
abstract class SyncProxyBackend {
  Future<TweetStatus> getTweet(String id, {String? cursor});

  Future<Profile> getProfileByScreenName(String screenName);

  Future<TweetStatus> getProfileTweets(String userId, {required bool includeReplies, String? cursor});

  Future<TweetStatus> searchTweets(String query, {String? cursor, int limit = 20});
}

/// Live [SyncProxyBackend] routed through [Twitter], which enforces [RequestRegulator] pacing automatically.
class TwitterSyncProxyBackend implements SyncProxyBackend {
  const TwitterSyncProxyBackend();

  @override
  Future<TweetStatus> getTweet(String id, {String? cursor}) => Twitter.getTweet(id, cursor: cursor);

  @override
  Future<Profile> getProfileByScreenName(String screenName) => Twitter.getProfileByScreenName(screenName);

  @override
  Future<TweetStatus> getProfileTweets(String userId, {required bool includeReplies, String? cursor}) {
    var emptyPages = 0;
    return Twitter.getTweets(
      userId,
      'tweets',
      const [],
      count: 20,
      cursor: cursor,
      includeReplies: includeReplies,
      getTweetsCounter: () => emptyPages,
      incrementTweetsCounter: () => emptyPages++,
    );
  }

  @override
  Future<TweetStatus> searchTweets(String query, {String? cursor, int limit = 20}) =>
      Twitter.searchTweets(query, limit: limit.clamp(1, 50), cursor: cursor);
}

/// Minimum uncompressed JSON size before enabling gzip compression.
const int gzipThresholdBytes = 256;

/// Unified, transport-agnostic HTTP router for both [SyncHttpServer] and [SyncRelayTunnelClient].
class SyncApiRouter {
  final String bearerToken;
  final SyncArchiveStore archive;
  final SyncBackfillStore? backfillStore;
  final SyncConfigBackend configBackend;
  final SyncProxyBackend proxyBackend;
  final SyncProxyCache proxyCache;
  final String appVersion;
  final String basePathPrefix;
  final DateTime Function() _now;
  final DateTime _startedAt;
  final SyncCollectorStatus Function()? statusProvider;
  final Map<String, dynamic> Function()? tunnelStatusProvider;
  final Future<int> Function(SyncBackfillCreateRequest request)? estimateBackfillUnits;
  final void Function(SyncBackfillTask task)? onBackfillTaskChanged;

  SyncApiRouter({
    required this.bearerToken,
    required this.archive,
    this.backfillStore,
    required this.configBackend,
    SyncProxyBackend? proxyBackend,
    SyncProxyCache? proxyCache,
    this.appVersion = '5.4.0',
    this.basePathPrefix = '',
    DateTime Function()? now,
    this.statusProvider,
    this.tunnelStatusProvider,
    this.estimateBackfillUnits,
    this.onBackfillTaskChanged,
  }) : proxyBackend = proxyBackend ?? const TwitterSyncProxyBackend(),
       proxyCache = proxyCache ?? SyncProxyCache(now: now),
       _now = now ?? DateTime.now,
       _startedAt = (now ?? DateTime.now)();

  /// Handles [request], enforcing constant-time Bearer auth, path-prefix normalization, and optional gzip encoding.
  Future<SyncHttpResponse> handle(SyncHttpRequest request) async {
    final response = await _route(request);
    return _maybeGzip(request, response);
  }

  Future<SyncHttpResponse> _route(SyncHttpRequest request) async {
    if (bearerToken.isEmpty) {
      return SyncHttpResponse.json(
        {'error': 'server_token_unconfigured'},
        statusCode: HttpStatus.serviceUnavailable,
      );
    }

    final normalizedPath = _normalizeIncomingPath(request.path);
    if (!normalizedPath.startsWith('/v1/')) {
      return SyncHttpResponse.json({'error': 'not_found'}, statusCode: HttpStatus.notFound);
    }

    final providedToken = _extractBearer(request.header('authorization'));
    if (providedToken == null || !constantTimeEquals(providedToken, bearerToken)) {
      return SyncHttpResponse.json(
        {'error': 'unauthorized'},
        statusCode: HttpStatus.unauthorized,
        extraHeaders: const {'www-authenticate': 'Bearer'},
      );
    }

    try {
      final method = request.method.toUpperCase();
      if (normalizedPath == '/v1/backfill/tasks' || normalizedPath.startsWith('/v1/backfill/tasks/')) {
        return await _routeBackfill(method, normalizedPath, request);
      }
      return switch ((method, normalizedPath)) {
        ('GET', '/v1/status') => await _handleStatus(),
        ('GET', '/v1/config') => await _handleGetConfig(),
        ('PUT', '/v1/config') => await _handlePutConfig(request),
        ('GET', '/v1/sync') => await _handleSync(request),
        ('GET', '/v1/sync/chunks') => await _handleSyncChunks(),
        ('GET', '/v1/proxy/tweet') => await _handleProxyTweet(request),
        ('GET', '/v1/proxy/profile') => await _handleProxyProfile(request),
        ('GET', '/v1/proxy/profile/tweets') => await _handleProxyProfileTweets(request),
        ('GET', '/v1/proxy/search') => await _handleProxySearch(request),
        _ => SyncHttpResponse.json({'error': 'not_found'}, statusCode: HttpStatus.notFound),
      };
    } on SyncBackfillValidationException catch (error) {
      return SyncHttpResponse.json(
        {'error': 'invalid_backfill_task', 'message': error.message},
        statusCode: HttpStatus.badRequest,
      );
    } on SyncConfigValidationException catch (error) {
      return SyncHttpResponse.json(
        {'error': 'invalid_config', 'message': error.message},
        statusCode: HttpStatus.badRequest,
      );
    } on RateLimitedException catch (error) {
      return SyncHttpResponse.json(
        {
          'error': 'rate_limited',
          'available_at': error.availableAt?.millisecondsSinceEpoch,
        },
        statusCode: HttpStatus.tooManyRequests,
      );
    } on NotFoundException {
      return SyncHttpResponse.json({'error': 'not_found'}, statusCode: HttpStatus.notFound);
    } on SessionRejectedException catch (error) {
      return SyncHttpResponse.json(
        {'error': 'session_expired', 'message': error.toString()},
        statusCode: HttpStatus.serviceUnavailable,
      );
    } on AccountSuspendedException catch (error) {
      return SyncHttpResponse.json(
        {'error': 'account_suspended', 'message': error.toString()},
        statusCode: HttpStatus.serviceUnavailable,
      );
    } on NoAccountAvailableException {
      return SyncHttpResponse.json(
        {'error': 'no_account'},
        statusCode: HttpStatus.serviceUnavailable,
      );
    } on HttpException catch (error) {
      return SyncHttpResponse.json(
        {'error': 'upstream_error', 'status_code': error.statusCode},
        statusCode: error.statusCode == 429 ? HttpStatus.tooManyRequests : HttpStatus.badGateway,
      );
    } catch (error) {
      return SyncHttpResponse.json(
        {'error': 'internal_error', 'message': error.toString()},
        statusCode: HttpStatus.internalServerError,
      );
    }
  }

  Future<SyncHttpResponse> _routeBackfill(String method, String path, SyncHttpRequest request) async {
    final store = backfillStore;
    if (store == null) {
      return SyncHttpResponse.json(
        {'error': 'backfill_unavailable'},
        statusCode: HttpStatus.serviceUnavailable,
      );
    }
    if (path == '/v1/backfill/tasks') {
      if (method == 'GET') {
        final tasks = await store.listTasks();
        return SyncHttpResponse.json({'tasks': tasks.map((t) => t.toJson()).toList()});
      }
      if (method == 'POST') {
        Map<String, dynamic> decoded;
        try {
          final raw = jsonDecode(utf8.decode(request.bodyBytes));
          if (raw is! Map<String, dynamic>) {
            return SyncHttpResponse.json(
              {'error': 'invalid_json', 'message': 'Expected JSON object'},
              statusCode: HttpStatus.badRequest,
            );
          }
          decoded = raw;
        } catch (_) {
          return SyncHttpResponse.json({'error': 'invalid_json'}, statusCode: HttpStatus.badRequest);
        }
        final createReq = SyncBackfillCreateRequest.fromJson(decoded);
        final estimated = await estimateBackfillUnits?.call(createReq);
        final task = await store.createTask(createReq, initialTotalUnits: estimated);
        onBackfillTaskChanged?.call(task);
        return SyncHttpResponse.json({'task': task.toJson()}, statusCode: HttpStatus.created);
      }
      return SyncHttpResponse.json({'error': 'method_not_allowed'}, statusCode: HttpStatus.methodNotAllowed);
    }

    final suffix = path.substring('/v1/backfill/tasks/'.length);
    final segments = suffix.split('/').where((s) => s.isNotEmpty).toList();
    if (segments.isEmpty) {
      return SyncHttpResponse.json({'error': 'not_found'}, statusCode: HttpStatus.notFound);
    }
    final id = Uri.decodeComponent(segments.first);
    if (segments.length == 1 && method == 'DELETE') {
      final deleted = await store.deleteTask(id);
      if (!deleted) {
        return SyncHttpResponse.json({'error': 'not_found'}, statusCode: HttpStatus.notFound);
      }
      return SyncHttpResponse.json({'ok': true, 'id': id});
    }
    if (segments.length == 2) {
      final action = segments[1];
      if (method == 'POST' && action == 'pause') {
        final task = await store.pauseTask(id);
        if (task == null) {
          return SyncHttpResponse.json({'error': 'not_found'}, statusCode: HttpStatus.notFound);
        }
        onBackfillTaskChanged?.call(task);
        return SyncHttpResponse.json({'task': task.toJson()});
      }
      if (method == 'POST' && action == 'resume') {
        final task = await store.resumeTask(id);
        if (task == null) {
          return SyncHttpResponse.json({'error': 'not_found'}, statusCode: HttpStatus.notFound);
        }
        onBackfillTaskChanged?.call(task);
        return SyncHttpResponse.json({'task': task.toJson()});
      }
      if (method == 'POST' && action == 'cancel') {
        final task = await store.cancelTask(id);
        if (task == null) {
          return SyncHttpResponse.json({'error': 'not_found'}, statusCode: HttpStatus.notFound);
        }
        onBackfillTaskChanged?.call(task);
        return SyncHttpResponse.json({'task': task.toJson()});
      }
      if (method == 'GET' && action == 'results') {
        final task = await store.getTask(id);
        if (task == null) {
          return SyncHttpResponse.json({'error': 'not_found'}, statusCode: HttpStatus.notFound);
        }
        final limit = (int.tryParse(request.queryParameters['limit'] ?? '200') ?? 200).clamp(1, maxSyncPageLimit);
        final offset = (int.tryParse(request.queryParameters['offset'] ?? '0') ?? 0).clamp(0, 1 << 30);
        final page = await archive.queryChunkResults(backfillTaskChunkHash(id), limit: limit, offset: offset);
        final payload = SyncBackfillResultsPage(
          taskId: id,
          total: page.total,
          limit: limit,
          offset: offset,
          items: page.items,
        );
        return SyncHttpResponse.json(payload.toJson());
      }
    }
    return SyncHttpResponse.json({'error': 'not_found'}, statusCode: HttpStatus.notFound);
  }

  /// Normalizes deployment prefixes such as `/quax-sync/v1/sync` down to `/v1/sync`.
  String _normalizeIncomingPath(String rawPath) {
    final stripped = normalizeSyncPath(rawPath, basePathPrefix: basePathPrefix);
    if (stripped.startsWith('/v1/')) return stripped;
    final v1Index = stripped.indexOf('/v1/');
    if (v1Index > 0) return stripped.substring(v1Index);
    return stripped;
  }

  Future<SyncHttpResponse> _handleStatus() async {
    final stats = await archive.stats();
    final collector = statusProvider?.call() ?? const SyncCollectorStatus();
    final uptimeSeconds = _now().difference(_startedAt).inSeconds;
    return SyncHttpResponse.json({
      'ok': true,
      'version': appVersion,
      'uptime_seconds': uptimeSeconds < 0 ? 0 : uptimeSeconds,
      'collector': collector.toJson(),
      'latest_seq': stats.latestSeq,
      'min_available_seq': stats.minAvailableSeq,
      'total_rows': stats.totalRows,
      'collected_today': stats.collectedToday,
      'total_chunks': collector.totalChunks > 0 ? collector.totalChunks : stats.chunkCount,
      'gap_count': stats.gapCount,
      'tunnel': tunnelStatusProvider?.call() ?? const {'state': 'disconnected', 'connected': false},
    });
  }

  Future<SyncHttpResponse> _handleGetConfig() async {
    final config = await configBackend.readConfig();
    for (final forbidden in forbiddenSyncConfigKeys) {
      config.remove(forbidden);
    }
    return SyncHttpResponse.json(config);
  }

  Future<SyncHttpResponse> _handlePutConfig(SyncHttpRequest request) async {
    Map<String, dynamic> decoded;
    try {
      final raw = jsonDecode(utf8.decode(request.bodyBytes));
      if (raw is! Map<String, dynamic>) {
        return SyncHttpResponse.json(
          {'error': 'invalid_json', 'message': 'Expected JSON object'},
          statusCode: HttpStatus.badRequest,
        );
      }
      decoded = raw;
    } catch (_) {
      return SyncHttpResponse.json({'error': 'invalid_json'}, statusCode: HttpStatus.badRequest);
    }
    validateSyncConfigPayload(decoded);
    await configBackend.writeConfig(decoded);
    return SyncHttpResponse.json({'ok': true});
  }

  Future<SyncHttpResponse> _handleSync(SyncHttpRequest request) async {
    final sinceSeq = int.tryParse(request.queryParameters['since_seq'] ?? '0') ?? 0;
    final limit = int.tryParse(request.queryParameters['limit'] ?? '$defaultSyncPageLimit') ?? defaultSyncPageLimit;
    final chunksParam = request.queryParameters['chunks'];
    final chunkHashes = (chunksParam == null || chunksParam.trim().isEmpty)
        ? null
        : chunksParam.split(',').map((h) => h.trim()).where((h) => h.isNotEmpty).toSet();

    final page = await archive.querySince(
      sinceSeq: sinceSeq,
      chunkHashes: chunkHashes,
      limit: limit,
    );
    return SyncHttpResponse.json(page.toJson());
  }

  Future<SyncHttpResponse> _handleSyncChunks() async {
    final chunks = await archive.getAllChunkStates();
    final stats = await archive.stats();
    return SyncHttpResponse.json({
      'chunks': chunks.map((state) => state.toJson()).toList(),
      'latest_seq': stats.latestSeq,
      'min_available_seq': stats.minAvailableSeq,
    });
  }

  Future<SyncHttpResponse> _handleProxyTweet(SyncHttpRequest request) async {
    final id = request.queryParameters['id']?.trim() ?? '';
    if (id.isEmpty) {
      return SyncHttpResponse.json({'error': 'missing_id'}, statusCode: HttpStatus.badRequest);
    }
    final cursor = _nonEmptyOrNull(request.queryParameters['cursor']);
    final cacheKey = 'tweet:$id:${cursor ?? ''}';
    return _cachedProxy(cacheKey, () async => _encodeTweetStatus(await proxyBackend.getTweet(id, cursor: cursor)));
  }

  Future<SyncHttpResponse> _handleProxyProfile(SyncHttpRequest request) async {
    final screenName = request.queryParameters['screen_name']?.trim() ?? '';
    if (screenName.isEmpty) {
      return SyncHttpResponse.json({'error': 'missing_screen_name'}, statusCode: HttpStatus.badRequest);
    }
    final cacheKey = 'profile:${screenName.toLowerCase()}';
    return _cachedProxy(cacheKey, () async {
      final profile = await proxyBackend.getProfileByScreenName(screenName);
      return {
        'user': profile.user.toJson(),
        'pinnedTweets': profile.pinnedTweets,
        'postsHidden': profile.postsHidden,
      };
    });
  }

  Future<SyncHttpResponse> _handleProxyProfileTweets(SyncHttpRequest request) async {
    final userId = request.queryParameters['user_id']?.trim() ?? '';
    if (userId.isEmpty) {
      return SyncHttpResponse.json({'error': 'missing_user_id'}, statusCode: HttpStatus.badRequest);
    }
    final includeReplies = request.queryParameters['include_replies'] == 'true' ||
        request.queryParameters['include_replies'] == '1';
    final cursor = _nonEmptyOrNull(request.queryParameters['cursor']);
    final cacheKey = 'profile_tweets:$userId:$includeReplies:${cursor ?? ''}';
    return _cachedProxy(
      cacheKey,
      () async => _encodeTweetStatus(
        await proxyBackend.getProfileTweets(userId, includeReplies: includeReplies, cursor: cursor),
      ),
    );
  }

  Future<SyncHttpResponse> _handleProxySearch(SyncHttpRequest request) async {
    final query = request.queryParameters['q']?.trim() ?? '';
    if (query.isEmpty) {
      return SyncHttpResponse.json({'error': 'missing_query'}, statusCode: HttpStatus.badRequest);
    }
    final cursor = _nonEmptyOrNull(request.queryParameters['cursor']);
    final limit = (int.tryParse(request.queryParameters['limit'] ?? '20') ?? 20).clamp(1, 50);
    final cacheKey = 'search:$query:$limit:${cursor ?? ''}';
    return _cachedProxy(
      cacheKey,
      () async => _encodeTweetStatus(await proxyBackend.searchTweets(query, cursor: cursor, limit: limit)),
    );
  }

  Future<SyncHttpResponse> _cachedProxy(String key, Future<Map<String, dynamic>> Function() load) async {
    final cached = proxyCache.get(key);
    if (cached != null) {
      return SyncHttpResponse.json(cached, extraHeaders: const {'x-sync-cache': 'hit'});
    }
    final payload = await load();
    proxyCache.put(key, payload);
    return SyncHttpResponse.json(payload, extraHeaders: const {'x-sync-cache': 'miss'});
  }

  Map<String, dynamic> _encodeTweetStatus(TweetStatus status) => {
    'chains': status.chains.map((chain) => chain.toJson()).toList(),
    'cursorBottom': status.cursorBottom,
    'cursorTop': status.cursorTop,
  };

  SyncHttpResponse _maybeGzip(SyncHttpRequest request, SyncHttpResponse response) {
    final acceptEncoding = request.header('accept-encoding')?.toLowerCase() ?? '';
    if (!acceptEncoding.contains('gzip') || response.bodyBytes.length < gzipThresholdBytes) {
      return response;
    }
    if (response.headers.containsKey('content-encoding')) {
      return response;
    }
    final compressed = gzip.encode(response.bodyBytes);
    return SyncHttpResponse(
      statusCode: response.statusCode,
      headers: {
        ...response.headers,
        'content-encoding': 'gzip',
        'vary': 'accept-encoding',
      },
      bodyBytes: compressed,
    );
  }

  String? _extractBearer(String? authorization) {
    if (authorization == null) return null;
    if (authorization.length > 7 && authorization.substring(0, 7).toLowerCase() == 'bearer ') {
      final token = authorization.substring(7).trim();
      return token.isEmpty ? null : token;
    }
    return null;
  }

  String? _nonEmptyOrNull(String? value) {
    if (value == null) return null;
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }
}
