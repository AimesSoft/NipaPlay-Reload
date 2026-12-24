import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/services/debug_log_service.dart';
import 'package:nipaplay/themes/nipaplay/pages/settings/debug_log_viewer_page.dart';
import 'package:nipaplay/themes/nipaplay/widgets/blur_dropdown.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> _open(WidgetTester tester,
    {double width = 930, double scale = 1.0, bool scroll = false}) async {
  SharedPreferences.setMockInitialValues({'debug_log_auto_scroll': scroll});
  addTearDown(tester.view.reset);
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = Size(width, 620);
  await tester.pumpWidget(MaterialApp(
    builder: (context, child) => MediaQuery(
      data:
          MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
      child: child!,
    ),
    home: const Scaffold(body: DebugLogViewerPage()),
  ));
  for (int i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  setUp(() => DebugLogService().clearLogs());

  testWidgets('没有新日志时终端停止请求下一帧', (tester) async {
    await _open(tester);
    expect(tester.takeException(), isNull);
    expect(tester.binding.hasScheduledFrame, isFalse);
    DebugLogService().addLog('播放视频', tag: '播放');
    await tester.pumpAndSettle(const Duration(milliseconds: 100),
        EnginePhase.sendSemanticsUpdate, const Duration(seconds: 2));
    expect(find.text('播放视频'), findsOneWidget);
    expect(find.text('显示 2/2 条'), findsOneWidget);
    final tags = tester
        .widgetList<BlurDropdown<String>>(find.byType(BlurDropdown<String>))
        .last;
    expect(tags.items.map((i) => i.value), contains('播放'));
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('自动滚动只跟随新日志，离开后停止', (tester) async {
    for (var i = 0; i < 24; i++) {
      DebugLogService().addLog('播放器输出 $i', tag: '视频');
    }
    await _open(tester, scroll: true);
    expect(tester.binding.hasScheduledFrame, isFalse);
    DebugLogService().addLog('最后一条');
    await tester.pumpAndSettle(const Duration(milliseconds: 100),
        EnginePhase.sendSemanticsUpdate, const Duration(seconds: 2));
    expect(find.text('最后一条').hitTestable(), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    DebugLogService().addLog('退出后');
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('自动滚动能跟上连续写入的变高日志', (tester) async {
    await _open(tester, scroll: true);
    final logs = DebugLogService();
    for (var i = 0; i < 40; i++) {
      logs.addLog('第$i条' * (i < 20 ? 1 : 36));
      await tester.pump(const Duration(milliseconds: 16));
    }
    logs.addError('最终行');
    await tester.pumpAndSettle();
    expect(find.text('最终行').hitTestable(), findsOneWidget);
  });

  for (final width in [320.0, 880.0]) {
    testWidgets('宽度 $width 的窗口显示长模块名称及大号文字', (tester) async {
      DebugLogService().addError('字幕文件读取失败', tag: 'VideoPlayer.' * 10);
      await _open(tester, width: width, scale: 1.6);
      expect(tester.takeException(), isNull);
      expect(find.text('字幕文件读取失败'), findsOneWidget);
    });
  }
}
