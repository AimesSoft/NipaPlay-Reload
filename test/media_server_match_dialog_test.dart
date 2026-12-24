import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nipaplay/models/emby_model.dart';
import 'package:nipaplay/models/jellyfin_model.dart';
import 'package:nipaplay/services/emby_dandanplay_matcher.dart' as emby;
import 'package:nipaplay/services/jellyfin_dandanplay_matcher.dart' as jellyfin;
import 'package:nipaplay/providers/appearance_settings_provider.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  var nextId = 86000;
  for (final useEmby in [true, false]) {
    group(useEmby ? 'Emby' : 'Jellyfin', () {
      late int first;
      late int second;
      late Map<String, Completer<http.Response>> pending;
      Map<String, dynamic>? result;

      setUp(() {
        first = ++nextId;
        second = ++nextId;
        result = null;
        pending = {};
        SharedPreferences.setMockInitialValues({
          'dandanplay_server_url': 'https://fixture-$first.test',
        });
      });

      void widgetCase(String name, WidgetTesterCallback callback) {
        testWidgets(
            name,
            (tester) => http.runWithClient(
                  () => callback(tester),
                  () => MockClient((request) async {
                    final key = request.url.queryParameters['keyword'] ??
                        request.url.pathSegments.last;
                    return pending
                        .putIfAbsent(key, Completer<http.Response>.new)
                        .future;
                  }),
                ));
      }

      Future<void> open(
        WidgetTester tester, {
        Size size = const Size(960, 740),
        String title = 'Episode',
        int indexNumber = 3,
        double scale = 1,
      }) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final fields = {
          'Id': 'episode',
          'Name': title,
          'SeriesName': 'Series',
          'IndexNumber': indexNumber,
          'DateCreated': '2026-01-01T00:00:00Z'
        };
        final matches = [
          {'animeId': first, 'animeTitle': 'Anime A'},
          {'animeId': second, 'animeTitle': 'Anime B'},
        ];
        await tester.pumpWidget(ChangeNotifierProvider(
            create: (_) => AppearanceSettingsProvider(),
            child: MaterialApp(
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context)
                    .copyWith(textScaler: TextScaler.linear(scale)),
                child: child!,
              ),
              home: Scaffold(
                  body: Builder(
                      builder: (context) => TextButton(
                            onPressed: () async {
                              result = await showDialog<Map<String, dynamic>>(
                                context: context,
                                builder: (_) => useEmby
                                    ? emby.AnimeMatchDialog(
                                        matches: matches,
                                        episodeInfo:
                                            EmbyEpisodeInfo.fromJson(fields))
                                    : jellyfin.AnimeMatchDialog(
                                        matches: matches,
                                        episodeInfo:
                                            JellyfinEpisodeInfo.fromJson(
                                                fields)),
                              );
                            },
                            child: const Text('Open'),
                          ))),
            )));
        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();
      }

      void respond(String key, Object payload) {
        pending[key]!.complete(http.Response(jsonEncode(payload), 200,
            headers: {'content-type': 'application/json; charset=utf-8'}));
      }

      void episodes(int id, List<int> numbers) => respond('$id', {
            'success': true,
            'episodes': [
              for (final n in numbers)
                {
                  'episodeId': id * 100 + n,
                  'episodeNumber': n,
                  'episodeTitle': 'Episode $id-$n'
                }
            ]
          });

      widgetCase('a missing episode is never preselected', (tester) async {
        await open(tester);
        await tester.tap(find.text('Anime A'));
        await tester.pump();
        episodes(first, [1, 2, 4]);
        await tester.pumpAndSettle();
        expect(find.byIcon(Icons.check_circle), findsNothing);
        expect(find.text('使用第一集'), findsNothing);
        await tester.tap(find.textContaining('Episode $first-4'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('确认选择剧集'));
        await tester.pumpAndSettle();
        expect(result?['animeId'], first);
        expect(result?['episodeId'], first * 100 + 4);
      });

      widgetCase('old episodes cannot replace a later anime selection',
          (tester) async {
        await open(tester);
        await tester.tap(find.text('Anime A'));
        await tester.pump();
        await tester.tap(find.text('返回动画选择'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Anime B'));
        await tester.pump();
        episodes(second, [3]);
        await tester.pumpAndSettle();
        episodes(first, [3]);
        await tester.pumpAndSettle();
        expect(find.textContaining('Episode $second-3'), findsOneWidget);
        await tester.tap(find.text('确认选择剧集'));
        await tester.pumpAndSettle();
        expect(result?['animeId'], second);
        expect(result?['episodeId'], second * 100 + 3);
      });

      widgetCase('an old search cannot replace a newer result', (tester) async {
        await open(tester);
        for (final keyword in ['older', 'newer']) {
          await tester.enterText(find.byType(TextField), keyword);
          await tester.testTextInput.receiveAction(TextInputAction.search);
          await tester.pump();
        }
        for (final keyword in ['newer', 'older']) {
          respond(keyword, {
            'animes': [
              {'animeId': 15, 'animeTitle': 'Result $keyword'}
            ]
          });
          await tester.pumpAndSettle();
        }
        expect(find.text('Result newer'), findsOneWidget);
        expect(find.text('Result older'), findsNothing);
      });

      widgetCase('a completed search after closing has no UI effects',
          (tester) async {
        await open(tester);
        await tester.enterText(find.byType(TextField), 'slow');
        await tester.testTextInput.receiveAction(TextInputAction.search);
        await tester.pump();
        await tester.tap(find.byIcon(Icons.close));
        await tester.pumpAndSettle();
        respond('slow', {'animes': []});
        await tester.pumpAndSettle();
        expect(result?['__cancel__'], isTrue);
        expect(tester.takeException(), isNull);
      });

      widgetCase(
          'a long season reveals its selected episode without building every row',
          (tester) async {
        await open(tester, indexNumber: 732);
        await tester.tap(find.text('Anime A'));
        await tester.pump();
        episodes(first, List.generate(950, (i) => i + 1));
        await tester.pumpAndSettle();
        expect(find.text('Episode $first-732').hitTestable(), findsOneWidget);
        expect(find.text('Episode $first-1'), findsNothing);
        expect(find.text('Episode $first-950'), findsNothing);
        await tester.tap(find.text('确认选择剧集'));
        await tester.pumpAndSettle();
        expect(result?['episodeId'], first * 100 + 732);
      });

      widgetCase('the on-screen keyboard leaves the input reachable',
          (tester) async {
        await open(tester, size: const Size(568, 320), scale: 1.3);
        addTearDown(tester.view.resetViewInsets);
        await tester.tap(find.byType(TextField));
        tester.view.viewInsets = const FakeViewPadding(bottom: 172);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byType(TextField).hitTestable(), findsOneWidget);
        await tester.enterText(find.byType(TextField), 'Keyboard');
        await tester.testTextInput.receiveAction(TextInputAction.search);
        await tester.pump();
        respond('Keyboard', {'animes': []});
        tester.view.resetViewInsets();
        await tester.pumpAndSettle();
        expect(find.text('跳过匹配').hitTestable(), findsOneWidget);
      });

      for (final size in [const Size(320, 500), const Size(580, 320)]) {
        widgetCase('long titles remain usable on $size', (tester) async {
          await open(tester, size: size, scale: 1.25, title: '很长的标题' * 20);
          expect(tester.takeException(), isNull);
          expect(find.text('跳过匹配').hitTestable(), findsOneWidget);
          await tester.tap(find.text('Anime B'));
          await tester.pump();
          episodes(second, [3]);
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          expect(find.text('确认选择剧集').hitTestable(), findsOneWidget);
        });
      }
    });
  }
}
