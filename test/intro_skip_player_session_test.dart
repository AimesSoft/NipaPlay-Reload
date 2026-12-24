import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nipaplay/player_abstraction/player_abstraction.dart';
import 'package:nipaplay/services/danmaku_cache_manager.dart';
import 'package:nipaplay/services/intro_skip/aniskip_service.dart';
import 'package:nipaplay/services/intro_skip/skip_id_resolver.dart';
import 'package:nipaplay/services/intro_skip/skip_segment.dart';
import 'package:nipaplay/utils/storage_service.dart';
import 'package:nipaplay/utils/video_player_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Player extends Fake implements AbstractPlayer {
  @override
  PlayerPlaybackState get state => PlayerPlaybackState.paused;
  @override
  PlayerMediaInfo get mediaInfo => PlayerMediaInfo(duration: 1440000);
  @override
  void setProperty(String key, String value) {}
  @override
  void setDecoders(PlayerMediaType type, List<String> decoders) {}
  @override
  void dispose() {}
}

class _LateDurationPlayer extends Player {
  _LateDurationPlayer() : super.withDelegate(_Player());
  final reported = StreamController<Duration>.broadcast(sync: true);
  @override
  Stream<Duration> get durationChanges => reported.stream;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late VideoPlayerState player;
  late List<Uri> calls;
  late Completer<void> started, release;
  late String delay;
  late bool unavailable;
  int series = 7200;
  int id(int n) => series * 100 + n;
  Future<void> select(int n) => player.loadDanmaku('${id(n)}', '$series');
  List<String> paths() => calls
      .where((url) => url.host == 'api.aniskip.com')
      .map((url) => url.path)
      .toList();
  http.Response json(Object data) =>
      http.Response.bytes(utf8.encode(jsonEncode(data)), 200,
          headers: {'content-type': 'application/json'});

  Future<http.Response> serve(http.Request req) async {
    final url = req.url;
    calls.add(url);
    if (delay.isNotEmpty && url.path == delay && !started.isCompleted) {
      started.complete();
      await release.future;
    }
    if (url.path.startsWith('/api/v2/bangumi/')) {
      final anime = int.parse(url.pathSegments.last);
      return json({
        'success': true,
        'bangumi': {
          'bangumiId': anime,
          'episodes': [
            for (var n = 1; n <= 2; n++)
              {'episodeId': anime * 100 + n, 'episodeNumber': n}
          ],
        }
      });
    }
    if (url.host == 'subjects.test') {
      return json(
          {'name': 'Title ${url.pathSegments.last}', 'date': '2021-01-02'});
    }
    if (url.host == 'graphql.anilist.co') {
      if (unavailable) return http.Response('', 503);
      final search = jsonDecode(req.body)['variables']['search'] as String;
      return json({
        'data': {
          'Media': {
            'idMal': int.parse(search.split(' ').last),
            'startDate': {'year': 2021}
          }
        }
      });
    }
    if (url.host == 'api.aniskip.com') {
      final ep = int.parse(url.pathSegments.last);
      return json({
        'found': true,
        'results': [
          {
            'skipType': 'op',
            'interval': {
              'startTime': ep * 10,
              'endTime': url.queryParameters.containsKey('episodeLength')
                  ? ep * 10 + 90
                  : 130
            }
          },
        ]
      });
    }
    return http.Response('', 404);
  }

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('np-skip-session-');
    StorageService.debugAppStorageDirectoryOverride = root;
  });
  tearDownAll(() async {
    StorageService.debugAppStorageDirectoryOverride = null;
    await root.delete(recursive: true);
  });

  setUp(() async {
    ++series;
    calls = [];
    delay = '';
    unavailable = false;
    started = Completer<void>();
    release = Completer<void>();
    SharedPreferences.setMockInitialValues({
      'dandanplay_server_mode': 'custom',
      'dandanplay_server_url': 'https://fixture.test',
      'bangumi_server_url': 'https://subjects.test',
    });
    AniSkipService.instance.clearCache();
    SkipIdResolver.clearCache();
    player = VideoPlayerState.forSettings(Player.withDelegate(_Player()),
        initialStatus: PlayerStatus.paused,
        initialDuration: const Duration(minutes: 24),
        initialVideoPath: '${root.path}/sample.mp4');
    await player.setIntroSkipEnabled(false);
    for (var n = 1; n <= 2; n++) {
      await DanmakuCacheManager.saveDanmakuToCache('${id(n)}', series, []);
    }
    await select(1);
    await player.setIntroSkipEnabled(true);
  });
  tearDown(() async {
    if (!release.isCompleted) release.complete();
    player.dispose();
    await DanmakuCacheManager.clearAllCache();
  });

  void scenario(String name, Future<void> Function() body) =>
      test(name, () => http.runWithClient(body, () => MockClient(serve)));

  scenario('changing the match for the same file uses the new episode number',
      () async {
    await player.fetchAniSkipSegments();
    expect(player.detectedSkipSegments.single.endSeconds, 100);
    await select(2);
    await player.fetchAniSkipSegments();
    expect(player.detectedSkipSegments.single.endSeconds, 110);
    expect(paths(), ['/v2/skip-times/$series/1', '/v2/skip-times/$series/2']);
  });

  scenario('slow old segment requests cannot overwrite a newer match',
      () async {
    delay = '/v2/skip-times/$series/1';
    final previous = player.fetchAniSkipSegments();
    await started.future.timeout(const Duration(seconds: 2));
    try {
      await select(2);
      await player.fetchAniSkipSegments().timeout(const Duration(seconds: 1));
    } finally {
      release.complete();
      await previous;
    }
    expect(player.detectedSkipSegments.single.endSeconds, 110);
  });

  scenario('concurrent entry points share the entire lookup chain', () async {
    await Future.wait(List.generate(8, (_) => player.fetchAniSkipSegments()));
    expect(player.detectedSkipSegments.single.endSeconds, 100);
    expect(calls.where((uri) => uri.host == 'subjects.test'), hasLength(1));
    expect(
        calls.where((uri) => uri.host == 'graphql.anilist.co'), hasLength(1));
    expect(paths(), hasLength(1));
    expect(calls.last.queryParameters['episodeLength'], '1440');
  });

  scenario('turning off skip invalidates pending work even if turned on again',
      () async {
    delay = '/v2/skip-times/$series/1';
    final inflight = player.fetchAniSkipSegments();
    await started.future.timeout(const Duration(seconds: 2));
    await player.setIntroSkipEnabled(false);
    await player.setIntroSkipEnabled(true);
    release.complete();
    await inflight;
    expect(player.detectedSkipSegments, isEmpty);
    await player.fetchAniSkipSegments();
    expect(player.detectedSkipSegments.single.endSeconds, 100);
  });

  scenario('a temporary ID resolution outage can recover on the same video',
      () async {
    unavailable = true;
    await player.fetchAniSkipSegments();
    expect(player.detectedSkipSegments, isEmpty);
    unavailable = false;
    await player.fetchAniSkipSegments();
    expect(player.detectedSkipSegments.single.endSeconds, 100);
  });

  scenario('late duration replaces a provisional result once while paused',
      () async {
    player.dispose();
    final backend = _LateDurationPlayer();
    addTearDown(backend.reported.close);
    player = VideoPlayerState.forSettings(backend,
        initialStatus: PlayerStatus.paused,
        initialVideoPath: '${root.path}/sample.mp4');
    await player.setIntroSkipEnabled(false);
    await select(1);
    await player.setIntroSkipEnabled(true);
    await player.fetchAniSkipSegments();
    expect(player.detectedSkipSegments.single.endSeconds, 130);
    final updated = Completer<void>();
    player.addListener(() {
      if (!updated.isCompleted &&
          player.detectedSkipSegments.any((s) => s.endSeconds == 100)) {
        updated.complete();
      }
    });
    backend.reported.add(const Duration(minutes: 24));
    backend.reported.add(const Duration(minutes: 24));
    await updated.future.timeout(const Duration(seconds: 1));
    expect(paths(), hasLength(2));
    expect(calls.last.queryParameters['episodeLength'], '1440');
    expect(calls.where((url) => url.host == 'subjects.test'), hasLength(1));
  });

  List<dynamic> reports() => [
        <dynamic, dynamic>{'time': '1.5', 'content': '跳伞 01:30'},
        <Object, Object>{'t': 2, 'c': '空降 01:32'},
        {'time': 3, 'content': '跳過 01:33'},
      ];

  test('a long mixed pool can end with reports and use local-only metadata',
      () async {
    final port = ReceivePort();
    addTearDown(port.close);
    final rows = <dynamic>[
      ...List.filled(50000, {'time': 1, 'content': '过场文字'}),
      null,
      5,
      {'c': '跳到 01:01', 't': -1},
      {'time': 'Infinity', 'content': '跳至 00:30'},
      ...reports(),
    ];
    rows.last['customMetadata'] = port;
    final pending = player.detectIntroSkipFromDanmaku(rows);
    rows.clear();
    await pending;
    expect(player.detectedSkipSegments.single.endSeconds, 92);
  });

  test('a large queued analysis cannot restore a cleared episode', () async {
    final pending = player.detectIntroSkipFromDanmaku([
      ...List.filled(50000, {'time': 1, 'content': '空降 01:20'}),
      ...reports(),
    ]);
    player.clearSkipSegments();
    await pending;
    expect(player.detectedSkipSegments, isEmpty);
  });

  test('a newer local report takes precedence over a dense earlier pool',
      () async {
    final pending = player.detectIntroSkipFromDanmaku(
      List.filled(12000, {'t': 3, 'c': '跳伞 01:00'}),
    );
    final current = player.detectIntroSkipFromDanmaku(reports());
    expect(player.detectedSkipSegments.single.endSeconds, 92);
    await Future.wait([pending, current]);
    expect(player.detectedSkipSegments.single.endSeconds, 92);
  });

  test('unusable intervals never replace a valid local report', () async {
    await player.detectIntroSkipFromDanmaku(reports());
    for (final (start, end) in [
      (0.0, double.infinity),
      (0.0, double.nan),
      (0.0, 0.0),
      (-1.0, 2.0),
      (3.0, 1.0),
      (double.nan, 1.0),
    ]) {
      player.applySkipSegment(SkipSegment(
          kind: SkipSegmentKind.opening,
          source: SkipSegmentSource.manual,
          startSeconds: start,
          endSeconds: end));
      expect(player.detectedSkipSegments.single.endSeconds, 92);
    }
  });
}
