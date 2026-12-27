import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/services/remote_subtitle_service.dart';

void main() {
  final service = RemoteSubtitleService.instance;
  late HttpServer server;
  late List<(String, String?, String?)> requests;
  late bool invalid;
  String video(String user) => 'http://$user:demo@127.0.0.1:${server.port}'
      '/prefix/api/media/local/share/episodes/episode/stream?quality=low#test';

  setUp(() async {
    requests = [];
    invalid = false;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final resource = request.uri.pathSegments.last;
      final auth = request.headers.value('authorization');
      requests.add((resource, auth, request.uri.queryParameters['path']));
      final ext = switch (resource) {
        'fonts' => 'ttf',
        'audio' => 'mka',
        _ => 'srt',
      };
      final name =
          auth == 'Basic ${base64Encode(utf8.encode('B:demo'))}' ? 'B' : 'A';
      final items = [
        {
          'name': '$name.$ext',
          'isLikelyMatch': true,
          'fileSize': '42',
          'lastModified': '2026-10-03T09:11:12Z'
        },
        {'name': '$name.$ext'},
        {'name': 'wrong.exe'},
        {'name': 'alone.idx'},
        'bad',
      ];
      await Future<void>.delayed(const Duration(milliseconds: 24));
      request.response.write(invalid
          ? 'not-json'
          : jsonEncode(
              request.uri.path.contains('/manage/')
                  ? {
                      'data': {'items': items}
                    }
                  : {'items': items},
            ));
      await request.response.close();
    });
  });
  tearDown(() => server.close(force: true));

  test('共享附件的并发请求按资源及账号合并，列表去重且不携带认证地址', () async {
    Future<void> check(String account) async {
      final responses = await Future.wait([
        service.listCandidatesForVideo(video(account)),
        service.listExternalAudioForVideo(video(account)),
        service.listFontsForVideo(video(account)),
      ]);
      for (final items in responses) {
        expect(items, hasLength(1));
      }
      final sub = responses[0].single as SharedRemoteSubtitleCandidate;
      final audio = responses[1].single as RemoteAudioCandidate;
      final font = responses[2].single as RemoteFontCandidate;
      expect([sub.name, audio.name, font.name],
          ['$account.srt', '$account.mka', '$account.ttf']);
      expect([sub.fileSize, audio.fileSize, font.fileSize], everyElement(42));
      expect([sub.isLikelyMatch, audio.isLikelyMatch, font.isLikelyMatch],
          everyElement(isTrue));
      for (final uri in [sub.subtitleUri, audio.audioUri, font.fontUri]) {
        expect(uri.userInfo, isEmpty);
        expect(uri.path,
            startsWith('/prefix/api/media/local/share/episodes/episode/'));
        expect(uri.queryParameters.keys, ['name']);
      }
      final header = 'Basic ${base64Encode(utf8.encode('$account:demo'))}';
      expect([
        sub.authorizationHeader,
        audio.authorizationHeader,
        font.authorizationHeader
      ], everyElement(header));
    }

    await Future.wait([for (var i = 0; i < 4; i++) check('A'), check('B')]);
    expect(requests, hasLength(6));
    expect(requests.toSet(), hasLength(6));
    await check('A');
    expect(requests, hasLength(9));
  });

  test('管理媒体库保留视频路径、兼容 data.items 并允许失败后重试', () async {
    const path = '/番剧/第一 集.mkv';
    final videoPath = Uri.parse(video('A')).replace(
        path: '/api/media/local/manage/stream',
        queryParameters: {'path': path}).toString();
    invalid = true;
    expect(await service.listCandidatesForVideo(videoPath), isEmpty);
    invalid = false;
    final results = await Future.wait([
      service.listCandidatesForVideo(videoPath),
      service.listCandidatesForVideo(videoPath),
    ]);
    final item = results.first.single as SharedRemoteSubtitleCandidate;
    expect(item.subtitleUri.userInfo, isEmpty);
    expect(item.subtitleUri.queryParameters, {'path': path, 'name': 'A.srt'});
    expect(item.shareId, 'manage');
    expect(requests, hasLength(2));
    expect(requests.last.$3, path);
  });
}
