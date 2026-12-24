import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/services/debug_log_service.dart';
import 'package:nipaplay/widgets/debug_log_scroll_controller.dart';

class _Viewer {
  final logs = DebugLogService.forTesting();
  late final view = DebugLogView(logs);
  final scroll = DebugLogScrollController();
  final built = <String>{};
  var _index = 0;

  void add(int count) {
    for (var i = 0; i < count; i++) {
      logs.addLog('Row ${_index++}');
    }
  }

  void dispose() {
    logs.dispose();
    scroll.dispose();
  }

  Widget build() => MaterialApp(
        home: NotificationListener<ScrollNotification>(
          onNotification: scroll.onScroll,
          child: ListenableBuilder(
            listenable: logs,
            builder: (context, _) {
              final window = scroll.window(view.entries());
              return CustomScrollView(
                controller: scroll,
                center: window.center,
                anchor: window.anchor,
                slivers: [
                  const SliverToBoxAdapter(
                      child: SizedBox(height: 90, child: Text('Toolbar'))),
                  ...window.slivers((_, entry) {
                    built.add(entry.message);
                    return SizedBox(height: 56, child: Text(entry.message));
                  }),
                ],
              );
            },
          ),
        ),
      );
}

void main() {
  late _Viewer viewer;
  setUp(() {
    viewer = _Viewer();
    viewer.logs.addListener(viewer.scroll.followLatest);
  });
  tearDown(() => viewer.dispose());

  testWidgets('打开长历史不需要排版几千个离屏条目，之后持续跟随', (tester) async {
    viewer.add(5000);
    viewer.scroll.enabled = true;
    await tester.pumpWidget(viewer.build());
    await tester.pumpAndSettle();
    expect(viewer.built.length, lessThan(50));
    expect(find.text('Row 4999').hitTestable(), findsOneWidget);
    expect(tester.getTopLeft(find.text('Row 4998')).dy,
        lessThan(tester.getTopLeft(find.text('Row 4999')).dy));
    for (var i = 0; i < 10; i++) {
      viewer.add(16);
      await tester.pumpAndSettle();
      expect(find.text('Row ${5015 + i * 16}').hitTestable(), findsOneWidget);
    }
    expect(viewer.built.length, lessThan(260));
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('手动上翻时保留可见行，滚回末尾继续跟随', (tester) async {
    viewer.add(5000);
    viewer.scroll.enabled = true;
    await tester.pumpWidget(viewer.build());
    await tester.pumpAndSettle();
    final list = find.byType(CustomScrollView);
    await tester.drag(list, const Offset(0, 420));
    await tester.pumpAndSettle();
    final before = tester.getTopLeft(find.text('Row 4989'));
    expect(find.text('Row 4989').hitTestable(), findsOneWidget);
    viewer.add(5);
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(find.text('Row 4989')), before);
    expect(find.text('Row 5004').hitTestable(), findsNothing);
    await tester.drag(list, const Offset(0, -950));
    await tester.pumpAndSettle();
    viewer.add(2);
    await tester.pumpAndSettle();
    expect(find.text('Row 5006').hitTestable(), findsOneWidget);
  });

  testWidgets('从短历史切换到长历史后仍能滚回开头，清空后再追加', (tester) async {
    viewer.add(8);
    viewer.scroll.enabled = true;
    await tester.pumpWidget(viewer.build());
    await tester.pumpAndSettle();
    expect(find.text('Toolbar').hitTestable(), findsOneWidget);
    viewer.add(64);
    await tester.pumpAndSettle();
    expect(find.text('Row 71').hitTestable(), findsOneWidget);
    await tester.drag(find.byType(CustomScrollView), const Offset(0, 4600));
    await tester.pumpAndSettle();
    expect(find.text('Toolbar').hitTestable(), findsOneWidget);
    expect(find.text('Row 0').hitTestable(), findsOneWidget);
    viewer.logs.clearLogs();
    await tester.pumpAndSettle();
    expect(find.text('日志已清空').hitTestable(), findsOneWidget);
    viewer.add(100);
    await tester.pumpAndSettle();
    expect(find.text('Row 171').hitTestable(), findsOneWidget);
  });
}
