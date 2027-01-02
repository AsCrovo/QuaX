import 'package:flutter_test/flutter_test.dart';
import 'package:quax/client/client.dart';
import 'package:quax/group/feed_cache.dart';
import 'package:quax/group/shown_feed.dart';

final _now = DateTime(2026, 12, 21, 12);

/// A post written [minutesAgo] before noon.
TweetChain _post(String id, int minutesAgo) => TweetChain(
  id: id,
  tweets: [TweetWithCard()..createdAt = _now.subtract(Duration(minutes: minutesAgo))],
  isPinned: false,
);

TweetStatus _page(List<TweetChain> chains, {String? cursor = 'next'}) =>
    TweetStatus(chains: chains, cursorBottom: cursor, cursorTop: null);

List<String> _ids(List<TweetChain> chains) => chains.map((chain) => chain.id).toList();



void main() {
  // a1 to a3 in chunk a, b2 and b10 in chunk b: a reaches back 3 minutes, b 10 minutes
  final cache = {
    'a': [
      CachedPage([_post('a1', 1), _post('a3', 3)], 'a-next'),
    ],
    'b': [
      CachedPage([_post('b2', 2), _post('b10', 10)], 'b-next'),
    ],
  };
  final built = const ShownFeed(hashes: {'a', 'b', 'never'}).rebuild(cache);

  group('F36: a feed opens on its cache', () {
    test('Should build the list from the cache, newest first', () {
      expect(_ids(built.shown), ['a1', 'b2', 'a3'], reason: 'The posts of all the chunks, by date');
    });

    test('Should count a new generation and forget the new posts at each rebuild', () {
      final rebuilt = built.rebuild(cache);

      expect(rebuilt.generation, built.generation + 1, reason: 'A next page asked before the rebuild is dropped');
    });
  });

  group('F49, F50: the list never shows a post older than the newest frontier', () {
    test('Should hold the posts older than the frontier of a chunk that still has pages', () {
      expect(_ids(built.held), [
        'b10',
      ], reason: 'Chunk a may still hold posts between 3 and 10 minutes ago, so b10 waits');
    });

    test('Should leave a chunk never loaded out of the frontier', () {
      expect(built.positions.keys, unorderedEquals(['a', 'b']), reason: 'The chunk never loaded has no position');
      expect(built.nextPageChunk, 'a', reason: 'F50: the next page is that of the chunk with the newest frontier');
    });

    test('Should leave a chunk at its end out of the frontier', () {
      final ended = {
        ...cache,
        'a': [
          CachedPage([_post('a1', 1), _post('a3', 3)], null),
        ],
      };

      final feed = const ShownFeed(hashes: {'a', 'b'}).rebuild(ended);

      expect(_ids(feed.shown), ['a1', 'b2', 'a3', 'b10'], reason: 'Chunk a has no more pages, so it blocks no one');
      expect(feed.nextPageChunk, 'b', reason: 'Only b has a next page');
    });

    test('Should show the held posts once a next page reaches below them', () {
      final next = built.applyNextPage('a', _page([_post('a5', 5), _post('a12', 12)]), askedAt: built.generation);

      expect(_ids(next.shown), [
        'a1',
        'b2',
        'a3',
        'a5',
        'b10',
      ], reason: 'Chunk a now reaches back 12 minutes, so b10 shows, under the posts already listed');
      expect(_ids(next.held), ['a12'], reason: 'Chunk b only reaches back 10 minutes');
    });

    test('Should have no next page once every chunk reached its end', () {
      final feed = built
          .applyNextPage('a', _page(const []), askedAt: built.generation)
          .applyNextPage('b', _page(const []), askedAt: built.generation);

      expect(feed.hasMore, isFalse, reason: 'An empty page ends its chunk, whatever cursor X sent');
      expect(_ids(feed.held), isEmpty, reason: 'Nothing holds the posts back anymore');
    });
  });

  group('F53: the list keeps its own next pages', () {
    test('Should drop a next page asked before a rebuild', () {
      final rebuilt = built.rebuild(cache);

      final next = rebuilt.applyNextPage('a', _page([_post('a5', 5)]), askedAt: built.generation);

      expect(_ids(next.shown), _ids(rebuilt.shown), reason: 'F53: the page goes to the cache, not to the new list');
    });
  });

  group('F41: the list does not change when the chunks of the feed change', () {
    test('Should keep the posts of a chunk gone, and take a new chunk as never loaded', () {
      final changed = built.withChunks({'a', 'c'});

      expect(_ids(changed.shown), _ids(built.shown), reason: 'The list on screen stays as it is');
      expect(changed.positions.keys, ['a'], reason: 'Chunk b is gone, and c was never loaded');
      expect(
        changed.rebuild(cache).shown.map((chain) => chain.id),
        isNot(contains('b2')),
        reason: 'The next rebuild uses the chunks of the feed now',
      );
    });
  });

  test('Should never hold a post without date', () {
    final undated = TweetChain(id: 'undated', tweets: [TweetWithCard()], isPinned: false);
    final feed = const ShownFeed(hashes: {'a', 'b'}).rebuild({
      ...cache,
      'b': [
        CachedPage([_post('b2', 2), undated, _post('b10', 10)], 'b-next'),
      ],
    });

    expect(_ids(feed.shown), contains('undated'), reason: 'Its place is unknown, so it shows');
    expect(feed.nextPageChunk, 'a', reason: 'It does not move the frontier');
  });

  test('F41 Should show the posts a chunk gone held back', () {
    final changed = built.withChunks({'b'});

    expect(_ids(changed.shown), [
      'a1',
      'b2',
      'a3',
      'b10',
    ], reason: 'Chunk a set the frontier; without it, b10 shows under the posts already listed');
  });

  group('rebuildPreservingPosition()', () {
    TweetChain postWithId(String id, int minutesAgo) => TweetChain(
      id: id,
      tweets: [
        TweetWithCard()
          ..idStr = id
          ..createdAt = _now.subtract(Duration(minutes: minutesAgo)),
      ],
      isPinned: false,
    );

    test('Should keep older shown posts and bottom cursor when cache was trimmed past 100 posts', () {
      final initialPages = [
        for (var i = 0; i < 6; i++)
          CachedPage([for (var j = 0; j < 20; j++) postWithId('p${i * 20 + j}', i * 20 + j + 1)], 'cursor-$i'),
      ];
      final feed = const ShownFeed(hashes: {'a'}).rebuild({'a': initialPages});
      expect(feed.shown, hasLength(120), reason: 'User loaded 120 posts before refreshing');

      final trimmedCache = {
        'a': [
          CachedPage([postWithId('new-0', 0), ...List.generate(19, (j) => postWithId('p$j', j + 1))], 'fresh-0'),
          for (var i = 1; i < 4; i++)
            CachedPage([for (var j = 0; j < 20; j++) postWithId('p${i * 20 + j}', i * 20 + j + 1)], 'cursor-$i'),
        ],
      };

      final result = feed.rebuildPreservingPosition(trimmedCache);

      expect(result.fellBackToLatest, isFalse, reason: 'Refreshed cache overlaps the existing timeline');
      expect(result.feed.shown, hasLength(121), reason: 'New post prepends while all 120 existing posts stay intact');
      expect(result.feed.shown.first.id, 'new-0', reason: 'The newly arrived post is at the top');
      expect(
        result.feed.shown.any((chain) => chain.id == 'p110'),
        isTrue,
        reason: 'Reading anchor past the 100-post cache trim cap must survive refresh',
      );
      expect(result.feed.shown.map((c) => c.id).toSet().length, 121, reason: 'No duplicate chains should be created');
      expect(result.feed.positions['a']?.cursor, 'cursor-5', reason: 'Older pagination cursor must be preserved');
    });

    test('Should not squeeze another chunk anchor into held when refreshed chunk jumps to a newer frontier', () {
      final initialCache = {
        'a': [
          CachedPage([postWithId('a10', 10), postWithId('a300', 300)], 'a-old'),
        ],
        'b': [
          CachedPage([postWithId('b20', 20), postWithId('b240', 240)], 'b-old'),
        ],
      };
      final feed = const ShownFeed(hashes: {'a', 'b'}).rebuild(initialCache);
      expect(_ids(feed.shown), ['a10', 'b20', 'b240'], reason: 'b240 is visible before refresh');

      // Chunk a returns a disjoint newer first page whose oldest post is only 5 minutes ago.
      final refreshedCache = {
        'a': [
          CachedPage([postWithId('a1', 1), postWithId('a5', 5)], 'a-fresh'),
        ],
        'b': initialCache['b']!,
      };

      final result = feed.rebuildPreservingPosition(refreshedCache);

      expect(result.fellBackToLatest, isFalse, reason: 'Chunk b still overlaps the currently shown timeline');
      expect(
        _ids(result.feed.shown),
        ['a1', 'a5', 'a10', 'b20', 'b240'],
        reason: 'Chunk a newer frontier must not push b240 into held during position-preserving refresh',
      );
      expect(result.feed.positions['a']?.cursor, 'a-old', reason: 'Chunk a keeps its older cursor for paging');
    });

    test('Should signal fellBackToLatest when refreshed cache has zero overlap with shown timeline', () {
      final feed = const ShownFeed(hashes: {'a'}).rebuild({
        'a': [
          CachedPage([postWithId('old1', 100), postWithId('old2', 120)], 'old-cursor'),
        ],
      });
      final disjointCache = {
        'a': [
          CachedPage([postWithId('fresh1', 1), postWithId('fresh2', 2)], 'fresh-cursor'),
        ],
      };

      final result = feed.rebuildPreservingPosition(disjointCache);

      expect(result.fellBackToLatest, isTrue, reason: 'Completely disjoint cache must signal fallback to latest');
      expect(_ids(result.feed.shown), ['fresh1', 'fresh2'], reason: 'Fallback replaces shown with the fresh cache');
    });

    test('Should keep existing shown posts when refreshed cache is unexpectedly empty', () {
      final feed = const ShownFeed(hashes: {'a'}).rebuild({
        'a': [
          CachedPage([postWithId('old1', 10)], 'old-cursor'),
        ],
      });

      final result = feed.rebuildPreservingPosition({'a': const []});

      expect(result.fellBackToLatest, isFalse, reason: 'Empty cache must not discard what the user is reading');
      expect(_ids(result.feed.shown), ['old1'], reason: 'Existing posts stay intact');
    });

    test('Should deduplicate existing conversation posts and prepend new reply', () {
      TweetChain conv(String id, List<String> tweetIds, int minutesAgo) => TweetChain(
        id: id,
        tweets: [
          for (final tid in tweetIds)
            TweetWithCard()
              ..idStr = tid
              ..createdAt = _now.subtract(Duration(minutes: minutesAgo)),
        ],
        isPinned: false,
      );
      final feed = const ShownFeed(hashes: {'a'}).rebuild({
        'a': [
          CachedPage([conv('c1', ['t1'], 10)], 'cursor'),
        ],
      });
      final refreshed = {
        'a': [
          CachedPage([conv('c1', ['t2', 't1'], 2)], 'cursor'),
        ],
      };

      final result = feed.rebuildPreservingPosition(refreshed);

      expect(result.fellBackToLatest, isFalse, reason: 'Shared tweet t1 overlaps the existing conversation');
      expect(
        result.feed.shown.map((chain) => chain.tweets.map((t) => t.idStr).toList()).toList(),
        [['t2'], ['t1']],
        reason: 'Only the unseen reply t2 is prepended while t1 stays where it was',
      );
    });

    test('Should disable frontier holdback when holdBackOlderThanFrontier is false and release held posts', () {
      final initialCache = {
        'a': [
          CachedPage([postWithId('a1', 1), postWithId('a3', 3)], 'a-next'),
        ],
        'b': [
          CachedPage([postWithId('b2', 2), postWithId('b10', 10)], 'b-next'),
        ],
      };
      final heldFeed = const ShownFeed(hashes: {'a', 'b'}).rebuild(initialCache);
      expect(_ids(heldFeed.held), ['b10'], reason: 'b10 is initially held by chunk a frontier');

      final released = heldFeed.rebuildPreservingPosition(initialCache, holdBackOlderThanFrontier: false);
      expect(released.fellBackToLatest, isFalse);
      expect(_ids(released.feed.shown), ['a1', 'b2', 'a3', 'b10'],
          reason: 'Previously held posts must move into shown once holdback is disabled');
      expect(released.feed.held, isEmpty, reason: 'No posts should remain held when holdback is disabled');
    });
  });
}
