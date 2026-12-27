import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/player_abstraction/player_abstraction.dart';
import 'package:nipaplay/player_abstraction/video_player_adapter.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

class _Backend extends VideoPlayerPlatform {
  final sources = <DataSource>[];
  final releases = <int>[];
  final commands = <String>[];
  final positions = <int, Duration>{};
  final firstRelease = Completer<void>();
  Completer<void>? creating;
  Completer<void>? playing;
  Completer<void>? opening;
  Size dimensions = const Size(640, 360);
  final seeks = <int>[];
  Completer<void>? closing;
  Completer<void>? seeking;
  Object? createError;

  @override
  Future<void> init() async {}

  @override
  Future<int?> create(DataSource source) async {
    sources.add(source);
    if (creating != null) await creating!.future;
    if (createError case final error?) {
      createError = null;
      throw error;
    }
    return sources.length;
  }

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) {
    final waiting = opening;
    return Stream.fromFuture(() async {
      if (waiting != null) await waiting.future;
      return VideoEvent(
        eventType: VideoEventType.initialized,
        duration: Duration(seconds: playerId * 30),
        size: dimensions,
      );
    }());
  }

  @override
  Future<void> dispose(int playerId) async {
    releases.add(playerId);
    if (!firstRelease.isCompleted) firstRelease.complete();
    if (closing != null) await closing!.future;
  }

  @override
  Future<void> setMixWithOthers(bool mixWithOthers) async {}

  @override
  Future<void> play(int playerId) async {
    commands.add('play $playerId');
    if (playing != null) await playing!.future;
  }

  @override
  Future<void> pause(int playerId) async => commands.add('pause $playerId');

  @override
  Future<void> setLooping(int playerId, bool looping) async {}

  @override
  Future<void> setVolume(int playerId, double volume) async {}

  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}

  @override
  Future<Duration> getPosition(int playerId) async =>
      positions[playerId] ?? Duration.zero;

  @override
  Future<void> seekTo(int playerId, Duration position) async {
    seeks.add(position.inMilliseconds);
    if (seeking != null) await seeking!.future;
    positions[playerId] = position;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final original = VideoPlayerPlatform.instance;
  late _Backend backend;
  late Player player;

  setUp(() {
    backend = _Backend();
    VideoPlayerPlatform.instance = backend;
    player = Player.withDelegate(VideoPlayerAdapter());
  });

  tearDown(() async {
    for (final gate in [
      backend.playing,
      backend.creating,
      backend.opening,
      backend.closing,
      backend.seeking
    ]) {
      if (gate != null && !gate.isCompleted) gate.complete();
    }
    await player.disposeAsync();
    VideoPlayerPlatform.instance = original;
  });

  test('a single open creates one texture and releases it once', () async {
    player.media = 'a.mp4';
    await player.prepare();
    await player.updateTexture();
    expect(backend.sources, hasLength(1));
    expect(player.textureId.value, 1);
    expect(player.mediaInfo.duration, 30000);
    await player.disposeAsync();
    expect(backend.releases, [1]);
  });

  testWidgets('a frame contains only the video layer at thumbnail resolution',
      (tester) async {
    player.media = 'a.mp4';
    await tester.runAsync(() => player.prepare());
    await tester.pumpWidget(Center(
      child: SizedBox(
        width: 160,
        height: 90,
        child: Stack(
          alignment: Alignment.center,
          fit: StackFit.expand,
          children: [
            RepaintBoundary(
              key: player.videoFrameBoundaryKey,
              child: const ColoredBox(color: Color(0xff00ff00)),
            ),
            const ColoredBox(color: Color(0xffff0000)),
          ],
        ),
      ),
    ));
    final image = await tester.runAsync(
      () => player.snapshot(width: 80, height: 45),
    );
    expect(image, isNotNull);
    expect((image!.width, image.height), (80, 45));
    expect(image.bytes.take(4), [0, 255, 0, 255]);
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() => player.disposeAsync());
  });

  group('frame timing', () {
    test('one lazy probe supports diagnostics and repeated 60 Hz steps',
        () async {
      await player.disposeAsync();
      final paths = <String>[];
      final probe = Completer<double?>();
      player = Player.withDelegate(VideoPlayerAdapter(frameRateProbe: (path) {
        paths.add(path);
        return probe.future;
      }));
      player.media = '/tmp/第 01 话.mp4';
      await player.prepare();
      expect(paths, isEmpty);
      await player.seekAndWait(position: 5000);
      final details = player.getDetailedMediaInfoAsync();
      final forward = player.stepForward();
      expect(paths, ['/tmp/第 01 话.mp4']);
      probe.complete(60);
      expect((await details)['videoParams']['frameRate'], 60);
      expect(await forward, 5017);
      expect(await player.stepForward(), 5033);
      expect(await player.stepBackward(), 5017);
      expect(await player.stepBackward(), 5000);
      expect(player.mediaInfo.video!.single.codec.frameRate, 60);
      expect(paths, hasLength(1));
      expect(backend.seeks, [5000, 5022, 5039, 5022, 5006]);
    });

    test('a local probe cannot seek the next file or override a user seek',
        () async {
      await player.disposeAsync();
      final probes = <Completer<double?>>[];
      player = Player.withDelegate(VideoPlayerAdapter(frameRateProbe: (_) {
        final probe = Completer<double?>();
        probes.add(probe);
        return probe.future;
      }));
      player.media = 'a.mp4';
      await player.prepare();
      final a = player.stepForward();
      player.media = 'b.mp4';
      await player.prepare();
      final b = player.stepForward();
      probes.first.complete(60);
      expect(await a, isNull);
      expect(player.mediaInfo.video!.single.codec.frameRate, isNull);
      await player.seekAndWait(position: 3500);
      probes.last.complete(50);
      expect(await b, isNull);
      expect(backend.seeks, [3500]);
      expect(await player.stepForward(), 3520);
      expect(probes, hasLength(2));
    });

    test('play then pause during a probe retires the old step', () async {
      await player.disposeAsync();
      final probe = Completer<double?>();
      player = Player.withDelegate(
          VideoPlayerAdapter(frameRateProbe: (_) => probe.future));
      player.media = 'a.mp4';
      await player.prepare();
      final pending = player.stepForward();
      await player.playDirectly();
      await player.pauseDirectly();
      probe.complete(60);
      expect(await pending, isNull);
      expect(backend.seeks, isEmpty);
      expect(await player.stepForward(), 17);
    });

    test('a remote stream is never reopened to estimate the frame rate',
        () async {
      await player.disposeAsync();
      var probes = 0;
      player =
          Player.withDelegate(VideoPlayerAdapter(frameRateProbe: (_) async {
        probes++;
        return 60;
      }));
      player.media = 'https://example.invalid/video.mp4';
      await player.prepare();
      await player.getDetailedMediaInfoAsync();
      expect(await player.stepBackward(), isNull);
      expect(await player.stepForward(), 42);
      expect(probes, 0);
    });
  });

  group('native frame fallback', () {
    const channel = MethodChannel('erika_flutter/player');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final requests = <MethodCall>[];
    Completer<void>? gate;
    late Completer<void> started;

    setUp(() {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      requests.clear();
      gate = null;
      started = Completer<void>();
      messenger.setMockMethodCallHandler(channel, (call) async {
        requests.add(call);
        if (!started.isCompleted) started.complete();
        if (gate != null) await gate!.future;
        return {
          'width': 2,
          'height': 1,
          'format': 0,
          'bytes': Uint8List.fromList([0, 1, 2, 255, 3, 4, 5, 255]),
        };
      });
    });

    tearDown(() {
      if (gate != null && !gate!.isCompleted) gate!.complete();
      debugDefaultTargetPlatformOverride = null;
      messenger.setMockMethodCallHandler(channel, null);
    });

    test('extracts the paused frame at its real position from a local file',
        () async {
      final file = File('第 1 话 #1.mp4').absolute;
      player.media = file.uri.toString();
      await player.prepare();
      await player.seekAndWait(position: 8200);
      final frame = await player.snapshot(width: 2, height: 1);
      expect(frame, isNotNull);
      expect((frame!.width, frame.height), (2, 1));
      expect(frame.bytes, [0, 1, 2, 255, 3, 4, 5, 255]);
      expect(requests.single.method, 'exportFrame');
      expect(requests.single.arguments, {
        'uri': file.path,
        'positionMillis': 8200,
        'width': 2,
        'height': 1,
        'format': 0,
      });
    });

    test('a late frame is discarded after a source change', () async {
      gate = Completer<void>();
      player.media = 'sample.mp4';
      await player.prepare();
      final oldFrame = player.snapshot(width: 2, height: 1);
      await started.future.timeout(const Duration(seconds: 2));
      player.media = 'other.mp4';
      gate!.complete();
      expect(await oldFrame, isNull);
    });

    test(
        'a network source never starts another decoder or returns a fake frame',
        () async {
      player.media = 'https://example.invalid/a.mp4';
      await player.prepare();
      expect(await player.snapshot(width: 2, height: 1), isNull);
      expect(requests, isEmpty);
    });
  });

  test('a pause is not overridden by a delayed play retry', () async {
    player.media = 'a.mp4';
    await player.prepare();
    backend.commands.clear();
    await player.playDirectly();
    await player.pauseDirectly();
    await Future<void>.delayed(const Duration(milliseconds: 350));
    expect(player.state, PlaybackState.paused);
    expect(backend.commands, ['play 1', 'pause 1']);
  });

  test('only the app decides when to pause or resume on lifecycle changes',
      () async {
    final binding = TestWidgetsFlutterBinding.instance;
    player.media = 'a.mp4';
    await player.prepare();
    await player.playDirectly();
    backend.commands.clear();
    try {
      binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await Future<void>.delayed(Duration.zero);
      expect(player.state, PlaybackState.playing);
      await player.pauseDirectly();
    } finally {
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    }
    expect(backend.commands, ['pause 1']);
    expect(player.state, PlaybackState.paused);
  });

  test('stop drains the active play without executing queued controls',
      () async {
    player.media = 'a.mp4';
    await player.prepare();
    backend.commands.clear();
    backend.playing = Completer<void>();
    final play = player.playDirectly();
    final seek = player.seekAndWait(position: 10500);
    final pause = player.pauseDirectly();
    final stop = player.releaseForMediaChange();
    await Future<void>.delayed(Duration.zero);
    expect(backend.releases, isEmpty);
    backend.playing!.complete();
    await Future.wait([play, seek, pause, stop]);
    expect(backend.commands, ['play 1']);
    expect(backend.seeks, isEmpty);
    expect(backend.releases, [1]);
    expect(player.state, PlaybackState.stopped);
  });

  test('only the last queued seek reaches the decoder', () async {
    player.media = 'a.mp4';
    await player.prepare();
    backend.seeking = Completer<void>();
    final moves = [
      for (final ms in [2000, 5000, 7000, 9000])
        player.seekAndWait(position: ms)
    ];
    await Future<void>.delayed(Duration.zero);
    expect(backend.seeks, [2000]);
    backend.seeking!.complete();
    await Future.wait(moves);
    expect(backend.seeks, [2000, 9000]);
    expect(player.position, 9000);
  });

  test('missing dimensions are not replaced by fictional HD metadata',
      () async {
    backend.dimensions = Size.zero;
    player.media = 'audio.mp4';
    await player.prepare();
    final track = player.mediaInfo.video?.firstOrNull;
    expect(track?.codec.width ?? 0, 0);
    expect(track?.codec.height ?? 0, 0);
    expect(player.mediaInfo.duration, 30000);
  });

  test('a new open waits for release and cancels pending initialization',
      () async {
    final first = backend.opening = Completer<void>();
    player.media = 'a.mp4';
    final opening = player.prepare();
    final oldTexture = player.updateTexture();
    await Future<void>.delayed(Duration.zero);
    expect(backend.sources, hasLength(1));
    backend.opening = null;
    backend.closing = Completer<void>();
    player.media = 'b.mp4';
    final next = player.prepare();
    await opening.timeout(const Duration(seconds: 2));
    expect(await oldTexture, isNull);
    await backend.firstRelease.future.timeout(const Duration(seconds: 2));
    expect(backend.releases, [1]);
    expect(backend.sources, hasLength(1));
    backend.closing!.complete();
    await next;
    first.complete();
    await Future<void>.delayed(Duration.zero);
    expect(player.media, 'b.mp4');
    expect(player.textureId.value, 2);
    expect(player.mediaInfo.duration, 60000);
    expect(backend.sources, hasLength(2));
  });

  test('stop waits for the plugin and releases each texture once', () async {
    player.media = 'a.mp4';
    await player.prepare();
    backend.closing = Completer<void>();
    var released = false;
    final release = player.releaseForMediaChange().then((_) => released = true);
    await Future<void>.delayed(Duration.zero);
    expect(backend.releases, [1]);
    expect(released, isFalse);
    expect(player.media, isEmpty);
    expect(player.textureId.value, isNull);
    backend.closing!.complete();
    await release;
    await player.disposeAsync();
    expect(backend.releases, [1]);
  });

  test('a missing seek callback cannot hold a new media open hostage',
      () async {
    player.media = 'a.mp4';
    await player.prepare();
    backend.seeking = Completer<void>();
    final seek = player.seekAndWait(position: 8000);
    player.media = 'new.mp4';
    final open = player.prepare();
    try {
      await Future.wait([open, seek]).timeout(const Duration(seconds: 1));
      expect(backend.releases, [1]);
      expect(player.textureId.value, 2);
    } finally {
      backend.seeking!.complete();
    }
    await Future<void>.delayed(Duration.zero);
    expect(player.position, 0);
    expect(player.media, 'new.mp4');
  });

  test('a paused seek can be confirmed by the native clock', () async {
    player.media = 'a.mp4';
    await player.prepare();
    backend.seeking = Completer<void>();
    final seek = player.seekAndWait(position: 8000);
    backend.positions[1] = const Duration(milliseconds: 8000);
    try {
      await seek.timeout(const Duration(seconds: 1));
      expect(player.position, 8000);
      expect(player.state, PlaybackState.paused);
    } finally {
      backend.seeking!.complete();
    }
  });

  test('the resume seek completes after the platform acknowledges it',
      () async {
    player.media = 'a.mp4';
    await player.prepare();
    backend.seeking = Completer<void>();
    var done = false;
    final seek = player.seekAndWait(position: 8200).then((_) => done = true);
    await Future<void>.delayed(Duration.zero);
    expect(done, isFalse);
    backend.seeking!.complete();
    await seek;
    expect(backend.positions[1], const Duration(milliseconds: 8200));
    expect(player.position, 8200);
  });

  for (final fail in [false, true]) {
    test(
        'a late ${fail ? 'failed' : 'successful'} create releases the next media',
        () async {
      backend.creating = Completer<void>();
      player.media = 'old.mp4';
      final open = player.prepare();
      await Future<void>.delayed(Duration.zero);
      expect(backend.sources, hasLength(1));
      player.media = 'new.mp4';
      final next = player.prepare();
      await open.timeout(const Duration(seconds: 1));
      expect(backend.sources, hasLength(1));
      if (fail) backend.createError = StateError('old file missing');
      backend.creating!.complete();
      await next.timeout(const Duration(seconds: 2));
      expect(backend.releases, fail ? isEmpty : [1]);
      expect(player.textureId.value, 2);
      expect(player.media, 'new.mp4');
      expect(player.state, PlaybackState.paused);
    });
  }

  test('a failed create can retry without waiting on a missing texture',
      () async {
    backend.createError = StateError('temporarily unavailable');
    player.setUserAgent('NipaPlayTest/1.0');
    player.media = 'https://media.invalid/video.mp4';
    await player.prepare().timeout(const Duration(seconds: 2));
    expect(backend.sources, hasLength(2));
    expect(backend.sources.last.httpHeaders['User-Agent'], 'NipaPlayTest/1.0');
    expect(player.textureId.value, 2);
    expect(player.mediaInfo.duration, 60000);
  });

  test('a known format error is preserved without opening a second player',
      () async {
    backend.createError =
        PlatformException(code: 'VideoError', message: '无法打开: 不支持此媒体的格式');
    player.media = 'a.mkv';
    await player.prepare();
    expect(await player.updateTexture(), isNull);
    expect(backend.sources, hasLength(1));
    expect(player.mediaInfo.specificErrorMessage, contains('不支持'));
  });

  test('unsupported sidecars cannot replace or clear the video', () async {
    player.media = 'a.mp4';
    await player.prepare();
    player.setMedia('track.aac', MediaType.audio);
    player.setMedia('subtitle.ass', MediaType.subtitle);
    player.setMedia('', MediaType.subtitle);
    expect(player.media, 'a.mp4');
    expect(player.state, PlaybackState.paused);
  });
}
