import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';
import 'package:infinite_scroll_pagination/infinite_scroll_pagination.dart';
import 'package:pref/pref.dart';
import 'package:provider/provider.dart';
import 'package:quax/client/client.dart';
import 'package:quax/generated/l10n.dart';
import 'package:quax/group/feed_refresh_controller.dart';
import 'package:quax/group/feed_scroll_controller.dart';
import 'package:quax/release_notes/release_notes_model.dart';
import 'package:quax/release_notes/release_notes_banner.dart';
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
import 'package:quax/ui/paged_results.dart';
import 'package:quax/ui/skeleton.dart';
import 'package:quax/utils/paging.dart';

typedef TweetPageResult = ({List<TweetChain> chains, String? nextCursor});
typedef TweetPageLoader = Future<TweetPageResult> Function(String? cursor);

/// Result of [TweetFeedController.softRefresh].
class SoftRefreshResult {
  final bool succeeded;
  final int newItemsAbove;
  final bool fellBackToLatest;

  const SoftRefreshResult({
    required this.succeeded,
    this.newItemsAbove = 0,
    this.fellBackToLatest = false,
  });
}

/// Owns a [CursorPagingController] for cursor-paginated tweet chains, bridging
/// it onto the app's `(chains, nextCursor)` loaders.
///
/// [PagingController] takes its fetch callback at construction, yet several
/// feeds create the controller away from the loader. So the loader lives in a
/// rebindable field that [PaginatedTweetList] sets on mount.
class TweetFeedController {
  late final CursorPagingController<String, TweetChain> _paging;
  TweetPageLoader? _loader;

  /// Error of the last soft refresh when it failed while tweets were shown, kept apart from the paging error so that
  /// it is displayed above the tweets and does not block the next pages
  final ValueNotifier<PagingError?> refreshError = ValueNotifier(null);

  /// Error of the part of the last page that could not be loaded while the rest could, shown above the tweets. Set by
  /// the search
  final ValueNotifier<PagingError?> partialError = ValueNotifier(null);

  /// Active instant client-side display filters ("Images only" / "Hide reposts").
  final ValueNotifier<FeedFilterOptions> filters = ValueNotifier(FeedFilterOptions.none);

  /// Users whose pure reposts are hidden locally across all feeds and profiles.
  final ValueNotifier<MutedReposts> mutedReposts = ValueNotifier(MutedReposts.empty);

  /// Active in-memory-only local calendar day filter ("Only this day").
  final ValueNotifier<DateTime?> selectedDate = ValueNotifier(null);

  /// Mirrors [filters.value.onlyMedia] for existing listeners.
  final ValueNotifier<bool> onlyMedia = ValueNotifier(false);
  final ValueNotifier<int> hiddenCount = ValueNotifier(0);
  final ValueNotifier<bool> pausedByLimit = ValueNotifier(false);
  final ValueNotifier<bool> loadingMoreFiltered = ValueNotifier(false);

  /// When set on a profile timeline, hiding this owner's reposts filters every pure repost
  /// on the timeline even if the response omits the outer `tweet.user`.
  final MutedRepostUser? profileRepostOwner;

  List<TweetChain> _rawItems = [];
  String? _rawNextCursor;
  bool _rawHasFetched = false;

  TweetFeedController({this.profileRepostOwner}) {
    _paging = CursorPagingController<String, TweetChain>(_fetch);
  }

  PagingController<int, TweetChain> get controller => _paging.pagingController;

  set loader(TweetPageLoader loader) => _loader = loader;

  bool get hasFetched => controller.value.hasFetched;

  bool get rawHasMore => _rawNextCursor != null;

  bool get hasRawItems => _rawItems.isNotEmpty;

  List<TweetChain> get rawItems => List.unmodifiable(_rawItems);

  /// Raw items matching display filters (Images only / Hide reposts / muted reposts) before date projection.
  List<TweetChain> get displayFilteredRawItems => _hasActiveDisplayFilters
      ? _rawItems.where(_matchesDisplayFilters).toList()
      : List<TweetChain>.of(_rawItems);

  List<TweetChain> get items => controller.items;

  /// Toggles the local "Images only" projection without losing already-fetched raw posts.
  void setOnlyMedia(bool enabled) => setFilters(filters.value.copyWith(onlyMedia: enabled));

  /// Toggles the local "Hide reposts" projection without losing already-fetched raw posts.
  void setHideReposts(bool enabled) => setFilters(filters.value.copyWith(hideReposts: enabled));

  bool get _isProfileOwnerMuted {
    final owner = profileRepostOwner;
    return owner != null && mutedReposts.value.containsUser(idStr: owner.idStr, screenName: owner.screenName);
  }

  bool get hasActiveDateFilter => selectedDate.value != null;

  bool get _hasActiveDisplayFilters {
    if (filters.value.isActive) return true;
    if (profileRepostOwner != null) return _isProfileOwnerMuted;
    return mutedReposts.value.isNotEmpty;
  }

  /// Whether any feed toggle, per-user repost mute, or local day filter is currently active.
  bool get hasActiveFilters => _hasActiveDisplayFilters || hasActiveDateFilter;

  FeedFilterOptions get _effectiveFilters =>
      _isProfileOwnerMuted ? filters.value.copyWith(hideReposts: true) : filters.value;

  MutedReposts get _effectiveMutedReposts =>
      profileRepostOwner != null ? MutedReposts.empty : mutedReposts.value;

  /// Effective filter flags for empty-state and hidden-count notice copy.
  FeedFilterOptions get noticeFilters => FeedFilterOptions(
    onlyMedia: filters.value.onlyMedia,
    hideReposts: filters.value.hideReposts || _isProfileOwnerMuted || (profileRepostOwner == null && mutedReposts.value.isNotEmpty),
  );

  bool _matchesDisplayFilters(TweetChain chain) => chainMatchesFeedFilters(
    chain,
    _effectiveFilters,
    mutedReposts: _effectiveMutedReposts,
  );

  bool _matchesChain(TweetChain chain) {
    final day = selectedDate.value;
    if (day != null && !chainMatchesLocalDay(chain, day)) return false;
    return _matchesDisplayFilters(chain);
  }

  void _reprojectLoadedItems() {
    pausedByLimit.value = false;
    if (!_rawHasFetched) return;
    final projected = hasActiveFilters
        ? _rawItems.where(_matchesChain).toList()
        : List<TweetChain>.of(_rawItems);
    hiddenCount.value = hasActiveFilters ? _rawItems.length - projected.length : 0;
    // Never auto-paginate while viewing a single day; manual resume stays available via rawHasMore.
    _paging.replaceFirstPage(projected, hasActiveDateFilter ? null : _rawNextCursor);
  }

  /// Updates the in-memory-only local calendar day filter without losing already-fetched raw posts.
  void setSelectedDate(DateTime? day) {
    final normalized = day == null ? null : localDayOf(day);
    if (selectedDate.value == normalized) return;
    selectedDate.value = normalized;
    _reprojectLoadedItems();
  }

  /// Updates local display filters without losing already-fetched raw posts.
  void setFilters(FeedFilterOptions next) {
    if (filters.value == next) return;
    filters.value = next;
    onlyMedia.value = next.onlyMedia;
    _reprojectLoadedItems();
  }

  /// Updates per-user muted reposts without losing already-fetched raw posts.
  void setMutedReposts(MutedReposts next) {
    if (mutedReposts.value == next) return;
    mutedReposts.value = next;
    _reprojectLoadedItems();
  }

  Future<CursorPage<String, TweetChain>> _fetch(String? cursor) async {
    if (cursor == null) {
      _rawItems = [];
      _rawNextCursor = null;
      _rawHasFetched = false;
      hiddenCount.value = 0;
      pausedByLimit.value = false;
    }
    if (hasActiveFilters && !hasActiveDateFilter) {
      final bounded = await fetchBoundedMediaPage(
        cursor: cursor,
        fetchPage: _loader!,
        matches: _matchesChain,
      );
      _rawItems.addAll(bounded.rawItems);
      _rawNextCursor = bounded.nextCursor;
      _rawHasFetched = true;
      hiddenCount.value += bounded.hiddenCount;
      pausedByLimit.value = bounded.pausedByLimit;
      return (items: bounded.matchedItems, nextCursor: bounded.pausedByLimit ? null : bounded.nextCursor);
    }
    final result = await _loader!(cursor);
    final next = result.nextCursor;
    final resolvedNext = _isLastPage(result.chains, next, cursor) ? null : next;
    _rawItems.addAll(result.chains);
    _rawNextCursor = resolvedNext;
    _rawHasFetched = true;
    if (hasActiveDateFilter) {
      final matched = result.chains.where(_matchesChain).toList();
      hiddenCount.value += result.chains.length - matched.length;
      return (items: matched, nextCursor: null);
    }
    return (items: result.chains, nextCursor: resolvedNext);
  }

  /// Continues loading up to [maxAutoPagesPerLoad] more pages after filtering paused or emptied the view.
  Future<void> resumeFilteredLoad() async {
    final loader = _loader;
    if (loader == null || !rawHasMore || loadingMoreFiltered.value) return;
    loadingMoreFiltered.value = true;
    pausedByLimit.value = false;
    try {
      final bounded = await fetchBoundedMediaPage(
        cursor: _rawNextCursor,
        fetchPage: loader,
        matches: _matchesChain,
      );
      _rawItems.addAll(bounded.rawItems);
      _rawNextCursor = bounded.nextCursor;
      hiddenCount.value += bounded.hiddenCount;
      pausedByLimit.value = bounded.pausedByLimit;
      _paging.appendPage(
        bounded.matchedItems,
        (bounded.pausedByLimit || hasActiveDateFilter) ? null : bounded.nextCursor,
      );
    } catch (e, stackTrace) {
      _paging.setError(e, stackTrace);
    } finally {
      loadingMoreFiltered.value = false;
    }
  }

  // Pagination ends on an empty page, a missing/blank cursor, or a cursor that
  // didn't advance (which would otherwise loop forever).
  bool _isLastPage(List<TweetChain> chains, String? next, String? cursor) =>
      chains.isEmpty || next == null || next.isEmpty || next == cursor;

  /// Reloads the first page and replaces (or prepend-merges when [preservePosition] is true)
  /// the items in place, *without* resetting to the first-page spinner the way
  /// [PagingController.refresh] does.
  Future<SoftRefreshResult> softRefresh({bool preservePosition = false}) async {
    final hadNextPage = controller.value.hasNextPage;
    // A next page loaded during the refresh would follow the old first page.
    // Before the first page, the spinner only shows while hasNextPage is true.
    if (hasFetched) controller.value = controller.value.copyWith(hasNextPage: false);
    final oldRawItems = List<TweetChain>.of(_rawItems);
    final oldRawNextCursor = _rawNextCursor;
    final oldVisibleItems = List<TweetChain>.of(items);
    final shouldMerge = preservePosition && !hasActiveDateFilter && oldRawItems.isNotEmpty;
    try {
      final List<TweetChain> incomingRaw;
      String? incomingNextCursor;
      bool incomingPausedByLimit = false;
      if (hasActiveFilters && !hasActiveDateFilter) {
        final bounded = await fetchBoundedMediaPage(
          cursor: null,
          fetchPage: _loader!,
          matches: _matchesChain,
        );
        incomingRaw = bounded.rawItems;
        incomingNextCursor = bounded.nextCursor;
        incomingPausedByLimit = bounded.pausedByLimit;
      } else {
        final result = await _loader!(null);
        final next = result.nextCursor;
        incomingRaw = result.chains;
        incomingNextCursor = _isLastPage(result.chains, next, null) ? null : next;
      }

      if (shouldMerge) {
        final merge = prependMergeChains(existing: oldRawItems, incoming: incomingRaw);
        if (merge.overlapped) {
          _rawItems = merge.merged;
          _rawNextCursor = oldRawNextCursor;
          _rawHasFetched = true;
          final projected = hasActiveFilters
              ? _rawItems.where(_matchesChain).toList()
              : List<TweetChain>.of(_rawItems);
          hiddenCount.value = hasActiveFilters ? _rawItems.length - projected.length : 0;
          pausedByLimit.value = incomingPausedByLimit && projected.length == oldVisibleItems.length;
          _paging.replaceFirstPage(projected, pausedByLimit.value ? null : _rawNextCursor);
          refreshError.value = null;
          return SoftRefreshResult(
            succeeded: true,
            newItemsAbove: merge.prependedCount,
            fellBackToLatest: false,
          );
        }
        _rawItems = List<TweetChain>.of(incomingRaw);
        _rawNextCursor = incomingNextCursor;
        _rawHasFetched = true;
        final projected = hasActiveFilters
            ? _rawItems.where(_matchesChain).toList()
            : List<TweetChain>.of(_rawItems);
        hiddenCount.value = hasActiveFilters ? _rawItems.length - projected.length : 0;
        pausedByLimit.value = incomingPausedByLimit;
        _paging.replaceFirstPage(projected, pausedByLimit.value ? null : _rawNextCursor);
        refreshError.value = null;
        return const SoftRefreshResult(succeeded: true, fellBackToLatest: true);
      }

      _rawItems = List<TweetChain>.of(incomingRaw);
      _rawNextCursor = incomingNextCursor;
      _rawHasFetched = true;
      final projected = hasActiveFilters
          ? _rawItems.where(_matchesChain).toList()
          : List<TweetChain>.of(_rawItems);
      hiddenCount.value = hasActiveFilters ? _rawItems.length - projected.length : 0;
      pausedByLimit.value = incomingPausedByLimit;
      _paging.replaceFirstPage(projected, (pausedByLimit.value || hasActiveDateFilter) ? null : _rawNextCursor);
      refreshError.value = null;
      return const SoftRefreshResult(succeeded: true);
    } catch (e, stackTrace) {
      controller.value = controller.value.copyWith(hasNextPage: hadNextPage);
      if (hasFetched) {
        refreshError.value = PagingError(e, stackTrace);
      } else {
        _paging.setError(e, stackTrace);
      }
      return const SoftRefreshResult(succeeded: false);
    }
  }

  void dispose() {
    _paging.dispose();
    refreshError.dispose();
    partialError.dispose();
    filters.dispose();
    mutedReposts.dispose();
    selectedDate.dispose();
    onlyMedia.dispose();
    hiddenCount.dispose();
    pausedByLimit.dispose();
    loadingMoreFiltered.dispose();
  }
}

/// Shared paginated tweet list used by the For-you feed, the search, the
/// communities and the lists. Shows the pages of a [TweetFeedController] in a
/// `PagedSliverList`, with error and empty widgets.
///
/// The controller's lifecycle (creation, disposal, cross-mount caching) stays
/// at the call site — this widget only binds the loader.
class PaginatedTweetList extends StatefulWidget {
  final TweetFeedController feed;
  final TweetPageLoader loadPage;
  final String? username;
  final Future<void> Function()? onRefresh;
  final ErrorPrefix firstPageErrorPrefix;
  final ErrorPrefix newPageErrorPrefix;
  final String emptyMessage;
  final String? errorScreenName;
  final bool showReleaseNotes;
  final DateFilterStore? dateFilterStore;
  final DateJumpController? dateJumpController;
  final void Function(DateTime day)? onOpenRemoteDay;
  final bool showDaySeparators;

  const PaginatedTweetList({
    super.key,
    required this.feed,
    required this.loadPage,
    required this.username,
    required this.firstPageErrorPrefix,
    required this.newPageErrorPrefix,
    required this.emptyMessage,
    this.errorScreenName,
    this.showReleaseNotes = true,
    this.onRefresh,
    this.dateFilterStore,
    this.dateJumpController,
    this.onOpenRemoteDay,
    this.showDaySeparators = true,
  });

  @override
  State<PaginatedTweetList> createState() => _PaginatedTweetListState();
}

class _PaginatedTweetListState extends State<PaginatedTweetList> {
  static const int _loadMoreAhead = 5;

  final GlobalKey<RefreshIndicatorState> _refreshKey = GlobalKey<RefreshIndicatorState>();
  final GlobalKey _viewportKey = GlobalKey();
  final GlobalKey _aboveKey = GlobalKey();
  final GlobalKey _belowKey = GlobalKey();
  final GlobalKey _pagedPaddingKey = GlobalKey();
  final GlobalKey _topEdgeKey = GlobalKey();
  Key _centerKey = UniqueKey();
  FeedRefreshController? _refreshController;
  FeedScrollController? _scrollController;
  DateJumpController? _dateJumpController;
  // The same widget for the same post, so that a page that loads does not rebuild the posts on screen
  final Expando<Widget> _posts = Expando();

  int _anchor = 0;
  final NewPostsTracker _newPostsTracker = NewPostsTracker();
  bool _visibilityCheckScheduled = false;
  FeedFilterOptions? _lastFilters;
  MutedReposts? _lastMutedReposts;
  DateTime? _lastSelectedDate;

  PagingController<int, TweetChain> get _controller => widget.feed.controller;

  void _attachFeed(TweetFeedController feed) {
    feed.controller.addListener(_onControllerChanged);
    feed.refreshError.addListener(_onControllerChanged);
    feed.partialError.addListener(_onControllerChanged);
    feed.filters.addListener(_onControllerChanged);
    feed.mutedReposts.addListener(_onControllerChanged);
    feed.selectedDate.addListener(_onControllerChanged);
    feed.onlyMedia.addListener(_onControllerChanged);
    feed.hiddenCount.addListener(_onControllerChanged);
    feed.pausedByLimit.addListener(_onControllerChanged);
    feed.loadingMoreFiltered.addListener(_onControllerChanged);
  }

  void _detachFeed(TweetFeedController feed) {
    feed.controller.removeListener(_onControllerChanged);
    feed.refreshError.removeListener(_onControllerChanged);
    feed.partialError.removeListener(_onControllerChanged);
    feed.filters.removeListener(_onControllerChanged);
    feed.mutedReposts.removeListener(_onControllerChanged);
    feed.selectedDate.removeListener(_onControllerChanged);
    feed.onlyMedia.removeListener(_onControllerChanged);
    feed.hiddenCount.removeListener(_onControllerChanged);
    feed.pausedByLimit.removeListener(_onControllerChanged);
    feed.loadingMoreFiltered.removeListener(_onControllerChanged);
  }

  @override
  void initState() {
    super.initState();
    widget.feed.loader = widget.loadPage;
    _lastFilters = widget.feed.filters.value;
    _lastMutedReposts = widget.feed.mutedReposts.value;
    _lastSelectedDate = widget.feed.selectedDate.value;
    _attachFeed(widget.feed);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final dateJump = widget.dateJumpController ?? _readOrNull<DateJumpController?>();
    if (!identical(dateJump, _dateJumpController)) {
      _dateJumpController?.unregister(_jumpToDate);
      _dateJumpController?.unregisterSheetOpener(_openDateSheet);
      _dateJumpController = dateJump
        ?..register(_jumpToDate)
        ..registerSheetOpener(_openDateSheet);
    }
    // Only feeds that support pull-to-refresh expose their refresh and anchor scroll-to-top to the app-bar buttons
    if (widget.onRefresh == null) return;
    final refreshController = _readOrNull<FeedRefreshController>();
    if (!identical(refreshController, _refreshController)) {
      _refreshController?.unregister(_showRefresh);
      _refreshController = refreshController?..register(_showRefresh);
    }
    final scrollController = _readOrNull<FeedScrollController>();
    if (!identical(scrollController, _scrollController)) {
      _scrollController?.unregister(_scrollListToTop);
      _scrollController = scrollController?..register(_scrollListToTop);
    }
  }

  Future<DayJumpMatch?> _jumpToDate(DateTime targetDay) async {
    final items = widget.feed.items;
    final match = findFirstIndexForDay(items, targetDay);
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
    final dateStore = widget.dateFilterStore ?? _readOrNull<DateFilterStore?>();
    if (dateStore == null || !mounted) return;
    final days = availableLocalDays(widget.feed.displayFilteredRawItems);
    final result = await showDateJumpSheet(
      context,
      availableDays: days,
      selectedDay: dateStore.selectedDay,
      canOpenRemote: widget.onOpenRemoteDay != null,
    );
    if (!mounted || result == null) return;
    await handleDatePickResult(
      context,
      result,
      dateStore: dateStore,
      jumpController: _dateJumpController,
      onOpenRemoteDay: widget.onOpenRemoteDay,
      hasMore: widget.feed.rawHasMore,
    );
  }

  T? _readOrNull<T>() {
    try {
      return context.read<T>();
    } on ProviderNotFoundException {
      return null;
    }
  }

  @override
  void didUpdateWidget(PaginatedTweetList oldWidget) {
    super.didUpdateWidget(oldWidget);
    widget.feed.loader = widget.loadPage;
    if (!identical(oldWidget.feed, widget.feed)) {
      _detachFeed(oldWidget.feed);
      _attachFeed(widget.feed);
    }
  }

  @override
  void dispose() {
    _detachFeed(widget.feed);
    _refreshController?.unregister(_showRefresh);
    _scrollController?.unregister(_scrollListToTop);
    _dateJumpController?.unregister(_jumpToDate);
    _dateJumpController?.unregisterSheetOpener(_openDateSheet);
    super.dispose();
  }

  void _onControllerChanged() {
    if (!mounted) return;
    final nextFilters = widget.feed.filters.value;
    final nextMuted = widget.feed.mutedReposts.value;
    final nextDate = widget.feed.selectedDate.value;
    final filtersChanged =
        (_lastFilters != null && _lastFilters != nextFilters) ||
        (_lastMutedReposts != null && _lastMutedReposts != nextMuted) ||
        _lastSelectedDate != nextDate;
    _lastFilters = nextFilters;
    _lastMutedReposts = nextMuted;
    _lastSelectedDate = nextDate;
    setState(() {
      if (filtersChanged) {
        _anchor = 0;
        _newPostsTracker.clear();
        _centerKey = UniqueKey();
      }
    });
  }

  ScrollController? get _inner {
    final inner = PrimaryScrollController.maybeOf(context);
    return inner != null && inner.hasClients ? inner : null;
  }

  bool _wasAtTop() {
    final inner = _inner;
    return _anchor == 0 && (inner == null || inner.position.pixels <= 1);
  }

  void _moveAnchor(int index) => setState(() {
    _anchor = index;
    _centerKey = UniqueKey();
  });

  Future<bool> _scrollListToTop() async {
    if (_anchor == 0 && _newPostsTracker.count == 0) return false;
    await _jumpToTop();
    return true;
  }

  Future<void> _jumpToTop() async {
    if (_newPostsTracker.count > 0) setState(_newPostsTracker.clear);
    if (_anchor != 0) {
      _moveAnchor(0);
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
    inner.position.correctPixels(pixels + edge.constraints.precedingScrollExtent);
  }

  bool _onScrollNotification(ScrollNotification notification) {
    if (notification.depth != 0) return false;
    if (notification is ScrollUpdateNotification) {
      _scheduleVisibleNewPostsUpdate();
    } else if (notification is ScrollEndNotification) {
      final edge = _topEdgeKey.currentContext?.findRenderObject();
      if (edge is RenderSliver && notification.metrics.pixels <= -edge.constraints.precedingScrollExtent) {
        _layOutFromTop();
      } else if (_anchor == 0 && _newPostsTracker.count > 0 && notification.metrics.pixels <= 1) {
        setState(_newPostsTracker.clear);
      }
      _scheduleVisibleNewPostsUpdate();
    }
    return false;
  }

  void _scheduleVisibleNewPostsUpdate() {
    if (_visibilityCheckScheduled || _newPostsTracker.count <= 0) return;
    _visibilityCheckScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _visibilityCheckScheduled = false;
      if (!mounted || _newPostsTracker.count <= 0) return;
      final items = widget.feed.items;
      final topVisibleIndex = _currentTopVisibleIndex(items);
      if (topVisibleIndex == null) return;
      if (_newPostsTracker.markVisible(posts: items, topVisibleIndex: topVisibleIndex)) {
        setState(() {});
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  int? _currentTopVisibleIndex(List<TweetChain> items) {
    final viewport = _viewportKey.currentContext?.findRenderObject();
    if (viewport is! RenderBox || !viewport.attached) return null;
    final below = _anchor > 0
        ? _belowKey.currentContext?.findRenderObject()
        : _findListSliver(_pagedPaddingKey.currentContext?.findRenderObject());
    final covering = topCoveringItem(
      viewport: viewport,
      anchor: _anchor,
      above: _aboveKey.currentContext?.findRenderObject(),
      below: below,
    );
    if (covering == null || covering.index < 0 || covering.index >= items.length) return null;
    return covering.index;
  }

  RenderSliverMultiBoxAdaptor? _findListSliver(RenderObject? root) {
    if (root == null) return null;
    if (root is RenderSliverMultiBoxAdaptor) return root;
    RenderSliverMultiBoxAdaptor? found;
    root.visitChildren((child) {
      found ??= _findListSliver(child);
    });
    return found;
  }

  ScrollAnchorSnapshot? _captureAnchorSnapshot() {
    final items = widget.feed.items;
    if (items.isEmpty) return null;
    final viewport = _viewportKey.currentContext?.findRenderObject();
    final below = _anchor > 0
        ? _belowKey.currentContext?.findRenderObject()
        : _findListSliver(_pagedPaddingKey.currentContext?.findRenderObject());
    if (viewport is RenderBox && viewport.attached) {
      final covering = topCoveringItem(
        viewport: viewport,
        anchor: _anchor,
        above: _aboveKey.currentContext?.findRenderObject(),
        below: below,
      );
      if (covering != null && covering.index >= 0 && covering.index < items.length) {
        return ScrollAnchorSnapshot.fromPosts(items, index: covering.index, pixelOffset: covering.pixelOffset);
      }
    }
    return ScrollAnchorSnapshot.fromPosts(items, index: _anchor < items.length ? _anchor : 0);
  }

  void _applyPreservedAnchor(ScrollAnchorSnapshot? snapshot, {required bool keepScroll}) {
    final items = widget.feed.items;
    final resolved = resolveRefreshAnchor(
      posts: items,
      snapshot: snapshot,
      keepScrollOnRefresh: keepScroll,
    );
    final inner = _inner;
    _newPostsTracker.recordRefresh(resolved, posts: items);
    setState(() {
      _anchor = resolved.index;
      _centerKey = UniqueKey();
    });
    if (inner != null && inner.hasClients) {
      inner.position.correctPixels(resolved.pixelOffset);
    }
  }

  void _showFallbackHint() {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text(L10n.of(context).refresh_jumped_to_latest)),
    );
  }

  // Drives the same RefreshIndicator the user pulls down, so the app-bar refresh
  // button shows the top spinner and runs the soft refresh identically.
  Future<void> _showRefresh() async {
    await _refreshKey.currentState?.show();
  }

  Widget _buildChain(TweetChain chain) => _posts[chain] ??= TweetConversation(
        id: chain.id,
        tweets: chain.tweets,
        username: widget.username,
        isPinned: chain.isPinned,
      );

  /// Soft refresh used by the pull-to-refresh gesture. Runs the caller's
  /// [onRefresh] side effects, then reloads the first page while keeping the
  /// current tweets visible (preserving scroll position when enabled and scrolled down).
  Future<void> _handleRefresh() async {
    final releaseNotes = context.read<ReleaseNotesModel?>();
    final keepScroll = readKeepScrollOnRefresh(PrefService.of(context, listen: false));
    final shouldPreserve = keepScroll && !widget.feed.hasActiveDateFilter && !_wasAtTop();
    final snapshot = shouldPreserve ? _captureAnchorSnapshot() : null;
    await widget.onRefresh?.call();
    if (!mounted) return;
    final result = await widget.feed.softRefresh(preservePosition: shouldPreserve);
    if (!mounted) return;
    if (result.succeeded) {
      releaseNotes?.hide();
      if (shouldPreserve) {
        if (result.fellBackToLatest) {
          if (_newPostsTracker.count > 0) setState(_newPostsTracker.clear);
          await _jumpToTop();
          _showFallbackHint();
        } else {
          _applyPreservedAnchor(snapshot, keepScroll: keepScroll);
        }
      } else if (_newPostsTracker.count > 0) {
        setState(_newPostsTracker.clear);
      }
    }
  }

  Widget? _errorAbove(PagingError? error, VoidCallback onRetry) => error == null
      ? null
      : ErrorCard(
          error: error.error, stackTrace: error.stackTrace, prefix: widget.firstPageErrorPrefix, onRetry: onRetry);

  // Search results and profile tabs don't show the release notes
  Widget _releaseNotes() =>
      (widget.onRefresh == null || !widget.showReleaseNotes) ? const SizedBox.shrink() : const ReleaseNotesBanner();

  Widget _wrapWithRefresh(Widget child) {
    if (widget.onRefresh == null) return child;
    return Stack(
      children: [
        RefreshIndicator(
          key: _refreshKey,
          onRefresh: _handleRefresh,
          child: NotificationListener<ScrollNotification>(
            onNotification: _onScrollNotification,
            child: child,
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
  }

  @override
  Widget build(BuildContext context) {
    final list = PagingListener<int, TweetChain>(
      controller: _controller,
      builder: (context, state, fetchNextPage) => FadeFromSkeleton(
        loading: state.status == PagingStatus.loadingFirstPage,
        child: _scrollView(state, fetchNextPage),
      ),
    );

    final wrapped = _wrapWithRefresh(list);
    final selectedDate = widget.feed.selectedDate.value;
    if (selectedDate == null) return wrapped;
    final dateStore = widget.dateFilterStore ?? _readOrNull<DateFilterStore?>();
    return Column(
      children: [
        ActiveDateFilterBar(
          selectedDay: selectedDate,
          disableNextDay: !selectedDate.isBefore(localDayOf(DateTime.now())),
          onPreviousDay: () => dateStore != null
              ? dateStore.shiftDay(-1)
              : widget.feed.setSelectedDate(shiftLocalDay(selectedDate, -1)),
          onNextDay: () => dateStore != null
              ? dateStore.shiftDay(1)
              : widget.feed.setSelectedDate(shiftLocalDay(selectedDate, 1)),
          onPickDate: _openDateSheet,
          onOpenRemote: widget.onOpenRemoteDay != null ? () => widget.onOpenRemoteDay!(selectedDate) : null,
          onClear: () => dateStore != null ? dateStore.clear() : widget.feed.setSelectedDate(null),
        ),
        Expanded(child: wrapped),
      ],
    );
  }

  Widget _scrollView(PagingState<int, TweetChain> state, NextPageCallback fetchNextPage) {
    final feed = widget.feed;
    final items = state.items;
    final showPausedFooter =
        feed.hasActiveFilters &&
        feed.pausedByLimit.value &&
        feed.rawHasMore &&
        feed.items.isNotEmpty &&
        !feed.loadingMoreFiltered.value;
    if (_anchor > 0 && _anchor < items.length) {
      return _anchoredScrollView(state, items, fetchNextPage, showPausedFooter);
    }
    return CustomScrollView(
      key: _viewportKey,
      slivers: [
        SliverToBoxAdapter(
          child: _errorAbove(feed.refreshError.value ?? feed.partialError.value, _showRefresh),
        ),
        SliverToBoxAdapter(child: _releaseNotes()),
        SliverPadding(
          key: _pagedPaddingKey,
          padding: EdgeInsets.only(top: 4, bottom: showPausedFooter ? 0 : MediaQuery.paddingOf(context).bottom),
          sliver: _pagedList(state, fetchNextPage),
        ),
        ..._footerSlivers(feed, showPausedFooter),
      ],
    );
  }

  Widget _anchoredScrollView(
    PagingState<int, TweetChain> state,
    List<TweetChain> items,
    NextPageCallback fetchNextPage,
    bool showPausedFooter,
  ) {
    final feed = widget.feed;
    final anchor = _anchor;
    return CustomScrollView(
      key: _viewportKey,
      center: _centerKey,
      physics: const AlwaysScrollableScrollPhysics(),
      slivers: [
        SliverToBoxAdapter(
          child: _errorAbove(feed.refreshError.value ?? feed.partialError.value, _showRefresh),
        ),
        SliverToBoxAdapter(key: _topEdgeKey),
        SliverToBoxAdapter(child: _releaseNotes()),
        const SliverToBoxAdapter(child: SizedBox(height: 4)),
        SliverList.builder(
          key: _aboveKey,
          itemCount: anchor,
          itemBuilder: (context, index) => _separatedItem(items, anchor - 1 - index, anchor: anchor),
        ),
        SliverMainAxisGroup(
          key: _centerKey,
          slivers: [
            SliverPadding(
              padding: EdgeInsets.only(bottom: showPausedFooter ? 0 : MediaQuery.paddingOf(context).bottom),
              sliver: SliverList.builder(
                key: _belowKey,
                itemCount: items.length - anchor,
                itemBuilder: (context, index) {
                  final itemIndex = anchor + index;
                  if (itemIndex >= items.length - _loadMoreAhead &&
                      state.hasNextPage &&
                      !state.isLoading &&
                      state.error == null &&
                      !feed.pausedByLimit.value) {
                    WidgetsBinding.instance.addPostFrameCallback((_) => fetchNextPage());
                  }
                  return _separatedItem(items, itemIndex, anchor: anchor);
                },
              ),
            ),
            if (state.isLoading)
              const SliverToBoxAdapter(child: Column(children: [TweetSeparator(), NextTweetsSkeleton()])),
            if (state.error != null)
              SliverToBoxAdapter(
                child: ErrorCard(
                  error: pagingErrorOf(state.error)?.error ?? state.error!,
                  stackTrace: pagingErrorOf(state.error)?.stackTrace,
                  prefix: widget.newPageErrorPrefix,
                  onRetry: fetchNextPage,
                ),
              ),
            ..._footerSlivers(feed, showPausedFooter),
          ],
        ),
      ],
    );
  }

  Widget _separatedItem(List<TweetChain> items, int index, {int anchor = 0, TweetChain? chain}) {
    // Keep the anchor post flush at the viewport top by putting its day divider at the end of item anchor - 1.
    final leadingDay = widget.showDaySeparators &&
            !(anchor > 0 && index == anchor) &&
            shouldShowDaySeparator(items, index)
        ? chainPrimaryLocalDay(items[index])
        : null;
    final trailingAnchorDay = widget.showDaySeparators &&
            anchor > 0 &&
            index == anchor - 1 &&
            shouldShowDaySeparator(items, anchor)
        ? chainPrimaryLocalDay(items[anchor])
        : null;
    return Column(
      children: [
        if (leadingDay != null) DaySeparatorHeader(day: leadingDay),
        _buildChain(chain ?? items[index]),
        if (index < items.length - 1) const TweetSeparator(),
        if (trailingAnchorDay != null) DaySeparatorHeader(day: trailingAnchorDay),
      ],
    );
  }

  List<Widget> _footerSlivers(TweetFeedController feed, bool showPausedFooter) => [
    if (feed.loadingMoreFiltered.value)
      SliverPadding(
        padding: EdgeInsets.only(bottom: MediaQuery.paddingOf(context).bottom),
        sliver: const SliverToBoxAdapter(child: Column(children: [TweetSeparator(), NextTweetsSkeleton()])),
      ),
    if (showPausedFooter)
      SliverPadding(
        padding: EdgeInsets.only(bottom: MediaQuery.paddingOf(context).bottom),
        sliver: SliverToBoxAdapter(
          child: MediaFilterNotice(
            filters: feed.noticeFilters,
            hiddenCount: feed.hiddenCount.value,
            hasMore: feed.rawHasMore,
            pausedByLimit: feed.pausedByLimit.value,
            onLoadMore: feed.resumeFilteredLoad,
          ),
        ),
      ),
    if (!showPausedFooter &&
        feed.hasActiveDateFilter &&
        feed.rawHasMore &&
        feed.items.isNotEmpty &&
        !feed.loadingMoreFiltered.value)
      SliverPadding(
        padding: EdgeInsets.only(top: 12, bottom: MediaQuery.paddingOf(context).bottom + 16),
        sliver: SliverToBoxAdapter(
          child: Center(
            child: FilledButton.tonalIcon(
              onPressed: feed.resumeFilteredLoad,
              icon: const Icon(Icons.expand_more),
              label: Text(L10n.of(context).load_more_older_posts),
            ),
          ),
        ),
      ),
  ];

  Widget _emptyWidget() {
    final feed = widget.feed;
    final selectedDate = feed.selectedDate.value;
    if (selectedDate != null) {
      if (feed.loadingMoreFiltered.value) return const TweetsSkeletonPage();
      final days = availableLocalDays(feed.displayFilteredRawItems);
      final adjacent = adjacentLocalDays(days, selectedDate);
      final dateStore = widget.dateFilterStore ?? _readOrNull<DateFilterStore?>();
      return Center(
        child: EmptyDateNotice(
          selectedDay: selectedDate,
          previousAvailableDay: adjacent.previous,
          nextAvailableDay: adjacent.next,
          onSelectDay: (day) => dateStore != null ? dateStore.selectDay(day) : feed.setSelectedDate(day),
          onOpenRemote: widget.onOpenRemoteDay != null ? () => widget.onOpenRemoteDay!(selectedDate) : null,
          onLoadMore: feed.rawHasMore ? feed.resumeFilteredLoad : null,
          onClear: () => dateStore != null ? dateStore.clear() : feed.setSelectedDate(null),
        ),
      );
    }
    if (feed.hasActiveFilters && (feed.hasRawItems || feed.pausedByLimit.value)) {
      if (feed.loadingMoreFiltered.value) return const TweetsSkeletonPage();
      return Center(
        child: MediaFilterNotice(
          filters: feed.noticeFilters,
          hiddenCount: feed.hiddenCount.value,
          hasMore: feed.rawHasMore,
          pausedByLimit: feed.pausedByLimit.value,
          onLoadMore: feed.resumeFilteredLoad,
        ),
      );
    }
    return Center(child: Text(widget.emptyMessage));
  }

  // Use a non-separated PagedSliverList so RenderSliverMultiBoxAdaptor child indices stay 1:1 with items.
  Widget _pagedList(PagingState<int, TweetChain> state, NextPageCallback fetchNextPage) {
    final items = state.items;
    return PagedSliverList<int, TweetChain>(
      state: state,
      fetchNextPage: fetchNextPage,
      addAutomaticKeepAlives: false,
      builderDelegate: pagedBuilderDelegate(
        itemBuilder: (context, chain, index) => _separatedItem(items, index, anchor: 0, chain: chain),
        firstPageSkeleton: const TweetsSkeletonPage(),
        newPageSkeleton: const NextTweetsSkeleton(),
        firstPageErrorPrefix: widget.firstPageErrorPrefix,
        newPageErrorPrefix: widget.newPageErrorPrefix,
        errorScreenName: widget.errorScreenName,
        onRetry: fetchNextPage,
        empty: _emptyWidget(),
      ),
    );
  }
}
