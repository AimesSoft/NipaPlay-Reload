import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nipaplay/services/dandanplay_cache.dart';
import 'package:nipaplay/services/dandanplay_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late List<String> requests;
  late int animeId;
  int sequence = 445010;
  Completer<void>? gate;
  Completer<void>? started;
  bool failNext = false;

  void select(String server) {
    SharedPreferences.setMockInitialValues({
      'dandanplay_server_mode': 'custom',
      'dandanplay_server_url': 'https://$server.test',
    });
  }

  Future<http.Response> handle(http.Request request) async {
    final host = request.url.host;
    requests.add(host);
    final version = requests.length;
    if (started != null && !started!.isCompleted) {
      started!.complete();
      await gate!.future;
    }
    final failed = failNext;
    failNext = false;
    return http.Response(
        jsonEncode({
          'success': !failed,
          'bangumi': {
            'animeId': int.parse(request.url.pathSegments.last),
            'animeTitle': host,
            'version': version,
            'episodes': [
              {'episodeId': 1, 'episodeTitle': 'original'},
            ],
          },
        }),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'});
  }

  setUp(() {
    select('first');
    animeId = ++sequence;
    requests = [];
    started = null;
    gate = null;
    failNext = false;
  });
  tearDown(() {
    if (gate != null && !gate!.isCompleted) gate!.complete();
  });

  Future<Map<String, dynamic>> load({bool useCache = true, int? id}) async {
    final result = await DandanplayService.getBangumiDetails(
      id ?? animeId,
      useCache: useCache,
    );
    return result['bangumi'];
  }

  void cacheCase(String title, Future<void> Function() body) =>
      test(title, () => http.runWithClient(body, () => MockClient(handle)));

  cacheCase('the same anime ID is scoped to the selected provider', () async {
    expect((await load())['animeTitle'], 'first.test');
    select('second');
    expect((await load())['animeTitle'], 'second.test');
    select('first');
    expect((await load())['animeTitle'], 'first.test');
    expect(requests, ['first.test', 'second.test']);
  });

  cacheCase('switching providers while a request runs cannot reuse it',
      () async {
    started = Completer<void>();
    gate = Completer<void>();
    final old = load();
    await started!.future;
    select('second');
    final latest = load();
    gate!.complete();
    expect((await old)['animeTitle'], 'first.test');
    expect((await latest)['animeTitle'], 'second.test');
    expect((await load())['animeTitle'], 'second.test');
    expect(requests, ['first.test', 'second.test']);
  });

  cacheCase('a caller cannot mutate the nested cache or in-flight snapshots',
      () async {
    final results = await Future.wait([load(), load(), load()]);
    expect(requests, hasLength(1));
    results.first['episodes'][0]['episodeTitle'] = 'changed';
    results.first['episodes'].add({'episodeId': 2});
    expect(results.last['episodes'], hasLength(1));
    final cached = await load();
    expect(cached['episodes'], hasLength(1));
    expect(cached['episodes'][0]['episodeTitle'], 'original');
    expect(requests, hasLength(1));
  });

  cacheCase('uncached refresh cannot leave stale details visible', () async {
    expect((await load())['version'], 1);
    expect((await load(useCache: false))['version'], 2);
    expect((await load())['version'], greaterThanOrEqualTo(2));
  });

  cacheCase('a request started before refresh cannot repopulate the cache',
      () async {
    started = Completer<void>();
    gate = Completer<void>();
    final old = load();
    await started!.future;
    expect((await load(useCache: false))['version'], 2);
    gate!.complete();
    expect((await old)['version'], 1);
    expect((await load())['version'], greaterThanOrEqualTo(2));
  });

  cacheCase('failures are retried, concurrent success is reused', () async {
    failNext = true;
    await load();
    await Future.wait([load(), load()]);
    await load();
    expect(requests, hasLength(2));
  });

  group('cache limits', () {
    late DandanplayDetailsCache cache;
    late DateTime now;
    late List<int> loads;

    setUp(() {
      now = DateTime.utc(2026);
      cache = DandanplayDetailsCache(
        now: () => now,
        maxEntries: 3,
        maxEpisodes: 3000,
      );
      loads = [];
    });

    Future<Map<String, dynamic>> fetch(int id,
            {int count = 1, Future<void>? wait}) =>
        cache.get(
          endpoint: 'https://fixture.test',
          id: id,
          maxAge: const Duration(minutes: 15),
          useCache: true,
          load: () async {
            loads.add(id);
            if (wait != null) await wait;
            return {
              'success': true,
              'episodes': List.generate(count, (i) => {'episodeId': i}),
            };
          },
        );

    test(
        'both entry and total episode limits evict the least recently read details',
        () async {
      await fetch(1);
      await fetch(2);
      await fetch(3);
      await fetch(1);
      await fetch(4);
      await fetch(1);
      await fetch(2);
      expect(loads, [1, 2, 3, 4, 2]);
      await fetch(5, count: 2999);
      await fetch(2);
      await fetch(1);
      expect(loads, [1, 2, 3, 4, 2, 5, 1]);
    });

    test(
        'a single response over budget remains readable without evicting hot entries',
        () async {
      await fetch(1);
      final result = await fetch(2, count: 4000);
      expect(result['episodes'], hasLength(4000));
      await fetch(1);
      await fetch(2, count: 4000);
      expect(loads, [1, 2, 2]);
    });

    test('expiry is based on the time loaded, even on repeated hits', () async {
      await fetch(1);
      now = now.add(const Duration(minutes: 14));
      await fetch(1);
      expect(loads, [1]);
      now = now.add(const Duration(minutes: 1));
      await fetch(1);
      expect(loads, [1, 1]);
    });

    test('clearing one title during load preserves independent requests',
        () async {
      final gate = Completer<void>();
      final pending = [
        fetch(1, wait: gate.future),
        fetch(2, wait: gate.future)
      ];
      cache.clear(1);
      gate.complete();
      await Future.wait(pending);
      await fetch(1);
      await fetch(2);
      expect(loads, [1, 2, 1]);
      cache.clear();
      await fetch(2);
      expect(loads, [1, 2, 1, 2]);
    });
  });
}
