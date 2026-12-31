import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:dart_twitter_api/twitter_api.dart' show User;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:quax/catcher/exceptions.dart';
import 'package:quax/client/client.dart';
import 'package:quax/constants.dart';
import 'package:quax/group/feed_cache.dart';
import 'package:quax/group/feed_chunk.dart';
import 'package:quax/group/feed_refresh_controller.dart';
import 'package:quax/group/feed_scroll_controller.dart';
import 'package:quax/group/feed_tweet_list.dart';
import 'package:quax/group/refresh/background_refresh_model.dart';
import 'package:quax/group/refresh/background_refresh_state.dart';
import 'package:quax/group/refresh/full_refresh_banner.dart';
import 'package:quax/group/refresh/full_refresh_progress.dart';
import 'package:quax/group/refresh/shown_feed_id.dart';
import 'package:quax/group/shown_feed_model.dart';
import 'package:quax/group/unrelated_tweets_warning.dart';
import 'package:quax/release_notes/release_notes.dart';
import 'package:quax/release_notes/release_notes_card.dart';
import 'package:quax/release_notes/release_notes_model.dart';
import 'package:quax/tweet/conversation.dart';
import 'package:quax/tweet/new_posts_pill.dart';
import 'package:quax/tweet/tweet_skeleton.dart';
import 'package:quax/ui/errors.dart';

import '../fixtures.dart';
import '../helpers/recording_feed_cache.dart';
import '../helpers/regulated_fetch.dart';
import '../subscriptions/fixtures.dart';
import '../tweet/pump_tweets.dart';
import '../ui/fake_images.dart';
import '../ui/pump_app.dart';
import '../ui/skeleton_picture.dart';
import 'open_feed.dart';

final _posts = Twitter.parseSearchTimeline(
  fixture('SearchTimeline', 'from-flutterdev-filter-links', unstable: true).body,
).chains;

/// A cache the test fills, that tells its writes as the background refresh would.
class _Cache extends Fake implements FeedCache {
  final told = StreamController<String>.broadcast(sync: true);
  Map<String, List<CachedPage>> pages;
  Set<String> unrelated = {};

  _Cache(this.pages);

  @override
  Stream<String> get stored => told.stream;

  @override
  Future<Map<String, List<CachedPage>>> cachedPagesByChunk(Iterable<String> hashes) async => pages;

  @override
  Future<Set<String>> chunksWithUnrelatedPosts(Iterable<String> hashes) async => unrelated;

  @override
  Future<CachedPage?> cachedPageAfter(String hash, String cursor) async => null;

  @override
  Future<void> storeNextPage(String hash, String cursor, TweetStatus nextPage) async {}
}

/// The refresh of the app, telling the screens [state].
BackgroundRefreshModel _refresh(BackgroundRefreshState state) => BackgroundRefreshModel(
  cache: RecordingFeedCache(),
  fetch: ScriptedX().fetch,
  accounts: () => const [],
  accountsChanged: const Stream.empty(),
  feeds: () async => const {},
  shownFeed: ShownFeedId(),
  onAuthors: (_) {},
  random: Random(1),
)..update(state);

/// The refresh of the app, whose pulls [pull] answers.
class _PulledRefresh extends BackgroundRefreshModel {
  final Future<bool> Function(Set<String> hashes) pull;
  final ({int total, int remaining}) Function(Set<String> hashes)? progress;
  final Future<FullRefreshProgress> Function(
    Set<String> hashes, {
    RefreshCancelToken? cancelToken,
    void Function(FullRefreshProgress progress)? onProgress,
    Future<void> Function(FullRefreshProgress progress)? onChunkCompleted,
  })?
  refreshAll;
  bool runningFull = false;

  _PulledRefresh(this.pull, {this.progress, this.refreshAll})
    : super(
        cache: RecordingFeedCache(),
        fetch: ScriptedX().fetch,
        accounts: () => const [],
        accountsChanged: const Stream.empty(),
        feeds: () async => const {},
        shownFeed: ShownFeedId(),
        onAuthors: (_) {},
        random: Random(1),
      );

  @override
  bool get isFullRefreshRunning => runningFull;

  @override
  Future<bool> refreshFeed(Set<String> hashes) => pull(hashes);

  @override
  Future<FullRefreshProgress> refreshAllChunks(
    Set<String> hashes, {
    RefreshCancelToken? cancelToken,
    void Function(FullRefreshProgress progress)? onProgress,
    Future<void> Function(FullRefreshProgress progress)? onChunkCompleted,
  }) {
    final handler = refreshAll;
    if (handler != null) {
      return handler(
        hashes,
        cancelToken: cancelToken,
        onProgress: onProgress,
        onChunkCompleted: onChunkCompleted,
      );
    }
    return super.refreshAllChunks(
      hashes,
      cancelToken: cancelToken,
      onProgress: onProgress,
      onChunkCompleted: onChunkCompleted,
    );
  }

  @override
  ({int total, int remaining}) chunkRefreshProgress(Set<String> hashes) =>
      progress?.call(hashes) ?? super.chunkRefreshProgress(hashes);
}

Future<ShownFeedModel> _show(
  WidgetTester tester,
  _Cache cache, {
  List<FeedChunk>? chunks,
  List<Uri>? sent,
  int status = 200,
  Map<String, dynamic> prefs = const {},
  BackgroundRefreshState? refresh,
  BackgroundRefreshModel? refreshModel,
  ReleaseNotesModel? releaseNotes,
  FeedRefreshController? refreshButton,
  String? initialTopItem,
  FeedScrollController? scroll,
  void Function(String id)? onTopItemChanged,
}) async {
  final scrollController = scroll ?? FeedScrollController();
  final model = ShownFeedModel(
    cache: cache,
    chunks: chunks ?? [flutterDevChunk],
    onAuthors: (_) {},
    send: (uri) async {
      sent?.add(uri);
      return checkStatusCode(xResponse(status));
    },
  );
  await model.open();
  await pumpInApp(
    tester,
    MultiProvider(
      providers: [
        InheritedProvider<FeedScrollController>.value(value: scrollController),
        Provider<BackgroundRefreshModel?>.value(value: refreshModel ?? (refresh == null ? null : _refresh(refresh))),
        Provider<ReleaseNotesModel?>.value(value: releaseNotes),
        Provider<FeedRefreshController?>.value(value: refreshButton),
      ],
      // Under a floating bar, as in GroupFeedShell
      child: NestedScrollView(
        controller: scrollController,
        floatHeaderSlivers: true,
        headerSliverBuilder: (_, _) => [const SliverAppBar(pinned: false, snap: true, floating: true, title: Text('Bar'))],
        body: withAppModels(
          FeedTweetList(
            model: model,
            emptyMessage: 'Nothing here',
            initialTopItem: initialTopItem,
            onTopItemChanged: onTopItemChanged,
          ),
        ),
      ),
    ),
    settle: false,
    prefs: {optionMediaDisableAutoload: true, ...prefs},
  );
  await tester.pump();
  return model;
}

/// Lets the list rebuild, without waiting for the spinners and images that never settle.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 200));
  }
}

Map<String, List<CachedPage>> _cached(List<TweetChain> chains, {String? cursor}) => {
  flutterDevChunk.hash: [CachedPage(chains, cursor)],
};

void main() {
  setUpAll(() => HttpOverrides.global = FakeImageHttpOverrides());

  testWidgets('F38 Should build the list again on a pull', (tester) async {
    final sent = <Uri>[];
    final cache = _Cache(_cached(_posts.skip(1).toList()));
    await _show(tester, cache, sent: sent);
    cache.pages = _cached(_posts);

    await tester.fling(find.byType(TweetConversation).first, const Offset(0, 400), 1000);
    await _settle(tester);

    expect(
      find.byWidgetPredicate((w) => w is TweetConversation && w.id == _posts.first.id),
      findsOneWidget,
      reason: 'The newest post the refresh stored shows at the top',
    );
    expect(sent, isEmpty, reason: 'The list itself asks X nothing: the refresh does');
  });

  testWidgets('Should show the posts a pull brought, once X answered', (tester) async {
    final answer = Completer<bool>();
    final asked = <Set<String>>[];
    final cache = _Cache(_cached(_posts.skip(1).toList()));
    await _show(
      tester,
      cache,
      refreshModel: _PulledRefresh((hashes) {
        asked.add(hashes);
        return answer.future;
      }),
    );
    final newest = find.byWidgetPredicate((w) => w is TweetConversation && w.id == _posts.first.id);

    await tester.fling(find.byType(TweetConversation).first, const Offset(0, 400), 1000);
    await _settle(tester);
    expect(asked, [
      {flutterDevChunk.hash},
    ], reason: 'A pull refreshes the feed once');
    expect(find.byType(RefreshProgressIndicator), findsOneWidget, reason: 'The pull waits for X');

    cache.pages = _cached(_posts);
    answer.complete(true);
    await _settle(tester);

    expect(newest, findsOneWidget, reason: 'The post X just gave shows at the top');
  });

  testWidgets('Should show the error of a pull X did not answer', (tester) async {
    final refresh = _PulledRefresh((_) async => false)
      ..update(
        BackgroundRefreshState(
          toLoad: {flutterDevChunk.hash},
          accountErrors: {
            'alice': (
              error: RateLimitedException(null),
              hash: flutterDevChunk.hash,
              account: 'alice',
              endpoint: searchTimelinePath,
              sent: 1,
            ),
          },
        ),
      );
    await _show(tester, _Cache(_cached(_posts)), refreshModel: refresh);
    double cardBottom() => tester.getBottomLeft(find.byType(ErrorCard, skipOffstage: false)).dy;
    final listTop = tester.getTopLeft(find.byType(CustomScrollView)).dy;
    expect(cardBottom(), lessThanOrEqualTo(listTop), reason: 'The card waits above the list');

    await tester.fling(find.byType(TweetConversation).first, const Offset(0, 400), 1000);
    await _settle(tester);

    expect(cardBottom(), greaterThan(listTop), reason: 'The user learns why the pull brought nothing');
  });

  group('F48: back to the top', () {
    Finder newest() => find.byWidgetPredicate((w) => w is TweetConversation && w.id == _posts.first.id);
    double topOfList(WidgetTester tester) => tester.getTopLeft(find.byType(CustomScrollView)).dy + 4;

    testWidgets('Should jump to the top of a list opened on the post kept', (tester) async {
      final scroll = FeedScrollController();
      await _show(tester, _Cache(_cached(_posts)), initialTopItem: _posts[5].id, scroll: scroll);
      await tester.drag(find.byType(CustomScrollView), const Offset(0, -300));
      await _settle(tester);

      unawaited(scroll.scrollToTop(animate: true));
      await tester.pump();
      await tester.pump();

      expect(tester.getTopLeft(newest()).dy, topOfList(tester), reason: 'No animation through posts laid out anew');
    });

    testWidgets('Should keep the bar and the posts in place once scrolled back to the top', (tester) async {
      await _show(tester, _Cache(_cached(_posts)), initialTopItem: _posts[1].id);

      await tester.drag(find.byType(CustomScrollView), const Offset(0, 1500));
      await _settle(tester);

      expect(tester.getTopLeft(find.text('Bar')).dy, greaterThanOrEqualTo(0), reason: 'The bar stays shown');
      expect(tester.getTopLeft(newest()).dy, topOfList(tester), reason: 'The newest post stays at the top');
    });

    testWidgets('Should animate once the list went back to its top', (tester) async {
      final scroll = FeedScrollController();
      await _show(tester, _Cache(_cached(_posts)), initialTopItem: _posts[1].id, scroll: scroll);
      await tester.fling(find.byType(CustomScrollView), const Offset(0, 3000), 3000);
      await _settle(tester);
      expect(tester.getTopLeft(newest()).dy, topOfList(tester), reason: 'The user scrolled back to the top');
      await tester.drag(find.byType(CustomScrollView), const Offset(0, -300));
      await _settle(tester);

      unawaited(scroll.scrollToTop(animate: true));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.getTopLeft(newest()).dy, lessThan(topOfList(tester)), reason: 'It animates over the whole way');

      await _settle(tester);
      expect(tester.getTopLeft(newest()).dy, topOfList(tester), reason: 'It ends at the top');
    });
  });

  testWidgets('F43 Should show the loading while a chunk was never loaded', (tester) async {
    await _show(tester, _Cache({}), refresh: BackgroundRefreshState(toLoad: {flutterDevChunk.hash}));

    expect(find.byType(TweetsSkeletonPage), findsOneWidget, reason: 'The refresh will load the feed');
  });

  testWidgets('Should fade from the skeleton to the posts once they load', (tester) async {
    final cache = _Cache({});
    await _show(tester, cache, refresh: BackgroundRefreshState(toLoad: {flutterDevChunk.hash}));

    cache.pages = _cached(_posts);
    cache.told.add(flutterDevChunk.hash);
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 125));
    final post = find.byType(TweetConversation).first;
    expect(skeletonOverContent(tester), closeTo(0.5, 0.1), reason: 'The skeleton should be halfway out');
    expect(
      find.ancestor(of: post, matching: find.byType(Opacity)),
      findsNothing,
      reason: 'Drawing a whole page through a transparent layer at each frame makes openings lag',
    );

    await tester.pump(const Duration(milliseconds: 200));
    expect(skeletonOverContent(tester), 0, reason: 'The posts should end fully shown');
  });

  testWidgets('Should show no skeleton when posts replace the message of an empty feed', (tester) async {
    final cache = _Cache({});
    await _show(tester, cache, refresh: const BackgroundRefreshState(toLoad: {}));

    cache.pages = _cached(_posts);
    cache.told.add(flutterDevChunk.hash);
    await tester.pump();
    await tester.pump();
    expect(find.byType(TweetConversation), findsWidgets, reason: 'The posts should show');
    expect(find.byType(TweetsSkeletonPage), findsNothing, reason: 'Nothing was loading on the screen');
  });

  testWidgets('F43 Should show the message of an empty feed once X answered its chunks with no post', (tester) async {
    await _show(tester, _Cache({}), refresh: const BackgroundRefreshState(toLoad: {}));

    expect(find.text('Nothing here'), findsOneWidget, reason: 'X answered, with no post, so nothing is cached');
  });

  testWidgets('F43 Should show the error of a feed that failed to load, rather than a loading', (tester) async {
    await _show(
      tester,
      _Cache({}),
      refresh: BackgroundRefreshState(
        toLoad: {flutterDevChunk.hash},
        chunkErrors: {
          flutterDevChunk.hash: (
            error: NotFoundException(),
            hash: flutterDevChunk.hash,
            account: 'alice',
            endpoint: searchTimelinePath,
            sent: 1,
          ),
        },
      ),
    );

    expect(find.byType(TweetsSkeletonPage), findsNothing, reason: 'The load ended');
    expect(find.byType(ErrorCard), findsOneWidget, reason: 'The user learns why the feed stays empty');
  });

  testWidgets('F67 Should hide the release notes once the list is built again', (tester) async {
    final notes = ReleaseNotesModel('4.20.1')
      ..update(const [
        ReleaseNote(version: '4.20.1', notes: ['Latest']),
      ]);
    await _show(tester, _Cache(_cached(_posts)), releaseNotes: notes);
    expect(find.byType(ReleaseNotesCard), findsOneWidget, reason: 'The notes of the new version show above the feed');

    await tester.fling(find.byType(TweetConversation).first, const Offset(0, 400), 1000);
    await _settle(tester);

    expect(find.byType(ReleaseNotesCard), findsNothing, reason: 'A pull hides them, as no request can fail');
  });

  testWidgets('F39 Should build the list again from the refresh button of the bar, without any request', (
    tester,
  ) async {
    final sent = <Uri>[];
    final button = FeedRefreshController();
    final cache = _Cache(_cached(_posts.skip(1).toList()));
    await _show(tester, cache, sent: sent, refreshButton: button);
    cache.pages = _cached(_posts);

    unawaited(button.refresh());
    await _settle(tester);

    expect(
      find.byWidgetPredicate((w) => w is TweetConversation && w.id == _posts.first.id),
      findsOneWidget,
      reason: 'The button does what a pull does',
    );
    expect(sent, isEmpty, reason: 'It asks X nothing');
  });

  testWidgets('F54 Should show the error of a next page at the bottom, with Retry', (tester) async {
    final model = await _show(tester, _Cache(_cached(_posts, cursor: 'next')), status: 503);

    await model.loadMore();
    await tester.pump();
    await tester.dragUntilVisible(find.text('Retry'), find.byType(CustomScrollView), const Offset(0, -500));

    expect(find.text('Retry'), findsOneWidget, reason: 'The error card at the bottom stays, with its action');
  });

  testWidgets('F68 Should warn about posts of accounts the feed does not follow', (tester) async {
    await _show(tester, _Cache(_cached(_posts))..unrelated = {flutterDevChunk.hash});

    expect(find.byType(UnrelatedTweetsWarning), findsOneWidget, reason: 'The chunk got posts of other accounts');
  });

  testWidgets('F68 Should not warn about them when the user turned the warning off', (tester) async {
    await _show(
      tester,
      _Cache(_cached(_posts))..unrelated = {flutterDevChunk.hash},
      prefs: {optionDisableWarningsForUnrelatedPostsInFeed: true},
    );

    expect(find.byType(UnrelatedTweetsWarning), findsNothing, reason: 'The user turned the warning off');
  });

  testWidgets('F38 Should end on the newest post at the top, when keep scroll on refresh is disabled', (tester) async {
    final button = FeedRefreshController();
    await _show(
      tester,
      _Cache(_cached(_posts)),
      refreshButton: button,
      initialTopItem: _posts[5].id,
      prefs: {optionKeepScrollOnRefresh: false},
    );
    final newest = find.byWidgetPredicate((w) => w is TweetConversation && w.id == _posts.first.id);
    expect(
      tester.getTopLeft(find.byWidgetPredicate((w) => w is TweetConversation && w.id == _posts[5].id)).dy,
      tester.getTopLeft(find.byType(CustomScrollView)).dy,
      reason: 'The list opened on the post kept',
    );

    unawaited(button.refresh());
    await _settle(tester);

    expect(
      tester.getTopLeft(newest).dy,
      tester.getTopLeft(find.byType(CustomScrollView)).dy + 4,
      reason: 'With keep scroll on refresh off, refreshing jumps back to the newest post',
    );
  });

  testWidgets('Should keep the reading post in place and show new posts pill on refresh by default', (tester) async {
    final button = FeedRefreshController();
    final initial = _posts.skip(2).toList();
    final cache = _Cache(_cached(initial));
    await _show(tester, cache, refreshButton: button, initialTopItem: initial[3].id);
    final readingPost = find.byWidgetPredicate((w) => w is TweetConversation && w.id == initial[3].id);
    final topBefore = tester.getTopLeft(readingPost).dy;
    expect(
      topBefore,
      tester.getTopLeft(find.byType(CustomScrollView)).dy,
      reason: 'The list opened on the reading post',
    );

    cache.pages = _cached(_posts);
    unawaited(button.refresh());
    await _settle(tester);

    expect(
      tester.getTopLeft(readingPost).dy,
      topBefore,
      reason: 'Keeping reading position on refresh should keep the current post stationary',
    );
    expect(find.byType(NewPostsPill), findsOneWidget, reason: 'A pill should report the new posts above');
    expect(find.text('2 new posts above'), findsOneWidget, reason: 'Two newer posts were inserted above');

    await tester.tap(find.text('2 new posts above'));
    await _settle(tester);

    final newest = find.byWidgetPredicate((w) => w is TweetConversation && w.id == _posts.first.id);
    expect(
      tester.getTopLeft(newest).dy,
      tester.getTopLeft(find.byType(CustomScrollView)).dy + 4,
      reason: 'Tapping the pill should jump back to the newest post',
    );
    expect(find.byType(NewPostsPill), findsNothing, reason: 'The pill clears after jumping to the top');
  });

  testWidgets('Should decrement new posts pill while scrolling up and never rebound when scrolling back down', (
    tester,
  ) async {
    final button = FeedRefreshController();
    final initial = _posts.skip(3).toList();
    final cache = _Cache(_cached(initial));
    await _show(
      tester,
      cache,
      refreshButton: button,
      initialTopItem: initial[2].id,
      prefs: {optionNewPostsPillTimeoutSeconds: 0},
    );

    cache.pages = _cached(_posts);
    unawaited(button.refresh());
    await _settle(tester);
    expect(find.text('3 new posts above'), findsOneWidget, reason: 'Three newer posts were inserted above');

    int? readPillCount() {
      final pills = tester.widgetList<NewPostsPill>(find.byType(NewPostsPill));
      return pills.isEmpty ? null : pills.first.count;
    }

    int? loweredCount;
    for (var i = 0; i < 40; i++) {
      await tester.drag(find.byType(CustomScrollView), const Offset(0, 80));
      await tester.pump();
      await tester.pump();
      final current = readPillCount();
      if (current != null && current > 0 && current < 3) {
        loweredCount = current;
        break;
      }
      if (current == null || current == 0) break;
    }
    expect(loweredCount, isNotNull, reason: 'Scrolling upward into newly inserted posts should decrement the pill');
    expect(loweredCount!, lessThan(3), reason: 'At least one new post should have been marked seen');

    // Scroll back down; the count must stay strictly non-increasing.
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -400));
    await _settle(tester);
    expect(
      readPillCount(),
      loweredCount,
      reason: 'Scrolling back down must never rebound the new posts count',
    );

    // Scrolling all the way to the top clears the pill completely.
    await tester.fling(find.byType(CustomScrollView), const Offset(0, 4000), 3000);
    await _settle(tester);
    expect(find.byType(NewPostsPill), findsNothing, reason: 'Pill should hide once all new posts are seen at top');
  });

  testWidgets('Should auto-dismiss new posts pill after configured timeout seconds in FeedTweetList', (tester) async {
    final button = FeedRefreshController();
    final initial = _posts.skip(2).toList();
    final cache = _Cache(_cached(initial));
    await _show(
      tester,
      cache,
      refreshButton: button,
      initialTopItem: initial[3].id,
      prefs: {optionNewPostsPillTimeoutSeconds: 5},
    );

    cache.pages = _cached(_posts);
    unawaited(button.refresh());
    await _settle(tester);
    expect(find.byType(NewPostsPill), findsOneWidget, reason: 'Pill should still be visible at 2 seconds');

    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(NewPostsPill), findsOneWidget, reason: 'Pill should still be visible before timeout elapses');

    await tester.pump(const Duration(seconds: 3));
    await tester.pump();
    expect(find.byType(NewPostsPill), findsNothing, reason: 'Pill should auto-dismiss after 5 seconds');
  });

  testWidgets('F37 Should open at the top when the post kept is no longer listed', (tester) async {
    await _show(tester, _Cache(_cached(_posts)), initialTopItem: 'gone');

    expect(
      tester.getTopLeft(find.byWidgetPredicate((w) => w is TweetConversation && w.id == _posts.first.id)).dy,
      tester.getTopLeft(find.byType(CustomScrollView)).dy + 4,
      reason: 'The post kept left the cache, so the list opens on its newest post',
    );
  });

  testWidgets('F55 Should keep the cards of the refresh above the posts, without moving them', (tester) async {
    await _show(
      tester,
      _Cache(_cached(_posts)),
      refresh: BackgroundRefreshState(
        toLoad: {flutterDevChunk.hash},
        accountErrors: {
          'alice': (
            error: NotFoundException(),
            hash: flutterDevChunk.hash,
            account: 'alice',
            endpoint: searchTimelinePath,
            sent: 1,
          ),
        },
      ),
    );

    expect(
      tester.getTopLeft(find.byWidgetPredicate((w) => w is TweetConversation && w.id == _posts.first.id)).dy,
      tester.getTopLeft(find.byType(CustomScrollView)).dy + 4,
      reason: 'The newest post stays at the top of the screen',
    );
    await tester.drag(find.byType(CustomScrollView), const Offset(0, 300));
    await tester.pump();
    expect(find.byType(ErrorCard), findsOneWidget, reason: 'The card shows when the user scrolls up');
  });

  testWidgets('F43 Should show the card of an account in place of an empty list', (tester) async {
    await _show(
      tester,
      _Cache({}),
      refresh: BackgroundRefreshState(
        toLoad: {flutterDevChunk.hash},
        accountErrors: {
          'alice': (
            error: NotFoundException(),
            hash: flutterDevChunk.hash,
            account: 'alice',
            endpoint: searchTimelinePath,
            sent: 1,
          ),
        },
      ),
    );

    expect(find.byType(ErrorCard), findsOneWidget, reason: 'X refused alice, the only account');
    expect(find.text('Nothing here'), findsNothing, reason: 'The feed is not empty, it could not load');
  });

  testWidgets('Should show above the posts that an account is needed', (tester) async {
    await _show(
      tester,
      _Cache(_cached(_posts)),
      refresh: BackgroundRefreshState(toLoad: const {}, guestError: NoAccountAvailableException()),
    );

    expect(find.byType(ErrorCard, skipOffstage: false), findsOneWidget,
        reason: 'A pull without account would seem to do nothing');
  });

  group('Keep reading position on refresh regressions', () {
    final baseTime = DateTime.utc(2026, 12, 29, 12, 0);

    TweetChain syntheticChain(String id, int minutesAgo) => TweetChain(
      id: id,
      isPinned: false,
      tweets: [
        TweetWithCard()
          ..idStr = id
          ..text = 'Synthetic post $id'
          ..fullText = 'Synthetic post $id'
          ..displayTextRange = [0, 'Synthetic post $id'.length]
          ..retweetCount = 0
          ..quoteCount = 0
          ..favoriteCount = 0
          ..replyCount = 0
          ..user = (User()
            ..idStr = 'u1'
            ..screenName = 'tester'
            ..name = 'Tester')
          ..createdAt = baseTime.subtract(Duration(minutes: minutesAgo)),
      ],
      isPinned: false,
    );

    Finder chainFinder(String id) => find.byWidgetPredicate((w) => w is TweetConversation && w.id == id);

    testWidgets('Should preserve scrolled reading post when anchor starts at 0 and app-bar refresh is tapped', (
      tester,
    ) async {
      final button = FeedRefreshController();
      final initial = [for (var i = 0; i < 15; i++) syntheticChain('p$i', i + 5)];
      final cache = _Cache(_cached(initial));
      await _show(tester, cache, refreshButton: button);

      // Scroll down while anchor is still 0 (not reopened from initialTopItem).
      await tester.drag(find.byType(CustomScrollView), const Offset(0, -600));
      await _settle(tester);
      final viewportTop = tester.getTopLeft(find.byType(CustomScrollView)).dy;
      final coveringBefore = tester
          .widgetList<TweetConversation>(find.byType(TweetConversation))
          .map((w) => (id: w.id, rect: tester.getRect(find.byWidget(w))))
          .firstWhere((item) => item.rect.top <= viewportTop && item.rect.bottom > viewportTop);
      expect(coveringBefore.id, isNot('p0'), reason: 'User must have scrolled past the first post');

      final refreshed = [syntheticChain('n1', 1), syntheticChain('n2', 2), ...initial];
      cache.pages = _cached(refreshed);
      unawaited(button.refresh());
      await _settle(tester);

      final topAfter = tester.getTopLeft(chainFinder(coveringBefore.id)).dy;
      expect(
        topAfter,
        closeTo(coveringBefore.rect.top, 2.0),
        reason: 'Refreshing from the app-bar button with anchor == 0 must keep the covering post stationary',
      );
      expect(find.text('2 new posts above'), findsOneWidget, reason: 'Pill should report the two prepended posts');
    });

    testWidgets('Should keep reading anchor past 100 posts when cache trims oldest pages on refresh', (tester) async {
      final button = FeedRefreshController();
      final initial = [for (var i = 0; i < 120; i++) syntheticChain('p$i', i + 10)];
      final cache = _Cache(_cached(initial));
      await _show(tester, cache, refreshButton: button, initialTopItem: 'p110');
      final topBefore = tester.getTopLeft(chainFinder('p110')).dy;

      // Simulate FeedCache._trimToMaxPosts dropping p80..p119 after refresh.
      final trimmed = [syntheticChain('n0', 1), ...initial.take(80)];
      cache.pages = _cached(trimmed, cursor: 'cursor-after-p79');
      unawaited(button.refresh());
      await _settle(tester);

      expect(chainFinder('p110'), findsOneWidget, reason: 'Anchor p110 must not vanish when cache trims past 100 posts');
      expect(
        tester.getTopLeft(chainFinder('p110')).dy,
        closeTo(topBefore, 2.0),
        reason: 'Anchor p110 should remain stationary on screen',
      );
      expect(find.text('1 new post above'), findsOneWidget, reason: 'Pill should report the single new post above');
    });

    testWidgets('Should keep anchor from chunk B when refreshing chunk A jumps frontier forward', (tester) async {
      final chunkA = SharedSearchFeedChunk([account('alice')], includeReplies: true, includeRetweets: true);
      final chunkB = SharedSearchFeedChunk([account('bob')], includeReplies: true, includeRetweets: true);
      final button = FeedRefreshController();
      final cache = _Cache({
        chunkA.hash: [
          CachedPage([syntheticChain('a10', 10), syntheticChain('a300', 300)], 'a-old'),
        ],
        chunkB.hash: [
          CachedPage([syntheticChain('b20', 20), syntheticChain('b240', 240)], 'b-old'),
        ],
      });
      await _show(
        tester,
        cache,
        chunks: [chunkA, chunkB],
        refreshButton: button,
        initialTopItem: 'b240',
      );
      final topBefore = tester.getTopLeft(chainFinder('b240')).dy;

      // Chunk A refreshes with newer disjoint posts whose oldest is 5 min ago (would squeeze b240 into held).
      cache.pages = {
        chunkA.hash: [
          CachedPage([syntheticChain('a1', 1), syntheticChain('a5', 5)], 'a-fresh'),
        ],
        chunkB.hash: cache.pages[chunkB.hash]!,
      };
      unawaited(button.refresh());
      await _settle(tester);

      expect(chainFinder('b240'), findsOneWidget, reason: 'b240 must stay visible instead of being squeezed into held');
      expect(
        tester.getTopLeft(chainFinder('b240')).dy,
        closeTo(topBefore, 2.0),
        reason: 'Anchor b240 should remain stationary on screen',
      );
      expect(find.text('2 new posts above'), findsOneWidget, reason: 'Two new posts from chunk A appeared above');
    });

    testWidgets('Should jump to latest with a visible notice when refresh has zero overlap', (tester) async {
      final button = FeedRefreshController();
      final initial = [for (var i = 0; i < 10; i++) syntheticChain('old$i', 100 + i)];
      final cache = _Cache(_cached(initial));
      await _show(tester, cache, refreshButton: button, initialTopItem: 'old5');

      final fresh = [for (var i = 0; i < 10; i++) syntheticChain('fresh$i', i + 1)];
      cache.pages = _cached(fresh, cursor: 'fresh-cursor');
      unawaited(button.refresh());
      await _settle(tester);

      expect(
        tester.getTopLeft(chainFinder('fresh0')).dy,
        tester.getTopLeft(find.byType(CustomScrollView)).dy + 4,
        reason: 'Disjoint refresh must reset to the newest post at the top',
      );
      expect(
        find.text('Jumped to latest posts'),
        findsOneWidget,
        reason: 'Falling back to latest on a gap must show a clear user-visible SnackBar',
      );
    });

    testWidgets('Should show multi-chunk progress hint and count only interleaved posts above the anchor', (
      tester,
    ) async {
      final chunkA = SharedSearchFeedChunk([account('alice')], includeReplies: true, includeRetweets: true);
      final chunkB = SharedSearchFeedChunk([account('bob')], includeReplies: true, includeRetweets: true);
      final button = FeedRefreshController();
      var pullCount = 0;
      final refreshModel = _PulledRefresh(
        (_) async {
          pullCount++;
          return true;
        },
        progress: (_) => (total: 2, remaining: pullCount == 1 ? 1 : 0),
      );
      final cache = _Cache({
        chunkA.hash: [
          CachedPage(
            [
              syntheticChain('a1', 1),
              syntheticChain('a5', 5),
              syntheticChain('anchor10', 10),
              syntheticChain('a15', 15),
            ],
            'a-next',
          ),
        ],
        chunkB.hash: [
          CachedPage([syntheticChain('b20', 20)], 'b-next'),
        ],
      });
      await _show(
        tester,
        cache,
        chunks: [chunkA, chunkB],
        refreshButton: button,
        refreshModel: refreshModel,
        initialTopItem: 'anchor10',
        prefs: const {optionRefreshAllChunks: false},
      );
      final topBefore = tester.getTopLeft(chainFinder('anchor10')).dy;

      // Pull 1: chunk A refreshes (1/2 done, 1 remaining -> shows progress SnackBar).
      unawaited(button.refresh());
      await _settle(tester);
      expect(
        find.text('Refreshed 1/2 feed parts (1 remaining; pull again or wait for sync)'),
        findsOneWidget,
        reason: 'Multi-chunk pull should inform user that another older chunk still remains',
      );

      // Pull 2: chunk B returns one post interleaved ABOVE anchor (b3) and one BELOW anchor (b12).
      cache.pages = {
        chunkA.hash: cache.pages[chunkA.hash]!,
        chunkB.hash: [
          CachedPage([syntheticChain('b3', 3), syntheticChain('b12', 12), syntheticChain('b20', 20)], 'b-next'),
        ],
      };
      unawaited(button.refresh());
      await _settle(tester);

      expect(
        tester.getTopLeft(chainFinder('anchor10')).dy,
        closeTo(topBefore, 2.0),
        reason: 'Anchor must stay stationary when interleaved posts arrive above and below',
      );
      expect(chainFinder('b12'), findsOneWidget, reason: 'Interleaved post below anchor is rendered');
      expect(find.text('1 new post above'), findsOneWidget, reason: 'Only b3 above anchor should be counted, not b12');
      expect(
        find.text('Refreshed 1/2 feed parts (1 remaining; pull again or wait for sync)'),
        findsNothing,
        reason: 'Progress hint clears once remaining chunks reach 0',
      );
    });
  });

  group('Full multi-chunk refresh banner and controls', () {
    TweetChain syntheticChain(String id, int minutesAgo) => TweetChain(
      id: id,
      isPinned: false,
      tweets: [
        TweetWithCard()
          ..idStr = id
          ..text = 'Synthetic post $id'
          ..fullText = 'Synthetic post $id'
          ..displayTextRange = [0, 'Synthetic post $id'.length]
          ..retweetCount = 0
          ..quoteCount = 0
          ..favoriteCount = 0
          ..replyCount = 0
          ..user = (User()
            ..idStr = 'u-$id'
            ..name = 'User $id'
            ..screenName = 'user_$id')
          ..createdAt = DateTime.utc(2026, 1, 1, 12).subtract(Duration(minutes: minutesAgo)),
      ],
    );

    Finder chainFinder(String id) => find.byWidgetPredicate((w) => w is TweetConversation && w.id == id);

    testWidgets('Should show live banner, guard re-entry, preserve anchor, and report final pill count', (
      tester,
    ) async {
      final chunkA = SharedSearchFeedChunk([account('alice')], includeReplies: true, includeRetweets: true);
      final chunkB = SharedSearchFeedChunk([account('bob')], includeReplies: true, includeRetweets: true);
      final chunkC = SharedSearchFeedChunk([account('carol')], includeReplies: true, includeRetweets: true);
      final button = FeedRefreshController();
      final step1 = Completer<void>();
      final step2 = Completer<void>();
      final step3 = Completer<void>();
      var fullCalls = 0;
      late _PulledRefresh refreshModel;
      refreshModel = _PulledRefresh(
        (_) async => true,
        refreshAll: (hashes, {cancelToken, onProgress, onChunkCompleted}) async {
          fullCalls++;
          refreshModel.runningFull = true;
          final estimator = FullRefreshEstimator(initialPerChunk: const Duration(seconds: 4));
          var p = estimator.start(hashes.length, now: DateTime(2026, 1, 1, 12));
          onProgress?.call(p);

          await step1.future;
          p = estimator.recordCompleted(p, elapsed: const Duration(seconds: 3), now: DateTime(2026, 1, 1, 12, 0, 3));
          onProgress?.call(p);
          await onChunkCompleted?.call(p);

          await step2.future;
          p = estimator.recordCompleted(p, elapsed: const Duration(seconds: 3), now: DateTime(2026, 1, 1, 12, 0, 6));
          onProgress?.call(p);
          await onChunkCompleted?.call(p);

          await step3.future;
          p = estimator.recordCompleted(p, elapsed: const Duration(seconds: 3), now: DateTime(2026, 1, 1, 12, 0, 9));
          onProgress?.call(p);
          await onChunkCompleted?.call(p);

          final done = estimator.finish(p, FullRefreshStopReason.completed, now: DateTime(2026, 1, 1, 12, 0, 9));
          refreshModel.runningFull = false;
          onProgress?.call(done);
          return done;
        },
      );
      final cache = _Cache({
        chunkA.hash: [
          CachedPage([syntheticChain('a5', 5), syntheticChain('anchor10', 10)], 'a-next'),
        ],
        chunkB.hash: [
          CachedPage([syntheticChain('b15', 15)], 'b-next'),
        ],
        chunkC.hash: [
          CachedPage([syntheticChain('c20', 20)], 'c-next'),
        ],
      });
      await _show(
        tester,
        cache,
        chunks: [chunkA, chunkB, chunkC],
        refreshButton: button,
        refreshModel: refreshModel,
        initialTopItem: 'anchor10',
      );
      final topBefore = tester.getTopLeft(chainFinder('anchor10')).dy;

      unawaited(button.refresh());
      await _settle(tester);
      expect(find.byType(FullRefreshProgressBanner), findsOneWidget, reason: 'Banner shows during full refresh');
      expect(find.textContaining('Refreshing chunks 0/3'), findsOneWidget, reason: 'Banner shows initial 0/3');
      expect(find.byType(LinearProgressIndicator), findsOneWidget, reason: 'Progress bar is rendered');

      // Re-pull while running should not start a second loop.
      unawaited(button.refresh());
      await _settle(tester);
      expect(fullCalls, 1, reason: 'Re-entrant refresh must be ignored');
      expect(
        find.text('Already refreshing all feed parts; wait a moment or tap Cancel'),
        findsOneWidget,
        reason: 'User gets feedback when pulling again during full refresh',
      );

      // Update cache with new posts from chunks A and B (above anchor) and finish sequentially.
      cache.pages = {
        chunkA.hash: [
          CachedPage([syntheticChain('a1', 1), syntheticChain('a5', 5), syntheticChain('anchor10', 10)], 'a-next'),
        ],
        chunkB.hash: [
          CachedPage([syntheticChain('b2', 2), syntheticChain('b15', 15)], 'b-next'),
        ],
        chunkC.hash: cache.pages[chunkC.hash]!,
      };
      step1.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.textContaining('Refreshing chunks 1/3'), findsOneWidget, reason: 'Banner updates to 1/3');

      step2.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.textContaining('Refreshing chunks 2/3'), findsOneWidget, reason: 'Banner updates to 2/3');

      step3.complete();
      await _settle(tester);

      expect(find.byType(FullRefreshProgressBanner), findsNothing, reason: 'Banner disappears when finished');
      expect(find.text('Refreshed all 3/3 chunks'), findsOneWidget, reason: 'Completion SnackBar is shown');
      expect(
        tester.getTopLeft(chainFinder('anchor10')).dy,
        closeTo(topBefore, 2.0),
        reason: 'Anchor post remains stationary after single rebuild at the end',
      );
      expect(find.text('2 new posts above'), findsOneWidget, reason: 'Pill counts both new posts above anchor');
    });

    testWidgets('Should cancel full refresh gracefully from the banner button', (tester) async {
      final chunkA = SharedSearchFeedChunk([account('alice')], includeReplies: true, includeRetweets: true);
      final chunkB = SharedSearchFeedChunk([account('bob')], includeReplies: true, includeRetweets: true);
      final chunkC = SharedSearchFeedChunk([account('carol')], includeReplies: true, includeRetweets: true);
      final button = FeedRefreshController();
      final gate = Completer<void>();
      late _PulledRefresh refreshModel;
      refreshModel = _PulledRefresh(
        (_) async => true,
        refreshAll: (hashes, {cancelToken, onProgress, onChunkCompleted}) async {
          refreshModel.runningFull = true;
          final estimator = FullRefreshEstimator();
          var p = estimator.start(hashes.length, now: DateTime(2026, 1, 1, 12));
          onProgress?.call(p);
          await gate.future;
          p = estimator.recordCompleted(p, elapsed: const Duration(seconds: 2), now: DateTime(2026, 1, 1, 12, 0, 2));
          onProgress?.call(p);
          await onChunkCompleted?.call(p);
          final reason = (cancelToken?.isCancelled ?? false)
              ? FullRefreshStopReason.cancelled
              : FullRefreshStopReason.completed;
          final finished = estimator.finish(p, reason, now: DateTime(2026, 1, 1, 12, 0, 2));
          refreshModel.runningFull = false;
          onProgress?.call(finished);
          return finished;
        },
      );
      final cache = _Cache({
        chunkA.hash: [
          CachedPage([syntheticChain('a5', 5)], 'a-next'),
        ],
        chunkB.hash: [
          CachedPage([syntheticChain('b10', 10)], 'b-next'),
        ],
        chunkC.hash: [
          CachedPage([syntheticChain('c15', 15)], 'c-next'),
        ],
      });
      await _show(tester, cache, chunks: [chunkA, chunkB, chunkC], refreshButton: button, refreshModel: refreshModel);

      unawaited(button.refresh());
      await _settle(tester);
      await tester.tap(find.text('Cancel'));
      await tester.pump();
      expect(find.text('Cancelling… (0/3)'), findsOneWidget, reason: 'Banner reflects pending cancellation');

      gate.complete();
      await _settle(tester);

      expect(find.byType(FullRefreshProgressBanner), findsNothing, reason: 'Banner closes after cancel settles');
      expect(find.text('Cancelled after 1/3 chunks'), findsOneWidget, reason: 'Cancel SnackBar reports saved count');
    });

    testWidgets('Should not show full refresh banner for single-chunk feeds', (tester) async {
      final button = FeedRefreshController();
      var fullCalled = false;
      var singleCalled = false;
      final refreshModel = _PulledRefresh(
        (_) async {
          singleCalled = true;
          return true;
        },
        refreshAll: (hashes, {cancelToken, onProgress, onChunkCompleted}) async {
          fullCalled = true;
          return FullRefreshProgress(
            totalChunks: hashes.length,
            completedChunks: hashes.length,
            stopReason: FullRefreshStopReason.completed,
          );
        },
      );
      await _show(tester, _Cache(_cached(_posts)), refreshButton: button, refreshModel: refreshModel);

      unawaited(button.refresh());
      await _settle(tester);

      expect(singleCalled, isTrue, reason: 'Single-chunk feed uses single-chunk refresh');
      expect(fullCalled, isFalse, reason: 'Single-chunk feed does not start full-refresh loop');
      expect(find.byType(FullRefreshProgressBanner), findsNothing, reason: 'No banner shown for single-chunk feed');
    });

    testWidgets('Should show first chunk immediately when refreshing an empty multi-chunk feed', (tester) async {
      final chunkA = SharedSearchFeedChunk([account('alice')], includeReplies: true, includeRetweets: true);
      final chunkB = SharedSearchFeedChunk([account('bob')], includeReplies: true, includeRetweets: true);
      final button = FeedRefreshController();
      final step2 = Completer<void>();
      late _PulledRefresh refreshModel;
      final cache = _Cache({chunkA.hash: const [], chunkB.hash: const []});
      refreshModel = _PulledRefresh(
        (_) async => true,
        refreshAll: (hashes, {cancelToken, onProgress, onChunkCompleted}) async {
          refreshModel.runningFull = true;
          final estimator = FullRefreshEstimator();
          var p = estimator.start(hashes.length, now: DateTime(2026, 1, 1, 12));
          onProgress?.call(p);
          cache.pages = {
            chunkA.hash: [
              CachedPage([syntheticChain('first1', 1)], 'a-next'),
            ],
            chunkB.hash: const [],
          };
          p = estimator.recordCompleted(p, elapsed: const Duration(seconds: 2), now: DateTime(2026, 1, 1, 12, 0, 2));
          onProgress?.call(p);
          await onChunkCompleted?.call(p);
          await step2.future;
          cache.pages = {
            chunkA.hash: cache.pages[chunkA.hash]!,
            chunkB.hash: [
              CachedPage([syntheticChain('second2', 2)], 'b-next'),
            ],
          };
          p = estimator.recordCompleted(p, elapsed: const Duration(seconds: 2), now: DateTime(2026, 1, 1, 12, 0, 4));
          final done = estimator.finish(p, FullRefreshStopReason.completed, now: DateTime(2026, 1, 1, 12, 0, 4));
          refreshModel.runningFull = false;
          onProgress?.call(done);
          return done;
        },
      );
      await _show(tester, cache, chunks: [chunkA, chunkB], refreshButton: button, refreshModel: refreshModel);

      unawaited(button.refresh());
      await _settle(tester);

      expect(
        chainFinder('first1'),
        findsOneWidget,
        reason: 'Empty feed renders chunk 1 immediately instead of staying blank while chunk 2 loads',
      );
      expect(find.byType(FullRefreshProgressBanner), findsOneWidget, reason: 'Banner stays visible for chunk 2');

      step2.complete();
      await _settle(tester);

      expect(chainFinder('second2'), findsOneWidget, reason: 'Final rebuild includes chunk 2 posts');
      expect(find.byType(FullRefreshProgressBanner), findsNothing, reason: 'Banner clears when all chunks finish');
    });
  });
}
