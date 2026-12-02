import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/pages/play_video_page.dart';
import 'package:nipaplay/themes/nipaplay/widgets/video_player_ui.dart';
import 'package:nipaplay/themes/nipaplay/widgets/large_screen_scaffold_layout.dart';

void main() {
  test('visible large-screen controls receive navigation and select keys', () {
    for (final key in <LogicalKeyboardKey>[
      LogicalKeyboardKey.arrowLeft,
      LogicalKeyboardKey.arrowRight,
      LogicalKeyboardKey.arrowUp,
      LogicalKeyboardKey.arrowDown,
      LogicalKeyboardKey.enter,
      LogicalKeyboardKey.select,
    ]) {
      expect(
        shouldDelegateLargeScreenPlayerKeyToControls(
          isLargeScreen: true,
          controlsVisible: true,
          key: key,
        ),
        isTrue,
      );
    }
  });

  test('hidden controls leave direction keys to playback shortcuts', () {
    expect(
      shouldDelegateLargeScreenPlayerKeyToControls(
        isLargeScreen: true,
        controlsVisible: false,
        key: LogicalKeyboardKey.arrowRight,
      ),
      isFalse,
    );
  });

  test('large-screen playback consumes route pop while video is active', () {
    expect(
      shouldConsumeLargeScreenPlaybackPop(
        isLargeScreen: true,
        hasVideo: true,
      ),
      isTrue,
    );
    expect(
      shouldConsumeLargeScreenPlaybackPop(
        isLargeScreen: false,
        hasVideo: true,
      ),
      isFalse,
    );
  });

  test('player menu press reveals controls before opening the player menu', () {
    expect(
      resolveLargeScreenPlayerMenuTarget(controlsVisible: false),
      NipaplayLargeScreenPlayerMenuTarget.revealControls,
    );
    expect(
      resolveLargeScreenPlayerMenuTarget(controlsVisible: true),
      NipaplayLargeScreenPlayerMenuTarget.openPlayerMenu,
    );
  });
}
