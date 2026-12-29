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

User _user({String? id, String? screenName, String? name}) => User()
  ..idStr = id
  ..screenName = screenName
  ..name = name;

TweetWithCard _tweet(
  String id, {
  User? user,
  List<String> mediaTypes = const [],
  TweetWithCard? retweeted,
  TweetWithCard? quoted,
  TweetWithCard? birdwatch,
  bool isTombstone = false,
  DateTime? createdAt,
}) {
  final tweet = TweetWithCard()
    ..idStr = id
    ..user = user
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

    test('Should apply hideReposts orthogonally with onlyMedia and preserve raw items', () async {
      final feed = TweetFeedController();
      addTearDown(feed.dispose);
      final origText = _chain('origText', [_tweet('ot')]);
      final origPhoto = _chain('origPhoto', [_tweet('op', mediaTypes: ['photo'])]);
      final repostText = _chain('rtText', [_tweet('rt1', retweeted: _tweet('inner1'))]);
      final repostPhoto = _chain('rtPhoto', [_tweet('rt2', retweeted: _tweet('inner2', mediaTypes: ['photo']))]);
      final quotePhoto = _chain('qPhoto', [_tweet('q1', quoted: _tweet('qp', mediaTypes: ['photo']))]);
      final pageMap = <String?, ({List<TweetChain> chains, String? nextCursor})>{
        null: (chains: [origText, origPhoto, repostText, repostPhoto, quotePhoto], nextCursor: 'c1'),
        for (var i = 1; i <= 5; i++)
          'c$i': (chains: [_chain('rtExtra$i', [_tweet('rte$i', retweeted: _tweet('ri$i'))])], nextCursor: 'c${i + 1}'),
        'c6': (chains: [_chain('origLate', [_tweet('ol')])], nextCursor: null),
      };
      feed.loader = (cursor) async => pageMap[cursor]!;

      await feed.softRefresh();
      expect(feed.items, hasLength(5), reason: 'All 5 chains shown when unfiltered');

      feed.setHideReposts(true);
      expect(
        feed.items.map((e) => e.id),
        ['origText', 'origPhoto', 'qPhoto'],
        reason: 'Hide reposts removes pure reposts and keeps originals and quotes',
      );
      expect(feed.hiddenCount.value, 2, reason: 'Two pure repost chains are counted as hidden');
      expect(feed.onlyMedia.value, isFalse, reason: 'Mirror notifier remains false when only hideReposts is on');

      feed.setFilters(const FeedFilterOptions(onlyMedia: true, hideReposts: true));
      expect(
        feed.items.map((e) => e.id),
        ['origPhoto', 'qPhoto'],
        reason: 'Combined AND filter keeps only non-repost chains with photos or GIFs',
      );
      expect(feed.hiddenCount.value, 3, reason: 'Counts origText and both pure reposts as hidden');
      expect(feed.onlyMedia.value, isTrue, reason: 'Mirror notifier reflects onlyMedia state');

      feed.setOnlyMedia(false);
      await feed.resumeFilteredLoad();
      expect(feed.pausedByLimit.value, isTrue, reason: 'Stops after 5 pure-repost pages');
      expect(feed.rawHasMore, isTrue, reason: 'Cursor remains available for manual resume');

      await feed.resumeFilteredLoad();
      expect(feed.items.map((e) => e.id), contains('origLate'), reason: 'Resume finds original post on page 6');
      expect(feed.pausedByLimit.value, isFalse, reason: 'Pause clears once a non-repost post is found');

      feed.setFilters(FeedFilterOptions.none);
      expect(feed.items, hasLength(11), reason: 'Clearing filters restores every fetched raw chain');
      expect(feed.hiddenCount.value, 0, reason: 'Hidden count resets to zero');
    });
  });

  group('FeedFilterOptions and hideReposts predicates', () {
    test('Should track active state, activeCount, copyWith, and value equality', () {
      const none = FeedFilterOptions.none;
      const images = FeedFilterOptions(onlyMedia: true);
      const noReposts = FeedFilterOptions(hideReposts: true);
      const both = FeedFilterOptions(onlyMedia: true, hideReposts: true);

      expect(none.isActive, isFalse, reason: 'Default options are inactive');
      expect(none.activeCount, 0, reason: 'Zero active filters when none enabled');
      expect(images.isActive, isTrue, reason: 'onlyMedia marks options active');
      expect(images.activeCount, 1, reason: 'One active filter for onlyMedia');
      expect(noReposts.activeCount, 1, reason: 'One active filter for hideReposts');
      expect(both.activeCount, 2, reason: 'Two active filters when both enabled');
      expect(images.copyWith(hideReposts: true), both, reason: 'copyWith preserves existing fields');
      expect(both.hashCode, const FeedFilterOptions(onlyMedia: true, hideReposts: true).hashCode,
          reason: 'Equal options share hashCode');
    });

    test('Should distinguish pure reposts from originals and quotes across all 4 filter modes', () {
      final origText = _tweet('ot');
      final origPhoto = _tweet('op', mediaTypes: ['photo']);
      final origGif = _tweet('og', mediaTypes: ['animated_gif']);
      final origVideo = _tweet('ov', mediaTypes: ['video']);
      final quoteText = _tweet('qt', quoted: _tweet('innerText'));
      final quotePhoto = _tweet('qp', quoted: _tweet('innerPhoto', mediaTypes: ['photo']));
      final pureRepostText = _tweet('rtT', retweeted: _tweet('rInnerT'));
      final pureRepostPhoto = _tweet('rtP', retweeted: _tweet('rInnerP', mediaTypes: ['photo']));
      final repostOfQuotePhoto = _tweet(
        'rtQP',
        retweeted: _tweet('rInnerQ', quoted: _tweet('rQuotedP', mediaTypes: ['photo'])),
      );

      expect(isPureRepost(origText), isFalse, reason: 'Original post is not a pure repost');
      expect(isPureRepost(quoteText), isFalse, reason: 'Quote post has author commentary, not a pure repost');
      expect(isPureRepost(pureRepostText), isTrue, reason: 'Retweeted status marks a pure repost');
      expect(isPureRepost(repostOfQuotePhoto), isTrue, reason: 'Repost of a quote post is still a pure repost');

      const all = FeedFilterOptions.none;
      const onlyMedia = FeedFilterOptions(onlyMedia: true);
      const hideReposts = FeedFilterOptions(hideReposts: true);
      const both = FeedFilterOptions(onlyMedia: true, hideReposts: true);

      // All off: everything passes.
      for (final tweet in [origText, origPhoto, origGif, origVideo, quoteText, quotePhoto, pureRepostText, pureRepostPhoto, repostOfQuotePhoto]) {
        expect(tweetMatchesFeedFilters(tweet, all), isTrue, reason: 'Unfiltered mode keeps ${tweet.idStr}');
      }

      // Only images: matches existing v5.0.1 behavior.
      expect(tweetMatchesFeedFilters(origText, onlyMedia), isFalse, reason: 'Text excluded in images-only mode');
      expect(tweetMatchesFeedFilters(origVideo, onlyMedia), isFalse, reason: 'Video excluded in images-only mode');
      expect(tweetMatchesFeedFilters(origPhoto, onlyMedia), isTrue, reason: 'Photo kept in images-only mode');
      expect(tweetMatchesFeedFilters(origGif, onlyMedia), isTrue, reason: 'GIF kept in images-only mode');
      expect(tweetMatchesFeedFilters(pureRepostPhoto, onlyMedia), isTrue, reason: 'Repost with photo kept in images-only mode');
      expect(tweetMatchesFeedFilters(quotePhoto, onlyMedia), isTrue, reason: 'Quote with photo kept in images-only mode');
      expect(tweetMatchesFeedFilters(repostOfQuotePhoto, onlyMedia), isTrue, reason: 'Repost of quote with photo kept in images-only mode');

      // Only hideReposts: hides pure reposts, keeps all originals and quotes regardless of media.
      expect(tweetMatchesFeedFilters(origText, hideReposts), isTrue, reason: 'Original text kept when hiding reposts');
      expect(tweetMatchesFeedFilters(origVideo, hideReposts), isTrue, reason: 'Original video kept when hiding reposts');
      expect(tweetMatchesFeedFilters(quoteText, hideReposts), isTrue, reason: 'Quote text kept when hiding reposts');
      expect(tweetMatchesFeedFilters(quotePhoto, hideReposts), isTrue, reason: 'Quote photo kept when hiding reposts');
      expect(tweetMatchesFeedFilters(pureRepostText, hideReposts), isFalse, reason: 'Pure repost text hidden');
      expect(tweetMatchesFeedFilters(pureRepostPhoto, hideReposts), isFalse, reason: 'Pure repost photo hidden');
      expect(tweetMatchesFeedFilters(repostOfQuotePhoto, hideReposts), isFalse, reason: 'Repost of quote hidden');

      // Combined AND: non-repost AND (photo or GIF).
      expect(tweetMatchesFeedFilters(origPhoto, both), isTrue, reason: 'Original photo passes combined filter');
      expect(tweetMatchesFeedFilters(origGif, both), isTrue, reason: 'Original GIF passes combined filter');
      expect(tweetMatchesFeedFilters(quotePhoto, both), isTrue, reason: 'Quote with photo passes combined filter');
      expect(tweetMatchesFeedFilters(origText, both), isFalse, reason: 'Original text fails combined filter');
      expect(tweetMatchesFeedFilters(origVideo, both), isFalse, reason: 'Original video fails combined filter');
      expect(tweetMatchesFeedFilters(quoteText, both), isFalse, reason: 'Quote without image fails combined filter');
      expect(tweetMatchesFeedFilters(pureRepostPhoto, both), isFalse, reason: 'Pure repost with photo fails combined filter');
      expect(tweetMatchesFeedFilters(repostOfQuotePhoto, both), isFalse, reason: 'Repost of quote with photo fails combined filter');
    });

    test('Should evaluate chainMatchesFeedFilters per TweetChain', () {
      const hideReposts = FeedFilterOptions(hideReposts: true);
      const both = FeedFilterOptions(onlyMedia: true, hideReposts: true);

      expect(chainMatchesFeedFilters(_chain('empty', const []), FeedFilterOptions.none), isTrue,
          reason: 'Empty chain passes when no filters are active');
      expect(chainMatchesFeedFilters(_chain('empty', const []), hideReposts), isFalse,
          reason: 'Empty chain fails when a filter is active');
      expect(
        chainMatchesFeedFilters(_chain('rtOnly', [_tweet('rt', retweeted: _tweet('inner', mediaTypes: ['photo']))]), hideReposts),
        isFalse,
        reason: 'Chain containing only a pure repost is filtered out',
      );
      expect(
        chainMatchesFeedFilters(
          _chain('mixedOrig', [_tweet('rt', retweeted: _tweet('inner')), _tweet('orig')]),
          hideReposts,
        ),
        isTrue,
        reason: 'Chain with a non-repost tweet passes hideReposts',
      );
      expect(
        chainMatchesFeedFilters(
          _chain('mixedNoOrigMedia', [_tweet('rt', retweeted: _tweet('inner', mediaTypes: ['photo'])), _tweet('orig')]),
          both,
        ),
        isFalse,
        reason: 'Chain where only the repost has a photo fails combined AND filter',
      );
      expect(
        chainMatchesFeedFilters(
          _chain('mixedOrigMedia', [_tweet('rt', retweeted: _tweet('inner')), _tweet('origPhoto', mediaTypes: ['photo'])]),
          both,
        ),
        isTrue,
        reason: 'Chain where an original tweet has a photo passes combined AND filter',
      );
    });
  });

  group('PrefService persistence and FeedFilterStore', () {
    test('Should persist hideReposts independently and stay compatible with legacy onlyMedia config', () async {
      final prefs = PrefServiceCache(defaults: const {});
      // Simulate existing v5.0.1 preference with only feeds.only_media present.
      await prefs.set<String>(optionOnlyMediaFeeds, '["-1","for_you"]');

      expect(readFeedFilters(prefs, '-1'), const FeedFilterOptions(onlyMedia: true),
          reason: 'Legacy onlyMedia key loads with hideReposts defaulting to false');
      expect(isHideRepostsEnabled(prefs, '-1'), isFalse, reason: 'Unset hideReposts defaults to false');

      await setHideRepostsEnabled(prefs, '-1', true);
      await setHideRepostsEnabled(prefs, communityOnlyMediaKey('42'), true);

      expect(readOnlyMediaKeys(prefs), {'-1', 'for_you'}, reason: 'Updating hideReposts never clobbers onlyMedia');
      expect(readHideRepostsKeys(prefs), {'-1', 'community:42'}, reason: 'Both hideReposts keys persist independently');
      expect(
        readFeedFilters(prefs, '-1'),
        const FeedFilterOptions(onlyMedia: true, hideReposts: true),
        reason: 'Combined options reflect both independent pref sets',
      );

      await setHideRepostsEnabled(prefs, '-1', false);
      expect(isHideRepostsEnabled(prefs, '-1'), isFalse, reason: 'Disabling removes only target feed key');
      expect(isHideRepostsEnabled(prefs, 'community:42'), isTrue, reason: 'Other feed keys remain enabled');

      await prefs.set<String>(optionHideRepostsFeeds, 'not-json');
      expect(readHideRepostsKeys(prefs), isEmpty, reason: 'Malformed hideReposts JSON falls back safely');
    });

    test('Should update, clear, and reload orthogonal flags via FeedFilterStore', () async {
      final prefs = PrefServiceCache(defaults: const {});
      final store = FeedFilterStore(prefs: prefs, key: listOnlyMediaKey('7'));
      addTearDown(store.destroy);

      expect(store.state, FeedFilterOptions.none, reason: 'Starts with no active filters');
      await store.toggleHideReposts();
      expect(store.state, const FeedFilterOptions(hideReposts: true), reason: 'Toggle enables hideReposts only');
      await store.toggleOnlyMedia();
      expect(store.state, const FeedFilterOptions(onlyMedia: true, hideReposts: true),
          reason: 'Second toggle enables onlyMedia alongside hideReposts');

      final reloaded = FeedFilterStore(prefs: prefs, key: listOnlyMediaKey('7'));
      addTearDown(reloaded.destroy);
      expect(reloaded.state, const FeedFilterOptions(onlyMedia: true, hideReposts: true),
          reason: 'Reloaded store reads both persisted flags');

      await store.clearAll();
      expect(readFeedFilters(prefs, listOnlyMediaKey('7')), FeedFilterOptions.none,
          reason: 'clearAll resets both persisted flags');
    });
  });

  group('ShownFeedModel hideReposts projection and cap', () {
    test('Should filter reposts without mutating underlying ShownFeed and pause after 5 pages', () async {
      final chunk = SharedSearchFeedChunk([account('a')], includeReplies: true, includeRetweets: true);
      final base = DateTime(2026, 12, 29, 12);
      final initialRt = _chain(
        'rt0',
        [_tweet('rt0', retweeted: _tweet('inner0', mediaTypes: ['photo']), createdAt: base)],
      );
      final nextPages = <(String, String), CachedPage>{
        for (var i = 1; i <= 5; i++)
          (chunk.hash, 'c$i'): CachedPage(
            [
              _chain(
                'rt$i',
                [_tweet('rt$i', retweeted: _tweet('inner$i'), createdAt: base.subtract(Duration(minutes: i)))],
              ),
            ],
            'c${i + 1}',
          ),
        (chunk.hash, 'c6'): CachedPage(
          [_chain('q6', [_tweet('q6', quoted: _tweet('qp6', mediaTypes: ['photo']), createdAt: base.subtract(const Duration(minutes: 6)))])],
          null,
        ),
      };
      final cache = _MemoryFeedCache(
        pages: {chunk.hash: [CachedPage([initialRt], 'c1')]},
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

      model.setFilters(const FeedFilterOptions(onlyMedia: true, hideReposts: true));
      expect(model.state.visiblePosts, isEmpty, reason: 'Pure repost with photo is hidden when hideReposts is on');
      expect(model.state.hiddenCount, 1, reason: 'Counts hidden pure repost');
      expect(model.feed.shown, hasLength(1), reason: 'Underlying ShownFeed stays unfiltered');

      await model.loadMore();
      expect(model.state.visiblePosts, isEmpty, reason: 'Pages 1-5 only contained pure reposts');
      expect(model.state.pausedByLimit, isTrue, reason: 'Respects maxAutoPagesPerLoad cap');
      expect(model.state.hiddenCount, 6, reason: 'Counts initial plus 5 fetched repost pages');

      await model.loadMore();
      expect(model.state.visiblePosts.map((c) => c.id), ['q6'], reason: 'Manual resume reveals quote with photo on page 6');
      expect(model.state.pausedByLimit, isFalse, reason: 'Pause clears once a matching post is shown');

      model.setFilters(FeedFilterOptions.none);
      expect(model.state.visiblePosts, hasLength(7), reason: 'Clearing filters restores every cached/fetched chain');
    });

    test('Should mute pure reposts from muted users without affecting originals or inner authors', () async {
      final chunk = SharedSearchFeedChunk([account('a')], includeReplies: true, includeRetweets: true);
      final base = DateTime(2026, 12, 29, 12);
      final spammer = _user(id: 'u_spam', screenName: 'Spammer', name: 'Spammer');
      final friend = _user(id: 'u_friend', screenName: 'Friend', name: 'Friend');
      final spammerRt = _chain(
        'spamRt',
        [_tweet('s1', user: spammer, retweeted: _tweet('i1', user: friend, mediaTypes: ['photo']), createdAt: base)],
      );
      final friendRtOfSpammer = _chain(
        'friendRtOfSpammer',
        [
          _tweet(
            'f1',
            user: friend,
            retweeted: _tweet('i2', user: spammer, mediaTypes: ['photo']),
            createdAt: base.subtract(const Duration(minutes: 1)),
          ),
        ],
      );
      final spammerOrig = _chain(
        'spamOrig',
        [_tweet('s2', user: spammer, mediaTypes: ['photo'], createdAt: base.subtract(const Duration(minutes: 2)))],
      );
      final cache = _MemoryFeedCache(pages: {chunk.hash: [CachedPage([spammerRt, friendRtOfSpammer, spammerOrig], null)]});
      final model = ShownFeedModel(cache: cache, chunks: [chunk], onAuthors: (_) {});
      addTearDown(model.destroy);
      await model.open();

      final muted = MutedReposts.empty.add(const MutedRepostUser(idStr: 'u_spam', screenName: 'Spammer', name: 'Spammer'));
      model.setMutedReposts(muted);
      expect(
        model.state.visiblePosts.map((c) => c.id),
        ['friendRtOfSpammer', 'spamOrig'],
        reason: 'Only pure reposts where OUTER reposter is muted are filtered out',
      );
      expect(model.state.hiddenCount, 1, reason: 'Counts only the muted user repost');
      expect(model.state.noticeFilters, const FeedFilterOptions(hideReposts: true),
          reason: 'Notice copy reflects repost hiding when only per-user mute is active');
      expect(model.feed.shown, hasLength(3), reason: 'Underlying ShownFeed stays unfiltered');
    });
  });

  group('Per-user muted reposts model, persistence, and profile paging', () {
    test('Should match by idStr and case-insensitive screenName fallback and upgrade handle-only entries', () {
      const byHandle = MutedRepostUser(screenName: 'Alice');
      const byId = MutedRepostUser(idStr: '101', screenName: 'alice', name: 'Alice Art');

      var muted = MutedReposts.empty.add(byHandle);
      expect(muted.containsUser(screenName: 'ALICE'), isTrue, reason: 'Case-insensitive handle fallback matches');
      expect(muted.containsUser(idStr: '101'), isFalse, reason: 'Unrelated id alone does not match handle-only entry');

      muted = muted.add(byId);
      expect(muted.length, 1, reason: 'Adding entry with idStr upgrades previous handle-only entry');
      expect(muted.containsUser(idStr: '101'), isTrue, reason: 'Matches by idStr');
      expect(muted.containsUser(screenName: 'ALICE'), isTrue, reason: 'Also matches by lowercase screenName');
      expect(muted.containsUser(idStr: '999', screenName: 'bob'), isFalse, reason: 'Other users do not match');

      muted = muted.remove(byHandle);
      expect(muted.isEmpty, isTrue, reason: 'Removing by handle clears upgraded id-keyed entry cleanly');
    });

    test('Should check OUTER reposter only and combine orthogonally with onlyMedia', () {
      final spammer = _user(id: '10', screenName: 'spammer', name: 'Spammer');
      final artist = _user(id: '20', screenName: 'artist', name: 'Artist');
      final muted = MutedReposts.empty.add(const MutedRepostUser(idStr: '10', screenName: 'spammer', name: 'Spammer'));

      final spammerRtPhoto = _tweet('1', user: spammer, retweeted: _tweet('1i', user: artist, mediaTypes: ['photo']));
      final artistRtSpammerPhoto = _tweet('2', user: artist, retweeted: _tweet('2i', user: spammer, mediaTypes: ['photo']));
      final spammerOrigText = _tweet('3', user: spammer);
      final spammerOrigPhoto = _tweet('4', user: spammer, mediaTypes: ['photo']);
      final spammerQuotePhoto = _tweet('5', user: spammer, quoted: _tweet('5q', user: artist, mediaTypes: ['photo']));
      final spammerRtOfQuote = _tweet(
        '6',
        user: spammer,
        retweeted: _tweet('6i', user: artist, quoted: _tweet('6q', user: artist, mediaTypes: ['photo'])),
      );

      expect(isRepostFromMutedUser(spammerRtPhoto, muted), isTrue, reason: 'Outer reposter is muted');
      expect(isRepostFromMutedUser(artistRtSpammerPhoto, muted), isFalse, reason: 'Inner author is ignored');
      expect(isRepostFromMutedUser(spammerOrigPhoto, muted), isFalse, reason: 'Original post is never muted');
      expect(isRepostFromMutedUser(spammerQuotePhoto, muted), isFalse, reason: 'Quote post is never muted');
      expect(isRepostFromMutedUser(spammerRtOfQuote, muted), isTrue, reason: 'Repost of quote by muted user is muted');

      const onlyMedia = FeedFilterOptions(onlyMedia: true);
      expect(tweetMatchesFeedFilters(spammerRtPhoto, onlyMedia, mutedReposts: muted), isFalse,
          reason: 'Muted repost photo is hidden even with onlyMedia on');
      expect(tweetMatchesFeedFilters(artistRtSpammerPhoto, onlyMedia, mutedReposts: muted), isTrue,
          reason: 'Unmuted artist reposting muted user photo stays visible');
      expect(tweetMatchesFeedFilters(spammerOrigText, onlyMedia, mutedReposts: muted), isFalse,
          reason: 'Original text still excluded by onlyMedia');
      expect(tweetMatchesFeedFilters(spammerOrigPhoto, onlyMedia, mutedReposts: muted), isTrue,
          reason: 'Muted user original photo stays visible');
      expect(tweetMatchesFeedFilters(spammerQuotePhoto, onlyMedia, mutedReposts: muted), isTrue,
          reason: 'Muted user quote with photo stays visible');
      expect(tweetMatchesFeedFilters(spammerRtOfQuote, onlyMedia, mutedReposts: muted), isFalse,
          reason: 'Muted user repost of quote is hidden');
    });

    test('Should persist muted users independently via PrefService and MutedRepostsStore', () async {
      final prefs = PrefServiceCache(defaults: const {});
      await setOnlyMediaEnabled(prefs, '-1', true);
      await setHideRepostsEnabled(prefs, 'for_you', true);

      final store = MutedRepostsStore(prefs);
      addTearDown(store.destroy);
      const alice = MutedRepostUser(idStr: '101', screenName: 'alice', name: 'Alice');
      const bob = MutedRepostUser(screenName: 'bob');

      await store.mute(alice);
      await store.toggle(bob);
      expect(store.state.length, 2, reason: 'Both users are persisted');
      expect(store.isMuted(idStr: '101'), isTrue, reason: 'Alice is muted by idStr');
      expect(store.isMuted(screenName: 'BOB'), isTrue, reason: 'Bob is muted by handle fallback');
      expect(isOnlyMediaEnabled(prefs, '-1'), isTrue, reason: 'Existing onlyMedia pref untouched');
      expect(isHideRepostsEnabled(prefs, 'for_you'), isTrue, reason: 'Existing hideReposts pref untouched');

      final reloaded = MutedRepostsStore(prefs);
      addTearDown(reloaded.destroy);
      expect(reloaded.state.users.map((u) => u.displayHandle), ['@alice', '@bob'],
          reason: 'Reloaded store restores sorted muted users');

      await store.toggle(alice);
      expect(store.isMuted(idStr: '101'), isFalse, reason: 'Toggle removes Alice');
      await store.clearAll();
      expect(readMutedReposts(prefs).isEmpty, isTrue, reason: 'clearAll persists empty map');

      await prefs.set<String>(optionMutedRepostUsers, 'broken-json');
      expect(readMutedReposts(prefs).isEmpty, isTrue, reason: 'Malformed JSON falls back safely');
    });

    test('Should filter profile reposts even when outer tweet.user is null and enforce 5-page cap', () async {
      const owner = MutedRepostUser(idStr: 'u_prof', screenName: 'ArtistRT', name: 'Artist RT');
      final feed = TweetFeedController(profileRepostOwner: owner);
      addTearDown(feed.dispose);

      final pageMap = <String?, ({List<TweetChain> chains, String? nextCursor})>{
        null: (
          chains: [
            _chain('rtNoUser', [_tweet('rt0', retweeted: _tweet('i0'))]),
            _chain('orig0', [_tweet('o0')]),
          ],
          nextCursor: 'c1',
        ),
        for (var i = 1; i <= 5; i++)
          'c$i': (
            chains: [_chain('rtExtra$i', [_tweet('rte$i', retweeted: _tweet('ie$i'))])],
            nextCursor: 'c${i + 1}',
          ),
        'c6': (chains: [_chain('quote6', [_tweet('q6', quoted: _tweet('qi6'))])], nextCursor: null),
      };
      feed.loader = (cursor) async => pageMap[cursor]!;

      await feed.softRefresh();
      expect(feed.items, hasLength(2), reason: 'Unmuted profile shows repost and original');

      feed.setMutedReposts(MutedReposts.empty.add(owner));
      expect(feed.items.map((e) => e.id), ['orig0'], reason: 'Profile owner mute hides pure repost even without outer user');
      expect(feed.hiddenCount.value, 1, reason: 'Counts hidden profile repost');
      expect(feed.noticeFilters, const FeedFilterOptions(hideReposts: true), reason: 'Notice copy says reposts hidden');

      await feed.resumeFilteredLoad();
      expect(feed.pausedByLimit.value, isTrue, reason: 'Enforces 5-page auto-fetch cap on repost-heavy profile');

      await feed.resumeFilteredLoad();
      expect(feed.items.map((e) => e.id), ['orig0', 'quote6'], reason: 'Resume finds quote tweet on page 6');
      expect(feed.pausedByLimit.value, isFalse, reason: 'Pause clears once visible post is loaded');

      feed.setMutedReposts(MutedReposts.empty);
      expect(feed.items, hasLength(8), reason: 'Unmuting restores all fetched reposts instantly');
    });
  });
}
