import 'package:quax/client/client.dart';
import 'package:quax/group/feed_cache.dart';
import 'package:quax/tweet/refresh_scroll_anchor.dart';
import 'package:quax/utils/iterables.dart';

/// Where the list of a feed stands in a chunk: the cursor of its next page, and its oldest post loaded.
typedef ChunkPosition = ({String? cursor, DateTime? oldest});

/// Outcome of rebuilding a [ShownFeed] while preserving the user's current reading position.
typedef PreservedRebuildResult = ({ShownFeed feed, bool fellBackToLatest});

/// The list of a feed on screen, built from the cache of its chunks, and what it does not show yet.
class ShownFeed {
  /// The posts on screen, newest first.
  final List<TweetChain> shown;

  /// The posts loaded but older than the frontier, shown once the pages above them are.
  final List<TweetChain> held;

  final Set<String> hashes;

  /// The chunks already loaded, with the next page of the list in each: the refresh does not move them.
  final Map<String, ChunkPosition> positions;

  /// Grows at each rebuild, so that a next page asked before one is dropped.
  final int generation;

  /// Whether posts older than the newest non-null chunk frontier are held back.
  /// Disabled in sync-client mode where remote X paging is unavailable to fill gaps.
  final bool holdBackOlderThanFrontier;

  const ShownFeed({
    this.shown = const [],
    this.held = const [],
    this.hashes = const {},
    this.positions = const {},
    this.generation = 0,
    this.holdBackOlderThanFrontier = true,
  });

  /// The chunk whose next page comes next: the one with the newest frontier.
  String? get nextPageChunk =>
      _withNextPage.sorted((a, b) => _compareTimes(b.value.oldest, a.value.oldest)).firstOrNull?.key;

  bool get hasMore => nextPageChunk != null;

  /// The list built again from the [cache] of the chunks.
  ShownFeed rebuild(Map<String, List<CachedPage>> cache, {bool? holdBackOlderThanFrontier}) {
    final effectiveHoldBack = holdBackOlderThanFrontier ?? this.holdBackOlderThanFrontier;
    final cached = {for (final hash in hashes) hash: cache[hash] ?? const <CachedPage>[]};
    final positions = {
      for (final entry in cached.entries.where((entry) => entry.value.isNotEmpty))
        entry.key: (cursor: entry.value.last.cursor, oldest: _oldestOf(entry.value.expand((page) => page.chains))),
    };
    final posts = sortChainsNewestFirst(unseenChains(cached.values.expand((pages) => pages.expand((p) => p.chains))));
    return _split(
      posts,
      positions,
      generation: generation + 1,
      holdBackOlderThanFrontier: effectiveHoldBack,
    );
  }

  /// Rebuilds from [cache] while keeping already-shown posts and the reading anchor visible when overlapping.
  /// Prevents cache trimming and multi-chunk frontier shifts from dropping or holding back the reading position.
  PreservedRebuildResult rebuildPreservingPosition(
    Map<String, List<CachedPage>> cache, {
    bool? holdBackOlderThanFrontier,
  }) {
    final effectiveHoldBack = holdBackOlderThanFrontier ?? this.holdBackOlderThanFrontier;
    final rebuilt = rebuild(cache, holdBackOlderThanFrontier: effectiveHoldBack);
    if (shown.isEmpty) return (feed: rebuilt, fellBackToLatest: false);

    final rebuiltAll = [...rebuilt.shown, ...rebuilt.held];
    if (rebuiltAll.isEmpty) {
      return (
        feed: ShownFeed(
          shown: shown,
          held: held,
          hashes: hashes,
          positions: positions,
          generation: rebuilt.generation,
          holdBackOlderThanFrontier: effectiveHoldBack,
        ),
        fellBackToLatest: false,
      );
    }

    final existingIds = {for (final chain in shown) ...chainIdentityKeys(chain)};
    final overlapped = rebuiltAll.any((chain) => chainIdentityKeys(chain).any(existingIds.contains));
    if (!overlapped) {
      return (feed: rebuilt, fellBackToLatest: true);
    }

    final newChains = unseenChains(rebuiltAll, [...shown, ...held]);
    final releasedHeld = unseenChains(rebuilt.shown, [...shown, ...newChains]);
    final nextHeld = unseenChains(rebuilt.held, [...shown, ...newChains, ...releasedHeld]);
    final mergedPositions = <String, ChunkPosition>{
      for (final entry in rebuilt.positions.entries)
        entry.key: _keepOlderPosition(positions[entry.key], entry.value),
      for (final entry in positions.entries)
        if (hashes.contains(entry.key) && !rebuilt.positions.containsKey(entry.key)) entry.key: entry.value,
    };
    final mergedShown = (newChains.isEmpty && releasedHeld.isEmpty)
        ? shown
        : sortChainsNewestFirst([...newChains, ...releasedHeld, ...shown]);
    return (
      feed: ShownFeed(
        shown: mergedShown,
        held: nextHeld,
        hashes: hashes,
        positions: mergedPositions,
        generation: rebuilt.generation,
        holdBackOlderThanFrontier: effectiveHoldBack,
      ),
      fellBackToLatest: false,
    );
  }

  /// Adds the next [page] of [hash], unless the list was built again since it was asked at [askedAt].
  ShownFeed applyNextPage(String hash, TweetStatus page, {required int askedAt}) {
    final position = positions[hash];
    if (askedAt != generation || position == null) return this;
    final oldest = [position.oldest, _oldestOf(page.chains)].nonNulls.sorted((a, b) => a.compareTo(b)).firstOrNull;
    final cursor = page.chains.isEmpty ? null : page.cursorBottom;
    final posts = sortChainsNewestFirst(unseenChains([...held, ...page.chains], shown));
    final next = _split(
      posts,
      {...positions, hash: (cursor: cursor, oldest: oldest)},
      generation: generation,
      holdBackOlderThanFrontier: holdBackOlderThanFrontier,
    );
    return next._copy(shown: [...shown, ...next.shown]);
  }

  /// Follows the chunks the feed is made of now: the posts of a chunk gone stay, and those it held back show.
  ShownFeed withChunks(Set<String> hashes) {
    final kept = Map.fromEntries(positions.entries.where((entry) => hashes.contains(entry.key)));
    // A chunk gone may have set the frontier: the posts it held back show
    final released = _copy(hashes: hashes)._split(
      held,
      kept,
      generation: generation,
      holdBackOlderThanFrontier: holdBackOlderThanFrontier,
    );
    return released._copy(shown: [...shown, ...released.shown]);
  }

  /// Shows the [posts] not older than the frontier, and holds the others.
  ShownFeed _split(
    List<TweetChain> posts,
    Map<String, ChunkPosition> positions, {
    required int generation,
    required bool holdBackOlderThanFrontier,
  }) {
    final frontier = holdBackOlderThanFrontier ? _frontierOf(positions) : null;
    bool showable(TweetChain chain) => frontier == null || !_isBefore(_timeOf(chain), frontier);
    return ShownFeed(
      shown: posts.where(showable).toList(),
      held: posts.where((chain) => !showable(chain)).toList(),
      hashes: hashes,
      positions: positions,
      generation: generation,
      holdBackOlderThanFrontier: holdBackOlderThanFrontier,
    );
  }

  Iterable<MapEntry<String, ChunkPosition>> get _withNextPage =>
      positions.entries.where((entry) => entry.value.cursor != null);

  ShownFeed _copy({
    List<TweetChain>? shown,
    Set<String>? hashes,
    Map<String, ChunkPosition>? positions,
  }) => ShownFeed(
    shown: shown ?? this.shown,
    held: held,
    hashes: hashes ?? this.hashes,
    positions: positions ?? this.positions,
    generation: generation,
    holdBackOlderThanFrontier: holdBackOlderThanFrontier,
  );
}

/// Keeps [existing] when [incoming] was trimmed or replaced with a newer frontier.
ChunkPosition _keepOlderPosition(ChunkPosition? existing, ChunkPosition incoming) {
  if (existing == null || existing.oldest == null) return incoming;
  if (incoming.oldest == null || incoming.oldest!.isAfter(existing.oldest!)) return existing;
  return incoming;
}

/// The newest frontier among the chunks that still have pages: no post older than it shows.
DateTime? _frontierOf(Map<String, ChunkPosition> positions) => positions.values
    .where((position) => position.cursor != null)
    .map((position) => position.oldest)
    .nonNulls
    .sorted((a, b) => b.compareTo(a))
    .firstOrNull;

DateTime? _oldestOf(Iterable<TweetChain> chains) =>
    chains.map(_timeOf).nonNulls.sorted((a, b) => a.compareTo(b)).firstOrNull;

DateTime? _timeOf(TweetChain chain) => chain.tweets.firstOrNull?.createdAt;

/// Whether a post of [time] is older than [frontier]. A post without date never is.
bool _isBefore(DateTime? time, DateTime frontier) => time != null && time.isBefore(frontier);

int _compareTimes(DateTime? a, DateTime? b) => (a ?? DateTime(0)).compareTo(b ?? DateTime(0));
