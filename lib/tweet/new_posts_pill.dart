import 'package:material_ui/material_ui.dart';
import 'package:pref/pref.dart';
import 'package:quax/constants.dart';
import 'package:quax/generated/l10n.dart';
import 'package:quax/tweet/refresh_scroll_anchor.dart';
import 'package:quax/ui/choice_pref.dart';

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

/// Shared picker backed by [optionNewPostsPillTimeoutSeconds] (defaults to `5` seconds; `0` disables auto-hide).
class NewPostsPillTimeoutPref extends StatelessWidget {
  final Widget? leading;
  final bool showSubtitle;

  const NewPostsPillTimeoutPref({
    super.key,
    this.leading,
    this.showSubtitle = true,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    return ChoicePref<int>(
      leading: leading,
      title: l10n.new_posts_pill_timeout,
      subtitle: showSubtitle ? l10n.new_posts_pill_timeout_description : null,
      pref: optionNewPostsPillTimeoutSeconds,
      fallbackValue: defaultNewPostsPillTimeoutSeconds,
      choices: {
        0: l10n.new_posts_pill_timeout_never,
        for (final seconds in newPostsPillTimeoutPresets)
          if (seconds > 0) seconds: l10n.new_posts_pill_timeout_seconds(seconds),
      },
    );
  }
}

/// Compact floating capsule shown near the top of a feed after a position-preserving refresh
/// inserts new posts above the viewport. Tapping it jumps to the top; optionally auto-dismisses
/// after [timeoutSeconds] using an [AnimationController] (no bare timers).
class NewPostsPill extends StatefulWidget {
  final int count;
  final int timeoutSeconds;
  final int batchId;
  final VoidCallback onTap;
  final VoidCallback onDismiss;

  const NewPostsPill({
    super.key,
    required this.count,
    required this.onTap,
    required this.onDismiss,
    this.timeoutSeconds = defaultNewPostsPillTimeoutSeconds,
    this.batchId = 0,
  });

  @override
  State<NewPostsPill> createState() => _NewPostsPillState();
}

class _NewPostsPillState extends State<NewPostsPill> with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  bool _dismissed = false;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this)..addStatusListener(_onStatusChanged);
    _startOrStopCountdown();
  }

  @override
  void didUpdateWidget(NewPostsPill oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.count <= 0) {
      _controller.stop();
      _controller.value = 0;
      _dismissed = false;
      return;
    }
    final batchChanged = widget.batchId != oldWidget.batchId;
    final timeoutChanged = widget.timeoutSeconds != oldWidget.timeoutSeconds;
    final becameVisible = oldWidget.count <= 0 && widget.count > 0;
    if (batchChanged || timeoutChanged || becameVisible) {
      _dismissed = false;
      _startOrStopCountdown();
    }
  }

  @override
  void dispose() {
    _controller.removeStatusListener(_onStatusChanged);
    _controller.dispose();
    super.dispose();
  }

  void _startOrStopCountdown() {
    if (widget.timeoutSeconds <= 0 || widget.count <= 0) {
      _controller.stop();
      _controller.value = 0;
      return;
    }
    _controller.duration = Duration(seconds: widget.timeoutSeconds);
    _controller.forward(from: 0);
  }

  void _onStatusChanged(AnimationStatus status) {
    if (status == AnimationStatus.completed && !_dismissed && mounted && widget.count > 0) {
      _dismissed = true;
      widget.onDismiss();
    }
  }

  double _opacityFor(double progress) {
    if (widget.timeoutSeconds <= 0) return 1.0;
    final totalMs = widget.timeoutSeconds * 1000.0;
    final fadeStart = (1.0 - (300.0 / totalMs)).clamp(0.5, 0.98);
    if (progress <= fadeStart) return 1.0;
    return ((1.0 - progress) / (1.0 - fadeStart)).clamp(0.0, 1.0);
  }

  @override
  Widget build(BuildContext context) {
    if (widget.count <= 0) return const SizedBox.shrink();
    final colors = Theme.of(context).colorScheme;
    final l10n = L10n.of(context);
    final pill = SafeArea(
      bottom: false,
      child: Center(
        heightFactor: 1.0,
        child: Padding(
          padding: const EdgeInsets.only(top: 10),
          child: Material(
            color: colors.primaryContainer,
            elevation: 3,
            borderRadius: BorderRadius.circular(24),
            child: InkWell(
              onTap: widget.onTap,
              borderRadius: BorderRadius.circular(24),
              child: Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(12, 6, 4, 6),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.arrow_upward, size: 16, color: colors.onPrimaryContainer),
                    const SizedBox(width: 6),
                    Text(
                      l10n.new_posts_above(widget.count),
                      style: Theme.of(context).textTheme.labelLarge?.copyWith(
                        color: colors.onPrimaryContainer,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    IconButton(
                      onPressed: widget.onDismiss,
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
    return AnimatedBuilder(
      animation: _controller,
      child: pill,
      builder: (context, child) => Opacity(
        opacity: _opacityFor(_controller.value),
        child: child,
      ),
    );
  }
}
