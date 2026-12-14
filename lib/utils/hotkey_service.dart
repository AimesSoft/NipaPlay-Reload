import 'package:nipaplay/next/settings/registry.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:hotkey_manager/hotkey_manager.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'dart:convert';
import 'dart:async';
import 'video_player_state.dart';
import 'danmaku_dialog_manager.dart'; // 导入弹幕对话框管理器
import 'package:nipaplay/services/desktop_player_window_service.dart';
import 'package:nipaplay/utils/globals.dart' as globals;

@visibleForTesting
bool shouldBlockDesktopHotkeys({
  required bool isLargeScreenModeActive,
  required bool hasActiveOverlay,
  required bool isEditableTextFocused,
  required bool playerHotkeysSuppressed,
}) {
  return isLargeScreenModeActive ||
      hasActiveOverlay ||
      isEditableTextFocused ||
      playerHotkeysSuppressed;
}

/// 热键是否应当处于注册状态。
///
/// Classic 只在以下条件同时成立时注册应用内热键。
/// 处理按键时还会检查 Next 是否已接管播放器。
/// - 仅当处于播放器作用域（播放页或独立播放器窗口）；
/// - 且没有 overlay 弹层；
/// - 且没有文本输入框聚焦（让按键直达输入框，例如弹幕偏移秒数输入）。
@visibleForTesting
bool shouldRegisterPlayerHotkeys({
  required bool playerHotkeysAllowed,
  required bool hasActiveOverlay,
  required bool isEditableTextFocused,
}) {
  return playerHotkeysAllowed && !hasActiveOverlay && !isEditableTextFocused;
}

/// 热键管理服务，用于替代Flutter内部的键盘事件处理
class HotkeyService extends ChangeNotifier {
  static final HotkeyService _instance = HotkeyService._internal();
  static const Map<String, String> defaultShortcuts = {
      'play_pause': '空格',
      'fullscreen': 'Enter',
      'rewind': '←',
      'forward': '→',
      'toggle_danmaku': 'D',
      'volume_up': '↑',
      'volume_down': '↓',
      'speed_up': ']',
      'speed_down': '[',
      'speed_reset': '退格',
      'previous_episode': 'Shift+←',
      'next_episode': 'Shift+→',
      'send_danmaku': 'C', // 添加发送弹幕快捷键
      'skip': 'S', // 添加跳过快捷键
      'step_forward': 'E', // 逐帧前进
      'step_backward': 'Q', // 逐帧后退
      'resize_to_video': 'R', // 窗口适配视频
      'toggle_picture_in_picture': 'P', // 切换画中画
      'toggle_detached_player': 'W', // 移入/移回独立窗口
    };

  static const String _shortcutsKey = 'keyboard_shortcuts';
  static const int _longPressThreshold = 800; // 长按阈值（毫秒）

  bool get _supportsHotkeys {
    if (kIsWeb) return false;
    switch (defaultTargetPlatform) {
      case TargetPlatform.windows:
      case TargetPlatform.linux:
      case TargetPlatform.macOS:
        return true;
      case TargetPlatform.android:
      case TargetPlatform.iOS:
      case TargetPlatform.fuchsia:
        return false;
      default:
        return false;
    }
  }

  // 单例模式
  factory HotkeyService() {
    return _instance;
  }

  HotkeyService._internal();

  // 存储注册的热键
  final List<HotKey> _registeredHotkeys = [];
  late final _hotkeys = _InAppHotkeys(
    blocked: _shouldBlockHotkey,
    cancelPressed: _cancelForwardKey,
  );

  // 快捷键配置
  final Map<String, String> _shortcuts = {};

  // 上下文，用于访问Provider
  BuildContext? _context;

  // 大屏幕模式拥有独立的焦点与遥控输入层，激活时必须屏蔽全部旧热键。
  bool _isLargeScreenModeActive = false;

  // 播放器热键作用域：由应用外壳（主页面）声明当前是否处于播放器上下文。
  // 作用域之外一律不注册热键，避免快捷键在首页等非播放页面吞掉按键。
  bool _playerHotkeysAllowed = false;

  // 是否已挂载主焦点变化监听
  bool _focusListenerAttached = false;

  // 快捷键配置是否已完成加载。初始化完成前不允许注册，避免异步加载期间
  // 被过早注册、随后又被初始化流程清空导致注册数归零。
  bool _initialized = false;

  // 注册代数：每次注销/重新注册都会递增，用于中止过期的异步注册流程
  int _registrationGeneration = 0;

  // 串行化注册协调：同一时刻只允许一个协调流程在跑，后续请求合并为一次重启。
  bool _reconcileInFlight = false;
  bool _reconcilePending = false;

  // overlay 计数器，>0 时表示有对话框/overlay 在视频播放界面上方
  static int _overlayCount = 0;

  static bool get hasActiveOverlay => _overlayCount > 0;

  /// overlay 打开时调用：0→1 时注销热键
  static void overlayPush() {
    _overlayCount++;
    if (_overlayCount == 1) {
      HotkeyService()._unregisterHotkeysSync();
    }
  }

  /// overlay 关闭时调用：1→0 时按当前作用域恢复热键
  static void overlayPop() {
    if (_overlayCount > 0) _overlayCount--;
    if (_overlayCount == 0) {
      HotkeyService()._syncRegistrationWithUiState();
    }
  }

  // 长按检测
  Timer? _longPressTimer;
  bool _isForwardKeyPressed = false;
  bool _isSpeedBoostActive = false;

  void setLargeScreenModeActive(bool isActive) {
    if (_isLargeScreenModeActive == isActive) {
      return;
    }
    _isLargeScreenModeActive = isActive;
    if (!isActive) {
      return;
    }

    // 大屏模式接管输入：复位长按/倍速，避免遗留倍速状态。
    _resetTransientKeyState();
  }

  // 初始化热键服务
  Future<void> initialize(BuildContext context) async {
    _context = context;
    _ensureFocusListenerAttached();

    // 加载快捷键配置期间一律不注册：作用域声明可能先于初始化到达，
    // 此前若注册会在初始化结束前被清空，表现为“已进入作用域但注册数为 0”。
    if (!_supportsHotkeys) {
      await loadShortcuts();
      _initialized = true;
      return;
    }

    await loadShortcuts();
    _initialized = true;

    // 初始化完成后按当前作用域声明补一次注册（通常为不注册）。
    await _reconcile();
  }

  /// 挂载主焦点变化监听（幂等）。
  void _ensureFocusListenerAttached() {
    if (_focusListenerAttached) return;
    _focusListenerAttached = true;
    FocusManager.instance.addListener(_handlePrimaryFocusChanged);
  }

  /// 主焦点变化：文本输入框获得焦点时立即注销热键，让按键直达输入框
  /// （例如弹幕偏移秒数、SRT 偏移等播放器控件内的输入框）；
  /// 焦点离开输入框后，若仍处于播放器作用域则恢复注册。
  void _handlePrimaryFocusChanged() {
    if (!_supportsHotkeys) return;
    _syncRegistrationWithUiState();
  }

  /// 按当前 UI 状态同步热键注册状态。
  void _syncRegistrationWithUiState() {
    if (!_supportsHotkeys || !_initialized) return;
    if (_shouldRegisterNow()) {
      if (_registeredHotkeys.isEmpty) {
        // 若已有协调流程在跑，这里会合并为一次重启。
        unawaited(_reconcile());
      }
    } else {
      _unregisterHotkeysSync();
    }
  }

  /// 当前是否应当处于注册状态。
  bool _shouldRegisterNow() {
    return _initialized &&
        shouldRegisterPlayerHotkeys(
          playerHotkeysAllowed: _playerHotkeysAllowed,
          hasActiveOverlay: hasActiveOverlay,
          isEditableTextFocused: _isEditableTextFocused(),
        );
  }

  /// 由应用外壳（主页面）声明当前是否处于播放器作用域。
  ///
  /// 作用域依据：正在播放且当前位于播放页，或播放器已拆离到独立窗口。
  /// 进入作用域时按需注册热键；离开作用域时立即注销，
  /// 确保快捷键仅在播放器内生效，其他页面的按键不受影响。
  void setPlayerHotkeysAllowed(bool allowed) {
    if (_playerHotkeysAllowed == allowed) {
      return;
    }
    _playerHotkeysAllowed = allowed;
    if (!_supportsHotkeys) {
      return;
    }
    if (allowed) {
      _syncRegistrationWithUiState();
    } else {
      _unregisterHotkeysSync();
    }
  }

  /// 注销本播放页的键盘处理器，同时作废未完成的注册。
  void _unregisterHotkeysSync() {
    _registrationGeneration++;
    _resetTransientKeyState();
    _registeredHotkeys.clear();
    _hotkeys.clear();
  }

  /// 重置与按键相关的瞬时状态（长按快进计时器、倍速）。
  ///
  /// 注销热键时必须调用：inapp 热键被注销后不会再收到 keyUp，
  /// 若保留计时器，离开播放页后计时器仍会启动倍速；若保留倍速状态，
  /// 则再也无法恢复。这里统一复位，保证退出作用域即恢复原倍速。
  void _resetTransientKeyState() {
    _longPressTimer?.cancel();
    _longPressTimer = null;
    _isForwardKeyPressed = false;
    if (_isSpeedBoostActive) {
      _isSpeedBoostActive = false;
      _playbackTarget?.stopSpeedBoost();
    }
  }

  // 注册热键
  Future<void> registerHotkeys() async {
    await _reconcile();
  }

  // 注销热键
  Future<void> unregisterHotkeys() async {
    _unregisterHotkeysSync();
  }

  /// 串行化的注册协调流程。
  ///
  /// 唯一异步点是开头的处理器清理；之后的
  /// 整批注册完全同步，因此不会被焦点/页面切换插入，从根本上消除
  /// “注册到一半离开作用域后仍残留”的竞态。若协调期间状态再次变化，
  /// 通过 [_reconcilePending] 合并为一次重启。
  Future<void> _reconcile() async {
    if (!_supportsHotkeys) return;
    if (_reconcileInFlight) {
      _reconcilePending = true;
      return;
    }
    _reconcileInFlight = true;
    try {
      do {
        _reconcilePending = false;
        final int generation = ++_registrationGeneration;
        await _hotkeys.unregisterAll();
        _registeredHotkeys.clear();
        // 等待期间被注销/状态变化：本次流程作废。
        if (generation != _registrationGeneration) {
          if (!_reconcilePending) return;
          continue;
        }
        if (!_shouldRegisterNow()) {
          _resetTransientKeyState();
          if (!_reconcilePending) return;
          continue;
        }
        _registerAllHotkeysSync();
      } while (_reconcilePending);
    } finally {
      _reconcileInFlight = false;
    }
  }

  // 加载保存的快捷键配置
  Future<void> loadShortcuts() async {
    final prefs = await SharedPreferences.getInstance();
    final savedShortcutsString = prefs.getString(_shortcutsKey);

    // 先加载默认值
    Map<String, String> currentShortcutsConfig = {};
    currentShortcutsConfig.addAll(defaultShortcuts);

    if (savedShortcutsString != null) {
      try {
        final Map<String, dynamic> decodedSaved = json.decode(
          savedShortcutsString,
        );
        // 用保存的值覆盖默认配置，但只覆盖存在的键，新键保持默认值
        decodedSaved.forEach((key, value) {
          if (value is String && currentShortcutsConfig.containsKey(key)) {
            currentShortcutsConfig[key] = value;
          }
        });
      } catch (e) {
        ////debugPrint('[HotkeyService] 解析保存的快捷键配置失败: $e，使用默认配置');
      }
    }

    _shortcuts.clear();
    _shortcuts.addAll(currentShortcutsConfig);

    // 将当前配置保存回去
    await saveShortcuts();

    // 通知监听者
    notifyListeners();

    ////debugPrint('[HotkeyService] 加载快捷键配置完成: ${_shortcuts.toString()}');
  }

  // 保存快捷键配置
  Future<void> saveShortcuts() async {
    final prefs = await SharedPreferences.getInstance();
    await SettingsAccess.persist(_shortcutsKey, () => prefs.setString(_shortcutsKey, json.encode(_shortcuts)));
  }

  // 注册所有热键（兼容入口，实际走串行化协调流程）
  Future<void> registerAllHotkeys() async {
    await _reconcile();
  }

  /// 同步注册全部热键。
  ///
  /// 调用方（[_reconcile]）已确认当前应处于注册状态；此方法内不包含任何
  /// await，因此整批注册是原子的，不会被焦点或页面切换插入。
  void _registerAllHotkeysSync() {
    // 注册播放/暂停热键
    _registerHotkeySync('play_pause', '播放/暂停', _handlePlayPause);
    // 注册全屏热键
    _registerHotkeySync('fullscreen', '全屏', _handleFullscreen);
    // 注册快退热键
    _registerHotkeySync('rewind', '快退', _handleRewind);
    // 注册快进热键（支持长按倍速）
    _registerForwardHotkeyWithLongPressSync();
    // 注册弹幕开关热键
    _registerHotkeySync('toggle_danmaku', '弹幕开关', _handleToggleDanmaku);
    // 注册音量增加热键
    _registerHotkeySync('volume_up', '音量+', _handleVolumeUp);
    // 注册音量减少热键
    _registerHotkeySync('volume_down', '音量-', _handleVolumeDown);

    _registerHotkeySync('speed_up', '倍速 +0.1', () => _changePlaybackRate(0.1));
    _registerHotkeySync('speed_down', '倍速 -0.1', () => _changePlaybackRate(-0.1));
    _registerHotkeySync('speed_reset', '恢复 1 倍速', () => _changePlaybackRate(null));

    // 注册上一集热键
    _registerHotkeySync('previous_episode', '上一集', _handlePreviousEpisode);
    // 注册下一集热键
    _registerHotkeySync('next_episode', '下一集', _handleNextEpisode);
    // 注册发送弹幕热键
    _registerHotkeySync('send_danmaku', '发送弹幕', _handleSendDanmaku);
    // 注册跳过热键
    _registerHotkeySync('skip', '跳过', _handleSkip);
    // 注册逐帧前进热键
    _registerHotkeySync('step_forward', '逐帧前进', _handleStepForward);
    // 注册逐帧后退热键
    _registerHotkeySync('step_backward', '逐帧后退', _handleStepBackward);
    // 注册窗口适配视频热键
    _registerHotkeySync('resize_to_video', '窗口适配视频', _handleResizeToVideo);
    // 注册画中画热键
    _registerHotkeySync(
      'toggle_picture_in_picture',
      '切换画中画',
      _handleTogglePictureInPicture,
    );
    // 注册独立窗口热键
    _registerHotkeySync(
      'toggle_detached_player',
      '切换独立窗口',
      _handleToggleDetachedPlayer,
    );
    // 注册ESC键退出全屏
    _registerEscapeKeySync();
  }

  /// 同步注册单个热键。
  ///
  /// 应用内处理器会同步写入注册表，整批注册期间不会插入焦点变化。
  void _registerHotkeySync(
    String action,
    String description,
    VoidCallback handler,
  ) {
    final keyString = _shortcuts[action];
    if (keyString == null) {
      return;
    }
    final keyInfo = _parseKeyString(keyString);
    if (keyInfo == null) {
      return;
    }
    final hotKey = HotKey(
      key: keyInfo.keyCode,
      modifiers: keyInfo.modifiers,
      scope: HotKeyScope.inapp,
    );
    unawaited(
      _hotkeys.register(
        hotKey,
        keyDownHandler: (HotKey hotKey) {
          if (_shouldBlockHotkey()) {
            return;
          }
          handler();
        },
      ).catchError((Object error) {
        debugPrint('[HotkeyService] 注册热键失败 $description ($keyString): $error');
      }),
    );
    _registeredHotkeys.add(hotKey);
  }

  bool _isEditableTextFocused() {
    final FocusNode? focus = FocusManager.instance.primaryFocus;
    final BuildContext? focusedContext = focus?.context;
    if (focusedContext == null) {
      return false;
    }
    return focusedContext.widget is EditableText ||
        focusedContext.findAncestorStateOfType<EditableTextState>() != null;
  }

  bool _shouldBlockHotkey() {
    // Next owns its player's keyboard; the hidden Classic tree must not
    // consume its letters or editing keys.
    if (globals.nextShellHostsPlayer || _isLargeScreenModeActive) {
      return true;
    }
    return shouldBlockDesktopHotkeys(
      isLargeScreenModeActive: false,
      hasActiveOverlay: hasActiveOverlay,
      isEditableTextFocused: _isEditableTextFocused(),
      playerHotkeysSuppressed: _playbackTarget?.hotkeysSuppressed ?? false,
    );
  }

  bool _isShiftPressed() {
    final pressed = HardwareKeyboard.instance.logicalKeysPressed;
    return pressed.contains(LogicalKeyboardKey.shiftLeft) ||
        pressed.contains(LogicalKeyboardKey.shiftRight) ||
        pressed.contains(LogicalKeyboardKey.shift);
  }

  bool _isShiftShortcutConfigured(String action, PhysicalKeyboardKey arrowKey) {
    final shortcut = _shortcuts[action];
    if (shortcut == null || !shortcut.contains('Shift+')) {
      return false;
    }
    final info = _parseKeyString(shortcut);
    if (info == null) {
      return false;
    }
    final modifierSet = info.modifiers.toSet();
    if (modifierSet.length != 1 ||
        !modifierSet.contains(HotKeyModifier.shift)) {
      return false;
    }
    return info.keyCode == arrowKey;
  }

  // 特别处理ESC键
  void _registerEscapeKeySync() {
    final hotKey = HotKey(
      key: PhysicalKeyboardKey.escape,
      scope: HotKeyScope.inapp,
    );
    unawaited(
      _hotkeys.register(
        hotKey,
        keyDownHandler: (HotKey hotKey) {
          _handleEscape();
        },
      ).catchError((Object error) {
        debugPrint('[HotkeyService] 注册ESC热键失败: $error');
      }),
    );
    _registeredHotkeys.add(hotKey);
  }

  // 解析键位字符串
  _KeyInfo? _parseKeyString(String keyString) {
    ////debugPrint('[HotkeyService] 解析键位字符串: $keyString');
    PhysicalKeyboardKey? keyCode;
    List<HotKeyModifier> modifiers = [];

    // 处理组合键
    if (keyString.contains('+')) {
      final parts = keyString.split('+');
      final keyPart = parts.last.trim(); // 最后一部分是主键

      // 处理所有修饰键（除了最后一部分）
      for (int i = 0; i < parts.length - 1; i++) {
        final modifierPart = parts[i].trim();

        switch (modifierPart.toLowerCase()) {
          case 'shift':
            modifiers.add(HotKeyModifier.shift);
            break;
          case 'ctrl':
            modifiers.add(HotKeyModifier.control);
            break;
          case 'alt':
            modifiers.add(HotKeyModifier.alt);
            break;
          case 'meta':
            modifiers.add(HotKeyModifier.meta);
            break;
        }
      }

      // 解析主键
      keyCode = _getKeyCodeFromString(keyPart);
      ////debugPrint('[HotkeyService] 解析组合键: 修饰键=${modifiers.length}个, 主键=$keyPart, 解析结果=${keyCode != null ? "成功" : "失败"}');
    } else {
      // 单键
      keyCode = _getKeyCodeFromString(keyString);
      ////debugPrint('[HotkeyService] 解析单键: $keyString, 解析结果=${keyCode != null ? "成功" : "失败"}');
    }

    if (keyCode == null) {
      ////debugPrint('[HotkeyService] 键位解析失败: $keyString');
      return null;
    }

    return _KeyInfo(keyCode, modifiers);
  }

  // 将字符串转换为PhysicalKeyboardKey
  PhysicalKeyboardKey? _getKeyCodeFromString(String keyString) {
    ////debugPrint('[HotkeyService] _getKeyCodeFromString: 尝试解析键位字符串: "$keyString"');

    // 特殊键的映射
    switch (keyString) {
      case '空格':
        return PhysicalKeyboardKey.space;
      case 'Enter':
        return PhysicalKeyboardKey.enter;
      case '←':
        return PhysicalKeyboardKey.arrowLeft;
      case '→':
        return PhysicalKeyboardKey.arrowRight;
      case '↑':
        return PhysicalKeyboardKey.arrowUp;
      case '↓':
        return PhysicalKeyboardKey.arrowDown;
      case 'Esc':
        return PhysicalKeyboardKey.escape;
      case '+':
        return PhysicalKeyboardKey.equal;
      case '-':
        return PhysicalKeyboardKey.minus;
      case 'PageUp':
        return PhysicalKeyboardKey.pageUp;
      case 'PageDown':
        return PhysicalKeyboardKey.pageDown;
      case 'Home':
        return PhysicalKeyboardKey.home;
      case 'End':
        return PhysicalKeyboardKey.end;
      case 'Tab':
        return PhysicalKeyboardKey.tab;
      case '[':
        return PhysicalKeyboardKey.bracketLeft;
      case ']':
        return PhysicalKeyboardKey.bracketRight;
      case '退格':
        return PhysicalKeyboardKey.backspace;
      case 'Del':
        return PhysicalKeyboardKey.delete;
      case 'Caps':
        return PhysicalKeyboardKey.capsLock;
      case 'NumLock':
        return PhysicalKeyboardKey.numLock;
      case 'ScrollLock':
        return PhysicalKeyboardKey.scrollLock;
      case 'PrtSc':
        return PhysicalKeyboardKey.printScreen;
      case 'Ins':
        return PhysicalKeyboardKey.insert;
      case ';':
        return PhysicalKeyboardKey.semicolon;
      case '=':
        return PhysicalKeyboardKey.equal;
      case ',':
        return PhysicalKeyboardKey.comma;
      case '.':
        return PhysicalKeyboardKey.period;
      case '/':
        return PhysicalKeyboardKey.slash;
      case '`':
        return PhysicalKeyboardKey.backquote;
      case '[':
        return PhysicalKeyboardKey.bracketLeft;
      case '\\':
        return PhysicalKeyboardKey.backslash;
      case ']':
        return PhysicalKeyboardKey.bracketRight;
      case '\'':
        return PhysicalKeyboardKey.quote;

      // 单个字母键 (A-Z)
      case 'A':
        return PhysicalKeyboardKey.keyA;
      case 'B':
        return PhysicalKeyboardKey.keyB;
      case 'C':
        return PhysicalKeyboardKey.keyC;
      case 'D':
        return PhysicalKeyboardKey.keyD;
      case 'E':
        return PhysicalKeyboardKey.keyE;
      case 'F':
        return PhysicalKeyboardKey.keyF;
      case 'G':
        return PhysicalKeyboardKey.keyG;
      case 'H':
        return PhysicalKeyboardKey.keyH;
      case 'I':
        return PhysicalKeyboardKey.keyI;
      case 'J':
        return PhysicalKeyboardKey.keyJ;
      case 'K':
        return PhysicalKeyboardKey.keyK;
      case 'L':
        return PhysicalKeyboardKey.keyL;
      case 'M':
        return PhysicalKeyboardKey.keyM;
      case 'N':
        return PhysicalKeyboardKey.keyN;
      case 'O':
        return PhysicalKeyboardKey.keyO;
      case 'P':
        return PhysicalKeyboardKey.keyP;
      case 'Q':
        return PhysicalKeyboardKey.keyQ;
      case 'R':
        return PhysicalKeyboardKey.keyR;
      case 'S':
        return PhysicalKeyboardKey.keyS;
      case 'T':
        return PhysicalKeyboardKey.keyT;
      case 'U':
        return PhysicalKeyboardKey.keyU;
      case 'V':
        return PhysicalKeyboardKey.keyV;
      case 'W':
        return PhysicalKeyboardKey.keyW;
      case 'X':
        return PhysicalKeyboardKey.keyX;
      case 'Y':
        return PhysicalKeyboardKey.keyY;
      case 'Z':
        return PhysicalKeyboardKey.keyZ;

      // 数字键 (0-9)
      case '0':
        return PhysicalKeyboardKey.digit0;
      case '1':
        return PhysicalKeyboardKey.digit1;
      case '2':
        return PhysicalKeyboardKey.digit2;
      case '3':
        return PhysicalKeyboardKey.digit3;
      case '4':
        return PhysicalKeyboardKey.digit4;
      case '5':
        return PhysicalKeyboardKey.digit5;
      case '6':
        return PhysicalKeyboardKey.digit6;
      case '7':
        return PhysicalKeyboardKey.digit7;
      case '8':
        return PhysicalKeyboardKey.digit8;
      case '9':
        return PhysicalKeyboardKey.digit9;
    }

    // 功能键 (F1-F24)
    final functionKeyRegExp = RegExp(r'^F([0-9]{1,2})$');
    final functionKeyMatch = functionKeyRegExp.firstMatch(keyString);
    if (functionKeyMatch != null && functionKeyMatch.groupCount >= 1) {
      final number = int.tryParse(functionKeyMatch.group(1)!);
      if (number != null && number >= 1 && number <= 24) {
        switch (number) {
          case 1:
            return PhysicalKeyboardKey.f1;
          case 2:
            return PhysicalKeyboardKey.f2;
          case 3:
            return PhysicalKeyboardKey.f3;
          case 4:
            return PhysicalKeyboardKey.f4;
          case 5:
            return PhysicalKeyboardKey.f5;
          case 6:
            return PhysicalKeyboardKey.f6;
          case 7:
            return PhysicalKeyboardKey.f7;
          case 8:
            return PhysicalKeyboardKey.f8;
          case 9:
            return PhysicalKeyboardKey.f9;
          case 10:
            return PhysicalKeyboardKey.f10;
          case 11:
            return PhysicalKeyboardKey.f11;
          case 12:
            return PhysicalKeyboardKey.f12;
          case 13:
            return PhysicalKeyboardKey.f13;
          case 14:
            return PhysicalKeyboardKey.f14;
          case 15:
            return PhysicalKeyboardKey.f15;
          case 16:
            return PhysicalKeyboardKey.f16;
          case 17:
            return PhysicalKeyboardKey.f17;
          case 18:
            return PhysicalKeyboardKey.f18;
          case 19:
            return PhysicalKeyboardKey.f19;
          case 20:
            return PhysicalKeyboardKey.f20;
          case 21:
            return PhysicalKeyboardKey.f21;
          case 22:
            return PhysicalKeyboardKey.f22;
          case 23:
            return PhysicalKeyboardKey.f23;
          case 24:
            return PhysicalKeyboardKey.f24;
        }
      }
    }

    // 小键盘数字键
    final numpadRegExp = RegExp(r'^Num\s+([0-9])$');
    final numpadMatch = numpadRegExp.firstMatch(keyString);
    if (numpadMatch != null && numpadMatch.groupCount >= 1) {
      final number = int.tryParse(numpadMatch.group(1)!);
      if (number != null && number >= 0 && number <= 9) {
        switch (number) {
          case 0:
            return PhysicalKeyboardKey.numpad0;
          case 1:
            return PhysicalKeyboardKey.numpad1;
          case 2:
            return PhysicalKeyboardKey.numpad2;
          case 3:
            return PhysicalKeyboardKey.numpad3;
          case 4:
            return PhysicalKeyboardKey.numpad4;
          case 5:
            return PhysicalKeyboardKey.numpad5;
          case 6:
            return PhysicalKeyboardKey.numpad6;
          case 7:
            return PhysicalKeyboardKey.numpad7;
          case 8:
            return PhysicalKeyboardKey.numpad8;
          case 9:
            return PhysicalKeyboardKey.numpad9;
        }
      }
    }

    // 小键盘其他键
    switch (keyString) {
      case 'Num /':
        return PhysicalKeyboardKey.numpadDivide;
      case 'Num *':
        return PhysicalKeyboardKey.numpadMultiply;
      case 'Num -':
        return PhysicalKeyboardKey.numpadSubtract;
      case 'Num +':
        return PhysicalKeyboardKey.numpadAdd;
      case 'Num Enter':
        return PhysicalKeyboardKey.numpadEnter;
      case 'Num .':
        return PhysicalKeyboardKey.numpadDecimal;
    }

    debugPrint("[HotkeyService] 未知的键位字符串: '$keyString'");
    return null;
  }

  // 获取VideoPlayerState实例
  VideoPlayerState? _getVideoPlayerState() {
    final resolver = debugVideoStateResolver;
    if (resolver != null) {
      return resolver();
    }
    if (_context == null) {
      ////debugPrint('[HotkeyService] 上下文为空，无法获取VideoPlayerState');
      return null;
    }

    try {
      return Provider.of<VideoPlayerState>(_context!, listen: false);
    } catch (e) {
      ////debugPrint('[HotkeyService] 获取VideoPlayerState失败: $e');
      return null;
    }
  }

  // 热键处理函数
  void _handlePlayPause() {
    _playbackTarget?.togglePlayPause();
  }

  void _handleFullscreen() {
    final windowService = DesktopPlayerWindowService.instance;
    if (windowService.isPlayerDetached) {
      unawaited(windowService.toggleDetachedFullscreen());
      return;
    }
    _playbackTarget?.toggleFullscreen();
  }

  void _handleRewind() {
    if (_isShiftPressed() &&
        _isShiftShortcutConfigured(
          'previous_episode',
          PhysicalKeyboardKey.arrowLeft,
        )) {
      _handlePreviousEpisode();
      return;
    }
    _playbackTarget?.seekBackwardByStep();
  }

  void _handleForward() {
    if (_isShiftPressed() &&
        _isShiftShortcutConfigured(
          'next_episode',
          PhysicalKeyboardKey.arrowRight,
        )) {
      _handleNextEpisode();
      return;
    }
    _playbackTarget?.seekForwardByStep();
  }

  void _handleToggleDanmaku() {
    _playbackTarget?.toggleDanmakuVisible();
  }

  void _changePlaybackRate(double? delta) {
    final target = _playbackTarget;
    if (target == null || !target.hasVideo) return;
    final rate = delta == null
        ? 1.0
        : ((target.playbackRate * 10).round() + (delta * 10).round()) / 10;
    unawaited(target.setPlaybackRate(rate));
  }

  void _handleVolumeUp() {
    _playbackTarget?.increaseVolume();
  }

  void _handleVolumeDown() {
    _playbackTarget?.decreaseVolume();
  }

  void _handlePreviousEpisode() {
    _playbackTarget?.playPreviousEpisode();
  }

  void _handleNextEpisode() {
    _playbackTarget?.playNextEpisode();
  }

  void _handleSendDanmaku() {
    // 先检查是否已经有弹幕对话框在显示
    final dialogManager = DanmakuDialogManager();

    // 如果已经在显示弹幕对话框，则关闭它，否则显示新对话框
    if (!dialogManager.handleSendDanmakuHotkey()) {
      // 对话框未显示，显示新对话框
      _playbackTarget?.showSendDanmakuDialog();
    }
  }

  void _handleSkip() {
    _playbackTarget?.skip();
  }

  void _handleStepForward() {
    _playbackTarget?.stepForward();
  }

  void _handleStepBackward() {
    _playbackTarget?.stepBackward();
  }

  void _handleResizeToVideo() {
    final windowService = DesktopPlayerWindowService.instance;
    if (windowService.isPlayerDetached) {
      unawaited(windowService.resizeDetachedWindowToVideo());
      return;
    }
    _playbackTarget?.resizeWindowToVideoSize();
  }

  void _handleTogglePictureInPicture() {
    final windowService = DesktopPlayerWindowService.instance;
    if (!DesktopPlayerWindowService.isFeatureEnabled) return;

    if (windowService.isPlayerDetached) {
      debugPrint('[HotkeyService] 切换画中画: 当前播放器已在独立窗口');
      unawaited(windowService.togglePictureInPicture());
      return;
    }

    final context = _context;
    final videoState = _getVideoPlayerState();
    if (context == null || videoState == null || !videoState.hasVideo) return;
    debugPrint('[HotkeyService] 切换画中画: 从主窗口拆离并进入画中画');
    unawaited(
      windowService.detachAndEnterPictureInPicture(context, videoState),
    );
  }

  void _handleToggleDetachedPlayer() {
    final windowService = DesktopPlayerWindowService.instance;
    if (!DesktopPlayerWindowService.isFeatureEnabled) return;

    if (windowService.isPlayerDetached) {
      debugPrint('[HotkeyService] 切换独立窗口: 将播放器移回主窗口');
      unawaited(windowService.returnPlayerToMain());
      return;
    }

    final context = _context;
    final videoState = _getVideoPlayerState();
    if (context == null || videoState == null || !videoState.hasVideo) return;
    debugPrint('[HotkeyService] 切换独立窗口: 将播放器移入独立窗口');
    unawaited(windowService.detachPlayer(context, videoState));
  }

  // 注册快进热键，支持长按倍速
  void _registerForwardHotkeyWithLongPressSync() {
    final keyString = _shortcuts['forward'];
    if (keyString == null || keyString.isEmpty) {
      return;
    }

    final keyInfo = _parseKeyString(keyString);
    if (keyInfo == null) {
      return;
    }

    final hotKey = HotKey(
      key: keyInfo.keyCode,
      modifiers: keyInfo.modifiers,
      scope: HotKeyScope.inapp,
    );
    unawaited(
      _hotkeys.register(
        hotKey,
        keyDownHandler: (HotKey hotKey) {
          if (_shouldBlockHotkey()) {
            return;
          }
          _handleForwardKeyDown();
        },
        // keyUp 不检查 block：无论当前处于什么状态都必须复位长按/倍速，
        // 否则退出播放页后再松手会导致倍速无法恢复。
        keyUpHandler: (HotKey hotKey) {
          _handleForwardKeyUp();
        },
      ).catchError((Object error) {
        debugPrint('[HotkeyService] 注册快进热键失败: $error');
      }),
    );
    _registeredHotkeys.add(hotKey);
  }

  void _handleForwardKeyDown() {
    if (_shouldBlockHotkey()) {
      return;
    }
    _isForwardKeyPressed = true;

    // 取消之前的计时器
    _longPressTimer?.cancel();

    // 启动长按检测计时器
    _longPressTimer =
        Timer(const Duration(milliseconds: _longPressThreshold), () {
      // 计时期间可能已离开播放器作用域或聚焦输入框：此时不得再进入倍速。
      if (_isForwardKeyPressed && !_isSpeedBoostActive && _shouldRegisterNow() && !_shouldBlockHotkey()) {
        _startSpeedBoost();
      }
    });
  }

  void _handleForwardKeyUp() {
    // 无论是否 block，倍速和按键状态必须先重置，
    // 否则 keyUp 被 block 吞掉时会导致倍速卡住不恢复。
    _isForwardKeyPressed = false;

    // 取消长按计时器
    _longPressTimer?.cancel();
    _longPressTimer = null;

    if (_isSpeedBoostActive) {
      // 如果正在倍速播放，停止倍速
      _stopSpeedBoost();
      // 倍速已停止，不再执行快进
      return;
    }

    // block 检查仅影响"短按快进"逻辑（倍速已在上面的分支中处理）
    if (_shouldBlockHotkey()) {
      return;
    }
    // 如果没有触发倍速（短按），执行快进
    _handleForward();
  }

  void _cancelForwardKey() {
    _isForwardKeyPressed = false;
    _longPressTimer?.cancel();
    if (_isSpeedBoostActive) _stopSpeedBoost();
  }

  void _startSpeedBoost() {
    final target = _playbackTarget;
    if (target == null) {
      return;
    }
    _isSpeedBoostActive = true;
    target.startSpeedBoost();
  }

  void _stopSpeedBoost() {
    // 先复位本地状态，确保即使播放器已被释放也不会卡在倍速标志上。
    _isSpeedBoostActive = false;
    _playbackTarget?.stopSpeedBoost();
  }

  void _handleEscape() {
    if (_shouldBlockHotkey()) {
      return;
    }
    final windowService = DesktopPlayerWindowService.instance;
    final detachedWindow = windowService.activeWindow;
    if (windowService.isPlayerDetached &&
        detachedWindow != null &&
        detachedWindow.isFullscreen) {
      unawaited(detachedWindow.setFullscreen(false));
      return;
    }
    final target = _playbackTarget;
    if (target != null && target.isFullscreen) {
      target.toggleFullscreen();
    }
  }

  // 更新快捷键
  bool isValidShortcut(String value) => _parseKeyString(value) != null;

  Future<void> updateShortcut(String action, String shortcut) async {
    _shortcuts[action] = shortcut;
    await saveShortcuts();
    // 作用域门控在协调流程内部：在快捷键设置页等非播放器上下文中
    // 不会注册（避免吞键），回到播放器时会以新配置重新注册。
    await _reconcile();
    notifyListeners(); // 通知监听者
  }

  // 获取所有快捷键配置
  Map<String, String> get allShortcuts => Map.unmodifiable(_shortcuts);

  // 获取指定动作的快捷键文本
  String getShortcutText(String action) {
    return _shortcuts[action] ?? '';
  }

  // 格式化动作和快捷键
  String formatActionWithShortcut(String action, String shortcut) {
    return '$action ($shortcut)';
  }

  // 清理资源
  @override
  Future<void> dispose() async {
    _initialized = false;
    _registrationGeneration++;
    _focusListenerAttached = false;
    FocusManager.instance.removeListener(_handlePrimaryFocusChanged);
    _resetTransientKeyState();
    _registeredHotkeys.clear();
    if (_supportsHotkeys) {
      await _hotkeys.unregisterAll();
    }
    super.dispose();
  }

  // ──── 测试钩子 ────

  @visibleForTesting
  int get debugRegisteredHotkeyCount => _registeredHotkeys.length;

  @visibleForTesting
  int get debugActiveHandlerCount => _hotkeys._handlers.length;

  @visibleForTesting
  bool get debugIsEditableTextFocused => _isEditableTextFocused();

  @visibleForTesting
  bool get debugSpeedBoostActive => _isSpeedBoostActive;

  @visibleForTesting
  bool get debugForwardKeyPressed => _isForwardKeyPressed;


  /// 允许测试注入 [VideoPlayerState] 解析器，避免构造真实播放器。
  /// 仅用于需要真实 [VideoPlayerState] 的窗口操作；一般热键动作请用
  /// [debugPlaybackTargetResolver]。
  @visibleForTesting
  VideoPlayerState? Function()? debugVideoStateResolver;

  /// 允许测试注入播放器操作替身（见 [HotkeyPlaybackTarget]）。
  @visibleForTesting
  HotkeyPlaybackTarget? Function()? debugPlaybackTargetResolver;

  HotkeyPlaybackTarget? get _playbackTarget {
    final resolver = debugPlaybackTargetResolver;
    if (resolver != null) {
      return resolver();
    }
    final state = _getVideoPlayerState();
    return state == null ? null : _VideoPlayerStateTarget(state);
  }

  /// 将服务恢复到未初始化的干净状态，供测试隔离使用。
  @visibleForTesting
  void debugResetForTest() {
    _unregisterHotkeysSync();
    _playerHotkeysAllowed = false;
    _initialized = false;
    _isLargeScreenModeActive = false;
    _reconcileInFlight = false;
    _reconcilePending = false;
    _longPressTimer?.cancel();
    _longPressTimer = null;
    _isForwardKeyPressed = false;
    _isSpeedBoostActive = false;
    _overlayCount = 0;
    _context = null;
    debugVideoStateResolver = null;
    debugPlaybackTargetResolver = null;
  }
}

/// The plugin consumes a matching key even when its callback returns early.
/// Check ownership before handling the event, so editors keep the key itself.
class _InAppHotkeys {
  _InAppHotkeys({required this.blocked, required this.cancelPressed});

  final bool Function() blocked;
  final VoidCallback cancelPressed;
  final _handlers = <HotKey, ({HotKeyHandler? down, HotKeyHandler? up})>{};
  final _pressed = <PhysicalKeyboardKey, List<HotKey>>{};
  bool _listening = false;

  Future<void> register(HotKey hotKey,
      {HotKeyHandler? keyDownHandler, HotKeyHandler? keyUpHandler}) async {
    _handlers[hotKey] = (down: keyDownHandler, up: keyUpHandler);
    if (!_listening) {
      HardwareKeyboard.instance.addHandler(_handle);
      _listening = true;
    }
  }

  Future<void> unregisterAll() async => clear();

  void clear() {
    if (_listening) {
      HardwareKeyboard.instance.removeHandler(_handle);
      _listening = false;
    }
    _handlers.clear();
    _pressed.clear();
    cancelPressed();
  }

  bool _handle(KeyEvent event) {
    if (blocked()) {
      if (_pressed.isNotEmpty) {
        _pressed.clear();
        cancelPressed();
      }
      return false;
    }
    if (event is KeyUpEvent) {
      final pressed = _pressed.remove(event.physicalKey);
      if (pressed == null) return false;
      for (final hotKey in pressed) {
        _handlers[hotKey]?.up?.call(hotKey);
      }
      return true;
    }
    if (event is KeyRepeatEvent) {
      return _pressed.containsKey(event.physicalKey);
    }
    if (event is! KeyDownEvent) return false;
    final physical = HardwareKeyboard.instance.physicalKeysPressed;
    final modifiers = HotKeyModifier.values
        .where((m) => m.physicalKeys.any(physical.contains))
        .toSet();
    final matches = _handlers.keys.where((hotKey) {
      final expected = hotKey.modifiers ?? const <HotKeyModifier>[];
      return event.logicalKey == hotKey.logicalKey &&
          modifiers.length == expected.length &&
          modifiers.every(expected.contains);
    }).toList();
    if (matches.isEmpty) return false;
    _pressed[event.physicalKey] = matches;
    for (final hotKey in matches) {
      _handlers[hotKey]?.down?.call(hotKey);
    }
    return true;
  }
}

// 用于存储键位信息的辅助类
class _KeyInfo {
  final PhysicalKeyboardKey keyCode;
  final List<HotKeyModifier> modifiers;

  _KeyInfo(this.keyCode, this.modifiers);
}

/// 热键服务依赖的播放器操作集合。
///
/// 不直接依赖 [VideoPlayerState] 的原因：其 `hotkeysSuppressed`、`startSpeedBoost`
/// 等成员是 `VideoPlayerStateXxx` 扩展方法，`implements` 或子类都无法覆盖，
/// 测试无法注入替身。这里抽出最小接口，生产实现转调真实状态。
@visibleForTesting
abstract class HotkeyPlaybackTarget {
  bool get hasVideo;
  bool get isFullscreen;
  bool get hotkeysSuppressed;
  double get playbackRate;

  void togglePlayPause();
  Future<void> toggleFullscreen();
  void seekBackwardByStep();
  void seekForwardByStep();
  void toggleDanmakuVisible();
  Future<void> setPlaybackRate(double rate);
  void increaseVolume();
  void decreaseVolume();
  Future<void> playPreviousEpisode();
  Future<void> playNextEpisode();
  Future<void> showSendDanmakuDialog();
  void skip();
  void stepForward();
  void stepBackward();
  Future<void> resizeWindowToVideoSize();
  void startSpeedBoost();
  void stopSpeedBoost();
}

class _VideoPlayerStateTarget implements HotkeyPlaybackTarget {
  const _VideoPlayerStateTarget(this._state);

  final VideoPlayerState _state;

  @override
  bool get hasVideo => _state.hasVideo;

  @override
  bool get isFullscreen => _state.isFullscreen;

  @override
  bool get hotkeysSuppressed => _state.hotkeysSuppressed;

  @override
  double get playbackRate => _state.playbackRate;

  @override
  void togglePlayPause() => _state.togglePlayPause();

  @override
  Future<void> toggleFullscreen() => _state.toggleFullscreen();

  @override
  void seekBackwardByStep() => _state.seekBackwardByStep();

  @override
  void seekForwardByStep() => _state.seekForwardByStep();

  @override
  void toggleDanmakuVisible() => _state.toggleDanmakuVisible();

  @override
  Future<void> setPlaybackRate(double rate) => _state.setPlaybackRate(rate);

  @override
  void increaseVolume() => _state.increaseVolume();

  @override
  void decreaseVolume() => _state.decreaseVolume();

  @override
  Future<void> playPreviousEpisode() => _state.playPreviousEpisode();

  @override
  Future<void> playNextEpisode() => _state.playNextEpisode();

  @override
  Future<void> showSendDanmakuDialog() => _state.showSendDanmakuDialog();

  @override
  void skip() => _state.skip();

  @override
  void stepForward() => _state.stepForward();

  @override
  void stepBackward() => _state.stepBackward();

  @override
  Future<void> resizeWindowToVideoSize() => _state.resizeWindowToVideoSize();

  @override
  void startSpeedBoost() => _state.startSpeedBoost();

  @override
  void stopSpeedBoost() => _state.stopSpeedBoost();
}
