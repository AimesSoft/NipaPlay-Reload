import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/player_abstraction/media_kit_player_adapter.dart';
import 'package:nipaplay/player_abstraction/player_abstraction.dart';
import 'package:nipaplay/utils/storage_service.dart';
import 'package:nipaplay/utils/subtitle_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Player extends Fake implements MediaKitPlayerAdapter {
  final loaded = <String>[];
  final directories = <String>[];

  @override
  bool get supportsExternalSubtitles => true;
  @override
  List<int> activeSubtitleTracks = [];
  @override
  PlayerMediaInfo get mediaInfo => PlayerMediaInfo(duration: 10000);
  @override
  void setMedia(String path, PlayerMediaType type) {
    if (path.isNotEmpty) loaded.add(path);
  }

  @override
  String? getProperty(String name) =>
      name == 'sub-fonts-dir' ? directories.lastOrNull : null;
  @override
  void setProperty(String name, String value) {
    if (name == 'sub-fonts-dir') directories.add(value);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  late Directory root;
  late _Player player;
  late SubtitleManager manager;
  late HttpServer server;
  late String video;
  late List<String> fonts;
  late List<String> requests;
  late int active;
  late int peak;
  late Completer<void> downloading;
  late Completer<void> release;
  late bool block;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    root = await Directory.systemTemp.createTemp('np-ass-');
    StorageService.debugAppStorageDirectoryOverride = root;
    player = _Player();
    manager = SubtitleManager(player: Player.withDelegate(player));
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    video =
        'http://127.0.0.1:${server.port}/api/media/local/share/episodes/show1/stream';
    manager.setCurrentVideoPath(video);
    fonts = [];
    requests = [];
    active = 0;
    peak = 0;
    block = false;
    downloading = Completer<void>();
    release = Completer<void>();
    server.listen((request) async {
      final response = request.response;
      try {
        switch (request.uri.pathSegments.last) {
          case 'subtitles':
            response.write(jsonEncode({
              'items': [
                {'name': 'show.SC.ass', 'isLikelyMatch': true}
              ]
            }));
          case 'subtitle':
            response.write('[Script Info]\nScriptType: v4.00+\n[Events]\n'
                'Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n'
                'Dialogue: 0,0:00:00.00,0:00:05.00,Default,,0,0,0,,demo\n');
          case 'fonts':
            response.write(jsonEncode({
              'items': [
                for (final name in fonts) {'name': name, 'isLikelyMatch': true}
              ]
            }));
          case 'font':
            final name = request.uri.queryParameters['name']!;
            requests.add(name);
            active++;
            if (active > peak) peak = active;
            if (!downloading.isCompleted) downloading.complete();
            try {
              if (block) await release.future;
              await Future<void>.delayed(const Duration(milliseconds: 35));
              if (name == 'valid.ttf') {
                await response.addStream(File('assets/subfont.ttf').openRead());
              } else {
                response.statusCode = HttpStatus.notFound;
              }
            } finally {
              active--;
            }
          default:
            response.statusCode = HttpStatus.notFound;
        }
        await response.close();
      } on IOException {
        // The manager may have moved on to another source.
      }
    });
  });

  tearDown(() async {
    if (!release.isCompleted) release.complete();
    manager.dispose();
    await manager.pendingRemoteFonts;
    await server.close(force: true);
    StorageService.debugAppStorageDirectoryOverride = null;
    await root.delete(recursive: true);
  });

  for (final available in [
    <String>[],
    ['missing.ttf']
  ]) {
    test('没有可用远程字体时只挂载一次 ASS $available', () async {
      fonts = available;
      await manager.autoDetectAndLoadSubtitle(video);
      await manager.pendingRemoteFonts;
      expect(requests, fonts);
      expect(player.directories, isEmpty);
      expect(player.loaded, hasLength(1));
    });
  }

  test('去重后有限并行，部分成功时只刷新一次且保留叠加字幕', () async {
    fonts = [
      'missing.ttf',
      'missing.ttf',
      'bad.ttf',
      'other.ttf',
      'valid.ttf',
      'z.otf'
    ];
    block = true;
    await manager.autoDetectAndLoadSubtitle(video);
    await downloading.future.timeout(const Duration(seconds: 2));
    final ass = player.loaded.single;
    final extra = await File('${root.path}/overlay.srt').writeAsString(
      '1\n00:00:00,000 --> 00:00:08,000\nOverlay\n',
    );
    await manager.addExternalSubtitleToStack(extra.path);
    release.complete();
    await manager.pendingRemoteFonts;
    expect(player.loaded, [ass, ass]);
    expect(manager.getAllActiveExternalSubtitlePaths(),
        unorderedEquals([ass, extra.path]));
    expect(player.directories.single, endsWith('subtitle_fonts'));
    expect(requests, unorderedEquals(fonts.toSet()));
    expect(peak, inInclusiveRange(2, 3));
  });

  test('已使用缓存字体目录的复播只挂载一次', () async {
    fonts = ['valid.ttf'];
    await manager.autoDetectAndLoadSubtitle(video);
    await manager.pendingRemoteFonts;
    expect(player.loaded, hasLength(2));
    manager.setCurrentVideoPath('other.mkv');
    manager.clearExternalSubtitle();
    manager.setCurrentVideoPath(video);
    await manager.autoDetectAndLoadSubtitle(video);
    await manager.pendingRemoteFonts;
    expect(requests, ['valid.ttf']);
    expect(player.directories, hasLength(1));
    expect(player.loaded, hasLength(3));
  });

  test('切集时不修改新视频字体、不重新挂载、不继续发出剩余下载', () async {
    fonts = ['valid.ttf', for (var i = 0; i < 6; i++) 'z$i.ttf'];
    block = true;
    await manager.autoDetectAndLoadSubtitle(video, waitForCandidates: false);
    await downloading.future.timeout(const Duration(seconds: 2));
    manager.setCurrentVideoPath('next.mkv');
    release.complete();
    await manager.pendingRemoteFonts;
    expect(player.directories, isEmpty);
    expect(player.loaded, hasLength(1));
    expect(requests.length, lessThanOrEqualTo(3));
  });
}
