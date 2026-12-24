import 'dart:async';

import 'package:flutter/cupertino.dart' show CupertinoIcons;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/app/app_display_surface.dart';
import 'package:nipaplay/app/app_display_surface_scope.dart';
import 'package:nipaplay/media_library/adaptive_media_library_primitives.dart';
import 'package:nipaplay/providers/appearance_settings_provider.dart';
import 'package:nipaplay/providers/bottom_bar_provider.dart';
import 'package:nipaplay/services/danmaku_matching_service.dart';
import 'package:nipaplay/themes/nipaplay/widgets/send_danmaku_dialog.dart';
import 'package:nipaplay/utils/danmaku_dialog_manager.dart';
import 'package:nipaplay/utils/hotkey_service.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Sender implements DanmakuMatchingService {
  final reply = Completer<Map<String, dynamic>>();
  final calls = <({int episode, double time, String text})>[];

  @override
  Future<Map<String, dynamic>> sendDanmaku({
    required int episodeId,
    required double time,
    required int mode,
    required int color,
    required String comment,
  }) {
    calls.add((episode: episodeId, time: time, text: comment));
    return reply.future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  final manager = DanmakuDialogManager();
  const caller = Text('Player');
  late GlobalKey<NavigatorState> root;
  late GlobalKey<NavigatorState> nested;
  late int closed;

  Future<void> buildPlayer(WidgetTester tester,
      {AppDisplaySurface surface = AppDisplaySurface.desktopTablet}) async {
    SharedPreferences.setMockInitialValues({});
    root = GlobalKey<NavigatorState>();
    nested = GlobalKey<NavigatorState>();
    closed = 0;
    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => AppearanceSettingsProvider()),
        ChangeNotifierProvider(create: (_) => BottomBarProvider()),
      ],
      child: MaterialApp(
        navigatorKey: root,
        home: AppDisplaySurfaceScope(
          surface: surface,
          child: Navigator(
            key: nested,
            onGenerateRoute: (_) => MaterialPageRoute<void>(
              builder: (_) => const Scaffold(body: Text('Home')),
            ),
          ),
        ),
      ),
    ));
    nested.currentState!.push(
        MaterialPageRoute<void>(builder: (_) => const Scaffold(body: caller)));
    await tester.pumpAndSettle();
  }

  Future<void> open(WidgetTester tester, {bool explicitClose = false}) =>
      manager.showSendDanmakuDialog(
        context: tester.element(find.byWidget(caller)),
        episodeId: 22,
        currentTime: 3.25,
        onDanmakuSent: (_) {},
        onDialogClosed: () => closed++,
        disableBackgroundDismiss: explicitClose,
      );

  for (final surface in AppDisplaySurface.values) {
    testWidgets('close action dismisses the $surface form only',
        (tester) async {
      await buildPlayer(tester, surface: surface);
      final dialog = open(tester, explicitClose: true);
      await tester.pumpAndSettle();
      expect(find.byType(SendDanmakuDialogContent), findsOneWidget);
      final close = surface == AppDisplaySurface.phone
          ? find.byIcon(CupertinoIcons.xmark)
          : find.text('关闭');
      await tester.ensureVisible(close);
      await tester.tap(close);
      await tester.pumpAndSettle();
      expect(closed, 1);
      await dialog;
      expect(find.byType(SendDanmakuDialogContent), findsNothing);
      expect(nested.currentState!.canPop(), isTrue);
      expect(find.byWidget(caller), findsOneWidget);
    });
  }

  testWidgets('a second shortcut before the first frame cancels only the form',
      (tester) async {
    await buildPlayer(tester);
    final dialog = open(tester);
    expect(manager.handleSendDanmakuHotkey(), isTrue);
    manager.closeCurrentDialog();
    await tester.pumpAndSettle();
    expect(closed, 1);
    await dialog;
    expect(manager.handleSendDanmakuHotkey(), isFalse);
    expect(nested.currentState!.canPop(), isTrue);
    expect(find.byWidget(caller), findsOneWidget);
  });

  testWidgets('a covered dialog never closes another route', (tester) async {
    await buildPlayer(tester);
    final dialog = open(tester);
    await tester.pumpAndSettle();
    root.currentState!.push(MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('Second page'))));
    await tester.pumpAndSettle();
    manager.closeCurrentDialog();
    await tester.pumpAndSettle();
    expect(closed, 0);
    expect(find.text('Second page'), findsOneWidget);
    root.currentState!.pop();
    await tester.pumpAndSettle();
    expect(manager.handleSendDanmakuHotkey(), isTrue);
    await tester.pumpAndSettle();
    expect(closed, 1);
    await dialog;
    expect(nested.currentState!.canPop(), isTrue);
  });

  testWidgets('typing in the form never triggers the close shortcut',
      (tester) async {
    await buildPlayer(tester);
    final dialog = open(tester);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText).first, '仍在输入');
    await tester.pump();
    expect(manager.handleSendDanmakuHotkey(), isTrue);
    await tester.pumpAndSettle();
    expect(find.text('仍在输入'), findsOneWidget);
    expect(closed, 0);
    manager.closeCurrentDialog();
    await tester.pumpAndSettle();
    expect(closed, 1);
    await dialog;
    expect(nested.currentState!.canPop(), isTrue);
  });

  for (final surface in [
    AppDisplaySurface.phone,
    AppDisplaySurface.desktopTablet
  ]) {
    testWidgets('send stays reachable above the keyboard on $surface',
        (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(350, 620);
      tester.view.viewInsets = const FakeViewPadding(bottom: 260);
      tester.platformDispatcher.textScaleFactorTestValue = 1.6;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await buildPlayer(tester, surface: surface);
      final dialog = open(tester);
      await tester.pumpAndSettle();
      final button = find.byType(AdaptiveMediaActionButton);
      final ancestors =
          find.ancestor(of: button, matching: find.byType(Scrollable));
      expect(ancestors, findsOneWidget);
      final scroll = tester.state<ScrollableState>(ancestors);
      scroll.position.jumpTo(scroll.position.maxScrollExtent);
      await tester.pumpAndSettle();
      final rect = tester.getRect(button);
      expect(rect.top, greaterThan(30));
      expect(rect.bottom, lessThanOrEqualTo(360));
      expect(rect.left, greaterThanOrEqualTo(0));
      expect(rect.right, lessThanOrEqualTo(350));
      expect(tester.takeException(), isNull);
      manager.closeCurrentDialog();
      await tester.pumpAndSettle();
      await dialog;
    });
  }

  testWidgets('the send action fits on a 720p desktop without scrolling',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 720);
    addTearDown(tester.view.reset);
    await buildPlayer(tester);
    final dialog = open(tester);
    await tester.pumpAndSettle();
    final button = find.byType(AdaptiveMediaActionButton);
    final area = find.ancestor(of: button, matching: find.byType(Scrollable));
    expect(tester.getBottomLeft(button).dy,
        lessThanOrEqualTo(tester.getBottomLeft(area).dy));
    manager.closeCurrentDialog();
    await tester.pumpAndSettle();
    await dialog;
  });

  testWidgets('custom colors allow a pasted # and stay in sync with presets',
      (tester) async {
    await buildPlayer(tester);
    final dialog = open(tester);
    await tester.pumpAndSettle();
    final hex = find.byType(EditableText).last;
    final form = tester.state<SendDanmakuDialogContentState>(
      find.byType(SendDanmakuDialogContent),
    );
    await tester.enterText(hex, '#a12BDF');
    await tester.pump();
    expect(form.selectedColor.toARGB32(), 0xffa12bdf);
    final red = find.bySemanticsLabel('颜色 #FE0502');
    await tester.ensureVisible(red);
    await tester.pumpAndSettle();
    await tester.tap(red);
    await tester.pumpAndSettle();
    expect(form.selectedColor.toARGB32(), 0xfffe0502);
    expect(tester.widget<EditableText>(hex).controller.text, isEmpty);
    manager.closeCurrentDialog();
    await tester.pumpAndSettle();
    await dialog;
  });

  for (final action in [
    'send',
    'covered',
    'switched',
    'stale',
    'closed',
    'reject',
    'echo failure',
  ]) {
    testWidgets('one local echo per acknowledgement ($action)', (tester) async {
      await buildPlayer(tester);
      final sender = _Sender();
      final received = <Map<String, dynamic>>[];
      var current = action != 'stale';
      root.currentState!.push(MaterialPageRoute<bool>(
        builder: (_) => Scaffold(
            body: SingleChildScrollView(
                child: SendDanmakuDialogContent(
          episodeId: 83,
          currentTime: 4.125,
          service: sender,
          isCurrentEpisode: () => current,
          onDanmakuSent: (value) {
            if (action == 'echo failure') throw StateError('Local failure');
            received.add(value);
          },
        ))),
      ));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText).first, '  测试  ');
      await tester.pump();
      final send = tester
          .widget<AdaptiveMediaActionButton>(
              find.byType(AdaptiveMediaActionButton))
          .onPressed!;
      send();
      if (action != 'stale') send();
      await tester.pump();
      if (action == 'stale') {
        expect(sender.calls, isEmpty);
      } else {
        expect(sender.calls, [(episode: 83, time: 4.125, text: '测试')]);
      }
      if (action == 'covered') {
        root.currentState!.push(MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('Cover'))));
        await tester.pump(const Duration(milliseconds: 400));
      }
      if (action == 'closed') root.currentState!.pop();
      if (action == 'switched') current = false;
      sender.reply.complete({
        'success': action != 'reject',
        'danmaku': {'content': '测试', 'time': 4.125},
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      if (action == 'covered') {
        expect(find.text('Cover'), findsOneWidget);
        root.currentState!.pop();
      }
      if (action == 'reject') {
        expect(find.byType(AdaptiveMediaActionButton), findsOneWidget);
        expect(find.text('弹幕发送成功'), findsNothing);
        root.currentState!.pop();
      }
      await tester.pumpAndSettle();
      expect(
          received, hasLength(action == 'send' || action == 'covered' ? 1 : 0));
      expect(find.byType(SendDanmakuDialogContent), findsNothing);
      expect(find.byWidget(caller), findsOneWidget);
      expect(nested.currentState!.canPop(), isTrue);
      expect(tester.takeException(), isNull);
    });
  }

  for (final surface in [
    AppDisplaySurface.phone,
    AppDisplaySurface.desktopTablet
  ]) {
    testWidgets('replacing the navigator releases the $surface dialog',
        (tester) async {
      await buildPlayer(tester, surface: surface);
      final dialog = open(tester);
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      expect(manager.handleSendDanmakuHotkey(), isFalse);
      expect(closed, 1);
      expect(HotkeyService.hasActiveOverlay, isFalse);
      await dialog;
    });
  }
}
