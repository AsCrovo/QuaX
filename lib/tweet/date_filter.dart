import 'package:flutter_triple/flutter_triple.dart';
import 'package:quax/client/client.dart';
import 'package:quax/database/entities.dart';
import 'package:quax/group/feed_chunk.dart';
import 'package:quax/group/search_query.dart';
import 'package:quax/search/search_filters.dart';

/// Reserved characters for ` since:YYYY-MM-DD until:YYYY-MM-DD` (35 chars + 1 safety margin).
const int dateQueryOperatorsReservedLength = 36;

/// Effective query length budget when repacking feed chunks for single-day X Search queries.
const int maxQueryLengthForDaySearch = maxQueryLength - dateQueryOperatorsReservedLength;

/// Which timestamp determines the day bucket on the Saved / Liked screen.
enum SavedDateBasis { savedAt, createdAt }

/// Normalizes [dateTime] to its local calendar day at `00:00:00`.
DateTime localDayOf(DateTime dateTime) {
  final local = dateTime.toLocal();
  return DateTime(local.year, local.month, local.day);
}

/// Formats [day] as `YYYY-MM-DD` using its calendar components.
String formatLocalDay(DateTime day) => formatSearchDate(DateTime(day.year, day.month, day.day));

/// Returns true when [a] and [b] fall on the same local calendar day.
bool isSameLocalDay(DateTime a, DateTime b) {
  final la = a.toLocal();
  final lb = b.toLocal();
  return la.year == lb.year && la.month == lb.month && la.day == lb.day;
}

/// Adds [deltaDays] to a calendar day without drifting on DST transitions.
DateTime shiftLocalDay(DateTime day, int deltaDays) => DateTime(day.year, day.month, day.day + deltaDays);

/// Parses a SQLite `CURRENT_TIMESTAMP` (`yyyy-MM-dd HH:mm:ss`, UTC) or ISO-8601 string.
DateTime? parseStoredTimestamp(String? raw) {
  if (raw == null) return null;
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final parsed = DateTime.tryParse(trimmed);
  if (parsed != null) {
    // SQLite CURRENT_TIMESTAMP lacks a trailing Z/offset; treat naive SQLite strings as UTC.
    final hasZone = trimmed.endsWith('Z') ||
        trimmed.endsWith('z') ||
        RegExp(r'[+-]\d{2}:?\d{2}$').hasMatch(trimmed);
    if (hasZone) return parsed;
    return DateTime.utc(
      parsed.year,
      parsed.month,
      parsed.day,
      parsed.hour,
      parsed.minute,
      parsed.second,
      parsed.millisecond,
      parsed.microsecond,
    );
  }
  return sqliteDateFormat.tryParseUtc(trimmed);
}

/// Primary local calendar day for [chain], used for day separators and index ordering.
DateTime? chainPrimaryLocalDay(TweetChain chain) {
  final first = chain.tweets.firstOrNull?.createdAt;
  if (first != null) return localDayOf(first);
  for (final tweet in chain.tweets) {
    final created = tweet.createdAt;
    if (created != null) return localDayOf(created);
  }
  return null;
}

/// True when any tweet in [chain] was posted on [targetDay] in the device's local timezone.
bool chainMatchesLocalDay(TweetChain chain, DateTime targetDay) {
  final target = DateTime(targetDay.year, targetDay.month, targetDay.day);
  return chain.tweets.any((tweet) => tweet.createdAt != null && isSameLocalDay(tweet.createdAt!, target));
}

/// Filters [chains] to those matching [targetDay] in the local timezone.
List<TweetChain> filterChainsForLocalDay(Iterable<TweetChain> chains, DateTime targetDay) =>
    chains.where((chain) => chainMatchesLocalDay(chain, targetDay)).toList();

/// Extracts unique local calendar days present in [chains], sorted newest first.
List<DateTime> availableLocalDays(Iterable<TweetChain> chains) {
  final days = <DateTime>{};
  for (final chain in chains) {
    final day = chainPrimaryLocalDay(chain);
    if (day != null) days.add(day);
  }
  final sorted = days.toList()..sort((a, b) => b.compareTo(a));
  return sorted;
}

/// Extracts unique local calendar days from arbitrary timestamps, sorted newest first.
List<DateTime> availableLocalDaysFromDates(Iterable<DateTime?> dates) {
  final days = <DateTime>{};
  for (final date in dates) {
    if (date != null) days.add(localDayOf(date));
  }
  final sorted = days.toList()..sort((a, b) => b.compareTo(a));
  return sorted;
}

/// Finds the nearest older ([previous]) and nearest newer ([next]) local days around [targetDay]
/// given a list of days sorted newest first.
({DateTime? previous, DateTime? next}) adjacentLocalDays(List<DateTime> sortedNewestFirst, DateTime targetDay) {
  final target = DateTime(targetDay.year, targetDay.month, targetDay.day);
  DateTime? previous;
  DateTime? next;
  for (final day in sortedNewestFirst) {
    if (day.isBefore(target)) {
      previous ??= day;
      break;
    }
    if (day.isAfter(target)) {
      next = day;
    }
  }
  return (previous: previous, next: next);
}

/// Outcome of locating [targetDay] inside a newest-first list of items.
class DayJumpMatch {
  final int index;
  final DateTime matchedDay;
  final bool exact;

  const DayJumpMatch({required this.index, required this.matchedDay, required this.exact});
}

/// Finds the first index for [targetDay] in newest-first [chains], falling back to the closest available day.
DayJumpMatch? findFirstIndexForDay(List<TweetChain> chains, DateTime targetDay) {
  final days = [for (final chain in chains) chainPrimaryLocalDay(chain)];
  final exactIdx = chains.indexWhere((chain) => chainMatchesLocalDay(chain, targetDay));
  if (exactIdx >= 0) {
    return DayJumpMatch(
      index: exactIdx,
      matchedDay: DateTime(targetDay.year, targetDay.month, targetDay.day),
      exact: true,
    );
  }
  return findFirstIndexForDateList(days, targetDay);
}

/// Finds the first index matching [targetDay] in a newest-first list of nullable local days/timestamps.
DayJumpMatch? findFirstIndexForDateList(List<DateTime?> dates, DateTime targetDay) {
  if (dates.isEmpty) return null;
  final target = DateTime(targetDay.year, targetDay.month, targetDay.day);
  var exactIdx = -1;
  var bestIdx = -1;
  DateTime? bestDay;
  int? bestDiffDays;

  for (var i = 0; i < dates.length; i++) {
    final raw = dates[i];
    if (raw == null) continue;
    final day = localDayOf(raw);
    if (day == target) {
      exactIdx = i;
      break;
    }
    final diffDays = day.difference(target).inDays.abs();
    if (bestDiffDays == null || diffDays < bestDiffDays) {
      bestDiffDays = diffDays;
      bestIdx = i;
      bestDay = day;
    }
  }

  if (exactIdx >= 0) {
    return DayJumpMatch(index: exactIdx, matchedDay: target, exact: true);
  }
  if (bestIdx >= 0 && bestDay != null) {
    return DayJumpMatch(index: bestIdx, matchedDay: bestDay, exact: false);
  }
  return null;
}

/// Returns true when a day divider should be drawn immediately before item [index].
bool shouldShowDaySeparator(List<TweetChain> posts, int index) {
  if (index <= 0 || index >= posts.length) return false;
  final prev = chainPrimaryLocalDay(posts[index - 1]);
  final current = chainPrimaryLocalDay(posts[index]);
  if (prev == null || current == null) return false;
  return prev != current;
}

/// Returns true when a day divider should be drawn immediately before item [index] in a timestamp list.
bool shouldShowDaySeparatorForDates(List<DateTime?> dates, int index) {
  if (index <= 0 || index >= dates.length) return false;
  final rawPrev = dates[index - 1];
  final rawCurr = dates[index];
  if (rawPrev == null || rawCurr == null) return false;
  return localDayOf(rawPrev) != localDayOf(rawCurr);
}

/// X Search query date window (`since:(D-1)` .. `until:(D+1)`) covering all global timezones
/// and handling X GraphQL's inclusive UTC `until:` boundary safely.
({DateTime since, DateTime until, String sinceStr, String untilStr}) daySearchRange(DateTime localDay) {
  final target = DateTime(localDay.year, localDay.month, localDay.day);
  final since = DateTime(target.year, target.month, target.day - 1);
  final until = DateTime(target.year, target.month, target.day + 1);
  return (since: since, until: until, sinceStr: formatLocalDay(since), untilStr: formatLocalDay(until));
}

final RegExp _dateOperatorPattern = RegExp(r'(?:^|\s)(?:since|until):\S+', caseSensitive: false);

/// Strips existing `since:` / `until:` operators from a saved search expression so a single-day
/// lookup does not collide with embedded date bounds.
({String query, bool stripped}) stripDateOperators(String rawQuery) {
  var stripped = false;
  final cleaned = rawQuery
      .replaceAllMapped(_dateOperatorPattern, (_) {
        stripped = true;
        return '';
      })
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  return (query: cleaned, stripped: stripped);
}

/// Appends `since:(D-1) until:(D+1)` to [baseQuery].
String appendDayOperators(String baseQuery, DateTime localDay) {
  final range = daySearchRange(localDay);
  final trimmed = baseQuery.trim();
  final suffix = 'since:${range.sinceStr} until:${range.untilStr}';
  return trimmed.isEmpty ? suffix : '$trimmed $suffix';
}

/// Returns true when every non-pinned chain on [pageChains] is strictly older than
/// `targetLocalDay 00:00:00` in the local timezone, so subsequent `Latest` pages cannot match.
bool shouldStopDaySearchPaging(List<TweetChain> pageChains, DateTime targetLocalDay) {
  if (pageChains.isEmpty) return true;
  final startOfTargetDay = DateTime(targetLocalDay.year, targetLocalDay.month, targetLocalDay.day);
  var sawDatedNonPinned = false;
  for (final chain in pageChains) {
    if (chain.isPinned) continue;
    DateTime? latestInChain;
    for (final tweet in chain.tweets) {
      final created = tweet.createdAt?.toLocal();
      if (created != null && (latestInChain == null || created.isAfter(latestInChain))) {
        latestInChain = created;
      }
    }
    if (latestInChain == null) continue;
    sawDatedNonPinned = true;
    if (!latestInChain.isBefore(startOfTargetDay)) return false;
  }
  return sawDatedNonPinned;
}

/// Describes a source that supports temporary remote day browsing via X SearchTimeline.
sealed class DaySearchSource {
  final String title;

  const DaySearchSource({required this.title});

  /// Builds the packed search queries for [targetLocalDay], skipping non-searchable chunks
  /// such as communities and stripping conflicting date operators from saved searches.
  ({List<String> queries, int skippedCommunities, int strippedDateSubscriptions}) buildQueriesForDay(
    DateTime targetLocalDay,
  );
}

/// Temporary day-browse source derived from a group or Following feed's chunks.
class GroupDaySearchSource extends DaySearchSource {
  final List<FeedChunk> chunks;

  const GroupDaySearchSource({required super.title, required this.chunks});

  @override
  ({List<String> queries, int skippedCommunities, int strippedDateSubscriptions}) buildQueriesForDay(
    DateTime targetLocalDay,
  ) {
    final queries = <String>[];
    var skippedCommunities = 0;
    var strippedDateSubscriptions = 0;

    final sharedByFlags = <(bool, bool), List<SearchableSubscription>>{};
    final lists = <ListFeedChunk>[];

    for (final chunk in chunks) {
      switch (chunk) {
        case CommunityFeedChunk():
          skippedCommunities++;
        case ListFeedChunk():
          lists.add(chunk);
        case SharedSearchFeedChunk():
          final key = (chunk.includeReplies, chunk.includeRetweets);
          final target = sharedByFlags.putIfAbsent(key, () => []);
          for (final sub in chunk.subscriptions) {
            if (sub is SearchSubscription) {
              final cleaned = stripDateOperators(sub.id);
              if (cleaned.stripped) strippedDateSubscriptions++;
              if (cleaned.query.isNotEmpty) {
                target.add(SearchSubscription(id: cleaned.query, createdAt: sub.createdAt));
              }
            } else {
              target.add(sub);
            }
          }
      }
    }

    for (final entry in sharedByFlags.entries) {
      final (includeReplies, includeRetweets) = entry.key;
      final packed = packFeedChunks(
        entry.value,
        includeReplies: includeReplies,
        includeRetweets: includeRetweets,
        maxLength: maxQueryLengthForDaySearch,
      );
      for (final group in packed) {
        final base = buildFeedSearchQuery(group, includeReplies: includeReplies, includeRetweets: includeRetweets);
        queries.add(appendDayOperators(base, targetLocalDay));
      }
    }

    for (final listChunk in lists) {
      final base = buildListSearchQuery(
        listChunk.list.id,
        includeReplies: listChunk.includeReplies,
        includeRetweets: listChunk.includeRetweets,
      );
      queries.add(appendDayOperators(base, targetLocalDay));
    }

    return (
      queries: queries,
      skippedCommunities: skippedCommunities,
      strippedDateSubscriptions: strippedDateSubscriptions,
    );
  }
}

/// Temporary day-browse source for an X List using top-level `list:<id>` search syntax.
class ListDaySearchSource extends DaySearchSource {
  final String listId;
  final bool includeReplies;
  final bool includeRetweets;

  const ListDaySearchSource({
    required super.title,
    required this.listId,
    this.includeReplies = true,
    this.includeRetweets = true,
  });

  @override
  ({List<String> queries, int skippedCommunities, int strippedDateSubscriptions}) buildQueriesForDay(
    DateTime targetLocalDay,
  ) {
    final base = buildListSearchQuery(
      listId,
      includeReplies: includeReplies,
      includeRetweets: includeRetweets,
    );
    return (
      queries: [appendDayOperators(base, targetLocalDay)],
      skippedCommunities: 0,
      strippedDateSubscriptions: 0,
    );
  }
}

/// Temporary day-browse source for a user profile using `from:<screenName>` search syntax.
class ProfileDaySearchSource extends DaySearchSource {
  final String screenName;
  final bool includeReplies;
  final bool includeRetweets;

  const ProfileDaySearchSource({
    required super.title,
    required this.screenName,
    this.includeReplies = true,
    this.includeRetweets = true,
  });

  @override
  ({List<String> queries, int skippedCommunities, int strippedDateSubscriptions}) buildQueriesForDay(
    DateTime targetLocalDay,
  ) {
    final cleanHandle = screenName.startsWith('@') ? screenName.substring(1) : screenName;
    final parts = [
      'from:$cleanHandle',
      if (!includeReplies) '-filter:replies',
      includeRetweets ? 'include:nativeretweets' : '-filter:retweets',
    ];
    return (
      queries: [appendDayOperators(parts.join(' '), targetLocalDay)],
      skippedCommunities: 0,
      strippedDateSubscriptions: 0,
    );
  }
}

/// Immutable non-null wrapper for the selected local calendar day in [DateFilterStore].
/// Wrapped so `flutter_triple`'s `Store.update` always emits when clearing back to `null`.
class DateFilterState {
  final DateTime? day;

  const DateFilterState(this.day);

  static const DateFilterState none = DateFilterState(null);

  bool get isActive => day != null;

  @override
  bool operator ==(Object other) => identical(this, other) || other is DateFilterState && other.day == day;

  @override
  int get hashCode => day.hashCode;
}

/// In-memory-only store for the currently selected local calendar day filter.
/// Never persisted to [PrefService] so restarting the app always restores the full timeline.
class DateFilterStore extends Store<DateFilterState> {
  DateFilterStore([DateTime? initialDay])
    : super(initialDay == null ? DateFilterState.none : DateFilterState(localDayOf(initialDay)));

  DateTime? get selectedDay => state.day;

  void selectDay(DateTime day) {
    final next = DateFilterState(localDayOf(day));
    if (state == next) return;
    update(next);
  }

  void shiftDay(int deltaDays) {
    final current = state.day;
    if (current == null) return;
    update(DateFilterState(shiftLocalDay(current, deltaDays)));
  }

  void clear() {
    if (!state.isActive) return;
    update(DateFilterState.none);
  }
}

/// In-memory-only store choosing whether Saved/Liked date filtering uses save/like time or post publish time.
class SavedDateBasisStore extends Store<SavedDateBasis> {
  SavedDateBasisStore([super.initial = SavedDateBasis.savedAt]);

  void setBasis(SavedDateBasis next) {
    if (state == next) return;
    update(next);
  }

  void toggle() => setBasis(state == SavedDateBasis.savedAt ? SavedDateBasis.createdAt : SavedDateBasis.savedAt);
}

/// Result returned by a timeline when handling a jump-to-date request.
typedef DateJumpHandler = Future<DayJumpMatch?> Function(DateTime targetDay);

/// Bridges date-picker jump actions to the currently mounted tweet list's anchor scrolling.
class DateJumpController {
  DateJumpHandler? _handler;
  Future<void> Function()? _sheetOpener;

  void register(DateJumpHandler handler) {
    _handler = handler;
  }

  void unregister(DateJumpHandler handler) {
    if (_handler == handler) {
      _handler = null;
    }
  }

  void registerSheetOpener(Future<void> Function() opener) {
    _sheetOpener = opener;
  }

  void unregisterSheetOpener(Future<void> Function() opener) {
    if (_sheetOpener == opener) {
      _sheetOpener = null;
    }
  }

  Future<DayJumpMatch?> jumpToDate(DateTime targetDay) async => _handler?.call(localDayOf(targetDay));

  Future<void> openSheet() async => _sheetOpener?.call();
}
