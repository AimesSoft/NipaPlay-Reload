import 'dart:async';

import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart' show VideoController;

// Stop at the native boundary. The first handle read marks the start of
// texture creation without requiring a real mpv instance in the widget test.
class _Player extends Fake implements Player {
  final started = Completer<void>();

  @override
  PlatformPlayer? get platform => null;

  @override
  Future<int> get handle {
    if (!started.isCompleted) started.complete();
    return Completer<int>().future;
  }
}

void main() {
  for (final before in [false, true]) {
    testWidgets(
        'a hidden window cannot hold the native player indefinitely '
        '(hidden before construction = $before)', (tester) async {
      final player = _Player();
      await tester.pumpAndSettle();
      final binding = tester.binding;
      if (!before) VideoController(player);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      try {
        if (before) VideoController(player);
        await tester.pump(const Duration(milliseconds: 250));
        expect(player.started.isCompleted, isTrue);
      } finally {
        binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await tester.pumpAndSettle();
      }
    });
  }

  for (final duringFrame in [false, true]) {
    testWidgets(
        'a video controller schedules its first frame '
        '(from a post-frame callback = $duringFrame)', (tester) async {
      final player = _Player();
      await tester.pumpAndSettle();
      expect(tester.binding.hasScheduledFrame, isFalse);
      if (duringFrame) {
        tester.binding.addPostFrameCallback((_) => VideoController(player));
        tester.binding.scheduleFrame();
        await tester.pump();
      } else {
        VideoController(player);
      }
      expect(tester.binding.hasScheduledFrame, isTrue);
      await tester.pump();
      expect(player.started.isCompleted, isTrue);
    });
  }
}
