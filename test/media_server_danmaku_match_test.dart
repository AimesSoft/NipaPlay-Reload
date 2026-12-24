import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nipaplay/models/emby_model.dart';
import 'package:nipaplay/models/jellyfin_model.dart';
import 'package:nipaplay/models/watch_history_database.dart';
import 'package:nipaplay/models/watch_history_model.dart';
import 'package:nipaplay/player_abstraction/player_factory.dart';
import 'package:nipaplay/providers/settings_provider.dart';
import 'package:nipaplay/services/emby_dandanplay_matcher.dart';
import 'package:nipaplay/services/emby_service.dart';
import 'package:nipaplay/services/jellyfin_dandanplay_matcher.dart';
import 'package:nipaplay/services/jellyfin_service.dart';
import 'package:nipaplay/services/media_server_danmaku_match.dart';
import 'package:nipaplay/services/media_server_service_base.dart';
import 'package:nipaplay/services/scoped_media_server_mapping.dart';
import 'package:nipaplay/utils/storage_service.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  var anime = 73000;

  setUpAll(() async {
    temp = await Directory.systemTemp.createTemp('nipaplay_match_test_');
    StorageService.debugAppStorageDirectoryOverride = temp;
    SharedPreferences.setMockInitialValues({'custom_player_ua': 'Fixture/1'});
    await PlayerFactory.initialize();
    final db = await WatchHistoryDatabase.instance.database;
    for (final name in ['emby', 'jellyfin']) {
      await ensureMediaServerMappingTables(db, name);
    }
  });
  tearDownAll(() async {
    await WatchHistoryDatabase.instance.close();
    StorageService.debugAppStorageDirectoryOverride = null;
    await temp.delete(recursive: true);
  });

  test('specials, zero and duplicate episode numbers need a choice', () {
    final episodes = MediaServerDanmakuMatch.normalizeEpisodes([
      {'episodeId': 9, 'episodeNumber': 0, 'episodeTitle': '第1话'},
      {'episodeId': 8, 'episodeNumber': 'S1', 'episodeTitle': 'EP1'},
      {'episodeId': 7, 'episodeNumber': '12.5', 'episodeTitle': 'EP12'},
      {'episodeId': 2, 'episodeNumber': 2},
      {'episodeId': 3, 'episodeNumber': 2},
      {'episodeId': 0, 'episodeNumber': 1},
      {'episodeId': -3, 'episodeNumber': 3},
      {'episodeId': 4, 'episodeNumber': 4},
      {'episodeId': 4, 'episodeNumber': 4},
    ]);
    for (final number in [null, 0, 1, 2, 3, 12]) {
      expect(
          MediaServerDanmakuMatch.episodeForNumber(episodes, number), isNull);
    }
    expect(
        MediaServerDanmakuMatch.episodeForNumber(episodes, 4)?['episodeId'], 4);
  });

  test('file match accepts only complete positive IDs from a confirmed result',
      () {
    final raw = {
      'isMatched': true,
      'animeTitle': 'Main',
      'matches': [
        {'animeId': 0, 'episodeId': 42},
        {'animeId': '2', 'episodeId': '101', 'episodeTitle': 'Second'},
      ],
    };
    final match = MediaServerDanmakuMatch.exactMatch(raw);
    expect(match?.animeId, 2);
    expect(match?.episodeId, 101);
    expect(match?.animeTitle, 'Main');
    expect(match?.episodeTitle, 'Second');
    expect(MediaServerDanmakuMatch.exactMatch({...raw, 'isMatched': false}),
        isNull);
    expect(
        MediaServerDanmakuMatch.exactMatch({
          'isMatched': true,
          'animeId': 2,
          'episodeId': -1,
        }),
        isNull);
  });

  for (final emby in [true, false]) {
    final name = emby ? 'emby' : 'jellyfin';
    group(name, () {
      late MediaServerServiceBase service;
      late int probes;
      late int searches;
      late int details;
      late int animeId;

      setUp(() {
        animeId = ++anime;
        probes = searches = details = 0;
        service = emby ? EmbyService.instance : JellyfinService.instance;
        service
          ..serverUrl = 'https://$name.test'
          ..userId = 'user'
          ..accessToken = 'fixture'
          ..isConnected = true;
      });
      tearDown(() {
        service
          ..serverUrl = null
          ..userId = null
          ..accessToken = null
          ..isConnected = false;
      });

      Future<WatchHistoryItem?> match(
        WidgetTester tester,
        List<Map<String, dynamic>> episodes, {
        int? number = 3,
        bool available = true,
        String? seriesName,
        bool switchServer = false,
      }) async {
        SharedPreferences.setMockInitialValues({
          'dandanplay_server_mode': available ? 'custom' : 'hongkong',
          'dandanplay_server_url': 'https://fixture-$animeId.test',
          'skip_danmaku_matching': false,
        });
        final settings = SettingsProvider();
        addTearDown(settings.dispose);
        await tester.pumpWidget(ChangeNotifierProvider.value(
          value: settings,
          child: const MaterialApp(home: SizedBox(key: Key('origin'))),
        ));
        await tester.pumpAndSettle();
        final context = tester.element(find.byKey(const Key('origin')));
        final fields = {
          'Id': 'episode-$animeId',
          'Name': 'Test',
          'SeriesId': 'series-$animeId',
          'SeriesName': seriesName ?? 'Series $animeId',
          'IndexNumber': number,
          'DateCreated': '2026-01-01T00:00:00Z',
        };
        http.Response jsonResponse(Object data) =>
            http.Response(jsonEncode(data), 200,
                headers: {'content-type': 'application/json; charset=utf-8'});
        return tester.runAsync<WatchHistoryItem?>(() => http.runWithClient(
              () => HttpOverrides.runZoned(
                () => emby
                    ? EmbyDandanplayMatcher.instance.createPlayableHistoryItem(
                        context, EmbyEpisodeInfo.fromJson(fields),
                        showMatchDialog: false)
                    : JellyfinDandanplayMatcher.instance
                        .createPlayableHistoryItem(
                            context, JellyfinEpisodeInfo.fromJson(fields),
                            showMatchDialog: false),
                createHttpClient: (_) {
                  probes++;
                  throw const HttpException('No media samples in fixture');
                },
              ),
              () => MockClient((request) async {
                switch (request.url.path) {
                  case '/api/v2/search/anime':
                    searches++;
                    return jsonResponse({
                      'animes': [
                        {
                          'animeId': animeId,
                          'animeTitle': seriesName ?? 'Series $animeId'
                        }
                      ]
                    });
                  case final path when path == '/api/v2/bangumi/$animeId':
                    details++;
                    if (switchServer) service.serverUrl = 'https://other.test';
                    return jsonResponse({
                      'success': true,
                      'bangumi': {'episodes': episodes}
                    });
                  case '/api/v2/search/episodes':
                    return jsonResponse({'animes': []});
                  default:
                    return http.Response('', 404);
                }
              }),
            ));
      }

      Future<List<Object?>> mappedIds() async {
        final db = await WatchHistoryDatabase.instance.database;
        final rows = await db.query(
          '${name}_episode_mapping',
          columns: ['dandanplay_episode_id'],
          where: '${name}_episode_id = ?',
          whereArgs: ['episode-$animeId'],
        );
        return rows.map((row) => row['dandanplay_episode_id']).toList();
      }

      testWidgets('unavailable matching skips the media download',
          (tester) async {
        final result = await match(tester, [], available: false);
        expect(result?.filePath, '$name://episode-$animeId');
        expect(probes, 0);
        expect(searches, 0);
      });

      testWidgets('missing episode cannot borrow a neighbour', (tester) async {
        final result = await match(tester, [
          {'episodeId': 11, 'episodeNumber': 1, 'episodeTitle': 'EP1'},
          {'episodeId': 12, 'episodeNumber': 2, 'episodeTitle': 'EP2'},
          {'episodeId': 14, 'episodeNumber': 4, 'episodeTitle': 'EP4'},
        ]);
        expect(searches, 1);
        expect(details, 1);
        expect(result?.episodeId, isNull);
        expect(result?.animeId, isNull);
        expect(await tester.runAsync(mappedIds), isEmpty);
      });

      testWidgets('an empty season cannot synthesize an episode ID',
          (tester) async {
        final result = await match(tester, [], seriesName: 'Series 第2季');
        expect(result?.episodeId, isNull);
        expect(details, 1);
        expect(await tester.runAsync(mappedIds), isEmpty);
      });

      testWidgets('out-of-order numeric strings map to the original ID',
          (tester) async {
        final result = await match(tester, [
          {'episodeId': '91', 'episodeNumber': '3', 'episodeTitle': 'Title'},
          {'episodeId': 92, 'episodeNumber': 1, 'episodeTitle': 'Start'},
          {'episodeId': 93, 'episodeNumber': 5, 'episodeTitle': 'End'},
        ]);
        expect(result?.episodeId, 91);
        expect(result?.animeId, animeId);
        expect(result?.episodeTitle, 'Title');
        expect(await tester.runAsync(mappedIds), [91]);
      });

      testWidgets('a tagged title can supply an absent episode number',
          (tester) async {
        final result = await match(tester, [
          {'episodeId': 33, 'episodeTitle': 'EP30 End'},
          {'episodeId': 32, 'episodeTitle': '第3话 春'},
        ]);
        expect(result?.episodeId, 32);
        expect(await tester.runAsync(mappedIds), [32]);
      });

      testWidgets('a late response cannot write into another server',
          (tester) async {
        final result = await match(
            tester,
            [
              {'episodeId': 31, 'episodeNumber': 3, 'episodeTitle': 'Third'},
            ],
            switchServer: true);
        expect(result, isNull);
        expect(await tester.runAsync(mappedIds), isEmpty);
      });
    });
  }
}
