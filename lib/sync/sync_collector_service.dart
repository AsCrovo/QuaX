import 'dart:async';
import 'dart:math';

import 'package:logging/logging.dart';
import 'package:quax/catcher/exceptions.dart';
import 'package:quax/client/account_endpoint_status.dart';
import 'package:quax/client/account_selector.dart';
import 'package:quax/client/accounts.dart';
import 'package:quax/client/client.dart';
import 'package:quax/client/headers.dart';
import 'package:quax/client/regulated_fetch.dart';
import 'package:quax/client/request_regulator.dart';
import 'package:quax/client/x_client_transaction_id/client_transaction_id_exception.dart';
import 'package:quax/constants.dart';
import 'package:quax/database/entities.dart';
import 'package:quax/database/repository.dart';
import 'package:quax/group/feed_chunk.dart';
import 'package:quax/group/feed_chunk_page.dart';
import 'package:quax/group/feed_source.dart';
import 'package:quax/group/refresh/background_refresh_pacer.dart';
import 'package:quax/sync/sync_archive_store.dart';
import 'package:quax/sync/sync_models.dart';
import 'package:quax/utils/iterables.dart';

/// Outcome of collecting one chunk during a round.
class SyncChunkCollectResult {
  final String chunkHash;
  final int insertedCount;
  final int pagesFetched;
  final bool hasGap;
  final String? error;

  const SyncChunkCollectResult({
    required this.chunkHash,
    required this.insertedCount,
    required this.pagesFetched,
    required this.hasGap,
    this.error,
  });
}

/// Strictly serial, foreground-independent collector service that polls all group chunks at a safe pace,
/// performs bounded watermark backfill on gaps, and circuit-breaks immediately on auth/suspension errors.
class SyncCollectorService {
  static final _log = Logger('SyncCollectorService');
  static const Duration _cleanupInterval = Duration(hours: 24);

  final SyncArchiveStore archive;
  final Future<List<FeedChunk>> Function() loadChunks;
  final Future<List<Account>> Function() accounts;
  final Future<TweetStatus> Function(FeedChunk chunk, String? cursor, Account account) fetchPage;
  final AccountEndpointStatus endpointStatus;
  final RequestRegulator regulator;
  final void Function()? invalidateTransactionId;
  final Future<void> Function(Duration duration) _sleep;
  final DateTime Function() _now;
  final Random _random;
  final SyncRetentionPolicy retentionPolicy;
  final void Function(SyncCollectorStatus status)? onStatusChanged;
  Future<bool> Function({
    required DateTime now,
    required bool immediateOnly,
    required bool isIdleGap,
    DateTime? yieldAt,
  })? backfillStep;

  SyncCollectorConfig _config;
  SyncCollectorStatus _status = const SyncCollectorStatus();
  bool _running = false;
  bool _stopRequested = false;
  bool _roundActive = false;
  DateTime? _lastRequestAt;
  DateTime? _lastCleanupAt;
  Future<void>? _loopFuture;
  Completer<void>? _sleepWake;

  SyncCollectorService({
    required this.archive,
    required this.loadChunks,
    required this.accounts,
    required this.fetchPage,
    AccountEndpointStatus? endpointStatus,
    RequestRegulator? regulator,
    this.invalidateTransactionId,
    Future<void> Function(Duration duration)? sleep,
    DateTime Function()? now,
    Random? random,
    SyncCollectorConfig? config,
    this.retentionPolicy = const SyncRetentionPolicy(),
    this.onStatusChanged,
    this.backfillStep,
  }) : endpointStatus = endpointStatus ?? AccountEndpointStatus(),
       regulator = regulator ?? RequestRegulator(Random()),
       _sleep = sleep ?? Future<void>.delayed,
       _now = now ?? DateTime.now,
       _random = random ?? Random(),
       _config = config ?? SyncCollectorConfig();

  /// Constructs a live collector wired to the app SQLite repository, secure accounts, and [RegulatedFetch].
  factory SyncCollectorService.live({
    required SyncArchiveStore archive,
    SyncCollectorConfig? config,
    SyncRetentionPolicy retentionPolicy = const SyncRetentionPolicy(),
    void Function(SyncCollectorStatus status)? onStatusChanged,
  }) {
    final fetch = RegulatedFetch.instance;
    return SyncCollectorService(
      archive: archive,
      loadChunks: () async {
        final byFeed = await readFeedChunks(await Repository.readOnly());
        final unique = <String, FeedChunk>{
          for (final chunk in byFeed.values.expand((list) => list)) chunk.hash: chunk,
        };
        return unique.values.toList();
      },
      accounts: getAccounts,
      fetchPage: (chunk, cursor, account) => fetchChunkPage(
        chunk,
        cursor,
        send: (uri) => fetch.sendAs(account, uri, RequestOrigin.background).then(checkStatusCode),
      ),
      endpointStatus: fetch.status,
      regulator: fetch.regulator,
      invalidateTransactionId: TwitterHeaders.invalidateClientTransaction,
      now: fetch.now,
      config: config,
      retentionPolicy: retentionPolicy,
      onStatusChanged: onStatusChanged,
    );
  }

  SyncCollectorConfig get config => _config;

  SyncCollectorStatus get status => _status;

  bool get isRunning => _running;

  bool get isCollectionBlocked =>
      _status.phase == SyncCollectorPhase.circuitBroken || _status.phase == SyncCollectorPhase.rateLimited;

  /// Interrupts any idle sleep so newly queued or resumed backfill tasks run without waiting.
  void wakeNow() {
    final wake = _sleepWake;
    if (wake != null && !wake.isCompleted) {
      wake.complete();
    }
  }

  /// Exposes the shared account selector for strictly serial backfill execution.
  Future<Account?> pickAccountForEndpoint(String endpoint) => _pickAccount(endpoint);

  /// Exposes the shared pacing gate ([RequestRegulator] + `minRequestInterval` + jitter) for backfill.
  Future<void> waitForSafePace(Account account, String endpoint) async {
    await _waitForSafePace(account, endpoint);
    _lastRequestAt = _now();
  }

  /// Trips the shared collector circuit breaker (e.g. on 401/suspension during backfill).
  void tripCircuitBreaker(String alertCode, String message, String accountHealth) =>
      _tripCircuitBreaker(alertCode, message, accountHealth);

  /// Transitions the shared collector into `rateLimited` cooldown (e.g. on 429 during backfill).
  void enterRateLimit(Duration wait, String message) {
    _emit(
      _status.copyWith(
        phase: SyncCollectorPhase.rateLimited,
        nextPollAt: _now().add(wait),
        lastError: message,
        accountHealth: 'rate_limited',
      ),
    );
  }

  void updateConfig(SyncCollectorConfig next) {
    _config = next;
  }

  /// Clears a tripped circuit breaker so collection can resume after re-login or adding an account.
  void resetCircuitBreaker() {
    if (_status.phase == SyncCollectorPhase.circuitBroken) {
      _emit(
        _status.copyWith(
          phase: _running ? SyncCollectorPhase.sleeping : SyncCollectorPhase.idle,
          clearAlert: true,
          clearError: true,
          accountHealth: 'ok',
        ),
      );
    }
  }

  /// Starts the continuous serial collector loop. Safe to call when already running.
  Future<void> start() async {
    if (_running) return;
    _running = true;
    _stopRequested = false;
    _emit(_status.copyWith(enabled: true, phase: SyncCollectorPhase.running));
    _loopFuture = _runLoop();
  }

  /// Requests graceful stop and awaits completion of the current step.
  Future<void> stop() async {
    _stopRequested = true;
    _running = false;
    wakeNow();
    _emit(_status.copyWith(enabled: false, phase: SyncCollectorPhase.stopped, clearNextPollAt: true));
    await _loopFuture;
    _loopFuture = null;
  }

  /// Runs a single full serial pass over all chunks. Returns immediately if another round is active.
  Future<List<SyncChunkCollectResult>> runSingleRound() async {
    if (_roundActive) return const [];
    if (_status.phase == SyncCollectorPhase.circuitBroken) return const [];
    _roundActive = true;
    final results = <SyncChunkCollectResult>[];
    try {
      await _maybeCleanup();
      final now = _now();
      if (_config.isQuietHour(now) && _config.quietMode == SyncQuietMode.pause) {
        final wait = _config.durationUntilQuietEnd(now);
        _emit(
          _status.copyWith(
            phase: SyncCollectorPhase.pausedQuietHours,
            nextPollAt: now.add(wait),
          ),
        );
        return results;
      }

      final chunks = await loadChunks();
      final states = {for (final state in await archive.getAllChunkStates()) state.chunkHash: state};
      final ordered = _orderChunks(chunks, states);
      _emit(
        _status.copyWith(
          phase: SyncCollectorPhase.running,
          totalChunks: ordered.length,
          completedChunksInRound: 0,
          clearNextPollAt: true,
        ),
      );

      for (var i = 0; i < ordered.length; i++) {
        if (_stopRequested && !_running && _loopFuture != null) break;
        if (_status.phase == SyncCollectorPhase.circuitBroken) break;

        final chunk = ordered[i];
        final result = await _collectChunk(chunk, states[chunk.hash]);
        results.add(result);
        await _refreshStats(completedInRound: i + 1, totalChunks: ordered.length);

        if (_status.phase == SyncCollectorPhase.circuitBroken ||
            _status.phase == SyncCollectorPhase.rateLimited) {
          break;
        }

        // Between normal chunk fetches, honor any `immediate` backfill tasks under the same serial lock.
        await _drainImmediateBackfill();
        if (_status.phase == SyncCollectorPhase.circuitBroken ||
            _status.phase == SyncCollectorPhase.rateLimited) {
          break;
        }
      }

      if (_status.phase == SyncCollectorPhase.running) {
        final wait = _nextRoundWait(_now());
        _emit(
          _status.copyWith(
            phase: _running ? SyncCollectorPhase.sleeping : SyncCollectorPhase.idle,
            lastPollAt: _now(),
            nextPollAt: _now().add(wait),
          ),
        );
      }
      return results;
    } finally {
      _roundActive = false;
    }
  }

  Future<void> _runLoop() async {
    while (_running && !_stopRequested) {
      await runSingleRound();
      if (!_running || _stopRequested) break;
      if (_status.phase == SyncCollectorPhase.circuitBroken) {
        _running = false;
        break;
      }
      final nextAt = _status.nextPollAt ?? _now().add(_nextRoundWait(_now()));
      final step = backfillStep;
      if (step == null) {
        final wait = nextAt.difference(_now());
        if (wait > Duration.zero) {
          await _sleepInterruptible(wait);
        }
        continue;
      }

      // During the inter-round idle gap, interleave eligible backfill units and yield promptly when nextAt arrives.
      // Stay in this gap loop on wakeNow() so newly created/resumed backfill tasks start immediately without
      // triggering an early normal collection round.
      while (_running && !_stopRequested && _now().isBefore(nextAt)) {
        if (!isCollectionBlocked) {
          var ranAny = false;
          while (_running && !_stopRequested && !isCollectionBlocked) {
            final currentNow = _now();
            if (!currentNow.isBefore(nextAt)) break;
            _roundActive = true;
            bool didWork;
            try {
              didWork = await step(
                now: currentNow,
                immediateOnly: false,
                isIdleGap: true,
                yieldAt: nextAt,
              );
            } finally {
              _roundActive = false;
            }
            if (_status.phase == SyncCollectorPhase.circuitBroken) {
              _running = false;
              break;
            }
            if (!didWork) break;
            ranAny = true;
          }
          if (ranAny && _now().isBefore(nextAt)) continue;
        }

        if (!_running || _stopRequested || _status.phase == SyncCollectorPhase.circuitBroken) {
          break;
        }
        final effectiveNextAt =
            _status.phase == SyncCollectorPhase.rateLimited && _status.nextPollAt != null
                ? _status.nextPollAt!
                : nextAt;
        final remaining = effectiveNextAt.difference(_now());
        if (remaining <= Duration.zero) break;
        final slice = remaining > const Duration(seconds: 30) ? const Duration(seconds: 30) : remaining;
        await _sleepInterruptible(slice);
      }
    }
  }

  Future<void> _drainImmediateBackfill() async {
    final step = backfillStep;
    if (step == null) return;
    while (!isCollectionBlocked && !(_stopRequested && !_running && _loopFuture != null)) {
      final didWork = await step(
        now: _now(),
        immediateOnly: true,
        isIdleGap: false,
      );
      if (!didWork) break;
    }
  }

  Future<void> _sleepInterruptible(Duration wait) async {
    final wake = Completer<void>();
    _sleepWake = wake;
    try {
      await Future.any([
        _sleep(wait),
        wake.future,
      ]);
    } finally {
      if (identical(_sleepWake, wake)) _sleepWake = null;
    }
  }

  Future<SyncChunkCollectResult> _collectChunk(FeedChunk chunk, SyncChunkState? previous) async {
    final account = await _pickAccount(endpointOf(chunk));
    if (account == null) {
      final allAccounts = await accounts();
      if (allAccounts.isEmpty) {
        _tripCircuitBreaker('no_account', 'No X account logged in on collector device', 'no_account');
      } else {
        final resetAt = endpointStatus.earliestReset(
          allAccounts.map((a) => AccountEndpoint(account: accountKey(a), endpoint: endpointOf(chunk))),
          _now(),
        );
        final wait = resetAt != null && resetAt.isAfter(_now())
            ? resetAt.difference(_now())
            : rateLimitFallback;
        _emit(
          _status.copyWith(
            phase: SyncCollectorPhase.rateLimited,
            nextPollAt: _now().add(wait),
            lastError: 'All accounts rate-limited on ${endpointOf(chunk)}',
            accountHealth: 'rate_limited',
          ),
        );
      }
      return SyncChunkCollectResult(
        chunkHash: chunk.hash,
        insertedCount: 0,
        pagesFetched: 0,
        hasGap: previous?.hasGap ?? false,
        error: _status.lastError,
      );
    }

    var inserted = 0;
    var pagesFetched = 0;
    var hasGap = false;
    String? cursor;
    String? newestSeenOnPage1;
    final previousWatermark = previous?.newestPostId;
    var overlapped = previousWatermark == null;
    String? lastError;

    try {
      final maxPages = previousWatermark == null ? 1 : 1 + _config.maxBackfillPages;
      while (pagesFetched < maxPages) {
        if (pagesFetched > 0 && _stopRequested && _loopFuture != null) break;
        await _waitForSafePace(account, endpointOf(chunk));
        final page = await _fetchWithSignerRetry(chunk, cursor, account);
        pagesFetched++;
        _lastRequestAt = _now();

        if (page.chains.isNotEmpty) {
          inserted += await archive.appendChains(chunk.hash, page.chains, collectedAt: _now());
          if (pagesFetched == 1) {
            newestSeenOnPage1 = newestPage1WatermarkOf(page.chains);
          }
          if (!overlapped && previousWatermark != null) {
            overlapped = syncPageContainsPost(page.chains, previousWatermark);
          }
        } else if (pagesFetched == 1) {
          overlapped = true;
        }

        cursor = page.cursorBottom;
        if (overlapped || cursor == null || cursor.isEmpty) {
          break;
        }
      }

      if (!overlapped && cursor != null && cursor.isNotEmpty) {
        hasGap = true;
      }

      final now = _now();
      await archive.updateChunkState(
        chunkHash: chunk.hash,
        lastPolledAt: now,
        lastAttemptedAt: now,
        newestPostId: newestSeenOnPage1 ?? previousWatermark,
        clearError: true,
        hasGap: hasGap,
      );
      _emit(_status.copyWith(clearError: true, accountHealth: 'ok'));
    } on RateLimitedException catch (error) {
      final wait = error.availableAt != null && error.availableAt!.isAfter(_now())
          ? error.availableAt!.difference(_now())
          : rateLimitFallback;
      lastError = error.toString();
      await archive.updateChunkState(
        chunkHash: chunk.hash,
        lastAttemptedAt: _now(),
        lastError: lastError,
      );
      _emit(
        _status.copyWith(
          phase: SyncCollectorPhase.rateLimited,
          nextPollAt: _now().add(wait),
          lastError: lastError,
          accountHealth: 'rate_limited',
        ),
      );
    } on SessionRejectedException catch (error) {
      lastError = error.toString();
      await archive.updateChunkState(
        chunkHash: chunk.hash,
        lastAttemptedAt: _now(),
        lastError: lastError,
      );
      _tripCircuitBreaker('session_expired', lastError, 'session_expired');
    } on AccountSuspendedException catch (error) {
      lastError = error.toString();
      await archive.updateChunkState(
        chunkHash: chunk.hash,
        lastAttemptedAt: _now(),
        lastError: lastError,
      );
      _tripCircuitBreaker('account_suspended', lastError, 'account_suspended');
    } on AccountGoneException catch (error) {
      lastError = error.toString();
      _tripCircuitBreaker('no_account', lastError, 'no_account');
    } catch (error) {
      if (_isHttp429(error)) {
        lastError = error.toString();
        await archive.updateChunkState(
          chunkHash: chunk.hash,
          lastAttemptedAt: _now(),
          lastError: lastError,
        );
        _emit(
          _status.copyWith(
            phase: SyncCollectorPhase.rateLimited,
            nextPollAt: _now().add(rateLimitFallback),
            lastError: lastError,
            accountHealth: 'rate_limited',
          ),
        );
      } else if (_isHttp401(error)) {
        lastError = error.toString();
        await archive.updateChunkState(
          chunkHash: chunk.hash,
          lastAttemptedAt: _now(),
          lastError: lastError,
        );
        _tripCircuitBreaker('session_expired', lastError, 'session_expired');
      } else {
        lastError = error.toString();
        _log.warning('Failed collecting chunk ${chunk.hash}', error);
        hasGap = pagesFetched > 0 && !overlapped ? true : (previous?.hasGap ?? false);
        await archive.updateChunkState(
          chunkHash: chunk.hash,
          lastAttemptedAt: _now(),
          lastError: lastError,
          hasGap: hasGap,
        );
        _emit(_status.copyWith(lastError: lastError));
      }
    }

    return SyncChunkCollectResult(
      chunkHash: chunk.hash,
      insertedCount: inserted,
      pagesFetched: pagesFetched,
      hasGap: hasGap,
      error: lastError,
    );
  }

  Future<TweetStatus> _fetchWithSignerRetry(FeedChunk chunk, String? cursor, Account account) async {
    try {
      return await fetchPage(chunk, cursor, account);
    } on ClientTransactionIdException {
      _log.warning('ClientTransactionIdException during sync collect; invalidating signer and retrying once');
      invalidateTransactionId?.call();
      return await fetchPage(chunk, cursor, account);
    }
  }

  Future<void> _waitForSafePace(Account account, String endpoint) async {
    final now = _now();
    final jitterSeconds = _config.jitterMaxSeconds > 0 ? _random.nextInt(_config.jitterMaxSeconds + 1) : 0;
    final minSpacingTarget = _lastRequestAt?.add(_config.minRequestInterval + Duration(seconds: jitterSeconds));
    final regulatorTarget = regulator.reserve(
      AccountEndpoint(account: accountKey(account), endpoint: endpoint),
      RequestOrigin.background,
      now,
    );
    final target = [now, minSpacingTarget, regulatorTarget].nonNulls.reduce((a, b) => a.isAfter(b) ? a : b);
    final wait = target.difference(now);
    if (wait > Duration.zero) {
      await _sleep(wait);
    }
  }

  Future<Account?> _pickAccount(String endpoint) async {
    final saved = await accounts();
    final now = _now();
    AccountEndpoint of(Account account) => AccountEndpoint(account: accountKey(account), endpoint: endpoint);
    return AccountSelector(
      saved,
      hasCredit: (account) => backgroundMayUseCredit(endpointStatus.limitOf(of(account), now)),
      isRefused: (account) => endpointStatus.isRefused(of(account), loginId: account.id),
    ).pick(tried: const {});
  }

  List<FeedChunk> _orderChunks(List<FeedChunk> chunks, Map<String, SyncChunkState> states) => chunks.sorted((a, b) {
    final ta = states[a.hash]?.lastAttemptedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
    final tb = states[b.hash]?.lastAttemptedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
    return ta.compareTo(tb);
  }).toList();

  Duration _nextRoundWait(DateTime now) {
    if (_config.isQuietHour(now)) {
      return _config.quietMode == SyncQuietMode.pause
          ? _config.durationUntilQuietEnd(now)
          : _config.quietRoundInterval;
    }
    return _config.roundInterval;
  }

  void _tripCircuitBreaker(String alertCode, String message, String accountHealth) {
    _emit(
      _status.copyWith(
        enabled: false,
        phase: SyncCollectorPhase.circuitBroken,
        lastError: message,
        alertCode: alertCode,
        alertMessage: message,
        accountHealth: accountHealth,
        clearNextPollAt: true,
      ),
    );
  }

  Future<void> _maybeCleanup() async {
    final now = _now();
    if (_lastCleanupAt != null && now.difference(_lastCleanupAt!) < _cleanupInterval) {
      return;
    }
    _lastCleanupAt = now;
    try {
      await archive.cleanup(policy: retentionPolicy);
    } catch (error, stackTrace) {
      _log.warning('Archive cleanup failed', error, stackTrace);
    }
  }

  Future<void> _refreshStats({required int completedInRound, required int totalChunks}) async {
    final stats = await archive.stats();
    _emit(
      _status.copyWith(
        totalChunks: totalChunks,
        completedChunksInRound: completedInRound,
        gapCount: stats.gapCount,
        collectedToday: stats.collectedToday,
        latestSeq: stats.latestSeq,
        minAvailableSeq: stats.minAvailableSeq,
      ),
    );
  }

  void _emit(SyncCollectorStatus next) {
    _status = next;
    onStatusChanged?.call(next);
  }
}

bool _isHttp429(Object error) => error is HttpException && error.statusCode == 429;

bool _isHttp401(Object error) => error is HttpException && error.statusCode == 401;

/// Checks whether [chains] contains [targetPostId] either as a chain ID or any tweet ID inside a chain.
bool syncPageContainsPost(List<TweetChain> chains, String targetPostId) => chains.any(
  (chain) =>
      chain.id == targetPostId ||
      chain.tweets.any((tweet) => tweet.idStr == targetPostId),
);

/// Picks the newest post ID from page 1, skipping pinned chains so an old pinned post
/// never masks fresh tweets as the collector watermark.
String newestPage1WatermarkOf(List<TweetChain> chains) {
  final candidates = chains.where((chain) => !chain.isPinned).toList();
  final pool = candidates.isNotEmpty ? candidates : chains;
  var bestTime = newestCreatedAtOf(pool.first);
  var bestId = newestPostIdOf(pool.first);
  for (final chain in pool.skip(1)) {
    final time = newestCreatedAtOf(chain);
    final id = newestPostIdOf(chain);
    if (time != null && (bestTime == null || time.isAfter(bestTime))) {
      bestTime = time;
      bestId = id;
    } else if (time == bestTime && _compareWatermarkId(id, bestId) > 0) {
      bestTime = time;
      bestId = id;
    }
  }
  return bestId;
}

int _compareWatermarkId(String a, String b) {
  final ai = BigInt.tryParse(a);
  final bi = BigInt.tryParse(b);
  if (ai != null && bi != null) return ai.compareTo(bi);
  return a.compareTo(b);
}
