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
