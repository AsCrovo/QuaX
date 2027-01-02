import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:quax/catcher/exceptions.dart';
import 'package:quax/client/client.dart';
import 'package:quax/database/repository.dart';
import 'package:quax/profile/profile_model.dart';
import 'package:quax/sync/sync_api_router.dart';
import 'package:quax/sync/sync_archive_store.dart';
import 'package:quax/sync/sync_config_service.dart';
import 'package:quax/user.dart';

import '../group/open_feed.dart';

TweetChain _chain(String id, DateTime at) => TweetChain(
  id: id,
  tweets: [
    TweetWithCard()
      ..idStr = id
      ..fullText = 'Hello world from tweet $id ' * 10
      ..createdAt = at,
  ],
  isPinned: false,
);

class _FakeProxyBackend implements SyncProxyBackend {
  int tweetCalls = 0;
  int profileCalls = 0;
  int searchCalls = 0;
  Object? nextError;

  @override
  Future<TweetStatus> getTweet(String id, {String? cursor}) async {
    tweetCalls++;
    if (nextError != null) throw nextError!;
    return TweetStatus(chains: [_chain(id, DateTime.utc(2027, 1, 1))], cursorBottom: 'c2', cursorTop: null);
  }

  @override
  Future<Profile> getProfileByScreenName(String screenName) async {
    profileCalls++;
    if (nextError != null) throw nextError!;
    return Profile(
      UserWithExtra.fromArguments(idStr: 'u1', screenName: screenName, possiblySensitive: false),
      const ['p1'],
    );
  }

  @override
  Future<TweetStatus> getProfileTweets(String userId, {required bool includeReplies, String? cursor}) async {
    if (nextError != null) throw nextError!;
    return TweetStatus(chains: [_chain('pt1', DateTime.utc(2027, 1, 1))], cursorBottom: null, cursorTop: null);
  }

  @override
  Future<TweetStatus> searchTweets(String query, {String? cursor, int limit = 20}) async {
    searchCalls++;
    if (nextError != null) throw nextError!;
    return TweetStatus(chains: [_chain('s1', DateTime.utc(2027, 1, 1))], cursorBottom: null, cursorTop: null);
  }
}

void main() {
  useFreshDatabase();

  const token = 'secret-test-token-123';
  final authHeaders = {'authorization': 'Bearer $token'};

  test('Should enforce Bearer auth, support prefix normalization, and compress gzip responses', () async {
    final archive = SyncArchiveStore(Repository.writable, now: () => DateTime.utc(2027, 1, 1));
    await archive.appendChains('h1', [for (var i = 0; i < 5; i++) _chain('t$i', DateTime.utc(2027, 1, 1, 0, i))]);

    final router = SyncApiRouter(
      bearerToken: token,
      archive: archive,
      configBackend: SqliteSyncConfigBackend(Repository.writable),
      proxyBackend: _FakeProxyBackend(),
      basePathPrefix: '/quax-sync',
    );

    final unauth = await router.handle(const SyncHttpRequest(method: 'GET', path: '/v1/status'));
    expect(unauth.statusCode, HttpStatus.unauthorized, reason: 'Missing Bearer token must return 401');

    final prefixedStatus = await router.handle(
      SyncHttpRequest(method: 'GET', path: '/quax-sync/v1/status', headers: authHeaders),
    );
    expect(prefixedStatus.statusCode, HttpStatus.ok, reason: 'Prefixed path /quax-sync/v1/status must normalize');
    final statusJson = jsonDecode(utf8.decode(prefixedStatus.bodyBytes)) as Map<String, dynamic>;
    expect(statusJson['latest_seq'], 5, reason: 'Status must report archive latest_seq');

    final gzipResp = await router.handle(
      SyncHttpRequest(
        method: 'GET',
        path: '/quax-sync/v1/sync',
        queryParameters: const {'since_seq': '0', 'limit': '10'},
        headers: {...authHeaders, 'accept-encoding': 'gzip'},
      ),
    );
    expect(gzipResp.statusCode, HttpStatus.ok, reason: 'Prefixed sync endpoint must succeed');
    expect(gzipResp.headers['content-encoding'], 'gzip', reason: 'Large JSON response should be gzip compressed');
    final syncJson = jsonDecode(utf8.decode(gzip.decode(gzipResp.bodyBytes))) as Map<String, dynamic>;
    expect((syncJson['items'] as List).length, 5, reason: 'All 5 archived chains should be returned');
  });

  test('Should sync non-sensitive config and reject forbidden credential fields', () async {
    final archive = SyncArchiveStore(Repository.writable);
    var savedMuted = '';
    final configBackend = SqliteSyncConfigBackend(
      Repository.writable,
      readMutedRepostsRaw: () async => savedMuted,
      writeMutedRepostsRaw: (raw) async => savedMuted = raw,
    );
    final router = SyncApiRouter(
      bearerToken: token,
      archive: archive,
      configBackend: configBackend,
      proxyBackend: _FakeProxyBackend(),
    );

    for (final forbiddenKey in ['accounts', 'encryptedAccounts', 'cookie', 'auth_token', 'settings']) {
      final resp = await router.handle(
        SyncHttpRequest(
          method: 'PUT',
          path: '/v1/config',
          headers: authHeaders,
          bodyBytes: utf8.encode(jsonEncode({forbiddenKey: []})),
        ),
      );
      expect(resp.statusCode, HttpStatus.badRequest,
          reason: 'Forbidden sensitive field $forbiddenKey must be rejected');
    }

    final validPut = await router.handle(
      SyncHttpRequest(
        method: 'PUT',
        path: '/v1/config',
        headers: authHeaders,
        bodyBytes: utf8.encode(
          jsonEncode({
            'mutedRepostUsers': {
              '42': {'id': '42', 'screenName': 'spammer'},
            },
          }),
        ),
      ),
    );
    expect(validPut.statusCode, HttpStatus.ok, reason: 'Non-sensitive config update must succeed');

    final getResp = await router.handle(
      SyncHttpRequest(method: 'GET', path: '/v1/config', headers: authHeaders),
    );
    final configJson = jsonDecode(utf8.decode(getResp.bodyBytes)) as Map<String, dynamic>;
    expect(configJson.containsKey('accounts'), isFalse, reason: 'Config export must never expose accounts');
    expect(configJson.containsKey('encryptedAccounts'), isFalse,
        reason: 'Config export must never expose encryptedAccounts');
    expect((configJson['mutedRepostUsers'] as Map).containsKey('42'), isTrue,
        reason: 'Synced mutedRepostUsers must round-trip cleanly');
  });

  test('Should serve read-only proxy endpoints with short-term TTL caching and error mapping', () async {
    final archive = SyncArchiveStore(Repository.writable);
    final proxy = _FakeProxyBackend();
    final router = SyncApiRouter(
      bearerToken: token,
      archive: archive,
      configBackend: SqliteSyncConfigBackend(Repository.writable),
      proxyBackend: proxy,
    );

    final tweet1 = await router.handle(
      SyncHttpRequest(
        method: 'GET',
        path: '/v1/proxy/tweet',
        queryParameters: const {'id': '999'},
        headers: authHeaders,
      ),
    );
    final tweet2 = await router.handle(
      SyncHttpRequest(
        method: 'GET',
        path: '/v1/proxy/tweet',
        queryParameters: const {'id': '999'},
        headers: authHeaders,
      ),
    );
    expect(tweet1.headers['x-sync-cache'], 'miss', reason: 'First request should populate proxy cache');
    expect(tweet2.headers['x-sync-cache'], 'hit', reason: 'Repeated request within TTL should hit cache');
    expect(proxy.tweetCalls, 1, reason: 'TTL cache must avoid hitting X twice for same request');

    final profileResp = await router.handle(
      SyncHttpRequest(
        method: 'GET',
        path: '/v1/proxy/profile',
        queryParameters: const {'screen_name': 'flutterdev'},
        headers: authHeaders,
      ),
    );
    expect(profileResp.statusCode, HttpStatus.ok, reason: 'Profile proxy must return profile payload');
    expect(jsonDecode(utf8.decode(profileResp.bodyBytes))['pinnedTweets'], ['p1'],
        reason: 'Profile payload must include pinnedTweets');

    final searchResp = await router.handle(
      SyncHttpRequest(
        method: 'GET',
        path: '/v1/proxy/search',
        queryParameters: const {'q': 'from:flutterdev'},
        headers: authHeaders,
      ),
    );
    expect(searchResp.statusCode, HttpStatus.ok, reason: 'Search proxy must return TweetStatus JSON');

    proxy.nextError = RateLimitedException(DateTime.utc(2027, 1, 1, 1));
    final limited = await router.handle(
      SyncHttpRequest(
        method: 'GET',
        path: '/v1/proxy/tweet',
        queryParameters: const {'id': '1000'},
        headers: authHeaders,
      ),
    );
    expect(limited.statusCode, HttpStatus.tooManyRequests, reason: 'RateLimitedException must map to HTTP 429');
  });
}
