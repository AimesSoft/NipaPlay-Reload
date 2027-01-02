import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' as material;
import 'package:flutter/services.dart';
import 'package:image/image.dart' as img;
import 'package:nipaplay/providers/service_provider.dart';
import 'package:nipaplay/plugins/plugin_service.dart';
import 'package:nipaplay/services/single_instance_service.dart';
import 'package:nipaplay/services/windows_tray_state.dart';
import 'package:nipaplay/services/smb2_native_service_ffi.dart';
import 'package:nipaplay/services/smb_proxy_service.dart';
import 'package:nipaplay/themes/nipaplay/widgets/blur_dialog.dart';
import 'package:nipaplay/themes/nipaplay/widgets/hover_scale_text_button.dart';
import 'package:nipaplay/themes/nipaplay/widgets/settings_no_ripple_theme.dart';
import 'package:nipaplay/utils/globals.dart' as globals;
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';
import 'package:nipaplay/utils/lab_profile.dart';
import 'package:provider/provider.dart';
import 'package:nipaplay/utils/video_player_state.dart';
import 'package:nipaplay/services/playback_position_store.dart';
import 'package:nipaplay/next/next_runtime.dart';

import 'desktop_exit_preferences.dart';
import 'package:nipaplay/utils/app_accent_color.dart';

enum DesktopExitAction {
  cancelAndReturn,
  minimizeToTrayOrTaskbar,
  closePlayer,
}

class DesktopExitDecision {
  final DesktopExitAction action;
  final bool remember;

  const DesktopExitDecision({
    required this.action,
    required this.remember,
  });
}

class DesktopExitHandler
    with TrayListener, material.WidgetsBindingObserver, WindowListener {
  DesktopExitHandler._();

  static final DesktopExitHandler instance = DesktopExitHandler._();

  Future<void> minimizeToTray() => _minimizeToTrayOrTaskbar();
  Future<void> showMainWindow() => _showMainWindow();
  Future<void> quit() => _exitApp();

  @visibleForTesting
  static bool supportsWindowCloseInterception({
    required bool isWindows,
    required bool isMacOS,
    required bool isLinux,
  }) {
    return isWindows || isMacOS || isLinux;
  }

  static bool get _supportsWindowCloseInterception =>
      supportsWindowCloseInterception(
        isWindows: Platform.isWindows,
        isMacOS: Platform.isMacOS,
        isLinux: Platform.isLinux,
      );

  material.GlobalKey<material.NavigatorState>? _navigatorKey;

  bool _bindingHooked = false;
  bool _windowListenerHooked = false;
  bool _preventCloseEnabled = false;
  bool _closingWindow = false;
  bool _trayReady = false;
  bool _handlingExitRequest = false;
  bool _quitting = false;
  bool _hardExitScheduled = false;

  Future<void> initialize(
    material.GlobalKey<material.NavigatorState> navigatorKey,
  ) async {
    if (kIsWeb || !globals.isDesktop) return;
    _navigatorKey ??= navigatorKey;

    if (!_bindingHooked) {
      material.WidgetsBinding.instance.addObserver(this);
      _bindingHooked = true;
    }

    if (_supportsWindowCloseInterception && !_windowListenerHooked) {
      try {
        await windowManager.setPreventClose(true);
        _preventCloseEnabled = true;
      } catch (e) {
        debugPrint('[DesktopExitHandler] 设置关闭拦截失败: $e');
      }
      windowManager.addListener(this);
      _windowListenerHooked = true;
    }
  }

  @override
  Future<ui.AppExitResponse> didRequestAppExit() async {
    if (kIsWeb || !globals.isDesktop) return ui.AppExitResponse.exit;
    if (_quitting) return ui.AppExitResponse.exit;

    if (_handlingExitRequest) {
      return ui.AppExitResponse.cancel;
    }

    _handlingExitRequest = true;
    try {
      final action = await _resolveExitAction();
      switch (action) {
        case DesktopExitAction.cancelAndReturn:
          return ui.AppExitResponse.cancel;
        case DesktopExitAction.minimizeToTrayOrTaskbar:
          await _minimizeToTrayOrTaskbar();
          return ui.AppExitResponse.cancel;
        case DesktopExitAction.closePlayer:
          _quitting = true;
          _scheduleHardExitFallback();
          await _prepareForExit();
          await _closeWindowSafely();
          // Windows/Linux: 所有 Dart 侧清理已完成，直接 exit(0) 终止进程，
          // 避免等待 Flutter 引擎的原生 shutdown（media_kit/libmpv 线程等）耗时数秒。
          if (Platform.isWindows || Platform.isLinux) {
            exit(0);
          }
          return ui.AppExitResponse.exit;
      }
    } finally {
      _handlingExitRequest = false;
    }
  }

  @override
  void onWindowClose() async {
    if (!_supportsWindowCloseInterception) return;
    if (_closingWindow) return;
    if (_quitting) {
      await _closeWindowSafely();
      return;
    }
    if (_handlingExitRequest) {
      return;
    }

    _handlingExitRequest = true;
    try {
      final action = await _resolveExitAction();
      switch (action) {
        case DesktopExitAction.cancelAndReturn:
          return;
        case DesktopExitAction.minimizeToTrayOrTaskbar:
          await _minimizeToTrayOrTaskbar();
          return;
        case DesktopExitAction.closePlayer:
          await _exitApp();
          return;
      }
    } finally {
      _handlingExitRequest = false;
    }
  }

  Future<DesktopExitAction> _resolveExitAction() async {
    final remembered = await _loadRememberedAction();
    if (remembered != null) return remembered;

    final context = _navigatorKey?.currentState?.overlay?.context;
    if (context == null || !context.mounted) {
      return DesktopExitAction.closePlayer;
    }

    final decision = await _showExitDialog(context);
    if (decision == null) return DesktopExitAction.cancelAndReturn;

    if (decision.remember &&
        (decision.action == DesktopExitAction.minimizeToTrayOrTaskbar ||
            decision.action == DesktopExitAction.closePlayer)) {
      await _saveRememberedAction(decision.action);
    }

    return decision.action;
  }

  Future<DesktopExitAction?> _loadRememberedAction() async {
    final behavior = await DesktopExitPreferences.load();
    switch (behavior) {
      case DesktopExitBehavior.askEveryTime:
        return null;
      case DesktopExitBehavior.minimizeToTrayOrTaskbar:
        return DesktopExitAction.minimizeToTrayOrTaskbar;
      case DesktopExitBehavior.closePlayer:
        return DesktopExitAction.closePlayer;
    }
  }

  Future<void> _saveRememberedAction(DesktopExitAction action) async {
    switch (action) {
      case DesktopExitAction.minimizeToTrayOrTaskbar:
        await DesktopExitPreferences.save(
          DesktopExitBehavior.minimizeToTrayOrTaskbar,
        );
        return;
      case DesktopExitAction.closePlayer:
        await DesktopExitPreferences.save(DesktopExitBehavior.closePlayer);
        return;
      case DesktopExitAction.cancelAndReturn:
        return;
    }
  }

  Future<DesktopExitDecision?> _showExitDialog(material.BuildContext context) {
    bool remember = false;

    return BlurDialog.show<DesktopExitDecision>(
      context: context,
      title: '退出播放器',
      barrierDismissible: true,
      contentWidget: material.StatefulBuilder(
        builder: (context, setState) {
          final colorScheme = material.Theme.of(context).colorScheme;
          final accentColor = AppAccentColors.current;
          final textStyle = material.TextStyle(
            color: colorScheme.onSurface.withOpacity(0.8),
          );
          final titleStyle = material.TextStyle(
            color: colorScheme.onSurface,
            fontSize: 16,
            fontWeight: material.FontWeight.w600,
          );

          return material.Column(
            mainAxisSize: material.MainAxisSize.min,
            children: [
              material.Text('确定要退出 NipaPlay 吗？', style: titleStyle),
              const material.SizedBox(height: 12),
              SettingsNoRippleTheme(
                child: material.Row(
                  mainAxisSize: material.MainAxisSize.min,
                  children: [
                    material.Checkbox(
                      value: remember,
                      activeColor: accentColor,
                      overlayColor: material.WidgetStateProperty.all(
                        material.Colors.transparent,
                      ),
                      splashRadius: 0,
                      onChanged: (value) => setState(() {
                        remember = value ?? false;
                      }),
                    ),
                    material.GestureDetector(
                      onTap: () => setState(() {
                        remember = !remember;
                      }),
                      child: material.Padding(
                        padding: const material.EdgeInsets.symmetric(
                          vertical: 8,
                          horizontal: 4,
                        ),
                        child: material.Text('记住我的选择', style: textStyle),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          );
        },
      ),
      actions: [
        material.Builder(
          builder: (context) {
            final colorScheme = material.Theme.of(context).colorScheme;
            return HoverScaleTextButton(
              text: '取消并返回',
              idleColor: colorScheme.onSurface.withOpacity(0.7),
              hoverColor: AppAccentColors.current,
              onPressed: () => material.Navigator.of(context).pop(
                const DesktopExitDecision(
                  action: DesktopExitAction.cancelAndReturn,
                  remember: false,
                ),
              ),
            );
          },
        ),
        material.Builder(
          builder: (context) {
            final colorScheme = material.Theme.of(context).colorScheme;
            return HoverScaleTextButton(
              text: '最小化到系统托盘',
              idleColor: colorScheme.onSurface.withOpacity(0.8),
              hoverColor: AppAccentColors.current,
              onPressed: () => material.Navigator.of(context).pop(
                DesktopExitDecision(
                  action: DesktopExitAction.minimizeToTrayOrTaskbar,
                  remember: remember,
                ),
              ),
            );
          },
        ),
        material.Builder(
          builder: (context) {
            final colorScheme = material.Theme.of(context).colorScheme;
            return HoverScaleTextButton(
              text: '关闭播放器',
              idleColor: colorScheme.onSurface.withOpacity(0.9),
              hoverColor: AppAccentColors.current,
              textStyle: const material.TextStyle(
                fontWeight: material.FontWeight.w600,
              ),
              onPressed: () => material.Navigator.of(context).pop(
                DesktopExitDecision(
                  action: DesktopExitAction.closePlayer,
                  remember: remember,
                ),
              ),
            );
          },
        ),
      ],
    );
  }

  Future<void> _minimizeToTrayOrTaskbar() async {
    final trayOk = await _ensureTray();
    if (!trayOk) {
      await windowManager.minimize();
      return;
    }

    if (Platform.isMacOS) {
      try {
        await windowManager.hide();
      } catch (_) {
        await windowManager.minimize();
        return;
      }

      try {
        await windowManager.setSkipTaskbar(true);
      } catch (_) {}
      return;
    }

    try {
      await windowManager.setSkipTaskbar(true);
    } catch (_) {}

    try {
      await windowManager.hide();
      if (Platform.isWindows) windowsTrayHidden.value = true;
      return;
    } catch (_) {
      await windowManager.minimize();
    }
  }

  Future<void> _allowWindowClose() async {
    if (!_preventCloseEnabled) return;
    try {
      await windowManager.setPreventClose(false);
    } catch (_) {}
    _preventCloseEnabled = false;
  }

  Future<void> _closeWindowSafely() async {
    if (_closingWindow) return;
    _closingWindow = true;
    try {
      await _allowWindowClose();
      await windowManager.close();
    } catch (_) {
    } finally {
      _closingWindow = false;
    }
  }

  Future<void> _exitApp() async {
    _quitting = true;
    _scheduleHardExitFallback();
    await _prepareForExit();

    if (Platform.isMacOS) {
      try {
        // 给最近一次偏好写入一个短暂收尾窗口，避免刚改完设置立即退出时丢失。
        await Future<void>.delayed(const Duration(milliseconds: 120));
        await windowManager.destroy();
        return;
      } catch (e) {
        debugPrint('[DesktopExitHandler] macOS destroy 失败，回退为 close: $e');
      }
    }

    try {
      await _closeWindowSafely();
    } catch (_) {}
    // Windows/Linux: Dart 侧清理已完成，直接 exit(0) 终止进程，
    // 避免等待 Flutter 引擎的原生 shutdown 耗时数秒。
    if (Platform.isWindows || Platform.isLinux) {
      exit(0);
    }
  }

  Future<void> _prepareForExit() async {
    final chatContext = _navigatorKey?.currentContext;
    if (chatContext != null) {
      final next = chatContext.read<NextRuntime?>();
      await next?.closeChat();
      await next?.exiting();
    }
    await PluginService.shutdownExternalProcesses();

    try {
      final context = _navigatorKey?.currentContext;
      if (context != null && context.mounted) {
        await Provider.of<VideoPlayerState>(context, listen: false)
            .savePlaybackPositionForExit();
      }
      await PlaybackPositionStore.instance.flush();
    } catch (error) {
      debugPrint('[DesktopExitHandler] 保存播放进度失败: $error');
    }

    try {
      await ServiceProvider.webServer.stopServer();
    } catch (_) {}

    try {
      ServiceProvider.serverHistorySyncService.dispose();
    } catch (_) {}

    try {
      await SMBProxyService.instance.stop();
    } catch (_) {}

    try {
      Smb2NativeService.instance.dispose();
    } catch (_) {}

    try {
      await SingleInstanceService.dispose();
    } catch (_) {}

    if (_trayReady) {
      try {
        trayManager.removeListener(this);
      } catch (_) {}
      _trayReady = false;
    }
  }

  void _scheduleHardExitFallback() {
    if (_hardExitScheduled) return;
    if (!globals.isDesktop) return;
    if (!(Platform.isWindows || Platform.isLinux)) return;
    _hardExitScheduled = true;

    Future.delayed(const Duration(seconds: 2), () async {
      if (!_quitting) return;
      await PluginService.shutdownExternalProcesses();
      exit(0);
    });
  }

  Future<bool> _ensureTray() async {
    if (_trayReady) return true;
    if (!globals.isDesktop) return false;

    try {
      final iconPath = await _prepareTrayIconPath();
      await trayManager.setIcon(
        iconPath,
        isTemplate: Platform.isMacOS,
      );

      if (!Platform.isLinux) {
        await trayManager.setToolTip('NipaPlay');
      }

      final menu = Menu(
        items: [
          MenuItem(key: 'show', label: '显示播放器'),
          MenuItem.separator(),
          MenuItem(key: 'exit', label: '退出播放器'),
        ],
      );
      await trayManager.setContextMenu(menu);

      trayManager.addListener(this);
      _trayReady = true;
      return true;
    } catch (e) {
      debugPrint('[DesktopExitHandler] 初始化系统托盘失败: $e');
      return false;
    }
  }

  Future<String> _prepareTrayIconPath() async {
    if (Platform.isMacOS || Platform.isLinux) {
      return 'assets/nipaplay.png';
    }

    final data = await rootBundle.load('assets/nipaplay.png');
    final bytes = data.buffer.asUint8List();

    final baseDir = await getApplicationSupportDirectory();
    final trayDir = Directory(path.join(baseDir.path, 'tray'));
    if (!trayDir.existsSync()) {
      trayDir.createSync(recursive: true);
    }

    final icoFile = File(path.join(trayDir.path, 'nipaplay.ico'));
    if (!icoFile.existsSync() || icoFile.lengthSync() == 0) {
      final decoded = img.decodeImage(bytes);
      if (decoded == null) {
        throw StateError('无法解析 assets/nipaplay.png');
      }

      final resized = img.copyResize(decoded, width: 256, height: 256);
      final icoBytes = Uint8List.fromList(img.encodeIco(resized));
      await icoFile.writeAsBytes(icoBytes, flush: true);
    }
    return icoFile.path;
  }

  @override
  void onWindowEvent(String eventName) {
    // WM_SHOWWINDOW also covers a restore without activation.
    if (Platform.isWindows && eventName == 'show') {
      windowsTrayHidden.value = false;
    }
  }

  Future<void> _showMainWindow() async {
    await windowManager.setSkipTaskbar(LabProfile.quiet);
    if (LabProfile.quiet) {
      await LabProfile.showBehind();
    } else {
      await windowManager.show();
      if (Platform.isWindows) windowsTrayHidden.value = false;
      await windowManager.focus();
    }
  }

  @override
  void onTrayIconMouseDown() async {
    await _showMainWindow();
  }

  @override
  void onTrayIconRightMouseDown() async {
    await trayManager.popUpContextMenu();
  }

  @override
  void onTrayMenuItemClick(MenuItem menuItem) async {
    switch (menuItem.key) {
      case 'show':
        await _showMainWindow();
        return;
      case 'exit':
        await _exitApp();
        return;
    }
  }
}
