import 'dart:async';

import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter_triple/flutter_triple.dart';
import 'package:http/http.dart' as http;
import 'package:quax/client/client.dart';
import 'package:quax/group/feed_cache.dart';
import 'package:quax/group/feed_chunk.dart';
import 'package:quax/group/feed_chunk_page.dart';
import 'package:quax/group/shown_feed.dart';
import 'package:quax/subscriptions/refreshed_profiles.dart';
import 'package:quax/tweet/date_filter.dart';
import 'package:quax/tweet/media_filter.dart';
import 'package:quax/user.dart';

/// What a view of a feed shows: its list, and the loading or the error at the bottom of the list.
class ShownFeedView {
  final ShownFeed feed;
  final bool loadingMore;
  final Object? bottomError;

  /// Whether the list holds posts of accounts the feed does not follow, until the next rebuild.
  final bool hasUnrelatedPosts;

  /// Active instant client-side display filters ("Images only" / "Hide reposts").
  final FeedFilterOptions filters;

  /// Users whose pure reposts are hidden locally across all feeds and profiles.
  final MutedReposts? mutedReposts;

  /// Active in-memory-only local calendar day filter ("View by day").
  final DateTime? selectedDate;

  /// Whether the last [ShownFeedModel.loadMore] stopped at [maxAutoPagesPerLoad] without finding a visible post.
  final bool pausedByLimit;

  const ShownFeedView(
    this.feed, {
    this.loadingMore = false,
    this.bottomError,
    this.hasUnrelatedPosts = false,
    this.filters = FeedFilterOptions.none,
    this.mutedReposts,
    this.selectedDate,
    this.pausedByLimit = false,
  });

  bool get onlyMedia => filters.onlyMedia;

  bool get hideReposts => filters.hideReposts;

  bool get hasMutedReposts => mutedReposts?.isNotEmpty ?? false;

  bool get hasActiveDateFilter => selectedDate != null;

  bool get hasActiveDisplayFilters => filters.isActive || hasMutedReposts;

  bool get hasActiveFilters => hasActiveDisplayFilters || hasActiveDateFilter;

  /// Effective notice filters combining global toggles and per-user repost muting.
  FeedFilterOptions get noticeFilters =>
      FeedFilterOptions(onlyMedia: filters.onlyMedia, hideReposts: filters.hideReposts || hasMutedReposts);

  List<TweetChain> get visiblePosts {
    final day = selectedDate;
    if (!hasActiveFilters) return feed.shown;
    return feed.shown.where((chain) {
      if (day != null && !chainMatchesLocalDay(chain, day)) return false;
      if (hasActiveDisplayFilters && !chainMatchesFeedFilters(chain, filters, mutedReposts: mutedReposts)) {
        return false;
      }
      return true;
    }).toList();
  }

  /// Posts matching display filters (Images only / Hide reposts / muted reposts) before date projection,
  /// used to build the local day index accurately.
  List<TweetChain> get displayFilteredPosts => hasActiveDisplayFilters
      ? feed.shown.where((chain) => chainMatchesFeedFilters(chain, filters, mutedReposts: mutedReposts)).toList()
      : feed.shown;

  int get hiddenCount => hasActiveFilters ? feed.shown.length - visiblePosts.length : 0;
}

/// The list of one view of a feed: built from the cache, rebuilt on demand, and going down page by page.
class ShownFeedModel extends Store<ShownFeedView> {
  final FeedCache cache;
  final void Function(Iterable<UserWithExtra> authors) onAuthors;

  /// Sends a request of the user, for the next pages X has to answer. Null for the client of the app.
  final Future<http.Response> Function(Uri uri)? send;

  /// When returning false (sync-client mode), pagination reads only already-cached pages and never calls X directly.
  final bool Function()? allowRemotePaging;

  Map<String, FeedChunk> _chunks;
  StreamSubscription<String>? _storedSubscription;

  /// The chunks told as written during each read of the cache, which may have missed them.
  final Set<List<String>> _toldDuringReads = {};
  int _rebuilds = 0;
  bool _destroyed = false;

  ShownFeedModel({
    required this.cache,
    required List<FeedChunk> chunks,
    required this.onAuthors,
    this.send,
    this.allowRemotePaging,
  }) : _chunks = {for (final chunk in chunks) chunk.hash: chunk},
       super(ShownFeedView(ShownFeed(hashes: chunks.map((chunk) => chunk.hash).toSet())));

  ShownFeed get feed => state.feed;

  List<FeedChunk> get chunks => _chunks.values.toList();

  /// Builds the list from the cache, without any request, then follows the writes to the cache.
  Future<void> open() async {
    _storedSubscription = cache.stored.listen(_onStored);
    await rebuild();
  }

  /// Builds the list again from the cache, with no request.
  /// When [preservePosition] is true, already-shown posts and older pagination cursors are preserved whenever
  /// the refreshed cache overlaps the current list; returns `fellBackToLatest: true` only on a complete gap.
  Future<({bool fellBackToLatest})> rebuild({bool preservePosition = false}) async {
    final ticket = ++_rebuilds;
    final told = <String>[];
    _toldDuringReads.add(told);
    var fellBackToLatest = false;
    try {
      final cached = await cache.cachedPagesByChunk(feed.hashes);
      final unrelated = await cache.chunksWithUnrelatedPosts(feed.hashes);
      // Only the latest rebuild shows, the one started after the others
      if (_destroyed || ticket != _rebuilds) return (fellBackToLatest: false);
      final ShownFeed nextFeed;
      final holdBackOlderThanFrontier = allowRemotePaging?.call() ?? true;
      if (preservePosition) {
        final result = feed.rebuildPreservingPosition(
          cached,
          holdBackOlderThanFrontier: holdBackOlderThanFrontier,
        );
        nextFeed = result.feed;
        fellBackToLatest = result.fellBackToLatest;
      } else {
        nextFeed = feed.rebuild(cached, holdBackOlderThanFrontier: holdBackOlderThanFrontier);
      }
      // A new list drops the error at the bottom of the old one
      update(
        ShownFeedView(
          nextFeed,
          loadingMore: state.loadingMore,
          hasUnrelatedPosts: unrelated.isNotEmpty,
          filters: state.filters,
          mutedReposts: state.mutedReposts,
          selectedDate: state.selectedDate,
        ),
      );
    } finally {
      _toldDuringReads.remove(told);
    }
    // A write told during the read may have missed it: an empty list tries again
    if (told.any(_fills)) unawaited(rebuild());
    return (fellBackToLatest: fellBackToLatest);
  }

  /// Follows the chunks the feed is made of now, without removing a post from the list.
  void withChunks(List<FeedChunk> chunks) {
    final hashes = chunks.map((chunk) => chunk.hash).toSet();
    if (setEquals(hashes, feed.hashes)) return;
    _chunks = {for (final chunk in chunks) chunk.hash: chunk};
    _showFeed(feed.withChunks(_chunks.keys.toSet()));
    // A new chunk may already hold posts, shared with another feed
    if (feed.shown.isEmpty) unawaited(rebuild());
  }

  /// Updates the local "Images only" projection without touching cached chunks.
  void setOnlyMedia(bool enabled) => setFilters(state.filters.copyWith(onlyMedia: enabled));

  /// Updates the local "Hide reposts" projection without touching cached chunks.
  void setHideReposts(bool enabled) => setFilters(state.filters.copyWith(hideReposts: enabled));

  /// Updates the local display filter projection without touching cached chunks.
  void setFilters(FeedFilterOptions next) {
    if (state.filters == next) return;
    update(
      ShownFeedView(
        feed,
        loadingMore: state.loadingMore,
        bottomError: state.bottomError,
        hasUnrelatedPosts: state.hasUnrelatedPosts,
        filters: next,
        mutedReposts: state.mutedReposts,
        selectedDate: state.selectedDate,
      ),
    );
  }

  /// Updates the per-user muted reposts projection without touching cached chunks.
  void setMutedReposts(MutedReposts next) {
    if (state.mutedReposts == next) return;
    update(
      ShownFeedView(
        feed,
        loadingMore: state.loadingMore,
        bottomError: state.bottomError,
        hasUnrelatedPosts: state.hasUnrelatedPosts,
        filters: state.filters,
        mutedReposts: next,
        selectedDate: state.selectedDate,
      ),
    );
  }

  /// Updates the in-memory-only local calendar day filter without touching cached chunks.
  void setSelectedDate(DateTime? day) {
    final normalized = day == null ? null : localDayOf(day);
    if (state.selectedDate == normalized) return;
    update(
      ShownFeedView(
        feed,
        loadingMore: state.loadingMore,
        bottomError: state.bottomError,
        hasUnrelatedPosts: state.hasUnrelatedPosts,
        filters: state.filters,
        mutedReposts: state.mutedReposts,
        selectedDate: normalized,
      ),
    );
  }

  /// Loads next pages until one shows a visible post, the auto-fetch cap is reached, or no chunk has pages left.
  Future<void> loadMore() async {
    if (state.loadingMore || !feed.hasMore) return;
    _setBottom(loadingMore: true, pausedByLimit: false);
    final visibleBefore = state.visiblePosts.length;
    var pagesLoaded = 0;
    Object? error;
    try {
      while (!_destroyed &&
          feed.hasMore &&
          state.visiblePosts.length == visibleBefore &&
          pagesLoaded < maxAutoPagesPerLoad) {
        await _loadNextPage();
        pagesLoaded++;
      }
    } catch (failure) {
      error = failure;
    }
    final paused =
        error == null &&
        feed.hasMore &&
        state.visiblePosts.length == visibleBefore &&
        pagesLoaded >= maxAutoPagesPerLoad;
    if (!_destroyed) _setBottom(bottomError: error, pausedByLimit: paused);
  }

  Future<void> _loadNextPage() async {
    final askedAt = feed.generation;
    final hash = feed.nextPageChunk!;
    final page = await _nextPage(_chunks[hash]!, feed.positions[hash]!.cursor!);
    if (!_destroyed) _showFeed(feed.applyNextPage(hash, page, askedAt: askedAt));
  }

  /// The page after [cursor] of [chunk]: from the cache when it holds it, otherwise from X, then stored.
  Future<TweetStatus> _nextPage(FeedChunk chunk, String cursor) async {
    final cached = await cache.cachedPageAfter(chunk.hash, cursor);
    if (cached != null) return TweetStatus(chains: cached.chains, cursorBottom: cached.cursor, cursorTop: null);
    if (allowRemotePaging != null && !allowRemotePaging!()) {
      return TweetStatus(chains: const [], cursorBottom: null, cursorTop: null);
    }
    final page = await fetchChunkPage(chunk, cursor, send: send);
    await cache.storeNextPage(chunk.hash, cursor, page);
    onAuthors(authorsOf(page.chains));
    if (!_destroyed && containsUnrelatedTweets(chunk, page)) _showFeed(feed, hasUnrelatedPosts: true);
    return page;
  }

  void _onStored(String hash) {
    if (_toldDuringReads.isNotEmpty) {
      for (final told in _toldDuringReads) {
        told.add(hash);
      }
      return;
    }
    if (_fills(hash)) unawaited(rebuild());
  }

  /// Whether the new posts of the chunk [hash] go to an empty list, which then fills itself.
  bool _fills(String hash) => feed.shown.isEmpty && feed.hashes.contains(hash);

  /// Shows [next], keeping what the view tells besides the list.
  void _showFeed(ShownFeed next, {bool? hasUnrelatedPosts}) => update(
    ShownFeedView(
      next,
      loadingMore: state.loadingMore,
      bottomError: state.bottomError,
      hasUnrelatedPosts: hasUnrelatedPosts ?? state.hasUnrelatedPosts,
      filters: state.filters,
      mutedReposts: state.mutedReposts,
      selectedDate: state.selectedDate,
      pausedByLimit: state.pausedByLimit,
    ),
  );

  void _setBottom({bool loadingMore = false, Object? bottomError, bool pausedByLimit = false}) => update(
    ShownFeedView(
      feed,
      loadingMore: loadingMore,
      bottomError: bottomError,
      hasUnrelatedPosts: state.hasUnrelatedPosts,
      filters: state.filters,
      mutedReposts: state.mutedReposts,
      selectedDate: state.selectedDate,
      pausedByLimit: pausedByLimit,
    ),
  );

  @override
  Future<void> destroy() async {
    _destroyed = true;
    await _storedSubscription?.cancel();
    await super.destroy();
  }
}

/// Keeps the list of a feed while its page is there, as the page draws it anew at each edit of the group.
class ShownFeedHolder {
  ShownFeedModel? _model;

  /// The list of the feed, made by [create] and opened the first time.
  ShownFeedModel open(ShownFeedModel Function() create) => _model ??= create()..open();

  void dispose() => _model?.destroy();
}
