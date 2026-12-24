import 'package:adaptive_platform_ui/src/style/sf_symbol.dart';
import 'package:adaptive_platform_ui/src/widgets/ios26/ios26_button.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const view = SizedBox.expand(key: ValueKey('native'));
  const button =
      IOS26Button(label: '选择', onPressed: null, size: IOS26ButtonSize.small);

  testWidgets('unbounded subtitle row gives UIKit a finite title and action',
      (tester) async {
    await tester.pumpWidget(const CupertinoApp(
        home: Row(children: [
      Expanded(child: Text('导入字体文件夹')),
      IOS26ButtonFrame(button: button, platformView: view),
    ])));
    final size = tester.getSize(find.byWidget(view));
    expect(size.width, inInclusiveRange(44, 120));
    expect(size.height, 28);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a covered route keeps the width of native buttons and symbols',
      (tester) async {
    for (final item in [
      button,
      const IOS26Button.sfSymbol(onPressed: null, sfSymbol: SFSymbol('folder')),
      const IOS26Button.child(onPressed: null, child: Text('打开')),
    ]) {
      Future<Size> measure(Widget? platform) async {
        await tester.pumpWidget(CupertinoApp(
            home: Row(children: [
          IOS26ButtonFrame(button: item, platformView: platform),
        ])));
        expect(tester.takeException(), isNull);
        final size = tester.getSize(find.byType(IOS26ButtonFrame));
        expect(size.width.isFinite, isTrue);
        expect(size.width, greaterThanOrEqualTo(28));
        if (platform != null) expect(tester.getSize(find.byWidget(view)), size);
        return size;
      }

      final initial = await measure(view);
      expect(await measure(null), initial);
      expect(await measure(view), initial);
    }
  });

  testWidgets('an expanded player action fills the available width',
      (tester) async {
    await tester.pumpWidget(const CupertinoApp(
        home: Center(
            child: SizedBox(
      width: 224,
      child: IOS26ButtonFrame(button: button, platformView: view),
    ))));
    expect(tester.getSize(find.byWidget(view)), const Size(224, 28));
    expect(tester.takeException(), isNull);
  });
}
