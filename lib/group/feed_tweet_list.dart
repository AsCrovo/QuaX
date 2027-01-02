import 'dart:async';
import 'dart:math';

import 'package:flutter/rendering.dart';
import 'package:flutter_triple/flutter_triple.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pref/pref.dart';
import 'package:provider/provider.dart';
import 'package:quax/client/client.dart';
import 'package:quax/constants.dart';
import 'package:quax/generated/l10n.dart';
import 'package:quax/group/feed_refresh_controller.dart';
import 'package:quax/group/feed_scroll_controller.dart';
import 'package:quax/group/feed_chunk.dart';
import 'package:quax/group/refresh/background_refresh_error_cards.dart';
import 'package:quax/group/refresh/background_refresh_model.dart';
import 'package:quax/group/refresh/background_refresh_state.dart';
import 'package:quax/group/refresh/full_refresh_banner.dart';
import 'package:quax/group/refresh/full_refresh_progress.dart';
import 'package:quax/group/shown_feed_model.dart';
import 'package:quax/group/unrelated_tweets_warning.dart';
import 'package:quax/release_notes/release_notes_banner.dart';
import 'package:quax/release_notes/release_notes_model.dart';
import 'package:quax/sync/sync_client.dart';
import 'package:quax/sync/sync_controller.dart';
import 'package:quax/tweet/conversation.dart';
import 'package:quax/tweet/date_filter.dart';
import 'package:quax/tweet/date_filter_widgets.dart';
import 'package:quax/tweet/media_filter.dart';
import 'package:quax/tweet/media_filter_widgets.dart';
import 'package:quax/tweet/new_posts_pill.dart';
import 'package:quax/tweet/refresh_scroll_anchor.dart';
import 'package:quax/tweet/top_item.dart';
import 'package:quax/tweet/tweet_card_style.dart';
import 'package:quax/tweet/tweet_skeleton.dart';
import 'package:quax/ui/errors.dart';
import 'package:quax/ui/skeleton.dart';

/// How close to the bottom of the list the next page starts loading, in posts.
const _loadMoreAhead = 5;

const double _postsTopPadding = 4;

/// The list of a feed: its cache on screen, rebuilt by a pull, which first refreshes a part of the feed.
class FeedTweetList extends StatefulWidget {
  final ShownFeedModel model;
  final String emptyMessage;

  /// The post to open the list on, when the user keeps the feed position.
  final String? initialTopItem;
  final ValueChanged<String>? onTopItemChanged;
  final DateFilterStore? dateFilterStore;
  final DateJumpController? dateJumpController;
  final void Function(DateTime day)? onOpenRemoteDay;
  final VoidCallback? onOpenBackfill;
  final bool showDaySeparators;

  const FeedTweetList({
    super.key,
    required this.model,
    required this.emptyMessage,
    this.initialTopItem,
    this.onTopItemChanged,
    this.dateFilterStore,
    this.dateJumpController,
    this.onOpenRemoteDay,
    this.onOpenBackfill,
    this.showDaySeparators = true,
  });

  @override
  State<FeedTweetList> createState() => _FeedTweetListState();
}

class _FeedTweetListState extends State<FeedTweetList> {
  final GlobalKey<RefreshIndicatorState> _refreshKey = GlobalKey<RefreshIndicatorState>();
  final GlobalKey _aboveKey = GlobalKey();
  final GlobalKey _belowKey = GlobalKey();
  final GlobalKey _viewportKey = GlobalKey();
  final GlobalKey _topEdgeKey = GlobalKey();
  // The same widget for the same post, so that a page that loads does not rebuild the posts on screen
  final Expando<Widget> _posts = Expando();
  // A new key at each move of the anchor: the list kept would correct the scroll with the offsets of its old children
  Key _centerKey = UniqueKey();
  FeedRefreshController? _refreshController;
  FeedScrollController? _scrollController;
  DateJumpController? _dateJumpController;
  SyncController? _syncController;
  StreamSubscription<SyncRunResult>? _syncSub;
  bool _manualSyncInFlight = false;

  /// Index of the post laid out first, the newer ones above it built only once scrolled to.
  int _anchor = 0;
  final NewPostsTracker _newPostsTracker = NewPostsTracker();
  bool _visibilityCheckScheduled = false;
  bool _anchorPlaced = false;
  bool _showingProgressSnackBar = false;
  FullRefreshProgress? _fullRefreshProgress;
  RefreshCancelToken? _cancelToken;
  bool _cancellingFullRefresh = false;
  FeedFilterOptions? _lastFilters;
  MutedReposts? _lastMutedReposts;
  DateTime? _lastSelectedDate;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final scrollController = context.read<FeedScrollController?>();
    if (!identical(scrollController, _scrollController)) {
      _scrollController?.unregister(_scrollListToTop);
      _scrollController = scrollController?..register(_scrollListToTop);
    }
    final refreshController = context.read<FeedRefreshController?>();
    if (!identical(refreshController, _refreshController)) {
      _refreshController?.unregister(_showRefresh);
      _refreshController = refreshController?..register(_showRefresh);
    }
    final dateJump = widget.dateJumpController ?? readOptionalProvider<DateJumpController?>(context);
    if (!identical(dateJump, _dateJumpController)) {
      _dateJumpController?.unregister(_jumpToDate);
      _dateJumpController?.unregisterSheetOpener(_openDateSheet);
      _dateJumpController = dateJump
        ?..register(_jumpToDate)
        ..registerSheetOpener(_openDateSheet);
    }
    final syncController = readOptionalProvider<SyncController?>(context);
    if (!identical(syncController, _syncController)) {
      _syncSub?.cancel();
      _syncController = syncController;
      _syncSub = syncController?.syncCompleted.listen((result) {
        if (!mounted || _manualSyncInFlight || !syncController.isClientMode) return;
        unawaited(_applySyncedUpdate(result));
      });
    }
  }

  @override
  void dispose() {
    _cancelToken?.cancel();
    _syncSub?.cancel();
    _refreshController?.unregister(_showRefresh);
    _scrollController?.unregister(_scrollListToTop);
    _dateJumpController?.unregister(_jumpToDate);
    _dateJumpController?.unregisterSheetOpener(_openDateSheet);
    super.dispose();
  }

  Future<DayJumpMatch?> _jumpToDate(DateTime targetDay) async {
    final posts = widget.model.state.visiblePosts;
    final match = findFirstIndexForDay(posts, targetDay);
    if (match == null) return null;
    if (_newPostsTracker.count > 0) _newPostsTracker.clear();
    _moveAnchor(match.index);
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return match;
    final inner = _inner;
    if (inner != null && inner.hasClients) {
      inner.position.correctPixels(0);
    }
    return match;
  }

  Future<void> _openDateSheet() async {
    final dateStore = widget.dateFilterStore ?? readOptionalProvider<DateFilterStore?>(context);
    if (dateStore == null || !mounted) return;
    final view = widget.model.state;
    final days = availableLocalDays(view.displayFilteredPosts);
    final result = await showDateJumpSheet(
      context,
      availableDays: days,
      selectedDay: dateStore.selectedDay,
      canOpenRemote: widget.onOpenRemoteDay != null,
      onOpenBackfill: widget.onOpenBackfill,
    );
    if (!mounted) return;
    if (result == null) return;
    await handleDatePickResult(
      context,
      result,
      dateStore: dateStore,
      jumpController: _dateJumpController,
      onOpenRemoteDay: widget.onOpenRemoteDay,
      hasMore: view.feed.hasMore,
    );
  }

  /// Lays the list out from post [index], under a new center key.
  void _moveAnchor(int index) => setState(() {
    _anchor = index;
    _centerKey = UniqueKey();
  });

  /// A list opened on the post kept that never went back to the top jumps there. Tells whether it scrolled the list.
  Future<bool> _scrollListToTop() async {
    if (_anchor == 0 && _newPostsTracker.count == 0) return false;
    await _jumpToTop();
    return true;
  }

  ScrollController? get _inner {
    final inner = PrimaryScrollController.maybeOf(context);
    return inner != null && inner.hasClients ? inner : null;
  }

  bool _wasAtTop() {
    final inner = _inner;
    return _anchor == 0 && (inner == null || inner.position.pixels <= 1);
  }

  ScrollAnchorSnapshot? _captureAnchorSnapshot() {
    final posts = widget.model.state.visiblePosts;
    if (posts.isEmpty) return null;
    final viewport = _viewportKey.currentContext?.findRenderObject();
    if (viewport is RenderBox && viewport.attached) {
      final covering = topCoveringItem(
        viewport: viewport,
        anchor: _anchor,
        above: _aboveKey.currentContext?.findRenderObject(),
        below: _belowKey.currentContext?.findRenderObject(),
      );
      if (covering != null && covering.index >= 0 && covering.index < posts.length) {
        return ScrollAnchorSnapshot.fromPosts(posts, index: covering.index, pixelOffset: covering.pixelOffset);
      }
    }
    return ScrollAnchorSnapshot.fromPosts(posts, index: _anchor < posts.length ? _anchor : 0);
  }

  int? _currentTopVisibleIndex(List<TweetChain> posts) {
    final viewport = _viewportKey.currentContext?.findRenderObject();
    if (viewport is! RenderBox || !viewport.attached) return null;
    final covering = topCoveringItem(
      viewport: viewport,
      anchor: _anchor,
      above: _aboveKey.currentContext?.findRenderObject(),
      below: _belowKey.currentContext?.findRenderObject(),
    );
    if (covering == null || covering.index < 0 || covering.index >= posts.length) return null;
    return covering.index;
  }

  /// Lays the list out from its newest post again, without moving it.
  void _layOutFromTop() {
    final edge = _topEdgeKey.currentContext?.findRenderObject();
    final inner = _inner;
    if (_anchor == 0 || edge is! RenderSliver || inner == null) return;
    final pixels = inner.position.pixels;
    setState(() {
      _anchor = 0;
      _newPostsTracker.clear();
      _centerKey = UniqueKey();
    });
    // Set without a scroll, which would move the floating bar of the feed's NestedScrollView
    inner.position.correctPixels(pixels + edge.constraints.precedingScrollExtent);
  }

  /// Lays the list out from its newest post again once scrolled to its top, so that scrolling back up animates.
  void _layOutFromTopOnceThere(ScrollMetrics metrics) {
    final edge = _topEdgeKey.currentContext?.findRenderObject();
    if (edge is RenderSliver && metrics.pixels <= -edge.constraints.precedingScrollExtent) {
      _layOutFromTop();
    } else if (_anchor == 0 && _newPostsTracker.count > 0 && metrics.pixels <= 1) {
      setState(_newPostsTracker.clear);
    }
  }

  Future<void> _jumpToTop() async {
    if (_newPostsTracker.count > 0) setState(_newPostsTracker.clear);
    if (_anchor != 0) {
      _moveAnchor(0);
      // The top of the list moves with the anchor
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
    }
    final controller = _scrollController;
    if (controller != null && controller.hasClients) {
      controller.jumpTo(0);
      return;
    }
    final inner = _inner;
    if (inner != null && inner.hasClients) inner.jumpTo(0);
  }

  Future<void> _showRefresh() async => _refreshKey.currentState?.show();

  Future<({bool fellBackToLatest})> _rebuildFromCache({bool preservePosition = false}) async {
    final releaseNotes = context.read<ReleaseNotesModel?>();
    final result = await widget.model.rebuild(preservePosition: preservePosition);
    releaseNotes?.hide();
    return result;
  }

  /// Refreshes the feed: in sync-client mode pulls strictly from the collector server (zero direct X requests);
  /// otherwise refreshes all chunks serially or a single prioritized chunk, preserving reading position when enabled.
  Future<void> _pull() async {
    final sync = _syncController;
    if (sync != null && sync.isClientMode) {
      await _pullFromSync(sync);
      return;
    }
    if (_fullRefreshProgress?.isRunning == true) {
      _showSnackBar(L10n.of(context).refresh_all_chunks_already_running);
      return;
    }
    final refreshAll = readRefreshAllChunks(PrefService.of(context, listen: false));
    final refreshModel = context.read<BackgroundRefreshModel?>();
    final hashes = widget.model.feed.hashes;
    if (!refreshAll || hashes.length <= 1 || refreshModel == null) {
      await _pullSingle(refreshModel, hashes);
      return;
    }
    _startFullRefresh(refreshModel, hashes);
  }

  Future<void> _applySyncedUpdate(SyncRunResult result) async {
    final keepScroll = readKeepScrollOnRefresh(PrefService.of(context, listen: false));
    final shouldPreserve =
        keepScroll &&
        widget.model.state.selectedDate == null &&
        widget.model.state.feed.shown.isNotEmpty &&
        !_wasAtTop();
    final snapshot = shouldPreserve ? _captureAnchorSnapshot() : null;
    final rebuilt = await _rebuildFromCache(preservePosition: shouldPreserve);
    if (!mounted) return;
    if (shouldPreserve) {
      if (rebuilt.fellBackToLatest) {
        if (_newPostsTracker.count > 0) setState(_newPostsTracker.clear);
        await _jumpToTop();
        if (!mounted) return;
        _showFallbackHint();
      } else {
        _applyPreservedAnchor(
          snapshot,
          keepScroll: keepScroll,
          excludedNewKeys: result.backfillPostKeys,
          suppressNewPostsPill: result.addedRegularPosts == 0 && result.addedBackfillPosts > 0,
        );
      }
    }
  }

  Future<void> _pullFromSync(SyncController sync) async {
    final l10n = L10n.of(context);
    final keepScroll = readKeepScrollOnRefresh(PrefService.of(context, listen: false));
    final shouldPreserve =
        keepScroll &&
        widget.model.state.selectedDate == null &&
        widget.model.state.feed.shown.isNotEmpty &&
        !_wasAtTop();
    final snapshot = shouldPreserve ? _captureAnchorSnapshot() : null;
    _manualSyncInFlight = true;
    SyncRunResult? result;
    try {
      result = await sync.syncNow(respectThrottle: false);
    } finally {
      _manualSyncInFlight = false;
    }
    if (!mounted) return;
    if (result == null) {
      final error = sync.state.lastSyncError;
      _showSnackBar(error == null ? l10n.sync_missing_config_hint : l10n.sync_failed_with_error(error));
      return;
    }
    final rebuilt = await _rebuildFromCache(preservePosition: shouldPreserve);
    if (!mounted) return;
    if (shouldPreserve) {
      if (rebuilt.fellBackToLatest) {
        if (_newPostsTracker.count > 0) setState(_newPostsTracker.clear);
        await _jumpToTop();
        if (!mounted) return;
        _showFallbackHint();
      } else {
        _applyPreservedAnchor(
          snapshot,
          keepScroll: keepScroll,
          excludedNewKeys: result.backfillPostKeys,
          suppressNewPostsPill: result.isBackfillOnly,
        );
      }
    } else {
      if (_newPostsTracker.count > 0) setState(_newPostsTracker.clear);
      await _jumpToTop();
    }
    if (!mounted) return;
    if (result.truncated) {
      _showSnackBar(l10n.sync_warning_truncated);
    } else if (result.unmatchedChunkHashes.isNotEmpty && result.addedPosts == 0) {
      _showSnackBar(l10n.sync_warning_chunk_mismatch(result.unmatchedChunkHashes.length));
    } else if (result.gaps.isNotEmpty) {
      _showSnackBar(l10n.sync_warning_gaps(result.gaps.length));
    } else if (result.isBackfillOnly) {
      _showSnackBar(l10n.sync_backfill_synced_count(result.addedBackfillPosts));
    } else if (result.addedRegularPosts > 0) {
      _showSnackBar(l10n.sync_result_added(result.addedRegularPosts));
    } else {
      _showSnackBar(l10n.sync_up_to_date);
    }
  }

  Future<void> _pullSingle(BackgroundRefreshModel? refreshModel, Set<String> hashes) async {
    final keepScroll = readKeepScrollOnRefresh(PrefService.of(context, listen: false));
    final shouldPreserve = keepScroll && widget.model.state.selectedDate == null && !_wasAtTop();
    final snapshot = shouldPreserve ? _captureAnchorSnapshot() : null;
    final answered = await refreshModel?.refreshFeed(hashes) ?? true;
    if (!mounted) return;
    final rebuilt = await _rebuildFromCache(preservePosition: shouldPreserve);
    if (!mounted) return;
    final progress = refreshModel?.chunkRefreshProgress(hashes);
    if (shouldPreserve) {
      if (rebuilt.fellBackToLatest) {
        if (_newPostsTracker.count > 0) setState(_newPostsTracker.clear);
        await _jumpToTop();
        if (!mounted) return;
        _showFallbackHint();
      } else {
        _applyPreservedAnchor(snapshot, keepScroll: keepScroll);
        if (answered) _maybeShowRefreshProgressHint(progress);
      }
      if (!answered) _showRefreshFailedHint();
      return;
    }
    if (_newPostsTracker.count > 0) setState(_newPostsTracker.clear);
    await _jumpToTop();
    if (!answered) {
      await _showErrorCards();
    } else if (mounted) {
      _maybeShowRefreshProgressHint(progress);
    }
  }

  void _startFullRefresh(BackgroundRefreshModel refreshModel, Set<String> hashes) {
    if (refreshModel.isFullRefreshRunning) {
      _showSnackBar(L10n.of(context).refresh_all_chunks_already_running);
      return;
    }
    final keepScroll = readKeepScrollOnRefresh(PrefService.of(context, listen: false));
    final wasEmpty = widget.model.state.feed.shown.isEmpty;
    final shouldPreserve = keepScroll && widget.model.state.selectedDate == null && !wasEmpty && !_wasAtTop();
    final snapshot = shouldPreserve ? _captureAnchorSnapshot() : null;
    final token = RefreshCancelToken();
    _cancelToken = token;
    _cancellingFullRefresh = false;
    final initial = FullRefreshEstimator().start(hashes.length, now: DateTime.now());
    setState(() => _fullRefreshProgress = initial);
    unawaited(
      _runFullRefresh(
        refreshModel: refreshModel,
        hashes: hashes,
        token: token,
        keepScroll: keepScroll,
        wasEmpty: wasEmpty,
        shouldPreserve: shouldPreserve,
        snapshot: snapshot,
      ),
    );
  }

  Future<void> _runFullRefresh({
    required BackgroundRefreshModel refreshModel,
    required Set<String> hashes,
    required RefreshCancelToken token,
    required bool keepScroll,
    required bool wasEmpty,
    required bool shouldPreserve,
    required ScrollAnchorSnapshot? snapshot,
  }) async {
    var firstChunkShown = false;
    final result = await refreshModel.refreshAllChunks(
      hashes,
      cancelToken: token,
      onProgress: (progress) {
        if (!mounted || !progress.isRunning) return;
        setState(() => _fullRefreshProgress = progress);
      },
      onChunkCompleted: (progress) async {
        // Avoid leaving first-time empty feeds blank while remaining chunks load.
        if (wasEmpty && progress.completedChunks == 1 && !firstChunkShown && mounted) {
          firstChunkShown = true;
          await _rebuildFromCache(preservePosition: false);
        }
      },
    );
    if (!mounted) return;
    _cancelToken = null;
    _cancellingFullRefresh = false;
    setState(() => _fullRefreshProgress = null);

    if (result.completedChunks > 0) {
      final rebuilt = await _rebuildFromCache(preservePosition: shouldPreserve);
      if (!mounted) return;
      if (shouldPreserve) {
        if (rebuilt.fellBackToLatest) {
          if (_newPostsTracker.count > 0) setState(_newPostsTracker.clear);
          await _jumpToTop();
          if (!mounted) return;
          _showFallbackHint();
        } else {
          _applyPreservedAnchor(snapshot, keepScroll: keepScroll);
        }
      } else {
        if (_newPostsTracker.count > 0) setState(_newPostsTracker.clear);
        await _jumpToTop();
      }
    } else if (!shouldPreserve &&
        (result.stopReason == FullRefreshStopReason.rateLimited ||
            result.stopReason == FullRefreshStopReason.error)) {
      await _showErrorCards();
    }
    if (mounted) _showFullRefreshResultHint(result);
  }

  void _cancelFullRefresh() {
    final token = _cancelToken;
    if (token == null || _cancellingFullRefresh) return;
    token.cancel();
    setState(() => _cancellingFullRefresh = true);
  }

  void _showFullRefreshResultHint(FullRefreshProgress result) {
    if (result.totalChunks <= 0) return;
    final l10n = L10n.of(context);
    final message = switch (result.stopReason) {
      FullRefreshStopReason.completed => l10n.refresh_all_chunks_completed(result.completedChunks, result.totalChunks),
      FullRefreshStopReason.cancelled => l10n.refresh_all_chunks_cancelled(result.completedChunks, result.totalChunks),
      FullRefreshStopReason.rateLimited => l10n.refresh_all_chunks_rate_limited(
        result.completedChunks,
        result.totalChunks,
      ),
      FullRefreshStopReason.error || null => l10n.refresh_all_chunks_error(
        result.completedChunks,
        result.totalChunks,
      ),
    };
    _showSnackBar(message);
  }

  void _showSnackBar(String message) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.hideCurrentSnackBar();
    messenger?.showSnackBar(SnackBar(content: Text(message)));
  }

  void _maybeShowRefreshProgressHint(({int total, int remaining})? progress) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (progress == null || progress.total <= 1 || progress.remaining <= 0) {
      if (_showingProgressSnackBar) {
        _showingProgressSnackBar = false;
        messenger?.hideCurrentSnackBar();
      }
      return;
    }
    final done = progress.total - progress.remaining;
    _showingProgressSnackBar = true;
    messenger?.hideCurrentSnackBar();
    messenger?.showSnackBar(
      SnackBar(
        content: Text(
          L10n.of(context).refresh_chunks_progress(done, progress.total, progress.remaining),
        ),
      ),
    );
  }

  void _showFallbackHint() {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text(L10n.of(context).refresh_jumped_to_latest)),
    );
  }

  void _applyPreservedAnchor(
    ScrollAnchorSnapshot? snapshot, {
    required bool keepScroll,
    Set<String> excludedNewKeys = const {},
    bool suppressNewPostsPill = false,
  }) {
    final posts = widget.model.state.visiblePosts;
    if (posts.isEmpty) {
      _newPostsTracker.clear();
      setState(() {
        _anchor = 0;
        _centerKey = UniqueKey();
      });
      return;
    }
    final resolved = resolveRefreshAnchor(
      posts: posts,
      snapshot: snapshot,
      keepScrollOnRefresh: keepScroll,
      excludedNewKeys: excludedNewKeys,
    );
    final inner = _inner;
    if (!suppressNewPostsPill) {
      _newPostsTracker.recordRefresh(resolved, posts: posts);
    }
    setState(() {
      _anchor = resolved.index;
      _centerKey = UniqueKey();
    });
    if (inner != null && inner.hasClients) {
      inner.position.correctPixels(resolved.pixelOffset);
    }
  }

  void _showRefreshFailedHint() {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text(L10n.of(context).unable_to_load_the_tweets_for_the_feed)),
    );
  }

  Future<void> _showErrorCards() async {
    await WidgetsBinding.instance.endOfFrame;
    final inner = mounted ? _inner : null;
    inner?.jumpTo(inner.position.minScrollExtent);
  }

  bool _onScrollNotification(ScrollNotification notification) {
    if (notification.depth != 0) return false;
    if (notification is ScrollUpdateNotification) {
      _scheduleVisibleNewPostsUpdate();
    } else if (notification is ScrollEndNotification) {
      _layOutFromTopOnceThere(notification.metrics);
      _scheduleVisibleNewPostsUpdate();
      _reportTopItemLater();
    }
    return false;
  }

  void _scheduleVisibleNewPostsUpdate() {
    if (_visibilityCheckScheduled || _newPostsTracker.count <= 0) return;
    _visibilityCheckScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _visibilityCheckScheduled = false;
      if (!mounted || _newPostsTracker.count <= 0) return;
      final posts = widget.model.state.visiblePosts;
      final topVisibleIndex = _currentTopVisibleIndex(posts);
      if (topVisibleIndex == null) return;
      if (_newPostsTracker.markVisible(posts: posts, topVisibleIndex: topVisibleIndex)) {
        setState(() {});
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  /// Tells the post at the top once the list is laid out.
  void _reportTopItemLater() {
    final viewport = _viewportKey.currentContext?.findRenderObject();
    if (widget.onTopItemChanged == null || viewport is! RenderBox) return;
    WidgetsBinding.instance.addPostFrameCallback((_) => _reportTopItem(viewport));
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _reportTopItem(RenderBox viewport) {
    if (!mounted || !viewport.attached) return;
    final index = topItemIndex(
      viewport: viewport,
      anchor: _anchor,
      above: _aboveKey.currentContext?.findRenderObject(),
      below: _belowKey.currentContext?.findRenderObject(),
    );
    final posts = widget.model.state.visiblePosts;
    if (index != null && index < posts.length) widget.onTopItemChanged?.call(posts[index].tweets.first.idStr!);
  }

  @override
  Widget build(BuildContext context) {
    return ScopedBuilder<ShownFeedModel, ShownFeedView>(
      store: widget.model,
      onState: (context, view) => FadeFromSkeleton(loading: view.feed.shown.isEmpty, child: _content(view)),
    );
  }

  Widget _content(ShownFeedView view) {
    // The list opens once it is built from the cache
    if (view.feed.generation == 0) return const TweetsSkeletonPage();
    final filtersChanged =
        (_lastFilters != null && _lastFilters != view.filters) ||
        (_lastMutedReposts != null && _lastMutedReposts != view.mutedReposts) ||
        _lastSelectedDate != view.selectedDate;
    if (filtersChanged) {
      _anchor = 0;
      _newPostsTracker.clear();
      _centerKey = UniqueKey();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _scrollController != null && _scrollController!.hasClients) {
          _scrollController!.jumpTo(0);
        }
      });
    }
    _lastFilters = view.filters;
    _lastMutedReposts = view.mutedReposts;
    _lastSelectedDate = view.selectedDate;
    _placeAnchorOnce(view.visiblePosts);
    final selectedDate = view.selectedDate;
    final dateStore = widget.dateFilterStore;
    final list = Stack(
      children: [
        RefreshIndicator(
          key: _refreshKey,
          onRefresh: _pull,
          child: NotificationListener<ScrollNotification>(
            onNotification: _onScrollNotification,
            child: _scrollView(view),
          ),
        ),
        if (_newPostsTracker.count > 0)
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: NewPostsPill(
              count: _newPostsTracker.count,
              timeoutSeconds: readNewPostsPillTimeoutSeconds(PrefService.of(context)),
              batchId: _newPostsTracker.batchId,
              onTap: _jumpToTop,
              onDismiss: () => setState(_newPostsTracker.clear),
            ),
          ),
      ],
    );
    final fullProgress = _fullRefreshProgress;
    final showBanner = fullProgress != null && fullProgress.isRunning && fullProgress.totalChunks > 1;
    return Column(
      children: [
        if (showBanner)
          FullRefreshProgressBanner(
            progress: fullProgress,
            cancelling: _cancellingFullRefresh,
            onCancel: _cancelFullRefresh,
          ),
        if (selectedDate != null)
          ActiveDateFilterBar(
            selectedDay: selectedDate,
            disableNextDay: !selectedDate.isBefore(localDayOf(DateTime.now())),
            onPreviousDay: () => (dateStore != null
                ? dateStore.shiftDay(-1)
                : widget.model.setSelectedDate(shiftLocalDay(selectedDate, -1))),
            onNextDay: () => (dateStore != null
                ? dateStore.shiftDay(1)
                : widget.model.setSelectedDate(shiftLocalDay(selectedDate, 1))),
            onPickDate: _openDateSheet,
            onOpenRemote: widget.onOpenRemoteDay != null ? () => widget.onOpenRemoteDay!(selectedDate) : null,
            onClear: () => (dateStore != null ? dateStore.clear() : widget.model.setSelectedDate(null)),
          ),
        Expanded(child: list),
      ],
    );
  }

  /// Opens the list on the post kept, or at the top when it is no longer listed.
  void _placeAnchorOnce(List<TweetChain> posts) {
    if (_anchorPlaced) return;
    _anchorPlaced = true;
    _anchor = max(0, posts.indexWhere((chain) => chain.tweets.first.idStr == widget.initialTopItem));
  }

  Widget _scrollView(ShownFeedView view) {
    final posts = view.visiblePosts;
    if (posts.isEmpty) {
      final selectedDate = view.selectedDate;
      if (selectedDate != null) {
        final days = availableLocalDays(view.displayFilteredPosts);
        final adjacent = adjacentLocalDays(days, selectedDate);
        final dateStore = widget.dateFilterStore;
        return CustomScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          slivers: [
            SliverToBoxAdapter(child: BackgroundRefreshErrorCards(chunks: widget.model.chunks)),
            SliverFillRemaining(
              hasScrollBody: false,
              child: Center(
                child: EmptyDateNotice(
                  selectedDay: selectedDate,
                  previousAvailableDay: adjacent.previous,
                  nextAvailableDay: adjacent.next,
                  onSelectDay: (day) => dateStore != null ? dateStore.selectDay(day) : widget.model.setSelectedDate(day),
                  onOpenRemote: widget.onOpenRemoteDay != null ? () => widget.onOpenRemoteDay!(selectedDate) : null,
                  onLoadMore: view.feed.hasMore && !view.loadingMore ? widget.model.loadMore : null,
                  onClear: () => dateStore != null ? dateStore.clear() : widget.model.setSelectedDate(null),
                ),
              ),
            ),
          ],
        );
      }
      if (view.hasActiveFilters && view.feed.shown.isNotEmpty) {
        if (view.feed.hasMore && !view.pausedByLimit && !view.loadingMore && view.bottomError == null) {
          WidgetsBinding.instance.addPostFrameCallback((_) => widget.model.loadMore());
        }
        return _FilteredEmptyFeed(view: view, chunks: widget.model.chunks, onLoadMore: widget.model.loadMore);
      }
      return _EmptyFeed(view: view, chunks: widget.model.chunks, emptyMessage: widget.emptyMessage);
    }
    // The list can shrink before the anchor is reset
    final anchor = _anchor < posts.length ? _anchor : 0;
    final warnUnrelated =
        view.hasUnrelatedPosts &&
        !(PrefService.of(context).get<bool>(optionDisableWarningsForUnrelatedPostsInFeed) ?? false);
    final top = [
      if (warnUnrelated) const SliverToBoxAdapter(child: UnrelatedTweetsWarning()),
      const SliverToBoxAdapter(child: ReleaseNotesBanner()),
      // Above the newest post only, so that the list keeps its heights when laid out from another post
      const SliverToBoxAdapter(child: SizedBox(height: _postsTopPadding)),
    ];
    return CustomScrollView(
      key: _viewportKey,
      // Everything before the center is laid out above it: the cards of errors show up without moving the posts
      center: _centerKey,
      physics: const AlwaysScrollableScrollPhysics(),
      slivers: [
        SliverToBoxAdapter(child: BackgroundRefreshErrorCards(chunks: widget.model.chunks)),
        if (anchor > 0) ...[
          SliverToBoxAdapter(key: _topEdgeKey),
          ...top,
          SliverList.builder(
            key: _aboveKey,
            itemCount: anchor,
            itemBuilder: (context, index) => _post(posts, anchor - 1 - index, anchor: anchor),
          ),
        ],
        SliverMainAxisGroup(
          key: _centerKey,
          slivers: [
            if (anchor == 0) ...top,
            SliverPadding(
              padding: EdgeInsets.only(bottom: MediaQuery.paddingOf(context).bottom),
              sliver: SliverList.builder(
                key: _belowKey,
                itemCount: posts.length - anchor + 1,
                itemBuilder: (context, index) => _below(view, anchor + index, anchor: anchor),
              ),
            ),
          ],
        ),
      ],
    );
  }

  /// The post at [index], or the bottom of the list past the last one.
  Widget _below(ShownFeedView view, int index, {required int anchor}) {
    final posts = view.visiblePosts;
    if (index >= posts.length - _loadMoreAhead &&
        view.feed.hasMore &&
        view.bottomError == null &&
        !view.pausedByLimit &&
        view.selectedDate == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => widget.model.loadMore());
    }
    if (index < posts.length) return _post(posts, index, anchor: anchor);
    return _BottomOfFeed(view: view, onRetry: widget.model.loadMore);
  }

  Widget _post(List<TweetChain> posts, int index, {required int anchor}) {
    // Keep the anchor post flush at the viewport top by putting its day divider at the end of item anchor - 1.
    final leadingDay = widget.showDaySeparators &&
            !(anchor > 0 && index == anchor) &&
            shouldShowDaySeparator(posts, index)
        ? chainPrimaryLocalDay(posts[index])
        : null;
    final trailingAnchorDay = widget.showDaySeparators &&
            anchor > 0 &&
            index == anchor - 1 &&
            shouldShowDaySeparator(posts, anchor)
        ? chainPrimaryLocalDay(posts[anchor])
        : null;
    return Column(
      children: [
        if (leadingDay != null) DaySeparatorHeader(day: leadingDay),
        _conversation(posts[index]),
        if (index < posts.length - 1) const TweetSeparator(),
        if (trailingAnchorDay != null) DaySeparatorHeader(day: trailingAnchorDay),
      ],
    );
  }

  Widget _conversation(TweetChain chain) =>
      _posts[chain] ??= TweetConversation(id: chain.id, tweets: chain.tweets, username: null, isPinned: chain.isPinned);
}

/// The loading or the error of the next page, at the bottom of the list.
class _BottomOfFeed extends StatelessWidget {
  final ShownFeedView view;
  final VoidCallback onRetry;

  const _BottomOfFeed({required this.view, required this.onRetry});

  @override
  Widget build(BuildContext context) {
    final error = view.bottomError;
    if (error != null) {
      return ErrorCard(
        error: error,
        stackTrace: null,
        prefix: (l10n) => l10n.unable_to_load_the_next_page_of_tweets,
        onRetry: onRetry,
      );
    }
    if (view.loadingMore) {
      return const Column(children: [TweetSeparator(), NextTweetsSkeleton()]);
    }
    if (view.hasActiveFilters && view.pausedByLimit && view.feed.hasMore) {
      return MediaFilterNotice(
        filters: view.noticeFilters,
        hiddenCount: view.hiddenCount,
        hasMore: view.feed.hasMore,
        pausedByLimit: view.pausedByLimit,
        onLoadMore: onRetry,
      );
    }
    return const SizedBox.shrink();
  }
}

class _FilteredEmptyFeed extends StatelessWidget {
  final ShownFeedView view;
  final List<FeedChunk> chunks;
  final VoidCallback onLoadMore;

  const _FilteredEmptyFeed({required this.view, required this.chunks, required this.onLoadMore});

  @override
  Widget build(BuildContext context) {
    return CustomScrollView(
      physics: const AlwaysScrollableScrollPhysics(),
      slivers: [
        SliverToBoxAdapter(child: BackgroundRefreshErrorCards(chunks: chunks)),
        if (view.bottomError != null)
          SliverToBoxAdapter(
            child: ErrorCard(
              error: view.bottomError!,
              stackTrace: null,
              prefix: (l10n) => l10n.unable_to_load_the_next_page_of_tweets,
              onRetry: onLoadMore,
            ),
          )
        else if (view.loadingMore)
          const SliverFillRemaining(child: TweetsSkeletonPage())
        else
          SliverFillRemaining(
            hasScrollBody: false,
            child: Center(
              child: MediaFilterNotice(
                filters: view.noticeFilters,
                hiddenCount: view.hiddenCount,
                hasMore: view.feed.hasMore,
                pausedByLimit: view.pausedByLimit,
                onLoadMore: onLoadMore,
              ),
            ),
          ),
      ],
    );
  }
}

/// An empty list: the errors of the refresh, or the loading while a chunk is still to load, or a message.
class _EmptyFeed extends StatelessWidget {
  final ShownFeedView view;
  final List<FeedChunk> chunks;
  final String emptyMessage;

  const _EmptyFeed({required this.view, required this.chunks, required this.emptyMessage});

  @override
  Widget build(BuildContext context) {
    final sync = readOptionalProvider<SyncController?>(context);
    if (sync != null && sync.isClientMode) {
      return ScopedBuilder<SyncController, SyncControllerState>(
        store: sync,
        onState: (context, syncState) => _syncContent(context, sync, syncState),
      );
    }
    final refresh = context.read<BackgroundRefreshModel?>();
    if (refresh == null) return _content(context, const BackgroundRefreshState());
    return ScopedBuilder<BackgroundRefreshModel, BackgroundRefreshState>(
      // The builder keeps its content until the store changes, even for other chunks
      key: ValueKey(view.feed.hashes.join()),
      store: refresh,
      onState: (context, state) => _content(context, state),
    );
  }

  Widget _syncContent(BuildContext context, SyncController sync, SyncControllerState syncState) {
    final l10n = L10n.of(context);
    final colors = Theme.of(context).colorScheme;
    return CustomScrollView(
      physics: const AlwaysScrollableScrollPhysics(),
      slivers: [
        if (syncState.syncing)
          const SliverFillRemaining(child: TweetsSkeletonPage())
        else
          SliverFillRemaining(
            hasScrollBody: false,
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.sync_rounded, size: 44, color: colors.primary),
                    const SizedBox(height: 12),
                    Text(emptyMessage, textAlign: TextAlign.center),
                    if (syncState.lastSyncError != null) ...[
                      const SizedBox(height: 8),
                      Text(
                        syncState.lastSyncError!,
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(color: colors.error),
                      ),
                    ],
                    const SizedBox(height: 16),
                    FilledButton.tonalIcon(
                      onPressed: () => unawaited(sync.syncNow()),
                      icon: const Icon(Icons.sync),
                      label: Text(l10n.sync_now),
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _content(BuildContext context, BackgroundRefreshState refresh) {
    final hashes = view.feed.hashes;
    final failed =
        refresh.guestError != null || refresh.accountErrors.isNotEmpty || hashes.any(refresh.chunkErrors.containsKey);
    final loading = refresh.toLoad?.any(hashes.contains) ?? true;
    return CustomScrollView(
      physics: const AlwaysScrollableScrollPhysics(),
      slivers: [
        if (failed)
          SliverToBoxAdapter(child: BackgroundRefreshErrorCards(chunks: chunks))
        else if (loading)
          const SliverFillRemaining(child: TweetsSkeletonPage())
        else
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Text(emptyMessage, textAlign: TextAlign.center),
            ),
          ),
      ],
    );
  }
}
