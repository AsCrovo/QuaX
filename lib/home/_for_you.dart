import 'dart:async';

import 'package:flutter_triple/flutter_triple.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:quax/client/accounts.dart';
import 'package:quax/client/client.dart';
import 'package:quax/tweet/date_filter.dart';
import 'package:quax/tweet/date_filter_widgets.dart';
import 'package:quax/tweet/media_filter.dart';
import 'package:quax/tweet/paginated_tweet_list.dart';
import 'package:quax/tweet/tweet_context_scope.dart';
import 'package:quax/user.dart';
import 'package:quax/generated/l10n.dart';


final UserWithExtra user = UserWithExtra.fromArguments(idStr: "1", possiblySensitive: false, screenName: "ForYou");

class ForYouTweets extends StatefulWidget {
  final TweetFeedController feed;

  const ForYouTweets(this.feed, {super.key});

  @override
  State<ForYouTweets> createState() => _ForYouTweetsState();
}

class _ForYouTweetsState extends State<ForYouTweets> with AutomaticKeepAliveClientMixin<ForYouTweets> {
  static const int pageSize = 20;
  int loadTweetsCounter = 0;
  late final StreamSubscription<void> _accountsChanges;
  FeedFilterStore? _filterStore;
  Disposer? _stopObservingFilters;
  MutedRepostsStore? _mutedRepostsStore;
  Disposer? _stopObservingMutedReposts;
  DateFilterStore? _dateFilterStore;
  Disposer? _stopObservingDate;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _accountsChanges = accountsChanged.listen((_) => _loadOnceLoggedIn());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final store = context.read<FeedFilterStore?>();
    if (!identical(store, _filterStore)) {
      _stopObservingFilters?.call();
      _filterStore = store;
      if (store != null) {
        widget.feed.setFilters(store.state);
        _stopObservingFilters = store.observer(onState: widget.feed.setFilters);
      }
    }
    final muted = context.read<MutedRepostsStore?>();
    if (!identical(muted, _mutedRepostsStore)) {
      _stopObservingMutedReposts?.call();
      _mutedRepostsStore = muted;
      if (muted != null) {
        widget.feed.setMutedReposts(muted.state);
        _stopObservingMutedReposts = muted.observer(onState: widget.feed.setMutedReposts);
      }
    }
    final dateStore = readOptionalProvider<DateFilterStore?>(context);
    if (!identical(dateStore, _dateFilterStore)) {
      _stopObservingDate?.call();
      _dateFilterStore = dateStore;
      if (dateStore != null) {
        widget.feed.setSelectedDate(dateStore.selectedDay);
        _stopObservingDate = dateStore.observer(onState: (next) => widget.feed.setSelectedDate(next.day));
      }
    }
  }

  @override
  void dispose() {
    _stopObservingFilters?.call();
    _stopObservingMutedReposts?.call();
    _stopObservingDate?.call();
    _accountsChanges.cancel();
    super.dispose();
  }

  void _loadOnceLoggedIn() {
    if (widget.feed.items.isEmpty) widget.feed.controller.refresh();
  }

  void incrementLoadTweetsCounter() {
    ++loadTweetsCounter;
  }

  int getLoadTweetsCounter() {
    return loadTweetsCounter;
  }

  Future<TweetPageResult> _loadTweets(String? cursor) async {
    final result = await Twitter.getTimelineTweets(
      'profile',
      cursor: cursor,
      count: pageSize,
      includeReplies: false,
      getTweetsCounter: getLoadTweetsCounter,
      incrementTweetsCounter: incrementLoadTweetsCounter,
    );
    return (chains: result.chains, nextCursor: result.cursorBottom);
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return TweetContextScope(
      child: PaginatedTweetList(
        feed: widget.feed,
        loadPage: _loadTweets,
        username: user.screenName,
        onRefresh: () async {},
        dateFilterStore: readOptionalProvider<DateFilterStore?>(context),
        dateJumpController: readOptionalProvider<DateJumpController?>(context),
        firstPageErrorPrefix: (l10n) => l10n.unable_to_load_the_tweets,
        newPageErrorPrefix: (l10n) => l10n.unable_to_load_the_next_page_of_tweets,
        emptyMessage: L10n.of(context).unable_to_load_the_tweets_for_the_feed,
      ),
    );
  }
}
