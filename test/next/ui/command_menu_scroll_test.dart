import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/next/ui/chat/command_menu.dart';
import 'package:nipaplay/next/ui/conversation/chat_commands.dart';

List<ChatCommand> commands() => [
      for (var i = 0; i < 12; i++) ChatCommand('command$i', 'Command $i'),
    ];

Widget menu(List<ChatCommand> matches, {int selected = 0}) => Directionality(
      textDirection: TextDirection.ltr,
      child: Center(
        child: SizedBox(
          width: 600,
          child: CommandMenuView(
              matches: matches, selected: selected, onTake: (_) {}),
        ),
      ),
    );

void main() {
  testWidgets('a rebuild with the same commands keeps the scroll position',
      (tester) async {
    await tester.pumpWidget(menu(commands()));
    final list = find.byType(Scrollable);
    await tester.drag(list, const Offset(0, -200));
    await tester.pumpAndSettle();
    final scrolled = tester.state<ScrollableState>(list).position.pixels;
    expect(scrolled, greaterThan(0));

    // The composer hands a new list on every frame.
    await tester.pumpWidget(menu(commands()));
    await tester.pump();
    expect(tester.state<ScrollableState>(list).position.pixels, scrolled);
  });

  testWidgets('moving the selection past the edge still reveals it',
      (tester) async {
    await tester.pumpWidget(menu(commands()));
    await tester.pumpWidget(menu(commands(), selected: 11));
    await tester.pump();
    final position = tester.state<ScrollableState>(find.byType(Scrollable)).position;
    expect(position.pixels, position.maxScrollExtent);
  });
}
