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
}
