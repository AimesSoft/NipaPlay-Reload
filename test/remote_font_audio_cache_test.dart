import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/services/remote_subtitle_service.dart';
import 'package:nipaplay/services/shared_attachment_cache.dart';
import 'package:nipaplay/utils/storage_service.dart';
import 'package:path/path.dart' as p;

void main() {
  final service = RemoteSubtitleService.instance;
  late Directory root;
  late Directory fonts;
  late HttpServer server;
  late Uri origin;
  late int requests;
  late Future<void> Function(HttpRequest request) respond;

  RemoteFontCandidate font({String path = 'font', String? account}) =>
      RemoteFontCandidate(
        shareId: 'share',
        fileName: 'font.ttf',
        fontUri: origin.resolve(path),
        authorizationHeader: account,
        isLikelyMatch: true,
        name: 'font.ttf',
        extension: '.ttf',
      );
  RemoteAudioCandidate audio({String path = 'audio', String? account}) =>
      RemoteAudioCandidate(
        shareId: 'share',
        fileName: 'track.mka',
        audioUri: origin.resolve(path),
        authorizationHeader: account,
        isLikelyMatch: true,
        name: 'track.mka',
        extension: '.mka',
      );

  setUp(() async {
    root = await Directory.systemTemp.createTemp('nipaplay-shared-cache-');
    StorageService.debugAppStorageDirectoryOverride = root;
    fonts = await Directory(p.join(root.path, 'subtitle_fonts')).create();
    requests = 0;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    origin = Uri.parse('http://127.0.0.1:${server.port}/');
    respond = (request) async {
      if (request.uri.path == '/font') {
        await request.response.addStream(File('assets/subfont.ttf').openRead());
      } else {
        request.response.add([1, 2, 3, 4]);
      }
    };
    server.listen((request) async {
      requests++;
      try {
        await respond(request);
        await request.response.close();
      } on IOException {
        // A rejected partial response can close the connection immediately.
      }
    });
  });
  tearDown(() async {
    await server.close(force: true);
    StorageService.debugAppStorageDirectoryOverride = null;
    await root.delete(recursive: true);
  });

  test('远程字体清理不删除用户导入的字体、临时文件或本次命中的文件', () async {
    final imported = File(p.join(fonts.path, '我的字体.ttf'));
    final handle = await imported.open(mode: FileMode.write);
    await handle.truncate(110 * 1024 * 1024);
    await handle.close();
    await imported.setLastModified(DateTime(2001));
    final downloading = await File(p.join(fonts.path, 'other.ttf.downloading'))
        .writeAsString('partial');
    final path = await service.ensureFontCached(font());
    expect(await service.ensureFontCached(font()), path);
    await Future<void>.delayed(const Duration(milliseconds: 90));
    expect(await imported.exists(), isTrue);
    expect(await downloading.exists(), isTrue);
    expect(await File(path).exists(), isTrue);
    expect(requests, 1);
  });

  for (final isFont in [false, true]) {
    test('同一${isFont ? "字体" : "音轨"}并发读取只发一次请求', () async {
      final paths = await Future.wait(
          List.generate(
              4,
              (_) => isFont
                  ? service.ensureFontCached(font())
                  : service.ensureAudioCached(audio())),
          eagerError: false);
      expect(requests, 1);
      expect(paths.toSet(), hasLength(1));
      expect(await File(paths.first).length(), greaterThan(0));
    });
  }

  test('共享音轨按来源账号隔离', () async {
    respond = (request) async {
      request.response.add([
        request.headers.value(HttpHeaders.authorizationHeader) == 'test-A'
            ? 1
            : 2
      ]);
    };
    final a = await service.ensureAudioCached(audio(account: 'test-A'));
    final b = await service.ensureAudioCached(audio(account: 'test-B'));
    expect(a, isNot(b));
    expect(await File(a).readAsBytes(), [1]);
    expect(await File(b).readAsBytes(), [2]);
    expect(requests, 2);
  });

  test('刷新时不会用部分响应覆盖上一次完整音轨', () async {
    final path = await service.ensureAudioCached(audio());
    respond = (request) async {
      request.response.statusCode = 206;
      request.response.headers.set('Content-Range', 'bytes 0-1/4');
      request.response.add([9, 9]);
    };
    await expectLater(service.ensureAudioCached(audio(), forceRefresh: true),
        throwsA(anything));
    expect(await File(path).readAsBytes(), [1, 2, 3, 4]);
    expect(await service.ensureAudioCached(audio()), path);
    expect(requests, 2);
  });

  test('损坏字体不能替换已有缓存，失败后可重试', () async {
    final original = respond;
    final path = await service.ensureFontCached(font());
    final before = await File(path).length();
    respond = (request) async => request.response.write('unexpected response');
    await expectLater(service.ensureFontCached(font(), forceRefresh: true),
        throwsA(anything));
    expect(await File(path).length(), before);
    respond = original;
    expect(await service.ensureFontCached(font(), forceRefresh: true), path);
    expect(requests, 3);
    expect(
        await fonts
            .list()
            .where((e) => e.path.endsWith('.downloading'))
            .isEmpty,
        isTrue);
  });

  test('服务端修改时间或大小变化后重新下载，忽略 URI 片段', () async {
    final cache = SharedAttachmentCache(fonts: false);
    Future<String> load(String revision,
            {int size = 4, String fragment = ''}) =>
        cache.ensure(
          uri: origin.resolve('audio').replace(fragment: fragment),
          shareId: 'sample',
          authorizationHeader: null,
          extension: '.mka',
          size: size,
          lastModified: revision,
        );
    final first = await load('A');
    expect(await load('A', fragment: 'other'), first);
    expect(requests, 1);
    final updated = await load('B');
    expect(updated, isNot(first));
    expect(requests, 2);
    await expectLater(load('B', size: 5), throwsA(isA<HttpException>()));
    expect(await File(updated).readAsBytes(), [1, 2, 3, 4]);
    expect(requests, 3);
  });

  test('完整的 206 可以使用，范围和长度不符时拒绝', () async {
    var range = 'bytes 0-3/4';
    respond = (request) async {
      request.response.statusCode = 206;
      request.response.headers.set('Content-Range', range);
      request.response.contentLength = 4;
      request.response.add([1, 2, 3, 4]);
    };
    final path = await service.ensureAudioCached(audio());
    expect(await File(path).length(), 4);
    for (final invalid in [
      'bytes 0-3/5',
      'bytes 0-4/5',
      'bytes 1-4/5',
      'bytes 0-3/*',
      'malformed'
    ]) {
      range = invalid;
      await expectLater(service.ensureAudioCached(audio(), forceRefresh: true),
          throwsA(isA<HttpException>()));
    }
    expect(await File(path).readAsBytes(), [1, 2, 3, 4]);
    expect(await File(path).parent.list().length, 1);
  });

  test('超额时回收最旧的下载，保留用户文件、临时文件和本次返回的大音轨', () async {
    final cache = SharedAttachmentCache(fonts: false, maxBytes: 6);
    Future<String> load(String path) => cache.ensure(
        uri: origin.resolve(path),
        shareId: 'abc',
        authorizationHeader: null,
        extension: '.mka');
    final first = File(await load('first'));
    final dir = first.parent;
    final manual = await File(p.join(dir.path, 'manual.mka'))
        .writeAsString('user supplied data');
    final partial = await File(p.join(dir.path, 'other.mka.downloading'))
        .writeAsString('partial');
    final second = File(await load('second'));
    expect(await first.exists(), isFalse);
    expect(await second.exists(), isTrue);
    respond = (request) async => request.response.add(List.filled(10, 1));
    final big = File(await load('big'));
    expect(await big.length(), 10);
    expect(await second.exists(), isFalse);
    expect(await manual.exists(), isTrue);
    expect(await partial.exists(), isTrue);
  });

  test('显式刷新与已有缓存读取重叠时仍向服务端请求', () async {
    await service.ensureAudioCached(audio());
    respond = (request) async => request.response.add([8, 9]);
    final values = await Future.wait([
      service.ensureAudioCached(audio()),
      service.ensureAudioCached(audio(), forceRefresh: true),
    ]);
    expect(requests, 2);
    expect(await File(values.last).readAsBytes(), [8, 9]);
  });
}
