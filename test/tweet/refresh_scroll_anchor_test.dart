import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pref/pref.dart';
import 'package:quax/client/client.dart';
import 'package:quax/constants.dart';
import 'package:quax/tweet/media_filter.dart';
import 'package:quax/tweet/new_posts_pill.dart';
import 'package:quax/tweet/paginated_tweet_list.dart';
import 'package:quax/tweet/refresh_scroll_anchor.dart';

import '../ui/pump_app.dart';

TweetWithCard _tweet({
  required String id,
  required DateTime createdAt,
  bool isRepost = false,
}) {
  final base = TweetWithCard()
    ..idStr = id
    ..createdAt = createdAt
    ..text = 'post $id';
  if (isRepost) {
    base.retweetedStatusWithCard = TweetWithCard()
      ..idStr = 'rt-$id'
      ..createdAt = createdAt
      ..text = 'repost $id';
  }
  return base;
}

TweetChain _chain(
  String id, {
  DateTime? createdAt,
  String? tweetId,
  bool isRepost = false,
}) => TweetChain(
  id: id,
  tweets: [
    _tweet(
      id: tweetId ?? id,
      createdAt: createdAt ?? DateTime.utc(2026, 12, 29, 12, 0),
      isRepost: isRepost,
    ),
  ],
  isPinned: false,
);

DateTime _min(int minutes) => DateTime.utc(2026, 12, 29, 12, 0).add(Duration(minutes: minutes));

void main() {
  group('readKeepScrollOnRefresh', () {
    test('Should default to true when preference is unset', () {
      final prefs = PrefServiceCache();

      expect(readKeepScrollOnRefresh(prefs), isTrue, reason: 'Keep scroll on refresh should be enabled by default');
    });

    test('Should return false when explicitly disabled', () async {
      final prefs = PrefServiceCache(defaults: {optionKeepScrollOnRefresh: true});
      await prefs.set<bool>(optionKeepScrollOnRefresh, false);

      expect(readKeepScrollOnRefresh(prefs), isFalse, reason: 'User opt-out should be respected');
    });
  });

  group('resolveRefreshAnchor', () {
    test('Should return top when keepScrollOnRefresh is false', () {
      final posts = [_chain('n1', createdAt: _min(10)), _chain('a', createdAt: _min(5))];
      final snapshot = ScrollAnchorSnapshot.fromPosts(posts, index: 1, pixelOffset: 48);

      final result = resolveRefreshAnchor(
        posts: posts,
        snapshot: snapshot,
        keepScrollOnRefresh: false,
      );

      expect(result.index, 0, reason: 'Disabling keep scroll should jump back to index 0');
      expect(result.pixelOffset, 0, reason: 'Disabling keep scroll should reset pixel offset');
      expect(result.newItemsAbove, 0, reason: 'No pill count should be reported when jumping to top');
    });

    test('Should relocate exact tweet id and count prepended posts above', () {
      final oldPosts = [
        _chain('p1', createdAt: _min(5)),
        _chain('p2', createdAt: _min(4)),
        _chain('p3', createdAt: _min(3)),
      ];
      final snapshot = ScrollAnchorSnapshot.fromPosts(oldPosts, index: 2, pixelOffset: 36);
      final refreshed = [
        _chain('n1', createdAt: _min(8)),
        _chain('n2', createdAt: _min(7)),
        ...oldPosts,
      ];

      final result = resolveRefreshAnchor(
        posts: refreshed,
        snapshot: snapshot,
        keepScrollOnRefresh: true,
      );

      expect(result.exactMatch, isTrue, reason: 'The reading post is still present after refresh');
      expect(result.index, 4, reason: 'Two prepended posts shift index 2 to index 4');
      expect(result.newItemsAbove, 2, reason: 'Only genuinely new posts above should be counted');
      expect(result.pixelOffset, 36, reason: 'Fine-grained pixel offset should be preserved');
    });

    test('Should fall back to exact chain id when first tweet id changed', () {
      final oldPosts = [_chain('thread-1', tweetId: 'old-tweet', createdAt: _min(3))];
      final snapshot = ScrollAnchorSnapshot.fromPosts(oldPosts, index: 0, pixelOffset: 24);
      final refreshed = [
        _chain('n1', createdAt: _min(9)),
        _chain('thread-1', tweetId: 'new-reply', createdAt: _min(4)),
      ];

      final result = resolveRefreshAnchor(
        posts: refreshed,
        snapshot: snapshot,
        keepScrollOnRefresh: true,
      );

      expect(result.exactMatch, isTrue, reason: 'Chain id fallback should keep the thread anchored');
      expect(result.index, 1, reason: 'The thread moved below the newly inserted post');
      expect(result.pixelOffset, 24, reason: 'Exact pixel offset should be preserved on chain match');
      expect(result.newItemsAbove, 1, reason: 'One new post was inserted above');
    });

    test('Should fall back to chronologically nearest visible post when original disappears', () {
      final oldPosts = [
        _chain('p1', createdAt: _min(10)),
        _chain('target', createdAt: _min(5)),
        _chain('p3', createdAt: _min(1)),
      ];
      final snapshot = ScrollAnchorSnapshot.fromPosts(oldPosts, index: 1, pixelOffset: 50);
      final refreshed = [
        _chain('n1', createdAt: _min(12)),
        _chain('p1', createdAt: _min(10)),
        _chain('neighbor', createdAt: _min(6)),
        _chain('p3', createdAt: _min(1)),
      ];

      final result = resolveRefreshAnchor(
        posts: refreshed,
        snapshot: snapshot,
        keepScrollOnRefresh: true,
      );

      expect(result.exactMatch, isFalse, reason: 'Original post is no longer in the visible list');
      expect(result.index, 2, reason: 'The post at +6 min is closer to +5 min than +10 min or +1 min');
      expect(result.pixelOffset, 0, reason: 'Pixel offset resets when snapping to a different post');
    });

    test('Should relocate cleanly under active display filters', () {
      final rawOld = [
        _chain('orig-1', createdAt: _min(5)),
        _chain('rt-anchor', createdAt: _min(4), isRepost: true),
        _chain('orig-2', createdAt: _min(2)),
      ];
      final snapshot = ScrollAnchorSnapshot.fromPosts(rawOld, index: 1, pixelOffset: 20);
      final rawNew = [
        _chain('orig-new', createdAt: _min(8)),
        _chain('rt-new', createdAt: _min(7), isRepost: true),
        ...rawOld,
      ];
      final filtered = rawNew
          .where((chain) => chainMatchesFeedFilters(chain, const FeedFilterOptions(hideReposts: true)))
          .toList();

      final result = resolveRefreshAnchor(
        posts: filtered,
        snapshot: snapshot,
        keepScrollOnRefresh: true,
      );

      expect(filtered.map((c) => c.id), ['orig-new', 'orig-1', 'orig-2'],
          reason: 'Hide reposts removes both old and new reposts');
      expect(result.exactMatch, isFalse, reason: 'The repost anchor is hidden by the active filter');
      expect(result.index, 1, reason: 'orig-1 at +5 min is the nearest visible post to +4 min');
    });

    test('Should return top safely when refreshed list is empty', () {
      final oldPosts = [_chain('a', createdAt: _min(5))];
      final snapshot = ScrollAnchorSnapshot.fromPosts(oldPosts, index: 0, pixelOffset: 10);

      final result = resolveRefreshAnchor(
        posts: const [],
        snapshot: snapshot,
        keepScrollOnRefresh: true,
      );

      expect(result.index, 0, reason: 'Empty list must safely fall back to index 0');
      expect(result.newItemsAbove, 0, reason: 'No new posts exist in an empty list');
      expect(result.pixelOffset, 0, reason: 'Offset must reset on empty list');
    });

    test('Should count only unseen posts above when earlier posts dropped out', () {
      final oldPosts = [
        _chain('a', createdAt: _min(5)),
        _chain('b', createdAt: _min(4)),
        _chain('c', createdAt: _min(3)),
      ];
      final snapshot = ScrollAnchorSnapshot.fromPosts(oldPosts, index: 2);
      final refreshed = [
        _chain('n1', createdAt: _min(8)),
        _chain('a', createdAt: _min(5)),
        _chain('c', createdAt: _min(3)),
      ];

      final result = resolveRefreshAnchor(
        posts: refreshed,
        snapshot: snapshot,
        keepScrollOnRefresh: true,
      );

      expect(result.index, 2, reason: 'c stays at index 2 after b dropped and n1 arrived');
      expect(result.newItemsAbove, 1, reason: 'n1 is genuinely new even though index did not grow');
    });
  });

  group('prependMergeChains', () {
    test('Should prepend only unseen items and preserve order when overlapping', () {
      final existing = [_chain('b'), _chain('c'), _chain('d')];
      final incoming = [_chain('n1'), _chain('n2'), _chain('n1'), _chain('b'), _chain('c')];

      final result = prependMergeChains(existing: existing, incoming: incoming);

      expect(result.overlapped, isTrue, reason: 'Lists share b and c');
      expect(result.fellBackToLatest, isFalse, reason: 'Overlap avoids falling back to replacement');
      expect(result.prependedCount, 2, reason: 'Duplicate n1 should be deduplicated');
      expect(result.merged.map((c) => c.id), ['n1', 'n2', 'b', 'c', 'd'],
          reason: 'New items prepend before existing items without duplicates');
    });

    test('Should replace with incoming and signal fallback when there is no overlap', () {
      final existing = [_chain('old1'), _chain('old2')];
      final incoming = [_chain('new1'), _chain('new2')];

      final result = prependMergeChains(existing: existing, incoming: incoming);

      expect(result.overlapped, isFalse, reason: 'No item id is shared between lists');
      expect(result.fellBackToLatest, isTrue, reason: 'Disjoint refresh must signal fallback to latest');
      expect(result.prependedCount, 0, reason: 'Fallback replaces rather than prepending');
      expect(result.merged.map((c) => c.id), ['new1', 'new2'],
          reason: 'Replacement should show the fresh batch cleanly');
    });

    test('Should keep existing list when incoming is empty', () {
      final existing = [_chain('old1'), _chain('old2')];

      final result = prependMergeChains(existing: existing, incoming: const []);

      expect(result.overlapped, isTrue, reason: 'Empty response keeps the user on existing items');
      expect(result.fellBackToLatest, isFalse, reason: 'Empty response should not blank out the screen');
      expect(result.merged.map((c) => c.id), ['old1', 'old2'], reason: 'Existing items remain intact');
    });
  });

  group('TweetFeedController.softRefresh(preservePosition: true)', () {
    test('Should merge overlapping new posts on top and keep tail cursor', () async {
      final feed = TweetFeedController();
      addTearDown(feed.dispose);
      feed.loader = (cursor) async => (chains: [_chain('b'), _chain('c')], nextCursor: 'tail-cursor');
      await feed.softRefresh();

      feed.loader = (cursor) async => (chains: [_chain('a'), _chain('b')], nextCursor: 'new-cursor');
      final result = await feed.softRefresh(preservePosition: true);

      expect(result.succeeded, isTrue, reason: 'Refresh succeeded');
      expect(result.fellBackToLatest, isFalse, reason: 'Overlap should merge instead of replacing');
      expect(result.newItemsAbove, 1, reason: 'One unseen post was prepended');
      expect(feed.items.map((c) => c.id), ['a', 'b', 'c'], reason: 'Merged list keeps old tail with no duplicates');
      expect(feed.rawHasMore, isTrue, reason: 'Tail cursor remains available for further scrolling');
    });

    test('Should fall back to latest when refreshed page does not overlap', () async {
      final feed = TweetFeedController();
      addTearDown(feed.dispose);
      feed.loader = (cursor) async => (chains: [_chain('old1'), _chain('old2')], nextCursor: 'old-cursor');
      await feed.softRefresh();

      feed.loader = (cursor) async => (chains: [_chain('fresh1'), _chain('fresh2')], nextCursor: 'fresh-cursor');
      final result = await feed.softRefresh(preservePosition: true);

      expect(result.succeeded, isTrue, reason: 'Refresh succeeded');
      expect(result.fellBackToLatest, isTrue, reason: 'Disjoint page triggers safe fallback');
      expect(result.newItemsAbove, 0, reason: 'Fallback replaces the list');
      expect(feed.items.map((c) => c.id), ['fresh1', 'fresh2'], reason: 'Fresh batch replaces disjoint old items');
    });
  });

  group('readNewPostsPillTimeoutSeconds', () {
    test('Should default to 5 seconds when unset or negative', () async {
      final prefs = PrefServiceCache();
      expect(readNewPostsPillTimeoutSeconds(prefs), 5, reason: 'Default auto-hide timeout should be 5 seconds');

      await prefs.set<int>(optionNewPostsPillTimeoutSeconds, -3);
      expect(readNewPostsPillTimeoutSeconds(prefs), 5, reason: 'Negative values should fall back to default 5 seconds');
    });

    test('Should preserve 0 and positive configured values', () async {
      final prefs = PrefServiceCache(defaults: {optionNewPostsPillTimeoutSeconds: 5});

      await prefs.set<int>(optionNewPostsPillTimeoutSeconds, 0);
      expect(readNewPostsPillTimeoutSeconds(prefs), 0, reason: 'Zero disables auto-hide');

      await prefs.set<int>(optionNewPostsPillTimeoutSeconds, 10);
      expect(readNewPostsPillTimeoutSeconds(prefs), 10, reason: 'Configured preset seconds should be returned');
    });
  });

  group('NewPostsTracker', () {
    test('Should decrement strictly as new posts enter viewport and never rebound on scroll back down', () {
      final oldPosts = [
        _chain('old1', createdAt: _min(5)),
        _chain('old2', createdAt: _min(4)),
        _chain('anchor', createdAt: _min(3)),
      ];
      final snapshot = ScrollAnchorSnapshot.fromPosts(oldPosts, index: 2);
      final refreshed = [
        _chain('n1', createdAt: _min(10)),
        _chain('n2', createdAt: _min(9)),
        _chain('old1', createdAt: _min(5)),
        _chain('n3', createdAt: _min(4)),
        _chain('old2', createdAt: _min(4)),
        _chain('anchor', createdAt: _min(3)),
      ];
      final resolved = resolveRefreshAnchor(
        posts: refreshed,
        snapshot: snapshot,
        keepScrollOnRefresh: true,
      );
      expect(resolved.unseenNewIds, {'n1', 'n2', 'n3'}, reason: 'Only genuinely new chain IDs should be tracked');

      final tracker = NewPostsTracker();
      expect(tracker.recordRefresh(resolved, posts: refreshed), isTrue, reason: 'Initial refresh populates tracker');
      expect(tracker.count, 3, reason: 'Three new posts are above the anchor');
      expect(tracker.batchId, 1, reason: 'First non-empty refresh starts batch 1');

      // Crossing old2 (index 4) must not decrement count.
      expect(tracker.markVisible(posts: refreshed, topVisibleIndex: 4), isFalse,
          reason: 'Crossing an already-seen old post should not change count');
      expect(tracker.count, 3, reason: 'Count stays 3 when only old posts are reached');

      // Reaching n3 (index 3) permanently removes n3.
      expect(tracker.markVisible(posts: refreshed, topVisibleIndex: 3), isTrue,
          reason: 'Reaching n3 should decrement remaining unseen count');
      expect(tracker.count, 2, reason: 'Two unseen posts remain above n3');
      expect(tracker.unseenNewIds, {'n1', 'n2'}, reason: 'n3 should be permanently removed');

      // Crossing old1 (index 2) must not decrement count.
      expect(tracker.markVisible(posts: refreshed, topVisibleIndex: 2), isFalse,
          reason: 'Crossing old1 must not miscount as seeing a new post');
      expect(tracker.count, 2, reason: 'Count stays 2 over old1');

      // Scrolling back down past n3 must never rebound.
      expect(tracker.markVisible(posts: refreshed, topVisibleIndex: 5), isFalse,
          reason: 'Scrolling back down must never trigger an increase');
      expect(tracker.count, 2, reason: 'Seen post n3 must never rebound into the count');

      // Reaching n2 (index 1) decrements to 1, then reaching n1 (index 0) hides at 0.
      expect(tracker.markVisible(posts: refreshed, topVisibleIndex: 1), isTrue,
          reason: 'Reaching n2 leaves only n1 unseen');
      expect(tracker.count, 1, reason: 'Only n1 remains above index 1');

      expect(tracker.markVisible(posts: refreshed, topVisibleIndex: 0), isTrue,
          reason: 'Reaching top clears remaining unseen posts');
      expect(tracker.count, 0, reason: 'Pill hides immediately at 0');
      expect(tracker.unseenNewIds, isEmpty, reason: 'All unseen IDs should be cleared at top');
    });

    test('Should count multi-tweet chains as one item and remove all member IDs when seen', () {
      final oldAnchor = _chain('anchor', createdAt: _min(1));
      final snapshot = ScrollAnchorSnapshot.fromPosts([oldAnchor], index: 0);
      final multiChain = TweetChain(
        id: 'thread-new',
        tweets: [
          _tweet(id: 't1', createdAt: _min(6)),
          _tweet(id: 't2', createdAt: _min(5)),
        ],
        isPinned: false,
      );
      final refreshed = [multiChain, _chain('n2', createdAt: _min(4)), oldAnchor];
      final resolved = resolveRefreshAnchor(
        posts: refreshed,
        snapshot: snapshot,
        keepScrollOnRefresh: true,
      );
      final tracker = NewPostsTracker()..recordRefresh(resolved, posts: refreshed);

      expect(tracker.count, 2, reason: 'A multi-tweet chain counts as one new post');
      expect(tracker.unseenNewIds, {'t1', 't2', 'n2'}, reason: 'All tweet IDs of the chain are tracked');

      expect(tracker.markVisible(posts: refreshed, topVisibleIndex: 1), isTrue,
          reason: 'Seeing n2 decrements count from 2 to 1');
      expect(tracker.count, 1, reason: 'Only the multi-tweet chain remains unseen');
      expect(tracker.unseenNewIds, {'t1', 't2'}, reason: 'n2 is removed while thread IDs remain');
    });

    test('Should increment batchId only when a refresh adds unseen posts and stay compatible with filters', () {
      final rawOld = [
        _chain('orig-1', createdAt: _min(5)),
        _chain('anchor', createdAt: _min(3)),
      ];
      final snapshot = ScrollAnchorSnapshot.fromPosts(rawOld, index: 1);
      final rawWithRepost = [
        _chain('orig-new', createdAt: _min(9)),
        _chain('rt-new', createdAt: _min(8), isRepost: true),
        ...rawOld,
      ];
      final filtered = rawWithRepost
          .where((chain) => chainMatchesFeedFilters(chain, const FeedFilterOptions(hideReposts: true)))
          .toList();
      final resolved = resolveRefreshAnchor(
        posts: filtered,
        snapshot: snapshot,
        keepScrollOnRefresh: true,
      );
      final tracker = NewPostsTracker();
      expect(tracker.recordRefresh(resolved, posts: filtered), isTrue, reason: 'New visible post starts batch 1');
      expect(tracker.count, 1, reason: 'Hidden repost is excluded from unseen new posts');
      expect(tracker.batchId, 1, reason: 'Batch 1 started');

      // Same filtered snapshot refreshed again with no new items keeps batchId unchanged.
      final sameSnapshot = ScrollAnchorSnapshot.fromPosts(filtered, index: 2);
      final noNew = resolveRefreshAnchor(
        posts: filtered,
        snapshot: sameSnapshot,
        keepScrollOnRefresh: true,
      );
      expect(tracker.recordRefresh(noNew, posts: filtered), isFalse,
          reason: 'Refresh with zero new posts should not bump count or batchId');
      expect(tracker.batchId, 1, reason: 'Batch ID should stay 1 when no new posts arrived');
      expect(tracker.count, 1, reason: 'Existing unseen count remains until seen or dismissed');
    });
  });

  group('KeepScrollOnRefreshSwitch widget', () {
    testWidgets('Should default to on and persist toggle changes in PrefService', (tester) async {
      await pumpInApp(tester, const KeepScrollOnRefreshSwitch());

      final initialSwitch = tester.widget<SwitchListTile>(find.byType(SwitchListTile));
      expect(initialSwitch.value, isTrue, reason: 'Switch should default to enabled');

      await tester.tap(find.byType(SwitchListTile));
      await tester.pumpAndSettle();

      final updatedSwitch = tester.widget<SwitchListTile>(find.byType(SwitchListTile));
      expect(updatedSwitch.value, isFalse, reason: 'Tapping the switch should disable keep scroll on refresh');
      final prefs = PrefService.of(tester.element(find.byType(SwitchListTile)), listen: false);
      expect(readKeepScrollOnRefresh(prefs), isFalse, reason: 'Updated preference should be persisted');
    });
  });

  group('NewPostsPillTimeoutPref widget', () {
    testWidgets('Should default to 5 s and persist Never (0) selection', (tester) async {
      await pumpInApp(tester, const NewPostsPillTimeoutPref());

      expect(find.text('5 s'), findsOneWidget, reason: 'Default timeout label should display 5 s');

      await tester.tap(find.byType(ListTile));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Never'));
      await tester.pumpAndSettle();

      expect(find.text('Never'), findsOneWidget, reason: 'Selected Never option should update trailing text');
      final prefs = PrefService.of(tester.element(find.byType(ListTile)), listen: false);
      expect(readNewPostsPillTimeoutSeconds(prefs), 0, reason: 'Selecting Never should persist 0');
    });
  });

  group('NewPostsPill auto-dismiss', () {
    testWidgets('Should auto-dismiss after timeoutSeconds without dangling timers', (tester) async {
      var dismissed = 0;
      await pumpInApp(
        tester,
        NewPostsPill(
          count: 3,
          timeoutSeconds: 5,
          batchId: 1,
          onTap: () {},
          onDismiss: () => dismissed++,
        ),
        settle: false,
      );

      expect(find.text('3 new posts above'), findsOneWidget, reason: 'Pill renders initially');
      await tester.pump(const Duration(seconds: 4));
      expect(dismissed, 0, reason: 'Pill must not dismiss before timeout elapses');

      await tester.pump(const Duration(seconds: 1));
      expect(dismissed, 1, reason: 'Pill must auto-dismiss once 5 seconds elapse');
    });

    testWidgets('Should stay visible indefinitely when timeoutSeconds is 0', (tester) async {
      var dismissed = 0;
      await pumpInApp(
        tester,
        NewPostsPill(
          count: 4,
          timeoutSeconds: 0,
          batchId: 1,
          onTap: () {},
          onDismiss: () => dismissed++,
        ),
        settle: false,
      );

      await tester.pump(const Duration(seconds: 30));
      expect(dismissed, 0, reason: 'timeoutSeconds == 0 must disable auto-dismiss');
      expect(find.text('4 new posts above'), findsOneWidget, reason: 'Pill should remain visible');
    });

    testWidgets('Should not reset countdown on count decrement, and should reset on new batchId', (tester) async {
      var dismissed = 0;
      final state = ValueNotifier<({int count, int batchId})>((count: 5, batchId: 1));
      addTearDown(state.dispose);

      await pumpInApp(
        tester,
        ValueListenableBuilder<({int count, int batchId})>(
          valueListenable: state,
          builder: (_, value, _) => NewPostsPill(
            count: value.count,
            timeoutSeconds: 5,
            batchId: value.batchId,
            onTap: () {},
            onDismiss: () => dismissed++,
          ),
        ),
        settle: false,
      );

      // Wait 3s, decrement count only (same batchId) -> still dismisses 2s later.
      await tester.pump(const Duration(seconds: 3));
      state.value = (count: 3, batchId: 1);
      await tester.pump();
      expect(dismissed, 0, reason: 'Still within the original 5s window');
      await tester.pump(const Duration(seconds: 2));
      expect(dismissed, 1, reason: 'Count decrement must not reset the countdown');

      // New batchId resets the countdown cleanly.
      dismissed = 0;
      state.value = (count: 4, batchId: 2);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(seconds: 3));
      state.value = (count: 6, batchId: 3);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(seconds: 3));
      expect(dismissed, 0, reason: 'Incrementing batchId should reset the 5s countdown');
      await tester.pump(const Duration(seconds: 2));
      expect(dismissed, 1, reason: 'Reset countdown should dismiss after the full 5s from batch 3');
    });
  });
}
