import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nipaplay/services/dandanplay_service_stub.dart' as web;
import 'package:nipaplay/services/web_remote_access_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const old = 'https://old.test';
  const current = 'https://current.test';
  const direct = 'https://direct.test';
  late List<Uri> calls;
  late Completer<void> started, release;

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'dandanplay_server_mode': 'custom',
      'dandanplay_server_url': direct,
    });
    calls = [];
    started = Completer<void>();
    release = Completer<void>();
  });

  tearDown(() {
    if (!release.isCompleted) release.complete();
  });

  Future<http.Response> serve(http.Request request) async {
    final url = request.url;
    calls.add(url);
    if (url.path == '/api/info') {
      if (url.host.startsWith('old')) {
        if (!started.isCompleted) started.complete();
        await release.future;
      }
      return http.Response('{"app":"NipaPlay"}', 200);
    }
    if (url.path == '/api/danmaku/video_info') {
      return http.Response(
          '{"isMatched":true,"comments":[{"content":"old"}]}', 200);
    }
    return http.Response(
        jsonEncode({
          'success': true,
          'bangumi': {'animeTitle': url.host}
        }),
        200);
  }

  Future<String> title(int id) async {
    final response = await web.DandanplayService.getBangumiDetails(id);
    return response['bangumi']['animeTitle'];
  }

  test(
      'concurrent web requests await one relay probe before sending',
      () => http.runWithClient(() async {
            await WebRemoteAccessService.setBaseUrl(old);
            final first = title(7);
            await started.future;
            final second = title(8);
            await Future<void>.delayed(Duration.zero);
            expect(calls.map((e) => e.path), ['/api/info']);
            release.complete();
            expect(
                await Future.wait([first, second]), ['old.test', 'old.test']);
            expect(calls.map((e) => e.path).toSet(), {
              '/api/info',
              '/api/bangumi/detail/7',
              '/api/bangumi/detail/8'
            });
            expect(await web.DandanplayService.getApiBaseUrl(), direct);
          }, () => MockClient(serve)));

  test(
      'a slow earlier probe cannot change the active web relay',
      () => http.runWithClient(() async {
            await WebRemoteAccessService.setBaseUrl('https://old-slow.test');
            final first = title(9);
            await started.future;
            await WebRemoteAccessService.setBaseUrl(current);
            expect(await title(10), 'current.test');
            release.complete();
            await first;
            expect(await title(11), 'current.test');
            expect(calls.where((e) => e.path == '/api/info'), hasLength(2));
          }, () => MockClient(serve)));

  test(
      'changing relays separates cached details for the same anime ID',
      () => http.runWithClient(() async {
            release.complete();
            await WebRemoteAccessService.setBaseUrl(old);
            expect(await title(22), 'old.test');
            await WebRemoteAccessService.setBaseUrl(current);
            expect(await title(22), 'current.test');
            expect(await title(22), 'current.test');
            expect(calls.where((e) => e.path.endsWith('/22')), hasLength(2));
          }, () => MockClient(serve)));

  test(
      'metadata requests work with older web relays and escaped paths',
      () => http.runWithClient(() async {
            await WebRemoteAccessService.setBaseUrl(current);
            const path = '剧集/a+b & #3?.mp4';
            final metadata = await web.DandanplayService.getVideoInfo(
              path,
              includeComments: false,
            );
            expect(calls.last.queryParameters, {
              'videoPath': path,
              'includeComments': 'false',
            });
            expect(metadata['isMatched'], isTrue);
            expect(metadata.containsKey('comments'), isFalse);
            final full = await web.DandanplayService.getVideoInfo(path);
            expect(calls.last.queryParameters, {'videoPath': path});
            expect(full['comments'].single['content'], 'old');
          }, () => MockClient(serve)));
}
