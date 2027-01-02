import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:quax/client/client.dart';
import 'package:quax/database/entities.dart';
import 'package:quax/database/repository.dart';
import 'package:quax/generated/l10n.dart';
import 'package:quax/group/group_model.dart';
import 'package:quax/settings/_settings_block.dart';
import 'package:quax/sync/sync_backfill_store.dart';
import 'package:quax/sync/sync_controller.dart';
import 'package:quax/tweet/conversation.dart';
import 'package:quax/tweet/date_filter.dart';
import 'package:quax/tweet/date_filter_widgets.dart';
import 'package:quax/tweet/media_filter.dart';
import 'package:quax/tweet/tweet_card_style.dart';
import 'package:quax/tweet/tweet_context_scope.dart';
import 'package:quax/tweet/tweet_skeleton.dart';
import 'package:quax/ui/app_theme.dart';
import 'package:quax/ui/errors.dart';

/// Optional route arguments pre-populating the create-task dialog (e.g. from a group's date sheet).
class SyncBackfillArguments {
  final BackfillTargetKind? initialTargetKind;
  final String? initialTargetId;
  final String? initialTargetLabel;
  final DateTime? initialDay;
  final bool openCreateDialog;

  const SyncBackfillArguments({
    this.initialTargetKind,
    this.initialTargetId,
    this.initialTargetLabel,
    this.initialDay,
    this.openCreateDialog = false,
  });
}

/// Dual-device management screen for date / date-range backfill tasks.
///
/// Tasks always execute strictly on the collector server device; primary client devices
/// create, monitor, pause, resume, cancel, delete, and browse synthetic results over `/v1/backfill/*`.
class SyncBackfillScreen extends StatefulWidget {
  final SyncBackfillArguments? arguments;
  final Future<List<SubscriptionGroupGet>> Function()? loadGroups;
  final Future<List<ListSubscription>> Function()? loadLists;

  const SyncBackfillScreen({
    super.key,
    this.arguments,
    this.loadGroups,
    this.loadLists,
  });

  @override
  State<SyncBackfillScreen> createState() => _SyncBackfillScreenState();
}

class _SyncBackfillScreenState extends State<SyncBackfillScreen> {
  List<SyncBackfillTask> _tasks = const [];
  bool _loading = true;
  Object? _error;
  bool _didOpenInitialDialog = false;
  SyncBackfillArguments? _resolvedArgs;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_resolvedArgs == null) {
      final routeArgs = ModalRoute.of(context)?.settings.arguments;
      _resolvedArgs = widget.arguments ?? (routeArgs is SyncBackfillArguments ? routeArgs : const SyncBackfillArguments());
      unawaited(_reload());
      if (_resolvedArgs!.openCreateDialog && !_didOpenInitialDialog) {
        _didOpenInitialDialog = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) unawaited(_openCreateDialog());
        });
      }
    }
  }

  Future<void> _reload() async {
    final sync = context.read<SyncController>();
    setState(() {
      _loading = _tasks.isEmpty;
      _error = null;
    });
    try {
      final tasks = await sync.listBackfillTasks();
      if (!mounted) return;
      setState(() {
        _tasks = tasks;
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = error;
        _loading = false;
      });
    }
  }

  Future<List<SubscriptionGroupGet>> _loadGroups() async {
    final custom = widget.loadGroups;
    if (custom != null) return custom();
    try {
      return await readSubscriptionGroups(await Repository.readOnly());
    } catch (_) {
      return const [];
    }
  }

  Future<List<ListSubscription>> _loadLists() async {
    final custom = widget.loadLists;
    if (custom != null) return custom();
    try {
      final rows = await (await Repository.readOnly()).query(tableListSubscription, orderBy: 'name ASC');
      return rows.map(ListSubscription.fromMap).toList();
    } catch (_) {
      return const [];
    }
  }

  void _snack(String message) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.hideCurrentSnackBar();
    messenger?.showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _openCreateDialog() async {
    final sync = context.read<SyncController>();
    final l10n = L10n.of(context);
    final groups = await _loadGroups();
    final lists = await _loadLists();
    if (!mounted) return;

    final request = await showDialog<SyncBackfillCreateRequest>(
      context: context,
      builder: (context) => _CreateBackfillDialog(
        groups: groups,
        lists: lists,
        arguments: _resolvedArgs ?? const SyncBackfillArguments(),
      ),
    );
    if (request == null || !mounted) return;
    try {
      await sync.createBackfillTask(request);
      _snack(l10n.sync_backfill_task_created);
      await _reload();
    } catch (error) {
      _snack(l10n.sync_failed_with_error(error.toString()));
    }
  }

  Future<void> _runAction(Future<void> Function() action) async {
    final l10n = L10n.of(context);
    try {
      await action();
      await _reload();
    } catch (error) {
      _snack(l10n.sync_failed_with_error(error.toString()));
    }
  }

  Future<void> _confirmDelete(SyncBackfillTask task) async {
    final l10n = L10n.of(context);
    final sync = context.read<SyncController>();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.sync_backfill_delete_confirm_title),
        content: Text(l10n.sync_backfill_delete_confirm_body),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: Text(l10n.cancel)),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(l10n.sync_backfill_delete)),
        ],
      ),
    );
    if (confirmed == true && mounted) {
      await _runAction(() => sync.deleteBackfillTask(task.id));
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final sync = context.read<SyncController>();
    final background = Theme.of(context).colorScheme.cardsPage;

    return Scaffold(
      backgroundColor: background,
      appBar: AppBar(
        backgroundColor: background,
        title: Text(l10n.sync_backfill_title),
        actions: [
          IconButton(
            tooltip: l10n.refresh,
            icon: const Icon(Icons.refresh_rounded),
            onPressed: _reload,
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _openCreateDialog,
        icon: const Icon(Icons.add_rounded),
        label: Text(l10n.sync_backfill_new_task),
      ),
      body: RefreshIndicator(
        onRefresh: _reload,
        child: _buildBody(context, sync),
      ),
    );
  }

  Widget _buildBody(BuildContext context, SyncController sync) {
    final l10n = L10n.of(context);
    final colors = Theme.of(context).colorScheme;
    final bottomPadding = MediaQuery.paddingOf(context).bottom + 96;

    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }

    if (_error != null && _tasks.isEmpty) {
      return ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: EdgeInsets.fromLTRB(16, 16, 16, bottomPadding),
        children: [
          ErrorCard(
            error: _error!,
            stackTrace: null,
            prefix: (l10n) => l10n.sync_backfill_title,
            onRetry: _reload,
          ),
        ],
      );
    }

    return ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: EdgeInsets.fromLTRB(0, 8, 0, bottomPadding),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          child: Card(
            margin: EdgeInsets.zero,
            color: colors.surfaceContainerLow,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              child: Row(
                children: [
                  Icon(Icons.shield_outlined, size: 18, color: colors.primary),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      l10n.sync_backfill_server_only_hint,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        if (_tasks.isEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 48, 24, 24),
            child: Column(
              children: [
                Icon(Icons.history_rounded, size: 52, color: colors.primary.withValues(alpha: 0.7)),
                const SizedBox(height: 12),
                Text(
                  l10n.sync_backfill_empty_title,
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 6),
                Text(
                  l10n.sync_backfill_empty_desc,
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
                ),
                const SizedBox(height: 16),
                FilledButton.tonalIcon(
                  onPressed: _openCreateDialog,
                  icon: const Icon(Icons.add_rounded),
                  label: Text(l10n.sync_backfill_new_task),
                ),
              ],
            ),
          )
        else
          for (final task in _tasks)
            SettingsBlock(
              children: [
                _BackfillTaskCard(
                  task: task,
                  onPause: task.status.isRunnable ? () => _runAction(() => sync.pauseBackfillTask(task.id)) : null,
                  onResume: (task.status == BackfillTaskStatus.paused || task.status == BackfillTaskStatus.failed)
                      ? () => _runAction(() => sync.resumeBackfillTask(task.id))
                      : null,
                  onCancel: !task.status.isTerminal ? () => _runAction(() => sync.cancelBackfillTask(task.id)) : null,
                  onDelete: () => _confirmDelete(task),
                  onViewResults: task.isSyntheticTarget
                      ? () => Navigator.push(
                          context,
                          MaterialPageRoute(builder: (context) => SyncBackfillResultsScreen(task: task)),
                        )
                      : null,
                ),
              ],
            ),
      ],
    );
  }
}

class _BackfillTaskCard extends StatelessWidget {
  final SyncBackfillTask task;
  final VoidCallback? onPause;
  final VoidCallback? onResume;
  final VoidCallback? onCancel;
  final VoidCallback onDelete;
  final VoidCallback? onViewResults;

  const _BackfillTaskCard({
    required this.task,
    this.onPause,
    this.onResume,
    this.onCancel,
    required this.onDelete,
    this.onViewResults,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final colors = Theme.of(context).colorScheme;
    final dateRangeText = task.startDay == task.endDay ? task.startDay : '${task.startDay} → ${task.endDay}';
    final statusStyle = _statusBadgeStyle(colors, l10n, task.status);
    final targetIcon = switch (task.targetKind) {
      BackfillTargetKind.allGroups => Icons.dynamic_feed_rounded,
      BackfillTargetKind.group => Icons.folder_outlined,
      BackfillTargetKind.user => Icons.person_outline_rounded,
      BackfillTargetKind.list => Icons.list_alt_rounded,
    };
    final targetKindLabel = switch (task.targetKind) {
      BackfillTargetKind.allGroups => l10n.sync_backfill_target_all_groups,
      BackfillTargetKind.group => l10n.sync_backfill_target_group,
      BackfillTargetKind.user => l10n.sync_backfill_target_user,
      BackfillTargetKind.list => l10n.sync_backfill_target_list,
    };
    final modeLabel = switch (task.scheduleMode) {
      BackfillScheduleMode.idleGap => l10n.sync_backfill_mode_idle_gap,
      BackfillScheduleMode.idleWindow => l10n.sync_backfill_window_badge(
        '${task.idleStartHour.toString().padLeft(2, '0')}:00',
        '${task.idleEndHour.toString().padLeft(2, '0')}:00',
      ),
      BackfillScheduleMode.immediate => l10n.sync_backfill_mode_immediate,
    };

    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(targetIcon, size: 20, color: colors.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  task.targetLabel.isEmpty ? targetKindLabel : task.targetLabel,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(
                  color: statusStyle.background,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  statusStyle.label,
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: statusStyle.foreground,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              _InfoChip(icon: Icons.label_outline, label: targetKindLabel),
              _InfoChip(icon: Icons.date_range_rounded, label: dateRangeText),
              _InfoChip(icon: Icons.schedule_rounded, label: modeLabel),
              _InfoChip(
                icon: task.isUnlimitedPagesPerDay ? Icons.all_inclusive_rounded : Icons.layers_outlined,
                label: task.isUnlimitedPagesPerDay
                    ? l10n.sync_backfill_pages_unlimited
                    : l10n.sync_backfill_pages_short(task.maxPagesPerDay),
              ),
            ],
          ),
          const SizedBox(height: 12),
          ClipRRect(
            borderRadius: BorderRadius.circular(999),
            child: LinearProgressIndicator(
              value: task.progress,
              minHeight: 6,
              backgroundColor: colors.surfaceContainerHighest,
            ),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 12,
            runSpacing: 4,
            children: [
              Text(
                l10n.sync_backfill_progress_units(task.completedUnits, task.totalUnits),
                style: Theme.of(context).textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
              ),
              if (task.currentDay != null && task.currentDay!.isNotEmpty)
                Text(
                  l10n.sync_backfill_current_day(task.currentDay!),
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
                ),
              Text(
                l10n.sync_backfill_collected_count(task.collectedCount),
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: colors.primary,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          if (task.lastError != null && task.lastError!.isNotEmpty) ...[
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: colors.errorContainer,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(
                l10n.sync_backfill_error_banner(task.lastError!),
                style: Theme.of(context).textTheme.bodySmall?.copyWith(color: colors.onErrorContainer),
              ),
            ),
          ],
          if (!task.isSyntheticTarget) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                Icon(Icons.merge_type_rounded, size: 15, color: colors.onSurfaceVariant),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    l10n.sync_backfill_group_merged_hint,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
                  ),
                ),
              ],
            ),
          ],
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (onViewResults != null)
                FilledButton.tonalIcon(
                  onPressed: onViewResults,
                  icon: const Icon(Icons.visibility_outlined, size: 18),
                  label: Text(l10n.sync_backfill_view_results),
                ),
              if (onPause != null)
                OutlinedButton.icon(
                  onPressed: onPause,
                  icon: const Icon(Icons.pause_rounded, size: 18),
                  label: Text(l10n.sync_backfill_pause),
                ),
              if (onResume != null)
                FilledButton.tonalIcon(
                  onPressed: onResume,
                  icon: const Icon(Icons.play_arrow_rounded, size: 18),
                  label: Text(l10n.sync_backfill_resume),
                ),
              if (onCancel != null)
                OutlinedButton.icon(
                  onPressed: onCancel,
                  icon: const Icon(Icons.cancel_outlined, size: 18),
                  label: Text(l10n.sync_backfill_cancel),
                ),
              TextButton.icon(
                onPressed: onDelete,
                icon: Icon(Icons.delete_outline_rounded, size: 18, color: colors.error),
                label: Text(l10n.sync_backfill_delete, style: TextStyle(color: colors.error)),
              ),
            ],
          ),
        ],
      ),
    );
  }

  ({String label, Color background, Color foreground}) _statusBadgeStyle(
    ColorScheme colors,
    L10n l10n,
    BackfillTaskStatus status,
  ) => switch (status) {
    BackfillTaskStatus.queued => (
      label: l10n.sync_backfill_status_queued,
      background: colors.secondaryContainer,
      foreground: colors.onSecondaryContainer,
    ),
    BackfillTaskStatus.running => (
      label: l10n.sync_backfill_status_running,
      background: colors.primaryContainer,
      foreground: colors.onPrimaryContainer,
    ),
    BackfillTaskStatus.paused => (
      label: l10n.sync_backfill_status_paused,
      background: colors.tertiaryContainer,
      foreground: colors.onTertiaryContainer,
    ),
    BackfillTaskStatus.completed => (
      label: l10n.sync_backfill_status_completed,
      background: colors.primaryContainer.withValues(alpha: 0.7),
      foreground: colors.onPrimaryContainer,
    ),
    BackfillTaskStatus.failed => (
      label: l10n.sync_backfill_status_failed,
      background: colors.errorContainer,
      foreground: colors.onErrorContainer,
    ),
    BackfillTaskStatus.cancelled => (
      label: l10n.sync_backfill_status_cancelled,
      background: colors.surfaceContainerHighest,
      foreground: colors.onSurfaceVariant,
    ),
  };
}

class _InfoChip extends StatelessWidget {
  final IconData icon;
  final String label;

  const _InfoChip({required this.icon, required this.label});

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: colors.surfaceContainerHighest.withValues(alpha: 0.7),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: colors.onSurfaceVariant),
          const SizedBox(width: 4),
          Text(
            label,
            style: Theme.of(context).textTheme.labelSmall?.copyWith(color: colors.onSurfaceVariant),
          ),
        ],
      ),
    );
  }
}

class _CreateBackfillDialog extends StatefulWidget {
  final List<SubscriptionGroupGet> groups;
  final List<ListSubscription> lists;
  final SyncBackfillArguments arguments;

  const _CreateBackfillDialog({
    required this.groups,
    required this.lists,
    required this.arguments,
  });

  @override
  State<_CreateBackfillDialog> createState() => _CreateBackfillDialogState();
}

class _CreateBackfillDialogState extends State<_CreateBackfillDialog> {
  late BackfillTargetKind _kind;
  String? _selectedGroupId;
  final _userCtrl = TextEditingController();
  final _listCtrl = TextEditingController();
  late DateTime _startDay;
  late DateTime _endDay;
  BackfillScheduleMode _mode = BackfillScheduleMode.idleGap;
  int _idleStartHour = SyncBackfillTask.defaultIdleStartHour;
  int _idleEndHour = SyncBackfillTask.defaultIdleEndHour;
  int _maxPagesPerDay = SyncBackfillTask.defaultMaxPagesPerDay;
  bool _unlimitedPages = false;
  String? _validationError;

  @override
  void initState() {
    super.initState();
    final args = widget.arguments;
    final yesterday = shiftLocalDay(localDayOf(DateTime.now()), -1);
    final initial = args.initialDay == null ? yesterday : localDayOf(args.initialDay!);
    _startDay = initial;
    _endDay = initial;
    _kind = args.initialTargetKind ?? BackfillTargetKind.allGroups;
    if (args.initialTargetKind == BackfillTargetKind.group && args.initialTargetId != null) {
      _selectedGroupId = args.initialTargetId;
    } else if (widget.groups.isNotEmpty) {
      _selectedGroupId = widget.groups.first.id;
    }
    if (args.initialTargetKind == BackfillTargetKind.user && args.initialTargetId != null) {
      _userCtrl.text = args.initialTargetId!;
    }
    if (args.initialTargetKind == BackfillTargetKind.list && args.initialTargetId != null) {
      _listCtrl.text = args.initialTargetId!;
    }
  }

  @override
  void dispose() {
    _userCtrl.dispose();
    _listCtrl.dispose();
    super.dispose();
  }

  Future<void> _pickStartDay() async {
    final picked = await pickCalendarDate(context, initialDate: _startDay);
    if (picked == null || !mounted) return;
    setState(() {
      _startDay = picked;
      if (_endDay.isBefore(_startDay)) _endDay = _startDay;
    });
  }

  Future<void> _pickEndDay() async {
    final picked = await pickCalendarDate(context, initialDate: _endDay);
    if (picked == null || !mounted) return;
    setState(() {
      _endDay = picked.isBefore(_startDay) ? _startDay : picked;
    });
  }

  void _submit() {
    final l10n = L10n.of(context);
    String targetId = '';
    String targetLabel = '';
    switch (_kind) {
      case BackfillTargetKind.allGroups:
        targetLabel = l10n.sync_backfill_target_all_groups;
      case BackfillTargetKind.group:
        if (_selectedGroupId == null || _selectedGroupId!.isEmpty) {
          setState(() => _validationError = l10n.sync_backfill_target_required);
          return;
        }
        targetId = _selectedGroupId!;
        final matched = widget.groups.where((g) => g.id == targetId).firstOrNull;
        targetLabel = matched == null
            ? (widget.arguments.initialTargetLabel ?? targetId)
            : (matched.isMainFeed ? l10n.following : matched.name);
      case BackfillTargetKind.user:
        final handle = normalizeBackfillHandle(_userCtrl.text);
        if (handle.isEmpty) {
          setState(() => _validationError = l10n.sync_backfill_target_required);
          return;
        }
        targetId = handle;
        targetLabel = '@$handle';
      case BackfillTargetKind.list:
        final listId = _listCtrl.text.trim();
        if (listId.isEmpty) {
          setState(() => _validationError = l10n.sync_backfill_target_required);
          return;
        }
        targetId = listId;
        final matched = widget.lists.where((l) => l.id == listId).firstOrNull;
        targetLabel = matched?.name ?? 'List $listId';
    }

    if (_mode == BackfillScheduleMode.idleWindow && _idleStartHour == _idleEndHour) {
      setState(() => _validationError = l10n.sync_backfill_idle_window_same_error);
      return;
    }

    final req = SyncBackfillCreateRequest(
      targetKind: _kind,
      targetId: targetId,
      targetLabel: targetLabel,
      startDay: formatLocalDay(_startDay),
      endDay: formatLocalDay(_endDay),
      scheduleMode: _mode,
      idleStartHour: _idleStartHour,
      idleEndHour: _idleEndHour,
      maxPagesPerDay: _unlimitedPages ? SyncBackfillTask.unlimitedMaxPagesPerDay : _maxPagesPerDay,
    );
    Navigator.pop(context, req);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final colors = Theme.of(context).colorScheme;
    final groupItems = widget.groups;
    final validGroupValue = groupItems.any((g) => g.id == _selectedGroupId) ? _selectedGroupId : null;

    return AlertDialog(
      title: Text(l10n.sync_backfill_new_task),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              DropdownButtonFormField<BackfillTargetKind>(
                initialValue: _kind,
                isExpanded: true,
                decoration: InputDecoration(
                  labelText: l10n.sync_backfill_target_kind,
                  border: const OutlineInputBorder(),
                  isDense: true,
                ),
                items: [
                  DropdownMenuItem(
                    value: BackfillTargetKind.allGroups,
                    child: Text(l10n.sync_backfill_target_all_groups, maxLines: 1, overflow: TextOverflow.ellipsis),
                  ),
                  DropdownMenuItem(
                    value: BackfillTargetKind.group,
                    child: Text(l10n.sync_backfill_target_group, maxLines: 1, overflow: TextOverflow.ellipsis),
                  ),
                  DropdownMenuItem(
                    value: BackfillTargetKind.user,
                    child: Text(l10n.sync_backfill_target_user, maxLines: 1, overflow: TextOverflow.ellipsis),
                  ),
                  DropdownMenuItem(
                    value: BackfillTargetKind.list,
                    child: Text(l10n.sync_backfill_target_list, maxLines: 1, overflow: TextOverflow.ellipsis),
                  ),
                ],
                onChanged: (next) {
                  if (next != null) {
                    setState(() {
                      _kind = next;
                      _validationError = null;
                    });
                  }
                },
              ),
              if (_kind == BackfillTargetKind.group) ...[
                const SizedBox(height: 12),
                if (groupItems.isEmpty)
                  Text(
                    l10n.sync_backfill_no_groups,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(color: colors.error),
                  )
                else
                  DropdownButtonFormField<String>(
                    initialValue: validGroupValue ?? groupItems.first.id,
                    isExpanded: true,
                    decoration: InputDecoration(
                      labelText: l10n.sync_backfill_target_group,
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                    items: [
                      for (final g in groupItems)
                        DropdownMenuItem(
                          value: g.id,
                          child: Text(
                            g.isMainFeed ? l10n.following : g.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: (value) => setState(() => _selectedGroupId = value),
                  ),
              ],
              if (_kind == BackfillTargetKind.user) ...[
                const SizedBox(height: 12),
                TextField(
                  controller: _userCtrl,
                  decoration: InputDecoration(
                    labelText: l10n.sync_backfill_user_label,
                    hintText: l10n.sync_backfill_user_hint,
                    prefixText: '@',
                    border: const OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
              ],
              if (_kind == BackfillTargetKind.list) ...[
                const SizedBox(height: 12),
                TextField(
                  controller: _listCtrl,
                  keyboardType: TextInputType.number,
                  decoration: InputDecoration(
                    labelText: l10n.sync_backfill_list_id_label,
                    hintText: l10n.sync_backfill_list_id_hint,
                    border: const OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                if (widget.lists.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final item in widget.lists)
                        ActionChip(
                          label: Text(item.name),
                          onPressed: () => setState(() => _listCtrl.text = item.id),
                        ),
                    ],
                  ),
                ],
              ],
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: _pickStartDay,
                      icon: const Icon(Icons.calendar_today_outlined, size: 16),
                      label: Text(
                        '${l10n.sync_backfill_start_day}\n${formatLocalDay(_startDay)}',
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.labelSmall,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: _pickEndDay,
                      icon: const Icon(Icons.event_outlined, size: 16),
                      label: Text(
                        '${l10n.sync_backfill_end_day}\n${formatLocalDay(_endDay)}',
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.labelSmall,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<BackfillScheduleMode>(
                initialValue: _mode,
                isExpanded: true,
                decoration: InputDecoration(
                  labelText: l10n.sync_backfill_mode_label,
                  border: const OutlineInputBorder(),
                  isDense: true,
                ),
                items: [
                  DropdownMenuItem(
                    value: BackfillScheduleMode.idleGap,
                    child: Text(l10n.sync_backfill_mode_idle_gap, maxLines: 1, overflow: TextOverflow.ellipsis),
                  ),
                  DropdownMenuItem(
                    value: BackfillScheduleMode.idleWindow,
                    child: Text(l10n.sync_backfill_mode_idle_window, maxLines: 1, overflow: TextOverflow.ellipsis),
                  ),
                  DropdownMenuItem(
                    value: BackfillScheduleMode.immediate,
                    child: Text(l10n.sync_backfill_mode_immediate, maxLines: 1, overflow: TextOverflow.ellipsis),
                  ),
                ],
                onChanged: (next) {
                  if (next != null) {
                    setState(() {
                      _mode = next;
                      _validationError = null;
                    });
                  }
                },
              ),
              const SizedBox(height: 6),
              Text(
                switch (_mode) {
                  BackfillScheduleMode.idleGap => l10n.sync_backfill_mode_idle_gap_desc,
                  BackfillScheduleMode.idleWindow => l10n.sync_backfill_mode_idle_window_desc,
                  BackfillScheduleMode.immediate => l10n.sync_backfill_mode_immediate_desc,
                },
                style: Theme.of(context).textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
              ),
              if (_mode == BackfillScheduleMode.idleWindow) ...[
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: DropdownButtonFormField<int>(
                        initialValue: _idleStartHour,
                        isExpanded: true,
                        decoration: InputDecoration(
                          labelText: l10n.sync_backfill_idle_start_hour,
                          border: const OutlineInputBorder(),
                          isDense: true,
                        ),
                        items: [
                          for (var h = 0; h < 24; h++)
                            DropdownMenuItem(value: h, child: Text('${h.toString().padLeft(2, '0')}:00')),
                        ],
                        onChanged: (v) {
                          if (v != null) setState(() => _idleStartHour = v);
                        },
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: DropdownButtonFormField<int>(
                        initialValue: _idleEndHour,
                        isExpanded: true,
                        decoration: InputDecoration(
                          labelText: l10n.sync_backfill_idle_end_hour,
                          border: const OutlineInputBorder(),
                          isDense: true,
                        ),
                        items: [
                          for (var h = 0; h < 24; h++)
                            DropdownMenuItem(value: h, child: Text('${h.toString().padLeft(2, '0')}:00')),
                        ],
                        onChanged: (v) {
                          if (v != null) setState(() => _idleEndHour = v);
                        },
                      ),
                    ),
                  ],
                ),
              ],
              const SizedBox(height: 12),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                title: Text(l10n.sync_backfill_unlimited_pages_label),
                subtitle: Text(
                  l10n.sync_backfill_unlimited_pages_hint,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
                ),
                value: _unlimitedPages,
                onChanged: (enabled) => setState(() => _unlimitedPages = enabled),
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<int>(
                initialValue: _maxPagesPerDay,
                isExpanded: true,
                decoration: InputDecoration(
                  labelText: l10n.sync_backfill_max_pages_day,
                  suffixText: l10n.sync_unit_pages,
                  border: const OutlineInputBorder(),
                  isDense: true,
                  enabled: !_unlimitedPages,
                ),
                items: [
                  for (var p = SyncBackfillTask.minAllowedPagesPerDay; p <= SyncBackfillTask.maxAllowedPagesPerDay; p++)
                    DropdownMenuItem(value: p, child: Text('$p')),
                ],
                onChanged: _unlimitedPages
                    ? null
                    : (v) {
                        if (v != null) setState(() => _maxPagesPerDay = v);
                      },
              ),
              if (_validationError != null) ...[
                const SizedBox(height: 10),
                Text(
                  _validationError!,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(color: colors.error),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(l10n.cancel)),
        FilledButton(onPressed: _submit, child: Text(l10n.sync_backfill_create_submit)),
      ],
    );
  }
}

/// Offline paginated viewer for standalone `user` and `list` backfill task results.
class SyncBackfillResultsScreen extends StatefulWidget {
  final SyncBackfillTask task;

  const SyncBackfillResultsScreen({super.key, required this.task});

  @override
  State<SyncBackfillResultsScreen> createState() => _SyncBackfillResultsScreenState();
}

class _SyncBackfillResultsScreenState extends State<SyncBackfillResultsScreen> {
  static const int _pageSize = 200;

  List<TweetChain> _rawChains = const [];
  int _total = 0;
  int _offset = 0;
  bool _loading = true;
  bool _loadingMore = false;
  Object? _error;
  bool _onlyMedia = false;
  bool _hideReposts = false;
  final Expando<Widget> _widgets = Expando();

  @override
  void initState() {
    super.initState();
    unawaited(_load(reset: true));
  }

  Future<void> _load({required bool reset}) async {
    final sync = context.read<SyncController>();
    final nextOffset = reset ? 0 : _offset;
    setState(() {
      if (reset) {
        _loading = true;
        _error = null;
      } else {
        _loadingMore = true;
      }
    });
    try {
      final page = await sync.loadBackfillResults(widget.task.id, limit: _pageSize, offset: nextOffset);
      if (!mounted) return;
      final decoded = [for (final item in page.items) item.toTweetChain()];
      setState(() {
        _rawChains = reset ? decoded : [..._rawChains, ...decoded];
        _total = page.total;
        _offset = nextOffset + page.items.length;
        _loading = false;
        _loadingMore = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = error;
        _loading = false;
        _loadingMore = false;
      });
    }
  }

  List<TweetChain> get _visibleChains {
    final filters = FeedFilterOptions(onlyMedia: _onlyMedia, hideReposts: _hideReposts);
    if (!filters.isActive) return _rawChains;
    return _rawChains.where((chain) => chainMatchesFeedFilters(chain, filters)).toList();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final label = widget.task.targetLabel.isEmpty ? widget.task.targetId : widget.task.targetLabel;
    final visible = _visibleChains;
    final hasMore = _offset < _total;

    return Scaffold(
      appBar: AppBar(
        title: Text(l10n.sync_backfill_results_title(label), maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            tooltip: l10n.refresh,
            icon: const Icon(Icons.refresh_rounded),
            onPressed: () => _load(reset: true),
          ),
        ],
      ),
      body: TweetContextScope(
        child: Column(
          children: [
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Row(
                children: [
                  FilterChip(
                    avatar: const Icon(Icons.photo_library_outlined, size: 16),
                    label: Text(l10n.images_only),
                    selected: _onlyMedia,
                    onSelected: (v) => setState(() => _onlyMedia = v),
                  ),
                  const SizedBox(width: 8),
                  FilterChip(
                    avatar: const Icon(Icons.repeat, size: 16),
                    label: Text(l10n.hide_reposts),
                    selected: _hideReposts,
                    onSelected: (v) => setState(() => _hideReposts = v),
                  ),
                ],
              ),
            ),
            Expanded(
              child: RefreshIndicator(
                onRefresh: () => _load(reset: true),
                child: _buildBody(context, visible, hasMore),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBody(BuildContext context, List<TweetChain> visible, bool hasMore) {
    final l10n = L10n.of(context);
    final bottomPadding = MediaQuery.paddingOf(context).bottom;

    if (_loading) return const TweetsSkeletonPage();
    if (_error != null && _rawChains.isEmpty) {
      return ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        children: [
          ErrorCard(
            error: _error!,
            stackTrace: null,
            prefix: (l10n) => l10n.unable_to_load_the_tweets,
            onRetry: () => _load(reset: true),
          ),
        ],
      );
    }
    if (visible.isEmpty) {
      return ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.all(24),
        children: [
          Text(
            l10n.sync_backfill_results_empty,
            textAlign: TextAlign.center,
            style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant),
          ),
        ],
      );
    }

    return ListView.builder(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: EdgeInsets.only(bottom: bottomPadding + 16),
      itemCount: visible.length + (hasMore ? 1 : 0),
      itemBuilder: (context, index) {
        if (index >= visible.length) {
          return Padding(
            padding: const EdgeInsets.all(16),
            child: Center(
              child: _loadingMore
                  ? const CircularProgressIndicator()
                  : FilledButton.tonal(
                      onPressed: () => _load(reset: false),
                      child: Text(l10n.sync_backfill_results_load_more),
                    ),
            ),
          );
        }
        final chain = visible[index];
        final widget = _widgets[chain] ??= TweetConversation(
          id: chain.id,
          tweets: chain.tweets,
          username: null,
          isPinned: chain.isPinned,
        );
        return Column(
          children: [widget, if (index < visible.length - 1) const TweetSeparator()],
        );
      },
    );
  }
}
