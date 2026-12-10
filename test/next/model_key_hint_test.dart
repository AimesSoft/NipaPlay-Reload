import 'package:flutter/material.dart' show Material, MaterialApp;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/next/ui/dev/fake_settings.dart';
import 'package:nipaplay/next/ui/settings/controls.dart';
import 'package:nipaplay/next/ui/settings/registry_rows.dart';
import 'package:nipaplay/next/ui/settings/section_host.dart';
import 'package:nipaplay/next/ui/widgets/sheet.dart';
import 'package:nipaplay/next/ui_data/host_settings.dart';

/// A model key is kept per provider and address (#1178): the form says a key
/// is saved only for the provider and address it was saved under, and says
/// why 测试连接 waits while the form has unsaved changes.
void main() {
  Future<SettingsModel> show(WidgetTester tester) async {
    final data = FakeSettings();
    data.host.runtime = UiAgentRuntimeKind.codex;
    final model = SettingsModel(data);
    await tester.runAsync(model.load);
    await tester.pumpWidget(MaterialApp(
      home: Material(
        child: Stack(children: [
          SingleChildScrollView(
            child: SizedBox(
              width: 900,
              child: NipaSection(
                  data: data,
                  model: model,
                  onShow: (_) {},
                  more: false,
                  onMore: () {}),
            ),
          ),
          const NextSheetLayer(),
        ]),
      ),
    ));
    await tester.pump(const Duration(milliseconds: 100));
    return model;
  }

  Finder keyFields() =>
      find.byWidgetPredicate((w) => w is LiveTextField && w.obscure);
  Finder addressFields() =>
      find.byWidgetPredicate((w) => w is LiveTextField && w.hint == 'https://');
  Future<void> type(WidgetTester tester, Finder field, String text) async {
    await tester.enterText(
        find.descendant(of: field, matching: find.byType(EditableText)), text);
    await tester.pump();
  }

  testWidgets('the form says 已保存 only for the saved provider and address',
      (tester) async {
    final model = await show(tester);
    String? hint() => tester.widget<LiveTextField>(keyFields().first).hint;

    // Saved as https://api.deepseek.com/; the form shows it as saved.
    expect(hint(), '已保存');
    expect(find.text('保存后再测试连接'), findsNothing);

    await type(tester, addressFields().first, 'https://relay.example/v1');
    expect(hint(), '这个提供方和地址还没有密钥');
    expect(find.text('保存后再测试连接'), findsOneWidget);

    // Another saved service's provider and address have their own key.
    await type(tester, addressFields().first, 'https://openrouter.ai/api/v1');
    final provider = find.byWidgetPredicate(
        (w) => w is LiveTextField && w.hint == 'DeepSeek、智谱、中转…');
    await type(tester, provider.first, 'OpenRouter');
    expect(hint(), '已保存');

    // Back to the saved one, written without the trailing slash.
    await type(tester, provider.first, 'DeepSeek');
    await type(tester, addressFields().first, 'https://api.deepseek.com');
    expect(hint(), '已保存');
    model.dispose();
  });

  testWidgets('the service sheet updates the hint while typing, keeping focus',
      (tester) async {
    final model = await show(tester);
    final edit = find.text('编辑').first;
    await tester.ensureVisible(edit);
    await tester.tap(edit);
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('编辑服务'), findsOneWidget);
    String? hint() => tester.widget<LiveTextField>(keyFields().last).hint;
    expect(hint(), '已保存');

    final address = addressFields().last;
    EditableText editable() => tester.widget<EditableText>(
        find.descendant(of: address, matching: find.byType(EditableText)));
    final saved = editable().controller.text;
    await type(tester, address, 'https://relay.example/v1');
    expect(hint(), '这个提供方和地址还没有密钥');
    expect(editable().focusNode.hasFocus, isTrue);
    expect(editable().controller.text, 'https://relay.example/v1');

    await type(tester, address, saved);
    expect(hint(), '已保存');
    model.dispose();
  });
}
