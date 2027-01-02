import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'package:quax/catcher/exceptions.dart';
import 'package:quax/client/accounts.dart';
import 'package:quax/constants.dart';
import 'package:quax/database/entities.dart';
import 'package:quax/database/repository.dart';
import 'package:quax/generated/l10n.dart';
import 'package:quax/group/feed_cache.dart';
import 'package:quax/group/feed_chunk.dart';
import 'package:quax/group/feed_tweet_list.dart';
import 'package:quax/group/refresh/shown_feed_id.dart';
import 'package:quax/group/shown_feed_model.dart';
import 'package:flutter_triple/flutter_triple.dart';
import 'package:quax/subscriptions/users_model.dart';
import 'package:quax/settings/sync_backfill_screen.dart';
import 'package:quax/sync/sync_backfill_store.dart';
import 'package:quax/sync/sync_client.dart';
import 'package:quax/sync/sync_controller.dart';
import 'package:quax/tweet/date_filter.dart';
import 'package:quax/tweet/date_filter_widgets.dart';
import 'package:quax/tweet/day_browse_screen.dart';
import 'package:quax/tweet/media_filter.dart';
import 'package:quax/tweet/tweet_context_scope.dart';
import 'package:quax/tweet/tweet_skeleton.dart';
import 'package:quax/ui/errors.dart';
import 'package:pref/pref.dart';
import 'package:provider/provider.dart';

class SubscriptionGroupFeed extends StatefulWidget {
  final SubscriptionGroupGet group;
  final List<FeedChunk> chunks;

  const SubscriptionGroupFeed({
    super.key,
    required this.group,
    required this.chunks,
  });

  @override
  State<SubscriptionGroupFeed> createState() => _SubscriptionGroupFeedState();
}

class _SubscriptionGroupFeedState extends State<SubscriptionGroupFeed> {
  late final ShownFeedModel _model;
  FeedFilterStore? _filterStore;
  Disposer? _stopObservingFilters;
  MutedRepostsStore? _mutedRepostsStore;
  Disposer? _stopObservingMutedReposts;
  DateFilterStore? _dateFilterStore;
  Disposer? _stopObservingDate;
  String? _position;
  bool _ready = false;

  @override
  void initState() {
    super.initState();
    final subscriptions = context.read<SubscriptionsModel>();
    final sync = readOptionalProvider<SyncController?>(context);
    _model = context.read<ShownFeedHolder>().open(
      () => ShownFeedModel(
        cache: context.read<FeedCache>(),
        chunks: widget.chunks,
        onAuthors: (authors) => unawaited(subscriptions.refreshSubscriptions(authors)),
        allowRemotePaging: sync == null ? null : () => !sync.isClientMode,
      ),
    );
    // The list kept by the page may come from before an edit
    _model.withChunks(widget.chunks);
    _readPosition();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final store = context.read<FeedFilterStore?>();
    if (!identical(store, _filterStore)) {
      _stopObservingFilters?.call();
      _filterStore = store;
      if (store != null) {
        _model.setFilters(store.state);
        _stopObservingFilters = store.observer(onState: _model.setFilters);
      }
    }
    final muted = context.read<MutedRepostsStore?>();
    if (!identical(muted, _mutedRepostsStore)) {
      _stopObservingMutedReposts?.call();
      _mutedRepostsStore = muted;
      if (muted != null) {
        _model.setMutedReposts(muted.state);
        _stopObservingMutedReposts = muted.observer(onState: _model.setMutedReposts);
      }
    }
    final dateStore = readOptionalProvider<DateFilterStore?>(context);
    if (!identical(dateStore, _dateFilterStore)) {
      _stopObservingDate?.call();
      _dateFilterStore = dateStore;
      if (dateStore != null) {
        _model.setSelectedDate(dateStore.selectedDay);
        _stopObservingDate = dateStore.observer(onState: (next) => _model.setSelectedDate(next.day));
      }
    }
  }

  @override
  void dispose() {
    _stopObservingFilters?.call();
    _stopObservingMutedReposts?.call();
    _stopObservingDate?.call();
    super.dispose();
  }

  Future<void> _readPosition() async {
    final keepPosition = PrefService.of(context, listen: false).get<bool>(optionKeepFeedOffset) ?? false;
    final position = keepPosition ? await readFeedPosition(await Repository.readOnly(), widget.group.id) : null;
    if (!mounted) return;
    setState(() {
      _position = position;
      _ready = true;
    });
  }

  Future<void> _storePosition(String chainId) async =>
      storeFeedPosition(await Repository.writable(), widget.group.id, chainId);

  @override
  void didUpdateWidget(SubscriptionGroupFeed oldWidget) {
    super.didUpdateWidget(oldWidget);
    _model.withChunks(widget.chunks);
  }

  @override
  Widget build(BuildContext context) {
    if (widget.chunks.isEmpty) {
      return Scaffold(body: EmptyGroupFeed(groupId: widget.group.id));
    }
    if (!_ready) {
      return const Scaffold(body: TweetsSkeletonPage());
    }
    final keepPosition = PrefService.of(context).get<bool>(optionKeepFeedOffset) ?? false;
    final dateStore = readOptionalProvider<DateFilterStore?>(context);
    final dateJump = readOptionalProvider<DateJumpController?>(context);
    final filterStore = readOptionalProvider<FeedFilterStore?>(context);
    final sync = readOptionalProvider<SyncController?>(context);
    final hasSearchableChunks = widget.chunks.any((chunk) => chunk is SearchFeedChunk);
    final groupTitle = widget.group.isMainFeed ? L10n.of(context).following : widget.group.name;
    return Scaffold(
      body: TweetContextScope(
        child: FeedTweetList(
          model: _model,
          emptyMessage: L10n.of(context).could_not_find_any_tweets_from_the_last_7_days,
          initialTopItem: _position,
          onTopItemChanged: keepPosition ? _storePosition : null,
          dateFilterStore: dateStore,
          dateJumpController: dateJump,
          onOpenBackfill: sync != null && !sync.isStandalone
              ? () => Navigator.pushNamed(
                  context,
                  routeSettingsSyncBackfill,
                  arguments: SyncBackfillArguments(
                    initialTargetKind: BackfillTargetKind.group,
                    initialTargetId: widget.group.id,
                    initialTargetLabel: groupTitle,
                    initialDay: dateStore?.selectedDay,
                  ),
                )
              : null,
          onOpenRemoteDay: hasSearchableChunks
              ? (day) => openDayBrowse(
                  context,
                  source: GroupDaySearchSource(title: groupTitle, chunks: widget.chunks),
                  initialDay: day,
                  filterStore: filterStore,
                )
              : null,
        ),
      ),
    );
  }
}

/// A feed with nothing to load. Without an account, nothing could load anyway, so the user is invited to add one.
class EmptyGroupFeed extends StatelessWidget {
  final String groupId;
  final Future<List<Account>> Function() accounts;

  const EmptyGroupFeed({super.key, required this.groupId, this.accounts = getAccounts});

  @override
  Widget build(BuildContext context) {
    final sync = readOptionalProvider<SyncController?>(context);
    if (sync != null && sync.isClientMode) {
      return ScopedBuilder<SyncController, SyncControllerState>(
        store: sync,
        onState: (context, syncState) => _syncEmptyContent(context, sync, syncState),
      );
    }
    return StreamBuilder(stream: accountsChanged, builder: (context, _) => _content(context));
  }

  Widget _syncEmptyContent(BuildContext context, SyncController sync, SyncControllerState syncState) {
    final l10n = L10n.of(context);
    final colors = Theme.of(context).colorScheme;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.sync_rounded, size: 48, color: colors.primary),
            const SizedBox(height: 12),
            Text(
              l10n.sync_empty_feed_hint,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: colors.onSurfaceVariant),
            ),
            if (syncState.lastSyncError != null) ...[
              const SizedBox(height: 8),
              Text(
                syncState.lastSyncError!,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(color: colors.error),
              ),
            ],
            const SizedBox(height: 16),
            FilledButton.tonalIcon(
              onPressed: syncState.syncing
                  ? null
                  : () async {
                      final result = await sync.syncNow();
                      if (result != null && context.mounted) {
                        await _maybeHandleSyncEmptyHint(context, result);
                      }
                    },
              icon: syncState.syncing
                  ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.sync),
              label: Text(syncState.syncing ? l10n.sync_syncing : l10n.sync_now),
            ),
            const SizedBox(height: 4),
            TextButton(
              onPressed: () => Navigator.pushNamed(context, routeSettingsSync),
              child: Text(l10n.sync_settings_title),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _maybeHandleSyncEmptyHint(BuildContext context, SyncRunResult result) async {
    final l10n = L10n.of(context);
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (result.addedPosts > 0) {
      messenger?.showSnackBar(SnackBar(content: Text(l10n.sync_result_added(result.addedPosts))));
    } else if (result.truncated) {
      messenger?.showSnackBar(SnackBar(content: Text(l10n.sync_warning_truncated)));
    }
  }

  Widget _content(BuildContext context) {
    return FutureBuilder<List<Account>>(
      future: accounts(),
      builder: (context, snapshot) {
        final accounts = snapshot.data;
        if (accounts == null) {
          return const SizedBox.shrink();
        }
        if (accounts.isEmpty) {
          return SingleChildScrollView(
            child: ErrorCard(
              error: NoAccountAvailableException(),
              stackTrace: null,
              prefix: (l10n) => l10n.unable_to_load_the_tweets_for_the_feed,
            ),
          );
        }
        final l10n = L10n.of(context);
        return Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Text(
              groupId == followingFeedId
                  ? l10n.no_subscriptions_try_searching_or_importing_some
                  : l10n.this_group_contains_no_subscriptions,
              textAlign: TextAlign.center,
            ),
          ),
        );
      },
    );
  }
}
