import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipa_harness/nipa_harness.dart';
import 'package:nipaplay/next/player/core/session.dart';
import 'package:nipaplay/next/player/features/kernel_features.dart';
import 'package:nipaplay/next/player/features/navigation.dart';
import 'package:nipaplay/next/player/kernel/driver.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_driver.dart';

class _IntervalDriver extends FakeDriver implements KernelFrameTiming {
  _IntervalDriver(super.lease) : super(kernel: KernelId.videoPlayer);
  final fpsRead = Completer<double?>();

  @override
  bool seeksToFirstFrameAtOrAfter = false;

  @override
  Future<double?> frameRateForStep() => fpsRead.future;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeHost host;
  late PlaybackSession session;
  late _IntervalDriver driver;
  const nav = PlaybackNavigation();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final dir = await Directory.systemTemp.createTemp('next-frame-nav');
    addTearDown(() => dir.delete(recursive: true));
    final file = await File('${dir.path}/frames.mp4').create();
    host = FakeHost(
        kernel: 'video_player',
        make: (lease) {
          return driver = _IntervalDriver(lease);
        });
    addTearDown(host.host.dispose);
    session = await host.host.open(MediaRequest(
      locator: file.path,
      origin: 'test',
      paused: true,
      start: const Duration(seconds: 5),
    ));
    expect(session.phase.value, SessionPhase.active);
  });

  Future<JsonMap> step(int direction) =>
      nav.navigate(session, {'frameDelta': direction}, 'test');

  test('rapid interval steps keep their order after lazy frame detection',
      () async {
    final burst = Future.wait([
      for (final delta in [1, 1, -1, 1]) step(delta)
    ]);
    await pumpEventQueue();
    expect(driver.log.where((m) => m.startsWith('seek ')), isEmpty);
    driver.fpsRead.complete(60);
    for (final result in await burst) {
      expect(result['commandStatus'], 'accepted');
      expect(result['method'], 'reported_frame_interval_seek');
      expect(result['fps'], 60);
    }
    expect(driver.log.where((m) => m.startsWith('seek ')),
        ['seek 5022', 'seek 5039', 'seek 5022', 'seek 5039']);
    expect(session.clock.advancing, isFalse);
    expect(session.position.inMilliseconds, 5033);
    await step(1);
    expect(session.position.inMilliseconds, 5050);
    await step(-1);
    await step(-1);
    await step(-1);
    expect(session.position.inMilliseconds, 5000);
  });

  test('an explicit seek cancels the probe and queued steps', () async {
    final burst = Future.wait([step(1), step(1), step(-1)]);
    await pumpEventQueue();
    await session.seek(const Duration(seconds: 10), origin: 'test');
    driver.fpsRead.complete(60);
    for (final result in await burst) {
      expect(result['commandStatus'], 'superseded');
    }
    expect(driver.position.inMilliseconds, 10000);
    expect(session.position.inMilliseconds, 10000);
    expect((await step(-1))['commandStatus'], 'accepted');
    expect(driver.position.inMilliseconds, 9989);
  });

  test('a seek between frames steps from the first displayed Erika frame',
      () async {
    driver.seeksToFirstFrameAtOrAfter = true;
    driver.fpsRead.complete(24000 / 1001);
    // 8.4 seconds requests frame 201.399. Erika presents frame 202.
    await session.seek(const Duration(milliseconds: 8400), origin: 'test');
    expect((await step(1))['commandStatus'], 'accepted');
    expect(session.position.inMilliseconds, 8467); // 203
    expect((await step(-1))['commandStatus'], 'accepted');
    expect(session.position.inMilliseconds, 8425); // 202
    await session.seek(const Duration(milliseconds: 7349), origin: 'test');
    await step(-1);
    expect(session.position.inMilliseconds, 7341); // 176
    await step(1);
    expect(session.position.inMilliseconds, 7382); // 177
  });

  test('resume during the frame seek cannot leave the session anchored',
      () async {
    driver.fpsRead.complete(60);
    final gate = driver.seekGate = Completer<void>();
    final burst = Future.wait([step(1), step(1)]);
    await pumpEventQueue();
    expect(session.transport.value.seekTarget, isNotNull);
    await session.setPaused(false, origin: 'test');
    gate.complete();
    for (final result in await burst) {
      expect(result['commandStatus'], 'superseded');
    }
    expect(session.transport.value.seekTarget, isNull);
    driver.sample(const Duration(seconds: 7), advancing: true);
    expect(session.position.inMilliseconds, closeTo(7000, 100));
    expect(session.clock.advancing, isTrue);
    expect(driver.log.where((m) => m.startsWith('seek ')), hasLength(1));
  });

  test('missing timing never pretends to support precise interval steps',
      () async {
    driver.fpsRead.complete(null);
    await expectLater(step(1), throwsA(isA<Failure>()));
    expect(driver.log.where((m) => m.startsWith('seek ')), isEmpty);
  });
}
