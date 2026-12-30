import 'package:extended_nested_scroll_view/extended_nested_scroll_view.dart';
import 'package:flutter_triple/flutter_triple.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pref/pref.dart';
import 'package:provider/provider.dart';
import 'package:quax/client/client.dart';
import 'package:quax/community/_about.dart';
import 'package:quax/community/_header.dart';
import 'package:quax/community/community.dart';
import 'package:quax/community/community_model.dart';
import 'package:quax/constants.dart';
import 'package:quax/generated/l10n.dart';
import 'package:quax/tweet/date_filter.dart';
import 'package:quax/tweet/date_filter_widgets.dart';
import 'package:quax/tweet/media_filter.dart';
import 'package:quax/tweet/media_filter_widgets.dart';
import 'package:quax/tweet/paginated_tweet_list.dart';
import 'package:quax/tweet/timeline_pagination.dart';
import 'package:quax/tweet/tweet_context_scope.dart';
import 'package:quax/ui/banner_page_skeleton.dart';
import 'package:quax/ui/header_banner.dart';
import 'package:quax/ui/kept_alive.dart';
import 'package:quax/ui/loaded_page.dart';
import 'package:quax/ui/page_tab_bar.dart';

class CommunityScreenArguments {
  final String id;
  final bool showAbout;

  CommunityScreenArguments(this.id, {this.showAbout = false});
}

void openCommunity(BuildContext context, String id, {bool showAbout = false}) =>
    Navigator.pushNamed(context, routeCommunity, arguments: CommunityScreenArguments(id, showAbout: showAbout));

class CommunityScreen extends StatelessWidget {
  const CommunityScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final args = ModalRoute.of(context)!.settings.arguments as CommunityScreenArguments;

    return LoadedPage<Community>(
      create: () => CommunityModel(args.id),
      skeleton: const BannerPageSkeleton(detailLines: 1, tabs: 2),
      errorPrefix: (l10n) => l10n.unable_to_load_the_community,
      builder: (_, community) => _CommunityBody(community: community, showAbout: args.showAbout),
    );
  }
}

class _CommunityBody extends StatefulWidget {
  final Community community;
  final bool showAbout;

  const _CommunityBody({required this.community, required this.showAbout});

  @override
  State<_CommunityBody> createState() => _CommunityBodyState();
}

class _CommunityBodyState extends State<_CommunityBody> {
  late final _top = TimelinePagination((cursor) => Twitter.getCommunityTweets(widget.community.id, cursor: cursor));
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
      key: communityOnlyMediaKey(widget.community.id),
    );
    _top.feed.setFilters(_filters.state);
    _stopObservingFilters = _filters.observer(onState: _top.feed.setFilters);
    _top.feed.setSelectedDate(_dateStore.selectedDay);
    _stopObservingDate = _dateStore.observer(onState: (next) => _top.feed.setSelectedDate(next.day));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final muted = context.read<MutedRepostsStore?>();
    if (!identical(muted, _mutedRepostsStore)) {
      _stopObservingMutedReposts?.call();
      _mutedRepostsStore = muted;
      if (muted != null) {
        _top.feed.setMutedReposts(muted.state);
        _stopObservingMutedReposts = muted.observer(onState: _top.feed.setMutedReposts);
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
    _top.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final community = widget.community;

    return DefaultTabController(
      length: 2,
      initialIndex: widget.showAbout ? 1 : 0,
      child: ExtendedNestedScrollView(
        onlyOneScrollInBody: true,
        headerSliverBuilder: (context, innerBoxIsScrolled) => [
          BannerAppBar(
            name: community.name,
            bannerUrl: community.bannerUrl,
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
          SliverToBoxAdapter(child: CommunityHeader(community: community)),
          SliverPersistentHeader(pinned: true, delegate: _TabBarHeader(_tabBar(context))),
        ],
        body: TweetContextScope(
          child: TabBarView(
            children: [
              KeptAlive(
                child: PaginatedTweetList(
                  feed: _top.feed,
                  loadPage: _top.loadPage,
                  username: null,
                  dateFilterStore: _dateStore,
                  dateJumpController: _dateJump,
                  firstPageErrorPrefix: (l10n) => l10n.unable_to_load_the_tweets,
                  newPageErrorPrefix: (l10n) => l10n.unable_to_load_the_next_page_of_tweets,
                  emptyMessage: L10n.of(context).no_results,
                  onRefresh: () async {},
                ),
              ),
              CommunityAbout(community: community),
            ],
          ),
        ),
      ),
    );
  }

  FullWidthTabBar _tabBar(BuildContext context) =>
      FullWidthTabBar(names: [L10n.of(context).search_tab_top, L10n.of(context).community_about]);
}

class _TabBarHeader extends SliverPersistentHeaderDelegate {
  final FullWidthTabBar tabBar;

  _TabBarHeader(this.tabBar);

  @override
  double get minExtent => tabBar.preferredSize.height;

  @override
  double get maxExtent => tabBar.preferredSize.height;

  @override
  Widget build(BuildContext context, double shrinkOffset, bool overlapsContent) =>
      Material(color: Theme.of(context).colorScheme.surface, child: tabBar);

  @override
  bool shouldRebuild(_TabBarHeader oldDelegate) => tabBar != oldDelegate.tabBar;
}
