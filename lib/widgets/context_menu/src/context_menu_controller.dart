import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:nipaplay/widgets/desktop_transient_overlay.dart';

import 'context_menu_widgets.dart';

class OverlayContextMenuController {
  OverlayEntry? _entry;
  DesktopTransientOverlay? _popup;
  FocusNode? _menuFocus;

  bool get isShowing => _entry != null || _popup != null;

  void showActionsMenu({
    required BuildContext context,
    required Offset globalPosition,
    required ContextMenuStyle style,
    required List<ContextMenuAction> actions,
    double screenPadding = 12,
  }) {
    if (actions.isEmpty) {
      hide();
      return;
    }

    final overlay = Overlay.maybeOf(context);
    if (overlay == null) return;

    hide();

    final renderBox = overlay.context.findRenderObject() as RenderBox?;
    if (renderBox == null || !renderBox.hasSize) return;

    final Size overlaySize = renderBox.size;
    final Offset overlayPosition = renderBox.globalToLocal(globalPosition);

    final Size menuSize = style.menuSize(actions.length);

    if (DesktopMultiWindow.isSecondaryWindow(context)) {
      final popup = DesktopTransientOverlay.showPopup(
        context: context,
        anchorRect: Rect.fromLTWH(
          globalPosition.dx,
          globalPosition.dy,
          1,
          1,
        ),
        size: menuSize,
        placement: DesktopTransientWindowPlacement.pointer,
        gap: 0,
        contentBuilder: (_, close) => ContextMenu(
          style: style,
          actions: actions,
          onDismiss: close,
        ),
        onClosed: () => _popup = null,
      );
      if (popup != null) {
        _popup = popup;
        return;
      }
    }

    double left = overlayPosition.dx;
    double top = overlayPosition.dy;

    final double maxLeftRaw =
        overlaySize.width - menuSize.width - screenPadding;
    final double maxTopRaw =
        overlaySize.height - menuSize.height - screenPadding;
    final double maxLeft =
        maxLeftRaw < screenPadding ? screenPadding : maxLeftRaw;
    final double maxTop = maxTopRaw < screenPadding ? screenPadding : maxTopRaw;

    left = left.clamp(screenPadding, maxLeft);
    top = top.clamp(screenPadding, maxTop);

    // This overlay shares a scope with the page that already has focus, so
    // autofocus alone cannot direct Escape to the menu.
    final focus = _menuFocus = FocusNode(debugLabel: 'Context menu')
      ..requestFocus();
    _entry = OverlayEntry(
      builder: (context) => Stack(
        children: [
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: hide,
              onSecondaryTap: hide,
            ),
          ),
          Positioned(
            left: left,
            top: top,
            child: Focus(
              focusNode: focus,
              onKeyEvent: (_, event) {
                if (event is KeyDownEvent &&
                    event.logicalKey == LogicalKeyboardKey.escape) {
                  hide();
                  return KeyEventResult.handled;
                }
                return KeyEventResult.ignored;
              },
              child: ContextMenu(
                style: style,
                actions: actions,
                onDismiss: hide,
              ),
            ),
          ),
        ],
      ),
    );

    overlay.insert(_entry!);
  }

  void hide() {
    _popup?.close();
    _popup = null;
    _entry?.remove();
    _entry?.dispose();
    _entry = null;
    _menuFocus?.unfocus(disposition: UnfocusDisposition.previouslyFocusedChild);
    _menuFocus?.dispose();
    _menuFocus = null;
  }

  void dispose() {
    hide();
  }
}
