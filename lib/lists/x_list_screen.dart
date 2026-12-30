import 'package:flutter_triple/flutter_triple.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pref/pref.dart';
import 'package:provider/provider.dart';
import 'package:quax/client/client.dart';
import 'package:quax/generated/l10n.dart';
import 'package:quax/lists/_header.dart';
import 'package:quax/lists/x_list_model.dart';
import 'package:quax/tweet/date_filter.dart';
import 'package:quax/tweet/date_filter_widgets.dart';
import 'package:quax/tweet/day_browse_screen.dart';
import 'package:quax/tweet/media_filter.dart';
import 'package:quax/tweet/media_filter_widgets.dart';
import 'package:quax/tweet/paginated_tweet_list.dart';
import 'package:quax/tweet/timeline_pagination.dart';
import 'package:quax/tweet/tweet_context_scope.dart';
import 'package:quax/ui/banner_page_skeleton.dart';
import 'package:quax/ui/header_banner.dart';
import 'package:quax/ui/loaded_page.dart';

class XListScreenArguments {
  final String id;

  /// Opens the members page on top of the list. A link to the members does the same.
  final bool showMembers;

  XListScreenArguments(this.id, {this.showMembers = false});
}

class XListScreen extends StatelessWidget {
  const XListScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final args = ModalRoute.of(context)!.settings.arguments as XListScreenArguments;

    return LoadedPage<LoadedXList>(
      create: () => XListModel(args.id),
      skeleton: const BannerPageSkeleton(detailLines: 3),
      errorPrefix: (l10n) => l10n.unable_to_load_the_list,
      builder: (_, loaded) => _XListBody(loaded: loaded, showMembers: args.showMembers),
    );
  }
}

class _XListBody extends StatefulWidget {
  final LoadedXList loaded;
  final bool showMembers;

  const _XListBody({required this.loaded, required this.showMembers});

  @override
  State<_XListBody> createState() => _XListBodyState();
}

class _XListBodyState extends State<_XListBody> {
  late final _tweets = TimelinePagination((cursor) => Twitter.getListTweets(widget.loaded.list.id, cursor: cursor));
  late final FeedFilterStore _filters;
  late final Disposer _stopObservingFilters;
  final DateFilterStore _dateStore = DateFilterStore();
  final DateJumpController _dateJump = DateJumpController();
  late final Disposer _stopObservingDate;
  MutedRepostsStore? _mutedRepostsStore;
  Disposer? _stopObservingMutedReposts;

  @override
  void initState() {
    super.initState();
    _filters = FeedFilterStore(
      prefs: PrefService.of(context, listen: false),
      key: listOnlyMediaKey(widget.loaded.list.id),
    );
    _tweets.feed.setFilters(_filters.state);
    _stopObservingFilters = _filters.observer(onState: _tweets.feed.setFilters);
    _tweets.feed.setSelectedDate(_dateStore.selectedDay);
    _stopObservingDate = _dateStore.observer(onState: (next) => _tweets.feed.setSelectedDate(next.day));
    if (widget.showMembers) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) openListMembers(context, widget.loaded);
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final muted = context.read<MutedRepostsStore?>();
    if (!identical(muted, _mutedRepostsStore)) {
      _stopObservingMutedReposts?.call();
      _mutedRepostsStore = muted;
      if (muted != null) {
        _tweets.feed.setMutedReposts(muted.state);
        _stopObservingMutedReposts = muted.observer(onState: _tweets.feed.setMutedReposts);
      }
    }
  }

  @override
  void dispose() {
    _stopObservingFilters();
    _stopObservingDate();
    _stopObservingMutedReposts?.call();
    _filters.destroy();
    _dateStore.destroy();
    _tweets.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final list = widget.loaded.list;
    return NestedScrollView(
      headerSliverBuilder: (context, innerBoxIsScrolled) => [
        BannerAppBar(
          name: list.name,
          bannerUrl: list.bannerUrl,
          innerBoxIsScrolled: innerBoxIsScrolled,
          actions: [
            OnlyMediaToggleButton(store: _filters),
            HideRepostsToggleButton(store: _filters),
            Padding(
              padding: const EdgeInsetsDirectional.only(end: 8),
              child: DateFilterIconButton(store: _dateStore, onPressed: _dateJump.openSheet),
            ),
          ],
        ),
        SliverToBoxAdapter(child: XListHeader(loaded: widget.loaded)),
      ],
      body: TweetContextScope(
        child: PaginatedTweetList(
          feed: _tweets.feed,
          loadPage: _tweets.loadPage,
          username: null,
          dateFilterStore: _dateStore,
          dateJumpController: _dateJump,
          onOpenRemoteDay: (day) => openDayBrowse(
            context,
            source: ListDaySearchSource(title: list.name, listId: list.id),
            initialDay: day,
            filterStore: _filters,
          ),
          firstPageErrorPrefix: (l10n) => l10n.unable_to_load_the_tweets,
          newPageErrorPrefix: (l10n) => l10n.unable_to_load_the_next_page_of_tweets,
          emptyMessage: L10n.of(context).no_results,
          onRefresh: () async {},
        ),
      ),
    );
  }
}
