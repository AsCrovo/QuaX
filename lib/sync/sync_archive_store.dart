import 'dart:convert';
import 'dart:math';

import 'package:quax/client/client.dart';
import 'package:quax/database/repository.dart';
import 'package:sqflite/sqflite.dart';

/// Retention thresholds for [SyncArchiveStore.cleanup].
class SyncRetentionPolicy {
  final Duration maxAge;
  final int maxTotalRows;
  final int maxRowsPerChunk;

  const SyncRetentionPolicy({
    this.maxAge = const Duration(days: 14),
    this.maxTotalRows = 50000,
    this.maxRowsPerChunk = 2000,
  });
}

/// Synthetic `chunk_hash` prefix used for standalone user/list backfill task archives.
const String backfillSyntheticChunkPrefix = 'backfill:task:';

/// Deterministic synthetic `chunk_hash` for storing results of a user or list backfill task.
String backfillTaskChunkHash(String taskId) => '$backfillSyntheticChunkPrefix$taskId';

/// Returns true when [chunkHash] belongs to a synthetic standalone backfill task archive.
bool isBackfillSyntheticHash(String chunkHash) => chunkHash.startsWith(backfillSyntheticChunkPrefix);

/// One archived [TweetChain] row with its strictly monotonic [seq] cursor.
class SyncArchiveEntry {
  final int seq;
  final String chunkHash;
  final String chainId;
  final String newestPostId;
  final int? newestCreatedAt;
  final String payloadJson;
  final int collectedAt;
  final bool isBackfill;

  const SyncArchiveEntry({
    required this.seq,
    required this.chunkHash,
    required this.chainId,
    required this.newestPostId,
    required this.newestCreatedAt,
    required this.payloadJson,
    required this.collectedAt,
    this.isBackfill = false,
  });

  factory SyncArchiveEntry.fromMap(Map<String, Object?> row) => SyncArchiveEntry(
    seq: row['seq'] as int,
    chunkHash: row['chunk_hash'] as String,
    chainId: row['chain_id'] as String,
    newestPostId: row['newest_post_id'] as String? ?? '',
    newestCreatedAt: row['newest_created_at'] as int?,
    payloadJson: row['payload_json'] as String,
    collectedAt: row['collected_at'] as int,
    isBackfill: switch (row['is_backfill']) {
      final bool flag => flag,
      final num n => n != 0,
      _ => false,
    },
  );

  Map<String, dynamic> toJson() => {
    'seq': seq,
    'chunk_hash': chunkHash,
    'chain_id': chainId,
    'newest_post_id': newestPostId,
    'newest_created_at': newestCreatedAt,
    'collected_at': collectedAt,
    'is_backfill': isBackfill,
    'chain': jsonDecode(payloadJson),
  };

  TweetChain toTweetChain() => TweetChain.fromJson(jsonDecode(payloadJson) as Map<String, dynamic>);
}

/// Per-chunk collector watermark and health state stored in `sync_chunk_state`.
class SyncChunkState {
  final String chunkHash;
  final DateTime? lastPolledAt;
  final DateTime? lastAttemptedAt;
  final String? newestPostId;
  final String? lastError;
  final bool hasGap;

  const SyncChunkState({
    required this.chunkHash,
    this.lastPolledAt,
    this.lastAttemptedAt,
    this.newestPostId,
    this.lastError,
    this.hasGap = false,
  });

  factory SyncChunkState.fromMap(Map<String, Object?> row) => SyncChunkState(
    chunkHash: row['chunk_hash'] as String,
    lastPolledAt: _dateOf((row['last_polled_at'] as num?)?.toInt()),
    lastAttemptedAt: _dateOf((row['last_attempted_at'] as num?)?.toInt()),
    newestPostId: row['newest_post_id'] as String?,
    lastError: row['last_error'] as String?,
    hasGap: switch (row['has_gap']) {
      final bool flag => flag,
      final num n => n != 0,
      _ => false,
    },
  );

  Map<String, dynamic> toJson() => {
    'chunk_hash': chunkHash,
    'last_polled_at': lastPolledAt?.millisecondsSinceEpoch,
    'last_attempted_at': lastAttemptedAt?.millisecondsSinceEpoch,
    'newest_post_id': newestPostId,
    'last_error': lastError,
    'has_gap': hasGap,
  };
}

/// Paginated incremental sync response from [SyncArchiveStore.querySince].
class SyncArchivePage {
  final List<SyncArchiveEntry> items;
  final int nextSeq;
  final int latestSeq;
  final int minAvailableSeq;
  final bool truncated;
  final bool hasMore;
  final List<SyncChunkState> gaps;
  final List<SyncChunkState> chunkStates;

  const SyncArchivePage({
    required this.items,
    required this.nextSeq,
    required this.latestSeq,
    required this.minAvailableSeq,
    required this.truncated,
    required this.hasMore,
    required this.gaps,
    this.chunkStates = const [],
  });

  Map<String, dynamic> toJson() => {
    'items': items.map((entry) => entry.toJson()).toList(),
    'next_seq': nextSeq,
    'latest_seq': latestSeq,
    'min_available_seq': minAvailableSeq,
    'truncated': truncated,
    'has_more': hasMore,
    'gaps': gaps.map((gap) => gap.toJson()).toList(),
    'chunk_states': chunkStates.map((state) => state.toJson()).toList(),
  };
}

/// Summary metrics for status reporting.
class SyncArchiveStats {
  final int latestSeq;
  final int minAvailableSeq;
  final int totalRows;
  final int collectedToday;
  final int chunkCount;
  final int gapCount;

  const SyncArchiveStats({
    required this.latestSeq,
    required this.minAvailableSeq,
    required this.totalRows,
    required this.collectedToday,
    required this.chunkCount,
    required this.gapCount,
  });
}

/// Outcome of [SyncArchiveStore.cleanup].
class SyncCleanupResult {
  final int deletedByAge;
  final int deletedByChunkLimit;
  final int deletedByTotalLimit;

  const SyncCleanupResult({
    this.deletedByAge = 0,
    this.deletedByChunkLimit = 0,
    this.deletedByTotalLimit = 0,
  });

  int get totalDeleted => deletedByAge + deletedByChunkLimit + deletedByTotalLimit;
}

const int maxSyncPageLimit = 500;
const int defaultSyncPageLimit = 500;

/// Extracts the newest post ID from [chain] for deduplication and watermark tracking.
String newestPostIdOf(TweetChain chain) {
  String? best;
  DateTime? bestTime;
  for (final tweet in chain.tweets) {
    final id = tweet.idStr;
    if (id == null || id.isEmpty) continue;
    final time = tweet.createdAt;
    if (best == null || (time != null && (bestTime == null || time.isAfter(bestTime)))) {
      best = id;
      bestTime = time;
    } else if (time == bestTime && _compareNumericId(id, best) > 0) {
      best = id;
    }
  }
  return best ?? chain.id;
}

DateTime? newestCreatedAtOf(TweetChain chain) {
  DateTime? best;
  for (final tweet in chain.tweets) {
    final time = tweet.createdAt;
    if (time != null && (best == null || time.isAfter(best))) {
      best = time;
    }
  }
  return best;
}

int _compareNumericId(String a, String b) {
  final ai = BigInt.tryParse(a);
  final bi = BigInt.tryParse(b);
  if (ai != null && bi != null) return ai.compareTo(bi);
  return a.compareTo(b);
}

DateTime? _dateOf(int? ms) => ms == null ? null : DateTime.fromMillisecondsSinceEpoch(ms);

/// Persistent append-only archive backing cross-hour / cross-day incremental sync.
class SyncArchiveStore {
  final Future<Database> Function() _database;
  final DateTime Function() _now;

  SyncArchiveStore(this._database, {DateTime Function()? now}) : _now = now ?? DateTime.now;

  /// Appends [chains] for [chunkHash], deduplicating by `(chunk_hash, chain_id, newest_post_id)`.
  /// Returns the number of newly inserted rows.
  Future<int> appendChains(
    String chunkHash,
    List<TweetChain> chains, {
    DateTime? collectedAt,
    bool isBackfill = false,
  }) async {
    if (chains.isEmpty) return 0;
    final collectedMs = (collectedAt ?? _now()).toUtc().millisecondsSinceEpoch;
    final database = await _database();
    return database.transaction((transaction) async {
      var inserted = 0;
      for (final chain in chains) {
        final newestId = newestPostIdOf(chain);
        final existing = await transaction.query(
          tableSyncPostArchive,
          columns: const ['seq'],
          where: 'chunk_hash = ? AND chain_id = ? AND newest_post_id = ?',
          whereArgs: [chunkHash, chain.id, newestId],
          limit: 1,
        );
        if (existing.isNotEmpty) continue;
        final newestAt = newestCreatedAtOf(chain)?.toUtc().millisecondsSinceEpoch;
        final payload = jsonEncode(chain.toJson());
        final rowId = await transaction.insert(
          tableSyncPostArchive,
          {
            'chunk_hash': chunkHash,
            'chain_id': chain.id,
            'newest_post_id': newestId,
            'newest_created_at': newestAt,
            'payload_json': payload,
            'collected_at': collectedMs,
            'is_backfill': isBackfill ? 1 : 0,
          },
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
        if (rowId > 0) inserted++;
      }
      return inserted;
    });
  }

  /// Queries archived entries for a single [chunkHash], ordered newest first, with total row count.
  Future<({List<SyncArchiveEntry> items, int total})> queryChunkResults(
    String chunkHash, {
    int limit = 200,
    int offset = 0,
  }) async {
    final safeLimit = limit.clamp(1, maxSyncPageLimit);
    final safeOffset = max(0, offset);
    final database = await _database();
    final total = _firstInt(
      await database.rawQuery(
        'SELECT COUNT(*) FROM $tableSyncPostArchive WHERE chunk_hash = ?',
        [chunkHash],
      ),
    );
    final rows = await database.query(
      tableSyncPostArchive,
      where: 'chunk_hash = ?',
      whereArgs: [chunkHash],
      orderBy: 'COALESCE(newest_created_at, 0) DESC, seq DESC',
      limit: safeLimit,
      offset: safeOffset,
    );
    return (items: rows.map(SyncArchiveEntry.fromMap).toList(), total: total);
  }

  /// Deletes all archived rows belonging to [chunkHash]. Returns number of deleted rows.
  Future<int> deleteChunk(String chunkHash) async {
    final database = await _database();
    return database.delete(
      tableSyncPostArchive,
      where: 'chunk_hash = ?',
      whereArgs: [chunkHash],
    );
  }

  /// Reads archived entries strictly after [sinceSeq], ordered ascending by `seq`.
  Future<SyncArchivePage> querySince({
    required int sinceSeq,
    Set<String>? chunkHashes,
    int limit = defaultSyncPageLimit,
  }) async {
    final safeSince = max(0, sinceSeq);
    final safeLimit = limit.clamp(1, maxSyncPageLimit);
    final database = await _database();
    final bounds = await _seqBounds(database);
    final minSeq = bounds.minSeq;
    final latestSeq = bounds.latestSeq;
    final resetDetected = safeSince > 0 && latestSeq > 0 && safeSince > latestSeq;
    final truncated = (safeSince > 0 && minSeq > 0 && safeSince < minSeq - 1) || resetDetected;

    final hashes = chunkHashes?.where((h) => h.isNotEmpty).toList() ?? const <String>[];
    final whereParts = <String>['seq > ?'];
    final whereArgs = <Object?>[safeSince];
    if (hashes.isNotEmpty) {
      whereParts.add('chunk_hash IN (${List.filled(hashes.length, '?').join(', ')})');
      whereArgs.addAll(hashes);
    }

    final rows = await database.query(
      tableSyncPostArchive,
      where: whereParts.join(' AND '),
      whereArgs: whereArgs,
      orderBy: 'seq ASC',
      limit: safeLimit + 1,
    );

    final hasMore = rows.length > safeLimit;
    final pageRows = hasMore ? rows.sublist(0, safeLimit) : rows;
    final items = pageRows.map(SyncArchiveEntry.fromMap).toList();
    final nextSeq = items.isNotEmpty ? items.last.seq : max(safeSince, latestSeq);

    final stateWhere = hashes.isNotEmpty
        ? 'chunk_hash IN (${List.filled(hashes.length, '?').join(', ')})'
        : null;
    final stateRows = await database.query(
      tableSyncChunkState,
      where: stateWhere,
      whereArgs: hashes.isNotEmpty ? hashes : null,
      orderBy: 'chunk_hash ASC',
    );
    final chunkStates = stateRows.map(SyncChunkState.fromMap).toList();
    final gaps = chunkStates.where((state) => state.hasGap).toList();

    return SyncArchivePage(
      items: items,
      nextSeq: nextSeq,
      latestSeq: latestSeq,
      minAvailableSeq: minSeq,
      truncated: truncated,
      hasMore: hasMore,
      gaps: gaps,
      chunkStates: chunkStates,
    );
  }

  Future<SyncChunkState?> getChunkState(String chunkHash) async {
    final rows = await (await _database()).query(
      tableSyncChunkState,
      where: 'chunk_hash = ?',
      whereArgs: [chunkHash],
      limit: 1,
    );
    return rows.isEmpty ? null : SyncChunkState.fromMap(rows.single);
  }

  Future<List<SyncChunkState>> getAllChunkStates() async {
    final rows = await (await _database()).query(tableSyncChunkState, orderBy: 'chunk_hash ASC');
    return rows.map(SyncChunkState.fromMap).toList();
  }

  /// Returns the newest archived post timestamp (epoch ms) for [chunkHash], or null when empty.
  Future<int?> latestCreatedAtForChunk(String chunkHash) async {
    final rows = await (await _database()).rawQuery(
      'SELECT MAX(newest_created_at) AS max_ts FROM $tableSyncPostArchive WHERE chunk_hash = ?',
      [chunkHash],
    );
    return (rows.firstOrNull?['max_ts'] as num?)?.toInt();
  }

  /// Updates watermark and health state for [chunkHash]. Uses update-then-insert for older SQLite compatibility.
  Future<void> updateChunkState({
    required String chunkHash,
    DateTime? lastPolledAt,
    DateTime? lastAttemptedAt,
    String? newestPostId,
    String? lastError,
    bool clearError = false,
    bool? hasGap,
  }) async {
    final database = await _database();
    final values = <String, Object?>{
      if (lastPolledAt != null) 'last_polled_at': lastPolledAt.toUtc().millisecondsSinceEpoch,
      if (lastAttemptedAt != null) 'last_attempted_at': lastAttemptedAt.toUtc().millisecondsSinceEpoch,
      'newest_post_id': ?newestPostId,
      if (clearError) 'last_error': null else 'last_error': ?lastError,
      if (hasGap != null) 'has_gap': hasGap ? 1 : 0,
    };
    if (values.isEmpty) return;

    await database.transaction((transaction) async {
      final updated = await transaction.update(
        tableSyncChunkState,
        values,
        where: 'chunk_hash = ?',
        whereArgs: [chunkHash],
      );
      if (updated == 0) {
        await transaction.insert(tableSyncChunkState, {'chunk_hash': chunkHash, ...values});
      }
    });
  }

  Future<SyncArchiveStats> stats({DateTime? dayStart}) async {
    final database = await _database();
    final bounds = await _seqBounds(database);
    final total = _firstInt(await database.rawQuery('SELECT COUNT(*) FROM $tableSyncPostArchive'));
    final now = _now();
    final startOfDay = (dayStart ?? DateTime(now.year, now.month, now.day)).toUtc().millisecondsSinceEpoch;
    final today = _firstInt(
      await database.rawQuery(
        'SELECT COUNT(*) FROM $tableSyncPostArchive WHERE collected_at >= ?',
        [startOfDay],
      ),
    );
    final chunkCount = _firstInt(await database.rawQuery('SELECT COUNT(*) FROM $tableSyncChunkState'));
    final gapCount = _firstInt(
      await database.rawQuery('SELECT COUNT(*) FROM $tableSyncChunkState WHERE has_gap = 1'),
    );
    return SyncArchiveStats(
      latestSeq: bounds.latestSeq,
      minAvailableSeq: bounds.minSeq,
      totalRows: total,
      collectedToday: today,
      chunkCount: chunkCount,
      gapCount: gapCount,
    );
  }

  /// Applies age, per-chunk, and global row limits, optionally running `PRAGMA wal_checkpoint(TRUNCATE)`.
  Future<SyncCleanupResult> cleanup({
    SyncRetentionPolicy policy = const SyncRetentionPolicy(),
    bool checkpoint = true,
  }) async {
    final database = await _database();
    final cutoffMs = _now().subtract(policy.maxAge).toUtc().millisecondsSinceEpoch;

    final result = await database.transaction((transaction) async {
      final deletedByAge = await transaction.delete(
        tableSyncPostArchive,
        where: 'collected_at < ?',
        whereArgs: [cutoffMs],
      );

      var deletedByChunk = 0;
      if (policy.maxRowsPerChunk > 0) {
        final chunks = await transaction.query(tableSyncPostArchive, columns: ['chunk_hash'], distinct: true);
        for (final row in chunks) {
          final hash = row['chunk_hash'] as String;
          final count = _firstInt(
            await transaction.rawQuery(
              'SELECT COUNT(*) FROM $tableSyncPostArchive WHERE chunk_hash = ?',
              [hash],
            ),
          );
          final excess = count - policy.maxRowsPerChunk;
          if (excess > 0) {
            deletedByChunk += await transaction.rawDelete(
              'DELETE FROM $tableSyncPostArchive WHERE seq IN ('
              'SELECT seq FROM $tableSyncPostArchive WHERE chunk_hash = ? ORDER BY seq ASC LIMIT ?)',
              [hash, excess],
            );
          }
        }
      }

      var deletedByTotal = 0;
      if (policy.maxTotalRows > 0) {
        final total = _firstInt(await transaction.rawQuery('SELECT COUNT(*) FROM $tableSyncPostArchive'));
        final excess = total - policy.maxTotalRows;
        if (excess > 0) {
          deletedByTotal = await transaction.rawDelete(
            'DELETE FROM $tableSyncPostArchive WHERE seq IN ('
            'SELECT seq FROM $tableSyncPostArchive ORDER BY seq ASC LIMIT ?)',
            [excess],
          );
        }
      }

      return SyncCleanupResult(
        deletedByAge: deletedByAge,
        deletedByChunkLimit: deletedByChunk,
        deletedByTotalLimit: deletedByTotal,
      );
    });

    if (checkpoint && result.totalDeleted > 0) {
      try {
        await database.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
      } catch (_) {
        // Non-fatal on engines that disallow checkpointing in-memory databases.
      }
    }
    return result;
  }

  Future<({int minSeq, int latestSeq})> _seqBounds(DatabaseExecutor database) async {
    final rows = await database.rawQuery(
      'SELECT MIN(seq) AS min_seq, MAX(seq) AS max_seq FROM $tableSyncPostArchive',
    );
    final row = rows.firstOrNull;
    return (
      minSeq: (row?['min_seq'] as num?)?.toInt() ?? 0,
      latestSeq: (row?['max_seq'] as num?)?.toInt() ?? 0,
    );
  }
}

int _firstInt(List<Map<String, Object?>> rows) {
  if (rows.isEmpty) return 0;
  final value = rows.first.values.firstOrNull;
  return (value as num?)?.toInt() ?? 0;
}
