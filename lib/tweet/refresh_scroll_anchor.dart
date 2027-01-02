import 'package:pref/pref.dart';
import 'package:quax/client/client.dart';
import 'package:quax/constants.dart';
import 'package:quax/utils/iterables.dart';

/// Default seconds before the new-posts pill auto-dismisses.
const int defaultNewPostsPillTimeoutSeconds = 5;

/// Preset auto-dismiss durations in seconds (`0` disables auto-dismiss).
const List<int> newPostsPillTimeoutPresets = [0, 3, 5, 8, 10, 15];

/// Reads whether feeds keep their current scroll position when refreshed. Defaults to `true`.
bool readKeepScrollOnRefresh(BasePrefService prefs) => prefs.get<bool>(optionKeepScrollOnRefresh) ?? true;

/// Reads how many seconds the new-posts pill stays visible before dismissing itself.
/// Defaults to [defaultNewPostsPillTimeoutSeconds] (`5`). `0` disables auto-dismiss.
int readNewPostsPillTimeoutSeconds(BasePrefService prefs) {
  final value = prefs.get<int>(optionNewPostsPillTimeoutSeconds);
  if (value == null || value < 0) return defaultNewPostsPillTimeoutSeconds;
  return value;
}

/// Captures the chain at the top of the viewport before a refresh so it can be re-anchored afterwards.
class ScrollAnchorSnapshot {
  final String chainId;
  final String? tweetId;
  final DateTime? createdAt;
  final int index;
  final double pixelOffset;
  final Set<String> visibleIdsAbove;

  const ScrollAnchorSnapshot({
    required this.chainId,
    this.tweetId,
    this.createdAt,
    required this.index,
    this.pixelOffset = 0,
    this.visibleIdsAbove = const {},
  });

  factory ScrollAnchorSnapshot.fromPosts(
    List<TweetChain> posts, {
    required int index,
    double pixelOffset = 0,
  }) {
    final safeIndex = index.clamp(0, posts.length - 1);
    final chain = posts[safeIndex];
    return ScrollAnchorSnapshot(
      chainId: chain.id,
      tweetId: chain.tweets.firstOrNull?.idStr,
      createdAt: chain.tweets.firstOrNull?.createdAt,
      index: safeIndex,
      pixelOffset: pixelOffset < 0 ? 0 : pixelOffset,
      visibleIdsAbove: {
        for (var i = 0; i < safeIndex; i++) ...chainIdentityKeys(posts[i]),
      },
    );
  }
}

/// Outcome of locating the pre-refresh reading anchor in the post-refresh visible list.
class RefreshAnchorResult {
  final int index;
  final int newItemsAbove;
  final Set<String> unseenNewIds;
  final double pixelOffset;
  final bool exactMatch;

  const RefreshAnchorResult({
    required this.index,
    required this.newItemsAbove,
    this.unseenNewIds = const {},
    required this.pixelOffset,
    required this.exactMatch,
  });

  static const RefreshAnchorResult top = RefreshAnchorResult(
    index: 0,
    newItemsAbove: 0,
    unseenNewIds: {},
    pixelOffset: 0,
    exactMatch: false,
  );
}

/// Outcome of merging a refreshed first page on top of an existing paginated list.
class PrependMergeResult {
  final List<TweetChain> merged;
  final int prependedCount;
  final bool overlapped;
  final bool fellBackToLatest;

  const PrependMergeResult({
    required this.merged,
    required this.prependedCount,
    required this.overlapped,
    required this.fellBackToLatest,
  });
}

/// Stable deduplication keys for [chain]: prefers tweet IDs, falling back to `chain.id` when empty.
Set<String> chainIdentityKeys(TweetChain chain) {
  final postIds = chain.tweets.map((t) => t.idStr).whereType<String>().where((id) => id.isNotEmpty).toSet();
  return postIds.isNotEmpty ? postIds : {chain.id};
}

/// Resolves the anchor index after a refresh so the user's current post stays in place.
/// Any chains matching [excludedNewKeys] (e.g. silent historical backfill posts) are preserved
/// in the list without inflating [RefreshAnchorResult.newItemsAbove] or [RefreshAnchorResult.unseenNewIds].
RefreshAnchorResult resolveRefreshAnchor({
  required List<TweetChain> posts,
  required ScrollAnchorSnapshot? snapshot,
  required bool keepScrollOnRefresh,
  Set<String> excludedNewKeys = const {},
}) {
  if (!keepScrollOnRefresh || snapshot == null || posts.isEmpty) {
    return RefreshAnchorResult.top;
  }

  final exactIndex = _findExactIndex(posts, snapshot);
  if (exactIndex >= 0) {
    final newKeys = _collectNewChainKeysAbove(posts, exactIndex, snapshot, excludedNewKeys: excludedNewKeys);
    return RefreshAnchorResult(
      index: exactIndex,
      newItemsAbove: newKeys.length,
      unseenNewIds: {for (final keys in newKeys) ...keys},
      pixelOffset: snapshot.pixelOffset,
      exactMatch: true,
    );
  }

  final nearestIndex = _findNearestIndexByTime(posts, snapshot.createdAt);
  if (nearestIndex >= 0) {
    final newKeys = _collectNewChainKeysAbove(posts, nearestIndex, snapshot, excludedNewKeys: excludedNewKeys);
    return RefreshAnchorResult(
      index: nearestIndex,
      newItemsAbove: newKeys.length,
      unseenNewIds: {for (final keys in newKeys) ...keys},
      pixelOffset: 0,
      exactMatch: false,
    );
  }

  return RefreshAnchorResult.top;
}

int _findExactIndex(List<TweetChain> posts, ScrollAnchorSnapshot snapshot) {
  final targetTweetId = snapshot.tweetId;
  if (targetTweetId != null && targetTweetId.isNotEmpty) {
    final byTweet = posts.indexWhere((chain) => chain.tweets.any((tweet) => tweet.idStr == targetTweetId));
    if (byTweet >= 0) return byTweet;
  }
  return posts.indexWhere((chain) => chain.id == snapshot.chainId);
}

int _findNearestIndexByTime(List<TweetChain> posts, DateTime? targetTime) {
  if (targetTime == null) return -1;
  var bestIndex = -1;
  Duration? bestDiff;
  for (var i = 0; i < posts.length; i++) {
    final time = posts[i].tweets.firstOrNull?.createdAt;
    if (time == null) continue;
    final diff = time.difference(targetTime).abs();
    if (bestDiff == null || diff < bestDiff) {
      bestDiff = diff;
      bestIndex = i;
    }
  }
  return bestIndex;
}

List<Set<String>> _collectNewChainKeysAbove(
  List<TweetChain> posts,
  int anchorIndex,
  ScrollAnchorSnapshot snapshot, {
  Set<String> excludedNewKeys = const {},
}) {
  if (anchorIndex <= 0) return const [];
  if (snapshot.visibleIdsAbove.isEmpty) {
    final count = anchorIndex > snapshot.index ? anchorIndex - snapshot.index : 0;
    if (count <= 0) return const [];
    return [
      for (var i = 0; i < count; i++)
        if (excludedNewKeys.isEmpty || !chainIdentityKeys(posts[i]).any(excludedNewKeys.contains))
          chainIdentityKeys(posts[i]),
    ];
  }
  final result = <Set<String>>[];
  for (var i = 0; i < anchorIndex; i++) {
    final keys = chainIdentityKeys(posts[i]);
    if (keys.any(snapshot.visibleIdsAbove.contains)) continue;
    if (excludedNewKeys.isNotEmpty && keys.any(excludedNewKeys.contains)) continue;
    result.add(keys);
  }
  return result;
}

bool _chainMatchesAny(TweetChain chain, Set<String> ids) {
  var hasPostId = false;
  for (final tweet in chain.tweets) {
    final id = tweet.idStr;
    if (id != null && id.isNotEmpty) {
      hasPostId = true;
      if (ids.contains(id)) return true;
    }
  }
  return !hasPostId && ids.contains(chain.id);
}

/// Tracks unseen new posts inserted above the viewport across refreshes and scrolling.
/// Seen posts are permanently removed so the reported count strictly decreases during scroll
/// and never rebounds when scrolling back down.
class NewPostsTracker {
  final Set<String> _unseenNewIds = {};
  int _count = 0;
  int _batchId = 0;

  int get count => _count;

  /// Increments only when a refresh actually adds unseen new posts above the anchor.
  int get batchId => _batchId;

  Set<String> get unseenNewIds => Set.unmodifiable(_unseenNewIds);

  /// Updates the tracker from a position-preserving refresh settlement.
  /// Returns `true` when [count] or [batchId] changed.
  bool recordRefresh(RefreshAnchorResult result, {required List<TweetChain> posts}) {
    if (posts.isEmpty) return clear();
    final prevCount = _count;
    final prevBatch = _batchId;
    final hasIncomingNew = result.newItemsAbove > 0 && result.unseenNewIds.isNotEmpty;
    if (!hasIncomingNew && _unseenNewIds.isEmpty) return false;
    if (hasIncomingNew) _unseenNewIds.addAll(result.unseenNewIds);

    final remainingAbove = _pruneAtOrBelow(posts, result.index);
    if (hasIncomingNew) {
      _count = remainingAbove;
      if (_count > 0) _batchId++;
    } else {
      _count = remainingAbove < _count ? remainingAbove : _count;
    }
    if (_count == 0) _unseenNewIds.clear();
    return _count != prevCount || _batchId != prevBatch;
  }

  /// Permanently marks every unseen post at or below [topVisibleIndex] as seen.
  /// Returns `true` only when [count] actually changed.
  bool markVisible({required List<TweetChain> posts, required int topVisibleIndex}) {
    if (_count <= 0 || _unseenNewIds.isEmpty) return false;
    if (topVisibleIndex <= 0) return clear();
    final remainingAbove = _pruneAtOrBelow(posts, topVisibleIndex);
    final nextCount = remainingAbove < _count ? remainingAbove : _count;
    if (nextCount == 0) _unseenNewIds.clear();
    if (nextCount == _count) return false;
    _count = nextCount;
    return true;
  }

  /// Clears all tracked unseen posts and resets [count] to `0`.
  bool clear() {
    final changed = _count != 0 || _unseenNewIds.isNotEmpty;
    _unseenNewIds.clear();
    _count = 0;
    return changed;
  }

  int _pruneAtOrBelow(List<TweetChain> posts, int cutoffIndex) {
    var remainingAbove = 0;
    for (var i = 0; i < posts.length; i++) {
      final chain = posts[i];
      if (!_chainMatchesAny(chain, _unseenNewIds)) continue;
      if (i >= cutoffIndex) {
        _unseenNewIds.removeAll(chainIdentityKeys(chain));
      } else {
        remainingAbove++;
      }
    }
    return remainingAbove;
  }
}

/// Prepends unseen chains from [incoming] onto [existing] when they share at least one post.
/// When there is no overlap (e.g. a gap too large to bridge), safely replaces with [incoming]
/// and flags [PrependMergeResult.fellBackToLatest].
PrependMergeResult prependMergeChains({
  required List<TweetChain> existing,
  required List<TweetChain> incoming,
}) {
  if (existing.isEmpty) {
    return PrependMergeResult(
      merged: List<TweetChain>.of(incoming),
      prependedCount: 0,
      overlapped: false,
      fellBackToLatest: false,
    );
  }
  if (incoming.isEmpty) {
    return PrependMergeResult(
      merged: List<TweetChain>.of(existing),
      prependedCount: 0,
      overlapped: true,
      fellBackToLatest: false,
    );
  }

  final existingIds = {for (final chain in existing) ...chainIdentityKeys(chain)};
  final overlapped = incoming.any((chain) => chainIdentityKeys(chain).any(existingIds.contains));
  if (!overlapped) {
    return PrependMergeResult(
      merged: List<TweetChain>.of(incoming),
      prependedCount: 0,
      overlapped: false,
      fellBackToLatest: true,
    );
  }

  final seen = {...existingIds};
  final toPrepend = <TweetChain>[];
  for (final chain in incoming) {
    final keys = chainIdentityKeys(chain);
    if (keys.any(seen.contains)) continue;
    seen.addAll(keys);
    toPrepend.add(chain);
  }

  return PrependMergeResult(
    merged: [...toPrepend, ...existing],
    prependedCount: toPrepend.length,
    overlapped: true,
    fellBackToLatest: false,
  );
}
