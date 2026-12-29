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

/// Returns the inner reposted tweet when [tweet] is a repost, otherwise [tweet] itself.
TweetWithCard effectiveTweet(TweetWithCard tweet) => tweet.retweetedStatusWithCard ?? tweet;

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
  final isRepost = tweet.retweetedStatusWithCard != null;
  if (isRepost && !includeRetweets) return false;

  final actual = effectiveTweet(tweet);
  if (actual.isTombstone ?? false) return false;
  if (hasOwnMatchingMedia(actual, allowedTypes: allowedTypes)) return true;

  final quoted = actual.quotedStatusWithCard;
  return includeQuoted &&
      quoted != null &&
      !(quoted.isTombstone ?? false) &&
      hasOwnMatchingMedia(effectiveTweet(quoted), allowedTypes: allowedTypes);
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

/// Reads the set of feed keys that currently have "Images only" enabled.
Set<String> readOnlyMediaKeys(BasePrefService prefs) {
  final raw = prefs.get<String>(optionOnlyMediaFeeds);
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

bool isOnlyMediaEnabled(BasePrefService prefs, String key) => readOnlyMediaKeys(prefs).contains(key);

Future<void> setOnlyMediaEnabled(BasePrefService prefs, String key, bool enabled) async {
  final next = {...readOnlyMediaKeys(prefs)};
  if (enabled) {
    next.add(key);
  } else {
    next.remove(key);
  }
  final sorted = next.toList()..sort();
  await prefs.set<String>(optionOnlyMediaFeeds, jsonEncode(sorted));
}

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
