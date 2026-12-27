import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/player_menu/font_picker.dart';

void main() {
  for (final platform in [
    TargetPlatform.iOS,
    TargetPlatform.android,
    TargetPlatform.macOS
  ]) {
    testWidgets('$platform 清空字体库需要确认，取消不触发删除', (tester) async {
      var cleared = 0;
      String? message;
      tester.view.physicalSize = const Size(330, 530);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData(platform: platform),
        builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(1.3)),
            child: child!),
        home: Scaffold(
            body: Builder(
                builder: (context) => TextButton(
                      child: const Text('清空字体库'),
                      onPressed: () async {
                        message =
                            await clearPlayerFontLibrary(context, () async {
                          cleared++;
                          return true;
                        });
                      },
                    ))),
      ));
      for (final confirm in [false, true]) {
        await tester.tap(find.text('清空字体库'));
        await tester.pumpAndSettle();
        expect(find.text('清空字体库？'), findsOneWidget);
        expect(find.textContaining('字幕和弹幕'), findsOneWidget);
        expect(cleared, 0);
        await tester.tap(find.text(confirm ? '清空' : '取消'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(cleared, confirm ? 1 : 0);
        expect(message, confirm ? '已清空字体库' : null);
      }
    });
  }
}
