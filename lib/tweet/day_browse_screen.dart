import 'dart:async';

import 'package:flutter_triple/flutter_triple.dart';
import 'package:material_ui/material_ui.dart';
import 'package:quax/client/client.dart';
import 'package:quax/constants.dart';
import 'package:quax/generated/l10n.dart';
import 'package:quax/group/feed_cache.dart';
import 'package:quax/sync/sync_controller.dart';
import 'package:quax/tweet/conversation.dart';
import 'package:quax/tweet/date_filter.dart';
import 'package:quax/tweet/date_filter_widgets.dart';
import 'package:quax/tweet/media_filter.dart';
import 'package:quax/tweet/media_filter_widgets.dart';
import 'package:quax/tweet/tweet_card_style.dart';
import 'package:quax/tweet/tweet_context_scope.dart';
import 'package:quax/tweet/tweet_skeleton.dart';
import 'package:quax/ui/errors.dart';

/// Arguments passed to [DayBrowseScreen] via [routeDayBrowse].
class DayBrowseArguments {
  final DaySearchSource source;
  final DateTime initialDay;
  final FeedFilterStore? filterStore;

  const DayBrowseArguments({
    required this.source,
    required this.initialDay,
    this.filterStore,
  });
}

/// Opens the isolated temporary online day-browse view without writing to `FeedCache`.
void openDayBrowse(
  BuildContext context, {
  required DaySearchSource source,
  required DateTime initialDay,
  FeedFilterStore? filterStore,
}) {
  Navigator.pushNamed(
    context,
    routeDayBrowse,
    arguments: DayBrowseArguments(
      source: source,
      initialDay: localDayOf(initialDay),
      filterStore: filterStore,
    ),
  );
}

/// Per-query pagination cursor tracked strictly in memory during online day browsing.
class DayQueryCursor {
  final String query;
  final String? nextCursor;
  final bool started;
  final bool done;

  const DayQueryCursor({
    required this.query,
    this.nextCursor,
    this.started = false,
    this.done = false,
  });

  DayQueryCursor copyWith({String? Function()? nextCursor, bool? started, bool? done}) => DayQueryCursor(
    query: query,
    nextCursor: nextCursor != null ? nextCursor() : this.nextCursor,
    started: started ?? this.started,
    done: done ?? this.done,
  );
}

/// Immutable state for [DayBrowseModel].
class DayBrowseState {
  final DateTime targetDay;
  final List<TweetChain> rawChains;
  final List<DayQueryCursor> cursors;
  final bool loading;
  final bool loadingMore;
  final Object? error;
  final int skippedCommunities;
  final int strippedDateSubscriptions;
  final FeedFilterOptions filters;
  final MutedReposts? mutedReposts;

  const DayBrowseState({
    required this.targetDay,
    this.rawChains = const [],
    this.cursors = const [],
    this.loading = false,
    this.loadingMore = false,
    this.error,
    this.skippedCommunities = 0,
    this.strippedDateSubscriptions = 0,
    this.filters = FeedFilterOptions.none,
    this.mutedReposts,
  });

  MutedReposts get _effectiveMuted => mutedReposts ?? MutedReposts.empty;

  bool get hasMore => cursors.any((cursor) => !cursor.done);

  bool get hasActiveDisplayFilters => filters.isActive || _effectiveMuted.isNotEmpty;

  FeedFilterOptions get noticeFilters => FeedFilterOptions(
    onlyMedia: filters.onlyMedia,
    hideReposts: filters.hideReposts || _effectiveMuted.isNotEmpty,
  );

  List<TweetChain> get visibleChains => hasActiveDisplayFilters
      ? rawChains.where((chain) => chainMatchesFeedFilters(chain, filters, mutedReposts: _effectiveMuted)).toList()
      : rawChains;

  int get hiddenCount => hasActiveDisplayFilters ? rawChains.length - visibleChains.length : 0;

  DayBrowseState copyWith({
    DateTime? targetDay,
    List<TweetChain>? rawChains,
    List<DayQueryCursor>? cursors,
    bool? loading,
    bool? loadingMore,
    Object? Function()? error,
    int? skippedCommunities,
    int? strippedDateSubscriptions,
    FeedFilterOptions? filters,
    MutedReposts? mutedReposts,
  }) => DayBrowseState(
    targetDay: targetDay ?? this.targetDay,
    rawChains: rawChains ?? this.rawChains,
    cursors: cursors ?? this.cursors,
    loading: loading ?? this.loading,
    loadingMore: loadingMore ?? this.loadingMore,
    error: error != null ? error() : this.error,
    skippedCommunities: skippedCommunities ?? this.skippedCommunities,
    strippedDateSubscriptions: strippedDateSubscriptions ?? this.strippedDateSubscriptions,
    filters: filters ?? this.filters,
    mutedReposts: mutedReposts ?? this.mutedReposts,
  );
}

/// Page fetcher signature injected into [DayBrowseModel] for testability.
typedef DaySearchFetcher = Future<TweetStatus> Function(String query, {String? cursor});

/// Memory-only store driving online historical day browsing.
/// Queries X SearchTimeline serially via [RegulatedFetch], never writes to `FeedCache`,
/// never notifies `BackgroundRefreshModel`, and stops paging early once posts fall before the target day.
class DayBrowseModel extends Store<DayBrowseState> {
  final DaySearchSource source;
  final DaySearchFetcher fetcher;

  int _requestGeneration = 0;
  bool _destroyed = false;

  DayBrowseModel({
    required this.source,
    required DateTime initialDay,
    DaySearchFetcher? fetcher,
    FeedFilterOptions initialFilters = FeedFilterOptions.none,
    MutedReposts? initialMutedReposts,
  }) : fetcher = fetcher ?? _defaultSearchFetcher,
       super(
         DayBrowseState(
           targetDay: localDayOf(initialDay),
           filters: initialFilters,
           mutedReposts: initialMutedReposts ?? MutedReposts.empty,
         ),
       );

  static Future<TweetStatus> _defaultSearchFetcher(String query, {String? cursor}) =>
      Twitter.searchTweets(query, cursor: cursor, product: 'Latest');

  void setFilters(FeedFilterOptions next) {
    if (state.filters == next) return;
    update(state.copyWith(filters: next));
  }

  void setMutedReposts(MutedReposts next) {
    if (state.mutedReposts == next) return;
    update(state.copyWith(mutedReposts: next));
  }

  Future<void> loadDay(DateTime day) async {
    final normalized = localDayOf(day);
    final generation = ++_requestGeneration;
    final built = source.buildQueriesForDay(normalized);
    final cursors = [for (final query in built.queries) DayQueryCursor(query: query)];

    update(
      state.copyWith(
        targetDay: normalized,
        rawChains: const [],
        cursors: cursors,
        loading: cursors.isNotEmpty,
        loadingMore: false,
        error: () => null,
        skippedCommunities: built.skippedCommunities,
        strippedDateSubscriptions: built.strippedDateSubscriptions,
      ),
    );

    if (cursors.isEmpty) return;
    await _runBatch(generation: generation, isInitial: true);
  }

  Future<void> reload() => loadDay(state.targetDay);

  Future<void> shiftDay(int deltaDays) => loadDay(shiftLocalDay(state.targetDay, deltaDays));

  Future<void> loadMore() async {
    if (state.loading || state.loadingMore || !state.hasMore) return;
    final generation = _requestGeneration;
    update(state.copyWith(loadingMore: true, error: () => null));
    await _runBatch(generation: generation, isInitial: false);
  }

  Future<void> _runBatch({required int generation, required bool isInitial}) async {
    var cursors = List<DayQueryCursor>.of(state.cursors);
    var collected = List<TweetChain>.of(state.rawChains);
    final countBeforeBatch = collected.length;
    var requestsSent = 0;
    Object? failure;

    try {
      while (!_destroyed && generation == _requestGeneration && requestsSent < maxAutoPagesPerLoad) {
        final nextIndex = cursors.indexWhere((cursor) => !cursor.done);
        if (nextIndex < 0) break;

        final targetCursor = cursors[nextIndex];
        final page = await fetcher(targetCursor.query, cursor: targetCursor.started ? targetCursor.nextCursor : null);
        if (_destroyed || generation != _requestGeneration) return;
        requestsSent++;

        final filteredPage = filterChainsForLocalDay(page.chains, state.targetDay);
        collected = sortChainsNewestFirst(unseenChains([...collected, ...filteredPage]));

        final bottom = page.cursorBottom;
        final cursorExhausted = page.chains.isEmpty ||
            bottom == null ||
            bottom.isEmpty ||
            bottom == targetCursor.nextCursor;
        final earlyStopped = shouldStopDaySearchPaging(page.chains, state.targetDay);

        cursors[nextIndex] = targetCursor.copyWith(
          started: true,
          nextCursor: () => (cursorExhausted || earlyStopped) ? null : bottom,
          done: cursorExhausted || earlyStopped,
        );

        final addedPosts = collected.length > countBeforeBatch;
        // Publish progressive results as each chunk finishes.
        update(
          state.copyWith(
            rawChains: collected,
            cursors: List<DayQueryCursor>.of(cursors),
            loading: isInitial
                ? requestsSent < maxAutoPagesPerLoad && cursors.any((c) => !c.started) && collected.isEmpty
                : false,
            loadingMore: !isInitial &&
                cursors.any((c) => !c.done) &&
                requestsSent < maxAutoPagesPerLoad &&
                !addedPosts,
          ),
        );

        // On initial load, fetch one page per pending chunk up to the cap; afterwards stop once we add new visible posts
        // or hit the cap.
        final allStarted = cursors.every((cursor) => cursor.started);
        if (!isInitial && addedPosts) break;
        if (isInitial && allStarted) break;
      }
    } catch (error) {
      failure = error;
    }

    if (_destroyed || generation != _requestGeneration) return;
    update(
      state.copyWith(
        rawChains: collected,
        cursors: cursors,
        loading: false,
        loadingMore: false,
        error: () => failure,
      ),
    );
  }

  @override
  Future<void> destroy() async {
    _destroyed = true;
    await super.destroy();
  }
}

/// Isolated screen for browsing any historical calendar day online without polluting `FeedCache`.
class DayBrowseScreen extends StatelessWidget {
  const DayBrowseScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final args = ModalRoute.of(context)!.settings.arguments as DayBrowseArguments;
    return _DayBrowseView(args: args);
  }
}

class _DayBrowseView extends StatefulWidget {
  final DayBrowseArguments args;

  const _DayBrowseView({required this.args});

  @override
  State<_DayBrowseView> createState() => _DayBrowseViewState();
}

class _DayBrowseViewState extends State<_DayBrowseView> {
  late final DayBrowseModel _model;
  SyncController? _syncController;
  FeedFilterStore? _filterStore;
  Disposer? _stopFilters;
  MutedRepostsStore? _mutedStore;
  Disposer? _stopMuted;
  final Expando<Widget> _posts = Expando();

  @override
  void initState() {
    super.initState();
    _syncController = readOptionalProvider<SyncController?>(context);
    _filterStore = widget.args.filterStore;
    _model = DayBrowseModel(
      source: widget.args.source,
      initialDay: widget.args.initialDay,
      fetcher: (query, {cursor}) {
        final sync = _syncController;
        if (sync != null && sync.shouldUseProxy) {
          return sync.proxySearchTweets(query, cursor: cursor);
        }
        return Twitter.searchTweets(query, cursor: cursor, product: 'Latest');
      },
      initialFilters: _filterStore?.state ?? FeedFilterOptions.none,
    );
    if (_filterStore != null) {
      _stopFilters = _filterStore!.observer(onState: _model.setFilters);
    }
    unawaited(_model.loadDay(widget.args.initialDay));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final muted = readOptionalProvider<MutedRepostsStore?>(context);
    if (!identical(muted, _mutedStore)) {
      _stopMuted?.call();
      _mutedStore = muted;
      if (muted != null) {
        _model.setMutedReposts(muted.state);
        _stopMuted = muted.observer(onState: _model.setMutedReposts);
      }
    }
  }

  @override
  void dispose() {
    _stopFilters?.call();
    _stopMuted?.call();
    _model.destroy();
    super.dispose();
  }

  Future<void> _pickDay() async {
    final picked = await pickCalendarDate(context, initialDate: _model.state.targetDay);
    if (picked != null && mounted) {
      await _model.loadDay(picked);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final filterStore = _filterStore;
    final today = localDayOf(DateTime.now());

    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(widget.args.source.title, maxLines: 1, overflow: TextOverflow.ellipsis),
            Text(
              l10n.date_online_title,
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
        actions: [
          if (filterStore != null) FeedFilterMenuButton(store: filterStore),
          IconButton(
            icon: const Icon(Icons.calendar_month_outlined),
            tooltip: l10n.date_pick_calendar,
            onPressed: _pickDay,
          ),
        ],
      ),
      body: TweetContextScope(
        child: ScopedBuilder<DayBrowseModel, DayBrowseState>(
          store: _model,
          onState: (context, state) {
            final posts = state.visibleChains;
            final isTodayOrLater = !state.targetDay.isBefore(today);

            return Column(
              children: [
                ActiveDateFilterBar(
                  selectedDay: state.targetDay,
                  disableNextDay: isTodayOrLater,
                  onPreviousDay: () => _model.shiftDay(-1),
                  onNextDay: () => _model.shiftDay(1),
                  onPickDate: _pickDay,
                ),
                if (state.skippedCommunities > 0)
                  _InfoBanner(text: l10n.date_skipped_communities(state.skippedCommunities)),
                if (state.strippedDateSubscriptions > 0)
                  _InfoBanner(text: l10n.date_stripped_search_filters(state.strippedDateSubscriptions)),
                Expanded(
                  child: RefreshIndicator(
                    onRefresh: _model.reload,
                    child: _buildBody(context, state, posts),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _buildBody(BuildContext context, DayBrowseState state, List<TweetChain> posts) {
    final l10n = L10n.of(context);
    final bottomPadding = MediaQuery.paddingOf(context).bottom;

    if (state.cursors.isEmpty && !state.loading) {
      return ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: EdgeInsets.fromLTRB(24, 32, 24, bottomPadding + 24),
        children: [Text(l10n.date_no_queries, textAlign: TextAlign.center)],
      );
    }

    if (state.loading && posts.isEmpty) {
      return const TweetsSkeletonPage();
    }

    if (state.error != null && posts.isEmpty) {
      return ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: EdgeInsets.only(bottom: bottomPadding),
        children: [
          ErrorCard(
            error: state.error!,
            stackTrace: null,
            prefix: (l10n) => l10n.unable_to_load_the_tweets,
            onRetry: _model.reload,
          ),
        ],
      );
    }

    if (posts.isEmpty) {
      if (state.hasActiveDisplayFilters && state.rawChains.isNotEmpty) {
        return ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: EdgeInsets.only(bottom: bottomPadding),
          children: [
            MediaFilterNotice(
              filters: state.noticeFilters,
              hiddenCount: state.hiddenCount,
              hasMore: state.hasMore,
              pausedByLimit: false,
              onLoadMore: _model.loadMore,
            ),
          ],
        );
      }
      return ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: EdgeInsets.only(bottom: bottomPadding),
        children: [
          EmptyDateNotice(
            selectedDay: state.targetDay,
            previousAvailableDay: shiftLocalDay(state.targetDay, -1),
            nextAvailableDay: state.targetDay.isBefore(localDayOf(DateTime.now()))
                ? shiftLocalDay(state.targetDay, 1)
                : null,
            onSelectDay: _model.loadDay,
            onLoadMore: state.hasMore ? _model.loadMore : null,
            isOnlineSearch: true,
          ),
        ],
      );
    }

    return CustomScrollView(
      physics: const AlwaysScrollableScrollPhysics(),
      slivers: [
        if (state.error != null)
          SliverToBoxAdapter(
            child: ErrorCard(
              error: state.error!,
              stackTrace: null,
              prefix: (l10n) => l10n.unable_to_load_the_next_page_of_tweets,
              onRetry: _model.loadMore,
            ),
          ),
        SliverPadding(
          padding: EdgeInsets.only(top: 4, bottom: bottomPadding),
          sliver: SliverList.builder(
            itemCount: posts.length + 1,
            itemBuilder: (context, index) {
              if (index < posts.length) {
                final chain = posts[index];
                final widget = _posts[chain] ??= TweetConversation(
                  id: chain.id,
                  tweets: chain.tweets,
                  username: null,
                  isPinned: chain.isPinned,
                );
                return Column(
                  children: [widget, if (index < posts.length - 1) const TweetSeparator()],
                );
              }
              if (state.loadingMore) {
                return const Column(children: [TweetSeparator(), NextTweetsSkeleton()]);
              }
              if (state.hasMore) {
                return Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
                  child: Column(
                    children: [
                      Text(
                        l10n.date_load_more_hint(posts.length),
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 8),
                      FilledButton.tonalIcon(
                        onPressed: _model.loadMore,
                        icon: const Icon(Icons.expand_more),
                        label: Text(l10n.date_load_more_day),
                      ),
                    ],
                  ),
                );
              }
              return const SizedBox.shrink();
            },
          ),
        ),
      ],
    );
  }
}

class _InfoBanner extends StatelessWidget {
  final String text;

  const _InfoBanner({required this.text});

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      color: colors.surfaceContainerHighest.withValues(alpha: 0.6),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        children: [
          Icon(Icons.info_outline, size: 16, color: colors.onSurfaceVariant),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
            ),
          ),
        ],
      ),
    );
  }
}
