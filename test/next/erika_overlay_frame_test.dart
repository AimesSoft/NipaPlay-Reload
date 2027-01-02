import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/next/ui/player/stage.dart';
import 'package:nipaplay/player_abstraction/erika_player_adapter.dart';
import 'package:nipaplay/services/windows_tray_state.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('erika_flutter/player');
  const events = MethodChannel('erika_flutter/events');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final frames = <Map<Object?, Object?>>[];

  setUp(() {
    frames.clear();
    messenger.setMockMethodCallHandler(events, (_) async => null);
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'create') return 31;
      if (call.method == 'setOverlayFrame') {
        frames.add(call.arguments as Map<Object?, Object?>);
      }
      return null;
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    messenger.setMockMethodCallHandler(events, null);
  });

  testWidgets('a pending Erika frame cannot reshow video in the tray',
      (tester) async {
    final attach = Completer<int>();
    final show = Completer<void>();
    addTearDown(() {
      windowsTrayHidden.value = false;
      if (!attach.isCompleted) attach.complete(1);
      if (!show.isCompleted) show.complete();
    });
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'create') return 31;
      if (call.method == 'attachOverlay') return attach.future;
      if (call.method == 'setOverlayFrame') {
        final frame = call.arguments as Map<Object?, Object?>;
        frames.add(frame);
        if (frame['visible'] == true) await show.future;
      }
      return null;
    });
    final player = ErikaPlayerAdapter(sessionOwned: true);
    await tester.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: player.buildPlatformVideoSurface(),
    ));
    for (var i = 0; i < 10 && frames.isEmpty; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    expect(frames.last['visible'], isTrue);
    windowsTrayHidden.value = true;
    await tester.idle();
    expect(frames.last['visible'], isFalse);
    final sent = frames.length;
    show.complete();
    attach.complete(1);
    await tester.idle();
    expect(frames.length, greaterThan(sent));
    expect(frames.skip(sent).every((f) => f['visible'] == false), isTrue);
    windowsTrayHidden.value = false;
    await tester.pump();
    expect(frames.last['visible'], isTrue);
    await tester.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  // The conversation narrows the picture by layout alone; the window overlay
  // used to keep the narrow rect after it closed, and the rest of the
  // punched-through area showed the desktop (#1158).
  testWidgets('the window overlay follows the picture area as it changes',
      (tester) async {
    tester.view.physicalSize = const Size(800, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final player = ErikaPlayerAdapter(sessionOwned: true);
    final slide = ValueNotifier<double>(1);
    await tester.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: NextStageRoom(
        slide: slide,
        stepped: true,
        child: player.buildPlatformVideoSurface(),
      ),
    ));
    // Let the attach and its first frames settle, as they have long before
    // anyone closes the conversation.
    var quiet = 0;
    for (var sent = -1; quiet < 3;) {
      // The attach completes on the real event loop.
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)));
      // A playing app draws frames all along; run what attach queued.
      tester.binding.scheduleFrame();
      await tester.pump(const Duration(milliseconds: 100));
      quiet = frames.length == sent ? quiet + 1 : 0;
      sent = frames.length;
    }
    expect(frames.last['width'],
        closeTo(800 - NextStage.cover(800, 1), 0.01));
    final settled = frames.length;

    slide.value = 0;
    await tester.pump();
    expect(frames.length, greaterThan(settled));
    expect(frames.last['width'], closeTo(800, 0.01));

    await tester.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
}
