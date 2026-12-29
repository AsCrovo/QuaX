import 'dart:convert';

import 'package:flutter_triple/flutter_triple.dart';
import 'package:pref/pref.dart';
import 'package:quax/client/client.dart';
import 'package:quax/constants.dart';

/// Media types matched by the "Images only" filter (static photos and GIFs; excludes video).
const Set<String> defaultMediaFilterTypes = {'photo', 'animated_gif'};

/// Maximum consecutive pages fetched automatically when filtering hides an entire batch.
const int maxAutoPagesPerLoad = 5;

const String forYouOnlyMediaKey = 'for_you';
const String savedOnlyMediaKey = 'saved';

String listOnlyMediaKey(String id) => 'list:$id';
String communityOnlyMediaKey(String id) => 'community:$id';

/// Immutable combination of instant client-side feed display filters.
class FeedFilterOptions {
  final bool onlyMedia;
  final bool hideReposts;

  const FeedFilterOptions({this.onlyMedia = false, this.hideReposts = false});

  static const FeedFilterOptions none = FeedFilterOptions();

  bool get isActive => onlyMedia || hideReposts;

  int get activeCount => (onlyMedia ? 1 : 0) + (hideReposts ? 1 : 0);

  FeedFilterOptions copyWith({bool? onlyMedia, bool? hideReposts}) => FeedFilterOptions(
    onlyMedia: onlyMedia ?? this.onlyMedia,
    hideReposts: hideReposts ?? this.hideReposts,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is FeedFilterOptions && other.onlyMedia == onlyMedia && other.hideReposts == hideReposts;

  @override
  int get hashCode => Object.hash(onlyMedia, hideReposts);
}

/// Returns the inner reposted tweet when [tweet] is a repost, otherwise [tweet] itself.
TweetWithCard effectiveTweet(TweetWithCard tweet) => tweet.retweetedStatusWithCard ?? tweet;

/// Whether [tweet] is a pure repost (quote posts have [retweetedStatusWithCard] == null).
bool isPureRepost(TweetWithCard tweet) => tweet.retweetedStatusWithCard != null;

/// Whether [tweet] directly owns a media attachment whose type is in [allowedTypes].
bool hasOwnMatchingMedia(TweetWithCard tweet, {Set<String> allowedTypes = defaultMediaFilterTypes}) =>
    tweet.extendedEntities?.media?.any((media) => allowedTypes.contains(media.type)) ?? false;

/// Whether [tweet] matches the media filter, unwrapping reposts and checking quoted posts.
/// Tombstones and community notes (`birdwatchQuotedStatus`) are ignored.
bool tweetMatchesMediaFilter(
  TweetWithCard tweet, {
  Set<String> allowedTypes = defaultMediaFilterTypes,
  bool includeRetweets = true,
  bool includeQuoted = true,
}) {
  if (isPureRepost(tweet) && !includeRetweets) return false;

  final actual = effectiveTweet(tweet);
  if (actual.isTombstone ?? false) return false;
  if (hasOwnMatchingMedia(actual, allowedTypes: allowedTypes)) return true;

  final quoted = actual.quotedStatusWithCard;
  return includeQuoted &&
      quoted != null &&
      !(quoted.isTombstone ?? false) &&
      hasOwnMatchingMedia(effectiveTweet(quoted), allowedTypes: allowedTypes);
}

/// Whether [tweet] satisfies the orthogonal [filters] (AND combination).
bool tweetMatchesFeedFilters(
  TweetWithCard tweet,
  FeedFilterOptions filters, {
  Set<String> allowedTypes = defaultMediaFilterTypes,
  bool includeQuoted = true,
}) {
  if (!filters.isActive) return true;
  if (filters.hideReposts && isPureRepost(tweet)) return false;
  if (!filters.onlyMedia) return true;
  return tweetMatchesMediaFilter(
    tweet,
    allowedTypes: allowedTypes,
    includeRetweets: !filters.hideReposts,
    includeQuoted: includeQuoted,
  );
}

/// Whether any tweet in [chain] matches the media filter, preserving thread context.
bool chainMatchesMediaFilter(
  TweetChain chain, {
  Set<String> allowedTypes = defaultMediaFilterTypes,
  bool includeRetweets = true,
  bool includeQuoted = true,
}) => chain.tweets.any(
  (tweet) => tweetMatchesMediaFilter(
    tweet,
    allowedTypes: allowedTypes,
    includeRetweets: includeRetweets,
    includeQuoted: includeQuoted,
  ),
);

/// Whether any tweet in [chain] satisfies [filters], preserving thread context.
bool chainMatchesFeedFilters(
  TweetChain chain,
  FeedFilterOptions filters, {
  Set<String> allowedTypes = defaultMediaFilterTypes,
  bool includeQuoted = true,
}) {
  if (!filters.isActive) return true;
  return chain.tweets.any(
    (tweet) => tweetMatchesFeedFilters(tweet, filters, allowedTypes: allowedTypes, includeQuoted: includeQuoted),
  );
}

Set<String> _readKeySet(BasePrefService prefs, String prefKey) {
  final raw = prefs.get<String>(prefKey);
  if (raw == null || raw.isEmpty) return const {};
  try {
    final decoded = jsonDecode(raw);
    if (decoded is List) {
      return decoded.whereType<String>().toSet();
    }
  } catch (_) {
    // Ignore malformed preferences and fall back to no active filters.
  }
  return const {};
}

Future<void> _setKeyEnabled(BasePrefService prefs, String prefKey, String key, bool enabled) async {
  final next = {..._readKeySet(prefs, prefKey)};
  if (enabled) {
    next.add(key);
  } else {
    next.remove(key);
  }
  final sorted = next.toList()..sort();
  await prefs.set<String>(prefKey, jsonEncode(sorted));
}

/// Reads the set of feed keys that currently have "Images only" enabled.
Set<String> readOnlyMediaKeys(BasePrefService prefs) => _readKeySet(prefs, optionOnlyMediaFeeds);

bool isOnlyMediaEnabled(BasePrefService prefs, String key) => readOnlyMediaKeys(prefs).contains(key);

Future<void> setOnlyMediaEnabled(BasePrefService prefs, String key, bool enabled) =>
    _setKeyEnabled(prefs, optionOnlyMediaFeeds, key, enabled);

/// Reads the set of feed keys that currently have "Hide reposts" enabled.
Set<String> readHideRepostsKeys(BasePrefService prefs) => _readKeySet(prefs, optionHideRepostsFeeds);

bool isHideRepostsEnabled(BasePrefService prefs, String key) => readHideRepostsKeys(prefs).contains(key);

Future<void> setHideRepostsEnabled(BasePrefService prefs, String key, bool enabled) =>
    _setKeyEnabled(prefs, optionHideRepostsFeeds, key, enabled);

FeedFilterOptions readFeedFilters(BasePrefService prefs, String key) => FeedFilterOptions(
  onlyMedia: isOnlyMediaEnabled(prefs, key),
  hideReposts: isHideRepostsEnabled(prefs, key),
);

/// Reactive per-feed "Images only" toggle backed by [BasePrefService].
class OnlyMediaStore extends Store<bool> {
  final BasePrefService prefs;
  final String key;

  OnlyMediaStore({required this.prefs, required this.key}) : super(isOnlyMediaEnabled(prefs, key));

  Future<void> toggle() => setEnabled(!state);

  Future<void> setEnabled(bool enabled) async {
    if (state == enabled) return;
    update(enabled);
    await setOnlyMediaEnabled(prefs, key, enabled);
  }
}

/// Reactive per-feed display filters ("Images only" and "Hide reposts") backed by [BasePrefService].
class FeedFilterStore extends Store<FeedFilterOptions> {
  final BasePrefService prefs;
  final String key;

  FeedFilterStore({required this.prefs, required this.key}) : super(readFeedFilters(prefs, key));

  Future<void> toggleOnlyMedia() => setOnlyMedia(!state.onlyMedia);

  Future<void> setOnlyMedia(bool enabled) => setFilters(state.copyWith(onlyMedia: enabled));

  Future<void> toggleHideReposts() => setHideReposts(!state.hideReposts);

  Future<void> setHideReposts(bool enabled) => setFilters(state.copyWith(hideReposts: enabled));

  Future<void> clearAll() => setFilters(FeedFilterOptions.none);

  Future<void> setFilters(FeedFilterOptions next) async {
    final previous = state;
    if (previous == next) return;
    update(next);
    if (previous.onlyMedia != next.onlyMedia) {
      await setOnlyMediaEnabled(prefs, key, next.onlyMedia);
    }
    if (previous.hideReposts != next.hideReposts) {
      await setHideRepostsEnabled(prefs, key, next.hideReposts);
    }
  }
}

/// Result of a bounded auto-paging fetch that filters posts locally.
typedef BoundedMediaFetchResult = ({
  List<TweetChain> rawItems,
  List<TweetChain> matchedItems,
  String? nextCursor,
  int hiddenCount,
  bool pausedByLimit,
  int pagesFetched,
});

/// Fetches up to [maxPages] consecutive pages until at least one chain matches [matches],
/// the underlying feed ends, or an error is thrown (propagated immediately for rate-limit handling).
Future<BoundedMediaFetchResult> fetchBoundedMediaPage({
  required String? cursor,
  required Future<({List<TweetChain> chains, String? nextCursor})> Function(String? cursor) fetchPage,
  int maxPages = maxAutoPagesPerLoad,
  bool Function(TweetChain chain) matches = chainMatchesMediaFilter,
}) async {
  final rawItems = <TweetChain>[];
  final matchedItems = <TweetChain>[];
  var currentCursor = cursor;
  String? nextCursor;
  var pagesFetched = 0;
  var hiddenCount = 0;
  var rawEnded = false;

  while (pagesFetched < maxPages && matchedItems.isEmpty && !rawEnded) {
    final result = await fetchPage(currentCursor);
    pagesFetched++;
    final next = result.nextCursor;
    rawEnded = result.chains.isEmpty || next == null || next.isEmpty || next == currentCursor;
    nextCursor = rawEnded ? null : next;
    rawItems.addAll(result.chains);

    final matched = result.chains.where(matches).toList();
    matchedItems.addAll(matched);
    hiddenCount += result.chains.length - matched.length;
    currentCursor = nextCursor;
  }

  return (
    rawItems: rawItems,
    matchedItems: matchedItems,
    nextCursor: nextCursor,
    hiddenCount: hiddenCount,
    pausedByLimit: matchedItems.isEmpty && !rawEnded,
    pagesFetched: pagesFetched,
  );
}
