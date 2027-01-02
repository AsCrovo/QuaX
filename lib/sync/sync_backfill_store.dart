import 'dart:convert';
import 'dart:math';

import 'package:quax/database/repository.dart';
import 'package:quax/sync/sync_archive_store.dart';
import 'package:quax/tweet/date_filter.dart';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

/// Target scope of a date-range backfill task.
enum BackfillTargetKind {
  allGroups('all_groups'),
  group('group'),
  user('user'),
  list('list');

  final String wireName;

  const BackfillTargetKind(this.wireName);

  static BackfillTargetKind? fromWire(String? raw) {
    if (raw == null) return null;
    for (final value in values) {
      if (value.wireName == raw) return value;
    }
    return null;
  }

  bool get mergesIntoGroupTimeline => this == allGroups || this == group;

  bool get usesSyntheticArchive => this == user || this == list;
}

/// Scheduling strategy for executing a backfill task on the collector server.
enum BackfillScheduleMode {
  idleGap('idle_gap'),
  idleWindow('idle_window'),
  immediate('immediate');

  final String wireName;

  const BackfillScheduleMode(this.wireName);

  static BackfillScheduleMode fromWire(String? raw) {
    for (final value in values) {
      if (value.wireName == raw) return value;
    }
    return BackfillScheduleMode.idleGap;
  }
}

/// Lifecycle state of a persisted backfill task.
enum BackfillTaskStatus {
  queued,
  running,
  paused,
  completed,
  failed,
  cancelled;

  static BackfillTaskStatus fromWire(String? raw) => values.asNameMap()[raw] ?? BackfillTaskStatus.queued;

  bool get isRunnable => this == queued || this == running;

  bool get isTerminal => this == completed || this == cancelled;
}

/// Thrown when a client or API request attempts to create an invalid backfill task.
class SyncBackfillValidationException implements Exception {
  final String message;

  const SyncBackfillValidationException(this.message);

  @override
  String toString() => message;
}

/// Immutable representation of one row in `sync_backfill_task`.
class SyncBackfillTask {
  static const int defaultIdleStartHour = 1;
  static const int defaultIdleEndHour = 7;
  static const int defaultMaxPagesPerDay = 5;
  static const int unlimitedMaxPagesPerDay = 0;
  static const int minAllowedPagesPerDay = 1;
  static const int maxAllowedPagesPerDay = 10;

  /// Normalizes persisted or API-supplied `max_pages_per_day`:
  /// `0` means unlimited, negative falls back to [defaultMaxPagesPerDay],
  /// and positive values are clamped to `[minAllowedPagesPerDay, maxAllowedPagesPerDay]`.
  static int normalizeMaxPagesPerDay(int value) {
    if (value == unlimitedMaxPagesPerDay) return unlimitedMaxPagesPerDay;
    if (value < unlimitedMaxPagesPerDay) return defaultMaxPagesPerDay;
    return value.clamp(minAllowedPagesPerDay, maxAllowedPagesPerDay);
  }

  final String id;
  final BackfillTargetKind targetKind;
  final String targetId;
  final String targetLabel;
  final String startDay;
  final String endDay;
  final BackfillScheduleMode scheduleMode;
  final int idleStartHour;
  final int idleEndHour;
  final int maxPagesPerDay;
  final BackfillTaskStatus status;
  final int totalUnits;
  final int completedUnits;
  final String? currentDay;
  final int currentChunkIndex;
  final int collectedCount;
  final String? lastError;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? finishedAt;

  const SyncBackfillTask({
    required this.id,
    required this.targetKind,
    required this.targetId,
    required this.targetLabel,
    required this.startDay,
    required this.endDay,
    this.scheduleMode = BackfillScheduleMode.idleGap,
    this.idleStartHour = defaultIdleStartHour,
    this.idleEndHour = defaultIdleEndHour,
    this.maxPagesPerDay = defaultMaxPagesPerDay,
    this.status = BackfillTaskStatus.queued,
    this.totalUnits = 0,
    this.completedUnits = 0,
    this.currentDay,
    this.currentChunkIndex = 0,
    this.collectedCount = 0,
    this.lastError,
    required this.createdAt,
    required this.updatedAt,
    this.finishedAt,
  });

  bool get isSyntheticTarget => targetKind.usesSyntheticArchive;

  bool get isUnlimitedPagesPerDay => maxPagesPerDay == unlimitedMaxPagesPerDay;

  String get syntheticChunkHash => backfillTaskChunkHash(id);

  double get progress {
    if (status == BackfillTaskStatus.completed) return 1.0;
    if (totalUnits <= 0) return 0.0;
    return (completedUnits / totalUnits).clamp(0.0, 1.0);
  }

  /// Returns true when [time]'s local hour is within `[idleStartHour, idleEndHour)`.
  /// Supports same-day windows (e.g. `1..7`) and midnight wrap-around (e.g. `23..7`).
  bool isIdleWindowActive(DateTime time) =>
      isHourWithinWindow(time.toLocal().hour, startHour: idleStartHour, endHour: idleEndHour);

  factory SyncBackfillTask.fromMap(Map<String, Object?> row) => SyncBackfillTask(
    id: row['id'] as String,
    targetKind: BackfillTargetKind.fromWire(row['target_kind'] as String?) ?? BackfillTargetKind.allGroups,
    targetId: row['target_id'] as String? ?? '',
    targetLabel: row['target_label'] as String? ?? '',
    startDay: row['start_day'] as String,
    endDay: row['end_day'] as String,
    scheduleMode: BackfillScheduleMode.fromWire(row['schedule_mode'] as String?),
    idleStartHour: ((row['idle_start_hour'] as num?)?.toInt() ?? defaultIdleStartHour).clamp(0, 23),
    idleEndHour: ((row['idle_end_hour'] as num?)?.toInt() ?? defaultIdleEndHour).clamp(0, 23),
    maxPagesPerDay: normalizeMaxPagesPerDay((row['max_pages_per_day'] as num?)?.toInt() ?? defaultMaxPagesPerDay),
    status: BackfillTaskStatus.fromWire(row['status'] as String?),
    totalUnits: max(0, (row['total_units'] as num?)?.toInt() ?? 0),
    completedUnits: max(0, (row['completed_units'] as num?)?.toInt() ?? 0),
    currentDay: row['current_day'] as String?,
    currentChunkIndex: max(0, (row['current_chunk_index'] as num?)?.toInt() ?? 0),
    collectedCount: max(0, (row['collected_count'] as num?)?.toInt() ?? 0),
    lastError: row['last_error'] as String?,
    createdAt: DateTime.fromMillisecondsSinceEpoch((row['created_at'] as num?)?.toInt() ?? 0),
    updatedAt: DateTime.fromMillisecondsSinceEpoch((row['updated_at'] as num?)?.toInt() ?? 0),
    finishedAt: (row['finished_at'] as num?) == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch((row['finished_at'] as num).toInt()),
  );

  factory SyncBackfillTask.fromJson(Map<String, dynamic> json) =>
      SyncBackfillTask.fromMap(Map<String, Object?>.from(json));

  Map<String, Object?> toMap() => {
    'id': id,
    'target_kind': targetKind.wireName,
    'target_id': targetId,
    'target_label': targetLabel,
    'start_day': startDay,
    'end_day': endDay,
    'schedule_mode': scheduleMode.wireName,
    'idle_start_hour': idleStartHour,
    'idle_end_hour': idleEndHour,
    'max_pages_per_day': maxPagesPerDay,
    'status': status.name,
    'total_units': totalUnits,
    'completed_units': completedUnits,
    'current_day': currentDay,
    'current_chunk_index': currentChunkIndex,
    'collected_count': collectedCount,
    'last_error': lastError,
    'created_at': createdAt.toUtc().millisecondsSinceEpoch,
    'updated_at': updatedAt.toUtc().millisecondsSinceEpoch,
    'finished_at': finishedAt?.toUtc().millisecondsSinceEpoch,
  };

  Map<String, dynamic> toJson() => {
    'id': id,
    'target_kind': targetKind.wireName,
    'target_id': targetId,
    'target_label': targetLabel,
    'start_day': startDay,
    'end_day': endDay,
    'schedule_mode': scheduleMode.wireName,
    'idle_start_hour': idleStartHour,
    'idle_end_hour': idleEndHour,
    'max_pages_per_day': maxPagesPerDay,
    'status': status.name,
    'total_units': totalUnits,
    'completed_units': completedUnits,
    'current_day': currentDay,
    'current_chunk_index': currentChunkIndex,
    'collected_count': collectedCount,
    'last_error': lastError,
    'created_at': createdAt.toUtc().millisecondsSinceEpoch,
    'updated_at': updatedAt.toUtc().millisecondsSinceEpoch,
    'finished_at': finishedAt?.toUtc().millisecondsSinceEpoch,
  };

  SyncBackfillTask copyWith({
    BackfillTaskStatus? status,
    int? totalUnits,
    int? completedUnits,
    String? currentDay,
    bool clearCurrentDay = false,
    int? currentChunkIndex,
    int? collectedCount,
    String? lastError,
    bool clearError = false,
    DateTime? updatedAt,
    DateTime? finishedAt,
    bool clearFinishedAt = false,
  }) => SyncBackfillTask(
    id: id,
    targetKind: targetKind,
    targetId: targetId,
    targetLabel: targetLabel,
    startDay: startDay,
    endDay: endDay,
    scheduleMode: scheduleMode,
    idleStartHour: idleStartHour,
    idleEndHour: idleEndHour,
    maxPagesPerDay: maxPagesPerDay,
    status: status ?? this.status,
    totalUnits: totalUnits ?? this.totalUnits,
    completedUnits: completedUnits ?? this.completedUnits,
    currentDay: clearCurrentDay ? null : (currentDay ?? this.currentDay),
    currentChunkIndex: currentChunkIndex ?? this.currentChunkIndex,
    collectedCount: collectedCount ?? this.collectedCount,
    lastError: clearError ? null : (lastError ?? this.lastError),
    createdAt: createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
    finishedAt: clearFinishedAt ? null : (finishedAt ?? this.finishedAt),
  );
}

/// Returns true when [hour] (0..23) falls inside `[startHour, endHour)`.
/// Supports wrap-around across midnight (e.g. `startHour: 23, endHour: 7`).
bool isHourWithinWindow(int hour, {required int startHour, required int endHour}) {
  if (startHour == endHour) return false;
  if (startHour < endHour) {
    return hour >= startHour && hour < endHour;
  }
  return hour >= startHour || hour < endHour;
}

final RegExp _dayStringPattern = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$');

/// Parses a strict `YYYY-MM-DD` day string into a local midnight [DateTime], or null when invalid.
DateTime? parseBackfillDay(String raw) {
  final match = _dayStringPattern.firstMatch(raw.trim());
  if (match == null) return null;
  final year = int.parse(match.group(1)!);
  final month = int.parse(match.group(2)!);
  final day = int.parse(match.group(3)!);
  final date = DateTime(year, month, day);
  if (date.year != year || date.month != month || date.day != day) return null;
  return date;
}

/// Returns an inclusive list of calendar days from [startDay] through [endDay] (newest-last ascending).
List<DateTime> enumerateBackfillDays(String startDay, String endDay) {
  final start = parseBackfillDay(startDay);
  final end = parseBackfillDay(endDay);
  if (start == null || end == null || end.isBefore(start)) return const [];
  final result = <DateTime>[];
  var cursor = start;
  while (!cursor.isAfter(end)) {
    result.add(cursor);
    cursor = shiftLocalDay(cursor, 1);
  }
  return result;
}

/// Strips a leading `@` and surrounding whitespace from a handle.
String normalizeBackfillHandle(String raw) {
  final trimmed = raw.trim();
  return trimmed.startsWith('@') ? trimmed.substring(1).trim() : trimmed;
}

/// Request payload for creating a new backfill task.
class SyncBackfillCreateRequest {
  final BackfillTargetKind targetKind;
  final String targetId;
  final String targetLabel;
  final String startDay;
  final String endDay;
  final BackfillScheduleMode scheduleMode;
  final int idleStartHour;
  final int idleEndHour;
  final int maxPagesPerDay;

  const SyncBackfillCreateRequest({
    required this.targetKind,
    this.targetId = '',
    this.targetLabel = '',
    required this.startDay,
    required this.endDay,
    this.scheduleMode = BackfillScheduleMode.idleGap,
    this.idleStartHour = SyncBackfillTask.defaultIdleStartHour,
    this.idleEndHour = SyncBackfillTask.defaultIdleEndHour,
    this.maxPagesPerDay = SyncBackfillTask.defaultMaxPagesPerDay,
  });

  Map<String, dynamic> toJson() => {
    'target_kind': targetKind.wireName,
    'target_id': targetId,
    'target_label': targetLabel,
    'start_day': startDay,
    'end_day': endDay,
    'schedule_mode': scheduleMode.wireName,
    'idle_start_hour': idleStartHour,
    'idle_end_hour': idleEndHour,
    'max_pages_per_day': maxPagesPerDay,
  };

  factory SyncBackfillCreateRequest.fromJson(Map<String, dynamic> json) {
    final kind = BackfillTargetKind.fromWire(json['target_kind']?.toString());
    if (kind == null) {
      throw const SyncBackfillValidationException('Invalid target_kind');
    }
    final startDay = (json['start_day'] ?? '').toString().trim();
    final endDay = (json['end_day'] ?? startDay).toString().trim();
    final rawTargetId = (json['target_id'] ?? '').toString().trim();
    final targetId = kind == BackfillTargetKind.user ? normalizeBackfillHandle(rawTargetId) : rawTargetId;
    final targetLabel = (json['target_label'] ?? '').toString().trim();
    final scheduleMode = BackfillScheduleMode.fromWire(json['schedule_mode']?.toString());
    final idleStartHour = (json['idle_start_hour'] as num?)?.toInt() ?? SyncBackfillTask.defaultIdleStartHour;
    final idleEndHour = (json['idle_end_hour'] as num?)?.toInt() ?? SyncBackfillTask.defaultIdleEndHour;
    final rawMaxPages = json['max_pages_per_day'];
    final int maxPagesPerDay;
    if (rawMaxPages == null) {
      maxPagesPerDay = SyncBackfillTask.defaultMaxPagesPerDay;
    } else if (rawMaxPages is num) {
      if (rawMaxPages < 0) {
        throw const SyncBackfillValidationException('max_pages_per_day must be >= 0 (0 means unlimited)');
      }
      maxPagesPerDay = SyncBackfillTask.normalizeMaxPagesPerDay(rawMaxPages.toInt());
    } else {
      final parsed = int.tryParse(rawMaxPages.toString().trim());
      if (parsed == null) {
        throw const SyncBackfillValidationException('Invalid max_pages_per_day (expected integer >= 0)');
      }
      if (parsed < 0) {
        throw const SyncBackfillValidationException('max_pages_per_day must be >= 0 (0 means unlimited)');
      }
      maxPagesPerDay = SyncBackfillTask.normalizeMaxPagesPerDay(parsed);
    }

    final req = SyncBackfillCreateRequest(
      targetKind: kind,
      targetId: targetId,
      targetLabel: targetLabel,
      startDay: startDay,
      endDay: endDay,
      scheduleMode: scheduleMode,
      idleStartHour: idleStartHour.clamp(0, 23),
      idleEndHour: idleEndHour.clamp(0, 23),
      maxPagesPerDay: maxPagesPerDay,
    );
    req.validate();
    return req;
  }

  void validate() {
    final start = parseBackfillDay(startDay);
    final end = parseBackfillDay(endDay);
    if (start == null) {
      throw const SyncBackfillValidationException('Invalid start_day (expected YYYY-MM-DD)');
    }
    if (end == null) {
      throw const SyncBackfillValidationException('Invalid end_day (expected YYYY-MM-DD)');
    }
    if (end.isBefore(start)) {
      throw const SyncBackfillValidationException('end_day must not be before start_day');
    }
    if (targetKind != BackfillTargetKind.allGroups && targetId.trim().isEmpty) {
      throw SyncBackfillValidationException('target_id is required for ${targetKind.wireName}');
    }
    if (scheduleMode == BackfillScheduleMode.idleWindow && idleStartHour == idleEndHour) {
      throw const SyncBackfillValidationException('idle_start_hour and idle_end_hour must differ');
    }
    if (maxPagesPerDay < 0) {
      throw const SyncBackfillValidationException('max_pages_per_day must be >= 0 (0 means unlimited)');
    }
  }
}

/// Paginated offline results returned for standalone user/list backfill tasks.
class SyncBackfillResultsPage {
  final String taskId;
  final int total;
  final int limit;
  final int offset;
  final List<SyncArchiveEntry> items;

  const SyncBackfillResultsPage({
    required this.taskId,
    required this.total,
    required this.limit,
    required this.offset,
    required this.items,
  });

  bool get hasMore => offset + items.length < total;

  Map<String, dynamic> toJson() => {
    'task_id': taskId,
    'total': total,
    'limit': limit,
    'offset': offset,
    'items': items.map((item) => item.toJson()).toList(),
  };

  factory SyncBackfillResultsPage.fromJson(Map<String, dynamic> json) {
    final rawItems = json['items'];
    final items = <SyncArchiveEntry>[];
    if (rawItems is List) {
      for (final raw in rawItems) {
        if (raw is Map) {
          final map = Map<String, dynamic>.from(raw);
          final chainRaw = map['chain'];
          final payloadJson = map['payload_json']?.toString() ?? (chainRaw is Map ? _encodeChain(chainRaw) : '{}');
          items.add(
            SyncArchiveEntry(
              seq: (map['seq'] as num?)?.toInt() ?? 0,
              chunkHash: map['chunk_hash']?.toString() ?? '',
              chainId: map['chain_id']?.toString() ?? '',
              newestPostId: map['newest_post_id']?.toString() ?? '',
              newestCreatedAt: (map['newest_created_at'] as num?)?.toInt(),
              payloadJson: payloadJson,
              collectedAt: (map['collected_at'] as num?)?.toInt() ?? 0,
              isBackfill: map['is_backfill'] == true || map['is_backfill'] == 1,
            ),
          );
        }
      }
    }
    return SyncBackfillResultsPage(
      taskId: json['task_id']?.toString() ?? '',
      total: (json['total'] as num?)?.toInt() ?? items.length,
      limit: (json['limit'] as num?)?.toInt() ?? 200,
      offset: (json['offset'] as num?)?.toInt() ?? 0,
      items: items,
    );
  }
}

String _encodeChain(Map raw) => jsonEncode(Map<String, dynamic>.from(raw));

/// Persistent SQLite store for `sync_backfill_task` records and checkpoint updates.
class SyncBackfillStore {
  static const _uuid = Uuid();

  final Future<Database> Function() _database;
  final DateTime Function() _now;

  SyncBackfillStore(this._database, {DateTime Function()? now}) : _now = now ?? DateTime.now;

  /// Creates and persists a new queued backfill task.
  Future<SyncBackfillTask> createTask(
    SyncBackfillCreateRequest request, {
    int? initialTotalUnits,
  }) async {
    request.validate();
    final now = _now();
    final dayCount = enumerateBackfillDays(request.startDay, request.endDay).length;
    final cleanTargetId = request.targetKind == BackfillTargetKind.user
        ? normalizeBackfillHandle(request.targetId)
        : (request.targetKind == BackfillTargetKind.allGroups ? '' : request.targetId.trim());
    final label = request.targetLabel.trim().isNotEmpty
        ? request.targetLabel.trim()
        : switch (request.targetKind) {
            BackfillTargetKind.allGroups => 'All groups',
            BackfillTargetKind.group => cleanTargetId,
            BackfillTargetKind.user => '@$cleanTargetId',
            BackfillTargetKind.list => 'List $cleanTargetId',
          };

    final task = SyncBackfillTask(
      id: _uuid.v4(),
      targetKind: request.targetKind,
      targetId: cleanTargetId,
      targetLabel: label,
      startDay: request.startDay.trim(),
      endDay: request.endDay.trim(),
      scheduleMode: request.scheduleMode,
      idleStartHour: request.idleStartHour.clamp(0, 23),
      idleEndHour: request.idleEndHour.clamp(0, 23),
      maxPagesPerDay: SyncBackfillTask.normalizeMaxPagesPerDay(request.maxPagesPerDay),
      status: BackfillTaskStatus.queued,
      totalUnits: initialTotalUnits ?? dayCount,
      completedUnits: 0,
      currentDay: request.startDay.trim(),
      currentChunkIndex: 0,
      collectedCount: 0,
      createdAt: now,
      updatedAt: now,
    );

    final database = await _database();
    await database.insert(tableSyncBackfillTask, task.toMap());
    return task;
  }

  Future<SyncBackfillTask?> getTask(String id) async {
    final rows = await (await _database()).query(
      tableSyncBackfillTask,
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    return rows.isEmpty ? null : SyncBackfillTask.fromMap(rows.single);
  }

  Future<List<SyncBackfillTask>> listTasks() async {
    final rows = await (await _database()).query(
      tableSyncBackfillTask,
      orderBy: 'created_at DESC, id DESC',
    );
    return rows.map(SyncBackfillTask.fromMap).toList();
  }

  Future<List<SyncBackfillTask>> listRunnableTasks() async {
    final rows = await (await _database()).query(
      tableSyncBackfillTask,
      where: 'status IN (?, ?)',
      whereArgs: [BackfillTaskStatus.queued.name, BackfillTaskStatus.running.name],
      orderBy: 'created_at ASC, id ASC',
    );
    return rows.map(SyncBackfillTask.fromMap).toList();
  }

  /// Resets any tasks left in `running` state after an abrupt process restart back to `queued`
  /// while keeping their persisted `(current_day, current_chunk_index, completed_units)` checkpoint intact.
  Future<int> resetInterruptedRunningTasks() async {
    final nowMs = _now().toUtc().millisecondsSinceEpoch;
    final database = await _database();
    return database.update(
      tableSyncBackfillTask,
      {'status': BackfillTaskStatus.queued.name, 'updated_at': nowMs},
      where: 'status = ?',
      whereArgs: [BackfillTaskStatus.running.name],
    );
  }

  /// Marks [id] as `running` if it is currently runnable. Returns the updated task or null if not runnable.
  Future<SyncBackfillTask?> markRunning(String id, {int? totalUnits}) async {
    final database = await _database();
    final nowMs = _now().toUtc().millisecondsSinceEpoch;
    return database.transaction((tx) async {
      final values = <String, Object?>{
        'status': BackfillTaskStatus.running.name,
        'updated_at': nowMs,
        'last_error': null,
        'total_units': ?totalUnits,
      };
      final updated = await tx.update(
        tableSyncBackfillTask,
        values,
        where: 'id = ? AND status IN (?, ?)',
        whereArgs: [id, BackfillTaskStatus.queued.name, BackfillTaskStatus.running.name],
      );
      if (updated == 0) return null;
      final rows = await tx.query(tableSyncBackfillTask, where: 'id = ?', whereArgs: [id], limit: 1);
      return rows.isEmpty ? null : SyncBackfillTask.fromMap(rows.single);
    });
  }

  /// Commits a unit checkpoint only if the task is still runnable (`queued` or `running`),
  /// ensuring concurrent pause/cancel actions are never overwritten.
  Future<SyncBackfillTask?> saveCheckpoint({
    required String id,
    required int totalUnits,
    required int completedUnits,
    required String? currentDay,
    required int currentChunkIndex,
    required int collectedCountDelta,
    BackfillTaskStatus? nextStatus,
    String? lastError,
    bool clearError = false,
  }) async {
    final database = await _database();
    final nowMs = _now().toUtc().millisecondsSinceEpoch;
    return database.transaction((tx) async {
      final rows = await tx.query(
        tableSyncBackfillTask,
        where: 'id = ?',
        whereArgs: [id],
        limit: 1,
      );
      if (rows.isEmpty) return null;
      final current = SyncBackfillTask.fromMap(rows.single);
      if (!current.status.isRunnable) return current;

      final targetStatus = nextStatus ?? current.status;
      final isCompleted = targetStatus == BackfillTaskStatus.completed;
      final values = <String, Object?>{
        'total_units': totalUnits,
        'completed_units': completedUnits,
        'current_day': currentDay,
        'current_chunk_index': currentChunkIndex,
        'collected_count': current.collectedCount + max(0, collectedCountDelta),
        'status': targetStatus.name,
        if (clearError || isCompleted) 'last_error': null else 'last_error': ?lastError,
        'updated_at': nowMs,
        if (targetStatus.isTerminal) 'finished_at': nowMs,
      };
      await tx.update(
        tableSyncBackfillTask,
        values,
        where: 'id = ?',
        whereArgs: [id],
      );
      final updatedRows = await tx.query(tableSyncBackfillTask, where: 'id = ?', whereArgs: [id], limit: 1);
      return updatedRows.isEmpty ? null : SyncBackfillTask.fromMap(updatedRows.single);
    });
  }

  /// Transitions a runnable task to `failed` with [error] (never overwrites pause/cancel).
  Future<SyncBackfillTask?> markFailed(String id, String error) async {
    final database = await _database();
    final nowMs = _now().toUtc().millisecondsSinceEpoch;
    return database.transaction((tx) async {
      final updated = await tx.update(
        tableSyncBackfillTask,
        {
          'status': BackfillTaskStatus.failed.name,
          'last_error': error,
          'updated_at': nowMs,
          'finished_at': nowMs,
        },
        where: 'id = ? AND status IN (?, ?)',
        whereArgs: [id, BackfillTaskStatus.queued.name, BackfillTaskStatus.running.name],
      );
      if (updated == 0) return null;
      final rows = await tx.query(tableSyncBackfillTask, where: 'id = ?', whereArgs: [id], limit: 1);
      return rows.isEmpty ? null : SyncBackfillTask.fromMap(rows.single);
    });
  }

  /// Records a transient error on a runnable task and optionally transitions it to `paused` or `queued`.
  Future<SyncBackfillTask?> recordError(
    String id,
    String error, {
    BackfillTaskStatus nextStatus = BackfillTaskStatus.queued,
  }) async {
    final database = await _database();
    final nowMs = _now().toUtc().millisecondsSinceEpoch;
    return database.transaction((tx) async {
      await tx.update(
        tableSyncBackfillTask,
        {
          'status': nextStatus.name,
          'last_error': error,
          'updated_at': nowMs,
        },
        where: 'id = ? AND status IN (?, ?)',
        whereArgs: [id, BackfillTaskStatus.queued.name, BackfillTaskStatus.running.name],
      );
      final rows = await tx.query(tableSyncBackfillTask, where: 'id = ?', whereArgs: [id], limit: 1);
      return rows.isEmpty ? null : SyncBackfillTask.fromMap(rows.single);
    });
  }

  /// Pauses a `queued` or `running` task. Returns null if the task does not exist.
  Future<SyncBackfillTask?> pauseTask(String id) async {
    final database = await _database();
    final nowMs = _now().toUtc().millisecondsSinceEpoch;
    return database.transaction((tx) async {
      final rows = await tx.query(tableSyncBackfillTask, where: 'id = ?', whereArgs: [id], limit: 1);
      if (rows.isEmpty) return null;
      final current = SyncBackfillTask.fromMap(rows.single);
      if (!current.status.isRunnable) return current;
      await tx.update(
        tableSyncBackfillTask,
        {'status': BackfillTaskStatus.paused.name, 'updated_at': nowMs},
        where: 'id = ?',
        whereArgs: [id],
      );
      final updated = await tx.query(tableSyncBackfillTask, where: 'id = ?', whereArgs: [id], limit: 1);
      return SyncBackfillTask.fromMap(updated.single);
    });
  }

  /// Resumes a `paused` or `failed` task back to `queued`. Returns null if the task does not exist.
  Future<SyncBackfillTask?> resumeTask(String id) async {
    final database = await _database();
    final nowMs = _now().toUtc().millisecondsSinceEpoch;
    return database.transaction((tx) async {
      final rows = await tx.query(tableSyncBackfillTask, where: 'id = ?', whereArgs: [id], limit: 1);
      if (rows.isEmpty) return null;
      final current = SyncBackfillTask.fromMap(rows.single);
      if (current.status != BackfillTaskStatus.paused && current.status != BackfillTaskStatus.failed) {
        return current;
      }
      await tx.update(
        tableSyncBackfillTask,
        {
          'status': BackfillTaskStatus.queued.name,
          'last_error': null,
          'finished_at': null,
          'updated_at': nowMs,
        },
        where: 'id = ?',
        whereArgs: [id],
      );
      final updated = await tx.query(tableSyncBackfillTask, where: 'id = ?', whereArgs: [id], limit: 1);
      return SyncBackfillTask.fromMap(updated.single);
    });
  }

  /// Cancels any non-terminal task. Returns null if the task does not exist.
  Future<SyncBackfillTask?> cancelTask(String id) async {
    final database = await _database();
    final nowMs = _now().toUtc().millisecondsSinceEpoch;
    return database.transaction((tx) async {
      final rows = await tx.query(tableSyncBackfillTask, where: 'id = ?', whereArgs: [id], limit: 1);
      if (rows.isEmpty) return null;
      final current = SyncBackfillTask.fromMap(rows.single);
      if (current.status.isTerminal) return current;
      await tx.update(
        tableSyncBackfillTask,
        {
          'status': BackfillTaskStatus.cancelled.name,
          'updated_at': nowMs,
          'finished_at': nowMs,
        },
        where: 'id = ?',
        whereArgs: [id],
      );
      final updated = await tx.query(tableSyncBackfillTask, where: 'id = ?', whereArgs: [id], limit: 1);
      return SyncBackfillTask.fromMap(updated.single);
    });
  }

  /// Deletes the task row and, for standalone `user`/`list` tasks, removes all synthetic
  /// `backfill:task:<id>` archive rows. Real group chunk archive rows are preserved.
  Future<bool> deleteTask(String id) async {
    final database = await _database();
    return database.transaction((tx) async {
      final rows = await tx.query(tableSyncBackfillTask, where: 'id = ?', whereArgs: [id], limit: 1);
      if (rows.isEmpty) return false;
      final task = SyncBackfillTask.fromMap(rows.single);
      if (task.isSyntheticTarget) {
        await tx.delete(
          tableSyncPostArchive,
          where: 'chunk_hash = ?',
          whereArgs: [backfillTaskChunkHash(id)],
        );
      }
      await tx.delete(tableSyncBackfillTask, where: 'id = ?', whereArgs: [id]);
      return true;
    });
  }
}
