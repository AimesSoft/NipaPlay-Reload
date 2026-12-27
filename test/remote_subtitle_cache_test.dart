import 'dart:io';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/services/remote_subtitle_service.dart';
import 'package:nipaplay/services/webdav_service.dart';
import 'package:nipaplay/utils/storage_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationDocumentsPath() async => path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('same-name subtitles keep distinct cache paths and offline contents',
      () async {
    SharedPreferences.setMockInitialValues({});
    final dir = await Directory.systemTemp.createTemp('subtitle_cache_');
    final previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(dir.path);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final port = server.port;
    server.listen((request) async {
      request.response.write(request.uri.path);
      await request.response.close();
    });
    SharedRemoteSubtitleCandidate candidate(String episode) =>
        SharedRemoteSubtitleCandidate(
          shareId: episode,
          fileName: 'zh.srt',
          subtitleUri: Uri.parse('http://127.0.0.1:$port/$episode/zh.srt'),
          authorizationHeader: null,
          isLikelyMatch: true,
          name: 'zh.srt',
          extension: '.srt',
        );
    try {
      final first = await RemoteSubtitleService.instance
          .ensureSubtitleCached(candidate('A'));
      final second = await RemoteSubtitleService.instance
          .ensureSubtitleCached(candidate('B'));
      expect(first, isNot(second));
      expect(await File(first).readAsString(), '/A/zh.srt');
      expect(await File(second).readAsString(), '/B/zh.srt');
      await server.close(force: true);
      expect(
          await RemoteSubtitleService.instance
              .ensureSubtitleCached(candidate('A')),
          first);
      expect(await File(first).readAsString(), '/A/zh.srt');
    } finally {
      await server.close(force: true);
      await StorageService.clearCustomStoragePath();
      PathProviderPlatform.instance = previousPaths;
      await dir.delete(recursive: true);
    }
  });

  group('共享字幕下载', () {
    late HttpServer server;
    late Directory directory;
    late String body;
    late int requests;
    late int status;
    late String? range;
    final service = RemoteSubtitleService.instance;
    SharedRemoteSubtitleCandidate candidate({
      String account = 'A',
      String share = 'show',
      String name = '副标题.srt',
      String ext = '.srt',
      int? size,
      String? modified,
    }) =>
        SharedRemoteSubtitleCandidate(
          shareId: share,
          fileName: name,
          subtitleUri: Uri.http(
              '127.0.0.1:${server.port}', '/library/subtitle', {'name': name}),
          authorizationHeader: 'Bearer mock-$account',
          isLikelyMatch: true,
          name: name,
          extension: ext,
          fileSize: size,
          lastModified: modified,
        );

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      directory = await Directory.systemTemp.createTemp('np-shared-sub-');
      StorageService.debugAppStorageDirectoryOverride = directory;
      body = 'complete';
      requests = 0;
      status = 200;
      range = null;
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        requests++;
        final response = request.response;
        response.statusCode = status;
        if (range != null) response.headers.set('content-range', range!);
        if (request.uri.queryParameters['name']?.endsWith('.sub') == true) {
          response.add([0, 0, 1, 0xba, 0, 0, 0, 1]);
        } else {
          response.add(utf8.encode(
              request.headers.value('authorization') == 'Bearer mock-B'
                  ? 'different'
                  : body));
        }
        try {
          await response.close();
        } on IOException {
          // A partial download may be rejected before draining the body.
        }
      });
    });

    tearDown(() async {
      await server.close(force: true);
      StorageService.debugAppStorageDirectoryOverride = null;
      await directory.delete(recursive: true);
    });

    test('同一资源并发加载不会跨账号或跨分享混用缓存', () async {
      final result = await Future.wait([
        service.ensureSubtitleCached(candidate()),
        service.ensureSubtitleCached(candidate(account: 'B')),
        service.ensureSubtitleCached(candidate(share: 'other')),
        service.ensureSubtitleCached(candidate()),
      ]);
      expect(result.toSet(), hasLength(3));
      expect(requests, 3);
      expect(result.first, result.last);
      expect(await File(result.first).readAsString(), 'complete');
      expect(await File(result[1]).readAsString(), 'different');
      for (final path in result) {
        expect(path, isNot(contains('mock-')));
      }
    });

    test('VobSub 索引和位图不跨账号配对', () async {
      final index = candidate(name: 'Show.idx', ext: '.idx');
      final bitmap = candidate(account: 'B', name: 'Show.sub', ext: '.sub');
      await expectLater(
          service.ensureSubtitleCached(index, allCandidates: [bitmap]),
          throwsStateError);
      expect(requests, 0);
    });

    for (final header in [null, 'bytes 0-3/20', 'bytes 4-7/8', 'bytes 0-3/*']) {
      test('拒绝部分 206 $header，强制刷新失败时保留完整文件', () async {
        final source = candidate();
        final first = await service.ensureSubtitleCached(source);
        body = 'part';
        status = 206;
        range = header;
        await expectLater(
            service.ensureSubtitleCached(source, forceRefresh: true),
            throwsA(isA<HttpException>()));
        expect(await File(first).readAsString(), 'complete');
        expect(await service.ensureSubtitleCached(source), first);
        expect(requests, 2);
      });
    }

    test('完整 206 可用，声明大小不符时普通刷新回退', () async {
      status = 206;
      range = 'bytes 0-7/8';
      final first = await service.ensureSubtitleCached(candidate(size: 8));
      expect(await File(first).readAsString(), 'complete');
      status = 200;
      range = null;
      body = 'part';
      expect(await service.ensureSubtitleCached(candidate(size: 10)), first);
      expect(await File(first).readAsString(), 'complete');
      expect(requests, 2);
    });

    test('WebDAV 不用部分响应覆盖完整字幕', () async {
      final source = WebDavRemoteSubtitleCandidate(
        connection: WebDAVConnection(
            id: 'test',
            name: 'fixture',
            url: 'http://127.0.0.1:${server.port}/dav',
            username: '',
            password: ''),
        remotePath: '/episode.srt',
        name: 'episode.srt',
        extension: '.srt',
      );
      final first = await service.ensureSubtitleCached(source);
      status = 206;
      body = 'half';
      range = 'bytes 0-3/8';
      await expectLater(
        service.ensureSubtitleCached(source, forceRefresh: true),
        throwsA(isA<HttpException>()),
      );
      expect(await File(first).readAsString(), 'complete');
      range = 'bytes 0-3/4';
      await service.ensureSubtitleCached(source, forceRefresh: true);
      expect(await File(first).readAsString(), 'half');
    });

    test('同地址同大小的字幕按修改时间刷新，未变更不重复下载', () async {
      final first = candidate(size: 8, modified: '2026-10-01T01:02:03.012Z');
      final second = candidate(size: 8, modified: '2026-10-01T01:02:03.092Z');
      final old = await service.ensureSubtitleCached(first);
      expect(await service.ensureSubtitleCached(first), old);
      expect(requests, 1);
      body = 'new-data';
      final updated = await service.ensureSubtitleCached(second);
      expect(updated, old);
      expect(await File(updated).readAsString(), 'new-data');
      expect(await service.ensureSubtitleCached(second), updated);
      expect(requests, 2);
    });

    test('并发的新版本不会拿到上一次还未完成的字幕', () async {
      final first = candidate(size: 8, modified: '2026-10-01T01:02:03Z');
      final next = candidate(size: 8, modified: '2026-10-01T01:02:04Z');
      await Future.wait([
        service.ensureSubtitleCached(first),
        service.ensureSubtitleCached(next)
      ]);
      expect(requests, 2);
      await service.ensureSubtitleCached(next);
      expect(requests, 2);
    });

    test('同一版本并发强制刷新只请求一次', () async {
      await service.ensureSubtitleCached(candidate());
      await Future.wait([
        for (int i = 0; i < 5; i++)
          service.ensureSubtitleCached(candidate(), forceRefresh: true),
      ]);
      expect(requests, 2);
    });

    test('中文和表情组成的超长文件名缓存后仍可显示原名', () async {
      final name = '${"中" * 79}🟠${"测试🟠" * 32}.srt';
      final source = candidate(name: name);
      final saved = await service.ensureSubtitleCached(source);
      expect(await File(saved).readAsString(), 'complete');
      expect(await service.lookupDisplayName(saved), name);
      expect(await service.ensureSubtitleCached(source), saved);
      expect(requests, 1);
    });
  });
}
