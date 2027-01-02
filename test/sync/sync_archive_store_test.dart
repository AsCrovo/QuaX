import 'package:flutter_test/flutter_test.dart';
import 'package:quax/client/client.dart';
import 'package:quax/database/repository.dart';
import 'package:quax/group/feed_cache.dart';
import 'package:quax/group/shown_feed.dart';
import 'package:quax/sync/sync_archive_store.dart';

import '../group/open_feed.dart';

TweetChain _chain(String id, DateTime createdAt, {List<String>? postIds}) => TweetChain(
  id: id,
  tweets: [
    for (final postId in postIds ?? [id])
      TweetWithCard()
        ..idStr = postId
        ..createdAt = createdAt,
  ],
  isPinned: false,
);

void main() {
  useFreshDatabase();

  final baseTime = DateTime.utc(2027, 1, 1, 12);

  test('Should append unique chains with monotonic seq and paginate by since_seq', () async {
    var now = baseTime;
    final store = SyncArchiveStore(Repository.writable, now: () => now);

    final inserted1 = await store.appendChains('h1', [
      _chain('100', baseTime),
      _chain('101', baseTime.add(const Duration(minutes: 1))),
      _chain('100', baseTime),
    ]);
    final inserted2 = await store.appendChains('h2', [
      _chain('200', baseTime.add(const Duration(minutes: 2))),
      _chain('201', baseTime.add(const Duration(minutes: 3))),
    ]);
    // Same conversation receiving a new reply must append as a new seq row.
    final insertedReply = await store.appendChains('h1', [
      _chain('100', baseTime.add(const Duration(minutes: 4)), postIds: ['100', '100r1']),
    ]);

    expect(inserted1, 2, reason: 'Duplicate chain in same batch must be ignored');
    expect(inserted2, 2, reason: 'Chains in another chunk must both persist');
    expect(insertedReply, 1, reason: 'Updated conversation with newer post ID must archive');

    final page1 = await store.querySince(sinceSeq: 0, limit: 2);
    expect(page1.items.map((e) => e.seq), [1, 2], reason: 'Pagination must return ascending seq');
    expect(page1.hasMore, isTrue, reason: 'More rows remain past seq 2');
    expect(page1.nextSeq, 2, reason: 'nextSeq must point to last delivered row');
    expect(page1.truncated, isFalse, reason: 'No rows have been purged');

    final page2 = await store.querySince(sinceSeq: page1.nextSeq, chunkHashes: {'h1'}, limit: 10);
    expect(page2.items.map((e) => e.chainId), ['100'], reason: 'Chunk filter must restrict to h1');
    expect(page2.hasMore, isFalse, reason: 'All matching rows were returned');
    expect(page2.latestSeq, 5, reason: 'latestSeq must reflect global high-water mark');
    expect(page2.minAvailableSeq, 1, reason: 'minAvailableSeq must reflect oldest retained row');
  });

  test('Should enforce age, per-chunk, and global retention limits and flag truncated cursors', () async {
    var now = baseTime;
    final store = SyncArchiveStore(Repository.writable, now: () => now);

    // 3 expired rows
    await store.appendChains('old', [
      _chain('e1', baseTime.subtract(const Duration(days: 20))),
      _chain('e2', baseTime.subtract(const Duration(days: 20))),
      _chain('e3', baseTime.subtract(const Duration(days: 20))),
    ], collectedAt: baseTime.subtract(const Duration(days: 15)));

    // 5 fresh rows in chunk h1, 3 fresh rows in chunk h2
    await store.appendChains('h1', [for (var i = 0; i < 5; i++) _chain('a$i', baseTime.add(Duration(minutes: i)))]);
    await store.appendChains('h2', [for (var i = 0; i < 3; i++) _chain('b$i', baseTime.add(Duration(minutes: i)))]);

    final result = await store.cleanup(
      policy: const SyncRetentionPolicy(maxAge: Duration(days: 14), maxRowsPerChunk: 3, maxTotalRows: 5),
      checkpoint: true,
    );

    expect(result.deletedByAge, 3, reason: 'Rows older than maxAge must be deleted');
    expect(result.deletedByChunkLimit, 2, reason: 'h1 had 5 rows and must trim to 3');
    expect(result.deletedByTotalLimit, 1, reason: 'Remaining 6 rows must trim globally to 5');

    final page = await store.querySince(sinceSeq: 1, limit: 10);
    expect(page.truncated, isTrue, reason: 'Cursor behind minAvailableSeq - 1 must flag truncation');
    expect(page.items.length, 5, reason: 'Only 5 newest rows should remain after cleanup');
  });

  test('Should preserve reading position in ShownFeed after merging 200+ synced chains', () {
    final existing = [for (var i = 0; i < 20; i++) _chain('c$i', baseTime.add(Duration(minutes: i)))];
    final initialPages = [CachedPage(existing.reversed.toList(), 'tail')];
    final shownFeed = const ShownFeed(hashes: {'h1'}).rebuild({'h1': initialPages});
    expect(shownFeed.shown.length, 20, reason: 'Initial list should show all 20 cached chains');

    final incoming = [for (var i = 15; i < 215; i++) _chain('c$i', baseTime.add(Duration(minutes: i)))];
    final mergedPages = mergeSyncedPages(initialPages, incoming)!;
    final preserved = shownFeed.rebuildPreservingPosition({'h1': mergedPages});

    expect(preserved.fellBackToLatest, isFalse,
        reason: 'Overlap anchor must remain visible when 200+ synced chains are merged without 100-cap trim');
    expect(preserved.feed.shown.length, 215, reason: 'All 215 unique chains must remain available');
  });
}
