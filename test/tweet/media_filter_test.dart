import 'package:dart_twitter_api/twitter_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pref/pref.dart';
import 'package:quax/catcher/exceptions.dart';
import 'package:quax/client/client.dart';
import 'package:quax/constants.dart';
import 'package:quax/group/feed_cache.dart';
import 'package:quax/group/feed_chunk.dart';
import 'package:quax/group/shown_feed_model.dart';
import 'package:quax/tweet/media_filter.dart';
import 'package:quax/tweet/paginated_tweet_list.dart';

import '../helpers/regulated_fetch.dart';
import '../subscriptions/fixtures.dart';

Media _media(String type) => Media()..type = type;

TweetWithCard _tweet(
  String id, {
  List<String> mediaTypes = const [],
  TweetWithCard? retweeted,
  TweetWithCard? quoted,
  TweetWithCard? birdwatch,
  bool isTombstone = false,
  DateTime? createdAt,
}) {
  final tweet = TweetWithCard()
    ..idStr = id
    ..text = 'post $id'
    ..isTombstone = isTombstone
    ..createdAt = createdAt ?? DateTime(2026, 12, 29, 12)
    ..retweetedStatusWithCard = retweeted
    ..quotedStatusWithCard = quoted
    ..birdwatchQuotedStatus = birdwatch;
  if (mediaTypes.isNotEmpty) {
    tweet.extendedEntities = Entities()..media = mediaTypes.map(_media).toList();
  }
  return tweet;
}

TweetChain _chain(String id, List<TweetWithCard> tweets) => TweetChain(id: id, tweets: tweets, isPinned: false);

class _MemoryFeedCache extends Fake implements FeedCache {
  final Map<String, List<CachedPage>> pages;
  final Map<(String, String), CachedPage> nextPages;

  _MemoryFeedCache({required this.pages, this.nextPages = const {}});

  @override
  Stream<String> get stored => const Stream.empty();

  @override
  Future<Map<String, List<CachedPage>>> cachedPagesByChunk(Iterable<String> hashes) async => pages;

  @override
  Future<Set<String>> chunksWithUnrelatedPosts(Iterable<String> hashes) async => const {};

  @override
  Future<CachedPage?> cachedPageAfter(String hash, String cursor) async => nextPages[(hash, cursor)];

  @override
  Future<void> storeNextPage(String hash, String cursor, TweetStatus nextPage) async {}
}

void main() {
  group('tweetMatchesMediaFilter', () {
    test('Should match photo and animated_gif, and exclude video and text-only', () {
      expect(tweetMatchesMediaFilter(_tweet('p', mediaTypes: ['photo'])), isTrue, reason: 'Static photo matches');
      expect(tweetMatchesMediaFilter(_tweet('g', mediaTypes: ['animated_gif'])), isTrue, reason: 'GIF matches');
      expect(tweetMatchesMediaFilter(_tweet('v', mediaTypes: ['video'])), isFalse, reason: 'Video is excluded');
      expect(
        tweetMatchesMediaFilter(_tweet('pv', mediaTypes: ['video', 'photo'])),
        isTrue,
        reason: 'Mixed post containing a photo matches',
      );
      expect(tweetMatchesMediaFilter(_tweet('t')), isFalse, reason: 'Text-only post does not match');
    });

    test('Should unwrap reposts and check quoted posts', () {
      final repostPhoto = _tweet('rt1', retweeted: _tweet('inner1', mediaTypes: ['photo']));
      final repostGif = _tweet('rt2', retweeted: _tweet('inner2', mediaTypes: ['animated_gif']));
      final repostVideo = _tweet('rt3', retweeted: _tweet('inner3', mediaTypes: ['video']));
      final quotePhoto = _tweet('q1', quoted: _tweet('quoted1', mediaTypes: ['photo']));
      final repostQuotePhoto = _tweet(
        'rtq1',
        retweeted: _tweet('innerQ', quoted: _tweet('quoted2', mediaTypes: ['photo'])),
      );
      final quoteVideo = _tweet('q2', quoted: _tweet('quotedV', mediaTypes: ['video']));

      expect(tweetMatchesMediaFilter(repostPhoto), isTrue, reason: 'Repost with photo matches');
      expect(tweetMatchesMediaFilter(repostGif), isTrue, reason: 'Repost with GIF matches');
      expect(tweetMatchesMediaFilter(repostVideo), isFalse, reason: 'Repost with video only is excluded');
      expect(tweetMatchesMediaFilter(quotePhoto), isTrue, reason: 'Quote of photo post matches');
      expect(tweetMatchesMediaFilter(repostQuotePhoto), isTrue, reason: 'Repost of quote with photo matches');
      expect(tweetMatchesMediaFilter(quoteVideo), isFalse, reason: 'Quote of video-only post is excluded');
      expect(
        tweetMatchesMediaFilter(repostPhoto, includeRetweets: false),
        isFalse,
        reason: 'Repost is excluded when includeRetweets is false',
      );
      expect(
        tweetMatchesMediaFilter(quotePhoto, includeQuoted: false),
        isFalse,
        reason: 'Quote media is excluded when includeQuoted is false',
      );
    });

    test('Should ignore tombstones and community notes', () {
      final tombstone = _tweet('tomb', mediaTypes: ['photo'], isTombstone: true);
      final quoteTombstone = _tweet('qt', quoted: _tweet('tombQ', mediaTypes: ['photo'], isTombstone: true));
      final noteWithPhoto = _tweet('bn', birdwatch: _tweet('note', mediaTypes: ['photo']));

      expect(tweetMatchesMediaFilter(tombstone), isFalse, reason: 'Tombstone post should be skipped');
      expect(tweetMatchesMediaFilter(quoteTombstone), isFalse, reason: 'Tombstone quoted post should be skipped');
      expect(tweetMatchesMediaFilter(noteWithPhoto), isFalse, reason: 'Community note media should be ignored');
    });
  });

  group('chainMatchesMediaFilter', () {
    test('Should keep full thread chain when any tweet in the chain matches', () {
      expect(chainMatchesMediaFilter(_chain('empty', const [])), isFalse, reason: 'Empty chain does not match');
      expect(
        chainMatchesMediaFilter(_chain('textOnly', [_tweet('1'), _tweet('2', mediaTypes: ['video'])])),
        isFalse,
        reason: 'Chain with only text and video does not match',
      );
      expect(
        chainMatchesMediaFilter(_chain('hasPhoto', [_tweet('1'), _tweet('2', mediaTypes: ['photo'])])),
        isTrue,
        reason: 'Chain with at least one matching tweet is preserved intact',
      );
    });
  });

  group('PrefService persistence and OnlyMediaStore', () {
    test('Should persist per-feed keys and tolerate malformed JSON', () async {
      final prefs = PrefServiceCache(defaults: const {});
      expect(isOnlyMediaEnabled(prefs, '-1'), isFalse, reason: 'Default state is disabled');

      await setOnlyMediaEnabled(prefs, '-1', true);
      await setOnlyMediaEnabled(prefs, listOnlyMediaKey('123'), true);
      expect(readOnlyMediaKeys(prefs), {'-1', 'list:123'}, reason: 'Both keys should be persisted');
      expect(isOnlyMediaEnabled(prefs, forYouOnlyMediaKey), isFalse, reason: 'Unset key remains disabled');

      await setOnlyMediaEnabled(prefs, '-1', false);
      expect(isOnlyMediaEnabled(prefs, '-1'), isFalse, reason: 'Disabling removes only the target key');
      expect(isOnlyMediaEnabled(prefs, listOnlyMediaKey('123')), isTrue, reason: 'Other keys stay enabled');

      await prefs.set<String>(optionOnlyMediaFeeds, '{not-json');
      expect(readOnlyMediaKeys(prefs), isEmpty, reason: 'Malformed JSON falls back safely to empty');
    });

    test('Should toggle and reload state via OnlyMediaStore', () async {
      final prefs = PrefServiceCache(defaults: const {});
      final store = OnlyMediaStore(prefs: prefs, key: savedOnlyMediaKey);
      addTearDown(store.destroy);

      expect(store.state, isFalse, reason: 'Starts disabled');
      await store.toggle();
      expect(store.state, isTrue, reason: 'Toggle enables store state');
      expect(isOnlyMediaEnabled(prefs, savedOnlyMediaKey), isTrue, reason: 'Store persists to PrefService');

      final reloaded = OnlyMediaStore(prefs: prefs, key: savedOnlyMediaKey);
      addTearDown(reloaded.destroy);
      expect(reloaded.state, isTrue, reason: 'New store reads persisted value');
    });
  });

  group('fetchBoundedMediaPage', () {
    test('Should stop once a page yields a match', () async {
      var calls = 0;
      final result = await fetchBoundedMediaPage(
        cursor: null,
        fetchPage: (cursor) async {
          calls++;
          if (calls == 1) return (chains: [_chain('t1', [_tweet('t1')])], nextCursor: 'c1');
          return (chains: [_chain('p1', [_tweet('p1', mediaTypes: ['photo'])])], nextCursor: 'c2');
        },
      );

      expect(calls, 2, reason: 'Stops immediately after finding a match');
      expect(result.matchedItems.map((e) => e.id), ['p1'], reason: 'Returns matching chain');
      expect(result.rawItems.map((e) => e.id), ['t1', 'p1'], reason: 'Tracks all raw chains');
      expect(result.hiddenCount, 1, reason: 'Counts hidden text-only chain');
      expect(result.pausedByLimit, isFalse, reason: 'Did not hit auto-page limit');
      expect(result.nextCursor, 'c2', reason: 'Preserves next cursor for later paging');
    });

    test('Should pause at maxAutoPagesPerLoad when no match is found', () async {
      var calls = 0;
      final result = await fetchBoundedMediaPage(
        cursor: null,
        fetchPage: (cursor) async {
          calls++;
          return (chains: [_chain('t$calls', [_tweet('t$calls')])], nextCursor: 'c$calls');
        },
      );

      expect(calls, maxAutoPagesPerLoad, reason: 'Enforces the auto-fetch cap');
      expect(result.matchedItems, isEmpty, reason: 'No page matched');
      expect(result.hiddenCount, maxAutoPagesPerLoad, reason: 'Counts every hidden chain');
      expect(result.pausedByLimit, isTrue, reason: 'Marks batch as paused rather than end-of-feed');
      expect(result.nextCursor, 'c$maxAutoPagesPerLoad', reason: 'Keeps resume cursor');
    });

    test('Should stop at end-of-feed without marking pausedByLimit', () async {
      var calls = 0;
      final result = await fetchBoundedMediaPage(
        cursor: 'start',
        fetchPage: (cursor) async {
          calls++;
          return (chains: [_chain('t1', [_tweet('t1')])], nextCursor: cursor);
        },
      );

      expect(calls, 1, reason: 'Repeated cursor ends pagination immediately');
      expect(result.pausedByLimit, isFalse, reason: 'True end of feed is not a pause');
      expect(result.nextCursor, isNull, reason: 'No next cursor remains');
    });

    test('Should propagate rate-limit errors immediately without further retries', () async {
      var calls = 0;
      await expectLater(
        fetchBoundedMediaPage(
          cursor: null,
          fetchPage: (cursor) async {
            calls++;
            throw RateLimitedException();
          },
        ),
        throwsA(isA<RateLimitedException>()),
        reason: 'Errors must surface immediately to ErrorCard',
      );
      expect(calls, 1, reason: 'Does not keep paging after an error');
    });
  });

  group('ShownFeedModel onlyMedia projection and cap', () {
    test('Should filter visiblePosts without mutating underlying feed and restore on toggle off', () async {
      final chunk = SharedSearchFeedChunk([account('a')], includeReplies: true, includeRetweets: true);
      final base = DateTime(2026, 12, 29, 12);
      final textChain = _chain('text', [_tweet('t1', createdAt: base)]);
      final photoChain = _chain('photo', [_tweet('p1', mediaTypes: ['photo'], createdAt: base.subtract(const Duration(minutes: 1)))]);
      final videoChain = _chain('video', [_tweet('v1', mediaTypes: ['video'], createdAt: base.subtract(const Duration(minutes: 2)))]);
      final cache = _MemoryFeedCache(pages: {chunk.hash: [CachedPage([textChain, photoChain, videoChain], null)]});
      final model = ShownFeedModel(cache: cache, chunks: [chunk], onAuthors: (_) {});
      addTearDown(model.destroy);
      await model.open();

      model.setOnlyMedia(true);
      expect(model.state.visiblePosts.map((c) => c.id), ['photo'], reason: 'Only matching media chains are visible');
      expect(model.state.hiddenCount, 2, reason: 'Text and video chains are counted as hidden');
      expect(model.feed.shown, hasLength(3), reason: 'Underlying ShownFeed stays unfiltered');

      model.setOnlyMedia(false);
      expect(model.state.visiblePosts.map((c) => c.id), ['text', 'photo', 'video'], reason: 'Toggling off restores all posts');
      expect(model.state.hiddenCount, 0, reason: 'Hidden count resets to zero');
    });

    test('Should pause after maxAutoPagesPerLoad consecutive non-matching cached pages and resume later', () async {
      final chunk = SharedSearchFeedChunk([account('a')], includeReplies: true, includeRetweets: true);
      final base = DateTime(2026, 12, 29, 12);
      final nextPages = <(String, String), CachedPage>{
        for (var i = 1; i <= 5; i++)
          (chunk.hash, 'c$i'): CachedPage(
            [_chain('t$i', [_tweet('t$i', createdAt: base.subtract(Duration(minutes: i)))])],
            'c${i + 1}',
          ),
        (chunk.hash, 'c6'): CachedPage(
          [_chain('p6', [_tweet('p6', mediaTypes: ['photo'], createdAt: base.subtract(const Duration(minutes: 6)))])],
          null,
        ),
      };
      final cache = _MemoryFeedCache(
        pages: {chunk.hash: [CachedPage([_chain('t0', [_tweet('t0', createdAt: base)])], 'c1')]},
        nextPages: nextPages,
      );
      final model = ShownFeedModel(
        cache: cache,
        chunks: [chunk],
        onAuthors: (_) {},
        send: (_) async => checkStatusCode(xResponse(200)),
      );
      addTearDown(model.destroy);
      await model.open();
      model.setOnlyMedia(true);

      await model.loadMore();
      expect(model.state.visiblePosts, isEmpty, reason: 'First 5 extra pages contained no photos');
      expect(model.state.pausedByLimit, isTrue, reason: 'Stops at maxAutoPagesPerLoad and marks paused');
      expect(model.state.hiddenCount, 6, reason: 'Initial page plus 5 fetched pages are hidden');

      await model.loadMore();
      expect(model.state.visiblePosts.map((c) => c.id), ['p6'], reason: 'Manual resume loads page 6 with the photo');
      expect(model.state.pausedByLimit, isFalse, reason: 'Pause clears once a matching post is found');
    });
  });

  group('TweetFeedController onlyMedia support', () {
    test('Should keep raw items across toggles and resume after paused batch', () async {
      final feed = TweetFeedController();
      addTearDown(feed.dispose);
      final text = _chain('t0', [_tweet('t0')]);
      final photo = _chain('p0', [_tweet('p0', mediaTypes: ['photo'])]);
      final pageMap = <String?, ({List<TweetChain> chains, String? nextCursor})>{
        null: (chains: [text, photo], nextCursor: 'c1'),
        for (var i = 1; i <= 5; i++) 'c$i': (chains: [_chain('t$i', [_tweet('t$i')])], nextCursor: 'c${i + 1}'),
        'c6': (chains: [_chain('p6', [_tweet('p6', mediaTypes: ['animated_gif'])])], nextCursor: null),
      };
      feed.loader = (cursor) async => pageMap[cursor]!;

      await feed.softRefresh();
      expect(feed.items.map((e) => e.id), ['t0', 'p0'], reason: 'Unfiltered shows all loaded chains');

      feed.setOnlyMedia(true);
      expect(feed.items.map((e) => e.id), ['p0'], reason: 'Enabling filter projects raw items immediately');
      expect(feed.hiddenCount.value, 1, reason: 'Counts hidden text-only chain');

      await feed.resumeFilteredLoad();
      expect(feed.pausedByLimit.value, isTrue, reason: 'Stops after 5 empty pages');
      expect(feed.rawHasMore, isTrue, reason: 'Raw cursor remains available for manual resume');

      await feed.resumeFilteredLoad();
      expect(feed.items.map((e) => e.id), ['p0', 'p6'], reason: 'Second resume finds GIF on page 6');
      expect(feed.pausedByLimit.value, isFalse, reason: 'Pause clears after match');

      feed.setOnlyMedia(false);
      expect(feed.items.length, 8, reason: 'Disabling filter restores all fetched raw chains');
    });
  });
}
