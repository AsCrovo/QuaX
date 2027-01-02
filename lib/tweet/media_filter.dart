import 'dart:convert';

import 'package:flutter/foundation.dart' show mapEquals;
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

/// Identifies a user whose pure reposts are hidden locally.
class MutedRepostUser {
  final String? idStr;
  final String screenName;
  final String? name;

  const MutedRepostUser({this.idStr, required this.screenName, this.name});

  /// Stable map key for persistence: prefers [idStr], falls back to lowercase `handle:<screenName>`.
  String get storageKey {
    final id = idStr?.trim();
    if (id != null && id.isNotEmpty) return id;
    return 'handle:${screenName.trim().toLowerCase()}';
  }

  /// Human-readable `@handle` (or fallback name/id when handle is missing).
  String get displayHandle {
    final handle = screenName.trim();
    if (handle.isNotEmpty) return '@$handle';
    final displayName = name?.trim();
    if (displayName != null && displayName.isNotEmpty) return displayName;
    return idStr?.trim() ?? '';
  }

  Map<String, dynamic> toJson() => {
    if (idStr != null && idStr!.isNotEmpty) 'id': idStr,
    'screenName': screenName,
    if (name != null && name!.isNotEmpty) 'name': name,
  };

  static MutedRepostUser? fromJson(Object? key, Object? raw) {
    if (raw is! Map) return null;
    final id = (raw['id'] as String?)?.trim();
    final screenName = (raw['screenName'] as String?)?.trim() ?? '';
    final name = (raw['name'] as String?)?.trim();
    final fallbackId = key is String && !key.startsWith('handle:') ? key.trim() : null;
    final resolvedId = (id != null && id.isNotEmpty) ? id : fallbackId;
    if ((resolvedId == null || resolvedId.isEmpty) && screenName.isEmpty) return null;
    return MutedRepostUser(
      idStr: (resolvedId != null && resolvedId.isNotEmpty) ? resolvedId : null,
      screenName: screenName,
      name: (name != null && name.isNotEmpty) ? name : null,
    );
  }

  static MutedRepostUser? fromUser({String? idStr, String? screenName, String? name}) {
    final id = idStr?.trim();
    final handle = screenName?.trim() ?? '';
    if ((id == null || id.isEmpty) && handle.isEmpty) return null;
    final displayName = name?.trim();
    return MutedRepostUser(
      idStr: (id != null && id.isNotEmpty) ? id : null,
      screenName: handle,
      name: (displayName != null && displayName.isNotEmpty) ? displayName : null,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MutedRepostUser &&
          other.idStr == idStr &&
          other.screenName.toLowerCase() == screenName.toLowerCase() &&
          other.name == name;

  @override
  int get hashCode => Object.hash(idStr, screenName.toLowerCase(), name);
}

/// Immutable collection of users whose pure reposts are muted across feeds and profiles.
class MutedReposts {
  final Map<String, MutedRepostUser> _byKey;
  final Set<String> _handlesLower;

  MutedReposts._(Map<String, MutedRepostUser> byKey)
    : _byKey = Map.unmodifiable(byKey),
      _handlesLower = {
        for (final entry in byKey.values)
          if (entry.screenName.trim().isNotEmpty) entry.screenName.trim().toLowerCase(),
      };

  factory MutedReposts(Map<String, MutedRepostUser> byKey) =>
      byKey.isEmpty ? empty : MutedReposts._(Map<String, MutedRepostUser>.from(byKey));

  static final MutedReposts empty = MutedReposts._(const {});

  bool get isEmpty => _byKey.isEmpty;

  bool get isNotEmpty => _byKey.isNotEmpty;

  int get length => _byKey.length;

  Map<String, MutedRepostUser> get entries => _byKey;

  /// Sorted list of muted users for stable UI display.
  List<MutedRepostUser> get users {
    final list = _byKey.values.toList();
    list.sort((a, b) => a.displayHandle.toLowerCase().compareTo(b.displayHandle.toLowerCase()));
    return list;
  }

  /// Matches by `idStr` first, with case-insensitive `screenName` fallback.
  bool containsUser({String? idStr, String? screenName}) {
    if (_byKey.isEmpty) return false;
    final id = idStr?.trim();
    if (id != null && id.isNotEmpty && _byKey.containsKey(id)) return true;
    final handle = screenName?.trim().toLowerCase();
    if (handle != null && handle.isNotEmpty) {
      if (_byKey.containsKey('handle:$handle') || _handlesLower.contains(handle)) return true;
    }
    return false;
  }

  MutedReposts add(MutedRepostUser user) {
    final next = Map<String, MutedRepostUser>.from(_byKey);
    final handle = user.screenName.trim().toLowerCase();
    if (user.idStr != null && handle.isNotEmpty) {
      // Upgrade a previous handle-only fallback entry when we now have the user's idStr.
      next.remove('handle:$handle');
    }
    next[user.storageKey] = user;
    return MutedReposts(next);
  }

  MutedReposts remove(MutedRepostUser user) {
    final targetId = user.idStr?.trim();
    final targetHandle = user.screenName.trim().toLowerCase();
    final next = <String, MutedRepostUser>{};
    for (final entry in _byKey.entries) {
      final candidate = entry.value;
      final idMatches = targetId != null && targetId.isNotEmpty && (entry.key == targetId || candidate.idStr == targetId);
      final handleMatches = targetHandle.isNotEmpty && candidate.screenName.trim().toLowerCase() == targetHandle;
      if (!idMatches && !handleMatches) next[entry.key] = candidate;
    }
    return MutedReposts(next);
  }

  Map<String, dynamic> toJson() {
    final sortedKeys = _byKey.keys.toList()..sort();
    return {for (final key in sortedKeys) key: _byKey[key]!.toJson()};
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) || other is MutedReposts && mapEquals(_byKey, other._byKey);

  @override
  int get hashCode => Object.hashAll(_byKey.entries.map((e) => Object.hash(e.key, e.value)));
}

/// Returns the inner reposted tweet when [tweet] is a repost, otherwise [tweet] itself.
TweetWithCard effectiveTweet(TweetWithCard tweet) => tweet.retweetedStatusWithCard ?? tweet;

/// Whether [tweet] is a pure repost (quote posts have [retweetedStatusWithCard] == null).
bool isPureRepost(TweetWithCard tweet) => tweet.retweetedStatusWithCard != null;

/// Whether [tweet] is a pure repost made by a user in [mutedReposts].
/// Always inspects the OUTER reposter (`tweet.user`), never the inner original author.
bool isRepostFromMutedUser(TweetWithCard tweet, MutedReposts mutedReposts) {
  if (!isPureRepost(tweet) || mutedReposts.isEmpty) return false;
  final reposter = tweet.user;
  return mutedReposts.containsUser(idStr: reposter?.idStr, screenName: reposter?.screenName);
}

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

/// Whether [tweet] satisfies the orthogonal [filters] and [mutedReposts] (AND combination).
bool tweetMatchesFeedFilters(
  TweetWithCard tweet,
  FeedFilterOptions filters, {
  MutedReposts? mutedReposts,
  Set<String> allowedTypes = defaultMediaFilterTypes,
  bool includeQuoted = true,
}) {
  final muted = mutedReposts ?? MutedReposts.empty;
  if (!filters.isActive && muted.isEmpty) return true;
  if (isPureRepost(tweet) && (filters.hideReposts || isRepostFromMutedUser(tweet, muted))) return false;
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

/// Whether any tweet in [chain] satisfies [filters] and [mutedReposts], preserving thread context.
bool chainMatchesFeedFilters(
  TweetChain chain,
  FeedFilterOptions filters, {
  MutedReposts? mutedReposts,
  Set<String> allowedTypes = defaultMediaFilterTypes,
  bool includeQuoted = true,
}) {
  final muted = mutedReposts ?? MutedReposts.empty;
  if (!filters.isActive && muted.isEmpty) return true;
  return chain.tweets.any(
    (tweet) => tweetMatchesFeedFilters(
      tweet,
      filters,
      mutedReposts: muted,
      allowedTypes: allowedTypes,
      includeQuoted: includeQuoted,
    ),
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

/// Reads the persisted per-user muted repost entries from [prefs].
MutedReposts readMutedReposts(BasePrefService prefs) {
  final raw = prefs.get<String>(optionMutedRepostUsers);
  if (raw == null || raw.isEmpty) return MutedReposts.empty;
  try {
    final decoded = jsonDecode(raw);
    if (decoded is Map) {
      final map = <String, MutedRepostUser>{};
      for (final entry in decoded.entries) {
        final user = MutedRepostUser.fromJson(entry.key, entry.value);
        if (user != null) map[user.storageKey] = user;
      }
      return MutedReposts(map);
    }
  } catch (_) {
    // Ignore malformed preferences and fall back to no muted users.
  }
  return MutedReposts.empty;
}

Future<void> saveMutedReposts(BasePrefService prefs, MutedReposts muted) async {
  await prefs.set<String>(optionMutedRepostUsers, jsonEncode(muted.toJson()));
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

/// Reactive app-wide store of users whose pure reposts are hidden across feeds and profiles.
class MutedRepostsStore extends Store<MutedReposts> {
  final BasePrefService prefs;

  MutedRepostsStore(this.prefs) : super(readMutedReposts(prefs));

  bool isMuted({String? idStr, String? screenName}) => state.containsUser(idStr: idStr, screenName: screenName);

  Future<void> mute(MutedRepostUser user) => _commit(state.add(user));

  Future<void> unmute(MutedRepostUser user) => _commit(state.remove(user));

  Future<void> toggle(MutedRepostUser user) =>
      isMuted(idStr: user.idStr, screenName: user.screenName) ? unmute(user) : mute(user);

  Future<void> clearAll() => _commit(MutedReposts.empty);

  void reload() => update(readMutedReposts(prefs));

  Future<void> _commit(MutedReposts next) async {
    if (state == next) return;
    update(next);
    await saveMutedReposts(prefs, next);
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
