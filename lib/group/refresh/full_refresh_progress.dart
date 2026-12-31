import 'package:pref/pref.dart';
import 'package:quax/constants.dart';

/// Reads whether pulling a multi-chunk feed refreshes all chunks serially. Defaults to `true`.
bool readRefreshAllChunks(BasePrefService prefs) => prefs.get<bool>(optionRefreshAllChunks) ?? true;

/// Reason a serial full-chunk refresh stopped.
enum FullRefreshStopReason { completed, cancelled, rateLimited, error }

/// Cooperative cancellation token for a serial multi-chunk refresh.
class RefreshCancelToken {
  bool _cancelled = false;

  bool get isCancelled => _cancelled;

  void cancel() => _cancelled = true;
}

/// Initial per-chunk wait estimate: ~3.45s expected `RequestRegulator` gap + ~0.75s network baseline.
const defaultEstimatedChunkDuration = Duration(milliseconds: 4200);

/// Assumed network round-trip baseline when combining with a known `RequestRegulator` cooldown.
const defaultNetworkBaseline = Duration(milliseconds: 800);

/// Clamps measured chunk durations so extreme outliers do not cause wild ETA swings.
const minEstimatedChunkDuration = Duration(seconds: 1);
const maxEstimatedChunkDuration = Duration(seconds: 20);

/// Weight of the latest measured chunk duration in the exponential moving average.
const double defaultChunkEtaAlpha = 0.4;

/// Smoothly updates the estimated duration per chunk using EWMA.
Duration smoothChunkDuration({
  required Duration previous,
  required Duration measured,
  bool isFirstSample = false,
  double alpha = defaultChunkEtaAlpha,
}) {
  final clampedMs = measured.inMilliseconds.clamp(
    minEstimatedChunkDuration.inMilliseconds,
    maxEstimatedChunkDuration.inMilliseconds,
  );
  if (isFirstSample) return Duration(milliseconds: clampedMs);
  final nextMs = (previous.inMilliseconds * (1 - alpha) + clampedMs * alpha).round();
  return Duration(
    milliseconds: nextMs.clamp(
      minEstimatedChunkDuration.inMilliseconds,
      maxEstimatedChunkDuration.inMilliseconds,
    ),
  );
}

/// Estimates remaining wait for [remainingChunks] at [avgPerChunk], incorporating [pendingCooldown]
/// for the next chunk when `RequestRegulator` requires waiting longer than a normal chunk cycle.
Duration estimateRemainingDuration({
  required int remainingChunks,
  required Duration avgPerChunk,
  Duration pendingCooldown = Duration.zero,
}) {
  if (remainingChunks <= 0) return Duration.zero;
  final cooldown = pendingCooldown.isNegative ? Duration.zero : pendingCooldown;
  final firstChunkMs = cooldown > Duration.zero
      ? _maxInt(avgPerChunk.inMilliseconds, cooldown.inMilliseconds + defaultNetworkBaseline.inMilliseconds)
      : avgPerChunk.inMilliseconds;
  final tailMs = avgPerChunk.inMilliseconds * (remainingChunks - 1);
  return Duration(milliseconds: firstChunkMs + tailMs);
}

int _maxInt(int a, int b) => a > b ? a : b;

/// Immutable snapshot of a serial multi-chunk feed refresh.
class FullRefreshProgress {
  final int totalChunks;
  final int completedChunks;
  final bool failedOrRateLimited;
  final Duration estimatedRemaining;
  final Duration avgPerChunk;
  final bool isRunning;
  final FullRefreshStopReason? stopReason;

  /// Timestamp of this snapshot, used by the UI banner to animate the countdown smoothly.
  final DateTime? updatedAt;

  const FullRefreshProgress({
    required this.totalChunks,
    this.completedChunks = 0,
    this.failedOrRateLimited = false,
    this.estimatedRemaining = Duration.zero,
    this.avgPerChunk = defaultEstimatedChunkDuration,
    this.isRunning = false,
    this.stopReason,
    this.updatedAt,
  });

  int get remainingChunks => (totalChunks - completedChunks).clamp(0, totalChunks);

  /// Completed fraction (`0.0..1.0`) once at least one chunk finishes; `null` while indeterminate.
  double? get fraction =>
      totalChunks <= 0 || completedChunks <= 0 ? null : (completedChunks / totalChunks).clamp(0.0, 1.0);

  /// Ceil-rounded remaining seconds, kept at `>= 1` while still running with chunks left.
  int get estimatedSeconds {
    if (!isRunning || remainingChunks <= 0) return 0;
    final seconds = (estimatedRemaining.inMilliseconds / 1000).ceil();
    return seconds < 1 ? 1 : seconds;
  }

  FullRefreshProgress copyWith({
    int? totalChunks,
    int? completedChunks,
    bool? failedOrRateLimited,
    Duration? estimatedRemaining,
    Duration? avgPerChunk,
    bool? isRunning,
    FullRefreshStopReason? stopReason,
    DateTime? updatedAt,
  }) => FullRefreshProgress(
    totalChunks: totalChunks ?? this.totalChunks,
    completedChunks: completedChunks ?? this.completedChunks,
    failedOrRateLimited: failedOrRateLimited ?? this.failedOrRateLimited,
    estimatedRemaining: estimatedRemaining ?? this.estimatedRemaining,
    avgPerChunk: avgPerChunk ?? this.avgPerChunk,
    isRunning: isRunning ?? this.isRunning,
    stopReason: stopReason ?? this.stopReason,
    updatedAt: updatedAt ?? this.updatedAt,
  );
}

/// Tracks smoothed per-chunk duration across a serial refresh run and emits [FullRefreshProgress] snapshots.
class FullRefreshEstimator {
  Duration _avgPerChunk;
  bool _hasSample = false;

  FullRefreshEstimator({Duration initialPerChunk = defaultEstimatedChunkDuration})
    : _avgPerChunk = initialPerChunk;

  Duration get avgPerChunk => _avgPerChunk;

  bool get hasSample => _hasSample;

  FullRefreshProgress start(
    int totalChunks, {
    Duration pendingCooldown = Duration.zero,
    DateTime? now,
  }) {
    final safeTotal = totalChunks < 0 ? 0 : totalChunks;
    return FullRefreshProgress(
      totalChunks: safeTotal,
      completedChunks: 0,
      failedOrRateLimited: false,
      estimatedRemaining: estimateRemainingDuration(
        remainingChunks: safeTotal,
        avgPerChunk: _avgPerChunk,
        pendingCooldown: pendingCooldown,
      ),
      avgPerChunk: _avgPerChunk,
      isRunning: safeTotal > 0,
      updatedAt: now,
    );
  }

  FullRefreshProgress withPendingCooldown(
    FullRefreshProgress current, {
    required Duration pendingCooldown,
    DateTime? now,
  }) {
    if (!current.isRunning) return current;
    return current.copyWith(
      estimatedRemaining: estimateRemainingDuration(
        remainingChunks: current.remainingChunks,
        avgPerChunk: _avgPerChunk,
        pendingCooldown: pendingCooldown,
      ),
      avgPerChunk: _avgPerChunk,
      updatedAt: now,
    );
  }

  FullRefreshProgress recordCompleted(
    FullRefreshProgress current, {
    required Duration elapsed,
    Duration pendingCooldown = Duration.zero,
    DateTime? now,
  }) {
    _avgPerChunk = smoothChunkDuration(
      previous: _avgPerChunk,
      measured: elapsed,
      isFirstSample: !_hasSample,
    );
    _hasSample = true;
    final nextCompleted = (current.completedChunks + 1).clamp(0, current.totalChunks);
    final remaining = (current.totalChunks - nextCompleted).clamp(0, current.totalChunks);
    return current.copyWith(
      completedChunks: nextCompleted,
      avgPerChunk: _avgPerChunk,
      estimatedRemaining: estimateRemainingDuration(
        remainingChunks: remaining,
        avgPerChunk: _avgPerChunk,
        pendingCooldown: pendingCooldown,
      ),
      updatedAt: now,
    );
  }

  FullRefreshProgress finish(
    FullRefreshProgress current,
    FullRefreshStopReason reason, {
    DateTime? now,
  }) => current.copyWith(
    isRunning: false,
    stopReason: reason,
    failedOrRateLimited: reason == FullRefreshStopReason.rateLimited || reason == FullRefreshStopReason.error,
    estimatedRemaining: Duration.zero,
    avgPerChunk: _avgPerChunk,
    updatedAt: now,
  );
}
