import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nipaplay/models/watch_history_model.dart';
import 'package:nipaplay/player_abstraction/player_abstraction.dart';
import 'package:nipaplay/providers/watch_history_provider.dart';
import 'package:nipaplay/services/danmaku_cache_manager.dart';
import 'package:nipaplay/utils/storage_service.dart';
import 'package:nipaplay/utils/video_player_state.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _History extends Fake implements WatchHistoryProvider {
  _History(this.item);
  WatchHistoryItem item;
  final saved = <WatchHistoryItem>[];
  late final reading = Completer<void>();
  late final writing = Completer<void>();
  Completer<void>? waitForRead;
  Completer<void>? waitForWrite;
  bool failReads = false;
  int reads = 0;

  @override
  void addListener(VoidCallback listener) {}
  @override
  void removeListener(VoidCallback listener) {}
  @override
  Future<WatchHistoryItem?> getHistoryItem(String path) async {
    reads++;
    if (!reading.isCompleted) reading.complete();
    if (failReads) throw StateError('offline');
    final gate = waitForRead;
    waitForRead = null;
    await gate?.future;
    expect(path, item.filePath);
    return item;
  }

  @override
  Future<void> addOrUpdateHistory(WatchHistoryItem update) async {
    if (!writing.isCompleted) writing.complete();
    final gate = waitForWrite;
    waitForWrite = null;
    await gate?.future;
    item = update;
    saved.add(update);
  }
}

class _Player extends Fake implements AbstractPlayer {
  @override
  PlayerPlaybackState get state => PlayerPlaybackState.paused;
  @override
  set state(PlayerPlaybackState value) {}
  @override
  PlayerMediaInfo get mediaInfo => PlayerMediaInfo(duration: 30000);
  @override
  void setProperty(String key, String value) {}
  @override
  void setDecoders(PlayerMediaType type, List<String> decoders) {}
  @override
  void dispose() {}
}

class _Controller {
  final rendered = <List<String>>[];
  void clearDanmaku() {}
  void dispose() {}
  void loadDanmaku(List<dynamic> rows) {
    rendered.add([for (final row in rows) row['content'] as String]);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late VideoPlayerState video;
  late _Controller controller;
  late List<Uri> calls;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('nipaplay_player_danmaku_');
    StorageService.debugAppStorageDirectoryOverride = root;
  });
  tearDownAll(() async {
    StorageService.debugAppStorageDirectoryOverride = null;
    await root.delete(recursive: true);
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'dandanplay_server_mode': 'custom',
      'dandanplay_server_url': 'https://fixture.test',
    });
    video = VideoPlayerState.forSettings(
      Player.withDelegate(_Player()),
      initialStatus: PlayerStatus.paused,
      initialDuration: const Duration(seconds: 30),
      initialVideoPath: '${root.path}/example.mp4',
    );
    await video.setIntroSkipEnabled(false);
    controller = _Controller();
    video.danmakuController = controller;
    calls = [];
  });
  tearDown(() async {
    if (!video.isDisposed) {
      video.danmakuController = null;
      video.dispose();
    }
    await DanmakuCacheManager.clearAllCache();
  });

  Future<http.Response> respond(http.Request request) async {
    calls.add(request.url);
    final id = request.url.pathSegments.last;
    return http.Response.bytes(
        utf8.encode(jsonEncode({
          'comments': [
            {
              'p': '5,1,16777215,90',
              'm': '$id late',
              'source': 'bilibili',
              'cid': 333
            },
            {'p': '2,4,16777215,0', 'm': 'block me'},
            {'p': '1,5,16777215,80', 'm': '$id early'},
          ],
        })),
        200,
        headers: {'content-type': 'application/json'});
  }

  Future<void> load(String id) => video.loadDanmaku(id, '10');

  Map<String, dynamic> match(int episode) => {
        'episodeId': '$episode',
        'animeId': 10,
        'animeTitle': ' 动画 $episode ',
        'episodeTitle': ' 第 $episode 话 ',
      };

  Future<_History> attach(WidgetTester tester) async {
    final history = _History(WatchHistoryItem(
        filePath: video.currentVideoPath!,
        animeName: '旧标题',
        episodeTitle: '旧剧集',
        lastPosition: 12345,
        watchProgress: 0.41,
        duration: 30000,
        thumbnailPath: 'thumb.jpg',
        lastWatchTime: DateTime.utc(2025),
        mediaKey: 'server|original',
        videoHash: 'old-hash',
        isFromScan: true,
        animeId: 1,
        episodeId: 5));
    await tester.pumpWidget(ChangeNotifierProvider<WatchHistoryProvider>.value(
      value: history,
      child: Builder(builder: (context) {
        video.setContext(context);
        return const SizedBox.shrink();
      }),
    ));
    return history;
  }

  testWidgets(
      'one manual match writes a single complete history row and stays paused',
      (tester) async {
    final history = await attach(tester);
    final messages = <String>[];
    final applied = await tester.runAsync(() => http.runWithClient(
        () => video.matchDanmakuManually((keyword) async {
              expect(keyword, 'example');
              return match(106);
            }, feedback: messages.add),
        () => MockClient(respond)));
    expect(applied, isTrue);
    expect(video.status, PlayerStatus.paused);
    expect(video.animeTitle, '动画 106');
    expect(video.episodeTitle, '第 106 话');
    expect(video.episodeId, 106);
    expect(video.danmakuList.last['content'], '106 late');
    expect(messages, ['已开始加载弹幕']);
    expect(history.reads, 1);
    final saved = history.saved.single;
    expect(saved.animeName, '动画 106');
    expect(saved.episodeTitle, '第 106 话');
    expect(saved.animeId, 10);
    expect(saved.episodeId, 106);
    expect(saved.mediaKey, 'server|original');
    expect(saved.videoHash, 'old-hash');
    expect(saved.thumbnailPath, 'thumb.jpg');
    expect(saved.isFromScan, isTrue);
    expect(saved.lastPosition, 12345);
    expect(saved.watchProgress, 0.41);
    expect(saved.lastWatchTime, DateTime.utc(2025));
    expect(calls, hasLength(1));
  });

  testWidgets(
      'a stopped video discards the previous history lookup and remote load',
      (tester) async {
    final history = await attach(tester);
    final release = Completer<void>();
    history.waitForRead = release;
    final result = video.matchDanmakuManually((_) async => match(107));
    await history.reading.future;
    await video.stop();
    release.complete();
    expect(await result, isFalse);
    expect(history.saved, isEmpty);
    expect(video.status, PlayerStatus.idle);
    expect(calls, isEmpty);
    expect(controller.rendered, isEmpty);
  });

  testWidgets(
      'out-of-order history lookups cannot revive a previous manual choice',
      (tester) async {
    final history = await attach(tester);
    await tester.runAsync(() => http.runWithClient(() async {
          final release = Completer<void>();
          history.waitForRead = release;
          final first = video.matchDanmakuManually((_) async => match(108));
          await history.reading.future;
          final second =
              await video.matchDanmakuManually((_) async => match(109));
          release.complete();
          expect(await first, isFalse);
          expect(second, isTrue);
        }, () => MockClient(respond)));
    expect(video.episodeId, 109);
    expect(history.saved.single.episodeId, 109);
    expect(calls.single.path, endsWith('/109'));
    expect(controller.rendered.single.last, '109 late');
  });

  testWidgets(
      'an earlier dialog or invalid match cannot overwrite the active choice',
      (tester) async {
    final history = await attach(tester);
    final old = Completer<Map<String, dynamic>?>();
    final first = video.matchDanmakuManually((_) => old.future);
    expect(await video.matchDanmakuManually((_) async => match(0)), isFalse);
    old.complete(match(110));
    expect(await first, isFalse);
    expect(await video.matchDanmakuManually((_) async => null), isFalse);
    expect(history.reads, 0);
    expect(calls, isEmpty);
    expect(video.episodeId, isNull);
    expect(video.animeTitle, isNull);
  });

  testWidgets('an older write cannot replace the last selected episode on disk',
      (tester) async {
    final history = await attach(tester);
    await tester.runAsync(() => http.runWithClient(() async {
          final release = Completer<void>();
          history.waitForWrite = release;
          final first = video.matchDanmakuManually((_) async => match(112));
          await history.writing.future;
          final second = video.matchDanmakuManually((_) async => match(113));
          await Future<void>.delayed(Duration.zero);
          release.complete();
          expect(await first, isFalse);
          expect(await second, isTrue);
        }, () => MockClient(respond)));
    expect(video.episodeId, 113);
    expect(history.item.episodeId, 113);
    expect(history.item.episodeTitle, '第 113 话');
    expect(calls.single.path, endsWith('/113'));
  });

  testWidgets(
      'closing the player during a history write skips the remote request',
      (tester) async {
    final history = await attach(tester);
    final release = Completer<void>();
    history.waitForWrite = release;
    final result = video.matchDanmakuManually((_) async => match(114));
    await history.writing.future;
    video.danmakuController = null;
    video.dispose();
    release.complete();
    expect(await result, isFalse);
    expect(calls, isEmpty);
  });

  testWidgets('a history error does not prevent the selected episode loading',
      (tester) async {
    final history = await attach(tester);
    history.failReads = true;
    final result = await tester.runAsync(() => http.runWithClient(
        () => video.matchDanmakuManually((_) async => match(111)),
        () => MockClient(respond)));
    expect(result, isTrue);
    expect(video.episodeId, 111);
    expect(video.animeTitle, '动画 111');
    expect(video.danmakuList.last['content'], '111 late');
  });

  test('a local import normalizes raw comments without changing playback',
      () async {
    await video.loadDanmakuFromLocal({
      'comments': [
        {'p': '1.25,5,16777215,42', 'm': '来自原始导出'},
        {'content': '本地弹幕', 'time': 2},
      ]
    }, trackName: '组合');
    expect(video.status, PlayerStatus.paused);
    expect(video.danmakuList.map((row) => row['content']), ['来自原始导出', '本地弹幕']);
    expect(video.danmakuList.first['time'], 1.25);
    expect(video.danmakuList.first['type'], 'top');
  });

  test('an empty or invalid local import keeps the previous track and pause',
      () async {
    await video.loadDanmakuFromLocal({
      'comments': [
        {'content': '原轨道', 'time': 1}
      ]
    }, trackName: '本地');
    for (final rows in [
      [],
      [
        {'t': 2}
      ],
      [
        {'time': -1, 'content': '无效'}
      ]
    ]) {
      await expectLater(
          video.loadDanmakuFromLocal({'comments': rows}, trackName: '本地'),
          throwsA(isA<Exception>()));
      expect(video.danmakuList.single['content'], '原轨道');
      expect(video.status, PlayerStatus.paused);
    }
  });

  test('manual imports reuse free track numbers and count playable rows only',
      () async {
    Future<({String name, int count})?> add(String text) async {
      final f = await File('${root.path}/$text.json').writeAsString(jsonEncode({
        'data': [
          {'content': text, 'time': 1},
          {'time': 2},
          {'content': '无效', 'time': 'bad'},
        ]
      }));
      return video.importLocalDanmakuFile(XFile(f.path));
    }

    expect(await add('first'), (name: '本地弹幕1', count: 1));
    expect(await add('second'), (name: '本地弹幕2', count: 1));
    video.removeDanmakuTrack('本地弹幕1');
    expect(await add('third'), (name: '本地弹幕1', count: 1));
    expect(video.danmakuList.map((row) => row['content']), ['second', 'third']);
    expect(video.status, PlayerStatus.paused);
  });

  for (final cached in [false, true]) {
    test(
        'loading comments while paused does not change playback (cache=$cached)',
        () => http.runWithClient(() async {
              if (cached) {
                await DanmakuCacheManager.saveDanmakuToCache('100', 10, [
                  {'time': 4.0, 'content': 'original', 'source': 'dandanplay'},
                ]);
              }
              final states = <PlayerStatus>[];
              video.addListener(() => states.add(video.status));
              await load('100');
              expect(video.status, PlayerStatus.paused);
              expect(states, everyElement(PlayerStatus.paused));
              expect(video.isInFinalLoadingPhase, isFalse);
              expect(video.danmakuList, isNotEmpty);
              expect(calls, hasLength(cached ? 0 : 1));
              if (cached) expect(video.danmakuList.single['source'], 'unknown');
            }, () => MockClient(respond)));
  }

  test(
      'only the final sorted and filtered track reaches the renderer',
      () => http.runWithClient(() async {
            await video.setDanmakuBlockWords(['block']);
            for (final cache in [false, true]) {
              controller.rendered.clear();
              await load('100');
              expect(video.totalDanmakuCount, 3);
              expect(video.danmakuList.map((row) => row['content']),
                  ['100 early', '100 late']);
              expect(
                  controller.rendered,
                  [
                    ['100 early', '100 late']
                  ],
                  reason: 'from cache: $cache');
              final track = video.danmakuTracks['dandanplay']!;
              expect(track['platformVideoId'], '100');
              expect(track['origin'], 'auto_remote');
              expect(track['count'], 3);
              expect(video.danmakuList.last['source'], 'bilibili');
              expect(video.danmakuList.last['senderId'], '90');
            }
            expect(calls, hasLength(1));
          }, () => MockClient(respond)));

  test('an older request for the same file cannot replace a newer episode',
      () async {
    final started = Completer<void>();
    final release = Completer<void>();
    await http.runWithClient(() async {
      final first = load('101');
      await started.future;
      try {
        await load('102');
      } finally {
        release.complete();
        await first;
      }
      expect(video.episodeId, 102);
      expect(video.danmakuTracks['dandanplay']?['platformVideoId'], '102');
      expect(video.danmakuList.last['content'], '102 late');
      expect(controller.rendered.expand((e) => e), isNot(contains('101 late')));
    },
        () => MockClient((request) async {
              if (request.url.path.endsWith('/101')) {
                started.complete();
                await release.future;
              }
              return respond(request);
            }));
  });

  test(
      'reloading the same disabled track preserves its offset and visibility',
      () => http.runWithClient(() async {
            await load('100');
            video.setDanmakuTrackOffset('dandanplay', 1.25);
            video.toggleDanmakuTrack('dandanplay', false);
            await load('100');
            expect(video.danmakuTrackEnabled['dandanplay'], isFalse);
            expect(video.danmakuList, isEmpty);
            expect(video.danmakuTrackOffset('dandanplay'), 1.25);
            await load('101');
            expect(video.danmakuTrackEnabled['dandanplay'], isTrue);
            expect(video.danmakuTrackOffset('dandanplay'), 0);
          }, () => MockClient(respond)));

  test(
      'a failed comment request keeps the newly recognized episode',
      () => http.runWithClient(() async {
            await load('101');
            expect(video.episodeId, 101);
            expect(video.animeId, 10);
            expect(video.danmakuList, isEmpty);
          }, () => MockClient((_) async => http.Response('offline', 404))));

  testWidgets('choosing the same episode twice only reports the live request',
      (tester) async {
    await attach(tester);
    final messages = <String>[];
    await tester.runAsync(() async {
      final started = Completer<void>();
      final release = Completer<void>();
      await http.runWithClient(() async {
        Future<bool> select() =>
            video.matchDanmakuManually((_) async => match(192),
                feedback: messages.add);
        final first = select();
        await started.future.timeout(const Duration(seconds: 3));
        final second = select();
        for (var i = 0;
            i < 300 && messages.where((m) => m == '已开始加载弹幕').length < 2;
            i++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        release.complete();
        await Future.wait([first, second]);
        expect(messages.where((m) => m == '已开始加载弹幕'), hasLength(2));
      },
          () => MockClient((request) async {
                if (!started.isCompleted) started.complete();
                await release.future;
                return respond(request);
              }));
    });
    expect(messages.where((m) => m.contains('加载失败')), isEmpty);
    expect(video.danmakuTracks['dandanplay']?['platformVideoId'], '192');
  });

  testWidgets('a failed rematch drops only the previous remote track',
      (tester) async {
    final history = await attach(tester);
    final messages = <String>[];
    await tester.runAsync(() => http.runWithClient(() async {
          await load('100');
          await video.loadDanmakuFromLocal({
            'comments': [
              {'time': 1, 'content': 'local'}
            ]
          }, trackName: '本地');
          expect(
              await video.matchDanmakuManually((_) async => match(101),
                  feedback: messages.add),
              isTrue);
        },
            () => MockClient((request) async {
                  if (request.url.path.endsWith('/101')) {
                    return http.Response('offline', 404);
                  }
                  return respond(request);
                })));
    expect(history.saved.last.episodeId, 101);
    expect(video.episodeId, 101);
    expect(video.danmakuTracks, isNot(contains('dandanplay')));
    expect(video.danmakuList.single['content'], 'local');
    expect(messages.last, contains('弹幕加载失败'));
  });

  test(
      'invalid IDs do not interrupt an existing track',
      () => http.runWithClient(() async {
            await load('100');
            final previous = video.danmakuList;
            for (final id in ['', '0', '-1', 'oops']) {
              await load(id);
              expect(video.episodeId, 100);
              expect(video.danmakuList, previous);
            }
            expect(calls, hasLength(1));
          }, () => MockClient(respond)));

  test('display mode switches apply to numeric and named comments', () async {
    await video.setBlockTopDanmaku(true);
    for (final mode in ['top', 5, '5']) {
      expect(video.shouldBlockDanmaku({'type': mode}), isTrue);
    }
    expect(video.shouldBlockDanmaku({'type': 'bottom'}), isFalse);
    await video.setBlockBottomDanmaku(true);
    expect(video.shouldBlockDanmaku({'type': 4}), isTrue);
    expect(video.shouldBlockDanmaku({'type': 1}), isFalse);
    await video.setBlockScrollDanmaku(true);
    for (final mode in [1, 6, 7, 'scroll', 'right']) {
      expect(video.shouldBlockDanmaku({'type': mode}), isTrue);
    }
  });

  test('literal and regex filters react immediately to changes', () async {
    bool blocked(String text) => video.shouldBlockDanmaku({'content': text});
    await video.setDanmakuBlockWords([
      'first',
      'test.',
      'a/b',
      'a+',
      'x?',
      'other',
      r'number/abc[0-9]+/',
      'path/foo/bar/',
      'broken/[/',
    ]);
    expect(blocked('the first line'), isTrue);
    expect(blocked('testz'), isFalse);
    expect(blocked('a/b'), isTrue);
    expect(blocked('xyz'), isFalse);
    expect(blocked('abc5'), isTrue);
    expect(blocked('foo/bar'), isTrue);
    expect(blocked('abc'), isFalse);
    await video.removeDanmakuBlockWord('first');
    expect(blocked('first'), isFalse);
    await video.addDanmakuBlockWord('last');
    expect(blocked('last'), isTrue);
    await video.setDanmakuBlockWords([]);
    expect(blocked('last abc5'), isFalse);
  });

  test('offset changes do not reorder equal timestamps or edit original rows',
      () async {
    final rows = List.generate(
        150,
        (i) => {
              'time': i % 3 == 0 ? 2.0 : 1.0,
              'content': 'text $i',
              'type': 'scroll',
              'color': 'rgb(255,255,255)',
            });
    video.danmakuTracks['local'] = {'source': 'local', 'danmakuList': rows};
    video.toggleDanmakuTrack('local', true);
    video.setDanmakuTrackOffset('local', 0.5);
    final expected = [
      for (final t in [1.0, 2.0])
        for (final row in rows)
          if (row['time'] == t) row['content'],
    ];
    expect(video.danmakuList.map((e) => e['content']), expected);
    expect(video.collectDanmakuForExport().map((e) => e['content']), expected);
    expect(video.danmakuList.first['time'], 0.5);
    expect(rows.first['time'], 2.0);
    expect(
        jsonDecode(video.buildDanmakuJsonExport(video.danmakuList))['comments']
            .first['time'],
        0.5);
  });

  test(
      'external export filters comments without modifying the open episode',
      () => http.runWithClient(() async {
            await video.setDanmakuBlockWords(['block']);
            await load('100');
            final previous = video.danmakuList;
            final exported = await video.buildFilteredDanmakuForExport(
                episodeId: '101', animeId: '10');
            expect(exported.map((row) => row['content']),
                ['101 early', '101 late']);
            expect(exported.last['senderId'], '90');
            expect(exported.last['source'], 'bilibili');
            expect(video.episodeId, 100);
            expect(video.danmakuList, same(previous));
            expect(video.danmakuList.last['content'], '100 late');
            expect(video.status, PlayerStatus.paused);
          }, () => MockClient(respond)));
}
