import 'dart:convert';

import 'package:pref/pref.dart';
import 'package:quax/constants.dart';
import 'package:quax/database/entities.dart';
import 'package:quax/database/repository.dart';
import 'package:quax/group/feed_chunks_changed.dart';
import 'package:quax/subscriptions/subscription_kind.dart';
import 'package:quax/tweet/media_filter.dart';
import 'package:sqflite/sqflite.dart';

/// Strict allowlist of non-sensitive configuration keys accepted by `/v1/config`.
const Set<String> allowedSyncConfigKeys = {
  'version',
  'subscriptions',
  'searchSubscriptions',
  'communitySubscriptions',
  'listSubscriptions',
  'subscriptionGroups',
  'subscriptionGroupMembers',
  'mutedRepostUsers',
};

/// Explicit denylist of sensitive keys rejected immediately if present anywhere in `/v1/config`.
const Set<String> forbiddenSyncConfigKeys = {
  'accounts',
  'encryptedAccounts',
  'authHeader',
  'auth_header',
  'cookie',
  'cookies',
  'ct0',
  'auth_token',
  'password',
  'settings',
};

/// Validation error thrown when an incoming `/v1/config` payload is malformed or contains forbidden secrets.
class SyncConfigValidationException implements Exception {
  final String message;

  const SyncConfigValidationException(this.message);

  @override
  String toString() => message;
}

/// Abstract backend for reading and writing non-sensitive syncable configuration.
abstract class SyncConfigBackend {
  Future<Map<String, dynamic>> readConfig();

  Future<void> writeConfig(Map<String, dynamic> payload);
}

/// Validates [payload] against the non-sensitive allowlist and explicit credential denylist.
void validateSyncConfigPayload(Map<String, dynamic> payload) {
  for (final key in payload.keys) {
    if (forbiddenSyncConfigKeys.contains(key)) {
      throw SyncConfigValidationException('Forbidden sensitive field: $key');
    }
    if (!allowedSyncConfigKeys.contains(key)) {
      throw SyncConfigValidationException('Unsupported config field: $key');
    }
  }
}

/// SQLite + [BasePrefService] implementation of [SyncConfigBackend].
///
/// Never reads, writes, or exposes X accounts, cookies, or `flutter_secure_storage`.
class SqliteSyncConfigBackend implements SyncConfigBackend {
  final Future<Database> Function() _database;
  final Future<String?> Function()? _readMutedRepostsRaw;
  final Future<void> Function(String raw)? _writeMutedRepostsRaw;

  SqliteSyncConfigBackend(
    this._database, {
    BasePrefService? prefs,
    Future<String?> Function()? readMutedRepostsRaw,
    Future<void> Function(String raw)? writeMutedRepostsRaw,
  }) : _readMutedRepostsRaw = readMutedRepostsRaw ??
           (prefs == null ? null : () async => prefs.get<String>(optionMutedRepostUsers)),
       _writeMutedRepostsRaw = writeMutedRepostsRaw ??
           (prefs == null ? null : (raw) async => prefs.set<String>(optionMutedRepostUsers, raw));

  @override
  Future<Map<String, dynamic>> readConfig() async {
    final database = await _database();
    final result = <String, dynamic>{'version': 1};
    for (final kind in SubscriptionKind.values) {
      result[kind.backupKey] = await database.query(kind.table);
    }
    result['subscriptionGroups'] = await database.query(
      tableSubscriptionGroup,
      columns: [
        'id',
        'name',
        'icon',
        'color',
        'created_at',
        'include_replies',
        'include_retweets',
        'include_group_members',
      ],
    );
    result['subscriptionGroupMembers'] = await database.query(tableSubscriptionGroupMember);
    final rawMuted = await _readMutedRepostsRaw?.call();
    result['mutedRepostUsers'] = _decodeMutedRepostUsers(rawMuted);
    return result;
  }

  @override
  Future<void> writeConfig(Map<String, dynamic> payload) async {
    validateSyncConfigPayload(payload);
    final database = await _database();

    await database.transaction((transaction) async {
      for (final kind in SubscriptionKind.values) {
        if (!payload.containsKey(kind.backupKey)) continue;
        final rawList = payload[kind.backupKey];
        if (rawList is! List) {
          throw SyncConfigValidationException('${kind.backupKey} must be a list');
        }
        await transaction.delete(kind.table);
        for (final item in rawList) {
          if (item is! Map) {
            throw SyncConfigValidationException('Each entry in ${kind.backupKey} must be an object');
          }
          final map = Map<String, Object?>.from(item);
          final entity = kind.fromRow(map);
          await transaction.insert(kind.table, entity.toMap(), conflictAlgorithm: ConflictAlgorithm.replace);
        }
      }

      if (payload.containsKey('subscriptionGroups')) {
        final rawGroups = payload['subscriptionGroups'];
        if (rawGroups is! List) {
          throw const SyncConfigValidationException('subscriptionGroups must be a list');
        }
        for (final item in rawGroups) {
          if (item is! Map) {
            throw const SyncConfigValidationException('Each entry in subscriptionGroups must be an object');
          }
          final map = Map<String, Object?>.from(item);
          final group = SubscriptionGroup.fromMap(map);
          final row = {
            ...group.toMap(),
            if (map.containsKey('include_group_members'))
              'include_group_members': map['include_group_members'] == 0 || map['include_group_members'] == false
                  ? 0
                  : 1,
          };
          final updated = await transaction.update(
            tableSubscriptionGroup,
            row,
            where: 'id = ?',
            whereArgs: [group.id],
          );
          if (updated == 0) {
            await transaction.insert(tableSubscriptionGroup, row, conflictAlgorithm: ConflictAlgorithm.replace);
          }
        }
      }

      if (payload.containsKey('subscriptionGroupMembers')) {
        final rawMembers = payload['subscriptionGroupMembers'];
        if (rawMembers is! List) {
          throw const SyncConfigValidationException('subscriptionGroupMembers must be a list');
        }
        await transaction.delete(tableSubscriptionGroupMember);
        for (final item in rawMembers) {
          if (item is! Map) {
            throw const SyncConfigValidationException('Each entry in subscriptionGroupMembers must be an object');
          }
          final member = SubscriptionGroupMember.fromMap(Map<String, Object?>.from(item));
          if (member.kind.isEmpty) {
            throw const SyncConfigValidationException('subscriptionGroupMembers entry missing kind');
          }
          await transaction.insert(
            tableSubscriptionGroupMember,
            member.toMap(),
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
      }
    });

    if (payload.containsKey('mutedRepostUsers') && _writeMutedRepostsRaw != null) {
      final rawMuted = payload['mutedRepostUsers'];
      if (rawMuted is! Map) {
        throw const SyncConfigValidationException('mutedRepostUsers must be an object');
      }
      final parsed = <String, MutedRepostUser>{};
      for (final entry in rawMuted.entries) {
        final user = MutedRepostUser.fromJson(entry.key, entry.value);
        if (user != null) parsed[user.storageKey] = user;
      }
      await _writeMutedRepostsRaw(jsonEncode(MutedReposts(parsed).toJson()));
    }

    FeedChunksChanged.emit();
  }

  Map<String, dynamic> _decodeMutedRepostUsers(String? raw) {
    if (raw == null || raw.isEmpty) return const {};
    try {
      final decoded = jsonDecode(raw);
      return decoded is Map<String, dynamic> ? decoded : const {};
    } catch (_) {
      return const {};
    }
  }
}
