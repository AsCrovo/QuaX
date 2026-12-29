import 'package:flutter_triple/flutter_triple.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:quax/generated/l10n.dart';
import 'package:quax/tweet/media_filter.dart';
import 'package:quax/ui/pills.dart';

/// App-bar toggle button for the "Images only" filter, highlighted in primary color when active.
class OnlyMediaToggleButton extends StatelessWidget {
  final OnlyMediaStore? store;

  const OnlyMediaToggleButton({super.key, this.store});

  @override
  Widget build(BuildContext context) {
    final target = store ?? context.read<OnlyMediaStore?>();
    if (target == null) return const SizedBox.shrink();

    return ScopedBuilder<OnlyMediaStore, bool>(
      key: ValueKey(target.key),
      store: target,
      onState: (context, enabled) {
        final colors = Theme.of(context).colorScheme;
        final label = L10n.of(context).images_only;
        return Tooltip(
          message: label,
          child: IconButton(
            onPressed: () => target.toggle(),
            icon: Icon(
              enabled ? Icons.photo_library : Icons.photo_library_outlined,
              semanticLabel: label,
            ),
            style: enabled
                ? discStyle(context).copyWith(
                    backgroundColor: WidgetStatePropertyAll(colors.primary),
                    foregroundColor: WidgetStatePropertyAll(colors.onPrimary),
                  )
                : discStyle(context),
          ),
        );
      },
    );
  }
}

/// Notice shown when "Images only" hides posts — distinguishes a paused auto-fetch cap from end-of-feed.
class MediaFilterNotice extends StatelessWidget {
  final int hiddenCount;
  final bool hasMore;
  final bool pausedByLimit;
  final VoidCallback onLoadMore;

  const MediaFilterNotice({
    super.key,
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
          Icon(Icons.photo_library_outlined, size: 32, color: colors.onSurfaceVariant),
          const SizedBox(height: 8),
          Text(
            canLoadMore
                ? l10n.images_only_hidden_count(hiddenCount)
                : l10n.no_posts_with_images,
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
