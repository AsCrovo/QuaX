import 'package:flutter_triple/flutter_triple.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:quax/client/client.dart';
import 'package:quax/generated/l10n.dart';
import 'package:quax/sync/sync_controller.dart';
import 'package:quax/tweet/date_filter.dart';
import 'package:quax/tweet/date_filter_widgets.dart';
import 'package:quax/tweet/day_browse_screen.dart';
import 'package:quax/tweet/media_filter.dart';
import 'package:quax/tweet/paginated_tweet_list.dart';
import 'package:quax/user.dart';

class ProfileTweets extends StatefulWidget {
  final UserWithExtra user;
  final String type;
  final bool includeReplies;
  final List<String> pinnedTweets;

  const ProfileTweets({
    super.key,
    required this.user,
    required this.type,
    required this.includeReplies,
    required this.pinnedTweets,
  });

  @override
  State<ProfileTweets> createState() => _ProfileTweetsState();
}

class _ProfileTweetsState extends State<ProfileTweets> with AutomaticKeepAliveClientMixin<ProfileTweets> {
  late final TweetFeedController _feed;
  MutedRepostsStore? _mutedRepostsStore;
  Disposer? _stopObservingMutedReposts;
  DateFilterStore? _dateFilterStore;
  Disposer? _stopObservingDate;

  static const int pageSize = 20;
  int loadTweetsCounter = 0;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _feed = TweetFeedController(
      profileRepostOwner: MutedRepostUser.fromUser(
        idStr: widget.user.idStr,
        screenName: widget.user.screenName,
        name: widget.user.name,
      ),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final muted = context.read<MutedRepostsStore?>();
    if (!identical(muted, _mutedRepostsStore)) {
      _stopObservingMutedReposts?.call();
      _mutedRepostsStore = muted;
      if (muted != null) {
        _feed.setMutedReposts(muted.state);
        _stopObservingMutedReposts = muted.observer(onState: _feed.setMutedReposts);
      }
    }
    final dateStore = readOptionalProvider<DateFilterStore?>(context);
    if (!identical(dateStore, _dateFilterStore)) {
      _stopObservingDate?.call();
      _dateFilterStore = dateStore;
      if (dateStore != null) {
        _feed.setSelectedDate(dateStore.selectedDay);
        _stopObservingDate = dateStore.observer(onState: (next) => _feed.setSelectedDate(next.day));
      }
    }
  }

  @override
  void dispose() {
    _stopObservingMutedReposts?.call();
    _stopObservingDate?.call();
    _feed.dispose();
    super.dispose();
  }

  void incrementLoadTweetsCounter() {
    ++loadTweetsCounter;
  }

  int getLoadTweetsCounter() {
    return loadTweetsCounter;
  }

  Future<TweetPageResult> _loadPage(String? cursor) async {
    final sync = readOptionalProvider<SyncController?>(context);
    final result = (sync != null && sync.shouldUseProxy)
        ? await sync.proxyGetProfileTweets(
            widget.user.idStr!,
            includeReplies: widget.includeReplies,
            cursor: cursor,
          )
        : await Twitter.getTweets(
            widget.user.idStr!,
            widget.type,
            widget.pinnedTweets,
            cursor: cursor,
            count: pageSize,
            includeReplies: widget.includeReplies,
            getTweetsCounter: getLoadTweetsCounter,
            incrementTweetsCounter: incrementLoadTweetsCounter,
          );

    return (chains: result.chains, nextCursor: result.cursorBottom);
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final screenName = widget.user.screenName;
    final dateStore = readOptionalProvider<DateFilterStore?>(context);
    final dateJump = readOptionalProvider<DateJumpController?>(context);
    return PaginatedTweetList(
      feed: _feed,
      loadPage: _loadPage,
      username: screenName,
      onRefresh: () async {},
      dateFilterStore: dateStore,
      dateJumpController: dateJump,
      onOpenRemoteDay: (screenName != null && screenName.isNotEmpty)
          ? (day) => openDayBrowse(
              context,
              source: ProfileDaySearchSource(
                title: '@$screenName',
                screenName: screenName,
                includeReplies: widget.includeReplies,
              ),
              initialDay: day,
            )
          : null,
      firstPageErrorPrefix: (l10n) => l10n.unable_to_load_the_tweets,
      newPageErrorPrefix: (l10n) => l10n.unable_to_load_the_next_page_of_tweets,
      errorScreenName: screenName,
      showReleaseNotes: false,
      emptyMessage: L10n.of(context).could_not_find_any_tweets_by_this_user,
    );
  }
}
