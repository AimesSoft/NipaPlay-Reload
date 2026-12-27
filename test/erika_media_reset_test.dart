import 'dart:async';
import 'dart:io';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:erika_flutter/erika_flutter.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/models/watch_history_database.dart';
import 'package:nipaplay/models/watch_history_model.dart';
import 'package:nipaplay/player_abstraction/erika_player_adapter.dart';
import 'package:nipaplay/player_abstraction/player_abstraction.dart';
import 'package:nipaplay/player_abstraction/player_factory.dart';
import 'package:nipaplay/providers/appearance_settings_provider.dart';
import 'package:nipaplay/providers/settings_provider.dart';
import 'package:nipaplay/services/playback_position_store.dart';
import 'package:nipaplay/themes/nipaplay/widgets/send_danmaku_dialog.dart';
import 'package:nipaplay/utils/danmaku_dialog_manager.dart';
import 'package:nipaplay/utils/video_player_state.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FastSettings extends ChangeNotifier implements SettingsProvider {
  @override
  bool get fastPlaybackStartup => true;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('erika_flutter/player');
  const events = MethodChannel('erika_flutter/events');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> calls;
  late int nextId;
  Completer<void>? holdOpen, holdDispose;
  bool failOpen = false;

  Completer<void>? holdScreenshot, holdFirstAttach;
  bool emitDuration = false;
  bool reportSubtitles = true;
  final embeddedSubtitle = {
    'id': 4,
    'kind': ErikaTrackKind.subtitle.index,
    'selected': true,
    'language': 'chi',
    'title': 'Chinese',
  };
  Completer<void>? holdPlayback;
  String? heldMethod;

  setUp(() {
    holdScreenshot = holdFirstAttach = null;
    emitDuration = false;
    reportSubtitles = true;
    heldMethod = null;
    holdPlayback = null;
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    nextId = 0;
    calls = [];
    holdOpen = holdDispose = null;
    failOpen = false;
    messenger.setMockMethodCallHandler(events, (_) async => null);
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == heldMethod) await holdPlayback?.future;
      if (call.method == 'create') return ++nextId;
      if (call.method == 'open' && call.arguments['playerId'] == 1) {
        if (failOpen) throw PlatformException(code: 'OPEN_FAILED');
        await holdOpen?.future;
      }
      if (call.method == 'attachOverlay' &&
          holdFirstAttach != null &&
          calls.where((c) => c.method == 'attachOverlay').length == 1) {
        await holdFirstAttach!.future;
      }
      if (call.method == 'screenshot') await holdScreenshot?.future;
      if (call.method == 'open' && emitDuration) {
        final id = call.arguments['playerId'];
        unawaited(messenger.handlePlatformMessage(
            events.name,
            const StandardMethodCodec().encodeSuccessEnvelope({
              'playerId': id,
              'kind': ErikaEventKind.tracksChanged.index,
              if (reportSubtitles) 'trackList': [embeddedSubtitle],
              'durationMicros': 12000000,
              'positionMicros': 1000,
            }),
            (_) {}));
      }
      if (call.method == 'dispose' && call.arguments['playerId'] == 1) {
        await holdDispose?.future;
      }
      return null;
    });
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(channel, null);
    messenger.setMockMethodCallHandler(events, null);
  });

  Future<void> emit(int id, ErikaEventKind kind,
      {int position = 0, bool withSubtitles = false}) async {
    final delivered = Completer<void>();
    await messenger.handlePlatformMessage(
        events.name,
        const StandardMethodCodec().encodeSuccessEnvelope({
          'playerId': id,
          'kind': kind.index,
          if (withSubtitles) 'trackList': [embeddedSubtitle],
          'state': ErikaPlaybackState.playing.index,
          'positionMicros': position * 1000,
          'buffering': true,
        }),
        (_) => delivered.complete());
    await delivered.future;
    await Future<void>.delayed(Duration.zero);
  }

  test('open waits for the initial track event, even when it arrives later',
      () async {
    final player = Player.withDelegate(ErikaPlayerAdapter())..media = 'a.mkv';
    addTearDown(player.disposeAsync);
    await player.prepare();
    var ready = false;
    final update = player.updateTexture().then((_) => ready = true);
    await Future<void>.delayed(Duration.zero);
    expect(ready, isFalse);
    await emit(1, ErikaEventKind.tracksChanged, withSubtitles: true);
    await update;
    expect(player.mediaInfo.subtitle, hasLength(1));
    expect(player.activeSubtitleTracks, [0]);
  });

  test('a different file retires the previous tracks and pending seek',
      () async {
    final player = Player.withDelegate(ErikaPlayerAdapter())..media = 'a.mkv';
    addTearDown(player.disposeAsync);
    await player.prepare();
    await emit(1, ErikaEventKind.tracksChanged, withSubtitles: true);
    await player.seekAndWait(position: 11000);
    player.media = 'b.mkv';
    expect(player.activeSubtitleTracks, isEmpty);
    expect(player.activeAudioTracks, isEmpty);
    expect(player.state, PlaybackState.stopped);
    await player.prepare();
    await emit(1, ErikaEventKind.positionChanged, position: 300);
    expect(player.position, closeTo(300, 100));
  });

  test('switching files unblocks only the old track waiter', () async {
    final player = Player.withDelegate(ErikaPlayerAdapter())..media = 'a.mkv';
    addTearDown(player.disposeAsync);
    await player.prepare();
    final first = player.updateTexture();
    player.media = 'b.mkv';
    await first;
    await player.prepare();
    var ready = false;
    final second = player.updateTexture().then((_) => ready = true);
    await Future<void>.delayed(Duration.zero);
    expect(ready, isFalse);
    await emit(1, ErikaEventKind.tracksChanged);
    await second;
  });

  test('an old stop completion cannot clear the replacement media', () async {
    final player = Player.withDelegate(ErikaPlayerAdapter())
      ..media = 'first.mkv';
    await player.prepare();
    heldMethod = 'stop';
    holdPlayback = Completer<void>();
    try {
      final stopping = player.releaseForMediaChange();
      await Future<void>.delayed(Duration.zero);
      expect(calls.where((c) => c.method == 'stop'), hasLength(1));
      expect(player.releaseForMediaChange(), same(stopping));
      player.media = 'second.mkv';
      holdPlayback!.complete();
      await stopping;
      expect(player.media, 'second.mkv');
      await player.prepare();
      expect(player.state, PlaybackState.paused);
    } finally {
      if (!holdPlayback!.isCompleted) holdPlayback!.complete();
      await player.disposeAsync();
    }
  });

  test('a missing Stopped and old queued events cannot affect the next media',
      () async {
    final first = Player.withDelegate(ErikaPlayerAdapter())
      ..media = 'first.mkv';
    await first.prepare();
    await first.seekAndWait(position: 10000);
    holdDispose = Completer<void>();
    final next = first.resetAfterMediaExit();
    try {
      expect(next, isNot(same(first)));
      expect(next.position, 0);
      expect(next.state, PlaybackState.stopped);
      expect(next.mediaInfo.duration, 0);
      next.media = 'second.mkv';
      await next.prepare().timeout(const Duration(seconds: 1));
      await emit(1, ErikaEventKind.positionChanged, position: 2200);
      await emit(1, ErikaEventKind.bufferingChanged);
      await emit(1, ErikaEventKind.stateChanged);
      expect(next.position, 0);
      expect(next.isBuffering, isFalse);
      expect(next.state, PlaybackState.paused);
      await emit(2, ErikaEventKind.positionChanged, position: 150);
      expect(next.position, 150);
      expect(calls.where((c) => c.method == 'dispose').length, 1);
      expect(calls.where((c) => c.method == 'stop'), isEmpty);
    } finally {
      holdDispose!.complete();
      await first.disposeAsync();
      await next.disposeAsync();
    }
  });

  test('an in-flight open does not block exit or reopening on a new ID',
      () async {
    holdOpen = Completer<void>();
    final first = Player.withDelegate(ErikaPlayerAdapter())..media = 'slow.mkv';
    final opening = first.prepare();
    await Future<void>.delayed(Duration.zero);
    expect(calls.where((c) => c.method == 'open').length, 1);
    final next = first.resetAfterMediaExit()..media = 'next.mkv';
    try {
      await next.prepare().timeout(const Duration(seconds: 1));
      expect(calls.where((c) => c.method == 'dispose').length, 1);
      expect(
          calls.lastWhere((c) => c.method == 'open').arguments['playerId'], 2);
    } finally {
      holdOpen!.complete();
      await opening;
      await first.disposeAsync();
      await next.disposeAsync();
    }
  });

  test('a second exit cancels an open queued behind native creation', () async {
    final first = Player.withDelegate(ErikaPlayerAdapter())
      ..media = 'first.mkv';
    await first.prepare();
    holdDispose = Completer<void>();
    final second = first.resetAfterMediaExit()..media = 'second.mkv';
    final queued = second.prepare();
    final third = second.resetAfterMediaExit();
    try {
      await queued;
      expect(
          calls.where((c) => c.method == 'open').map((c) => c.arguments['uri']),
          ['first.mkv']);
      expect(third.resetAfterMediaExit(), same(third));
      third.media = 'third.mkv';
      await third.prepare();
      expect(calls.lastWhere((c) => c.method == 'open').arguments['uri'],
          'third.mkv');
    } finally {
      holdDispose!.complete();
      await Future.wait(
          [first.disposeAsync(), second.disposeAsync(), third.disposeAsync()]);
    }
  });

  test(
      'kernel swap keeps the current player listenable until its owner disposes it',
      () async {
    final first = Player.withDelegate(ErikaPlayerAdapter())
      ..media = 'first.mkv';
    await first.prepare();
    expect(first.resetAfterMediaExit(switchingKernel: true), same(first));
    void listener() {}
    first.buffering.addListener(listener);
    first.textureId.addListener(listener);
    first.buffering.removeListener(listener);
    first.textureId.removeListener(listener);
    expect(calls.where((call) => call.method == 'dispose'), isEmpty);
    await first.disposeAsync();
  });

  test('retired player ignores stale seeks and selections', () async {
    final first = Player.withDelegate(ErikaPlayerAdapter())
      ..media = 'first.mkv';
    await first.prepare();
    final next = first.resetAfterMediaExit();
    try {
      await first.seekAndWait(position: 3000);
      expect(first.position, 0);
      first.activeSubtitleTracks = [4];
      expect(first.activeSubtitleTracks, isEmpty);
      expect(await first.snapshot(), isNull);
      final replacement = first.resetAfterMediaExit();
      expect(replacement, isNot(same(first)));
      await replacement.disposeAsync();
    } finally {
      await first.disposeAsync();
      await next.disposeAsync();
    }
  });

  Future<({VideoPlayerState state, File a, File b})> createPlaybackFixture(
      {bool mockDanmaku = false}) async {
    final directory = await Directory.systemTemp.createTemp('erika_exit_');
    const paths = MethodChannel('plugins.flutter.io/path_provider');
    messenger.setMockMethodCallHandler(paths, (_) async => directory.path);
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    SharedPreferences.setMockInitialValues({
      'player_kernel_type': PlayerKernelType.erika.index,
      if (mockDanmaku) 'dandanplay_server_mode': 'custom',
      if (mockDanmaku) 'dandanplay_server_url': 'https://fixture.test',
    });
    await PlayerFactory.initialize();
    final state = VideoPlayerState();
    await state.initialDanmakuSettingsReady;
    emitDuration = true;
    final a = await File('${directory.path}/a.mkv').create();
    final b = await File('${directory.path}/b.mkv').create();
    addTearDown(() async {
      if (holdScreenshot != null && !holdScreenshot!.isCompleted) {
        holdScreenshot!.complete();
      }
      state.dispose();
      await PlaybackPositionStore.instance.flush();
      await WatchHistoryDatabase.instance.close();
      WatchHistoryManager.resetForTesting();
      messenger.setMockMethodCallHandler(paths, null);
      await directory.delete(recursive: true);
    });
    return (state: state, a: a, b: b);
  }

  Future<void> runPlayback(Player player, String method) =>
      method == 'play' ? player.playDirectly() : player.pauseDirectly();

  for (final method in ['play', 'pause']) {
    test('a second toggle wins while $method is awaiting its native reply',
        () async {
      final fixture = await createPlaybackFixture();
      final state = fixture.state;
      await state.initializePlayer(fixture.a.path, manualMatchHandled: true);
      if (method == 'play') {
        state.pause();
        await Future<void>.delayed(Duration.zero);
      }
      final previous = calls.length;
      heldMethod = method;
      holdPlayback = Completer<void>();
      state.togglePlayPause();
      await Future<void>.delayed(Duration.zero);
      state.togglePlayPause();
      holdPlayback!.complete();
      await Future<void>.delayed(Duration.zero);
      final actions = calls
          .skip(previous)
          .map((call) => call.method)
          .where((m) => m == 'play' || m == 'pause');
      expect(actions, [method, method == 'play' ? 'pause' : 'play']);
      expect(state.status,
          method == 'play' ? PlayerStatus.paused : PlayerStatus.playing);
      expect(state.player.state,
          method == 'play' ? PlaybackState.paused : PlaybackState.playing);
    });

    test('stop cancels the outstanding $method command on the same player',
        () async {
      final fixture = await createPlaybackFixture();
      final state = fixture.state;
      await state.initializePlayer(fixture.a.path, manualMatchHandled: true);
      if (method == 'play') {
        state.pause();
        await Future<void>.delayed(Duration.zero);
      }
      heldMethod = method;
      holdPlayback = Completer<void>();
      state.togglePlayPause();
      await Future<void>.delayed(Duration.zero);
      await state.stop();
      holdPlayback!.complete();
      await Future<void>.delayed(Duration.zero);
      expect(state.status, PlayerStatus.idle);
      expect(state.player.state, PlaybackState.stopped);
      expect(state.currentVideoPath, isNull);
    });

    test('$method on a retired adapter never reaches the plugin', () async {
      final first = Player.withDelegate(ErikaPlayerAdapter())..media = 'a';
      await first.prepare();
      if (method == 'pause') await first.playDirectly();
      final next = first.resetAfterMediaExit();
      addTearDown(next.disposeAsync);
      final count = calls.where((c) => c.method == method).length;
      await runPlayback(first, method);
      expect(calls.where((c) => c.method == method), hasLength(count));
    });

    test('active $method still reports a native error', () async {
      final active = Player.withDelegate(ErikaPlayerAdapter())..media = 'a';
      addTearDown(active.disposeAsync);
      await active.prepare();
      if (method == 'pause') await active.playDirectly();
      heldMethod = method;
      holdPlayback = Completer<void>();
      final error = expectLater(
          runPlayback(active, method), throwsA(isA<PlatformException>()));
      await Future<void>.delayed(Duration.zero);
      holdPlayback!.completeError(PlatformException(code: 'PLAYBACK_FAILED'));
      await error;
    });

    for (final rejected in [false, true]) {
      test('retirement cancels a pending $method (native rejection: $rejected)',
          () async {
        final first = Player.withDelegate(ErikaPlayerAdapter())..media = 'a';
        await first.prepare();
        if (method == 'pause') await first.playDirectly();
        final previous = first.state;
        heldMethod = method;
        holdPlayback = Completer<void>();
        final pending = runPlayback(first, method);
        await Future<void>.delayed(Duration.zero);
        expect(calls.where((c) => c.method == method), isNotEmpty);
        final next = first.resetAfterMediaExit();
        addTearDown(next.disposeAsync);
        if (rejected) {
          holdPlayback!.completeError(PlatformException(code: 'RETIRED'));
        } else {
          holdPlayback!.complete();
        }
        await pending;
        expect(first.state, previous);
        expect(next.state, PlaybackState.stopped);
      });
    }

    test(
        'a late native $method completion cannot change the idle UI after exit',
        () async {
      final fixture = await createPlaybackFixture();
      final state = fixture.state;
      await state.initializePlayer(fixture.a.path, manualMatchHandled: true);
      if (method == 'play') {
        state.pause();
        await Future<void>.delayed(Duration.zero);
        expect(state.status, PlayerStatus.paused);
      }
      final previous = calls.where((c) => c.method == method).length;
      heldMethod = method;
      holdPlayback = Completer<void>();
      if (method == 'play') {
        state.play();
      } else {
        state.pause();
      }
      await Future<void>.delayed(Duration.zero);
      expect(calls.where((c) => c.method == method), hasLength(previous + 1));
      await state.resetPlayer();
      expect(state.status, PlayerStatus.idle);
      holdPlayback!.complete();
      await Future<void>.delayed(Duration.zero);
      expect(state.status, PlayerStatus.idle);
    });
  }

  for (final action in ['dismiss', 'pause', 'stop', 'already paused', 'wait']) {
    testWidgets('send dialog respects $action on its own playback',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      VideoPlayerState? active;
      try {
        await tester.pumpWidget(
          ChangeNotifierProvider(
            create: (_) => AppearanceSettingsProvider(),
            child: const MaterialApp(home: Scaffold(body: Text('Video'))),
          ),
        );
        final context = tester.element(find.text('Video'));
        await tester.runAsync(() async {
          final fixture = await createPlaybackFixture();
          final state = active = fixture.state;
          await state.initializePlayer(
            fixture.a.path,
            episodeFileSelectionHandled: true,
            manualMatchHandled: true,
            startPaused: action == 'already paused',
            historyItem: WatchHistoryItem(
              filePath: fixture.a.path,
              animeName: 'Example',
              episodeId: 17,
              watchProgress: 0,
              lastPosition: 0,
              duration: 12000,
              lastWatchTime: DateTime(2026),
            ),
          );
          await state.toggleTimelineDanmaku(false);
          state.setContext(context);
          state.seekTo(const Duration(milliseconds: 3456));
        });
        final state = active!;
        final initial = calls.length;
        if (action == 'wait') {
          heldMethod = 'pause';
          holdPlayback = Completer<void>();
        }
        late Future<void> dialog;
        await tester.runAsync(() async {
          // Pause persists progress in a real isolate.
          dialog = state.showSendDanmakuDialog();
          await PlaybackPositionStore.instance.flush();
        });
        await tester.pump();
        if (action == 'wait') {
          unawaited(state.showSendDanmakuDialog());
          await tester.pump();
          expect(find.byType(SendDanmakuDialogContent), findsNothing);
          await tester.runAsync(() async {
            holdPlayback!.complete();
            await Future<void>.delayed(Duration.zero);
          });
        }
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(state.status, PlayerStatus.paused);
        final form = tester.widget<SendDanmakuDialogContent>(
          find.byType(SendDanmakuDialogContent),
        );
        if (action == 'pause') state.pause();
        if (action == 'stop') await state.stop();
        form.onDanmakuSent!({'time': 3.456, 'content': 'local'});
        final echo = state.danmakuList.any((row) => row['content'] == 'local');
        DanmakuDialogManager().closeCurrentDialog();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.runAsync(() => dialog.timeout(const Duration(seconds: 3)));
        final shouldPlay = action == 'dismiss' || action == 'wait';
        final expected = action == 'stop'
            ? PlayerStatus.idle
            : shouldPlay
                ? PlayerStatus.playing
                : PlayerStatus.paused;
        expect(state.status, expected);
        expect(form.currentTime, 3.456);
        expect(form.episodeId, 17);
        expect(echo, action != 'stop');
        expect(calls.skip(initial).where((c) => c.method == 'play'),
            hasLength(shouldPlay ? 1 : 0));
        expect(calls.skip(initial).where((c) => c.method == 'pause'),
            hasLength(action == 'already paused' ? 0 : 1));
      } finally {
        if (holdPlayback != null && !holdPlayback!.isCompleted) {
          holdPlayback!.complete();
        }
        DanmakuDialogManager().closeCurrentDialog();
        await tester.runAsync(() async => active?.stop());
        await tester.pump(const Duration(seconds: 5));
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }

  testWidgets('fast startup loads sidecars once when the first frame is paused',
      (tester) async {
    try {
      await tester.pumpWidget(ChangeNotifierProvider<SettingsProvider>(
        create: (_) => _FastSettings(),
        child: const SizedBox(),
      ));
      final context = tester.element(find.byType(SizedBox));
      await tester.runAsync(() async {
        final fixture = await createPlaybackFixture();
        final state = fixture.state;
        state.setContext(context);
        final loaded = Completer<void>();
        final paths = <String>[];
        state.nextLocalDanmakuLoader = (path) async {
          paths.add(path);
          if (!loaded.isCompleted) loaded.complete();
          return true;
        };
        await state.initializePlayer(fixture.a.path,
            manualMatchHandled: true,
            episodeFileSelectionHandled: true,
            startPaused: true);
        expect(state.status, PlayerStatus.paused);
        await loaded.future.timeout(const Duration(seconds: 2));
        expect(state.status, PlayerStatus.paused);
        state.play();
        await Future<void>.delayed(Duration.zero);
        expect(paths, [fixture.a.path]);
        await state.stop();
      });
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  for (final pending in [false, true]) {
    test('a kernel handoff retries a missing remote track (pending=$pending)',
        () async {
      final fixture = await createPlaybackFixture(mockDanmaku: true);
      final state = fixture.state;
      await state.setIntroSkipEnabled(false);
      await state.toggleTimelineDanmaku(false);
      await state.initializePlayer(fixture.a.path,
          startPaused: true, manualMatchHandled: true, mediaKey: 'file:a');
      await state.loadDanmakuFromLocal({
        'comments': [
          {'content': 'local', 'time': 1.0}
        ]
      }, trackName: 'local');
      final episode = pending ? 8800101 : 8800102;
      final requested = Completer<void>();
      final release = Completer<void>();
      await http.runWithClient(() async {
        final first = state.loadDanmaku('$episode', '88', autoOffset: 1.25);
        await requested.future.timeout(const Duration(seconds: 3));
        if (!pending) await first;
        final snapshot = state.captureDanmakuForKernelSwap();
        expect(snapshot, isNotNull);
        try {
          await state.initializePlayer(fixture.a.path,
              startPaused: true,
              mediaKey: 'file:a',
              manualMatchHandled: true,
              episodeFileSelectionHandled: true,
              historyItem: WatchHistoryItem(
                  filePath: fixture.a.path,
                  animeName: 'Example',
                  animeId: 88,
                  episodeId: episode,
                  watchProgress: 0,
                  lastPosition: 0,
                  duration: 12000,
                  lastWatchTime: DateTime(2026)),
              danmakuSnapshot: snapshot);
          // In-flight requests are coalesced by the comment service.
          release.complete();
          for (var i = 0;
              i < 150 && !state.danmakuTracks.containsKey('dandanplay');
              i++) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
          expect(state.danmakuTracks['dandanplay']?['platformVideoId'],
              '$episode');
          expect(state.danmakuTracks.containsKey('local'), isTrue);
          expect(state.episodeId, episode);
          expect(state.autoDanmakuOffset, 1.25);
        } finally {
          if (!release.isCompleted) release.complete();
          await first;
        }
      },
          () => MockClient((request) async {
                if (request.url.path.endsWith('/$episode')) {
                  if (!requested.isCompleted) {
                    requested.complete();
                    if (!pending) return http.Response('offline', 404);
                    await release.future;
                  }
                  return http.Response(
                      '{"comments":[{"p":"2,1,16777215,0","m":"remote"}]}', 200,
                      headers: {'content-type': 'application/json'});
                }
                return http.Response('offline', 404);
              }));
    });
  }

  test('a kernel handoff preserves selected tracks on this media only',
      () async {
    final fixture = await createPlaybackFixture();
    final state = fixture.state;
    await state.toggleTimelineDanmaku(false);
    await state.initializePlayer(fixture.a.path,
        manualMatchHandled: true, startPaused: true, mediaKey: 'file:a');
    for (final name in ['一', '二']) {
      await state.loadDanmakuFromLocal({
        'comments': [
          {'content': name, 'time': 2.0}
        ]
      }, trackName: name);
    }
    expect(state.status, PlayerStatus.paused);
    state.setDanmakuTrackOffset('一', 1.25);
    state.toggleDanmakuTrack('二', false);
    final snapshot = state.captureDanmakuForKernelSwap();
    expect(snapshot, isNotNull);
    final source = state.danmakuTracks['一']!['danmakuList'];
    await state.initializePlayer(fixture.a.path,
        mediaKey: 'file:a',
        startPaused: true,
        manualMatchHandled: true,
        danmakuSnapshot: snapshot);
    expect(state.status, PlayerStatus.paused);
    expect(state.danmakuList.single['time'], .75);
    expect(state.danmakuTracks['一']!['danmakuList'], same(source));
    expect(state.danmakuTrackEnabled['二'], isFalse);
    state.toggleDanmakuTrack('二', true);
    expect(state.danmakuList, hasLength(2));
    await state.initializePlayer(fixture.a.path,
        mediaKey: 'file:b',
        startPaused: true,
        manualMatchHandled: true,
        danmakuSnapshot: snapshot);
    expect(state.danmakuTracks, isEmpty);
    await state.initializePlayer(fixture.b.path,
        mediaKey: 'file:a',
        startPaused: true,
        manualMatchHandled: true,
        danmakuSnapshot: snapshot);
    expect(state.danmakuTracks, isEmpty);
  });

  for (final lateTrack in [false, true]) {
    test(
        'a fresh player restores subtitle style with no initial tracks (late track: $lateTrack)',
        () async {
      final fixture = await createPlaybackFixture();
      final state = fixture.state;
      await state.initializePlayer(fixture.a.path, manualMatchHandled: true);
      await state.setSubtitleBold(true);
      expect(state.player.activeSubtitleTracks, [0]);
      await state.resetPlayer();
      reportSubtitles = false;
      await state.initializePlayer(fixture.b.path, manualMatchHandled: true);
      expect(state.player.activeSubtitleTracks, isEmpty);
      final newId =
          calls.lastWhere((c) => c.method == 'open').arguments['playerId'];
      if (lateTrack) {
        await emit(newId, ErikaEventKind.tracksChanged, withSubtitles: true);
        expect(state.player.activeSubtitleTracks, [0]);
        expect(
            calls.where((c) =>
                c.method == 'setSubtitleStyle' &&
                c.arguments['playerId'] == newId &&
                c.arguments['bold'] == true),
            isNotEmpty);
      }
      reportSubtitles = true;
      await state.initializePlayer(fixture.a.path, manualMatchHandled: true);
      expect(state.player.activeSubtitleTracks, [0]);
      final commands =
          calls.where((c) => c.arguments?['playerId'] == newId).toList();
      expect(commands.where((c) => c.method == 'open'), hasLength(2));
      expect(
          commands.where((c) =>
              c.method == 'setSubtitleStyle' && c.arguments['bold'] == true),
          isNotEmpty);
    });
  }

  test(
      'reopening during the exit screenshot uses a new native player before the screenshot finishes',
      () async {
    final (:state, :a, :b) = await createPlaybackFixture();
    final first = state.player;
    await state.initializePlayer(a.path, manualMatchHandled: true);
    expect(state.currentVideoPath, a.path, reason: state.error);
    expect(state.hasVideo, isTrue, reason: state.error);
    await state.setPlaybackRate(1.5);
    await state.setSubtitleBold(true);
    await state.setRememberDanmakuOffset(true);
    state.setManualDanmakuOffset(0.75);
    holdScreenshot = Completer<void>();
    await state.handleBackButton();
    expect(calls.any((call) => call.method == 'screenshot'), isTrue);
    final exiting = state.resetPlayer();
    await state.initializePlayer(b.path, manualMatchHandled: true);
    expect(state.player, isNot(same(first)));
    final newId =
        calls.lastWhere((c) => c.method == 'open').arguments['playerId'];
    expect(
        newId,
        isNot(
            calls.firstWhere((c) => c.method == 'open').arguments['playerId']));
    final newCalls =
        calls.where((call) => call.arguments?['playerId'] == newId).toList();
    final methods = newCalls.map((call) => call.method).toList();
    final play = methods.indexOf('play');
    expect(play, greaterThanOrEqualTo(0));
    expect(methods.indexOf('setPlaybackRate'), inInclusiveRange(0, play - 1));
    expect(
        newCalls
            .firstWhere((call) => call.method == 'setPlaybackRate')
            .arguments['rate'],
        1.5);
    expect(methods.indexOf('setSubtitleStyle'), inInclusiveRange(0, play - 1));
    expect(
        newCalls
            .firstWhere((call) => call.method == 'setSubtitleStyle')
            .arguments['bold'],
        isTrue);
    expect(
        newCalls
            .lastWhere((call) => call.method == 'setDanmakuGlobalOffset')
            .arguments['offsetMicros'],
        750000);
    expect(
        newCalls
            .lastWhere((call) => call.method == 'setVolume')
            .arguments['volume'],
        greaterThan(0));

    holdScreenshot!.complete();
    await exiting;
    expect(state.currentVideoPath, b.path);
    // An episode switch without an explicit exit keeps its existing player.
    final second = state.player;
    await state.initializePlayer(a.path, manualMatchHandled: true);
    expect(state.player, same(second));
    expect(calls.lastWhere((c) => c.method == 'open').arguments['playerId'],
        newId);
  });

  testWidgets('the same overlay element can replace a blocked player',
      (tester) async {
    final first = ErikaPlayerAdapter(sessionOwned: true);
    final second = ErikaPlayerAdapter(sessionOwned: true);
    final attach = holdFirstAttach = Completer<void>();
    try {
      await tester.pumpWidget(first.buildPlatformVideoSurface());
      await tester.pump();
      final original = tester.element(find.byType(SizedBox).first);
      expect(
          calls.where((call) => call.method == 'attachOverlay'), hasLength(1));
      await tester.pumpWidget(second.buildPlatformVideoSurface());
      await tester.pump();
      expect(tester.element(find.byType(SizedBox).first), same(original));
      expect(
          calls
              .where((call) => call.method == 'attachOverlay')
              .map((call) => call.arguments['playerId']),
          [1, 2]);
      expect(
          calls
              .where((call) => call.method == 'detachOverlay')
              .map((call) => call.arguments['playerId']),
          [1]);
      attach.complete();
      await tester.pump();
      await tester.pump();
      expect(
          calls.where((call) => call.method == 'attachOverlay'), hasLength(2));
    } finally {
      if (!attach.isCompleted) attach.complete();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await first.disposeAsync();
      await second.disposeAsync();
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets(
      'a mounted surface can attach the new player while the old attach is pending',
      (tester) async {
    SharedPreferences.setMockInitialValues({
      'player_kernel_type': PlayerKernelType.videoPlayer.index,
    });
    await PlayerFactory.initialize();
    final state = VideoPlayerState();
    state.player = Player.withDelegate(ErikaPlayerAdapter())..media = 'a.mkv';
    holdFirstAttach = Completer<void>();
    Future<void> renderSurface() => tester.pumpWidget(KeyedSubtree(
          key: ValueKey(state.playerSurfaceGeneration),
          child: state.player.buildPlatformVideoSurface()!,
        ));
    try {
      await renderSurface();
      await tester.pump();
      expect(calls.where((c) => c.method == 'attachOverlay'), hasLength(1));
      await state.resetPlayer();
      state.player.media = 'b.mkv';
      await renderSurface();
      await tester.pump();
      final attached = calls
          .where((c) => c.method == 'attachOverlay')
          .map((c) => c.arguments['playerId'])
          .toList();
      expect(attached, hasLength(2));
      expect(attached.last, isNot(attached.first));
    } finally {
      holdFirstAttach!.complete();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      state.dispose();
      debugDefaultTargetPlatformOverride = null;
    }
  });

  test('idle and failed open can be followed by another media', () async {
    final first = Player.withDelegate(ErikaPlayerAdapter());
    expect(first.resetAfterMediaExit(), same(first));
    expect(calls, isEmpty);
    failOpen = true;
    first.media = 'bad.mkv';
    await expectLater(first.prepare(), throwsA(isA<PlatformException>()));
    final next = first.resetAfterMediaExit()..media = 'next.mkv';
    await next.prepare();
    expect(next.state, PlaybackState.paused);
    await first.disposeAsync();
    await next.disposeAsync();
  });
}
