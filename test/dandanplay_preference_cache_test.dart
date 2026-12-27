import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nipaplay/services/dandanplay_service.dart';
import 'package:nipaplay/services/dandanplay_service_stub.dart' as web;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const videoKey = 'video_recognition_cache';
  const animeKey = 'dandanplay_anime_search_cache';
  const host = 'https://fixture.test';
  Map<String, dynamic> item(int n) => {
        'isMatched': true,
        'matches': [
          {'episodeId': n, 'animeId': 1, 'episodeTitle': '第 $n 话'}
        ]
      };

  for (final browser in [false, true]) {
    final read = browser
        ? web.DandanplayService.getCachedVideoInfo
        : DandanplayService.getCachedVideoInfo;
    final save = browser
        ? web.DandanplayService.saveVideoInfoToCache
        : DandanplayService.saveVideoInfoToCache;

    group(browser ? 'web' : 'native', () {
      test('unreadable or incorrectly typed caches do not block matching',
          () async {
        for (final raw in ['{invalid', '[]', 9]) {
          SharedPreferences.setMockInitialValues({videoKey: raw});
          expect(await read('file'), isNull);
          await save('file', item(12));
          expect((await read('file'))?['matches'][0]['episodeId'], 12);
        }
      });

      test('simultaneous saves preserve the existing map and all rows',
          () async {
        SharedPreferences.setMockInitialValues({
          videoKey: jsonEncode({'keep': item(100)}),
        });
        await Future.wait(
            List.generate(32, (i) => save('file-$i', item(i + 1))));
        final prefs = await SharedPreferences.getInstance();
        final data = jsonDecode(prefs.getString(videoKey)!);
        expect(data, hasLength(33));
        expect(data['keep'], item(100));
        for (var i = 0; i < 32; i++) {
          expect(data['file-$i'], item(i + 1));
        }
      });

      test('the saved and returned snapshots do not share nested data',
          () async {
        SharedPreferences.setMockInitialValues({});
        final data = item(7);
        final write = save('file', data);
        data['matches'][0]['episodeId'] = 4;
        await write;
        final cached = (await read('file'))!;
        expect(cached, item(7));
        cached['matches'].clear();
        expect(await read('file'), item(7));
      });

      test('unmatched records respect the old version and expiry policy',
          () async {
        final now = DateTime.now().millisecondsSinceEpoch;
        final fresh = {
          'isMatched': false,
          'filenameFallbackVersion': 2,
          'cachedAt': now,
        };
        SharedPreferences.setMockInitialValues({
          videoKey: jsonEncode({
            'fresh': fresh,
            'expired': {
              ...fresh,
              'cachedAt': now - const Duration(days: 4).inMilliseconds
            },
            'old': {...fresh, 'filenameFallbackVersion': 1},
            'invalid': {...fresh, 'cachedAt': 900000000000000000},
          }),
        });
        expect(await read('fresh'), fresh);
        expect(await read('expired'), isNull);
        expect(await read('old'), isNull);
        expect(await read('invalid'), isNull);
        expect(await read('fresh'), fresh);
      });

      test('large queued writes merge across an external cache reset',
          () async {
        final previous = jsonEncode({
          for (var i = 0; i < 3000; i++) 'old-$i': item(i),
        });
        SharedPreferences.setMockInitialValues({videoKey: previous});
        final prefs = await SharedPreferences.getInstance();
        final pending = <Future<void>>[];
        for (var batch = 0; batch < 8; batch++) {
          for (var i = 0; i < 32; i++) {
            pending.add(save('new-$batch-$i', item(i + 1)));
          }
          pending.add(save('current', item(batch + 1)));
          await Future<void>.delayed(Duration.zero);
          if (batch == 0) await prefs.remove(videoKey);
        }
        await Future.wait(pending);
        final stored =
            jsonDecode(prefs.getString(videoKey)!) as Map<String, dynamic>;
        expect(stored.keys.where((String k) => k.startsWith('old-')), isEmpty);
        for (var batch = 1; batch < 8; batch++) {
          for (var i = 0; i < 32; i++) {
            expect(stored['new-$batch-$i'], item(i + 1));
          }
        }
        expect(stored['current'], item(8));
      });

      test('bad match rows cannot reach consumer list access', () async {
        SharedPreferences.setMockInitialValues({
          videoKey: jsonEncode({
            'badList': {'isMatched': true, 'matches': true},
            'badRow': {
              'isMatched': true,
              'matches': ['oops']
            },
            'good': item(77)
          })
        });
        expect(await read('badList'), isNull);
        expect(await read('badRow'), isNull);
        expect(await read('good'), item(77));
      });

      test('external cache edits and clears become visible', () async {
        SharedPreferences.setMockInitialValues({
          videoKey: jsonEncode({'k': item(7)})
        });
        expect(await read('k'), item(7));
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(videoKey, jsonEncode({'k': item(8)}));
        expect(await read('k'), item(8));
        await prefs.remove(videoKey);
        expect(await read('k'), isNull);
      });
    });
  }

  test('in-flight anime searches return independent nested results', () async {
    SharedPreferences.setMockInitialValues({
      'dandanplay_server_url': host,
      'dandanplay_server_mode': 'custom',
    });
    var requests = 0;
    await http.runWithClient(() async {
      final values = await Future.wait(List.generate(
          4, (_) => DandanplayService.searchAnime('sample title')));
      expect(requests, 1);
      values.first.first['titles'].clear();
      expect(values.last.first['titles'], ['Other']);
      values[1].clear();
      expect(values[2], hasLength(1));
      expect(
          (await DandanplayService.searchAnime('Sample   title'))
              .first['titles'],
          ['Other']);
      expect(requests, 1);
    },
        () => MockClient((_) async {
              requests++;
              await Future<void>.delayed(Duration.zero);
              return http.Response(
                  '{"animes":[{"animeId":1,"titles":["Other"]}]}', 200);
            }));
  });

  test('a damaged search cache is repaired on the next successful response',
      () async {
    SharedPreferences.setMockInitialValues({
      'dandanplay_server_url': host,
      'dandanplay_server_mode': 'custom',
      animeKey: '{truncated',
    });
    await http.runWithClient(() async {
      await DandanplayService.searchAnime('new title');
      final prefs = await SharedPreferences.getInstance();
      expect(
          jsonDecode(prefs.getString(animeKey)!)['$host|new title']['results'],
          hasLength(1));
    },
        () => MockClient(
            (_) async => http.Response('{"animes":[{"animeId":2}]}', 200)));
  });
}
