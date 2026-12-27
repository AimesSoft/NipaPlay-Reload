import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/player_abstraction/mdk_player_adapter_io.dart';
import 'package:nipaplay/player_abstraction/player_abstraction.dart';
import 'package:nipaplay/utils/audio_track_manager.dart';
import 'package:nipaplay/utils/storage_service.dart';

class _Mdk extends Fake implements MdkPlayerAdapter {
  final added = <String>[];
  @override
  Future<bool> attachExternalAudio(String path,
      {bool Function()? isCurrent}) async {
    added.add(path);
    return true;
  }
}

class _Unsupported extends Fake implements AbstractPlayer {}

void main() {
  late Directory dir;
  late HttpServer server;
  late String video;
  late int lists;
  late int downloads;
  late Completer<void> requested;
  late Completer<void> release;
  late _Mdk backend;
  late AudioTrackManager manager;
  late bool match;
  late Completer<void> downloading;
  Completer<void>? finishDownload;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('np-attachments-');
    StorageService.debugAppStorageDirectoryOverride = dir;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    video =
        'http://127.0.0.1:${server.port}/api/media/local/share/episodes/A/stream';
    backend = _Mdk();
    manager = AudioTrackManager(player: Player.withDelegate(backend));
    manager.setCurrentVideoPath(video);
    lists = 0;
    downloads = 0;
    match = true;
    downloading = Completer<void>();
    finishDownload = null;
    requested = Completer<void>();
    release = Completer<void>();
    server.listen((req) async {
      final response = req.response;
      if (req.uri.path.endsWith('/audio')) {
        lists++;
        if (!requested.isCompleted) requested.complete();
        await release.future;
        response.write(jsonEncode({
          'items': [
            {'name': 'wrong.mka', 'isLikelyMatch': false},
            {'name': 'show.mka', 'isLikelyMatch': match, 'size': 4},
          ]
        }));
      } else if (req.uri.path.endsWith('/audio_file')) {
        downloads++;
        if (!downloading.isCompleted) downloading.complete();
        await finishDownload?.future;
        expect(req.uri.queryParameters['name'], 'show.mka');
        response.add([1, 2, 3, 4]);
      } else {
        response.statusCode = 404;
      }
      await response.close();
    });
  });

  tearDown(() async {
    if (!release.isCompleted) release.complete();
    if (finishDownload?.isCompleted == false) finishDownload!.complete();
    await server.close(force: true);
    StorageService.debugAppStorageDirectoryOverride = null;
    await dir.delete(recursive: true);
  });

  for (final change in [
    'episode',
    'stop',
    'kernel',
    'clear',
    'same video reopened'
  ]) {
    test('等待音轨列表时 $change 不发起过期下载或挂载', () async {
      final next = _Mdk();
      final pending = manager.autoDetectAndLoadExternalAudio(video);
      await requested.future.timeout(const Duration(seconds: 2));
      switch (change) {
        case 'episode':
          manager.setCurrentVideoPath('B.mkv');
        case 'stop':
          manager.setCurrentVideoPath(null);
        case 'kernel':
          manager.updatePlayer(Player.withDelegate(next));
        case 'clear':
          manager.clearExternalAudio();
        case 'same video reopened':
          manager.setCurrentVideoPath(null);
          manager.setCurrentVideoPath(video);
      }
      release.complete();
      await pending;
      expect(downloads, 0);
      expect(backend.added, isEmpty);
      expect(next.added, isEmpty);
      expect(manager.externalAudioPath, isNull);
    });
  }

  for (final ext in ['mka', 'MKA']) {
    test('本地同名 $ext 只挂载一次，文件名中的点和中文保持不变', () async {
      final local = await File('${dir.path}/片名.01.mkv').create();
      final audio = await File('${dir.path}/片名.01.$ext').create();
      manager.setCurrentVideoPath(local.path);
      await manager.autoDetectAndLoadExternalAudio(local.path);
      await manager.autoDetectAndLoadExternalAudio(local.path);
      expect(backend.added, hasLength(1));
      expect(await FileSystemEntity.identical(backend.added.single, audio.path),
          isTrue);
    });
  }

  test('直接打开 MKA 本身时不把同一文件作为外挂音轨再加载', () async {
    final path = (await File('${dir.path}/原声.mka').create()).path;
    manager.setCurrentVideoPath(path);
    await manager.autoDetectAndLoadExternalAudio(path);
    expect(backend.added, isEmpty);
  });

  test('下载过程中切集，旧请求不能覆盖下一集的本地音轨', () async {
    release.complete();
    final wait = finishDownload = Completer<void>();
    final pending = manager.autoDetectAndLoadExternalAudio(video);
    await downloading.future.timeout(const Duration(seconds: 3));
    final local = await File('${dir.path}/片名.02.mkv').create();
    final audio = await File('${dir.path}/片名.02.mka').create();
    manager.setCurrentVideoPath(local.path);
    await manager.autoDetectAndLoadExternalAudio(local.path);
    wait.complete();
    await pending;
    expect(backend.added, [audio.path]);
    expect(manager.externalAudioPath, audio.path);
  });

  test('外部初始化任务被取代，音轨检查可以重新发起', () async {
    bool cancelled = false;
    final pending = manager.autoDetectAndLoadExternalAudio(video,
        cancelled: () => cancelled);
    await requested.future.timeout(const Duration(seconds: 3));
    cancelled = true;
    release.complete();
    await pending;
    expect(downloads, 0);
    await manager.autoDetectAndLoadExternalAudio(video);
    expect(downloads, 1);
    expect(backend.added, hasLength(1));
  });

  test('不支持外挂音轨的内核不查询或下载附件', () async {
    release.complete();
    manager.updatePlayer(Player.withDelegate(_Unsupported()));
    manager.setCurrentVideoPath(video);
    await manager.autoDetectAndLoadExternalAudio(video);
    expect(lists, 0);
    expect(downloads, 0);
  });

  test('同一视频并行检查只挂载一次且切集后不保留旧路径', () async {
    final pending = Future.wait([
      for (var i = 0; i < 3; i++) manager.autoDetectAndLoadExternalAudio(video)
    ]);
    await requested.future.timeout(const Duration(seconds: 2));
    release.complete();
    await pending;
    expect(lists, 1);
    expect(downloads, 1);
    expect(backend.added.single, manager.externalAudioPath);
    manager.setCurrentVideoPath('B.mkv');
    expect(manager.externalAudioPath, isNull);
  });

  test('没有匹配音轨时不下载目录中的其他文件', () async {
    match = false;
    release.complete();
    await manager.autoDetectAndLoadExternalAudio(video);
    expect(lists, 1);
    expect(downloads, 0);
    expect(backend.added, isEmpty);
  });
}
