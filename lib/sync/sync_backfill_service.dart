import 'package:logging/logging.dart';
import 'package:quax/catcher/exceptions.dart';
import 'package:quax/client/client.dart';
import 'package:quax/client/headers.dart';
import 'package:quax/client/regulated_fetch.dart';
import 'package:quax/client/request_regulator.dart';
import 'package:quax/client/x_client_transaction_id/client_transaction_id_exception.dart';
import 'package:quax/constants.dart';
import 'package:quax/database/entities.dart';
import 'package:quax/database/repository.dart';
import 'package:quax/group/feed_cache.dart';
import 'package:quax/group/feed_chunk.dart';
import 'package:quax/group/feed_source.dart';
import 'package:quax/group/search_query.dart';
import 'package:quax/sync/sync_archive_store.dart';
import 'package:quax/sync/sync_backfill_store.dart';
import 'package:quax/sync/sync_collector_service.dart';
import 'package:quax/tweet/date_filter.dart';

/// One day-bounded search query paired with its destination archive `chunk_hash`.
class BackfillSearchUnit {
  final String query;
  final String archiveChunkHash;
  final bool mergesIntoFeedCache;

  const BackfillSearchUnit({
    required this.query,
    required this.archiveChunkHash,
    required this.mergesIntoFeedCache,
  });
}

/// Builds day-scoped search units (`since:(D-1) until:(D+1)`) for [task] on local calendar [day].
///
/// For `group` and `all_groups`, each searchable chunk is repacked with the 476-char budget
/// ([maxQueryLengthForDaySearch]) while preserving its REAL `chunk_hash` so results merge cleanly
/// into the corresponding group timeline. `CommunityFeedChunk`s are skipped because X Search cannot
/// date-filter them. For `user` and `list`, results are written under `backfill:task:<taskId>`.
List<BackfillSearchUnit> buildBackfillUnitsForDay({
  required SyncBackfillTask task,
  required DateTime day,
  List<FeedChunk> groupChunks = const [],
}) {
  switch (task.targetKind) {
    case BackfillTargetKind.user:
      final source = ProfileDaySearchSource(title: task.targetLabel, screenName: task.targetId);
      final built = source.buildQueriesForDay(day);
      return [
        for (final query in built.queries)
          BackfillSearchUnit(
            query: query,
            archiveChunkHash: backfillTaskChunkHash(task.id),
            mergesIntoFeedCache: false,
          ),
      ];
    case BackfillTargetKind.list:
      final source = ListDaySearchSource(title: task.targetLabel, listId: task.targetId);
      final built = source.buildQueriesForDay(day);
      return [
        for (final query in built.queries)
          BackfillSearchUnit(
            query: query,
            archiveChunkHash: backfillTaskChunkHash(task.id),
            mergesIntoFeedCache: false,
          ),
      ];
    case BackfillTargetKind.allGroups:
    case BackfillTargetKind.group:
      final units = <BackfillSearchUnit>[];
      final seenHashes = <String>{};
      for (final chunk in groupChunks) {
        if (!seenHashes.add(chunk.hash)) continue;
        switch (chunk) {
          case CommunityFeedChunk():
            continue;
          case ListFeedChunk():
            final base = buildListSearchQuery(
              chunk.list.id,
              includeReplies: chunk.includeReplies,
              includeRetweets: chunk.includeRetweets,
            );
            units.add(
              BackfillSearchUnit(
                query: appendDayOperators(base, day),
                archiveChunkHash: chunk.hash,
                mergesIntoFeedCache: true,
              ),
            );
          case SharedSearchFeedChunk():
            final cleanedSubs = <SearchableSubscription>[];
            for (final sub in chunk.subscriptions) {
              if (sub is SearchSubscription) {
                final cleaned = stripDateOperators(sub.id);
                if (cleaned.query.isNotEmpty) {
                  cleanedSubs.add(SearchSubscription(id: cleaned.query, createdAt: sub.createdAt));
                }
              } else {
                cleanedSubs.add(sub);
              }
            }
            if (cleanedSubs.isEmpty) continue;
            final packed = packFeedChunks(
              cleanedSubs,
              includeReplies: chunk.includeReplies,
              includeRetweets: chunk.includeRetweets,
              maxLength: maxQueryLengthForDaySearch,
            );
            for (final group in packed) {
              final base = buildFeedSearchQuery(
                group,
                includeReplies: chunk.includeReplies,
                includeRetweets: chunk.includeRetweets,
              );
              units.add(
                BackfillSearchUnit(
                  query: appendDayOperators(base, day),
                  archiveChunkHash: chunk.hash,
                  mergesIntoFeedCache: true,
                ),
              );
            }
        }
      }
      return units;
  }
}

/// Strictly server-side daily-sliced backfill scheduler that shares the collector's serial lock,
/// [RequestRegulator], [AccountEndpointStatus], and circuit breaker.
class SyncBackfillService {
  static final _log = Logger('SyncBackfillService');

  final SyncBackfillStore store;
  final SyncArchiveStore archive;
  final FeedCache? feedCache;
  final Future<List<FeedChunk>> Function(String? groupId) loadGroupChunks;
  final Future<TweetStatus> Function(String query, String? cursor, Account account) searchPage;
  final Future<Account?> Function(String endpoint) pickAccount;
  final Future<void> Function(Account account, String endpoint) waitForSafePace;
  final void Function()? invalidateTransactionId;
  final void Function(String alertCode, String message, String health)? onCircuitBreaker;
  final void Function(Duration wait, String message)? onRateLimited;
  final bool Function()? isBlocked;
  final DateTime Function() _now;
  final void Function(SyncBackfillTask task)? onTaskUpdated;

  SyncBackfillService({
    required this.store,
    required this.archive,
    this.feedCache,
    required this.loadGroupChunks,
    required this.searchPage,
    required this.pickAccount,
    required this.waitForSafePace,
    this.invalidateTransactionId,
    this.onCircuitBreaker,
    this.onRateLimited,
    this.isBlocked,
    DateTime Function()? now,
    this.onTaskUpdated,
  }) : _now = now ?? DateTime.now;

  /// Constructs a live backfill service sharing [collector]'s pacing, account selector, and circuit breaker.
  factory SyncBackfillService.live({
    required SyncBackfillStore store,
    required SyncArchiveStore archive,
    required SyncCollectorService collector,
    FeedCache? feedCache,
    void Function(SyncBackfillTask task)? onTaskUpdated,
  }) {
    final fetch = RegulatedFetch.instance;
    return SyncBackfillService(
      store: store,
      archive: archive,
      feedCache: feedCache,
      loadGroupChunks: (groupId) async {
        final byFeed = await readFeedChunks(await Repository.readOnly());
        if (groupId != null && groupId.isNotEmpty) {
          return byFeed[groupId] ?? const [];
        }
        final unique = <String, FeedChunk>{
          for (final chunk in byFeed.values.expand((list) => list)) chunk.hash: chunk,
        };
        return unique.values.toList();
      },
      searchPage: (query, cursor, account) => Twitter.searchTweets(
        query,
        cursor: cursor,
        product: 'Latest',
        send: (uri) => fetch.sendAs(account, uri, RequestOrigin.background).then(checkStatusCode),
      ),
      pickAccount: collector.pickAccountForEndpoint,
      waitForSafePace: collector.waitForSafePace,
      invalidateTransactionId: TwitterHeaders.invalidateClientTransaction,
      onCircuitBreaker: collector.tripCircuitBreaker,
      onRateLimited: collector.enterRateLimit,
      isBlocked: () => collector.isCollectionBlocked,
      now: fetch.now,
      onTaskUpdated: onTaskUpdated,
    );
  }

  /// Estimates the initial number of `(day, chunk)` units for a create request.
  Future<int> estimateTotalUnits(SyncBackfillCreateRequest request) async {
    final days = enumerateBackfillDays(request.startDay, request.endDay);
    if (days.isEmpty) return 0;
    if (request.targetKind.usesSyntheticArchive) {
      return days.length;
    }
    final groupId = request.targetKind == BackfillTargetKind.group ? request.targetId : null;
    final chunks = await loadGroupChunks(groupId);
    final dummyTask = SyncBackfillTask(
      id: '_estimate_',
      targetKind: request.targetKind,
      targetId: request.targetId,
      targetLabel: request.targetLabel,
      startDay: request.startDay,
      endDay: request.endDay,
      createdAt: _now(),
      updatedAt: _now(),
    );
    final perDay = buildBackfillUnitsForDay(task: dummyTask, day: days.first, groupChunks: chunks).length;
    return days.length * perDay;
  }

  /// Selects the highest-priority eligible runnable task according to scheduling rules.
  Future<SyncBackfillTask?> pickNextEligibleTask({
    required DateTime now,
    required bool immediateOnly,
    required bool isIdleGap,
  }) async {
    final runnable = await store.listRunnableTasks();
    if (runnable.isEmpty) return null;

    bool eligible(SyncBackfillTask task) => switch (task.scheduleMode) {
      BackfillScheduleMode.immediate => true,
      BackfillScheduleMode.idleGap => !immediateOnly && isIdleGap,
      BackfillScheduleMode.idleWindow => !immediateOnly && isIdleGap && task.isIdleWindowActive(now),
    };

    final candidates = runnable.where(eligible).toList();
    if (candidates.isEmpty) return null;

    int priorityOf(BackfillScheduleMode mode) => switch (mode) {
      BackfillScheduleMode.immediate => 0,
      BackfillScheduleMode.idleWindow => 1,
      BackfillScheduleMode.idleGap => 2,
    };

    candidates.sort((a, b) {
      final byPrio = priorityOf(a.scheduleMode).compareTo(priorityOf(b.scheduleMode));
      if (byPrio != 0) return byPrio;
      final byRunning = (a.status == BackfillTaskStatus.running ? 0 : 1)
          .compareTo(b.status == BackfillTaskStatus.running ? 0 : 1);
      if (byRunning != 0) return byRunning;
      return a.createdAt.compareTo(b.createdAt);
    });
    return candidates.first;
  }

  /// Runs a single `(day, chunk)` backfill unit for the highest-priority eligible task.
  /// Returns `true` if a task was picked and stepped, or `false` if nothing was eligible or collector is blocked.
  Future<bool> runNextUnit({
    required DateTime now,
    required bool immediateOnly,
    required bool isIdleGap,
    DateTime? yieldAt,
  }) async {
    if (isBlocked?.call() == true) return false;
    if (!immediateOnly && yieldAt != null && !now.isBefore(yieldAt)) return false;

    final task = await pickNextEligibleTask(
      now: now,
      immediateOnly: immediateOnly,
      isIdleGap: isIdleGap,
    );
    if (task == null) return false;

    final days = enumerateBackfillDays(task.startDay, task.endDay);
    if (days.isEmpty) {
      final failed = await store.markFailed(task.id, 'Invalid date range');
      if (failed != null) onTaskUpdated?.call(failed);
      return true;
    }

    var dayIndex = 0;
    if (task.currentDay != null && task.currentDay!.isNotEmpty) {
      final idx = days.indexWhere((d) => formatLocalDay(d) == task.currentDay);
      if (idx >= 0) dayIndex = idx;
    }
    final targetDay = days[dayIndex];

    final groupId = task.targetKind == BackfillTargetKind.group ? task.targetId : null;
    final groupChunks = task.targetKind.mergesIntoGroupTimeline
        ? await loadGroupChunks(groupId)
        : const <FeedChunk>[];
    final units = buildBackfillUnitsForDay(task: task, day: targetDay, groupChunks: groupChunks);
    if (units.isEmpty) {
      final failed = await store.markFailed(task.id, 'No searchable chunks for target');
      if (failed != null) onTaskUpdated?.call(failed);
      return true;
    }

    final totalUnits = days.length * units.length;
    var chunkIndex = task.currentChunkIndex;
    if (chunkIndex >= units.length) chunkIndex = 0;
    final unit = units[chunkIndex];

    final runningTask = await store.markRunning(task.id, totalUnits: totalUnits);
    if (runningTask == null) return true;
    onTaskUpdated?.call(runningTask);

    final account = await pickAccount(searchTimelinePath);
    if (account == null) {
      onCircuitBreaker?.call(
        'no_account',
        'No X account available for backfill',
        'no_account',
      );
      final paused = await store.recordError(
        task.id,
        'No X account available',
        nextStatus: BackfillTaskStatus.paused,
      );
      if (paused != null) onTaskUpdated?.call(paused);
      return true;
    }

    String? cursor;
    final seenCursors = <String>{};
    final unlimitedPages = task.isUnlimitedPagesPerDay;
    var pagesFetched = 0;
    var insertedCount = 0;
    var yieldedEarly = false;

    try {
      while (unlimitedPages || pagesFetched < task.maxPagesPerDay) {
        if (pagesFetched > 0) {
          final latest = await store.getTask(task.id);
          if (latest == null || !latest.status.isRunnable) {
            return true;
          }
          if (isBlocked?.call() == true) {
            yieldedEarly = true;
            break;
          }
          if (task.scheduleMode != BackfillScheduleMode.immediate) {
            final currentNow = _now();
            if (yieldAt != null && !currentNow.isBefore(yieldAt)) {
              yieldedEarly = true;
              break;
            }
            if (task.scheduleMode == BackfillScheduleMode.idleWindow && !task.isIdleWindowActive(currentNow)) {
              yieldedEarly = true;
              break;
            }
          }
        }

        await waitForSafePace(account, searchTimelinePath);
        final page = await _searchWithSignerRetry(unit.query, cursor, account);
        pagesFetched++;

        final trimmed = filterChainsForLocalDay(page.chains, targetDay);
        if (trimmed.isNotEmpty) {
          final added = await archive.appendChains(
            unit.archiveChunkHash,
            trimmed,
            collectedAt: _now(),
            isBackfill: true,
          );
          insertedCount += added;
          if (unit.mergesIntoFeedCache && feedCache != null) {
            await feedCache!.mergeSyncedChains(unit.archiveChunkHash, trimmed);
          }
        }

        final bottom = page.cursorBottom;
        final hasRepeatedCursor = bottom != null && bottom.isNotEmpty && !seenCursors.add(bottom);
        final exhausted = page.chains.isEmpty || bottom == null || bottom.isEmpty || hasRepeatedCursor;
        final earlyStopped = shouldStopDaySearchPaging(page.chains, targetDay);
        cursor = bottom;
        if (exhausted || earlyStopped) break;
      }

      if (yieldedEarly) {
        final partial = await store.saveCheckpoint(
          id: task.id,
          totalUnits: totalUnits,
          completedUnits: task.completedUnits,
          currentDay: formatLocalDay(targetDay),
          currentChunkIndex: chunkIndex,
          collectedCountDelta: insertedCount,
          nextStatus: BackfillTaskStatus.queued,
        );
        if (partial != null) onTaskUpdated?.call(partial);
        return true;
      }

      final nextCompleted = (task.completedUnits + 1).clamp(0, totalUnits);
      int nextDayIndex = dayIndex;
      int nextChunkIndex = chunkIndex + 1;
      if (nextChunkIndex >= units.length) {
        nextDayIndex++;
        nextChunkIndex = 0;
      }
      final finishedAll = nextDayIndex >= days.length;
      final saved = await store.saveCheckpoint(
        id: task.id,
        totalUnits: totalUnits,
        completedUnits: finishedAll ? totalUnits : nextCompleted,
        currentDay: finishedAll ? formatLocalDay(days.last) : formatLocalDay(days[nextDayIndex]),
        currentChunkIndex: finishedAll ? 0 : nextChunkIndex,
        collectedCountDelta: insertedCount,
        nextStatus: finishedAll ? BackfillTaskStatus.completed : BackfillTaskStatus.queued,
        clearError: true,
      );
      if (saved != null) onTaskUpdated?.call(saved);
    } on RateLimitedException catch (error) {
      final wait = error.availableAt != null && error.availableAt!.isAfter(_now())
          ? error.availableAt!.difference(_now())
          : rateLimitFallback;
      final msg = error.toString();
      onRateLimited?.call(wait, msg);
      await store.saveCheckpoint(
        id: task.id,
        totalUnits: totalUnits,
        completedUnits: task.completedUnits,
        currentDay: formatLocalDay(targetDay),
        currentChunkIndex: chunkIndex,
        collectedCountDelta: insertedCount,
        nextStatus: BackfillTaskStatus.queued,
        lastError: msg,
      );
    } on SessionRejectedException catch (error) {
      final msg = error.toString();
      onCircuitBreaker?.call('session_expired', msg, 'session_expired');
      await _recordFailureWithPartial(
        task,
        totalUnits: totalUnits,
        targetDay: targetDay,
        chunkIndex: chunkIndex,
        insertedCount: insertedCount,
        nextStatus: BackfillTaskStatus.paused,
        error: msg,
      );
    } on AccountSuspendedException catch (error) {
      final msg = error.toString();
      onCircuitBreaker?.call('account_suspended', msg, 'account_suspended');
      await _recordFailureWithPartial(
        task,
        totalUnits: totalUnits,
        targetDay: targetDay,
        chunkIndex: chunkIndex,
        insertedCount: insertedCount,
        nextStatus: BackfillTaskStatus.paused,
        error: msg,
      );
    } on AccountGoneException catch (error) {
      final msg = error.toString();
      onCircuitBreaker?.call('no_account', msg, 'no_account');
      await _recordFailureWithPartial(
        task,
        totalUnits: totalUnits,
        targetDay: targetDay,
        chunkIndex: chunkIndex,
        insertedCount: insertedCount,
        nextStatus: BackfillTaskStatus.paused,
        error: msg,
      );
    } catch (error) {
      final msg = error.toString();
      if (_isHttp429(error)) {
        onRateLimited?.call(rateLimitFallback, msg);
        await _recordFailureWithPartial(
          task,
          totalUnits: totalUnits,
          targetDay: targetDay,
          chunkIndex: chunkIndex,
          insertedCount: insertedCount,
          nextStatus: BackfillTaskStatus.queued,
          error: msg,
        );
      } else if (_isHttp401(error)) {
        onCircuitBreaker?.call('session_expired', msg, 'session_expired');
        await _recordFailureWithPartial(
          task,
          totalUnits: totalUnits,
          targetDay: targetDay,
          chunkIndex: chunkIndex,
          insertedCount: insertedCount,
          nextStatus: BackfillTaskStatus.paused,
          error: msg,
        );
      } else {
        _log.warning('Backfill task ${task.id} failed on ${formatLocalDay(targetDay)}#$chunkIndex', error);
        await _recordFailureWithPartial(
          task,
          totalUnits: totalUnits,
          targetDay: targetDay,
          chunkIndex: chunkIndex,
          insertedCount: insertedCount,
          nextStatus: BackfillTaskStatus.failed,
          error: msg,
        );
      }
    }

    return true;
  }

  Future<void> _recordFailureWithPartial(
    SyncBackfillTask task, {
    required int totalUnits,
    required DateTime targetDay,
    required int chunkIndex,
    required int insertedCount,
    required BackfillTaskStatus nextStatus,
    required String error,
  }) async {
    final saved = await store.saveCheckpoint(
      id: task.id,
      totalUnits: totalUnits,
      completedUnits: task.completedUnits,
      currentDay: formatLocalDay(targetDay),
      currentChunkIndex: chunkIndex,
      collectedCountDelta: insertedCount,
      nextStatus: nextStatus,
      lastError: error,
    );
    if (saved != null) onTaskUpdated?.call(saved);
  }

  Future<TweetStatus> _searchWithSignerRetry(String query, String? cursor, Account account) async {
    try {
      return await searchPage(query, cursor, account);
    } on ClientTransactionIdException {
      _log.warning('ClientTransactionIdException during backfill; invalidating signer and retrying once');
      invalidateTransactionId?.call();
      return await searchPage(query, cursor, account);
    }
  }
}

bool _isHttp429(Object error) => error is HttpException && error.statusCode == 429;

bool _isHttp401(Object error) => error is HttpException && error.statusCode == 401;
