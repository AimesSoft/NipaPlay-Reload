import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:erika_flutter/erika_flutter.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/models/watch_history_database.dart';
import 'package:nipaplay/player_abstraction/erika_player_adapter.dart';
import 'package:nipaplay/player_abstraction/player_abstraction.dart';
import 'package:nipaplay/player_abstraction/player_factory.dart';
import 'package:nipaplay/utils/player_kernel_manager.dart';
import 'package:nipaplay/utils/storage_service.dart';
import 'package:nipaplay/utils/video_player_state.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FailingTexture extends ErikaPlayerAdapter {
  int failures = 0;
  double? initialPlaybackRate;
  String? prepareError;
  List<PlayerSubtitleStreamInfo>? tracks;

  @override
  Future<void> playDirectly() {
    initialPlaybackRate ??= playbackRate;
    return super.playDirectly();
  }

  @override
  Future<void> prepare() async {
    if (prepareError == null) await super.prepare();
  }

  @override
  PlayerMediaInfo get mediaInfo => prepareError == null
      ? super.mediaInfo.copyWith(subtitle: tracks)
      : PlayerMediaInfo(duration: 0, specificErrorMessage: prepareError);
  Future<PlayerFrame?> Function()? nextFrame;
  @override
  final ValueNotifier<int?> textureId = ValueNotifier<int?>(null);

  @override
  Future<PlayerFrame?> snapshot({int width = 0, int height = 0}) {
    final next = nextFrame;
    nextFrame = null;
    return next?.call() ?? super.snapshot(width: width, height: height);
  }

  @override
  Future<int?> updateTexture() async {
    if (failures > 0) {
      failures--;
      throw StateError('texture unavailable');
    }
    return super.updateTexture();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('erika_flutter/player');
  const events = MethodChannel('erika_flutter/events');
  const paths = MethodChannel('plugins.flutter.io/path_provider');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late VideoPlayerState state;
  late _FailingTexture adapter;
  late String a, b;
  late Completer<void> firstError;
  final opens = <String>[];
  final seeks = <int>[];
  var playCalls = 0;
  bool failPrepare = false;

  late Directory dir;
  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('playback_retry_');
    StorageService.debugAppStorageDirectoryOverride = dir;
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  tearDownAll(() async {
    await WatchHistoryDatabase.instance.close();
    StorageService.debugAppStorageDirectoryOverride = null;
    await dir.delete(recursive: true);
  });

  setUp(() async {
    seeks.clear();
    playCalls = 0;
    debugDefaultTargetPlatformOverride = ErikaPlayerAdapter.linuxBuildEnabled
        ? TargetPlatform.linux
        : TargetPlatform.macOS;
    messenger.setMockMethodCallHandler(paths, (_) async => dir.path);
    messenger.setMockMethodCallHandler(events, (_) async => null);
    opens.clear();
    failPrepare = false;
    var id = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'create') return ++id;
      if (call.method == 'play') playCalls++;
      if (call.method == 'seek') {
        seeks.add(call.arguments['positionMicros'] as int);
      }
      if (call.method == 'open') {
        opens.add(call.arguments['uri'] as String);
        if (failPrepare) throw PlatformException(code: 'OPEN_FAILED');
        await messenger.handlePlatformMessage(
          events.name,
          const StandardMethodCodec().encodeSuccessEnvelope({
            'playerId': call.arguments['playerId'],
            'kind': ErikaEventKind.tracksChanged.index,
            'durationMicros': 12000000,
          }),
          (_) {},
        );
      }
      return null;
    });
    SharedPreferences.setMockInitialValues({
      'player_kernel_type': PlayerKernelType.erika.index,
    });
    await PlayerFactory.initialize();
    state = VideoPlayerState();
    await state.initialDanmakuSettingsReady;
    final previous = state.player;
    adapter = _FailingTexture();
    state.player = Player.withDelegate(adapter);
    state.subtitleManager.updatePlayer(state.player);
    state.audioTrackManager.updatePlayer(state.player);
    state.decoderManager.updatePlayer(state.player);
    await previous.disposeAsync();
    a = (await File('${dir.path}/a.mkv').create()).path;
    b = (await File('${dir.path}/b.mkv').create()).path;
    firstError = Completer<void>();
    state.addListener(() {
      if (state.status == PlayerStatus.error && !firstError.isCompleted) {
        firstError.complete();
      }
    });
    addTearDown(() async {
      if (!state.isDisposed) state.dispose();
      await state.player.disposeAsync();
      messenger.setMockMethodCallHandler(channel, null);
      messenger.setMockMethodCallHandler(events, null);
      messenger.setMockMethodCallHandler(paths, null);
      debugDefaultTargetPlatformOverride = null;
    });
  });

  Future<void> open(String path) =>
      state.initializePlayer(path, manualMatchHandled: true);

  test('releasing a texture cannot clear media opened after reset', () async {
    adapter.textureId.value = 1;
    state.player.media = a;
    await state.resetPlayer(switchingKernel: true);
    expect(state.player.media, isEmpty);

    state.player.media = b;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(state.player.media, b);
  });

  test('reopening paused at the captured position never starts playback',
      () async {
    await state.initializePlayer(a,
        startPaused: true,
        mediaKey: 'library:episode-1',
        resumeAt: const Duration(seconds: 8),
        manualMatchHandled: true);
    expect(state.status, PlayerStatus.paused);
    expect(state.position, const Duration(seconds: 8));
    expect(state.playbackTimeMs.value, 8000);
    expect(playCalls, 0);
    expect(seeks, [8000000]);
    await PlayerKernelManager.performPlayerKernelHotSwap(state,
        kernelType: PlayerKernelType.erika);
    expect(opens, [a, a]);
    expect(playCalls, 0);
    expect(seeks, [8000000, 8000000]);
    expect(state.status, PlayerStatus.paused);
    expect(state.position, const Duration(seconds: 8));
    expect(state.currentMediaKey, 'library:episode-1');
    expect(state.isInFinalLoadingPhase, isFalse);
  });

  test('pause while ready is preserved through the end of startup', () async {
    var requested = false;
    state.addListener(() {
      if (!requested && state.status == PlayerStatus.ready) {
        requested = true;
        state.pause();
      }
    });
    await open(a);
    expect(requested, isTrue);
    expect(state.status, PlayerStatus.paused);
    expect(playCalls, 0);
  });

  PlayerSubtitleStreamInfo track(String language, String title, {String? id}) =>
      PlayerSubtitleStreamInfo(
        language: language,
        title: title,
        metadata: {if (id != null) 'id': id},
        rawRepresentation: 'Subtitle: $title Language: $language',
      );

  test('localized Chinese labels outrank the first English subtitle', () async {
    adapter.tracks = [track('英文', '英文'), track('中文', '中文')];
    await open(a);
    expect(adapter.activeSubtitleTracks, [1]);
  });

  for (final traditional in [true, false]) {
    test('selects the requested Chinese script even with a misleading title (traditional=$traditional)', () async {
      await (await SharedPreferences.getInstance()).setString(
        'app_language_mode',
        traditional ? 'traditional' : 'simplified',
      );
      adapter.tracks = [
        track('und', '简体 繁体', id: 'auto'),
        track('eng', 'English description for watching'),
        track('zho', '中文'),
        track('zh-Hant-TW', 'Dialogue'),
        track('ZH_HANS', 'Dialogue'),
      ];
      await open(a);
      expect(adapter.activeSubtitleTracks, [traditional ? 3 : 4]);
    });
  }

  test('the configured speed is applied before the first play command', () async {
    await state.setPlaybackRate(1.75);
    await open(a);
    expect(adapter.initialPlaybackRate, 1.75);
    expect(state.status, PlayerStatus.playing);
  });

  test('a known error is surfaced without waiting for the readiness timeout', () async {
    adapter.prepareError = 'unsupported format';
    await open(a).timeout(const Duration(seconds: 2));
    expect(state.status, PlayerStatus.error);
    expect(state.error, contains('unsupported format'));
    expect(playCalls, 0);
  });

  test('a frame from a previous episode cannot become the new thumbnail',
      () async {
    await open(a);
    final started = Completer<void>();
    final frame = Completer<PlayerFrame?>();
    adapter.nextFrame = () {
      started.complete();
      return frame.future;
    };
    final capture = state.captureVideoFrame();
    await started.future.timeout(const Duration(seconds: 3));
    await open(b);
    expect(state.currentVideoPath, b);
    frame.complete(PlayerFrame(
        width: 2, height: 2, bytes: Uint8List(16)..fillRange(0, 16, 200)));
    expect(await capture, isNull);
    expect(state.currentVideoPath, b);
  });

  test('an unreadable resume cache does not prevent playback', () async {
    await (await SharedPreferences.getInstance()).setString(
      'video_positions',
      '{',
    );
    await open(a);
    expect(opens, [a]);
    expect(state.hasVideo, isTrue, reason: state.error);
    expect(state.position, Duration.zero);
  });

  test(
    'a persistent failure stops after one retry, a new open can retry again',
    () async {
      adapter.failures = 3;
      await open(a);
      expect(opens, [a, a]);
      expect(state.status, PlayerStatus.error);
      expect(state.error, contains('texture unavailable'));
      await open(a);
      expect(opens, [a, a, a, a]);
      expect(state.hasVideo, isTrue, reason: state.error);
    },
  );

  test('a newer request for the same path supersedes the old retry', () async {
    adapter.failures = 1;
    final pending = open(a);
    await firstError.future.timeout(const Duration(seconds: 6));
    await open(a);
    await pending;
    expect(opens, [a, a]);
    expect(state.hasVideo, isTrue, reason: state.error);
  });

  test('prepare errors keep their own error handling', () async {
    failPrepare = true;
    await open(a);
    expect(opens, [a]);
    expect(state.status, PlayerStatus.error);
    expect(state.error, contains('OPEN_FAILED'));
  });

  for (final action in [
    'exit',
    'stop',
    'dispose',
    'switch file',
    'switch kernel',
  ]) {
    test(
      'a pending retry cannot reopen the previous file after $action',
      () async {
        if (action == 'switch kernel') {
          final prefs = await SharedPreferences.getInstance();
          await prefs.setString('video_positions', jsonEncode({a: 4200}));
        }
        adapter.failures = 1;
        final pending = open(a);
        await firstError.future.timeout(const Duration(seconds: 6));
        switch (action) {
          case 'exit':
            await state.resetPlayer();
          case 'stop':
            await state.stop();
          case 'dispose':
            state.dispose();
          case 'switch file':
            await open(b);
          case 'switch kernel':
            await PlayerKernelManager.performPlayerKernelHotSwap(state);
        }
        await pending;
        if (action == 'switch file') {
          expect(opens, [a, b]);
          expect(state.currentVideoPath, b);
        } else if (action == 'switch kernel') {
          expect(opens, [a, a]);
          expect(seeks, contains(4200000));
          expect(state.status, PlayerStatus.playing, reason: state.error);
        } else {
          expect(opens, [a]);
        }
      },
    );
  }
}
