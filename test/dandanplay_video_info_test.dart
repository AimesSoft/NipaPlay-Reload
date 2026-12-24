import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nipaplay/constants/settings_keys.dart';
import 'package:nipaplay/models/watch_history_database.dart';
import 'package:nipaplay/services/concurrent_video_processor.dart';
import 'package:nipaplay/services/dandanplay_service.dart';
import 'package:nipaplay/services/danmaku_cache_manager.dart';
import 'package:nipaplay/services/web_api_service.dart';
import 'package:nipaplay/utils/storage_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shelf/shelf.dart' as shelf;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late File file;
  int sequence = 75000;
  late int id;
  late List<Uri> requests;

  setUpAll(() async {
    temp = await Directory.systemTemp.createTemp('nipaplay_video_lookup_');
    StorageService.debugAppStorageDirectoryOverride = temp;
    await WatchHistoryDatabase.instance.database;
  });
  tearDownAll(() async {
    await WatchHistoryDatabase.instance.close();
    StorageService.debugAppStorageDirectoryOverride = null;
    await temp.delete(recursive: true);
  });
  setUp(() async {
    id = ++sequence;
    requests = [];
    file = File('${temp.path}/episode $id.mp4');
    await file.writeAsString('fixture-$id');
    SharedPreferences.setMockInitialValues({
      'dandanplay_server_mode': 'custom',
      'dandanplay_server_url': 'https://fixture.test',
    });
  });
  tearDown(() async {
    // Drain queued disk writes before removing the isolated directory.
    await DanmakuCacheManager.getDanmakuFromCache('$id');
  });

  Future<http.Response> respond(http.Request req) async {
    requests.add(req.url);
    if (req.url.path == '/api/v2/match') {
      return http.Response(
          jsonEncode({
            'isMatched': true,
            'matches': [
              {
                'animeId': 9123,
                'episodeId': id,
                'animeTitle': 'Show',
                'episodeTitle': 'Episode',
              }
            ],
          }),
          200);
    }
    if (req.url.path == '/api/v2/comment/$id') {
      return http.Response(
          jsonEncode({
            'comments': [
              {'p': '2.1,1,16777215,0', 'm': 'sample'},
            ],
          }),
          200);
    }
    return http.Response('', 404);
  }

  void fixture(String name, Future<void> Function() body) =>
      test(name, () => http.runWithClient(body, () => MockClient(respond)));

  Future<Map<String, dynamic>> webRequest({bool? includeComments}) async {
    final uri = Uri.http('localhost', '/api/danmaku/video_info', {
      'videoPath': file.path,
      if (includeComments != null) 'includeComments': '$includeComments',
    });
    final response = await WebApiService().handleVideoInfoRequest(
      shelf.Request('GET', uri),
    );
    expect(response.statusCode, 200);
    return jsonDecode(await response.readAsString());
  }

  fixture('a library scan only requests the matching metadata', () async {
    final results = await ConcurrentVideoProcessor.processVideos([file]);
    expect(results.single.success, isTrue);
    expect(results.single.historyItem?.episodeId, id);
    expect(requests.map((url) => url.path), ['/api/v2/match']);
    final cached = await DanmakuCacheManager.getDanmakuFromCache('$id');
    expect(cached, isNull);
  });

  fixture('metadata-only HTTP recognition never requests comments', () async {
    final first = await webRequest(includeComments: false);
    expect(first['episodeTitle'], 'Episode');
    expect(first.containsKey('comments'), isFalse);
    final cached = await webRequest(includeComments: false);
    expect(cached['animeTitle'], 'Show');
    expect(cached.containsKey('comments'), isFalse);
    expect(requests.map((url) => url.path), ['/api/v2/match']);

    final complete = await webRequest();
    expect(complete['comments'].single['content'], 'sample');
    expect(requests.map((url) => url.path),
        ['/api/v2/match', '/api/v2/comment/$id']);
  });

  fixture('existing service and web callers still receive comments', () async {
    final direct = await DandanplayService.getVideoInfo(file.path);
    expect(direct['comments'].single['content'], 'sample');
    final response = await webRequest();
    expect(response['comments'].single['content'], 'sample');
    expect(requests.map((url) => url.path),
        ['/api/v2/match', '/api/v2/comment/$id']);
  });

  fixture('simultaneous metadata requests share one match request', () async {
    final batch = await Future.wait(
        List.generate(6, (_) => webRequest(includeComments: false)));
    expect(batch, hasLength(6));
    expect(requests.map((url) => url.path), ['/api/v2/match']);
  });

  fixture('a matching result does not leak across custom providers', () async {
    final first = await webRequest(includeComments: false);
    expect(first['matches'].first['episodeId'], id);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('dandanplay_server_url', 'https://other.test');
    id = ++sequence;
    final second = await webRequest(includeComments: false);
    expect(second['matches'].first['episodeId'], id);
    expect(requests.map((url) => url.host), ['fixture.test', 'other.test']);
  });

  Future<Map<String, dynamic>> identify() =>
      DandanplayService.getVideoInfo(file.path, includeComments: false);

  test('string IDs are usable and arbitrary episode IDs are not titles',
      () async {
    await http.runWithClient(() async {
      final first = await identify();
      expect(first['episodeTitle'], isNull);
      expect(first['matches'].first['episodeId'], 12345678);
      expect(first['matches'].first['animeId'], 15);
      first['matches'].first['episodeId'] = 0;
      final cached = await identify();
      expect(cached['matches'].first['episodeId'], 12345678);
      expect(cached.containsKey('comments'), isFalse);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('video_recognition_cache'),
          isNot(contains('comments')));
    },
        () => MockClient((request) async => http.Response(
              '{"isMatched":true,"comments":[{}],"matches":[{"animeId":"15","episodeId":"12345678"}]}',
              200,
            )));
  });

  test('malformed success can be retried without saving a false match',
      () async {
    var calls = 0;
    await http.runWithClient(() async {
      await expectLater(identify(), throwsA(anything));
      expect((await identify())['isMatched'], isTrue);
      expect(calls, 2);
    },
        () => MockClient((request) async {
              if (++calls == 1) {
                return http.Response('{"isMatched":true,"matches":[{}]}', 200);
              }
              return respond(request);
            }));
  });

  test('provider changes during recognition cannot populate stale results',
      () async {
    final prefs = await SharedPreferences.getInstance();
    await http.runWithClient(() async {
      await expectLater(identify(), throwsA(anything));
      expect(prefs.getString('video_recognition_cache'), isNull);
      final fresh = await identify();
      expect(fresh['matches'].first['episodeId'], id);
      expect(requests.map((e) => e.host), ['fixture.test', 'other.test']);
    },
        () => MockClient((request) async {
              if (requests.isEmpty) {
                await prefs.setString(
                    'dandanplay_server_url', 'https://other.test');
              }
              return respond(request);
            }));
  });

  for (final unavailable in ['search', 'details', 'disabled']) {
    test('filename fallback can recover after $unavailable', () async {
      file = await file.rename('${temp.path}/Sample Show $id - 01.mp4');
      final prefs = await SharedPreferences.getInstance();
      const setting = SettingsKeys.autoMatchDanmakuFirstSearchResultOnHashFail;
      await prefs.setBool(setting, unavailable != 'disabled');
      var retry = false;
      await http.runWithClient(() async {
        expect((await identify())['isMatched'], isFalse);
        if (unavailable == 'disabled') {
          expect((await identify())['isMatched'], isFalse);
          expect(requests.map((e) => e.path), ['/api/v2/match']);
          await prefs.setBool(setting, true);
        }
        retry = true;
        final matched = await identify();
        expect(matched['isMatched'], isTrue);
        expect(matched['matches'].single['episodeId'], id);
        final count = requests.length;
        expect((await identify())['isMatched'], isTrue);
        expect(requests, hasLength(count));
        expect(requests.any((uri) => uri.path.contains('/comment/')), isFalse);
      },
          () => MockClient((request) async {
                final uri = request.url;
                requests.add(uri);
                if (uri.path == '/api/v2/match') {
                  return http.Response('{"isMatched":false,"matches":[]}', 200);
                }
                if (uri.path == '/api/v2/search/anime') {
                  if (!retry && unavailable == 'search') {
                    return http.Response('', 503);
                  }
                  return http.Response(
                      '{"animes":[{"animeId":$id,"animeTitle":"Sample Show"}]}',
                      200);
                }
                if (uri.path == '/api/v2/bangumi/$id') {
                  if (!retry && unavailable == 'details') {
                    return http.Response('', 503);
                  }
                  return http.Response(
                      '{"success":true,"bangumi":{"episodes":[{"episodeNumber":1,"episodeId":$id,"episodeTitle":"Episode"}]}}',
                      200);
                }
                return http.Response('', 404);
              }));
    });
  }
}
