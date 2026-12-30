import 'package:dart_twitter_api/twitter_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:quax/client/client.dart';
import 'package:quax/database/entities.dart';
import 'package:quax/group/feed_cache.dart';
import 'package:quax/group/feed_chunk.dart';
import 'package:quax/group/feed_refresh_controller.dart';
import 'package:quax/group/feed_scroll_controller.dart';
import 'package:quax/group/feed_tweet_list.dart';
import 'package:quax/group/refresh/background_refresh_model.dart';
import 'package:quax/group/shown_feed_model.dart';
import 'package:quax/release_notes/release_notes_model.dart';
import 'package:quax/tweet/date_filter.dart';
import 'package:quax/tweet/date_filter_widgets.dart';
import 'package:quax/tweet/day_browse_screen.dart';
import 'package:quax/tweet/media_filter.dart';
import 'package:quax/tweet/paginated_tweet_list.dart';

import '../subscriptions/fixtures.dart';
import '../tweet/pump_tweets.dart';
import '../ui/pump_app.dart';

Media _media(String type) => Media()..type = type;

TweetWithCard _tweet(
  String id, {
  required DateTime createdAt,
  List<String> mediaTypes = const [],
  TweetWithCard? retweeted,
}) {
  final text = 'post $id';
  final tweet = TweetWithCard()
    ..idStr = id
    ..text = text
    ..fullText = text
    ..displayTextRange = [0, text.length]
    ..retweetCount = 0
    ..quoteCount = 0
    ..favoriteCount = 0
    ..replyCount = 0
    ..user = (User()
      ..idStr = 'u1'
      ..screenName = 'tester'
      ..name = 'Tester')
    ..createdAt = createdAt
    ..retweetedStatusWithCard = retweeted;
  if (mediaTypes.isNotEmpty) {
    tweet.extendedEntities = Entities()..media = mediaTypes.map(_media).toList();
  }
  return tweet;
}

TweetChain _chain(
  String id,
  DateTime createdAt, {
  bool isPinned = false,
  List<String> mediaTypes = const [],
  TweetWithCard? retweeted,
}) => TweetChain(
  id: id,
  tweets: [_tweet(id, createdAt: createdAt, mediaTypes: mediaTypes, retweeted: retweeted)],
  isPinned: isPinned,
);

class _MemoryFeedCache extends Fake implements FeedCache {
  final Map<String, List<CachedPage>> pages;
  final Map<(String, String), CachedPage> nextPages;
  int nextPageRequests = 0;

  _MemoryFeedCache({required this.pages, this.nextPages = const {}});

  @override
  Stream<String> get stored => const Stream.empty();

  @override
  Future<Map<String, List<CachedPage>>> cachedPagesByChunk(Iterable<String> hashes) async => pages;

  @override
  Future<Set<String>> chunksWithUnrelatedPosts(Iterable<String> hashes) async => const {};

  @override
  Future<CachedPage?> cachedPageAfter(String hash, String cursor) async {
    nextPageRequests++;
    return nextPages[(hash, cursor)];
  }

  @override
  Future<void> storeNextPage(String hash, String cursor, TweetStatus nextPage) async {}
}

void main() {
  group('local date helpers and index', () {
    test('Should normalize dates to local calendar days and format YYYY-MM-DD', () {
      final local = DateTime(2026, 12, 28, 23, 45, 59);
      final day = localDayOf(local);

      expect(day, DateTime(2026, 12, 28), reason: 'Strips time-of-day components');
      expect(formatLocalDay(day), '2026-12-28', reason: 'Formats day with zero-padded month and day');
      expect(isSameLocalDay(DateTime(2026, 12, 28, 0, 0), local), isTrue, reason: 'Same calendar day matches');
      expect(isSameLocalDay(DateTime(2026, 12, 27, 23, 59), local), isFalse, reason: 'Different day does not match');
      expect(shiftLocalDay(DateTime(2026, 1, 1), -1), DateTime(2025, 12, 31), reason: 'Rolls cleanly across year boundary');
    });

    test('Should parse SQLite UTC CURRENT_TIMESTAMP strings accurately', () {
      final parsed = parseStoredTimestamp('2026-12-28 16:30:00');
      expect(parsed, isNotNull, reason: 'SQLite timestamp parses cleanly');
      expect(parsed!.isUtc, isTrue, reason: 'Naive SQLite CURRENT_TIMESTAMP must be treated as UTC');
      expect(parsed, DateTime.utc(2026, 12, 28, 16, 30, 0), reason: 'Preserves exact UTC instant');

      final iso = parseStoredTimestamp('2026-12-28T16:30:00+02:00');
      expect(iso?.toUtc(), DateTime.utc(2026, 12, 28, 14, 30, 0), reason: 'Respects explicit offset');
      expect(parseStoredTimestamp(''), isNull, reason: 'Empty string returns null');
    });

    test('Should compute available days, adjacent days, day jump fallback, and day separators', () {
      final d30 = DateTime(2026, 12, 30, 10);
      final d28 = DateTime(2026, 12, 28, 15);
      final d28Early = DateTime(2026, 12, 28, 8);
      final d25 = DateTime(2026, 12, 25, 9);
      final chains = [
        _chain('p1', d30),
        _chain('p2', d28),
        _chain('p3', d28Early),
        _chain('p4', d25),
      ];

      final days = availableLocalDays(chains);
      expect(
        days,
        [DateTime(2026, 12, 30), DateTime(2026, 12, 28), DateTime(2026, 12, 25)],
        reason: 'Unique local days sorted newest first',
      );

      final around27 = adjacentLocalDays(days, DateTime(2026, 12, 27));
      expect(around27.previous, DateTime(2026, 12, 25), reason: 'Nearest older day before Dec 27 is Dec 25');
      expect(around27.next, DateTime(2026, 12, 28), reason: 'Nearest newer day after Dec 27 is Dec 28');

      final exact = findFirstIndexForDay(chains, DateTime(2026, 12, 28));
      expect(exact?.index, 1, reason: 'Returns newest post index for Dec 28');
      expect(exact?.exact, isTrue, reason: 'Exact day match flag is true');

      final fallback = findFirstIndexForDay(chains, DateTime(2026, 12, 27));
      expect(fallback?.index, 1, reason: 'Falls back to closest day (Dec 28 over Dec 25)');
      expect(fallback?.exact, isFalse, reason: 'Fallback match flag is false');

      expect(shouldShowDaySeparator(chains, 0), isFalse, reason: 'No separator before first item');
      expect(shouldShowDaySeparator(chains, 1), isTrue, reason: 'Separator between Dec 30 and Dec 28');
      expect(shouldShowDaySeparator(chains, 2), isFalse, reason: 'No separator within Dec 28');
      expect(shouldShowDaySeparator(chains, 3), isTrue, reason: 'Separator between Dec 28 and Dec 25');
    });

    test('Should match a chain when any tweet in the thread falls on the target local day', () {
      final thread = TweetChain(
        id: 'thread-1',
        tweets: [
          _tweet('a', createdAt: DateTime(2026, 12, 28, 23, 55)),
          _tweet('b', createdAt: DateTime(2026, 12, 29, 0, 10)),
        ],
        isPinned: false,
      );

      expect(chainMatchesLocalDay(thread, DateTime(2026, 12, 28)), isTrue, reason: 'First tweet is on Dec 28');
      expect(chainMatchesLocalDay(thread, DateTime(2026, 12, 29)), isTrue, reason: 'Reply tweet is on Dec 29');
      expect(chainMatchesLocalDay(thread, DateTime(2026, 12, 30)), isFalse, reason: 'No tweet on Dec 30');
    });
  });

  group('X Search day query helpers and repacking', () {
    test('Should build UTC-safe since D-1 until D+1 query and trim strictly to target local day', () {
      final target = DateTime(2026, 7, 1);
      final range = daySearchRange(target);

      expect(range.sinceStr, '2026-06-30', reason: 'Queries one day before target');
      expect(range.untilStr, '2026-07-02', reason: 'Queries one day after target for global timezones');
      expect(
        appendDayOperators('from:FlutterDev', target),
        'from:FlutterDev since:2026-06-30 until:2026-07-02',
        reason: 'Appends since/until operators cleanly',
      );

      // Simulate X returning inclusive UTC until boundary posts around target day.
      final returned = [
        _chain('nextDay', DateTime(2026, 7, 2, 0, 1)),
        _chain('targetLate', DateTime(2026, 7, 1, 23, 59)),
        _chain('targetEarly', DateTime(2026, 7, 1, 0, 0)),
        _chain('prevDay', DateTime(2026, 6, 30, 23, 59)),
      ];
      final trimmed = filterChainsForLocalDay(returned, target);
      expect(
        trimmed.map((c) => c.id),
        ['targetLate', 'targetEarly'],
        reason: 'Client-side local-day trimming excludes boundary spillover from adjacent days',
      );
    });

    test('Should stop paging early only when all non-pinned chains are before target day 00:00 local', () {
      final target = DateTime(2026, 12, 28);

      expect(shouldStopDaySearchPaging(const [], target), isTrue, reason: 'Empty page ends paging');
      expect(
        shouldStopDaySearchPaging([_chain('pin', DateTime(2024, 1, 1), isPinned: true)], target),
        isFalse,
        reason: 'Pinned old post alone must not stop paging',
      );
      expect(
        shouldStopDaySearchPaging([
          _chain('pin', DateTime(2024, 1, 1), isPinned: true),
          _chain('today', DateTime(2026, 12, 28, 0, 0)),
        ], target),
        isFalse,
        reason: 'A non-pinned post at target 00:00 still belongs to target day',
      );
      expect(
        shouldStopDaySearchPaging([
          _chain('pin', DateTime(2024, 1, 1), isPinned: true),
          _chain('older1', DateTime(2026, 12, 27, 23, 59)),
          _chain('older2', DateTime(2026, 12, 27, 12, 0)),
        ], target),
        isTrue,
        reason: 'All non-pinned posts are strictly earlier than target 00:00 local',
      );
    });

    test('Should repack GroupDaySearchSource within 476-char budget, keep lists top-level, skip communities, and strip date operators', () {
      final manyAccounts = [
        for (var i = 0; i < 40; i++)
          UserSubscription(
            id: 'id_$i',
            screenName: 'account_name_number_$i',
            name: 'Account $i',
            profileImageUrlHttps: null,
            verified: false,
            createdAt: DateTime(2025, 1, 1),
            inFeed: true,
          ),
      ];
      final savedSearchWithDates = SearchSubscription(
        id: 'flutter since:2025-01-01 until:2025-02-01',
        createdAt: DateTime(2025, 1, 2),
      );
      final listChunk = ListFeedChunk(
        ListSubscription(id: '998877', name: 'Devs', bannerUrl: null, createdAt: DateTime(2025, 1, 3)),
        includeReplies: false,
        includeRetweets: true,
      );
      final communityChunk = CommunityFeedChunk(
        CommunitySubscription(id: '554433', name: 'Flutter', bannerUrl: null, createdAt: DateTime(2025, 1, 4)),
      );

      final source = GroupDaySearchSource(
        title: 'Test Group',
        chunks: [
          SharedSearchFeedChunk([...manyAccounts, savedSearchWithDates], includeReplies: false, includeRetweets: false),
          listChunk,
          communityChunk,
        ],
      );

      final built = source.buildQueriesForDay(DateTime(2026, 12, 28));
      expect(built.skippedCommunities, 1, reason: 'Community chunk is skipped and counted');
      expect(built.strippedDateSubscriptions, 1, reason: 'Embedded since/until operators are stripped and counted');
      expect(built.queries.length, greaterThan(2), reason: 'Repacks large account group under 476 chars plus list query');

      for (final query in built.queries) {
        expect(query.length, lessThanOrEqualTo(512), reason: 'Final query with date operators must stay within X 512 limit');
        expect(query, contains('since:2026-12-27 until:2026-12-29'), reason: 'Every query carries UTC-safe day range');
      }
      expect(
        built.queries.any((q) => q.startsWith('list:998877 ')),
        isTrue,
        reason: 'List query remains top-level list:<id>',
      );
      expect(
        built.queries.any((q) => q.contains('2025-01-01') || q.contains('2025-02-01')),
        isFalse,
        reason: 'Old embedded date bounds from saved search must not leak into day query',
      );
    });

    test('Should build valid single-day queries for ListDaySearchSource and ProfileDaySearchSource', () {
      final listBuilt = const ListDaySearchSource(
        title: 'Art',
        listId: '12345',
        includeReplies: false,
        includeRetweets: false,
      ).buildQueriesForDay(DateTime(2026, 12, 20));
      expect(
        listBuilt.queries,
        ['list:12345 -filter:replies -filter:retweets since:2026-12-19 until:2026-12-21'],
        reason: 'List day query uses top-level list:<id> syntax',
      );

      final profileBuilt = const ProfileDaySearchSource(
        title: '@alice',
        screenName: '@alice',
        includeReplies: true,
        includeRetweets: true,
      ).buildQueriesForDay(DateTime(2026, 12, 20));
      expect(
        profileBuilt.queries,
        ['from:alice include:nativeretweets since:2026-12-19 until:2026-12-21'],
        reason: 'Profile day query strips leading @ and applies UTC-safe bounds',
      );
    });
  });

  group('DateFilterStore and SavedDateBasisStore', () {
    test('Should manage in-memory day selection, shifting, clearing, and basis toggle', () {
      final dateStore = DateFilterStore();
      final basisStore = SavedDateBasisStore();
      addTearDown(dateStore.destroy);
      addTearDown(basisStore.destroy);

      expect(dateStore.selectedDay, isNull, reason: 'Starts unfiltered');
      expect(basisStore.state, SavedDateBasis.savedAt, reason: 'Saved defaults to saved/liked date');

      dateStore.selectDay(DateTime(2026, 12, 28, 22, 15));
      expect(dateStore.selectedDay, DateTime(2026, 12, 28), reason: 'Normalizes selected day');

      dateStore.shiftDay(-1);
      expect(dateStore.selectedDay, DateTime(2026, 12, 27), reason: 'Shifts to previous day');

      dateStore.shiftDay(2);
      expect(dateStore.selectedDay, DateTime(2026, 12, 29), reason: 'Shifts forward two days');

      dateStore.clear();
      expect(dateStore.selectedDay, isNull, reason: 'Clears back to all days');
      expect(dateStore.state, DateFilterState.none, reason: 'State resets to DateFilterState.none');

      basisStore.toggle();
      expect(basisStore.state, SavedDateBasis.createdAt, reason: 'Toggles to post publish date');
      basisStore.toggle();
      expect(basisStore.state, SavedDateBasis.savedAt, reason: 'Toggles back to saved/liked date');
    });
  });

  group('Orthogonal filtering and no auto-5-page burn', () {
    test('Should combine selectedDate orthogonally with display filters in ShownFeedModel without mutating feed.shown', () async {
      final chunk = SharedSearchFeedChunk([account('a')], includeReplies: true, includeRetweets: true);
      final posts = [
        _chain('d29_photo', DateTime(2026, 12, 29, 12), mediaTypes: ['photo']),
        _chain('d28_text', DateTime(2026, 12, 28, 12)),
        _chain('d28_photo', DateTime(2026, 12, 28, 11), mediaTypes: ['photo']),
        _chain('d28_rt_photo', DateTime(2026, 12, 28, 10), retweeted: _tweet('inner', createdAt: DateTime(2026, 12, 28, 9), mediaTypes: ['photo'])),
      ];
      final cache = _MemoryFeedCache(pages: {chunk.hash: [CachedPage(posts, null)]});
      final model = ShownFeedModel(cache: cache, chunks: [chunk], onAuthors: (_) {});
      addTearDown(model.destroy);
      await model.open();

      model.setSelectedDate(DateTime(2026, 12, 28));
      expect(
        model.state.visiblePosts.map((c) => c.id),
        ['d28_text', 'd28_photo', 'd28_rt_photo'],
        reason: 'Only Dec 28 posts are visible',
      );

      model.setFilters(const FeedFilterOptions(onlyMedia: true, hideReposts: true));
      expect(
        model.state.visiblePosts.map((c) => c.id),
        ['d28_photo'],
        reason: 'Date, images-only, and hide-reposts compose via AND',
      );
      expect(model.feed.shown, hasLength(4), reason: 'Underlying feed stays intact');

      model.setSelectedDate(null);
      expect(
        model.state.visiblePosts.map((c) => c.id),
        ['d29_photo', 'd28_photo'],
        reason: 'Clearing date restores display-filtered posts from all days immediately',
      );
    });

    test('Should NOT auto-fetch 5 pages in TweetFeedController when selectedDate hides all loaded posts', () async {
      final feed = TweetFeedController();
      addTearDown(feed.dispose);
      var calls = 0;
      feed.loader = (cursor) async {
        calls++;
        return (chains: [_chain('d29_$calls', DateTime(2026, 12, 29, 12))], nextCursor: 'c$calls');
      };

      feed.setSelectedDate(DateTime(2026, 12, 20));
      await feed.softRefresh();

      expect(calls, 1, reason: 'Must fetch only 1 page rather than burning 5 pages while filtering by day');
      expect(feed.items, isEmpty, reason: 'No posts match Dec 20');
      expect(feed.rawHasMore, isTrue, reason: 'Raw cursor stays available for manual load-more');
      expect(feed.rawItems, hasLength(1), reason: 'Raw items remain preserved');
    });
  });

  group('DayBrowseModel isolated online search', () {
    test('Should query serially, trim UTC spillover, stop early on older page, and skip communities', () async {
      final calls = <String>[];
      final source = GroupDaySearchSource(
        title: 'Mixed',
        chunks: [
          SharedSearchFeedChunk([account('alice')], includeReplies: true, includeRetweets: true),
          CommunityFeedChunk(CommunitySubscription(id: 'c1', name: 'Comm', bannerUrl: null, createdAt: DateTime(2025))),
        ],
      );

      final model = DayBrowseModel(
        source: source,
        initialDay: DateTime(2026, 12, 28),
        fetcher: (query, {cursor}) async {
          calls.add('$query|${cursor ?? "first"}');
          if (cursor == null) {
            return TweetStatus(
              chains: [
                _chain('nextDay', DateTime(2026, 12, 29, 0, 5)),
                _chain('match1', DateTime(2026, 12, 28, 18, 0)),
              ],
              cursorBottom: 'page2',
              cursorTop: null,
            );
          }
          return TweetStatus(
            chains: [_chain('olderDay', DateTime(2026, 12, 27, 23, 55))],
            cursorBottom: 'page3',
            cursorTop: null,
          );
        },
      );
      addTearDown(model.destroy);

      await model.loadDay(DateTime(2026, 12, 28));
      expect(calls, hasLength(1), reason: 'Initial load sends 1 page per chunk');
      expect(model.state.skippedCommunities, 1, reason: 'Reports skipped community count');
      expect(model.state.visibleChains.map((c) => c.id), ['match1'], reason: 'Trims spillover from Dec 29');
      expect(model.state.hasMore, isTrue, reason: 'Next cursor remains available before older page');

      await model.loadMore();
      expect(calls, hasLength(2), reason: 'Manual loadMore fetches page 2');
      expect(model.state.hasMore, isFalse, reason: 'Early-stops once page 2 falls strictly before Dec 28 00:00');
      expect(model.state.visibleChains.map((c) => c.id), ['match1'], reason: 'Dec 27 post is trimmed out');
    });
  });

  group('FeedTweetList date filter widget integration', () {
    testWidgets('Should render empty-day notice without auto-paging 5 pages, and render day bar and separators', (tester) async {
      final chunk = SharedSearchFeedChunk([account('a')], includeReplies: true, includeRetweets: true);
      final posts = [
        _chain('d30', DateTime(2026, 12, 30, 12)),
        _chain('d28', DateTime(2026, 12, 28, 12)),
      ];
      final cache = _MemoryFeedCache(
        pages: {chunk.hash: [CachedPage(posts, 'c1')]},
        nextPages: {
          (chunk.hash, 'c1'): CachedPage([_chain('d27', DateTime(2026, 12, 27, 12))], 'c2'),
        },
      );
      final model = ShownFeedModel(cache: cache, chunks: [chunk], onAuthors: (_) {});
      final dateStore = DateFilterStore();
      final dateJump = DateJumpController();
      final scrollController = FeedScrollController();
      addTearDown(model.destroy);
      addTearDown(dateStore.destroy);
      addTearDown(scrollController.dispose);
      await model.open();

      await pumpInApp(
        tester,
        MultiProvider(
          providers: [
            InheritedProvider<FeedScrollController>.value(value: scrollController),
            Provider<BackgroundRefreshModel?>.value(value: null),
            Provider<ReleaseNotesModel?>.value(value: null),
            Provider<FeedRefreshController?>.value(value: null),
          ],
          child: withAppModels(
            FeedTweetList(
              model: model,
              emptyMessage: 'Empty',
              dateFilterStore: dateStore,
              dateJumpController: dateJump,
            ),
          ),
        ),
        settle: false,
      );

      // Initial load pulls the cached page (d27) into the 2-item viewport, giving d30 -> d28 -> d27 (2 day dividers).
      expect(
        find.byType(DaySeparatorHeader),
        findsNWidgets(2),
        reason: 'Shows inline day separators between Dec 30, Dec 28, and Dec 27',
      );
      final requestsBeforeDateFilter = cache.nextPageRequests;

      // Select an empty day between Dec 30 and Dec 28.
      dateStore.selectDay(DateTime(2026, 12, 29));
      model.setSelectedDate(DateTime(2026, 12, 29));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.byType(ActiveDateFilterBar), findsOneWidget, reason: 'Displays active date bar');
      expect(find.byType(EmptyDateNotice), findsOneWidget, reason: 'Displays empty-day card instead of blank list');
      expect(
        cache.nextPageRequests,
        requestsBeforeDateFilter,
        reason: 'Must NOT auto-fetch older pages when a day has no loaded posts',
      );
    });
  });
}
