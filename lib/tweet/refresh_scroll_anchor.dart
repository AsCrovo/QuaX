import 'package:pref/pref.dart';
import 'package:quax/client/client.dart';
import 'package:quax/constants.dart';
import 'package:quax/utils/iterables.dart';

/// Reads whether feeds keep their current scroll position when refreshed. Defaults to `true`.
bool readKeepScrollOnRefresh(BasePrefService prefs) => prefs.get<bool>(optionKeepScrollOnRefresh) ?? true;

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
  final double pixelOffset;
  final bool exactMatch;

  const RefreshAnchorResult({
    required this.index,
    required this.newItemsAbove,
    required this.pixelOffset,
    required this.exactMatch,
  });

  static const RefreshAnchorResult top = RefreshAnchorResult(
    index: 0,
    newItemsAbove: 0,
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
RefreshAnchorResult resolveRefreshAnchor({
  required List<TweetChain> posts,
  required ScrollAnchorSnapshot? snapshot,
  required bool keepScrollOnRefresh,
}) {
  if (!keepScrollOnRefresh || snapshot == null || posts.isEmpty) {
    return RefreshAnchorResult.top;
  }

  final exactIndex = _findExactIndex(posts, snapshot);
  if (exactIndex >= 0) {
    return RefreshAnchorResult(
      index: exactIndex,
      newItemsAbove: _countNewItemsAbove(posts, exactIndex, snapshot),
      pixelOffset: snapshot.pixelOffset,
      exactMatch: true,
    );
  }

  final nearestIndex = _findNearestIndexByTime(posts, snapshot.createdAt);
  if (nearestIndex >= 0) {
    return RefreshAnchorResult(
      index: nearestIndex,
      newItemsAbove: _countNewItemsAbove(posts, nearestIndex, snapshot),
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

int _countNewItemsAbove(List<TweetChain> posts, int anchorIndex, ScrollAnchorSnapshot snapshot) {
  if (anchorIndex <= 0) return 0;
  if (snapshot.visibleIdsAbove.isEmpty) {
    return anchorIndex > snapshot.index ? anchorIndex - snapshot.index : 0;
  }
  var count = 0;
  for (var i = 0; i < anchorIndex; i++) {
    final keys = chainIdentityKeys(posts[i]);
    if (!keys.any(snapshot.visibleIdsAbove.contains)) {
      count++;
    }
  }
  return count;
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
