import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/utils/desktop_file_manager.dart';
import 'package:nipaplay/widgets/context_menu/context_menu.dart';
import 'package:path/path.dart' as p;

void main() {
  test('only native absolute paths and file URIs can be copied or revealed',
      () {
    final path = p.absolute('第一集 100% #.mkv');
    expect(desktopFilePath(path), path);
    expect(desktopFilePath(Uri.file(path).toString()), path);
    for (final location in [
      null,
      'relative.mkv',
      'file:relative.mkv',
      'content://library/local/1',
      'https://example.invalid/show.mkv?token=test',
      'http://127.0.0.1:8123/api/webdav/show.mkv',
      'smb://example.invalid/1.mkv',
      'webdav://example.invalid/1.mkv',
      'jellyfin://server/1',
      'emby://server/1',
    ]) {
      expect(desktopFilePath(location), isNull);
    }
  });

  testWidgets('Escape restores focus and dismissals never tap through the menu',
      (tester) async {
    final menu = OverlayContextMenuController();
    final page = FocusNode();
    addTearDown(page.dispose);
    addTearDown(menu.dispose);
    var taps = 0;
    await tester.pumpWidget(MaterialApp(
      home: Focus(
        focusNode: page,
        autofocus: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => taps++,
          child: const SizedBox.expand(),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    expect(page.hasPrimaryFocus, isTrue);
    void show() => menu.showActionsMenu(
          context: page.context!,
          globalPosition: const Offset(799, 599),
          actions: [
            ContextMenuAction(
              icon: Icons.play_arrow,
              label: '播放',
              onPressed: () => taps += 10,
            ),
          ],
          style: ContextMenuStyles.solidDark(),
        );
    show();
    await tester.pumpAndSettle();
    expect(page.hasPrimaryFocus, isFalse);
    final bounds = tester.getRect(find.byType(ContextMenu));
    expect(bounds.right, lessThanOrEqualTo(788));
    expect(bounds.bottom, lessThanOrEqualTo(588));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(menu.isShowing, isFalse);
    expect(page.hasPrimaryFocus, isTrue);
    show();
    show();
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(20, 20));
    await tester.pumpAndSettle();
    expect(menu.isShowing, isFalse);
    expect(taps, 0);
    expect(page.hasPrimaryFocus, isTrue);
    await tester.tapAt(const Offset(20, 20));
    expect(taps, 1);
    show();
    await tester.pumpAndSettle();
    await tester.tap(find.text('播放'));
    await tester.pumpAndSettle();
    expect(taps, 11);
    expect(menu.isShowing, isFalse);
    expect(tester.takeException(), isNull);
  });
}
