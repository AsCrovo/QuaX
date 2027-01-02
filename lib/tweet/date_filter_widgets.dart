import 'package:flutter_triple/flutter_triple.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:quax/generated/l10n.dart';
import 'package:quax/tweet/date_filter.dart';
import 'package:quax/ui/list_sheet.dart';
import 'package:quax/ui/pills.dart';

/// Safely reads an optional provider without throwing when absent (e.g. in isolated widget tests).
T? readOptionalProvider<T>(BuildContext context) {
  try {
    return context.read<T>();
  } on ProviderNotFoundException {
    return null;
  }
}

/// User action chosen from [showDateJumpSheet].
enum DatePickAction { jump, filterDay, openRemoteDay }

/// Result returned from [showDateJumpSheet].
class DatePickResult {
  final DateTime date;
  final DatePickAction action;

  const DatePickResult({required this.date, required this.action});
}

/// Human-friendly day label (`Today`, `Yesterday`, or compact `YYYY-MM-DD`).
String formatDayDisplayLabel(BuildContext context, DateTime day) {
  final l10n = L10n.of(context);
  final today = localDayOf(DateTime.now());
  final normalized = DateTime(day.year, day.month, day.day);
  if (normalized == today) return l10n.date_today;
  if (normalized == shiftLocalDay(today, -1)) return l10n.date_yesterday;
  return formatLocalDay(normalized);
}

/// Compact calendar picker honoring X's earliest tweet date (`2006-03-21`).
Future<DateTime?> pickCalendarDate(BuildContext context, {DateTime? initialDate}) async {
  final now = localDayOf(DateTime.now());
  final first = DateTime(2006, 3, 21);
  final last = shiftLocalDay(now, 1);
  final candidate = initialDate == null ? now : DateTime(initialDate.year, initialDate.month, initialDate.day);
  final clamped = candidate.isBefore(first)
      ? first
      : (candidate.isAfter(last) ? now : candidate);
  final picked = await showDatePicker(
    context: context,
    initialDate: clamped,
    firstDate: first,
    lastDate: last,
  );
  return picked == null ? null : DateTime(picked.year, picked.month, picked.day);
}

/// Opens a compact bottom sheet offering both instant "Jump to day" and "Only this day" modes,
/// quick chips for already-loaded dates, an optional Saved date basis toggle, and an optional
/// online arbitrary-date lookup entry.
Future<DatePickResult?> showDateJumpSheet(
  BuildContext context, {
  required List<DateTime> availableDays,
  DateTime? selectedDay,
  bool canOpenRemote = false,
  VoidCallback? onOpenBackfill,
  DatePickAction initialMode = DatePickAction.filterDay,
  SavedDateBasis? savedDateBasis,
  ValueChanged<SavedDateBasis>? onSavedDateBasisChanged,
}) {
  return showListSheet<DatePickResult>(context, (sheetContext) {
    return _DateJumpSheetBody(
      availableDays: availableDays,
      selectedDay: selectedDay,
      canOpenRemote: canOpenRemote,
      onOpenBackfill: onOpenBackfill,
      initialMode: initialMode,
      savedDateBasis: savedDateBasis,
      onSavedDateBasisChanged: onSavedDateBasisChanged,
    );
  });
}

class _DateJumpSheetBody extends StatefulWidget {
  final List<DateTime> availableDays;
  final DateTime? selectedDay;
  final bool canOpenRemote;
  final VoidCallback? onOpenBackfill;
  final DatePickAction initialMode;
  final SavedDateBasis? savedDateBasis;
  final ValueChanged<SavedDateBasis>? onSavedDateBasisChanged;

  const _DateJumpSheetBody({
    required this.availableDays,
    required this.selectedDay,
    required this.canOpenRemote,
    this.onOpenBackfill,
    required this.initialMode,
    this.savedDateBasis,
    this.onSavedDateBasisChanged,
  });

  @override
  State<_DateJumpSheetBody> createState() => _DateJumpSheetBodyState();
}

class _DateJumpSheetBodyState extends State<_DateJumpSheetBody> {
  late DatePickAction _mode =
      widget.initialMode == DatePickAction.openRemoteDay ? DatePickAction.filterDay : widget.initialMode;
  late SavedDateBasis? _basis = widget.savedDateBasis;

  Future<void> _pickAndClose(DatePickAction action) async {
    final picked = await pickCalendarDate(context, initialDate: widget.selectedDay);
    if (picked == null || !mounted) return;
    Navigator.pop(context, DatePickResult(date: picked, action: action));
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final colors = Theme.of(context).colorScheme;
    final quickDays = widget.availableDays.take(14).toList();
    final basis = _basis;

    return ListSheet(
      title: l10n.date_jump_and_filter,
      footer: widget.selectedDay != null
          ? ListTile(
              leading: const Icon(Icons.clear_all),
              title: Text(l10n.date_back_to_all),
              onTap: () => Navigator.pop(context, null),
            )
          : null,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
          child: SizedBox(
            width: double.infinity,
            child: SegmentedButton<DatePickAction>(
              segments: [
                ButtonSegment(
                  value: DatePickAction.jump,
                  icon: const Icon(Icons.vertical_align_center, size: 18),
                  label: Text(l10n.date_mode_jump, maxLines: 1, overflow: TextOverflow.ellipsis),
                ),
                ButtonSegment(
                  value: DatePickAction.filterDay,
                  icon: const Icon(Icons.filter_list, size: 18),
                  label: Text(l10n.date_mode_filter, maxLines: 1, overflow: TextOverflow.ellipsis),
                ),
              ],
              selected: {_mode},
              onSelectionChanged: (selection) => setState(() => _mode = selection.first),
            ),
          ),
        ),
        if (basis != null && widget.onSavedDateBasisChanged != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  l10n.date_saved_basis,
                  style: Theme.of(context).textTheme.labelMedium?.copyWith(color: colors.onSurfaceVariant),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  children: [
                    ChoiceChip(
                      label: Text(l10n.date_basis_saved),
                      selected: basis == SavedDateBasis.savedAt,
                      onSelected: (_) {
                        setState(() => _basis = SavedDateBasis.savedAt);
                        widget.onSavedDateBasisChanged?.call(SavedDateBasis.savedAt);
                      },
                    ),
                    ChoiceChip(
                      label: Text(l10n.date_basis_published),
                      selected: basis == SavedDateBasis.createdAt,
                      onSelected: (_) {
                        setState(() => _basis = SavedDateBasis.createdAt);
                        widget.onSavedDateBasisChanged?.call(SavedDateBasis.createdAt);
                      },
                    ),
                  ],
                ),
              ],
            ),
          ),
        ListTile(
          leading: const Icon(Icons.calendar_month_outlined),
          title: Text(l10n.date_pick_calendar),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => _pickAndClose(_mode),
        ),
        if (widget.canOpenRemote)
          ListTile(
            leading: Icon(Icons.travel_explore, color: colors.primary),
            title: Text(l10n.date_browse_online),
            subtitle: Text(l10n.date_browse_online_description),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => _pickAndClose(DatePickAction.openRemoteDay),
          ),
        if (widget.onOpenBackfill != null)
          ListTile(
            leading: Icon(Icons.history_rounded, color: colors.primary),
            title: Text(l10n.sync_backfill_title),
            subtitle: Text(l10n.sync_backfill_entry_subtitle),
            trailing: const Icon(Icons.chevron_right),
            onTap: () {
              final callback = widget.onOpenBackfill!;
              Navigator.pop(context, null);
              callback();
            },
          ),
        if (quickDays.isNotEmpty) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 6),
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              child: Text(
                l10n.date_recent_loaded,
                style: Theme.of(context).textTheme.labelMedium?.copyWith(color: colors.onSurfaceVariant),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                for (final day in quickDays)
                  ActionChip(
                    avatar: widget.selectedDay != null && isSameLocalDay(day, widget.selectedDay!)
                        ? Icon(Icons.check, size: 16, color: colors.primary)
                        : null,
                    label: Text(formatDayDisplayLabel(context, day)),
                    onPressed: () => Navigator.pop(context, DatePickResult(date: day, action: _mode)),
                  ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}

/// Applies the result of [showDateJumpSheet] to a local [DateFilterStore], [DateJumpController],
/// and optional remote day-browse callback, showing a friendly snackbar for fallback/missing matches.
Future<void> handleDatePickResult(
  BuildContext context,
  DatePickResult result, {
  required DateFilterStore dateStore,
  DateJumpController? jumpController,
  void Function(DateTime day)? onOpenRemoteDay,
  bool hasMore = false,
}) async {
  switch (result.action) {
    case DatePickAction.openRemoteDay:
      onOpenRemoteDay?.call(result.date);
      return;
    case DatePickAction.filterDay:
      dateStore.selectDay(result.date);
      return;
    case DatePickAction.jump:
      // Clear any active single-day filter first so the full timeline context is visible when jumping.
      if (dateStore.selectedDay != null) {
        dateStore.clear();
        await WidgetsBinding.instance.endOfFrame;
      }
      final match = await jumpController?.jumpToDate(result.date);
      if (!context.mounted) return;
      final l10n = L10n.of(context);
      final targetText = formatLocalDay(result.date);
      if (match == null) {
        final messenger = ScaffoldMessenger.maybeOf(context);
        messenger?.showSnackBar(
          SnackBar(
            content: Text(l10n.date_not_loaded_hint(targetText)),
            action: onOpenRemoteDay != null
                ? SnackBarAction(
                    label: l10n.date_browse_online,
                    onPressed: () => onOpenRemoteDay(result.date),
                  )
                : null,
          ),
        );
      } else if (!match.exact) {
        final matchedText = formatLocalDay(match.matchedDay);
        final messenger = ScaffoldMessenger.maybeOf(context);
        messenger?.showSnackBar(
          SnackBar(
            content: Text(l10n.date_jumped_to_nearest(targetText, matchedText)),
            action: onOpenRemoteDay != null
                ? SnackBarAction(
                    label: l10n.date_browse_online,
                    onPressed: () => onOpenRemoteDay(result.date),
                  )
                : null,
          ),
        );
      }
  }
}

/// Compact AppBar icon button highlighting when a local day filter is active.
class DateFilterIconButton extends StatelessWidget {
  final DateFilterStore store;
  final VoidCallback onPressed;

  const DateFilterIconButton({super.key, required this.store, required this.onPressed});

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final colors = Theme.of(context).colorScheme;
    return ScopedBuilder<DateFilterStore, DateFilterState>(
      store: store,
      onState: (context, dateState) {
        final isActive = dateState.isActive;
        final style = isActive
            ? discStyle(context).copyWith(
                backgroundColor: WidgetStatePropertyAll(colors.primary),
                foregroundColor: WidgetStatePropertyAll(colors.onPrimary),
              )
            : discStyle(context);
        return Tooltip(
          message: l10n.date_browse,
          child: IconButton(
            onPressed: onPressed,
            icon: Icon(
              isActive ? Icons.event : Icons.calendar_today_outlined,
              semanticLabel: l10n.date_browse,
            ),
            style: style,
          ),
        );
      },
    );
  }
}

/// Menu row shown inside filter sheets and feed settings sheets.
class DateBrowseTile extends StatelessWidget {
  final DateFilterStore store;
  final VoidCallback onTap;

  const DateBrowseTile({super.key, required this.store, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    return ScopedBuilder<DateFilterStore, DateFilterState>(
      store: store,
      onState: (_, dateState) {
        final selectedDay = dateState.day;
        return ListTile(
          leading: Icon(selectedDay != null ? Icons.event : Icons.calendar_today_outlined),
          title: Text(l10n.date_jump_and_filter),
          subtitle: selectedDay != null ? Text(l10n.date_active_subtitle(formatLocalDay(selectedDay))) : null,
          trailing: const Icon(Icons.chevron_right),
          onTap: onTap,
        );
      },
    );
  }
}

/// Compact single-row bar shown when viewing a specific local calendar day.
class ActiveDateFilterBar extends StatelessWidget {
  final DateTime selectedDay;
  final VoidCallback onPreviousDay;
  final VoidCallback onNextDay;
  final VoidCallback onPickDate;
  final VoidCallback? onClear;
  final VoidCallback? onOpenRemote;
  final bool disableNextDay;
  final Widget? trailingExtra;

  const ActiveDateFilterBar({
    super.key,
    required this.selectedDay,
    required this.onPreviousDay,
    required this.onNextDay,
    required this.onPickDate,
    this.onClear,
    this.onOpenRemote,
    this.disableNextDay = false,
    this.trailingExtra,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final colors = Theme.of(context).colorScheme;
    return Material(
      color: colors.surfaceContainerLow,
      child: Container(
        decoration: BoxDecoration(
          border: Border(bottom: BorderSide(color: colors.outlineVariant.withValues(alpha: 0.5))),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
        child: Row(
          children: [
            IconButton(
              icon: const Icon(Icons.chevron_left, size: 22),
              tooltip: l10n.date_previous_day,
              visualDensity: VisualDensity.compact,
              onPressed: onPreviousDay,
            ),
            Expanded(
              child: InkWell(
                onTap: onPickDate,
                borderRadius: BorderRadius.circular(16),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Icons.calendar_today, size: 14, color: colors.primary),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          formatLocalDay(selectedDay),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.labelLarge?.copyWith(
                            color: colors.onSurface,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            IconButton(
              icon: const Icon(Icons.chevron_right, size: 22),
              tooltip: l10n.date_next_day,
              visualDensity: VisualDensity.compact,
              onPressed: disableNextDay ? null : onNextDay,
            ),
            ?trailingExtra,
            if (onOpenRemote != null)
              IconButton(
                icon: Icon(Icons.travel_explore, size: 20, color: colors.primary),
                tooltip: l10n.date_browse_online,
                visualDensity: VisualDensity.compact,
                onPressed: onOpenRemote,
              ),
            if (onClear != null)
              IconButton(
                icon: const Icon(Icons.close, size: 20),
                tooltip: l10n.date_back_to_all,
                visualDensity: VisualDensity.compact,
                onPressed: onClear,
              ),
          ],
        ),
      ),
    );
  }
}

/// Friendly empty state shown when local view-by-day hides all currently loaded posts.
/// Offers adjacent loaded days, optional online lookup, optional manual load-more, and clear.
class EmptyDateNotice extends StatelessWidget {
  final DateTime selectedDay;
  final DateTime? previousAvailableDay;
  final DateTime? nextAvailableDay;
  final ValueChanged<DateTime>? onSelectDay;
  final VoidCallback? onOpenRemote;
  final VoidCallback? onLoadMore;
  final VoidCallback? onClear;
  final bool isOnlineSearch;

  const EmptyDateNotice({
    super.key,
    required this.selectedDay,
    this.previousAvailableDay,
    this.nextAvailableDay,
    this.onSelectDay,
    this.onOpenRemote,
    this.onLoadMore,
    this.onClear,
    this.isOnlineSearch = false,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final colors = Theme.of(context).colorScheme;
    final dateText = formatLocalDay(selectedDay);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.event_busy_outlined, size: 32, color: colors.onSurfaceVariant),
          const SizedBox(height: 8),
          Text(
            isOnlineSearch ? l10n.date_empty_online(dateText) : l10n.date_empty_loaded(dateText),
            textAlign: TextAlign.center,
            style: TextStyle(color: colors.onSurfaceVariant),
          ),
          if (isOnlineSearch) ...[
            const SizedBox(height: 4),
            Text(
              l10n.date_online_repost_hint,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
            ),
          ],
          const SizedBox(height: 12),
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 8,
            runSpacing: 8,
            children: [
              if (previousAvailableDay != null && onSelectDay != null)
                ActionChip(
                  avatar: const Icon(Icons.chevron_left, size: 18),
                  label: Text(formatLocalDay(previousAvailableDay!)),
                  onPressed: () => onSelectDay!(previousAvailableDay!),
                ),
              if (nextAvailableDay != null && onSelectDay != null)
                ActionChip(
                  avatar: const Icon(Icons.chevron_right, size: 18),
                  label: Text(formatLocalDay(nextAvailableDay!)),
                  onPressed: () => onSelectDay!(nextAvailableDay!),
                ),
            ],
          ),
          if (onOpenRemote != null || onLoadMore != null || onClear != null) ...[
            const SizedBox(height: 12),
            Wrap(
              alignment: WrapAlignment.center,
              spacing: 8,
              runSpacing: 8,
              children: [
                if (onOpenRemote != null)
                  FilledButton.icon(
                    onPressed: onOpenRemote,
                    icon: const Icon(Icons.travel_explore, size: 18),
                    label: Text(l10n.date_browse_online),
                  ),
                if (onLoadMore != null)
                  FilledButton.tonalIcon(
                    onPressed: onLoadMore,
                    icon: const Icon(Icons.expand_more, size: 18),
                    label: Text(l10n.load_more_older_posts),
                  ),
                if (onClear != null)
                  OutlinedButton(
                    onPressed: onClear,
                    child: Text(l10n.date_back_to_all),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

/// Lightweight inline day divider inserted between items from different local calendar days.
/// Rendered inside the item's column so `CustomScrollView.center` anchoring stays accurate.
class DaySeparatorHeader extends StatelessWidget {
  final DateTime day;

  const DaySeparatorHeader({super.key, required this.day});

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final label = formatDayDisplayLabel(context, day);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: Row(
        children: [
          Expanded(child: Divider(height: 1, color: colors.outlineVariant.withValues(alpha: 0.6))),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: Text(
              label,
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: colors.onSurfaceVariant,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          Expanded(child: Divider(height: 1, color: colors.outlineVariant.withValues(alpha: 0.6))),
        ],
      ),
    );
  }
}
