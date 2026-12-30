import 'package:flutter_triple/flutter_triple.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:quax/generated/l10n.dart';
import 'package:quax/tweet/date_filter.dart';
import 'package:quax/tweet/date_filter_widgets.dart';
import 'package:quax/tweet/media_filter.dart';
import 'package:quax/ui/list_sheet.dart';
import 'package:quax/ui/pills.dart';

String filteredHiddenMessage(L10n l10n, FeedFilterOptions filters, int hiddenCount) {
  if (filters.onlyMedia && filters.hideReposts) {
    return l10n.feed_filters_hidden_count(hiddenCount);
  }
  if (filters.hideReposts) {
    return l10n.hide_reposts_hidden_count(hiddenCount);
  }
  return l10n.images_only_hidden_count(hiddenCount);
}

String filteredEmptyMessage(L10n l10n, FeedFilterOptions filters) {
  if (filters.onlyMedia && filters.hideReposts) {
    return l10n.no_posts_matching_filters;
  }
  if (filters.hideReposts) {
    return l10n.no_posts_without_reposts;
  }
  return l10n.no_posts_with_images;
}

IconData filteredNoticeIcon(FeedFilterOptions filters) {
  if (filters.onlyMedia && filters.hideReposts) return Icons.filter_alt_outlined;
  if (filters.hideReposts) return Icons.repeat;
  return Icons.photo_library_outlined;
}

ButtonStyle _activeDiscStyle(BuildContext context) {
  final colors = Theme.of(context).colorScheme;
  return discStyle(context).copyWith(
    backgroundColor: WidgetStatePropertyAll(colors.primary),
    foregroundColor: WidgetStatePropertyAll(colors.onPrimary),
  );
}

/// App-bar toggle button for the "Images only" filter, highlighted in primary color when active.
class OnlyMediaToggleButton extends StatelessWidget {
  final FeedFilterStore? store;

  const OnlyMediaToggleButton({super.key, this.store});

  @override
  Widget build(BuildContext context) {
    final target = store ?? context.read<FeedFilterStore?>();
    if (target == null) return const SizedBox.shrink();

    return ScopedBuilder<FeedFilterStore, FeedFilterOptions>(
      key: ValueKey('${target.key}-images'),
      store: target,
      onState: (context, filters) {
        final enabled = filters.onlyMedia;
        final label = L10n.of(context).images_only;
        return Tooltip(
          message: label,
          child: IconButton(
            onPressed: () => target.toggleOnlyMedia(),
            icon: Icon(
              enabled ? Icons.photo_library : Icons.photo_library_outlined,
              semanticLabel: label,
            ),
            style: enabled ? _activeDiscStyle(context) : discStyle(context),
          ),
        );
      },
    );
  }
}

/// App-bar toggle button for the "Hide reposts" filter, highlighted in primary color when active.
class HideRepostsToggleButton extends StatelessWidget {
  final FeedFilterStore? store;

  const HideRepostsToggleButton({super.key, this.store});

  @override
  Widget build(BuildContext context) {
    final target = store ?? context.read<FeedFilterStore?>();
    if (target == null) return const SizedBox.shrink();

    return ScopedBuilder<FeedFilterStore, FeedFilterOptions>(
      key: ValueKey('${target.key}-reposts'),
      store: target,
      onState: (context, filters) {
        final enabled = filters.hideReposts;
        final label = L10n.of(context).hide_reposts;
        return Tooltip(
          message: label,
          child: IconButton(
            onPressed: () => target.toggleHideReposts(),
            icon: Icon(Icons.repeat, semanticLabel: label),
            style: enabled ? _activeDiscStyle(context) : discStyle(context),
          ),
        );
      },
    );
  }
}

/// Compact app-bar filter button with active-count badge that opens a quick dual-toggle sheet.
/// Keeps narrow 360dp group/following app bars from crowding the feed title.
class FeedFilterMenuButton extends StatelessWidget {
  final FeedFilterStore? store;

  const FeedFilterMenuButton({super.key, this.store});

  @override
  Widget build(BuildContext context) {
    final target = store ?? readOptionalProvider<FeedFilterStore?>(context);
    if (target == null) return const SizedBox.shrink();
    final mutedStore = readOptionalProvider<MutedRepostsStore?>(context);
    final dateStore = readOptionalProvider<DateFilterStore?>(context);
    final dateJump = readOptionalProvider<DateJumpController?>(context);

    return ScopedBuilder<FeedFilterStore, FeedFilterOptions>(
      key: ValueKey('${target.key}-menu'),
      store: target,
      onState: (context, filters) {
        Widget buildWithDate(int mutedCount) {
          if (dateStore == null) {
            return _buildButton(context, target, filters, mutedCount, 0, mutedStore, dateStore, dateJump);
          }
          return ScopedBuilder<DateFilterStore, DateFilterState>(
            store: dateStore,
            onState: (context, dateState) => _buildButton(
              context,
              target,
              filters,
              mutedCount,
              dateState.isActive ? 1 : 0,
              mutedStore,
              dateStore,
              dateJump,
            ),
          );
        }

        if (mutedStore == null) {
          return buildWithDate(0);
        }
        return ScopedBuilder<MutedRepostsStore, MutedReposts>(
          store: mutedStore,
          onState: (context, muted) => buildWithDate(muted.length),
        );
      },
    );
  }

  Widget _buildButton(
    BuildContext context,
    FeedFilterStore target,
    FeedFilterOptions filters,
    int mutedCount,
    int dateCount,
    MutedRepostsStore? mutedStore,
    DateFilterStore? dateStore,
    DateJumpController? dateJump,
  ) {
    final count = filters.activeCount + (mutedCount > 0 ? 1 : 0) + dateCount;
    final isActive = count > 0;
    final colors = Theme.of(context).colorScheme;
    final label = L10n.of(context).feed_display_filters;
    return Stack(
      clipBehavior: Clip.none,
      alignment: Alignment.center,
      children: [
        Tooltip(
          message: label,
          child: IconButton(
            onPressed: () => showFeedFiltersSheet(
              context,
              target,
              mutedStore: mutedStore,
              dateStore: dateStore,
              dateJump: dateJump,
            ),
            icon: Icon(
              isActive ? Icons.filter_alt : Icons.filter_alt_outlined,
              semanticLabel: label,
            ),
            style: isActive ? _activeDiscStyle(context) : discStyle(context),
          ),
        ),
        if (isActive)
          PositionedDirectional(
            top: 4,
            end: 4,
            child: IgnorePointer(
              child: ExcludeSemantics(
                child: Container(
                  constraints: const BoxConstraints(minWidth: 16, minHeight: 16),
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  decoration: BoxDecoration(
                    color: colors.primaryContainer,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: colors.surface, width: 1.5),
                  ),
                  alignment: Alignment.center,
                  child: Text(
                    '$count',
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                      color: colors.onPrimaryContainer,
                      height: 1.0,
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

/// Reusable pair of instant local display filter switches ("Images only" and "Hide reposts").
class FeedFilterSwitches extends StatelessWidget {
  final FeedFilterStore store;

  const FeedFilterSwitches({super.key, required this.store});

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    return ScopedBuilder<FeedFilterStore, FeedFilterOptions>(
      store: store,
      onState: (_, filters) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SwitchListTile(
            secondary: Icon(filters.onlyMedia ? Icons.photo_library : Icons.photo_library_outlined),
            title: Text(l10n.images_only),
            subtitle: Text(l10n.images_only_description),
            value: filters.onlyMedia,
            onChanged: (value) => store.setOnlyMedia(value),
          ),
          SwitchListTile(
            secondary: const Icon(Icons.repeat),
            title: Text(l10n.hide_reposts),
            subtitle: Text(l10n.hide_reposts_description),
            value: filters.hideReposts,
            onChanged: (value) => store.setHideReposts(value),
          ),
        ],
      ),
    );
  }
}

/// Entry row displaying how many users have their reposts hidden and opening the manager sheet.
class MutedRepostUsersTile extends StatelessWidget {
  final MutedRepostsStore store;

  const MutedRepostUsersTile({super.key, required this.store});

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    return ScopedBuilder<MutedRepostsStore, MutedReposts>(
      store: store,
      onState: (context, muted) => ListTile(
        leading: const Icon(Icons.person_off_outlined),
        title: Text(l10n.muted_repost_users),
        subtitle: Text(l10n.muted_repost_users_count(muted.length)),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => showMutedRepostUsersSheet(context, store),
      ),
    );
  }
}

/// Opens a sheet listing all users whose reposts are hidden, with one-tap restore per user or all.
void showMutedRepostUsersSheet(BuildContext context, MutedRepostsStore store) {
  showListSheet<void>(context, (sheetContext) {
    final l10n = L10n.of(sheetContext);
    return ScopedBuilder<MutedRepostsStore, MutedReposts>(
      store: store,
      onState: (context, muted) {
        final users = muted.users;
        return ListSheet(
          title: l10n.muted_repost_users,
          footer: users.isNotEmpty
              ? ListTile(
                  leading: const Icon(Icons.restore),
                  title: Text(l10n.clear_muted_repost_users),
                  onTap: () => store.clearAll(),
                )
              : null,
          children: users.isEmpty
              ? [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
                    child: Text(
                      l10n.muted_repost_users_empty,
                      style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant),
                    ),
                  ),
                ]
              : [
                  for (final user in users)
                    ListTile(
                      leading: const Icon(Icons.repeat),
                      title: Text(user.name ?? user.displayHandle),
                      subtitle: user.name != null && user.screenName.isNotEmpty ? Text(user.displayHandle) : null,
                      trailing: IconButton(
                        tooltip: l10n.show_reposts_from_user(user.displayHandle),
                        icon: Icon(Icons.close, semanticLabel: l10n.show_reposts_from_user(user.displayHandle)),
                        onPressed: () => store.unmute(user),
                      ),
                    ),
                ],
        );
      },
    );
  });
}

/// Opens a lightweight bottom sheet with instant toggles for both local feed display filters.
void showFeedFiltersSheet(
  BuildContext context,
  FeedFilterStore store, {
  MutedRepostsStore? mutedStore,
  DateFilterStore? dateStore,
  DateJumpController? dateJump,
}) {
  final effectiveMutedStore = mutedStore ?? readOptionalProvider<MutedRepostsStore?>(context);
  final effectiveDateStore = dateStore ?? readOptionalProvider<DateFilterStore?>(context);
  final effectiveDateJump = dateJump ?? readOptionalProvider<DateJumpController?>(context);
  showListSheet<void>(context, (sheetContext) {
    final l10n = L10n.of(sheetContext);
    return ScopedBuilder<FeedFilterStore, FeedFilterOptions>(
      store: store,
      onState: (_, filters) => ListSheet(
        title: l10n.feed_display_filters,
        footer: filters.isActive || (effectiveDateStore?.state.isActive ?? false)
            ? ListTile(
                leading: const Icon(Icons.filter_alt_off_outlined),
                title: Text(l10n.clear_filters),
                onTap: () {
                  store.clearAll();
                  effectiveDateStore?.clear();
                },
              )
            : null,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 4),
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              child: Text(
                l10n.feed_display_filters_hint,
                style: TextStyle(color: Theme.of(sheetContext).colorScheme.onSurfaceVariant),
              ),
            ),
          ),
          FeedFilterSwitches(store: store),
          if (effectiveDateStore != null && effectiveDateJump != null) ...[
            const Divider(height: 16),
            DateBrowseTile(
              store: effectiveDateStore,
              onTap: () {
                Navigator.pop(sheetContext);
                effectiveDateJump.openSheet();
              },
            ),
          ],
          if (effectiveMutedStore != null) ...[
            const Divider(height: 16),
            MutedRepostUsersTile(store: effectiveMutedStore),
          ],
        ],
      ),
    );
  });
}

/// Notice shown when local feed filters hide posts — distinguishes a paused auto-fetch cap from end-of-feed.
class MediaFilterNotice extends StatelessWidget {
  final FeedFilterOptions filters;
  final int hiddenCount;
  final bool hasMore;
  final bool pausedByLimit;
  final VoidCallback onLoadMore;

  const MediaFilterNotice({
    super.key,
    this.filters = const FeedFilterOptions(onlyMedia: true),
    required this.hiddenCount,
    required this.hasMore,
    required this.pausedByLimit,
    required this.onLoadMore,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final colors = Theme.of(context).colorScheme;
    final canLoadMore = hasMore;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(filteredNoticeIcon(filters), size: 32, color: colors.onSurfaceVariant),
          const SizedBox(height: 8),
          Text(
            canLoadMore
                ? filteredHiddenMessage(l10n, filters, hiddenCount)
                : filteredEmptyMessage(l10n, filters),
            textAlign: TextAlign.center,
            style: TextStyle(color: colors.onSurfaceVariant),
          ),
          if (canLoadMore) ...[
            const SizedBox(height: 12),
            FilledButton.tonalIcon(
              onPressed: onLoadMore,
              icon: const Icon(Icons.expand_more),
              label: Text(l10n.load_more_older_posts),
            ),
          ],
        ],
      ),
    );
  }
}
