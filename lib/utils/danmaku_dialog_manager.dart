import 'package:flutter/material.dart';
import 'package:nipaplay/app/app_display_surface.dart';
import 'package:nipaplay/app/app_display_surface_scope.dart';
import 'package:nipaplay/themes/cupertino/widgets/cupertino_bottom_sheet.dart';
import 'package:nipaplay/themes/nipaplay/widgets/blur_dialog.dart';
import 'package:nipaplay/themes/nipaplay/widgets/hover_scale_text_button.dart';
import 'package:nipaplay/themes/nipaplay/widgets/send_danmaku_dialog.dart';
import 'package:nipaplay/utils/globals.dart' as globals;

/// Both the window and the sheet may live on a different Navigator from the
/// player. Only the form's own route may be closed by its shortcut.
class _SendDialog {
  ModalRoute<dynamic>? route;
  bool closeRequested = false;

  void close() {
    if (closeRequested) return;
    final dialog = route;
    if (dialog == null) {
      // A second shortcut may arrive before the form's first build.
      closeRequested = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        closeRequested = false;
        if (route != null) close();
      });
    } else if (dialog.isCurrent) {
      closeRequested = true;
      dialog.navigator?.pop();
    }
  }
}

class DanmakuDialogManager {
  static final _instance = DanmakuDialogManager._internal();
  factory DanmakuDialogManager() => _instance;
  DanmakuDialogManager._internal();

  _SendDialog? _active;

  Future<void> showSendDanmakuDialog({
    required BuildContext context,
    required int episodeId,
    required double currentTime,
    required ValueChanged<Map<String, dynamic>> onDanmakuSent,
    VoidCallback? onDialogClosed,
    bool Function()? isCurrentEpisode,
    bool disableBackgroundDismiss = false,
  }) async {
    if (_active != null || !context.mounted) return;
    final dialog = _active = _SendDialog();
    final form = Builder(builder: (formContext) {
      dialog.route = ModalRoute.of(formContext);
      return SendDanmakuDialogContent(
        episodeId: episodeId,
        currentTime: currentTime,
        isCurrentEpisode: isCurrentEpisode,
        onDanmakuSent: onDanmakuSent,
      );
    });
    try {
      final isPhoneLike = AppDisplaySurfaceScope.of(context) ==
              AppDisplaySurface.phone ||
          (globals.isPhone && MediaQuery.sizeOf(context).shortestSide < 600);
      if (isPhoneLike) {
        await CupertinoBottomSheet.show(
          context: context,
          title: '发送弹幕',
          heightRatio: 0.9,
          barrierDismissible: !disableBackgroundDismiss,
          onClose: dialog.close,
          child: CupertinoBottomSheetContentLayout(
            sliversBuilder: (sheetContext, topSpacing) => [
              SliverPadding(
                padding: EdgeInsets.fromLTRB(
                  16,
                  topSpacing + 8,
                  16,
                  20 + MediaQuery.viewInsetsOf(sheetContext).bottom,
                ),
                sliver: SliverToBoxAdapter(child: form),
              ),
            ],
          ),
        );
      } else {
        await BlurDialog.show(
          context: context,
          title: '发送弹幕',
          contentWidget: form,
          desktopMaxHeightFactor: 0.9,
          actions: disableBackgroundDismiss
              ? [
                  HoverScaleTextButton(
                    onPressed: dialog.close,
                    child: const Text('关闭'),
                  ),
                ]
              : null,
          barrierDismissible: !disableBackgroundDismiss,
        );
      }
    } catch (error) {
      debugPrint('[DanmakuDialogManager] 显示弹幕对话框出错: $error');
    } finally {
      _active = null;
      onDialogClosed?.call();
    }
  }

  void closeCurrentDialog() => _active?.close();

  bool handleSendDanmakuHotkey() {
    if (_active == null) return false;
    final focused = FocusManager.instance.primaryFocus?.context;
    if (focused?.widget is! EditableText &&
        focused?.findAncestorStateOfType<EditableTextState>() == null) {
      closeCurrentDialog();
    }
    return true;
  }
}
