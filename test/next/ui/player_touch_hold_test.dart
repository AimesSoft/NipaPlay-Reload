import 'package:flutter/gestures.dart' show kLongPressTimeout;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/next/ui/player/touch_surface.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../player_test_support.dart';

void main() {
  testWidgets('a long press plays faster until the finger lifts',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final state = FakePlayerState()..playbackRate = 1.25;
    final playback = FakePlayback(state);
    await tester.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: PlayerTouchSurface(playback: playback, onTap: () {}),
    ));

    final gesture =
        await tester.startGesture(tester.getCenter(find.byType(PlayerTouchSurface)));
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
    await tester.pump();
    expect(state.playbackRate, 2.0);
    expect(find.text('2× 倍速'), findsOneWidget);

    await gesture.up();
    await tester.pump();
    expect(state.playbackRate, 1.25);
  });
}
