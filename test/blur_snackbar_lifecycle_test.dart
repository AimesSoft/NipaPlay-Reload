import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/themes/nipaplay/widgets/blur_snackbar.dart';

Future<BuildContext> _mount(WidgetTester tester) async {
  await tester.pumpWidget(const MaterialApp(home: Scaffold(body: SizedBox())));
  return tester.element(find.byType(Scaffold));
}

Future<void> _animate(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
  await tester.pump();
}

void main() {
  testWidgets('late callbacks and timers from a replaced message are harmless',
      (tester) async {
    final context = await _mount(tester);
    BlurSnackBar.show(context, 'first', duration: const Duration(seconds: 1));
    await _animate(tester);
    final oldClose =
        tester.widget<IconButton>(find.byType(IconButton)).onPressed!;
    BlurSnackBar.show(context, 'second', duration: const Duration(seconds: 3));
    await _animate(tester);
    oldClose();
    await _animate(tester);
    expect(tester.takeException(), isNull);
    expect(find.text('first'), findsNothing);
    expect(find.text('second'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    await _animate(tester);
    expect(find.text('second'), findsNothing);
  });

  testWidgets('an action can replace its message and runs only once',
      (tester) async {
    final context = await _mount(tester);
    var presses = 0;
    BlurSnackBar.show(context, 'first', actionText: '重试', onAction: () {
      presses++;
      BlurSnackBar.show(context, 'second');
    });
    await _animate(tester);
    final press = tester.widget<TextButton>(find.byType(TextButton)).onPressed!;
    press();
    press();
    await _animate(tester);
    expect(presses, 1);
    expect(find.text('second'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await _animate(tester);
  });

  testWidgets('disposing an overlay during entry releases its ticker and delay',
      (tester) async {
    final context = await _mount(tester);
    BlurSnackBar.show(context, 'brief', duration: const Duration(days: 1));
    await tester.pump();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets('the keyboard never covers feedback or its action',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(375, 720);
    tester.view.viewInsets = const FakeViewPadding(bottom: 280);
    addTearDown(tester.view.reset);
    final context = await _mount(tester);
    BlurSnackBar.show(context, '登录失败', actionText: '再试一次', onAction: () {});
    await _animate(tester);
    expect(tester.getBottomRight(find.text('再试一次')).dy, lessThanOrEqualTo(440));
    await tester.tap(find.byIcon(Icons.close));
    await _animate(tester);
    expect(find.text('登录失败'), findsNothing);
  });

  testWidgets('a burst before the first frame only shows the newest message',
      (tester) async {
    final context = await _mount(tester);
    for (var i = 0; i < 100; i++) {
      BlurSnackBar.show(context, 'burst $i');
    }
    await _animate(tester);
    expect(find.textContaining('burst'), findsOneWidget);
    expect(find.text('burst 99'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    await _animate(tester);
    expect(find.textContaining('burst'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('large fonts and localized actions fit a narrow screen',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 580);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: const TextScaler.linear(2.0)),
          child: child!),
      home: const Scaffold(),
    ));
    final context = tester.element(find.byType(Scaffold));
    const message = '本地弹幕已加载，当前已暂停播放';
    const action = 'Rate and comment';
    var pressed = false;
    BlurSnackBar.show(context, message, actionText: action, onAction: () {
      pressed = true;
    });
    await _animate(tester);
    expect(tester.takeException(), isNull);
    expect(tester.getSize(find.text(message)).width, greaterThan(60));
    expect(tester.getBottomRight(find.byIcon(Icons.close)).dx, lessThan(320));
    await tester.tap(find.text(action));
    await _animate(tester);
    expect(pressed, isTrue);
  });

  testWidgets('a closing animation cannot steal a newer action',
      (tester) async {
    final context = await _mount(tester);
    var second = 0;
    BlurSnackBar.show(context, 'first');
    await _animate(tester);
    await tester.tap(find.byIcon(Icons.close));
    await tester.pump(const Duration(milliseconds: 60));
    BlurSnackBar.show(context, 'second', actionText: '继续', onAction: () {
      second++;
    });
    await _animate(tester);
    expect(find.text('second'), findsOneWidget);
    await tester.tap(find.text('继续'));
    await _animate(tester);
    expect(second, 1);
    expect(find.text('second'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
