import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hotkey_manager/hotkey_manager.dart';
import 'package:nipaplay/utils/hotkey_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 只记录热键服务真正驱动的操作，避免构造真实播放器。
class _FakePlaybackTarget implements HotkeyPlaybackTarget {
  bool video = true;
  bool fullscreen = false;
  bool suppressed = false;
  double rate = 1.0;
  int boostStarts = 0;
  int boostStops = 0;
  int danmakuToggles = 0;
  int playPauseToggles = 0;

  @override
  bool get hasVideo => video;

  @override
  bool get isFullscreen => fullscreen;

  @override
  bool get hotkeysSuppressed => suppressed;

  @override
  double get playbackRate => rate;

  @override
  void togglePlayPause() {
    playPauseToggles++;
  }

  @override
  Future<void> toggleFullscreen() async {
    fullscreen = !fullscreen;
  }

  @override
  void seekBackwardByStep() {}

  @override
  void seekForwardByStep() {}

  @override
  void toggleDanmakuVisible() {
    danmakuToggles++;
  }

  @override
  Future<void> setPlaybackRate(double next) async {
    rate = next;
  }

  @override
  void increaseVolume() {}

  @override
  void decreaseVolume() {}

  @override
  Future<void> playPreviousEpisode() async {}

  @override
  Future<void> playNextEpisode() async {}

  @override
  Future<void> showSendDanmakuDialog() async {}

  @override
  void skip() {}

  @override
  void stepForward() {}

  @override
  void stepBackward() {}

  @override
  Future<void> resizeWindowToVideoSize() async {}

  @override
  void startSpeedBoost() {
    boostStarts++;
    rate = 2.0;
  }

  @override
  void stopSpeedBoost() {
    boostStops++;
    rate = 1.0;
  }
}

int _inAppHotkeyCount() => hotKeyManager.registeredHotKeyList
    .where((hotKey) => hotKey.scope == HotKeyScope.inapp)
    .length;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const methodChannel = MethodChannel('dev.leanflutter.plugins/hotkey_manager');
  const eventChannel =
      MethodChannel('dev.leanflutter.plugins/hotkey_manager_event');

  setUpAll(() {
    // inapp 注册不经过平台通道，但 unregisterAll 会调用原生注销通道；
    // 测试里用空实现保证其可用。
    messenger.setMockMethodCallHandler(methodChannel, (_) async => null);
    messenger.setMockMethodCallHandler(eventChannel, (_) async => null);
  });

  // 注意：TestWidgetsFlutterBinding 在每个 testWidgets 之间会调用
  // HardwareKeyboard.clearState()，把 hotkey_manager 构造时挂在
  // HardwareKeyboard 上的处理器一并清掉。因此这里必须把全部场景放在
  // 同一个 testWidgets 内分阶段执行，才能持续使用真实的按键事件。
  testWidgets(
    '热键作用域：输入框焦点、长按快进、注册竞态',
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
    (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final service = HotkeyService();

      Widget host({FocusNode? fieldFocus}) => MaterialApp(
            home: Scaffold(
              body: Column(
                children: [
                  const SizedBox(width: 0, height: 0),
                  if (fieldFocus != null) TextField(focusNode: fieldFocus),
                  const SizedBox(width: 0, height: 0),
                  const ElevatedButton(
                    onPressed: _noop,
                    child: Text('其他控件'),
                  ),
                ],
              ),
            ),
          );

      late _FakePlaybackTarget fake;

      /// 每个阶段开始前把服务与注册状态复位；键位先全部松开。
      Future<void> reset({FocusNode? fieldFocus}) async {
        await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyD);
        service.debugResetForTest();
        fake = _FakePlaybackTarget();
        service.debugPlaybackTargetResolver = () => fake;
        await tester.pumpWidget(const SizedBox());
        await tester.pump();
        await tester.pumpWidget(host(fieldFocus: fieldFocus));
      }

      Future<void> activatePlayer() async {
        await service.initialize(tester.element(find.byType(Scaffold)));
        service.setPlayerHotkeysAllowed(true);
        await tester.pump();
      }

      // ── 阶段 1：真实 TextField 焦点 ──────────────────────────────
      final fieldFocus = FocusNode(debugLabel: 'scope-test-field');
      addTearDown(fieldFocus.dispose);
      await reset(fieldFocus: fieldFocus);
      await activatePlayer();

      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      await tester.pump();

      expect(service.debugIsEditableTextFocused, isFalse);
      expect(service.debugRegisteredHotkeyCount, greaterThan(0));

      await tester.tap(find.byType(TextField));
      await tester.pump();

      expect(service.debugIsEditableTextFocused, isTrue,
          reason: '真实 TextField 获得焦点后应被识别为文本输入');
      expect(service.debugRegisteredHotkeyCount, 0);
      expect(_inAppHotkeyCount(), 0);

      // 输入框聚焦时按 D 不应触发弹幕开关（按键直达输入框）。
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyD);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyD);
      await tester.pump();
      expect(service.debugRegisteredHotkeyCount, 0);

      // 失焦后恢复注册。
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      await tester.pump();
      expect(service.debugIsEditableTextFocused, isFalse);
      expect(service.debugRegisteredHotkeyCount, greaterThan(0));
      expect(_inAppHotkeyCount(), service.debugRegisteredHotkeyCount);

      // ── 阶段 2：长按期间离开播放页 ──────────────────────────────
      await reset();
      await activatePlayer();

      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump(const Duration(milliseconds: 100));
      expect(service.debugForwardKeyPressed, isTrue,
          reason: '方向键应触发长按 handler');

      service.setPlayerHotkeysAllowed(false);
      await tester.pump();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);

      // 越过 800ms 长按阈值：不得再启动倍速。
      await tester.pump(const Duration(milliseconds: 900));
      expect(service.debugSpeedBoostActive, isFalse);
      expect(fake.boostStarts, 0);
      expect(fake.rate, 1.0);

      // ── 阶段 3：已进入倍速后离开播放页 ──────────────────────────
      await reset();
      await activatePlayer();

      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump(const Duration(milliseconds: 900));
      expect(service.debugSpeedBoostActive, isTrue);
      expect(fake.boostStarts, 1);
      expect(fake.rate, 2.0);

      // 仍按住时离开播放页：立即恢复原倍速。
      service.setPlayerHotkeysAllowed(false);
      expect(service.debugSpeedBoostActive, isFalse);
      expect(fake.boostStops, 1);
      expect(fake.rate, 1.0);

      // 之后松手不得导致重复或异常。
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(fake.boostStops, 1);
      expect(fake.rate, 1.0);

      // ── 阶段 4：注册过程中离开作用域 ────────────────────────────
      await reset();
      await service.initialize(tester.element(find.byType(Scaffold)));

      service.setPlayerHotkeysAllowed(true);
      service.setPlayerHotkeysAllowed(false);
      await tester.pump();
      await tester.pump();

      expect(service.debugRegisteredHotkeyCount, 0);
      expect(_inAppHotkeyCount(), 0);

      // ── 阶段 5：先进入作用域再完成初始化 ────────────────────────
      await reset();

      service.setPlayerHotkeysAllowed(true);
      await service.initialize(tester.element(find.byType(Scaffold)));
      await tester.pump();
      await tester.pump();

      expect(service.debugRegisteredHotkeyCount, greaterThan(0));
      expect(_inAppHotkeyCount(), service.debugRegisteredHotkeyCount);

      // 收尾：确保不残留注册。
      service.setPlayerHotkeysAllowed(false);
      await tester.pump();
      await hotKeyManager.unregisterAll();
    },
  );
}

void _noop() {}
