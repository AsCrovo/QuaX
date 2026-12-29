import 'package:material_ui/material_ui.dart';
import 'package:infinite_scroll_pagination/infinite_scroll_pagination.dart';
import 'package:provider/provider.dart';
import 'package:quax/client/client.dart';
import 'package:quax/group/feed_refresh_controller.dart';
import 'package:quax/release_notes/release_notes_model.dart';
import 'package:quax/release_notes/release_notes_banner.dart';
import 'package:quax/tweet/conversation.dart';
import 'package:quax/tweet/media_filter.dart';
import 'package:quax/tweet/media_filter_widgets.dart';
import 'package:quax/tweet/tweet_card_style.dart';
import 'package:quax/tweet/tweet_skeleton.dart';
import 'package:quax/ui/errors.dart';
import 'package:quax/ui/paged_results.dart';
import 'package:quax/ui/skeleton.dart';
import 'package:quax/utils/paging.dart';

typedef TweetPageResult = ({List<TweetChain> chains, String? nextCursor});
typedef TweetPageLoader = Future<TweetPageResult> Function(String? cursor);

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

  List<TweetChain> get items => controller.items;

  /// Toggles the local "Images only" projection without losing already-fetched raw posts.
  void setOnlyMedia(bool enabled) => setFilters(filters.value.copyWith(onlyMedia: enabled));

  /// Toggles the local "Hide reposts" projection without losing already-fetched raw posts.
  void setHideReposts(bool enabled) => setFilters(filters.value.copyWith(hideReposts: enabled));

  bool get _isProfileOwnerMuted {
    final owner = profileRepostOwner;
    return owner != null && mutedReposts.value.containsUser(idStr: owner.idStr, screenName: owner.screenName);
  }

  /// Whether any feed toggle or applicable per-user repost mute is currently active.
  bool get hasActiveFilters {
    if (filters.value.isActive) return true;
    if (profileRepostOwner != null) return _isProfileOwnerMuted;
    return mutedReposts.value.isNotEmpty;
  }

  FeedFilterOptions get _effectiveFilters =>
      _isProfileOwnerMuted ? filters.value.copyWith(hideReposts: true) : filters.value;

  MutedReposts get _effectiveMutedReposts =>
      profileRepostOwner != null ? MutedReposts.empty : mutedReposts.value;

  /// Effective filter flags for empty-state and hidden-count notice copy.
  FeedFilterOptions get noticeFilters => FeedFilterOptions(
    onlyMedia: filters.value.onlyMedia,
    hideReposts: filters.value.hideReposts || _isProfileOwnerMuted || (profileRepostOwner == null && mutedReposts.value.isNotEmpty),
  );

  bool _matchesChain(TweetChain chain) => chainMatchesFeedFilters(
    chain,
    _effectiveFilters,
    mutedReposts: _effectiveMutedReposts,
  );

  void _reprojectLoadedItems() {
    pausedByLimit.value = false;
    if (!_rawHasFetched) return;
    final projected = hasActiveFilters
        ? _rawItems.where(_matchesChain).toList()
        : List<TweetChain>.of(_rawItems);
    hiddenCount.value = hasActiveFilters ? _rawItems.length - projected.length : 0;
    _paging.replaceFirstPage(projected, _rawNextCursor);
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
    if (hasActiveFilters) {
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
      _paging.appendPage(bounded.matchedItems, bounded.pausedByLimit ? null : bounded.nextCursor);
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

  /// Reloads the first page and replaces the items in place, *without* resetting
  /// to the first-page spinner the way [PagingController.refresh] does. Used by
  /// pull-to-refresh so the existing tweets stay visible under the indicator.
  Future<void> softRefresh() async {
    final hadNextPage = controller.value.hasNextPage;
    // A next page loaded during the refresh would follow the old first page.
    // Before the first page, the spinner only shows while hasNextPage is true.
    if (hasFetched) controller.value = controller.value.copyWith(hasNextPage: false);
    try {
      if (hasActiveFilters) {
        final bounded = await fetchBoundedMediaPage(
          cursor: null,
          fetchPage: _loader!,
          matches: _matchesChain,
        );
        _rawItems = List<TweetChain>.of(bounded.rawItems);
        _rawNextCursor = bounded.nextCursor;
        _rawHasFetched = true;
        hiddenCount.value = bounded.hiddenCount;
        pausedByLimit.value = bounded.pausedByLimit;
        _paging.replaceFirstPage(bounded.matchedItems, bounded.pausedByLimit ? null : bounded.nextCursor);
      } else {
        final result = await _loader!(null);
        final next = result.nextCursor;
        final resolvedNext = _isLastPage(result.chains, next, null) ? null : next;
        _rawItems = List<TweetChain>.of(result.chains);
        _rawNextCursor = resolvedNext;
        _rawHasFetched = true;
        hiddenCount.value = 0;
        pausedByLimit.value = false;
        _paging.replaceFirstPage(result.chains, resolvedNext);
      }
      refreshError.value = null;
    } catch (e, stackTrace) {
      controller.value = controller.value.copyWith(hasNextPage: hadNextPage);
      if (hasFetched) {
        refreshError.value = PagingError(e, stackTrace);
      } else {
        _paging.setError(e, stackTrace);
      }
    }
  }

  void dispose() {
    _paging.dispose();
    refreshError.dispose();
    partialError.dispose();
    filters.dispose();
    mutedReposts.dispose();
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
  });

  @override
  State<PaginatedTweetList> createState() => _PaginatedTweetListState();
}

class _PaginatedTweetListState extends State<PaginatedTweetList> {
  final GlobalKey<RefreshIndicatorState> _refreshKey = GlobalKey<RefreshIndicatorState>();
  FeedRefreshController? _refreshController;
  // The same widget for the same post, so that a page that loads does not rebuild the posts on screen
  final Expando<Widget> _posts = Expando();

  PagingController<int, TweetChain> get _controller => widget.feed.controller;

  void _attachFeed(TweetFeedController feed) {
    feed.controller.addListener(_onControllerChanged);
    feed.refreshError.addListener(_onControllerChanged);
    feed.partialError.addListener(_onControllerChanged);
    feed.filters.addListener(_onControllerChanged);
    feed.mutedReposts.addListener(_onControllerChanged);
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
    feed.onlyMedia.removeListener(_onControllerChanged);
    feed.hiddenCount.removeListener(_onControllerChanged);
    feed.pausedByLimit.removeListener(_onControllerChanged);
    feed.loadingMoreFiltered.removeListener(_onControllerChanged);
  }

  @override
  void initState() {
    super.initState();
    widget.feed.loader = widget.loadPage;
    _attachFeed(widget.feed);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Only feeds that support pull-to-refresh expose their refresh to the app-bar button
    if (widget.onRefresh == null) return;
    final refreshController = _readOrNull<FeedRefreshController>();
    if (!identical(refreshController, _refreshController)) {
      _refreshController?.unregister(_showRefresh);
      _refreshController = refreshController?..register(_showRefresh);
    }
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
    super.dispose();
  }

  void _onControllerChanged() {
    if (!mounted) return;
    setState(() {});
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
  /// current tweets visible (the RefreshIndicator shows its own small spinner on
  /// top). Awaited so the spinner stays until done.
  Future<void> _handleRefresh() async {
    final releaseNotes = context.read<ReleaseNotesModel?>();
    await widget.onRefresh?.call();
    if (!mounted) return;
    await widget.feed.softRefresh();
    // A successful refresh hides the release notes
    if (widget.feed.refreshError.value == null) {
      releaseNotes?.hide();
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
    return RefreshIndicator(key: _refreshKey, onRefresh: _handleRefresh, child: child);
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

    return _wrapWithRefresh(list);
  }

  Widget _scrollView(PagingState<int, TweetChain> state, NextPageCallback fetchNextPage) {
    final feed = widget.feed;
    final showPausedFooter =
        feed.hasActiveFilters &&
        feed.pausedByLimit.value &&
        feed.rawHasMore &&
        feed.items.isNotEmpty &&
        !feed.loadingMoreFiltered.value;
    return CustomScrollView(
      slivers: [
        SliverToBoxAdapter(
          child: _errorAbove(feed.refreshError.value ?? feed.partialError.value, _showRefresh),
        ),
        SliverToBoxAdapter(child: _releaseNotes()),
        SliverPadding(
          padding: EdgeInsets.only(top: 4, bottom: showPausedFooter ? 0 : MediaQuery.paddingOf(context).bottom),
          sliver: _pagedList(state, fetchNextPage),
        ),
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
      ],
    );
  }

  Widget _emptyWidget() {
    final feed = widget.feed;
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

  Widget _pagedList(PagingState<int, TweetChain> state, NextPageCallback fetchNextPage) =>
      PagedSliverList<int, TweetChain>.separated(
        state: state,
        fetchNextPage: fetchNextPage,
        separatorBuilder: (_, _) => const TweetSeparator(),
        addAutomaticKeepAlives: false,
        builderDelegate: pagedBuilderDelegate(
          itemBuilder: (context, chain, index) => _buildChain(chain),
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
