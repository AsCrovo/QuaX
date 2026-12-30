import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_triple/flutter_triple.dart';

import 'package:quax/tweet/tweet_card_style.dart';
import 'package:quax/tweet/tweet_context_scope.dart';
import 'package:quax/ui/home_app_bar.dart';
import 'package:quax/ui/list_sheet.dart';
import 'package:quax/client/client.dart';
import 'package:quax/constants.dart';
import 'package:quax/database/entities.dart';
import 'package:quax/generated/l10n.dart';
import 'package:quax/saved/folder_picker.dart';
import 'package:quax/saved/liked_tweet_model.dart';
import 'package:quax/saved/saved_tab_order.dart';
import 'package:quax/saved/saved_tweet_folder_model.dart';
import 'package:quax/saved/saved_tweet_model.dart';
import 'package:quax/tweet/date_filter.dart';
import 'package:quax/tweet/date_filter_widgets.dart';
import 'package:quax/tweet/media_filter.dart';
import 'package:quax/tweet/media_filter_widgets.dart';
import 'package:quax/tweet/tweet.dart';
import 'package:quax/tweet/tweet_skeleton.dart';
import 'package:quax/ui/errors.dart';
import 'package:pref/pref.dart';
import 'package:provider/provider.dart';
import 'package:quax/ui/pills.dart';
import 'package:quax/ui/system_bar_fade.dart';
import 'package:quax/ui/skeleton_builder.dart';

class SavedScreen extends StatefulWidget {
  final ScrollController scrollController;

  const SavedScreen({super.key, required this.scrollController});

  @override
  State<SavedScreen> createState() => _SavedScreenState();
}

class _SavedScreenState extends State<SavedScreen> with AutomaticKeepAliveClientMixin<SavedScreen> {
  // Selected folder filter: savedTabAll, savedTabUnfiled, or a folder id.
  String _filter = savedTabAll;
  late final FeedFilterStore _filters;
  final DateFilterStore _dateStore = DateFilterStore();
  final SavedDateBasisStore _dateBasisStore = SavedDateBasisStore();
  Key _centerKey = UniqueKey();
  int _anchor = 0;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();

    _filters = FeedFilterStore(prefs: PrefService.of(context, listen: false), key: savedOnlyMediaKey);
    context.read<SavedTweetModel>().listSavedTweets();
    context.read<SavedTweetFolderModel>().listFolders();
    context.read<LikedTweetModel>().listLikedTweets();
  }

  @override
  void dispose() {
    _filters.destroy();
    _dateStore.destroy();
    _dateBasisStore.destroy();
    super.dispose();
  }

  // If the selected tab is no longer reachable (folder deleted elsewhere, or its
  // built-in tab was hidden in settings), fall back to "All".
  void _reconcileFilter(List<SavedTweetFolder> folders, {required bool showUnfiled, required bool showFavorites}) {
    var reachable = _filter == savedTabAll ||
        (_filter == savedTabUnfiled && showUnfiled && folders.isNotEmpty) ||
        (_filter == savedTabFavorites && showFavorites) ||
        folders.any((f) => f.id == _filter);
    if (reachable) {
      return;
    }

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        setState(() => _filter = savedTabAll);
      }
    });
  }

  Future<void> _refresh() async {
    // Silent reload: keeps the current list on screen while the RefreshIndicator
    // spinner runs, and swaps in the fresh data only once it is ready.
    if (_filter == savedTabFavorites) {
      await context.read<LikedTweetModel>().refreshLikedTweets();
    } else {
      await context.read<SavedTweetModel>().refreshSavedTweets();
    }
  }

  Widget _buildEmptyState({required FeedFilterOptions filters, required MutedReposts muted}) {
    final hasAnyFilter = filters.isActive || muted.isNotEmpty;
    final noticeFilters = FeedFilterOptions(
      onlyMedia: filters.onlyMedia,
      hideReposts: filters.hideReposts || muted.isNotEmpty,
    );
    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: constraints.maxHeight),
          child: Center(
            child: Text(
              hasAnyFilter
                  ? filteredEmptyMessage(L10n.of(context), noticeFilters)
                  : switch (_filter) {
                      savedTabAll => L10n.of(context).you_have_not_saved_any_tweets_yet,
                      savedTabFavorites => L10n.of(context).no_liked_posts_yet,
                      _ => L10n.of(context).folder_is_empty,
                    },
            ),
          ),
        ),
      ),
    );
  }

  bool _contentMatchesFilters(String? content, FeedFilterOptions filters, MutedReposts muted) {
    if (!filters.isActive && muted.isEmpty) return true;
    if (content == null) return false;
    try {
      return tweetMatchesFeedFilters(TweetWithCard.fromJson(jsonDecode(content)), filters, mutedReposts: muted);
    } catch (_) {
      return false;
    }
  }

  List<SavedTweet> _applyFilter(List<SavedTweet> tweets) {
    switch (_filter) {
      case savedTabAll:
        return tweets;
      case savedTabUnfiled:
        return tweets.where((e) => e.folderId == null).toList();
      default:
        return tweets.where((e) => e.folderId == _filter).toList();
    }
  }

  DateTime? _publishedAtOf(String? content) {
    if (content == null) return null;
    try {
      return TweetWithCard.fromJson(jsonDecode(content)).createdAt;
    } catch (_) {
      return null;
    }
  }

  DateTime? _dateOfTile(
    ({String id, String? content, DateTime? savedAt}) tile,
    SavedDateBasis basis,
  ) => basis == SavedDateBasis.savedAt ? tile.savedAt : _publishedAtOf(tile.content);

  List<({String id, String? content, DateTime? savedAt})> _currentRawTiles(BuildContext context) {
    if (_filter == savedTabFavorites) {
      return [
        for (final tweet in context.read<LikedTweetModel>().state)
          (id: tweet.id, content: tweet.content, savedAt: parseStoredTimestamp(tweet.likedAt)),
      ];
    }
    return [
      for (final tweet in _applyFilter(context.read<SavedTweetModel>().state))
        (id: tweet.id, content: tweet.content, savedAt: tweet.savedAt),
    ];
  }

  List<DateTime> _availableDaysForCurrent(BuildContext context, SavedDateBasis basis) {
    final raw = _currentRawTiles(context);
    return availableLocalDaysFromDates([for (final tile in raw) _dateOfTile(tile, basis)]);
  }

  Future<void> _openDateSheet() async {
    final basis = _dateBasisStore.state;
    final availableDays = _availableDaysForCurrent(context, basis);
    final result = await showDateJumpSheet(
      context,
      availableDays: availableDays,
      selectedDay: _dateStore.selectedDay,
      savedDateBasis: basis,
      onSavedDateBasisChanged: (next) {
        _dateBasisStore.setBasis(next);
        setState(() {
          _anchor = 0;
          _centerKey = UniqueKey();
        });
      },
    );
    if (!mounted || result == null) return;
    if (result.action == DatePickAction.filterDay) {
      _dateStore.selectDay(result.date);
      setState(() {
        _anchor = 0;
        _centerKey = UniqueKey();
      });
      return;
    }
    if (result.action == DatePickAction.jump) {
      if (_dateStore.selectedDay != null) {
        _dateStore.clear();
        await WidgetsBinding.instance.endOfFrame;
        if (!mounted) return;
      }
      final latestBasis = _dateBasisStore.state;
      final filters = _filters.state;
      final muted = context.read<MutedRepostsStore?>()?.state ?? MutedReposts.empty;
      final tiles = _currentRawTiles(context)
          .where((tile) => _contentMatchesFilters(tile.content, filters, muted))
          .toList();
      final match = findFirstIndexForDateList(
        [for (final tile in tiles) _dateOfTile(tile, latestBasis)],
        result.date,
      );
      if (match == null) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(content: Text(L10n.of(context).date_not_loaded_hint(formatLocalDay(result.date)))),
        );
        return;
      }
      setState(() {
        _anchor = match.index;
        _centerKey = UniqueKey();
      });
      await WidgetsBinding.instance.endOfFrame;
      if (mounted && widget.scrollController.hasClients && widget.scrollController.positions.length == 1) {
        widget.scrollController.position.correctPixels(0);
      }
      if (!match.exact && mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(
            content: Text(
              L10n.of(context).date_jumped_to_nearest(formatLocalDay(result.date), formatLocalDay(match.matchedDay)),
            ),
          ),
        );
      }
    }
  }

  Widget _dateChip() => ScopedBuilder<DateFilterStore, DateFilterState>(
    store: _dateStore,
    onState: (context, dateState) {
      final selectedDay = dateState.day;
      return _filterChip(
        icon: selectedDay != null ? Icons.event : Icons.calendar_today_outlined,
        label: selectedDay != null ? formatLocalDay(selectedDay) : L10n.of(context).date_browse,
        selected: selectedDay != null,
        onSelected: (_) => _openDateSheet(),
      );
    },
  );

  Widget _savedDateBar() => ScopedBuilder<DateFilterStore, DateFilterState>(
    store: _dateStore,
    onState: (context, dateState) {
      final selectedDay = dateState.day;
      if (selectedDay == null) return const SizedBox.shrink();
      return ScopedBuilder<SavedDateBasisStore, SavedDateBasis>(
        store: _dateBasisStore,
        onState: (context, basis) {
          final l10n = L10n.of(context);
          return ActiveDateFilterBar(
            selectedDay: selectedDay,
            disableNextDay: !selectedDay.isBefore(localDayOf(DateTime.now())),
            onPreviousDay: () {
              _dateStore.shiftDay(-1);
              setState(() {
                _anchor = 0;
                _centerKey = UniqueKey();
              });
            },
            onNextDay: () {
              _dateStore.shiftDay(1);
              setState(() {
                _anchor = 0;
                _centerKey = UniqueKey();
              });
            },
            onPickDate: _openDateSheet,
            onClear: () {
              _dateStore.clear();
              setState(() {
                _anchor = 0;
                _centerKey = UniqueKey();
              });
            },
            trailingExtra: Padding(
              padding: const EdgeInsets.only(right: 4),
              child: ActionChip(
                label: Text(basis == SavedDateBasis.savedAt ? l10n.date_basis_saved : l10n.date_basis_published),
                visualDensity: VisualDensity.compact,
                onPressed: () {
                  _dateBasisStore.toggle();
                  setState(() {
                    _anchor = 0;
                    _centerKey = UniqueKey();
                  });
                },
              ),
            ),
          );
        },
      );
    },
  );

  Widget _buildFolderStrip() {
    var prefs = PrefService.of(context, listen: false);
    var showAll = prefs.get<bool>(optionSavedShowAllTab) ?? true;
    var showUnfiled = prefs.get<bool>(optionSavedShowUnfiledTab) ?? true;
    var showFavorites = prefs.get<bool>(optionSavedShowFavoritesTab) ?? true;
    var storedOrder = prefs.get<String>(optionSavedTabOrder);

    return ScopedBuilder<SavedTweetFolderModel, List<SavedTweetFolder>>(
      store: context.read<SavedTweetFolderModel>(),
      onState: (context, folders) {
        // Reconcile before building chips so deleting the last folder falls back to "All".
        _reconcileFilter(folders, showUnfiled: showUnfiled, showFavorites: showFavorites);

        var chips = <Widget>[_onlyMediaChip(), _hideRepostsChip(), _dateChip()];
        for (var token in orderedSavedTabs(folders, storedOrder)) {
          if (token == savedTabAll) {
            if (showAll) chips.add(_folderChip(label: L10n.of(context).all, value: savedTabAll));
          } else if (token == savedTabUnfiled) {
            // "Unfiled" only makes sense with folders — otherwise it duplicates "All".
            if (showUnfiled && folders.isNotEmpty) {
              chips.add(_folderChip(label: L10n.of(context).unfiled, value: savedTabUnfiled));
            }
          } else if (token == savedTabFavorites) {
            if (showFavorites) chips.add(_folderChip(label: L10n.of(context).favorites, value: savedTabFavorites));
          } else {
            var matches = folders.where((f) => f.id == token);
            if (matches.isNotEmpty) chips.add(_folderChip(label: matches.first.name, value: token));
          }
        }

        return SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: Row(children: chips),
        );
      },
    );
  }

  Widget _filterChip({
    required IconData icon,
    required String label,
    required bool selected,
    required ValueChanged<bool> onSelected,
  }) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 4),
    child: Theme(
      data: Theme.of(context).copyWith(
        splashFactory: NoSplash.splashFactory,
        splashColor: Colors.transparent,
        highlightColor: Colors.transparent,
      ),
      child: FilterChip(
        avatar: Icon(icon, size: 18),
        label: Text(label),
        selected: selected,
        onSelected: onSelected,
      ),
    ),
  );

  Widget _onlyMediaChip() => ScopedBuilder<FeedFilterStore, FeedFilterOptions>(
    store: _filters,
    onState: (context, filters) => _filterChip(
      icon: filters.onlyMedia ? Icons.photo_library : Icons.photo_library_outlined,
      label: L10n.of(context).images_only,
      selected: filters.onlyMedia,
      onSelected: (value) => _filters.setOnlyMedia(value),
    ),
  );

  Widget _hideRepostsChip() => ScopedBuilder<FeedFilterStore, FeedFilterOptions>(
    store: _filters,
    onState: (context, filters) => _filterChip(
      icon: Icons.repeat,
      label: L10n.of(context).hide_reposts,
      selected: filters.hideReposts,
      onSelected: (value) => _filters.setHideReposts(value),
    ),
  );

  Widget _folderChip({required String label, required String value}) {
    var isFolder = value != savedTabAll && value != savedTabUnfiled;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: GestureDetector(
        onLongPress: isFolder ? () => _showFolderMenu(value, label) : null,
        child: Theme(
          data: Theme.of(context).copyWith(
            splashFactory: NoSplash.splashFactory,
            splashColor: Colors.transparent,
            highlightColor: Colors.transparent,
          ),
          child: ChoiceChip(
            label: Text(label),
            selected: _filter == value,
            onSelected: (_) => setState(() {
              _filter = value;
              _anchor = 0;
              _centerKey = UniqueKey();
            }),
          ),
        ),
      ),
    );
  }

  Future<void> _manageFolders() async {
    await Navigator.pushNamed(context, routeSavedFolders);
    if (mounted) setState(() {});
  }

  Future<void> _showFolderMenu(String folderId, String label) async {
    var folderModel = context.read<SavedTweetFolderModel>();
    var matches = folderModel.state.where((f) => f.id == folderId);
    if (matches.isEmpty) {
      return;
    }
    var folder = matches.first;

    await HapticFeedback.lightImpact();
    if (!mounted) {
      return;
    }

    await showListSheet(
      context,
      (sheetContext) => ListSheet(
        title: label,
        footer: ListTile(
          leading: const Icon(Icons.folder_copy_outlined),
          title: Text(L10n.of(sheetContext).manage_folders),
          onTap: () {
            Navigator.pop(sheetContext);
            _manageFolders();
          },
        ),
        children: [
          ListTile(
            leading: const Icon(Icons.edit_outlined),
            title: Text(L10n.of(sheetContext).rename),
            onTap: () {
              Navigator.pop(sheetContext);
              showCreateFolderDialog(context, folderModel, existing: folder);
            },
          ),
          ListTile(
            leading: const Icon(Icons.delete_outline),
            title: Text(L10n.of(sheetContext).delete),
            onTap: () async {
              Navigator.pop(sheetContext);
              final deleted = await showDeleteFolderDialog(context, folderModel, folder);
              if (deleted && mounted && _filter == folderId) {
                setState(() => _filter = savedTabAll);
              }
            },
          ),
        ],
      ),
    );
  }

  Widget _savedPosts() {
    final model = context.read<SavedTweetModel>();
    return _posts<SavedTweetModel, SavedTweet>(
      model,
      onRetry: model.listSavedTweets,
      tilesOf: (tweets) => [
        for (final tweet in _applyFilter(tweets))
          (id: tweet.id, content: tweet.content, savedAt: tweet.savedAt),
      ],
    );
  }

  Widget _likedPosts() {
    final model = context.read<LikedTweetModel>();
    return _posts<LikedTweetModel, LikedTweet>(
      model,
      onRetry: model.listLikedTweets,
      tilesOf: (tweets) => [
        for (final tweet in tweets)
          (id: tweet.id, content: tweet.content, savedAt: parseStoredTimestamp(tweet.likedAt)),
      ],
    );
  }

  Widget _posts<S extends Store<List<T>>, T>(
    S store, {
    required VoidCallback onRetry,
    required List<({String id, String? content, DateTime? savedAt})> Function(List<T> posts) tilesOf,
  }) => SkeletonBuilder<S, List<T>>(
    store: store,
    onError: (_, error) => FullPageErrorWidget(
      error: error,
      stackTrace: null,
      prefix: (l10n) => l10n.unable_to_load_the_tweets,
      onRetry: onRetry,
    ),
    onLoading: (_) => const TweetsSkeletonPage(),
    onState: (context, posts) {
      final mutedStore = context.read<MutedRepostsStore?>();
      return ScopedBuilder<FeedFilterStore, FeedFilterOptions>(
        store: _filters,
        onState: (context, filters) => ScopedBuilder<DateFilterStore, DateFilterState>(
          store: _dateStore,
          onState: (context, dateState) {
            final selectedDay = dateState.day;
            return ScopedBuilder<SavedDateBasisStore, SavedDateBasis>(
              store: _dateBasisStore,
              onState: (context, basis) {
              Widget buildList(MutedReposts muted) {
                final rawTiles = tilesOf(posts);
                final displayFiltered = (filters.isActive || muted.isNotEmpty)
                    ? rawTiles.where((tile) => _contentMatchesFilters(tile.content, filters, muted)).toList()
                    : rawTiles;
                final tiles = selectedDay != null
                    ? displayFiltered.where((tile) {
                        final date = _dateOfTile(tile, basis);
                        return date != null && isSameLocalDay(date, selectedDay);
                      }).toList()
                    : displayFiltered;
                final tileDates = [for (final tile in tiles) _dateOfTile(tile, basis)];

                Widget buildEmpty() {
                  if (selectedDay != null) {
                    final days = availableLocalDaysFromDates(
                      [for (final tile in displayFiltered) _dateOfTile(tile, basis)],
                    );
                    final adjacent = adjacentLocalDays(days, selectedDay);
                    return LayoutBuilder(
                      builder: (context, constraints) => SingleChildScrollView(
                        physics: const AlwaysScrollableScrollPhysics(),
                        child: ConstrainedBox(
                          constraints: BoxConstraints(minHeight: constraints.maxHeight),
                          child: Center(
                            child: EmptyDateNotice(
                              selectedDay: selectedDay,
                              previousAvailableDay: adjacent.previous,
                              nextAvailableDay: adjacent.next,
                              onSelectDay: _dateStore.selectDay,
                              onClear: _dateStore.clear,
                            ),
                          ),
                        ),
                      ),
                    );
                  }
                  return _buildEmptyState(filters: filters, muted: muted);
                }

                final anchor = _anchor < tiles.length ? _anchor : 0;

                Widget buildItem(int index) {
                  final tile = tiles[index];
                  final leadingDay = !(anchor > 0 && index == anchor) && shouldShowDaySeparatorForDates(tileDates, index)
                      ? localDayOf(tileDates[index]!)
                      : null;
                  final trailingAnchorDay = anchor > 0 &&
                          index == anchor - 1 &&
                          shouldShowDaySeparatorForDates(tileDates, anchor)
                      ? localDayOf(tileDates[anchor]!)
                      : null;
                  return Column(
                    children: [
                      if (leadingDay != null) DaySeparatorHeader(day: leadingDay),
                      SavedTweetTile(id: tile.id, content: tile.content),
                      if (index < tiles.length - 1) const TweetSeparator(),
                      if (trailingAnchorDay != null) DaySeparatorHeader(day: trailingAnchorDay),
                    ],
                  );
                }

                return RefreshIndicator(
                  onRefresh: _refresh,
                  child: tiles.isEmpty
                      ? buildEmpty()
                      : (anchor > 0
                          ? CustomScrollView(
                              controller: widget.scrollController,
                              center: _centerKey,
                              physics: const AlwaysScrollableScrollPhysics(),
                              slivers: [
                                SliverList.builder(
                                  itemCount: anchor,
                                  itemBuilder: (_, index) => buildItem(anchor - 1 - index),
                                ),
                                SliverPadding(
                                  key: _centerKey,
                                  padding: EdgeInsets.only(bottom: MediaQuery.paddingOf(context).bottom),
                                  sliver: SliverList.builder(
                                    itemCount: tiles.length - anchor,
                                    itemBuilder: (_, index) => buildItem(anchor + index),
                                  ),
                                ),
                              ],
                            )
                          : ListView.builder(
                              controller: widget.scrollController,
                              physics: const AlwaysScrollableScrollPhysics(),
                              padding: EdgeInsets.only(top: 4, bottom: MediaQuery.paddingOf(context).bottom),
                              itemCount: tiles.length,
                              itemBuilder: (_, index) => buildItem(index),
                            )),
                );
              }

              if (mutedStore == null) return buildList(MutedReposts.empty);
              return ScopedBuilder<MutedRepostsStore, MutedReposts>(
                store: mutedStore,
                onState: (_, muted) => buildList(muted),
              );
              },
            );
          },
        ),
      );
    },
  );

  @override
  Widget build(BuildContext context) {
    super.build(context);

    return StatusBarCover(
      child: NestedScrollView(
        controller: widget.scrollController,
        headerSliverBuilder: (context, innerBoxIsScrolled) {
          return [
            SliverAppBar(
              pinned: false,
              snap: true,
              floating: true,
              title: HomePageTitle(L10n.current.saved),
              actions: [
                DiscButton(
                    icon: Icons.folder_copy_outlined,
                    label: L10n.current.manage_folders,
                    onPressed: _manageFolders),
                const SettingsButton(),
              ],
            )
          ];
        },
        body: TweetContextScope(
          child: Column(
            children: [
              _buildFolderStrip(),
              _savedDateBar(),
              Expanded(
                child: _filter == savedTabFavorites ? _likedPosts() : _savedPosts(),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class SavedTweetTile extends StatelessWidget {
  final String id;
  final String? content;

  const SavedTweetTile({super.key, required this.id, this.content});

  @override
  Widget build(BuildContext context) {
    var content = this.content;
    if (content == null) {
      // The tweet is probably too big to fit inside the cursor and has been removed from the result set
      return SavedTweetTooLarge(id: id);
    }

    var tweet = TweetWithCard.fromJson(jsonDecode(content));

    return TweetTile(key: Key(tweet.idStr!), tweet: tweet);
  }
}

class SavedTweetTooLarge extends StatelessWidget {
  final String id;

  const SavedTweetTooLarge({super.key, required this.id});

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(8.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ListTile(
              leading:
                  Icon(Icons.error_outline, color: Theme.of(context).colorScheme.error),
              title: Text(L10n.current.oops_something_went_wrong),
              subtitle: Text(L10n.current.saved_tweet_too_large),
            ),
          ],
        ),
      ),
    );
  }
}
