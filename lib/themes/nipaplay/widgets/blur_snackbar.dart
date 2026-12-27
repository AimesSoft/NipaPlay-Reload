import 'dart:async';
import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:nipaplay/app/app_display_surface.dart';
import 'package:nipaplay/app/app_display_surface_scope.dart';
import 'package:nipaplay/app/app_navigation_scope.dart';
import 'package:nipaplay/app/app_page_ids.dart';
import 'package:nipaplay/themes/nipaplay/widgets/settings_no_ripple_theme.dart';
import 'package:nipaplay/utils/globals.dart' as globals;
import 'package:nipaplay/utils/video_player_state.dart';
import 'package:provider/provider.dart';

class BlurSnackBar {
  // An overlay may belong to a nested navigator with its own lifetime.
  static final _entries = Expando<OverlayEntry>();

  static bool _shouldUseGlassBackground(BuildContext context) {
    if (kIsWeb) return false;
    if (SettingsVisualScope.isBlurDisabled(context, listen: false)) {
      return false;
    }
    final videoState = Provider.of<VideoPlayerState>(context, listen: false);
    final isOnVideoPage =
        AppNavigationScope.maybeOf(context)?.selectedPageId == AppPageIds.video;
    return videoState.status == PlayerStatus.playing && isOnVideoPage;
  }

  static void show(
    BuildContext context,
    String content, {
    String? actionText,
    VoidCallback? onAction,
    Color? actionColor,
    Duration? duration,
  }) {
    if (!context.mounted) return;
    // context 可能是 Navigator 自己的 context（无 Overlay 祖先，如 PlaybackService
    // 传入的 navigatorKey.currentContext），用 maybeOf + 回退到 Navigator 内部 Overlay。
    final overlay =
        Overlay.maybeOf(context) ?? globals.navigatorKey.currentState?.overlay;
    if (overlay == null) {
      debugPrint('[BlurSnackBar] 无可用 Overlay，放弃显示: $content');
      return;
    }
    bool useGlassBackground;
    final isPhoneSurface =
        AppDisplaySurfaceScope.of(context) == AppDisplaySurface.phone ||
            globals.isPhone;
    try {
      useGlassBackground = _shouldUseGlassBackground(context);
    } catch (_) {
      useGlassBackground = false;
    }

    final previous = _entries[overlay];
    previous?.remove();
    previous?.dispose();

    late final OverlayEntry entry;
    bool current() => identical(_entries[overlay], entry);
    void remove() {
      if (!current()) return;
      _entries[overlay] = null;
      entry.remove();
      entry.dispose();
    }

    entry = OverlayEntry(
      builder: (_) => _BlurSnackBar(
        content: content,
        actionText: actionText,
        onAction: onAction,
        actionColor: actionColor,
        duration: duration ??
            (actionText != null && onAction != null
                ? const Duration(seconds: 4)
                : const Duration(seconds: 2)),
        useGlassBackground: useGlassBackground,
        isPhoneSurface: isPhoneSurface,
        current: current,
        remove: remove,
      ),
    );
    _entries[overlay] = entry;
    overlay.insert(entry);
  }
}

class _BlurSnackBar extends StatefulWidget {
  const _BlurSnackBar({
    required this.content,
    required this.actionText,
    required this.onAction,
    required this.actionColor,
    required this.duration,
    required this.useGlassBackground,
    required this.isPhoneSurface,
    required this.current,
    required this.remove,
  });
  final String content;
  final String? actionText;
  final VoidCallback? onAction;
  final Color? actionColor;
  final Duration duration;
  final bool useGlassBackground, isPhoneSurface;
  final bool Function() current;
  final VoidCallback remove;

  @override
  State<_BlurSnackBar> createState() => _BlurSnackBarState();
}

class _BlurSnackBarState extends State<_BlurSnackBar>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<double> animation;
  late final Animation<Offset> slideAnimation;
  late final Animation<double> scaleAnimation;
  late final Timer _timer;
  bool _closing = false;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      duration: const Duration(milliseconds: 300),
      vsync: this,
    );
    animation = _controller.drive(CurveTween(curve: Curves.easeInOut));
    slideAnimation = Tween<Offset>(
      begin: const Offset(.2, .2),
      end: Offset.zero,
    ).animate(animation);
    scaleAnimation = Tween<double>(begin: .96, end: 1).animate(animation);
    _controller.forward();
    _timer = Timer(widget.duration, dismiss);
  }

  bool dismiss() {
    if (!mounted || _closing || !widget.current()) return false;
    _closing = true;
    _timer.cancel();
    _controller.reverse().then((_) {
      if (mounted) widget.remove();
    });
    return true;
  }

  @override
  void dispose() {
    _timer.cancel();
    _controller.dispose();
    widget.remove();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final useGlassBackground = widget.useGlassBackground;
    final actionText = widget.actionText;
    final onAction = widget.onAction;
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final mediaQuery = MediaQuery.of(context);
    final safePadding = mediaQuery.padding;
    final bottom = math.max(
      (16 + safePadding.bottom) * (widget.isPhoneSurface ? 2 : 1),
      mediaQuery.viewInsets.bottom + 16,
    );
    final size = mediaQuery.size;
    final maxWidth = math.min(
      360.0,
      (size.width - safePadding.left - safePadding.right - 32.0)
          .clamp(0.0, size.width)
          .toDouble(),
    );
    final availableHeight =
        math.max(0.0, size.height - safePadding.top - bottom - 16);
    final stackAction = actionText != null &&
        onAction != null &&
        availableHeight >= 144 &&
        (maxWidth < 280 ||
            mediaQuery.textScaler.scale(14) > 18 ||
            actionText.length > 10);
    final maxHeight = math.min(stackAction ? 260.0 : 160.0, availableHeight);
    final backgroundColor = useGlassBackground
        ? (isDark
            ? Colors.black.withValues(alpha: 0.42)
            : Colors.white.withValues(alpha: 0.56))
        : (isDark ? const Color(0xF2252527) : const Color(0xFAF7F7F8));
    final borderColor = isDark
        ? Colors.white.withValues(alpha: useGlassBackground ? 0.2 : 0.14)
        : Colors.black.withValues(alpha: useGlassBackground ? 0.14 : 0.09);
    final textColor = isDark
        ? Colors.white.withValues(alpha: 0.92)
        : Colors.black.withValues(alpha: 0.86);
    final actionForeground = widget.actionColor ??
        Color.lerp(textColor, theme.colorScheme.primary, .45)!;
    final shadowColor = isDark
        ? Colors.black.withValues(alpha: 0.45)
        : Colors.black.withValues(alpha: 0.16);
    final radius = BorderRadius.circular(12);

    final action = actionText == null || onAction == null
        ? null
        : TextButton(
            onPressed: () {
              if (dismiss()) onAction();
            },
            style: TextButton.styleFrom(
              foregroundColor: actionForeground,
              backgroundColor:
                  actionForeground.withValues(alpha: isDark ? .12 : .08),
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8)),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              visualDensity: VisualDensity.compact,
            ),
            child: Text(
              actionText,
              maxLines: stackAction ? 2 : 1,
              textAlign: TextAlign.center,
              overflow: TextOverflow.ellipsis,
            ),
          );
    final message = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(
          child: Text(
            widget.content,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: textColor, fontSize: 14),
          ),
        ),
        if (action != null && !stackAction) ...[
          const SizedBox(width: 8),
          ConstrainedBox(
            constraints:
                BoxConstraints(maxWidth: math.max(0, (maxWidth - 80) / 2)),
            child: action,
          ),
        ],
        const SizedBox(width: 4),
        IconButton(
          tooltip: Localizations.of<MaterialLocalizations>(
                      context, MaterialLocalizations)
                  ?.closeButtonTooltip ??
              '关闭',
          icon: Icon(
            Icons.close,
            color: textColor.withValues(alpha: 0.75),
            size: 20,
          ),
          onPressed: dismiss,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints(),
          visualDensity: VisualDensity.compact,
        ),
      ],
    );

    final body = Container(
      constraints: BoxConstraints(
        maxWidth: maxWidth,
        maxHeight: maxHeight,
      ),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: backgroundColor,
        borderRadius: radius,
        border: Border.all(
          color: borderColor,
          width: 1,
        ),
      ),
      child: stackAction && action != null
          ? Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Flexible(child: message),
                const SizedBox(height: 4),
                Flexible(child: action),
              ],
            )
          : message,
    );

    final card = DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: radius,
        boxShadow: [
          BoxShadow(
            color: shadowColor,
            blurRadius: 14,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      child: useGlassBackground
          ? ClipRRect(
              borderRadius: radius,
              child: BackdropFilter(
                filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
                child: body,
              ),
            )
          : body,
    );

    return Positioned(
      bottom: bottom,
      right: 16 + safePadding.right,
      child: FadeTransition(
        opacity: animation,
        child: SlideTransition(
          position: slideAnimation,
          child: ScaleTransition(
            scale: scaleAnimation,
            alignment: Alignment.bottomRight,
            child: Material(
              type: MaterialType.transparency,
              child: Semantics(liveRegion: true, child: card),
            ),
          ),
        ),
      ),
    );
  }
}
