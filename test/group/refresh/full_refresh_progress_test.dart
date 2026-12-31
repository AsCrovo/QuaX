import 'package:flutter_test/flutter_test.dart';
import 'package:quax/group/refresh/full_refresh_progress.dart';

void main() {
  group('FullRefreshProgress and ETA estimator', () {
    test('Should compute initial ETA from default per-chunk estimate without cooldown', () {
      final estimator = FullRefreshEstimator();
      final started = estimator.start(5);

      expect(started.totalChunks, 5, reason: 'Total chunks should match input count');
      expect(started.completedChunks, 0, reason: 'No chunks are completed at start');
      expect(started.isRunning, isTrue, reason: 'Positive chunk count starts running');
      expect(started.fraction, isNull, reason: 'Progress bar stays indeterminate before first chunk finishes');
      expect(
        started.estimatedRemaining,
        defaultEstimatedChunkDuration * 5,
        reason: 'Initial ETA uses default per-chunk duration multiplied by total chunks',
      );
      expect(started.estimatedSeconds, 21, reason: '5 * 4.2s rounds to 21s');
    });

    test('Should include extra RequestRegulator cooldown without double-counting normal gap', () {
      final shortCooldown = estimateRemainingDuration(
        remainingChunks: 3,
        avgPerChunk: const Duration(milliseconds: 4200),
        pendingCooldown: const Duration(seconds: 2),
      );
      expect(
        shortCooldown,
        const Duration(milliseconds: 12600),
        reason: 'Cooldown plus network baseline below average per-chunk duration should not inflate ETA',
      );

      final longCooldown = estimateRemainingDuration(
        remainingChunks: 3,
        avgPerChunk: const Duration(milliseconds: 4200),
        pendingCooldown: const Duration(seconds: 8),
      );
      expect(
        longCooldown,
        const Duration(milliseconds: 8800 + 8400),
        reason: 'Long regulator cooldown replaces the first chunk estimate without double-counting',
      );
    });

    test('Should smooth per-chunk duration with EWMA and clamp outliers', () {
      final estimator = FullRefreshEstimator(initialPerChunk: const Duration(seconds: 4));
      final p0 = estimator.start(4);

      final p1 = estimator.recordCompleted(p0, elapsed: const Duration(seconds: 6));
      expect(p1.completedChunks, 1, reason: 'Completed count advances by one');
      expect(p1.avgPerChunk, const Duration(seconds: 6), reason: 'First sample seeds the average directly');
      expect(p1.fraction, closeTo(0.25, 0.001), reason: 'Fraction matches completed / total');
      expect(p1.estimatedRemaining, const Duration(seconds: 18), reason: '3 remaining * 6s = 18s');

      final p2 = estimator.recordCompleted(p1, elapsed: const Duration(seconds: 2));
      expect(
        p2.avgPerChunk,
        const Duration(milliseconds: 4400),
        reason: 'EWMA with alpha=0.4 blends 6s and 2s to 4.4s',
      );
      expect(p2.estimatedRemaining, const Duration(milliseconds: 8800), reason: '2 remaining * 4.4s = 8.8s');

      final p3 = estimator.recordCompleted(p2, elapsed: const Duration(seconds: 120));
      expect(
        p3.avgPerChunk,
        const Duration(milliseconds: 10640),
        reason: 'Outlier 120s is clamped to 20s before EWMA blending',
      );

      final tiny = smoothChunkDuration(
        previous: const Duration(seconds: 1),
        measured: const Duration(milliseconds: 100),
        isFirstSample: true,
      );
      expect(tiny, minEstimatedChunkDuration, reason: 'Very fast durations clamp to the 1s floor');
    });

    test('Should report zero ETA and accurate failure flags when finished', () {
      final estimator = FullRefreshEstimator();
      final p0 = estimator.start(3);
      final p1 = estimator.recordCompleted(p0, elapsed: const Duration(seconds: 3));

      final completed = estimator.finish(p1, FullRefreshStopReason.completed);
      expect(completed.isRunning, isFalse, reason: 'Finished run is no longer running');
      expect(completed.failedOrRateLimited, isFalse, reason: 'Completed run is not flagged failed');
      expect(completed.estimatedRemaining, Duration.zero, reason: 'Finished run has zero remaining duration');
      expect(completed.estimatedSeconds, 0, reason: 'Finished run reports 0s remaining');

      final cancelled = estimator.finish(p1, FullRefreshStopReason.cancelled);
      expect(cancelled.failedOrRateLimited, isFalse, reason: 'User cancellation is not a failure');
      expect(cancelled.stopReason, FullRefreshStopReason.cancelled, reason: 'Stop reason is preserved');

      final rateLimited = estimator.finish(p1, FullRefreshStopReason.rateLimited);
      expect(rateLimited.failedOrRateLimited, isTrue, reason: 'Rate limit is flagged failedOrRateLimited');

      final errored = estimator.finish(p1, FullRefreshStopReason.error);
      expect(errored.failedOrRateLimited, isTrue, reason: 'Network/API error is flagged failedOrRateLimited');
    });

    test('Should flip RefreshCancelToken cooperatively', () {
      final token = RefreshCancelToken();
      expect(token.isCancelled, isFalse, reason: 'Token starts uncancelled');
      token.cancel();
      expect(token.isCancelled, isTrue, reason: 'Token stays cancelled after cancel()');
    });
  });
}
