import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:quax/catcher/exceptions.dart';
import 'package:quax/client/account_endpoint_status.dart';
import 'package:quax/client/client.dart';
import 'package:quax/client/request_regulator.dart';
import 'package:quax/client/x_client_transaction_id/client_transaction_id_exception.dart';
import 'package:quax/database/entities.dart';
import 'package:quax/database/repository.dart';
import 'package:quax/group/feed_chunk.dart';
import 'package:quax/sync/sync_archive_store.dart';
import 'package:quax/sync/sync_collector_service.dart';
import 'package:quax/sync/sync_models.dart';

import '../group/open_feed.dart';

TweetChain _chain(String id, DateTime at) => TweetChain(
  id: id,
  tweets: [
    TweetWithCard()
      ..idStr = id
      ..createdAt = at,
  ],
  isPinned: false,
);

FeedChunk _chunk(String id) => CommunityFeedChunk(
  CommunitySubscription(id: id, name: 'C$id', bannerUrl: null, createdAt: DateTime(2026)),
);

Account _account([String id = 'acc1', String screenName = 'collector']) =>
    Account(id: id, authHeader: '{}', screenName: screenName);

void main() {
  useFreshDatabase();

  test('Should collect serially, establish baseline with 1 page, then backfill up to 5 pages and flag gap', () async {
    var now = DateTime(2027, 1, 1, 12);
    final archive = SyncArchiveStore(Repository.writable, now: () => now);
    final slept = <Duration>[];
    final requested = <(String hash, String? cursor)>[];
    final c1 = _chunk('1');
    final c2 = _chunk('2');

    var inFlight = 0;
    var maxConcurrent = 0;
    var round = 1;

    final collector = SyncCollectorService(
      archive: archive,
      loadChunks: () async => [c1, c2],
      accounts: () async => [_account()],
      endpointStatus: AccountEndpointStatus(),
      regulator: RequestRegulator.unthrottled(),
      sleep: (duration) async {
        slept.add(duration);
        now = now.add(duration);
      },
      now: () => now,
      random: Random(0),
      config: SyncCollectorConfig(minRequestIntervalSeconds: 90, jitterMaxSeconds: 0, maxBackfillPages: 5),
      fetchPage: (chunk, cursor, account) async {
        inFlight++;
        maxConcurrent = max(maxConcurrent, inFlight);
        requested.add((chunk.hash, cursor));
        await Future<void>.delayed(Duration.zero);
        inFlight--;

        if (round == 1) {
          return TweetStatus(chains: [_chain('${chunk.hash}-init', now)], cursorBottom: 'old_cur', cursorTop: null);
        }
        // Round 2: c1 never overlaps its watermark -> must stop at 1 + 5 = 6 pages and mark has_gap = true.
        if (chunk.hash == c1.hash) {
          final pageNum = cursor == null ? 1 : int.parse(cursor.substring(1));
          return TweetStatus(
            chains: [_chain('gap-$pageNum', now.subtract(Duration(minutes: pageNum)))],
            cursorBottom: 'p${pageNum + 1}',
            cursorTop: null,
          );
        }
        // c2 overlaps immediately on page 1.
        return TweetStatus(
          chains: [_chain('c2-new', now), _chain('${c2.hash}-init', now.subtract(const Duration(minutes: 1)))],
          cursorBottom: 'p2',
          cursorTop: null,
        );
      },
    );

    await collector.runSingleRound();
    expect(maxConcurrent, 1, reason: 'Collector must never send concurrent requests');
    expect(requested.length, 2, reason: 'Initial baseline fetch must only grab 1 page per new chunk');
    expect(slept.first, const Duration(seconds: 90), reason: 'Safe spacing must be enforced between requests');

    round = 2;
    requested.clear();
    final results = await collector.runSingleRound();
    final c1Result = results.singleWhere((r) => r.chunkHash == c1.hash);
    final c2Result = results.singleWhere((r) => r.chunkHash == c2.hash);

    expect(c1Result.pagesFetched, 6, reason: 'Backfill must stop after page 1 plus 5 backfill pages');
    expect(c1Result.hasGap, isTrue, reason: 'Unbridged watermark after max backfill must mark has_gap');
    expect(c2Result.pagesFetched, 1, reason: 'Overlapping first page must stop backfill immediately');
    expect(c2Result.hasGap, isFalse, reason: 'Overlapping chunk must clear has_gap');
    expect((await archive.getChunkState(c1.hash))?.hasGap, isTrue, reason: 'Gap flag must persist in DB');
  });

  test('Should invalidate signer and retry once on ClientTransactionIdException', () async {
    final now = DateTime(2027, 1, 1, 12);
    final archive = SyncArchiveStore(Repository.writable, now: () => now);
    var invalidated = 0;
    var attempts = 0;

    final collector = SyncCollectorService(
      archive: archive,
      loadChunks: () async => [_chunk('1')],
      accounts: () async => [_account()],
      regulator: RequestRegulator.unthrottled(),
      invalidateTransactionId: () => invalidated++,
      sleep: (_) async {},
      now: () => now,
      config: SyncCollectorConfig(jitterMaxSeconds: 0),
      fetchPage: (chunk, cursor, account) async {
        attempts++;
        if (attempts == 1) throw const ClientTransactionIdException('stale importmap');
        return TweetStatus(chains: [_chain('ok1', now)], cursorBottom: null, cursorTop: null);
      },
    );

    final results = await collector.runSingleRound();
    expect(invalidated, 1, reason: 'Signer cache must be invalidated on ClientTransactionIdException');
    expect(attempts, 2, reason: 'Collector should retry the failed chunk once after invalidation');
    expect(results.single.insertedCount, 1, reason: 'Retried request should archive posts normally');
  });

  test('Should trip circuit breaker immediately on 401 session expired', () async {
    final now = DateTime(2027, 1, 1, 12);
    final archive = SyncArchiveStore(Repository.writable, now: () => now);
    var calls = 0;

    final collector = SyncCollectorService(
      archive: archive,
      loadChunks: () async => [_chunk('1'), _chunk('2')],
      accounts: () async => [_account()],
      regulator: RequestRegulator.unthrottled(),
      sleep: (_) async {},
      now: () => now,
      config: SyncCollectorConfig(jitterMaxSeconds: 0),
      fetchPage: (chunk, cursor, account) async {
        calls++;
        throw SessionRejectedException('collector');
      },
    );

    await collector.runSingleRound();
    expect(calls, 1, reason: 'Circuit breaker must stop before polling remaining chunks');
    expect(collector.status.phase, SyncCollectorPhase.circuitBroken, reason: 'Phase must report circuitBroken');
    expect(collector.status.alertCode, 'session_expired', reason: 'Alert code must expose session expiry');
  });

  test('Should pause during quiet hours when quietMode is pause', () async {
    final night = DateTime(2027, 1, 1, 3, 30);
    final archive = SyncArchiveStore(Repository.writable, now: () => night);
    var calls = 0;

    final collector = SyncCollectorService(
      archive: archive,
      loadChunks: () async => [_chunk('1')],
      accounts: () async => [_account()],
      regulator: RequestRegulator.unthrottled(),
      sleep: (_) async {},
      now: () => night,
      config: SyncCollectorConfig(
        quietStartHour: 2,
        quietEndHour: 7,
        quietMode: SyncQuietMode.pause,
      ),
      fetchPage: (chunk, cursor, account) async {
        calls++;
        return TweetStatus(chains: const [], cursorBottom: null, cursorTop: null);
      },
    );

    await collector.runSingleRound();
    expect(calls, 0, reason: 'Pause quiet mode must skip polling during 02:00-07:00');
    expect(collector.status.phase, SyncCollectorPhase.pausedQuietHours,
        reason: 'Status must report pausedQuietHours');
    expect(collector.status.nextPollAt, DateTime(2027, 1, 1, 7),
        reason: 'Next poll should wait until quiet window ends');
  });

  test('Should skip older pinned tweet when selecting page-1 newestPostId watermark', () async {
    final now = DateTime(2027, 1, 2, 12, 0);
    final archive = SyncArchiveStore(Repository.writable, now: () => now);
    final chunk = _chunk('pin-test');
    final pinned = TweetChain(
      id: '10',
      tweets: [
        TweetWithCard()
          ..idStr = '10'
          ..createdAt = now.subtract(const Duration(days: 300)),
      ],
      isPinned: true,
    );
    final fresh = _chain('999', now.subtract(const Duration(minutes: 2)));

    final collector = SyncCollectorService(
      archive: archive,
      loadChunks: () async => [chunk],
      accounts: () async => [_account()],
      regulator: RequestRegulator.unthrottled(),
      sleep: (_) async {},
      now: () => now,
      fetchPage: (chunk, cursor, account) async =>
          TweetStatus(chains: [pinned, fresh], cursorBottom: null, cursorTop: null),
    );

    await collector.runSingleRound();
    expect((await archive.getChunkState(chunk.hash))?.newestPostId, '999',
        reason: 'An old pinned tweet at index 0 must not become the collector watermark');
  });
}
