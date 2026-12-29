import 'package:material_ui/material_ui.dart';
import 'package:pref/pref.dart';
import 'package:quax/constants.dart';
import 'package:quax/generated/l10n.dart';
import 'package:quax/tweet/refresh_scroll_anchor.dart';

/// Shared switch backed by [optionKeepScrollOnRefresh] (defaults to enabled).
class KeepScrollOnRefreshSwitch extends StatelessWidget {
  final Widget? secondary;

  const KeepScrollOnRefreshSwitch({super.key, this.secondary});

  @override
  Widget build(BuildContext context) {
    final prefs = PrefService.of(context);
    final l10n = L10n.of(context);
    return SwitchListTile(
      secondary: secondary,
      title: Text(l10n.keep_scroll_on_refresh),
      subtitle: Text(l10n.keep_scroll_on_refresh_description),
      value: readKeepScrollOnRefresh(prefs),
      onChanged: (value) => prefs.set<bool>(optionKeepScrollOnRefresh, value),
    );
  }
}

/// Compact floating capsule shown near the top of a feed after a position-preserving refresh
/// inserts new posts above the viewport. Tapping it jumps to the top.
class NewPostsPill extends StatelessWidget {
  final int count;
  final VoidCallback onTap;
  final VoidCallback onDismiss;

  const NewPostsPill({
    super.key,
    required this.count,
    required this.onTap,
    required this.onDismiss,
  });

  @override
  Widget build(BuildContext context) {
    if (count <= 0) return const SizedBox.shrink();
    final colors = Theme.of(context).colorScheme;
    final l10n = L10n.of(context);
    return SafeArea(
      bottom: false,
      child: Align(
        alignment: Alignment.topCenter,
        child: Padding(
          padding: const EdgeInsets.only(top: 10),
          child: Material(
            color: colors.primaryContainer,
            elevation: 3,
            borderRadius: BorderRadius.circular(24),
            child: InkWell(
              onTap: onTap,
              borderRadius: BorderRadius.circular(24),
              child: Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(12, 6, 4, 6),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.arrow_upward, size: 16, color: colors.onPrimaryContainer),
                    const SizedBox(width: 6),
                    Text(
                      l10n.new_posts_above(count),
                      style: Theme.of(context).textTheme.labelLarge?.copyWith(
                        color: colors.onPrimaryContainer,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    IconButton(
                      onPressed: onDismiss,
                      icon: Icon(Icons.close, size: 16, color: colors.onPrimaryContainer),
                      tooltip: l10n.dismiss,
                      visualDensity: VisualDensity.compact,
                      constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                      padding: EdgeInsets.zero,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
