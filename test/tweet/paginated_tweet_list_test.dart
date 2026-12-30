import 'dart:async';

import 'package:dart_twitter_api/twitter_api.dart' show User;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:quax/catcher/exceptions.dart';
import 'package:quax/client/client.dart';
import 'package:quax/group/feed_refresh_controller.dart';
import 'package:quax/group/feed_scroll_controller.dart';
import 'package:quax/release_notes/release_notes_model.dart';
import 'package:quax/tweet/conversation.dart';
import 'package:quax/tweet/paginated_tweet_list.dart';
import 'package:quax/ui/errors.dart';
import 'package:quax/utils/paging.dart';

import '../ui/pump_app.dart';
import 'pump_tweets.dart';

final _baseTime = DateTime.utc(2026, 12, 29, 12, 0);

TweetChain _chain(String id, int minutesAgo) => TweetChain(
  id: id,
  tweets: [
    TweetWithCard()
      ..idStr = id
      ..text = 'Paginated post $id'
      ..fullText = 'Paginated post $id'
      ..displayTextRange = [0, 'Paginated post $id'.length]
      ..retweetCount = 0
      ..quoteCount = 0
      ..favoriteCount = 0
      ..replyCount = 0
      ..user = (User()
        ..idStr = 'u1'
        ..screenName = 'tester'
        ..name = 'Tester')
      ..createdAt = _baseTime.subtract(Duration(minutes: minutesAgo)),
  ],
  isPinned: false,
);

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 200));
  }
}

void main() {
  testWidgets('Should show the part of a page that could not be loaded above the tweets', (tester) async {
    final feed = TweetFeedController();
    addTearDown(feed.dispose);

    await pumpInApp(
        tester,
        withAppModels(PaginatedTweetList(
          feed: feed,
          loadPage: (cursor) async {
            feed.partialError.value = PagingError(RateLimitedException(), StackTrace.current);
            return (chains: <TweetChain>[], nextCursor: null);
          },
          username: null,
          firstPageErrorPrefix: (l10n) => 'Unable to load',
          newPageErrorPrefix: (l10n) => 'Unable to load more',
          emptyMessage: 'Nothing here',
        )));

    expect(find.widgetWithText(ErrorCard, 'Rate limited by 𝕏'), findsOneWidget,
        reason: 'Searches that were rate limited should be reported above what the other searches loaded');
    expect(find.text('Nothing here'), findsOneWidget,
        reason: 'A partial failure should not replace the page, which still shows what was loaded');
  });

  testWidgets('Should show the error of part of a page above it, without blocking the page',
      (tester) async {
    final feed = TweetFeedController();
    addTearDown(feed.dispose);

    await pumpInApp(
        tester,
        withAppModels(PaginatedTweetList(
          feed: feed,
          loadPage: (cursor) async {
            feed.partialError.value = PagingError(RateLimitedException(), StackTrace.current);
            return (chains: <TweetChain>[], nextCursor: null);
          },
          username: null,
          firstPageErrorPrefix: (l10n) => 'Unable to load',
          newPageErrorPrefix: (l10n) => 'Unable to load more',
          emptyMessage: 'Nothing here',
        )));

    expect(find.byType(ErrorCard), findsOneWidget, reason: 'The error of the part that failed shows above the page');
    expect(find.text('Nothing here'), findsOneWidget, reason: 'The page should render along with the error');
  });

  testWidgets('Should preserve exact covering item past halfway when refreshing with anchor == 0', (tester) async {
    final feed = TweetFeedController();
    final refreshButton = FeedRefreshController();
    final scrollController = FeedScrollController();
    addTearDown(feed.dispose);
    addTearDown(scrollController.dispose);

    final initial = [for (var i = 0; i < 20; i++) _chain('p$i', i + 10)];
    var page = initial;

    await pumpInApp(
      tester,
      MultiProvider(
        providers: [
          Provider<FeedRefreshController>.value(value: refreshButton),
          InheritedProvider<FeedScrollController>.value(value: scrollController),
          Provider<ReleaseNotesModel?>.value(value: null),
        ],
        child: NestedScrollView(
          controller: scrollController,
          floatHeaderSlivers: true,
          headerSliverBuilder: (_, _) => [const SliverAppBar(pinned: false, snap: true, floating: true, title: Text('Bar'))],
          body: withAppModels(
            PaginatedTweetList(
              feed: feed,
              loadPage: (cursor) async => (chains: page, nextCursor: null),
              username: null,
              onRefresh: () async {},
              firstPageErrorPrefix: (l10n) => 'Unable to load',
              newPageErrorPrefix: (l10n) => 'Unable to load more',
              emptyMessage: 'Nothing here',
            ),
          ),
        ),
      ),
      settle: false,
    );
    await _settle(tester);

    // Scroll until a post past halfway (index >= 10 of 20) covers the top of the viewport.
    await tester.dragUntilVisible(
      find.byWidgetPredicate((w) => w is TweetConversation && w.id == 'p18'),
      find.byType(CustomScrollView),
      const Offset(0, -300),
    );
    await _settle(tester);
    final viewportTop = tester.getTopLeft(find.byType(CustomScrollView)).dy;
    final coveringBefore = tester
        .widgetList<TweetConversation>(find.byType(TweetConversation))
        .map((w) => (id: w.id, rect: tester.getRect(find.byWidget(w))))
        .firstWhere((item) => item.rect.top <= viewportTop && item.rect.bottom > viewportTop);
    expect(
      int.parse(coveringBefore.id.substring(1)),
      greaterThanOrEqualTo(10),
      reason: 'Reproduces the PagedSliverList.separated 2*index >= items.length fallback to 0',
    );

    page = [_chain('n1', 1), ...initial.take(10)];
    unawaited(refreshButton.refresh());
    await _settle(tester);

    final targetFinder = find.byWidgetPredicate((w) => w is TweetConversation && w.id == coveringBefore.id);
    expect(targetFinder, findsOneWidget, reason: 'Covering post must stay rendered instead of jumping to index 0');
    expect(
      tester.getTopLeft(targetFinder).dy,
      closeTo(coveringBefore.rect.top, 2.0),
      reason: 'Refreshing PaginatedTweetList with anchor == 0 must preserve exact item index, not 2*index',
    );
    expect(find.text('1 new post above'), findsOneWidget, reason: 'Pill should report the single new post above');
  });

  testWidgets('Should preserve exact covering item near index 5 when refreshing with anchor == 0', (tester) async {
    final feed = TweetFeedController();
    final refreshButton = FeedRefreshController();
    final scrollController = FeedScrollController();
    addTearDown(feed.dispose);
    addTearDown(scrollController.dispose);

    final initial = [for (var i = 0; i < 20; i++) _chain('p$i', i + 10)];
    var page = initial;

    await pumpInApp(
      tester,
      MultiProvider(
        providers: [
          Provider<FeedRefreshController>.value(value: refreshButton),
          InheritedProvider<FeedScrollController>.value(value: scrollController),
          Provider<ReleaseNotesModel?>.value(value: null),
        ],
        child: NestedScrollView(
          controller: scrollController,
          floatHeaderSlivers: true,
          headerSliverBuilder: (_, _) => [const SliverAppBar(pinned: false, snap: true, floating: true, title: Text('Bar'))],
          body: withAppModels(
            PaginatedTweetList(
              feed: feed,
              loadPage: (cursor) async => (chains: page, nextCursor: null),
              username: null,
              onRefresh: () async {},
              firstPageErrorPrefix: (l10n) => 'Unable to load',
              newPageErrorPrefix: (l10n) => 'Unable to load more',
              emptyMessage: 'Nothing here',
            ),
          ),
        ),
      ),
      settle: false,
    );
    await _settle(tester);

    // Scroll down partway so the covering item is around index 3..7 (where 2*i was still < 20).
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -550));
    await _settle(tester);
    final viewportTop = tester.getTopLeft(find.byType(CustomScrollView)).dy;
    final coveringBefore = tester
        .widgetList<TweetConversation>(find.byType(TweetConversation))
        .map((w) => (id: w.id, rect: tester.getRect(find.byWidget(w))))
        .firstWhere((item) => item.rect.top <= viewportTop && item.rect.bottom > viewportTop);
    expect(coveringBefore.id, isNot('p0'), reason: 'User should be scrolled past the first post');

    page = [_chain('n1', 1), _chain('n2', 2), ...initial.take(10)];
    unawaited(refreshButton.refresh());
    await _settle(tester);

    final targetFinder = find.byWidgetPredicate((w) => w is TweetConversation && w.id == coveringBefore.id);
    expect(targetFinder, findsOneWidget, reason: 'Covering post must stay rendered after refresh');
    expect(
      tester.getTopLeft(targetFinder).dy,
      closeTo(coveringBefore.rect.top, 2.0),
      reason: 'Refreshing must not jump down to 2*index when anchor == 0',
    );
    expect(find.text('2 new posts above'), findsOneWidget, reason: 'Pill should report the two new posts above');
  });
}
