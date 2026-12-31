import 'package:flutter_triple/flutter_triple.dart';
import 'package:material_ui/material_ui.dart';
import 'package:quax/database/entities.dart';
import 'package:quax/generated/l10n.dart';
import 'package:quax/group/group_model.dart';
import 'package:quax/group/refresh/full_refresh_banner.dart';
import 'package:quax/tweet/date_filter.dart';
import 'package:quax/tweet/date_filter_widgets.dart';
import 'package:quax/tweet/media_filter.dart';
import 'package:quax/tweet/media_filter_widgets.dart';
import 'package:quax/tweet/new_posts_pill.dart';
import 'package:quax/ui/list_sheet.dart';

Widget _sectionLabel(BuildContext context, String label) => Container(
  alignment: AlignmentDirectional.centerStart,
  margin: const EdgeInsets.only(top: 8, bottom: 4, left: 20, right: 20),
  child: Text(
    label,
    style: Theme.of(context).textTheme.labelMedium?.copyWith(
      color: Theme.of(context).colorScheme.primary,
      fontWeight: FontWeight.w600,
    ),
  ),
);

void showFeedSettings(BuildContext context, GroupModel model) {
  final filters = readOptionalProvider<FeedFilterStore?>(context);
  final mutedReposts = readOptionalProvider<MutedRepostsStore?>(context);
  final dateStore = readOptionalProvider<DateFilterStore?>(context);
  final dateJump = readOptionalProvider<DateJumpController?>(context);
  showListSheet<void>(context, (sheetContext) {
    final l10n = L10n.of(sheetContext);
    return ListSheet(
      title: l10n.filters,
      children: [
        if (filters != null || mutedReposts != null || dateStore != null) ...[
          _sectionLabel(sheetContext, l10n.feed_display_filters),
          Container(
            alignment: AlignmentDirectional.centerStart,
            margin: const EdgeInsets.only(bottom: 4, left: 20, right: 20),
            child: Text(
              l10n.feed_display_filters_hint,
              style: TextStyle(color: Theme.of(sheetContext).colorScheme.onSurfaceVariant),
            ),
          ),
          if (filters != null) FeedFilterSwitches(store: filters),
          if (dateStore != null && dateJump != null)
            DateBrowseTile(
              store: dateStore,
              onTap: () {
                Navigator.pop(sheetContext);
                dateJump.openSheet();
              },
            ),
          if (mutedReposts != null) MutedRepostUsersTile(store: mutedReposts),
          const KeepScrollOnRefreshSwitch(secondary: Icon(Icons.vertical_align_center)),
          const RefreshAllChunksSwitch(secondary: Icon(Icons.sync)),
          const NewPostsPillTimeoutPref(
            leading: Icon(Icons.timer_outlined),
            showSubtitle: false,
          ),
          const Divider(height: 24),
        ],
        _sectionLabel(context, l10n.feed_fetch_options),
        Container(
          alignment: AlignmentDirectional.centerStart,
          margin: const EdgeInsets.only(bottom: 8, left: 20, right: 20),
          child: Text(
            l10n.note_due_to_a_twitter_limitation_not_all_tweets_may_be_included,
            style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant),
          ),
        ),
        ScopedBuilder<GroupModel, SubscriptionGroupGet>(
          store: model,
          onState: (_, state) {
            return Column(
              children: [
                SwitchListTile(
                  title: Text(l10n.include_replies),
                  value: model.state.includeReplies,
                  onChanged: (value) async {
                    await model.toggleSubscriptionGroupIncludeReplies(value);
                  },
                ),
                SwitchListTile(
                  title: Text(l10n.include_retweets),
                  value: model.state.includeRetweets,
                  onChanged: (value) async {
                    await model.toggleSubscriptionGroupIncludeRetweets(value);
                  },
                ),
                if (state.isMainFeed)
                  SwitchListTile(
                    title: Text(l10n.include_accounts_in_groups),
                    value: state.includeGroupMembers,
                    onChanged: (value) async {
                      await model.toggleMainFeedIncludeGroupMembers(value);
                    },
                  ),
              ],
            );
          },
        ),
      ],
    );
  });
}
