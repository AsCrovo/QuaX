import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:quax/catcher/exceptions.dart';
import 'package:quax/client/client.dart';
import 'package:quax/database/entities.dart';
import 'package:quax/database/repository.dart';
import 'package:quax/group/feed_cache.dart';
import 'package:quax/group/feed_chunk.dart';
import 'package:quax/group/search_query.dart';
import 'package:quax/sync/sync_api_router.dart';
import 'package:quax/sync/sync_archive_store.dart';
import 'package:quax/sync/sync_backfill_service.dart';
import 'package:quax/sync/sync_backfill_store.dart';
import 'package:quax/sync/sync_client.dart';
import 'package:quax/sync/sync_config_service.dart';
import 'package:quax/sync/sync_http_server.dart';
import 'package:quax/tweet/date_filter.dart';
import 'package:quax/tweet/refresh_scroll_anchor.dart';

import '../group/open_feed.dart';

TweetChain _chain(String id, DateTime createdAt) => TweetChain(
  id: id,
  tweets: [
    TweetWithCard()
      ..idStr = id
      ..fullText = 'Tweet body $id'
      ..createdAt = createdAt,
  ],
  isPinned: false,
);

Account _account([String id = 'acc1']) => Account(id: id, authHeader: '{}', screenName: 'collector');

void main() {
  useFreshDatabase();

  group('SyncBackfillStore & midnight window', () {
    test('Should handle same-day and cross-midnight idle windows accurately', () {
      expect(isHourWithinWindow(0, startHour: 1, endHour: 7), isFalse, reason: '00:00 is before 01:00..07:00');
      expect(isHourWithinWindow(1, startHour: 1, endHour: 7), isTrue, reason: 'Start hour is inclusive');
      expect(isHourWithinWindow(6, startHour: 1, endHour: 7), isTrue, reason: '06:00 is inside 01:00..07:00');
      expect(isHourWithinWindow(7, startHour: 1, endHour: 7), isFalse, reason: 'End hour is exclusive');

      expect(isHourWithinWindow(23, startHour: 23, endHour: 7), isTrue, reason: '23:00 is inside 23:00..07:00');
      expect(isHourWithinWindow(3, startHour: 23, endHour: 7), isTrue, reason: '03:00 is inside 23:00..07:00');
      expect(isHourWithinWindow(7, startHour: 23, endHour: 7), isFalse, reason: '07:00 ends 23:00..07:00');
      expect(isHourWithinWindow(15, startHour: 23, endHour: 7), isFalse, reason: '15:00 is outside 23:00..07:00');
      expect(isHourWithinWindow(12, startHour: 5, endHour: 5), isFalse, reason: 'Equal start/end disables window');
    });

    test('Should delete synthetic archive rows for user/list tasks while preserving real group chunks', () async {
      final archive = SyncArchiveStore(Repository.writable);
      final store = SyncBackfillStore(Repository.writable);

      final userTask = await store.createTask(
        const SyncBackfillCreateRequest(
          targetKind: BackfillTargetKind.user,
          targetId: '@alice',
          startDay: '2027-01-01',
          endDay: '2027-01-02',
        ),
      );
      expect(userTask.targetId, 'alice', reason: 'Leading @ should be normalized off targetId');
      await archive.appendChains(
        userTask.syntheticChunkHash,
        [_chain('u1', DateTime.utc(2027, 1, 1, 10))],
        isBackfill: true,
      );

      final groupTask = await store.createTask(
        const SyncBackfillCreateRequest(
          targetKind: BackfillTargetKind.group,
          targetId: 'g1',
          targetLabel: 'Tech',
          startDay: '2027-01-01',
          endDay: '2027-01-01',
        ),
      );
      await archive.appendChains('real-hash-1', [_chain('g1t1', DateTime.utc(2027, 1, 1, 12))], isBackfill: true);

      await store.deleteTask(userTask.id);
      await store.deleteTask(groupTask.id);

      final syntheticLeft = await archive.queryChunkResults(userTask.syntheticChunkHash);
      expect(syntheticLeft.total, 0, reason: 'Deleting a synthetic user task must remove its archive rows');

      final groupLeft = await archive.queryChunkResults('real-hash-1');
      expect(groupLeft.total, 1, reason: 'Deleting a group task must keep merged real chunk archive rows');
    });
  });

  group('buildBackfillUnitsForDay', () {
    test('Should preserve real chunk hashes, dedupe shared chunks, skip communities, and repack to 476 chars', () {
      final now = DateTime.utc(2027, 1, 2);
      final subA = UserSubscription(
        id: '1',
        screenName: 'alpha_user',
        name: 'Alpha',
        profileImageUrlHttps: null,
        verified: false,
        createdAt: DateTime(2026, 1, 1),
        inFeed: true,
      );
      final searchSub = SearchSubscription(id: 'flutter since:2025-01-01 until:2025-02-01', createdAt: DateTime(2026, 1, 2));
      final shared = SharedSearchFeedChunk([subA, searchSub], includeReplies: true, includeRetweets: true);
      final community = CommunityFeedChunk(
        CommunitySubscription(id: 'c1', name: 'Comm', bannerUrl: null, createdAt: DateTime(2026, 1, 3)),
      );
      final listChunk = ListFeedChunk(
        ListSubscription(id: 'list99', name: 'L99', bannerUrl: null, createdAt: DateTime(2026, 1, 4)),
        includeReplies: false,
        includeRetweets: true,
      );

      final task = SyncBackfillTask(
        id: 't1',
        targetKind: BackfillTargetKind.allGroups,
        targetId: '',
        targetLabel: 'All groups',
        startDay: '2027-01-02',
        endDay: '2027-01-02',
        createdAt: now,
        updatedAt: now,
      );

      final units = buildBackfillUnitsForDay(
        task: task,
        day: DateTime(2027, 1, 2),
        groupChunks: [shared, shared, community, listChunk],
      );

      expect(units, hasLength(2), reason: 'Duplicate shared chunk must dedupe and community must be skipped');
      expect(units[0].archiveChunkHash, shared.hash, reason: 'Shared chunk must keep its real hash');
      expect(units[0].mergesIntoFeedCache, isTrue);
      expect(units[0].query, contains('since:2027-01-01 until:2027-01-03'), reason: 'Day D must query D-1..D+1');
      expect(units[0].query, isNot(contains('since:2025-01-01')), reason: 'Embedded since/until must be stripped');
      expect(units[1].archiveChunkHash, listChunk.hash, reason: 'List chunk in group must keep its real hash');
      expect(units[1].query, contains('list:list99'));
      expect(units[1].query, contains('since:2027-01-01 until:2027-01-03'));
    });

    test('Should repack large chunks within maxQueryLengthForDaySearch (476 chars)', () {
      final subs = [
        for (var i = 0; i < 60; i++)
          UserSubscription(
            id: '$i',
            screenName: 'user_${i.toString().padLeft(2, '0')}',
            name: 'User $i',
            profileImageUrlHttps: null,
            verified: false,
            createdAt: DateTime(2026, 1, 1 + (i % 28)),
            inFeed: true,
          ),
      ];
      final packedNormal = packFeedChunks(subs, includeReplies: true, includeRetweets: true);
      final chunk = SharedSearchFeedChunk(packedNormal.first, includeReplies: true, includeRetweets: true);
      expect(chunk.query.length, lessThanOrEqualTo(maxQueryLength), reason: 'Input chunk must be valid under 512 chars');
      expect(chunk.query.length, greaterThan(maxQueryLengthForDaySearch),
          reason: 'Input chunk must exceed 476 chars so day backfill has to repack it');

      final task = SyncBackfillTask(
        id: 't2',
        targetKind: BackfillTargetKind.group,
        targetId: 'g1',
        targetLabel: 'Big Group',
        startDay: '2027-01-02',
        endDay: '2027-01-02',
        createdAt: DateTime.utc(2027, 1, 2),
        updatedAt: DateTime.utc(2027, 1, 2),
      );
      final units = buildBackfillUnitsForDay(task: task, day: DateTime(2027, 1, 2), groupChunks: [chunk]);
      expect(units.length, greaterThan(1), reason: 'Long group chunk must split under 476-char base budget');
      expect(maxQueryLengthForDaySearch, 476);
      for (final unit in units) {
        expect(unit.archiveChunkHash, chunk.hash, reason: 'Every split sub-query must write to the real chunk hash');
        expect(unit.query.length, lessThanOrEqualTo(maxQueryLength), reason: 'Query plus date bounds must remain within X limit');
      }
    });
  });

  group('SyncBackfillService scheduling, trimming, checkpoints, and errors', () {
    test('Should trim strictly to local day, early-stop before D-1, and resume from checkpoint', () async {
      final now = DateTime(2027, 1, 5, 3, 0);
      final archive = SyncArchiveStore(Repository.writable, now: () => now);
      final store = SyncBackfillStore(Repository.writable, now: () => now);
      final queries = <String>[];

      final task = await store.createTask(
        const SyncBackfillCreateRequest(
          targetKind: BackfillTargetKind.user,
          targetId: 'alice',
          startDay: '2027-01-01',
          endDay: '2027-01-02',
          scheduleMode: BackfillScheduleMode.idleGap,
          maxPagesPerDay: 5,
        ),
      );

      final service = SyncBackfillService(
        store: store,
        archive: archive,
        loadGroupChunks: (_) async => const [],
        pickAccount: (_) async => _account(),
        waitForSafePace: (_, _) async {},
        now: () => now,
        searchPage: (query, cursor, account) async {
          queries.add('$query|${cursor ?? 'p1'}');
          if (query.contains('since:2026-12-31 until:2027-01-02')) {
            // Day 1: page 1 has one matching local day tweet + one next-day tweet; page 2 is strictly older -> early stop.
            if (cursor == null) {
              return TweetStatus(
                chains: [
                  _chain('d1-keep', DateTime(2027, 1, 1, 15, 0)),
                  _chain('d2-drop', DateTime(2027, 1, 2, 2, 0)),
                ],
                cursorBottom: 'c2',
                cursorTop: null,
              );
            }
            return TweetStatus(
              chains: [_chain('d0-old', DateTime(2026, 12, 30, 12, 0))],
              cursorBottom: 'c3',
              cursorTop: null,
            );
          }
          // Day 2: single matching tweet, no cursor.
          return TweetStatus(
            chains: [_chain('d2-keep', DateTime(2027, 1, 2, 18, 0))],
            cursorBottom: null,
            cursorTop: null,
          );
        },
      );

      final stepped1 = await service.runNextUnit(now: now, immediateOnly: false, isIdleGap: true);
      expect(stepped1, isTrue);
      var afterDay1 = (await store.getTask(task.id))!;
      expect(afterDay1.completedUnits, 1, reason: 'Day 1 unit should be checkpointed immediately');
      expect(afterDay1.currentDay, '2027-01-02', reason: 'Checkpoint must advance to Day 2');
      expect(afterDay1.collectedCount, 1, reason: 'Only local 2027-01-01 tweet should be kept');
      expect(queries.length, 2, reason: 'Early stop must halt paging once page falls before target local day');

      // Simulate restart while running + pause/resume cycle.
      await store.markRunning(task.id);
      await store.resetInterruptedRunningTasks();
      await store.pauseTask(task.id);
      final pausedRun = await service.runNextUnit(now: now, immediateOnly: false, isIdleGap: true);
      expect(pausedRun, isFalse, reason: 'Paused tasks must not execute');

      await store.resumeTask(task.id);
      final stepped2 = await service.runNextUnit(now: now, immediateOnly: false, isIdleGap: true);
      expect(stepped2, isTrue);
      final completed = (await store.getTask(task.id))!;
      expect(completed.status, BackfillTaskStatus.completed);
      expect(completed.completedUnits, 2);
      expect(completed.collectedCount, 2);
      expect(queries.last, contains('since:2027-01-01 until:2027-01-03'),
          reason: 'Resume must start directly on Day 2 without re-fetching Day 1');

      final results = await archive.queryChunkResults(task.syntheticChunkHash);
      expect(results.items.map((e) => e.chainId).toSet(), {'d1-keep', 'd2-keep'});
      expect(results.items.every((e) => e.isBackfill), isTrue, reason: 'Backfill rows must set is_backfill = 1');
    });

    test('Should enforce idle_gap, idle_window (midnight wrap), and immediate scheduling priorities', () async {
      final archive = SyncArchiveStore(Repository.writable);
      final store = SyncBackfillStore(Repository.writable);
      final service = SyncBackfillService(
        store: store,
        archive: archive,
        loadGroupChunks: (_) async => const [],
        pickAccount: (_) async => _account(),
        waitForSafePace: (_, _) async {},
        searchPage: (q, c, a) async => TweetStatus(chains: const [], cursorBottom: null, cursorTop: null),
      );

      final gapTask = await store.createTask(
        const SyncBackfillCreateRequest(
          targetKind: BackfillTargetKind.user,
          targetId: 'gapuser',
          startDay: '2027-01-01',
          endDay: '2027-01-01',
          scheduleMode: BackfillScheduleMode.idleGap,
        ),
      );
      final windowTask = await store.createTask(
        const SyncBackfillCreateRequest(
          targetKind: BackfillTargetKind.user,
          targetId: 'winuser',
          startDay: '2027-01-01',
          endDay: '2027-01-01',
          scheduleMode: BackfillScheduleMode.idleWindow,
          idleStartHour: 23,
          idleEndHour: 7,
        ),
      );

      expect(
        await service.pickNextEligibleTask(now: DateTime(2027, 1, 2, 12, 0), immediateOnly: true, isIdleGap: false),
        isNull,
        reason: 'Neither idle_gap nor idle_window may run during active immediate-only slots',
      );

      final noonGap = await service.pickNextEligibleTask(
        now: DateTime(2027, 1, 2, 12, 0),
        immediateOnly: false,
        isIdleGap: true,
      );
      expect(noonGap?.id, gapTask.id, reason: 'At noon only idle_gap is eligible');

      final nightGap = await service.pickNextEligibleTask(
        now: DateTime(2027, 1, 2, 23, 30),
        immediateOnly: false,
        isIdleGap: true,
      );
      expect(nightGap?.id, windowTask.id, reason: 'Inside 23..7 window idle_window runs with priority');

      final immediateTask = await store.createTask(
        const SyncBackfillCreateRequest(
          targetKind: BackfillTargetKind.user,
          targetId: 'immuser',
          startDay: '2027-01-01',
          endDay: '2027-01-01',
          scheduleMode: BackfillScheduleMode.immediate,
        ),
      );
      final urgent = await service.pickNextEligibleTask(
        now: DateTime(2027, 1, 2, 12, 0),
        immediateOnly: true,
        isIdleGap: false,
      );
      expect(urgent?.id, immediateTask.id, reason: 'immediate task runs even outside idle gaps');
    });

    test('Should enter rate limit on 429 and trip circuit breaker + pause task on 401', () async {
      final archive = SyncArchiveStore(Repository.writable);
      final store = SyncBackfillStore(Repository.writable);
      String? trippedCode;
      Duration? rateLimitWait;
      Object errorToThrow = RateLimitedException(DateTime.now().add(const Duration(minutes: 10)));

      final task = await store.createTask(
        const SyncBackfillCreateRequest(
          targetKind: BackfillTargetKind.user,
          targetId: 'erruser',
          startDay: '2027-01-01',
          endDay: '2027-01-02',
          scheduleMode: BackfillScheduleMode.immediate,
        ),
      );

      final service = SyncBackfillService(
        store: store,
        archive: archive,
        loadGroupChunks: (_) async => const [],
        pickAccount: (_) async => _account(),
        waitForSafePace: (_, _) async {},
        onRateLimited: (wait, _) => rateLimitWait = wait,
        onCircuitBreaker: (code, _, _) => trippedCode = code,
        searchPage: (_, _, _) async => throw errorToThrow,
      );

      await service.runNextUnit(now: DateTime(2027, 1, 2, 12, 0), immediateOnly: true, isIdleGap: false);
      expect(rateLimitWait, isNotNull, reason: '429 must trigger collector rate-limit cooldown');
      expect((await store.getTask(task.id))!.status, BackfillTaskStatus.queued,
          reason: '429 must keep task queued to retry after cooldown');

      errorToThrow = SessionRejectedException('401 unauthorized');
      await service.runNextUnit(now: DateTime(2027, 1, 2, 12, 0), immediateOnly: true, isIdleGap: false);
      expect(trippedCode, 'session_expired', reason: '401 must trip collector circuit breaker');
      expect((await store.getTask(task.id))!.status, BackfillTaskStatus.paused,
          reason: '401 must pause task until credentials are restored');
    });

    test('Should page past 5 pages when maxPagesPerDay is 0, persist per page, and stop at day boundary', () async {
      final now = DateTime(2027, 1, 5, 3, 0);
      final archive = SyncArchiveStore(Repository.writable, now: () => now);
      final store = SyncBackfillStore(Repository.writable, now: () => now);
      final task = await store.createTask(
        const SyncBackfillCreateRequest(
          targetKind: BackfillTargetKind.user,
          targetId: 'prolific',
          startDay: '2027-01-01',
          endDay: '2027-01-01',
          scheduleMode: BackfillScheduleMode.immediate,
          maxPagesPerDay: 0,
        ),
      );
      expect(task.maxPagesPerDay, 0);
      expect(task.isUnlimitedPagesPerDay, isTrue);

      var pageNum = 0;
      var persistedDuringFetch = 0;
      final service = SyncBackfillService(
        store: store,
        archive: archive,
        loadGroupChunks: (_) async => const [],
        pickAccount: (_) async => _account(),
        waitForSafePace: (_, _) async {},
        now: () => now,
        searchPage: (query, cursor, account) async {
          pageNum++;
          if (pageNum == 4) {
            persistedDuringFetch = (await archive.queryChunkResults(task.syntheticChunkHash)).total;
          }
          if (pageNum <= 7) {
            return TweetStatus(
              chains: [_chain('p$pageNum', DateTime(2027, 1, 1, 20 - pageNum, 0))],
              cursorBottom: 'c${pageNum + 1}',
              cursorTop: null,
            );
          }
          // Page 8 falls strictly before target local day 2027-01-01 -> early stop.
          return TweetStatus(
            chains: [_chain('old-day', DateTime(2026, 12, 31, 23, 59))],
            cursorBottom: 'c9',
            cursorTop: null,
          );
        },
      );

      final stepped = await service.runNextUnit(now: now, immediateOnly: true, isIdleGap: false);
      expect(stepped, isTrue);
      expect(pageNum, 8, reason: 'Unlimited mode must continue beyond 5 pages until hitting day boundary');
      expect(persistedDuringFetch, 3,
          reason: 'Each page must be flushed to sync_post_archive immediately before requesting the next page');

      final done = (await store.getTask(task.id))!;
      expect(done.status, BackfillTaskStatus.completed);
      expect(done.collectedCount, 7);
      expect((await archive.queryChunkResults(task.syntheticChunkHash)).total, 7);
    });

    test('Should stop unlimited paging on repeated cursor cycle (A -> B -> A)', () async {
      final now = DateTime(2027, 1, 5, 3, 0);
      final archive = SyncArchiveStore(Repository.writable, now: () => now);
      final store = SyncBackfillStore(Repository.writable, now: () => now);
      final task = await store.createTask(
        const SyncBackfillCreateRequest(
          targetKind: BackfillTargetKind.user,
          targetId: 'loopy',
          startDay: '2027-01-01',
          endDay: '2027-01-01',
          scheduleMode: BackfillScheduleMode.immediate,
          maxPagesPerDay: 0,
        ),
      );

      final cursorsToReturn = ['cA', 'cB', 'cA', 'cC'];
      var pageNum = 0;
      final service = SyncBackfillService(
        store: store,
        archive: archive,
        loadGroupChunks: (_) async => const [],
        pickAccount: (_) async => _account(),
        waitForSafePace: (_, _) async {},
        now: () => now,
        searchPage: (query, cursor, account) async {
          final nextCursor = cursorsToReturn[pageNum++];
          return TweetStatus(
            chains: [_chain('loop-$pageNum', DateTime(2027, 1, 1, 15, pageNum))],
            cursorBottom: nextCursor,
            cursorTop: null,
          );
        },
      );

      await service.runNextUnit(now: now, immediateOnly: true, isIdleGap: false);
      expect(pageNum, 3, reason: 'seenCursors must stop paging immediately when an earlier cursor repeats');
      final done = (await store.getTask(task.id))!;
      expect(done.status, BackfillTaskStatus.completed);
      expect(done.collectedCount, 3);
    });

    test('Should stop unlimited paging on empty page even with non-empty cursorBottom', () async {
      final now = DateTime(2027, 1, 5, 3, 0);
      final archive = SyncArchiveStore(Repository.writable, now: () => now);
      final store = SyncBackfillStore(Repository.writable, now: () => now);
      final task = await store.createTask(
        const SyncBackfillCreateRequest(
          targetKind: BackfillTargetKind.user,
          targetId: 'emptyend',
          startDay: '2027-01-01',
          endDay: '2027-01-01',
          scheduleMode: BackfillScheduleMode.immediate,
          maxPagesPerDay: 0,
        ),
      );

      var pageNum = 0;
      final service = SyncBackfillService(
        store: store,
        archive: archive,
        loadGroupChunks: (_) async => const [],
        pickAccount: (_) async => _account(),
        waitForSafePace: (_, _) async {},
        now: () => now,
        searchPage: (query, cursor, account) async {
          pageNum++;
          if (pageNum == 1) {
            return TweetStatus(
              chains: [_chain('only-one', DateTime(2027, 1, 1, 12, 0))],
              cursorBottom: 'c2',
              cursorTop: null,
            );
          }
          return TweetStatus(chains: const [], cursorBottom: 'c3', cursorTop: null);
        },
      );

      await service.runNextUnit(now: now, immediateOnly: true, isIdleGap: false);
      expect(pageNum, 2, reason: 'Empty page must terminate unlimited paging even when a cursor is returned');
      final done = (await store.getTask(task.id))!;
      expect(done.status, BackfillTaskStatus.completed);
      expect(done.collectedCount, 1);
    });
  });

  group('SyncApiRouter /v1/backfill/* & SyncClient silent merge', () {
    test('Should support full /v1/backfill/* CRUD, controls, pagination, and Bearer auth', () async {
      const token = 'bf-test-token';
      final headers = {'authorization': 'Bearer $token'};
      final archive = SyncArchiveStore(Repository.writable);
      final store = SyncBackfillStore(Repository.writable);
      final router = SyncApiRouter(
        bearerToken: token,
        archive: archive,
        backfillStore: store,
        configBackend: SqliteSyncConfigBackend(Repository.writable),
      );

      final unauth = await router.handle(const SyncHttpRequest(method: 'GET', path: '/v1/backfill/tasks'));
      expect(unauth.statusCode, HttpStatus.unauthorized);

      final createResp = await router.handle(
        SyncHttpRequest(
          method: 'POST',
          path: '/v1/backfill/tasks',
          headers: headers,
          bodyBytes: utf8.encode(
            jsonEncode({
              'target_kind': 'user',
              'target_id': '@bob',
              'start_day': '2027-01-01',
              'end_day': '2027-01-02',
              'schedule_mode': 'idle_window',
              'idle_start_hour': 23,
              'idle_end_hour': 6,
            }),
          ),
        ),
      );
      expect(createResp.statusCode, HttpStatus.created);
      final created = (jsonDecode(utf8.decode(createResp.bodyBytes)) as Map<String, dynamic>)['task']
          as Map<String, dynamic>;
      final id = created['id'] as String;

      await archive.appendChains(
        backfillTaskChunkHash(id),
        [
          _chain('r1', DateTime.utc(2027, 1, 1, 10)),
          _chain('r2', DateTime.utc(2027, 1, 2, 10)),
        ],
        isBackfill: true,
      );

      final resultsResp = await router.handle(
        SyncHttpRequest(
          method: 'GET',
          path: '/v1/backfill/tasks/$id/results',
          queryParameters: const {'limit': '1', 'offset': '0'},
          headers: headers,
        ),
      );
      expect(resultsResp.statusCode, HttpStatus.ok);
      final resultsJson = jsonDecode(utf8.decode(resultsResp.bodyBytes)) as Map<String, dynamic>;
      expect(resultsJson['total'], 2);
      expect((resultsJson['items'] as List), hasLength(1));

      final pauseResp = await router.handle(
        SyncHttpRequest(method: 'POST', path: '/v1/backfill/tasks/$id/pause', headers: headers),
      );
      expect((jsonDecode(utf8.decode(pauseResp.bodyBytes)) as Map)['task']['status'], 'paused');

      final resumeResp = await router.handle(
        SyncHttpRequest(method: 'POST', path: '/v1/backfill/tasks/$id/resume', headers: headers),
      );
      expect((jsonDecode(utf8.decode(resumeResp.bodyBytes)) as Map)['task']['status'], 'queued');

      final cancelResp = await router.handle(
        SyncHttpRequest(method: 'POST', path: '/v1/backfill/tasks/$id/cancel', headers: headers),
      );
      expect((jsonDecode(utf8.decode(cancelResp.bodyBytes)) as Map)['task']['status'], 'cancelled');

      final delResp = await router.handle(
        SyncHttpRequest(method: 'DELETE', path: '/v1/backfill/tasks/$id', headers: headers),
      );
      expect(delResp.statusCode, HttpStatus.ok);
      expect((await archive.queryChunkResults(backfillTaskChunkHash(id))).total, 0);
    });

    test('Should accept max_pages_per_day=0, default omitted to 5, and reject negative values in API', () async {
      const token = 'bf-limit-token';
      final headers = {'authorization': 'Bearer $token'};
      final archive = SyncArchiveStore(Repository.writable);
      final store = SyncBackfillStore(Repository.writable);
      final router = SyncApiRouter(
        bearerToken: token,
        archive: archive,
        backfillStore: store,
        configBackend: SqliteSyncConfigBackend(Repository.writable),
      );

      final unlimitedResp = await router.handle(
        SyncHttpRequest(
          method: 'POST',
          path: '/v1/backfill/tasks',
          headers: headers,
          bodyBytes: utf8.encode(
            jsonEncode({
              'target_kind': 'user',
              'target_id': 'alice',
              'start_day': '2027-01-01',
              'end_day': '2027-01-01',
              'max_pages_per_day': 0,
            }),
          ),
        ),
      );
      expect(unlimitedResp.statusCode, HttpStatus.created);
      final unlimitedTask =
          (jsonDecode(utf8.decode(unlimitedResp.bodyBytes)) as Map<String, dynamic>)['task'] as Map<String, dynamic>;
      expect(unlimitedTask['max_pages_per_day'], 0, reason: '0 must be preserved as unlimited');

      final defaultResp = await router.handle(
        SyncHttpRequest(
          method: 'POST',
          path: '/v1/backfill/tasks',
          headers: headers,
          bodyBytes: utf8.encode(
            jsonEncode({
              'target_kind': 'user',
              'target_id': 'bob',
              'start_day': '2027-01-01',
              'end_day': '2027-01-01',
            }),
          ),
        ),
      );
      expect(defaultResp.statusCode, HttpStatus.created);
      final defaultTask =
          (jsonDecode(utf8.decode(defaultResp.bodyBytes)) as Map<String, dynamic>)['task'] as Map<String, dynamic>;
      expect(defaultTask['max_pages_per_day'], 5, reason: 'Omitted max_pages_per_day must still default to 5');

      final negativeResp = await router.handle(
        SyncHttpRequest(
          method: 'POST',
          path: '/v1/backfill/tasks',
          headers: headers,
          bodyBytes: utf8.encode(
            jsonEncode({
              'target_kind': 'user',
              'target_id': 'carol',
              'start_day': '2027-01-01',
              'end_day': '2027-01-01',
              'max_pages_per_day': -1,
            }),
          ),
        ),
      );
      expect(negativeResp.statusCode, HttpStatus.badRequest);
      final errJson = jsonDecode(utf8.decode(negativeResp.bodyBytes)) as Map<String, dynamic>;
      expect(errJson['error'], 'invalid_backfill_task');

      expect(
        () => const SyncBackfillCreateRequest(
          targetKind: BackfillTargetKind.user,
          targetId: 'dave',
          startDay: '2027-01-01',
          endDay: '2027-01-01',
          maxPagesPerDay: -2,
        ).validate(),
        throwsA(isA<SyncBackfillValidationException>()),
      );
    });

    test('Should silently merge is_backfill posts without NewPostsPill count or unmatched synthetic warning', () async {
      final db = await Repository.writable();
      final sub = UserSubscription(
        id: '10',
        screenName: 'news',
        name: 'News',
        profileImageUrlHttps: null,
        verified: false,
        createdAt: DateTime(2026, 1, 1),
        inFeed: true,
      );
      await db.insert(tableSubscription, sub.toMap());
      await db.insert(tableSubscriptionGroup, {'id': 'g1', 'name': 'G1', 'icon': 'rss'});
      await db.insert(tableSubscriptionGroupMember, {'group_id': 'g1', 'profile_id': '10', 'kind': 'user'});
      final chunkHash = SharedSearchFeedChunk([sub], includeReplies: true, includeRetweets: true).hash;

      final feedCache = FeedCache(Repository.writable);
      await feedCache.purgeOrphans();
      final archive = SyncArchiveStore(Repository.writable);
      await archive.appendChains(
        chunkHash,
        [_chain('bf-1', DateTime.utc(2027, 1, 1, 10)), _chain('bf-2', DateTime.utc(2027, 1, 1, 11))],
        isBackfill: true,
      );
      await archive.appendChains(
        backfillTaskChunkHash('task-synth'),
        [_chain('synth-1', DateTime.utc(2027, 1, 1, 12))],
        isBackfill: true,
      );

      final router = SyncApiRouter(
        bearerToken: 'sync-bf-token',
        archive: archive,
        configBackend: SqliteSyncConfigBackend(Repository.writable),
      );
      final server = SyncHttpServer(router: router, bindAddress: InternetAddress.loopbackIPv4, port: 0);
      await server.start();
      addTearDown(server.stop);

      final client = SyncClient(
        lanUrl: 'http://127.0.0.1:${server.boundPort}',
        remoteUrl: '',
        bearerToken: 'sync-bf-token',
      );
      var persistedSeq = 0;
      final result = await client.syncAll(
        feedCache: feedCache,
        sinceSeq: 0,
        persistLastSeq: (seq) async => persistedSeq = seq,
      );

      expect(result.unmatchedChunkHashes, isEmpty,
          reason: 'Synthetic backfill:task:* hash must never trigger chunk_mismatch warning');
      expect(result.addedPosts, 2);
      expect(result.addedBackfillPosts, 2);
      expect(result.addedRegularPosts, 0);
      expect(result.isBackfillOnly, isTrue);
      expect(result.backfillPostKeys, containsAll(['bf-1', 'bf-2']));
      expect(persistedSeq, 3, reason: 'Cursor must advance cleanly past both group backfill and synthetic entries');

      // Anchor resolution must exclude backfill keys from NewPostsPill count while still counting regular new posts.
      final anchor = _chain('anchor', DateTime.utc(2027, 1, 1, 9));
      final snapshot = ScrollAnchorSnapshot.fromPosts([anchor], index: 0);
      final mixedPosts = [
        _chain('reg-new', DateTime.utc(2027, 1, 1, 13)),
        _chain('bf-1', DateTime.utc(2027, 1, 1, 10)),
        _chain('bf-2', DateTime.utc(2027, 1, 1, 11)),
        anchor,
      ];
      final resolved = resolveRefreshAnchor(
        posts: mixedPosts,
        snapshot: snapshot,
        keepScrollOnRefresh: true,
        excludedNewKeys: result.backfillPostKeys,
      );
      expect(resolved.index, 3, reason: 'Anchor must remain pinned to the user post');
      expect(resolved.newItemsAbove, 1, reason: 'Only regular new post may count toward NewPostsPill');
      expect(resolved.unseenNewIds, {'reg-new'});
    });
  });
}
