import 'package:adaptive_platform_ui/src/widgets/ios26/ios26_native_view_route_guard.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/providers/bottom_bar_provider.dart';
import 'package:nipaplay/themes/cupertino/widgets/cupertino_bottom_sheet.dart';
import 'package:provider/provider.dart';

void main() {
  testWidgets('二级设置页在根弹窗覆盖时移除原生控件，返回后恢复', (tester) async {
    final root = GlobalKey<NavigatorState>();
    final bar = BottomBarProvider();
    final visibility = <String, bool>{};
    Widget page(String name, BuildContext ctx) => Center(
          child: Builder(builder: (context) {
            visibility[name] = ios26NativeViewRouteIsCurrent(context);
            return Text(name);
          }),
        );
    await tester.pumpWidget(ChangeNotifierProvider.value(
        value: bar,
        child: CupertinoApp(
            navigatorKey: root,
            home: Builder(builder: (context) => page('home', context)))));
    CupertinoBottomSheet.showPage<void>(
      context: tester.element(find.text('home')),
      title: '设置',
      rootPageBuilder: (context) => page('settings', context),
    );
    await tester.pumpAndSettle();
    expect(visibility, {'home': false, 'settings': true});
    CupertinoBottomSheetPageNavigator.push<void>(
      tester.element(find.text('settings')),
      title: '开发者选项',
      builder: (context) => page('developer', context),
    );
    await tester.pumpAndSettle();
    expect(visibility['developer'], isTrue);
    for (var i = 0; i < 2; i++) {
      CupertinoBottomSheet.show<void>(
        context: tester.element(find.text('developer')),
        title: '终端输出',
        child: Builder(builder: (context) => page('logs', context)),
      );
      await tester.pumpAndSettle();
      expect(visibility['logs'], isTrue);
      expect(visibility['developer'], isFalse);
      expect(visibility['settings'], isFalse);
      expect(bar.isBottomBarVisible, isFalse);
      root.currentState!.pop();
      await tester.pumpAndSettle();
      expect(visibility['developer'], isTrue);
      expect(bar.isBottomBarVisible, isFalse);
    }
    Navigator.of(tester.element(find.text('developer'))).pop();
    await tester.pumpAndSettle();
    expect(visibility['settings'], isTrue);
    root.currentState!.pop();
    await tester.pumpAndSettle();
    expect(visibility['home'], isTrue);
    expect(bar.isBottomBarVisible, isTrue);
    expect(tester.takeException(), isNull);
  });
}
