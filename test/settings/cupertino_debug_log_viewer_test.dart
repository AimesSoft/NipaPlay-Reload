import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show MaterialApp;
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/services/debug_log_service.dart';
import 'package:nipaplay/themes/cupertino/widgets/cupertino_debug_log_viewer_sheet.dart';
import 'package:nipaplay/providers/bottom_bar_provider.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _message = '视频已打开';
const _tag = 'VideoPlayer.Platform.ExtendedPlaybackMetadataProcessor';

Future<void> _open(WidgetTester tester,
    {double width = 390,
    double scale = 1,
    Brightness brightness = Brightness.light}) async {
  SharedPreferences.setMockInitialValues({});
  addTearDown(tester.view.reset);
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = Size(width, 1100);
  DebugLogService()
    ..clearLogs()
    ..addLog(_message, tag: _tag)
    ..addError('解码失败', tag: _tag);
  await tester.pumpWidget(ChangeNotifierProvider(
      create: (_) => BottomBarProvider(),
      child: MaterialApp(
        builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: CupertinoTheme(
              data: CupertinoThemeData(brightness: brightness),
              child: child!,
            )),
        home: const CupertinoDebugLogViewerSheet(),
      )));
  await tester.pumpAndSettle();
}

void main() {
  for (final brightness in Brightness.values) {
    testWidgets('日志正文遵循 $brightness 的系统标签颜色', (tester) async {
      await _open(tester, brightness: brightness);
      final message = find.text(_message);
      final body = tester.widget<Text>(message);
      expect(
          body.style?.color,
          CupertinoDynamicColor.resolve(
              CupertinoColors.label, tester.element(message)));
    });
  }

  for (final scale in [1.0, 1.6, 2.0]) {
    testWidgets('320 点宽 $scale 倍字号可查看时间、级别和日志详情', (tester) async {
      await _open(tester, width: 320, scale: scale);
      expect(tester.takeException(), isNull);
      expect(tester.getSize(find.text('显示时间戳')).height, lessThan(26 * scale));
      await tester.ensureVisible(find.text('解码失败'));
      expect(find.text('ERROR'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('自动滚动能跟上连续写入的变高日志', (tester) async {
    await _open(tester);
    await tester.tap(find.byType(CupertinoSwitch).last);
    await tester.pumpAndSettle();
    final logs = DebugLogService();
    for (var i = 0; i < 40; i++) {
      logs.addLog('第$i条' * (i < 20 ? 1 : 36));
      await tester.pump(const Duration(milliseconds: 16));
    }
    logs.addError('最终行');
    await tester.pumpAndSettle();
    expect(find.text('最终行').hitTestable(), findsOneWidget);
  });

  testWidgets('选择长标签后能搜索并在日志被清理后重置', (tester) async {
    await _open(tester, width: 320);
    await tester.tap(find.text('标签：全部'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(_tag).last);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('标签：$_tag'), findsOneWidget);
    await tester.enterText(find.byType(EditableText), '打开');
    await tester.pumpAndSettle();
    expect(find.text('显示 1 条 / 共 3 条'), findsOneWidget);
    DebugLogService().clearLogs();
    await tester.pumpAndSettle();
    expect(find.text('标签：全部'), findsOneWidget);
    expect(find.text('显示 0 条 / 共 1 条'), findsOneWidget);
  });
}
