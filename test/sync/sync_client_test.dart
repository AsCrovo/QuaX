import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pref/pref.dart';
import 'package:quax/client/client.dart';
import 'package:quax/constants.dart';
import 'package:quax/database/entities.dart';
import 'package:quax/database/repository.dart';
import 'package:quax/group/feed_cache.dart';
import 'package:quax/group/feed_chunk.dart';
import 'package:quax/group/shown_feed.dart';
import 'package:quax/group/shown_feed_model.dart';
import 'package:quax/profile/profile_model.dart';
import 'package:quax/sync/sync_api_router.dart';
import 'package:quax/sync/sync_archive_store.dart';
import 'package:quax/sync/sync_client.dart';
import 'package:quax/sync/sync_config.dart';
import 'package:quax/sync/sync_config_service.dart';
import 'package:quax/sync/sync_controller.dart';
import 'package:quax/sync/sync_http_server.dart';
import 'package:quax/user.dart';

import '../group/open_feed.dart';

TweetChain _chain(String id, DateTime at) => TweetChain(
  id: id,
  tweets: [
    TweetWithCard()
      ..idStr = id
      ..fullText = 'Synced tweet body $id ' * 8
      ..createdAt = at,
  ],
  isPinned: false,
);

class _FakeProxy implements SyncProxyBackend {
  @override
  Future<TweetStatus> getTweet(String id, {String? cursor}) async =>
      TweetStatus(chains: [_chain(id, DateTime.utc(2027, 1, 2))], cursorBottom: 'c2', cursorTop: null);

  @override
  Future<Profile> getProfileByScreenName(String screenName) async => Profile(
    UserWithExtra.fromArguments(idStr: '42', screenName: screenName, possiblySensitive: false),
    const ['pin-1'],
  );

  @override
  Future<TweetStatus> getProfileTweets(String userId, {required bool includeReplies, String? cursor}) async =>
      TweetStatus(chains: [_chain('pt-$userId', DateTime.utc(2027, 1, 2))], cursorBottom: null, cursorTop: null);

  @override
  Future<TweetStatus> searchTweets(String query, {String? cursor, int limit = 20}) async =>
      TweetStatus(chains: [_chain('sr-1', DateTime.utc(2027, 1, 2))], cursorBottom: null, cursorTop: null);
}

Future<int> _reserveUnusedPort() async {
  final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = socket.port;
  await socket.close();
  return port;
}

void main() {
  useFreshDatabase();

  const token = 'test-sync-client-bearer-token';

  test('Should fall back from LAN to remote relay and re-probe LAN after cache TTL', () async {
    final archive = SyncArchiveStore(Repository.writable);
    final router = SyncApiRouter(
      bearerToken: token,
      archive: archive,
      configBackend: SqliteSyncConfigBackend(Repository.writable),
      proxyBackend: _FakeProxy(),
      basePathPrefix: '/quax-sync',
    );
    final remoteServer = SyncHttpServer(router: router, bindAddress: InternetAddress.loopbackIPv4, port: 0);
    await remoteServer.start();
    addTearDown(remoteServer.stop);

    final lanPort = await _reserveUnusedPort();
    var now = DateTime.utc(2027, 1, 2, 10, 0);
    final client = SyncClient(
      lanUrl: 'http://127.0.0.1:$lanPort',
      remoteUrl: 'http://127.0.0.1:${remoteServer.boundPort}/quax-sync',
      bearerToken: token,
      lanTimeout: const Duration(milliseconds: 500),
      remoteTimeout: const Duration(seconds: 5),
      channelCacheTtl: const Duration(minutes: 2),
      now: () => now,
    );

    final fallback = await client.getStatus();
    expect(fallback.route.channel, SyncChannelKind.remote,
        reason: 'Unreachable LAN must fall back transparently to remote relay');
    expect(client.cachedChannel, SyncChannelKind.remote,
        reason: 'Successful remote fallback should be cached temporarily');

    // Bring LAN server online while remote cache is still fresh.
    final lanServer = SyncHttpServer(router: router, bindAddress: InternetAddress.loopbackIPv4, port: lanPort);
    await lanServer.start();
    addTearDown(lanServer.stop);

    final stillRemote = await client.getStatus();
    expect(stillRemote.route.channel, SyncChannelKind.remote,
        reason: 'Within TTL window the cached remote route avoids repeated LAN timeouts');

    // Advance past 2-minute TTL so returning home switches back to zero-traffic LAN automatically.
    now = now.add(const Duration(minutes: 3));
    final backToLan = await client.getStatus();
    expect(backToLan.route.channel, SyncChannelKind.lan,
        reason: 'Once TTL expires the client must re-probe LAN and return to direct Wi-Fi sync');
  });

  test('Should paginate syncAll, preserve >100 chains without truncation, and advance lastSyncedSeq after commit',
      () async {
    const hash = 'chunk-alpha';
    final archive = SyncArchiveStore(Repository.writable, now: () => DateTime.utc(2027, 1, 2));
    // Seed 120 posts to confirm no 100-post trimming occurs during cross-day catch-up.
    await archive.appendChains(
      hash,
      [for (var i = 0; i < 120; i++) _chain('${1000 + i}', DateTime.utc(2027, 1, 1, 0, i))],
    );

    final router = SyncApiRouter(
      bearerToken: token,
      archive: archive,
      configBackend: SqliteSyncConfigBackend(Repository.writable),
      proxyBackend: _FakeProxy(),
    );
    final server = SyncHttpServer(router: router, bindAddress: InternetAddress.loopbackIPv4, port: 0);
    await server.start();
    addTearDown(server.stop);

    final feedCache = FeedCache(Repository.writable);
    final client = SyncClient(
      lanUrl: 'http://127.0.0.1:${server.boundPort}',
      remoteUrl: '',
      bearerToken: token,
    );

    final seqWrites = <int>[];
    final result = await client.syncAll(
      feedCache: feedCache,
      sinceSeq: 0,
      limit: 50,
      persistLastSeq: (seq) async => seqWrites.add(seq),
    );

    expect(result.pagesFetched, 3, reason: '120 items at limit 50 must paginate across 3 requests');
    expect(result.fetchedItems, 120, reason: 'All 120 archived items must be fetched');
    expect(seqWrites, [120], reason: 'lastSyncedSeq must only advance once after all pages commit');

    final cachedPages = await feedCache.cachedPagesByChunk([hash]);
    final cachedChains = cachedPages[hash]!.expand((p) => p.chains).toList();
    expect(cachedChains.length, 120, reason: 'Synced catch-up must bypass the 100-post cache trim cap');

    // Integrate with ShownFeed.rebuildPreservingPosition.
    final initialFeed = ShownFeed(hashes: {hash}).rebuild(cachedPages);
    expect(initialFeed.shown.length, 120, reason: 'ShownFeed should display all synced chains');

    await archive.appendChains(hash, [_chain('2000', DateTime.utc(2027, 1, 2, 12, 0))]);
    final catchup = await client.syncAll(
      feedCache: feedCache,
      sinceSeq: result.lastSyncedSeq,
      persistLastSeq: (seq) async => seqWrites.add(seq),
    );
    expect(catchup.addedPosts, 1, reason: 'Second sync should pull only the 1 new post');

    final rebuilt = initialFeed.rebuildPreservingPosition(await feedCache.cachedPagesByChunk([hash]));
    expect(rebuilt.fellBackToLatest, isFalse, reason: 'Overlapping synced batch must preserve reading position');
    expect(rebuilt.feed.shown.first.id, '2000', reason: 'Newly synced post should prepend at the top');
    expect(rebuilt.feed.shown.length, 121, reason: 'All 120 older posts must remain visible below the new post');
  });

  test('Should enforce no-cookie config guard and serve read-only proxy endpoints', () async {
    final archive = SyncArchiveStore(Repository.writable);
    var savedMuted = jsonEncode({
      '99': {'id': '99', 'screenName': 'reposter'},
    });
    final router = SyncApiRouter(
      bearerToken: token,
      archive: archive,
      configBackend: SqliteSyncConfigBackend(
        Repository.writable,
        readMutedRepostsRaw: () async => savedMuted,
        writeMutedRepostsRaw: (raw) async => savedMuted = raw,
      ),
      proxyBackend: _FakeProxy(),
      basePathPrefix: '/quax-sync',
    );
    final server = SyncHttpServer(router: router, bindAddress: InternetAddress.loopbackIPv4, port: 0);
    await server.start();
    addTearDown(server.stop);

    final client = SyncClient(
      lanUrl: '',
      remoteUrl: 'http://127.0.0.1:${server.boundPort}/quax-sync',
      bearerToken: token,
    );

    for (final forbidden in ['accounts', 'encryptedAccounts', 'cookie', 'auth_token', 'settings']) {
      await expectLater(
        () => client.putConfig({forbidden: []}),
        throwsA(isA<SyncConfigValidationException>()),
        reason: 'Client must reject forbidden field $forbidden before sending over network',
      );
    }

    final cfg = await client.getConfig();
    expect(cfg.containsKey('accounts'), isFalse, reason: 'Config pull must never contain accounts');
    expect((cfg['mutedRepostUsers'] as Map).containsKey('99'), isTrue,
        reason: 'Muted repost users must round-trip via /v1/config');

    final tweet = await client.getTweet('777');
    expect(tweet.chains.single.id, '777', reason: 'Proxy tweet detail must decode TweetStatus');
    expect(tweet.cursorBottom, 'c2', reason: 'Proxy tweet detail must preserve cursorBottom');

    final profile = await client.getProfileByScreenName('@flutterdev');
    expect(profile.user.screenName, 'flutterdev', reason: 'Proxy profile must strip leading @ and decode user');
    expect(profile.pinnedTweets, ['pin-1'], reason: 'Proxy profile must decode pinnedTweets');

    final profileTweets = await client.getProfileTweets('42', includeReplies: true);
    expect(profileTweets.chains.single.id, 'pt-42', reason: 'Proxy profile tweets must decode TweetStatus');

    final search = await client.searchTweets('from:flutterdev');
    expect(search.chains.single.id, 'sr-1', reason: 'Proxy search must decode TweetStatus');
  });

  test('Should clear remote cache and fall back to LAN when relay returns 503 collector_offline', () async {
    final archive = SyncArchiveStore(Repository.writable);
    final router = SyncApiRouter(
      bearerToken: token,
      archive: archive,
      configBackend: SqliteSyncConfigBackend(Repository.writable),
      proxyBackend: _FakeProxy(),
    );
    final lanServer = SyncHttpServer(router: router, bindAddress: InternetAddress.loopbackIPv4, port: 0);
    await lanServer.start();
    addTearDown(lanServer.stop);

    final offlineRelay = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => offlineRelay.close(force: true));
    offlineRelay.listen((request) {
      request.response.statusCode = HttpStatus.serviceUnavailable;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({'error': 'collector_offline'}));
      request.response.close();
    });

    final client = SyncClient(
      lanUrl: 'http://127.0.0.1:${lanServer.boundPort}',
      remoteUrl: 'http://127.0.0.1:${offlineRelay.port}',
      bearerToken: token,
      lanTimeout: const Duration(seconds: 2),
      remoteTimeout: const Duration(seconds: 2),
    );

    final status = await client.getStatus();
    expect(status.route.channel, SyncChannelKind.lan,
        reason: 'Healthy LAN endpoint must serve status when remote relay is offline');

    // Now test when LAN is unreachable and remote returns 503 collector_offline: cache must NOT stick to remote.
    final deadLanPort = await _reserveUnusedPort();
    final deadClient = SyncClient(
      lanUrl: 'http://127.0.0.1:$deadLanPort',
      remoteUrl: 'http://127.0.0.1:${offlineRelay.port}',
      bearerToken: token,
      lanTimeout: const Duration(milliseconds: 400),
      remoteTimeout: const Duration(seconds: 2),
    );

    await expectLater(
      deadClient.getStatus,
      throwsA(
        isA<SyncException>()
            .having((e) => e.errorCode, 'errorCode', 'collector_offline')
            .having((e) => e.message, 'message', contains('LAN:')),
      ),
      reason: 'Offline relay with unreachable LAN must preserve collector_offline and include LAN failure detail',
    );
    expect(deadClient.cachedChannel, isNull,
        reason: '503 collector_offline must never poison or extend the remote route cache');

    // Also verify a cached remote route switches back to LAN immediately on 503 collector_offline.
    final cachedLanPort = await _reserveUnusedPort();
    var returnOffline = false;
    final flappingRelay = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => flappingRelay.close(force: true));
    flappingRelay.listen((request) {
      request.response.statusCode = returnOffline ? HttpStatus.serviceUnavailable : HttpStatus.ok;
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        returnOffline
            ? jsonEncode({'error': 'collector_offline'})
            : jsonEncode({'ok': true, 'version': '5.3.1', 'uptime_seconds': 1}),
      );
      request.response.close();
    });

    final fallbackClient = SyncClient(
      lanUrl: 'http://127.0.0.1:$cachedLanPort',
      remoteUrl: 'http://127.0.0.1:${flappingRelay.port}',
      bearerToken: token,
      lanTimeout: const Duration(milliseconds: 500),
      remoteTimeout: const Duration(seconds: 2),
      channelCacheTtl: const Duration(minutes: 2),
    );
    final remoteOk = await fallbackClient.getStatus();
    expect(remoteOk.route.channel, SyncChannelKind.remote,
        reason: 'Healthy relay should be cached when LAN is temporarily down');
    expect(fallbackClient.cachedChannel, SyncChannelKind.remote);

    final restoredLan = SyncHttpServer(router: router, bindAddress: InternetAddress.loopbackIPv4, port: cachedLanPort);
    await restoredLan.start();
    addTearDown(restoredLan.stop);
    returnOffline = true;

    final res = await fallbackClient.getStatus();
    expect(res.route.channel, SyncChannelKind.lan,
        reason: '503 collector_offline on a cached remote route must immediately fall back to healthy LAN');
    expect(fallbackClient.cachedChannel, SyncChannelKind.lan,
        reason: 'Successful LAN fallback should update the cached channel back to LAN');
  });

  test('Should sync chunk_states monotonically to feed_group_chunk_refresh even with 0 new posts', () async {
    const hash = 'chunk-polled-empty';
    final oldTime = DateTime.utc(2027, 1, 2, 8, 0);
    final freshPolled = DateTime.utc(2027, 1, 2, 12, 0);
    final archive = SyncArchiveStore(Repository.writable, now: () => freshPolled);
    await archive.updateChunkState(
      chunkHash: hash,
      lastPolledAt: freshPolled,
      lastAttemptedAt: freshPolled,
      newestPostId: 'p1',
    );

    final router = SyncApiRouter(
      bearerToken: token,
      archive: archive,
      configBackend: SqliteSyncConfigBackend(Repository.writable),
      proxyBackend: _FakeProxy(),
    );
    final server = SyncHttpServer(router: router, bindAddress: InternetAddress.loopbackIPv4, port: 0);
    await server.start();
    addTearDown(server.stop);

    final feedCache = FeedCache(Repository.writable);
    await feedCache.recordRefreshed(hash, oldTime, hasUnrelatedPosts: true);

    final client = SyncClient(
      lanUrl: 'http://127.0.0.1:${server.boundPort}',
      remoteUrl: '',
      bearerToken: token,
    );

    final result = await client.syncAll(
      feedCache: feedCache,
      sinceSeq: 0,
      persistLastSeq: (_) async {},
    );
    expect(result.fetchedItems, 0, reason: 'No new archive rows exist for this polled chunk');
    final times = await feedCache.refreshTimes();
    expect(times[hash]?.refreshedAt?.toUtc(), freshPolled,
        reason: 'Collector last_polled_at must update feed_group_chunk_refresh even when 0 new posts arrive');
    expect(await feedCache.chunksWithUnrelatedPosts([hash]), {hash},
        reason: 'Monotonic sync refresh update must preserve has_unrelated_posts');

    // Verify older collector timestamp never moves local refreshed_at backwards.
    await archive.updateChunkState(
      chunkHash: hash,
      lastPolledAt: oldTime,
      lastAttemptedAt: oldTime,
    );
    await client.syncAll(
      feedCache: feedCache,
      sinceSeq: 0,
      persistLastSeq: (_) async {},
    );
    expect((await feedCache.refreshTimes())[hash]?.refreshedAt?.toUtc(), freshPolled,
        reason: 'Older collector last_polled_at must never regress local refreshed_at');
  });

  test('Should hold lastSyncedSeq on unmatched chunk_hash and recover after aligning config hashes', () async {
    final db = await Repository.writable();
    final alice = UserSubscription(
      id: 'u1',
      screenName: 'alice',
      name: 'Alice',
      profileImageUrlHttps: null,
      verified: false,
      createdAt: DateTime(2026, 1, 1, 10, 0, 0),
      inFeed: true,
    );
    final bob = UserSubscription(
      id: 'u2',
      screenName: 'bob',
      name: 'Bob',
      profileImageUrlHttps: null,
      verified: false,
      createdAt: DateTime(2026, 2, 1, 10, 0, 0),
      inFeed: true,
    );
    await db.insert(tableSubscription, alice.toMap());
    await db.insert(tableSubscription, bob.toMap());
    final serverHash = feedChunksOf(
      SubscriptionGroupGet(
        id: '-1',
        name: 'All',
        icon: '',
        subscriptions: [alice, bob],
        includeReplies: true,
        includeRetweets: true,
      ),
    ).single.hash;

    const clientHash = 'local-mismatched-hash';
    final archive = SyncArchiveStore(Repository.writable, now: () => DateTime.utc(2027, 1, 2, 12, 0));
    await archive.appendChains(serverHash, [_chain('fresh-3m', DateTime.utc(2027, 1, 2, 11, 57))]);

    final router = SyncApiRouter(
      bearerToken: token,
      archive: archive,
      configBackend: SqliteSyncConfigBackend(Repository.writable),
      proxyBackend: _FakeProxy(),
    );
    final server = SyncHttpServer(router: router, bindAddress: InternetAddress.loopbackIPv4, port: 0);
    await server.start();
    addTearDown(server.stop);

    // Simulate client having reversed createdAt order (different chunk hash before Pull config).
    await db.update(
      tableSubscription,
      {'created_at': sqliteDateFormat.format(DateTime(2026, 6, 1, 10, 0, 0))},
      where: 'id = ?',
      whereArgs: ['u1'],
    );
    final feedCache = FeedCache(Repository.writable);
    await feedCache.purgeOrphans();
    expect(feedCache.liveHashes, isNot(contains(serverHash)),
        reason: 'Mismatched createdAt produces a different local chunk hash before pullConfig');

    final client = SyncClient(
      lanUrl: 'http://127.0.0.1:${server.boundPort}',
      remoteUrl: '',
      bearerToken: token,
    );
    final seqWrites = <int>[];
    final mismatchResult = await client.syncAll(
      feedCache: feedCache,
      sinceSeq: 0,
      persistLastSeq: (seq) async => seqWrites.add(seq),
    );
    expect(mismatchResult.unmatchedChunkHashes, {serverHash},
        reason: 'Unmatched server chunk hash must be reported instead of silently dropped');
    expect(mismatchResult.lastSyncedSeq, 0,
        reason: 'When 100% of fetched items are unmatched, lastSyncedSeq must not advance');
    expect(seqWrites, isEmpty, reason: 'persistLastSeq must not be called for an all-unmatched batch');

    // Now test SyncController.pullConfig resetting lastSyncedSeq when chunk hashes change.
    final prefs = PrefServiceCache(
      defaults: {
        ...syncPrefDefaults,
        optionSyncRole: 'client',
        optionSyncClientLanUrl: 'http://127.0.0.1:${server.boundPort}',
        optionSyncClientToken: token,
        optionSyncClientLastSeq: 99,
      },
    );
    var currentLive = <String>{clientHash};
    final alignedController = SyncController(
      prefs: prefs,
      feedCache: feedCache,
      archive: archive,
      configBackend: SqliteSyncConfigBackend(Repository.writable, prefs: prefs),
      onConfigPulled: () async {
        currentLive = {serverHash};
      },
      loadLiveChunkHashes: () async => currentLive,
    );
    addTearDown(alignedController.destroy);

    await alignedController.pullConfig();
    expect(prefs.get<int>(optionSyncClientLastSeq), 0,
        reason: 'pullConfig introducing new or changed chunk hashes must reset lastSyncedSeq to 0');
  });

  test('Should auto-reset cursor when collector archive was rebuilt with sinceSeq > latestSeq', () async {
    const hash = 'chunk-reset';
    final archive = SyncArchiveStore(Repository.writable, now: () => DateTime.utc(2027, 1, 2, 12, 0));
    await archive.appendChains(hash, [
      _chain('rebuilt-1', DateTime.utc(2027, 1, 2, 11, 55)),
      _chain('rebuilt-2', DateTime.utc(2027, 1, 2, 11, 58)),
    ]);

    final router = SyncApiRouter(
      bearerToken: token,
      archive: archive,
      configBackend: SqliteSyncConfigBackend(Repository.writable),
      proxyBackend: _FakeProxy(),
    );
    final server = SyncHttpServer(router: router, bindAddress: InternetAddress.loopbackIPv4, port: 0);
    await server.start();
    addTearDown(server.stop);

    final feedCache = FeedCache(Repository.writable);
    final client = SyncClient(
      lanUrl: 'http://127.0.0.1:${server.boundPort}',
      remoteUrl: '',
      bearerToken: token,
    );
    final seqWrites = <int>[];
    final result = await client.syncAll(
      feedCache: feedCache,
      sinceSeq: 500,
      persistLastSeq: (seq) async => seqWrites.add(seq),
    );

    expect(result.truncated, isTrue, reason: 'Rebuilt archive behind client cursor must report truncated');
    expect(result.addedPosts, 2, reason: 'Client must automatically re-sync from seq 0 and merge rebuilt posts');
    expect(result.lastSyncedSeq, 2, reason: 'Client cursor must reset down to the new latestSeq');
    expect(seqWrites, [2], reason: 'Persisted cursor must reflect the rebuilt archive latestSeq');
  });

  test('Should archive server foreground page immediately without hiding non-overlapping gaps', () async {
    const hash = 'chunk-fg-archive';
    final now = DateTime.utc(2027, 1, 2, 12, 0);
    final prefs = PrefServiceCache(defaults: {...syncPrefDefaults, optionSyncRole: 'server'});
    final archive = SyncArchiveStore(Repository.writable, now: () => now);
    final controller = SyncController(
      prefs: prefs,
      feedCache: FeedCache(Repository.writable),
      archive: archive,
      configBackend: SqliteSyncConfigBackend(Repository.writable, prefs: prefs),
      now: () => now,
    );
    addTearDown(controller.destroy);

    // Seed an older collector watermark first.
    await archive.updateChunkState(
      chunkHash: hash,
      lastPolledAt: now.subtract(const Duration(hours: 3)),
      lastAttemptedAt: now.subtract(const Duration(hours: 3)),
      newestPostId: '100',
    );

    // Foreground fetch returns a brand-new post (3 min ago) that does not overlap '100'.
    final nonOverlapInserted = await controller.archiveFetchedFirstPage(
      hash,
      TweetStatus(chains: [_chain('300', now.subtract(const Duration(minutes: 3)))], cursorBottom: 'c1', cursorTop: null),
    );
    expect(nonOverlapInserted, 1, reason: 'Fresh foreground page must be immediately archived in server mode');
    expect((await archive.getChunkState(hash))?.newestPostId, '100',
        reason: 'Non-overlapping foreground page must not hide the gap from collector backfill');

    // Overlapping foreground page safely advances the watermark.
    await controller.archiveFetchedFirstPage(
      hash,
      TweetStatus(
        chains: [
          _chain('301', now.subtract(const Duration(minutes: 1))),
          _chain('100', now.subtract(const Duration(hours: 3))),
        ],
        cursorBottom: 'c1',
        cursorTop: null,
      ),
    );
    expect((await archive.getChunkState(hash))?.newestPostId, '301',
        reason: 'Overlapping foreground page may safely advance sync_chunk_state.newest_post_id');
  });

  test('Should show all synced posts across chunks without frontier holdback in sync-client mode', () async {
    final now = DateTime.utc(2027, 1, 2, 12, 0);
    final subA = UserSubscription(
      id: 'a',
      screenName: 'alice',
      name: 'Alice',
      profileImageUrlHttps: null,
      verified: false,
      createdAt: DateTime(2026, 1, 1),
      inFeed: true,
    );
    final subB = UserSubscription(
      id: 'b',
      screenName: 'bob',
      name: 'Bob',
      profileImageUrlHttps: null,
      verified: false,
      createdAt: DateTime(2026, 1, 2),
      inFeed: true,
    );
    final chunkA = SharedSearchFeedChunk([subA], includeReplies: true, includeRetweets: true);
    final chunkB = SharedSearchFeedChunk([subB], includeReplies: true, includeRetweets: true);
    final feedCache = FeedCache(Repository.writable);
    await feedCache.storeFirstPage(
      chunkA.hash,
      TweetStatus(chains: [_chain('a-new', now.subtract(const Duration(minutes: 2)))], cursorBottom: 'stale-a', cursorTop: null),
    );
    await feedCache.storeFirstPage(
      chunkB.hash,
      TweetStatus(chains: [_chain('b-old', now.subtract(const Duration(hours: 2)))], cursorBottom: 'stale-b', cursorTop: null),
    );

    final model = ShownFeedModel(
      cache: feedCache,
      chunks: [chunkA, chunkB],
      onAuthors: (_) {},
      allowRemotePaging: () => false,
    );
    addTearDown(model.destroy);
    await model.open();

    expect(model.feed.shown.map((c) => c.id).toList(), ['a-new', 'b-old'],
        reason: 'In sync-client mode, stale cursors must not hold back already-synced posts from other chunks');
    expect(model.feed.held, isEmpty, reason: 'Client mode must not leave synced posts hidden in held');
  });
}
