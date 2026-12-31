import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:pref/pref.dart';
import 'package:quax/constants.dart';
import 'package:quax/generated/l10n.dart';
import 'package:quax/group/refresh/full_refresh_progress.dart';

/// Shared switch backed by [optionRefreshAllChunks] (defaults to enabled).
class RefreshAllChunksSwitch extends StatelessWidget {
  final Widget? secondary;

  const RefreshAllChunksSwitch({super.key, this.secondary});

  @override
  Widget build(BuildContext context) {
    final prefs = PrefService.of(context);
    final l10n = L10n.of(context);
    return SwitchListTile(
      secondary: secondary,
      title: Text(l10n.refresh_all_chunks),
      subtitle: Text(l10n.refresh_all_chunks_description),
      value: readRefreshAllChunks(prefs),
      onChanged: (value) => prefs.set<bool>(optionRefreshAllChunks, value),
    );
  }
}

/// Compact non-blocking Material 3 banner showing live progress, smoothed ETA countdown, and cancel action
/// during a serial multi-chunk refresh. Countdown ticks via [AnimationController] (no bare timers).
class FullRefreshProgressBanner extends StatefulWidget {
  final FullRefreshProgress progress;
  final bool cancelling;
  final VoidCallback onCancel;

  const FullRefreshProgressBanner({
    super.key,
    required this.progress,
    required this.onCancel,
    this.cancelling = false,
  });

  @override
  State<FullRefreshProgressBanner> createState() => _FullRefreshProgressBannerState();
}

class _FullRefreshProgressBannerState extends State<FullRefreshProgressBanner> with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  int _baseRemainingMs = 1000;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this);
    _restartCountdown();
  }

  @override
  void didUpdateWidget(FullRefreshProgressBanner oldWidget) {
    super.didUpdateWidget(oldWidget);
    final prev = oldWidget.progress;
    final next = widget.progress;
    final changed =
        prev.completedChunks != next.completedChunks ||
        prev.totalChunks != next.totalChunks ||
        prev.estimatedRemaining != next.estimatedRemaining ||
        prev.updatedAt != next.updatedAt ||
        prev.isRunning != next.isRunning;
    if (changed) _restartCountdown();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _restartCountdown() {
    final progress = widget.progress;
    if (!progress.isRunning || progress.remainingChunks <= 0) {
      _controller.stop();
      _controller.value = 0;
      return;
    }
    _baseRemainingMs = math.max(1000, progress.estimatedRemaining.inMilliseconds);
    _controller.duration = Duration(milliseconds: _baseRemainingMs);
    _controller.forward(from: 0);
  }

  int _displayedSeconds() {
    final remainingMs = (_baseRemainingMs * (1.0 - _controller.value)).round();
    final maxSeconds = (_baseRemainingMs / 1000).ceil();
    return (remainingMs / 1000).ceil().clamp(1, math.max(1, maxSeconds));
  }

  @override
  Widget build(BuildContext context) {
    final progress = widget.progress;
    if (!progress.isRunning || progress.totalChunks <= 1) return const SizedBox.shrink();
    final colors = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final l10n = L10n.of(context);
    return Material(
      color: colors.surfaceContainerLow,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(16, 6, 8, 6),
            child: Row(
              children: [
                Expanded(
                  child: AnimatedBuilder(
                    animation: _controller,
                    builder: (context, _) {
                      final label = widget.cancelling
                          ? l10n.refresh_all_chunks_cancelling(progress.completedChunks, progress.totalChunks)
                          : l10n.refresh_all_chunks_banner(
                              progress.completedChunks,
                              progress.totalChunks,
                              _displayedSeconds(),
                            );
                      return Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.bodySmall?.copyWith(
                          color: colors.onSurface,
                          fontWeight: FontWeight.w500,
                        ),
                      );
                    },
                  ),
                ),
                const SizedBox(width: 8),
                TextButton(
                  onPressed: widget.cancelling ? null : widget.onCancel,
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    minimumSize: const Size(0, 30),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  child: Text(l10n.cancel),
                ),
              ],
            ),
          ),
          LinearProgressIndicator(
            value: progress.fraction,
            minHeight: 2.5,
            backgroundColor: colors.surfaceContainerHighest,
          ),
        ],
      ),
    );
  }
}
