import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nipaplay/constants/settings_keys.dart';
import 'package:nipaplay/services/dandanplay_service.dart';
import 'package:nipaplay/services/dandanplay_service_stub.dart' as web;
import 'package:nipaplay/services/danmaku_cache_manager.dart';
import 'package:nipaplay/utils/dandanplay_comments.dart';
import 'package:nipaplay/utils/storage_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late SharedPreferences prefs;
  late List<Uri> calls;
  late String id;
  int sequence = 10800;
  const fixture = 'https://fixture.test';
  const other = 'https://other.test';
  const row = {
    'p': '1.5,1,16777215,507',
    'm': '弹幕測試',
    'source': 'bilibili',
    'cid': 701,
    'originalId': '888',
    'sourceVideoId': '444',
  };
  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('nipaplay_comments_');
    StorageService.debugAppStorageDirectoryOverride = root;
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'dandanplay_server_mode': 'custom',
      'dandanplay_server_url': fixture,
    });
    prefs = await SharedPreferences.getInstance();
    id = '${++sequence}';
    calls = [];
  });
  tearDown(() async {
    await DanmakuCacheManager.clearAllCache();
  });
  tearDownAll(() async {
    StorageService.debugAppStorageDirectoryOverride = null;
    await root.delete(recursive: true);
  });

  http.Response response(List<Object?> rows) =>
      http.Response.bytes(utf8.encode(jsonEncode({'comments': rows})), 200,
          headers: {'content-type': 'application/json; charset=utf-8'});

  Future<Map<String, dynamic>> read() =>
      DandanplayService.getDanmaku(id, 20001);

  void scenario(
    String name,
    Future<void> Function() body,
    FutureOr<http.Response> Function(Uri url) serve,
  ) =>
      test(
          name,
          () => http.runWithClient(
              body,
              () => MockClient((r) async {
                    calls.add(r.url);
                    return serve(r.url);
                  })));

  scenario('concurrent players share one download and keep separate lists',
      () async {
    final data = await Future.wait(List.generate(6, (_) => read()));
    expect(calls, hasLength(1));
    data.first['comments'].clear();
    expect(data.last['comments'], hasLength(1));
    final warm = await read();
    expect(warm['fromCache'], isTrue);
    expect(warm['comments'], hasLength(1));
    expect(calls, hasLength(1));
  }, (url) async {
    await Future<void>.delayed(const Duration(milliseconds: 15));
    return response([row]);
  });

  for (final browser in [false, true]) {
    scenario('isolates malformed comments and preserves origins (web=$browser)',
        () async {
      Future<Map<String, dynamic>> load() =>
          browser ? web.DandanplayService.getDanmaku(id, 20001) : read();
      final data = await load();
      expect(data['count'], 2);
      final entries = data['comments'] as List;
      expect(entries.map((e) => e['source']), ['bilibili', 'acfun']);
      expect(entries.first['senderId'], '507');
      expect(entries.first['content'], row['m']);
      expect(entries.first['platformVideoId'], '444');
      expect(entries.first['platformDanmakuId'], '888');
      if (!browser) {
        final again = await read();
        expect(again['comments'], entries);
      }
      expect(calls, hasLength(1));
    },
        (url) => response([
              {'p': 'NaN,1,0,1', 'm': 'bad'},
              null,
              5,
              'invalid',
              {},
              row,
              row,
              {...row, 'p': '1e309,1,0,0'},
              {...row, 'source': 'acfun'},
            ]));
  }

  scenario('invalid payloads do not replace a usable pool or block retries',
      () async {
    await expectLater(read(), throwsA(anything));
    expect(calls, hasLength(1));
    expect(await DanmakuCacheManager.getDanmakuFromCache(id), isNull);
    expect((await read())['count'], 1);
    expect(calls, hasLength(2));
  }, (url) => calls.length == 1 ? response([{}]) : response([row]));

  scenario('a legitimate empty list is cached', () async {
    expect((await read())['comments'], isEmpty);
    expect((await read())['fromCache'], isTrue);
    expect(calls, hasLength(1));
  }, (url) => response([]));

  scenario('permanent failures are not repeated', () async {
    await expectLater(read(), throwsA(anything));
    expect(calls, hasLength(1));
  }, (url) => http.Response('not found', 404));

  scenario('a transient server failure retries once and succeeds', () async {
    expect((await read())['count'], 1);
    expect(calls, hasLength(2));
  }, (url) => calls.length == 1 ? http.Response('', 503) : response([row]));

  scenario('repeated server failures stop after a single retry', () async {
    await expectLater(read(), throwsA(anything));
    expect(calls, hasLength(2));
  }, (url) => http.Response('', 503));

  scenario('each server and script conversion uses its own disk cache',
      () async {
    Future<String> content() async =>
        (await read())['comments'].first['content'];
    expect(await content(), 'fixture.test-1');
    await prefs.setString('dandanplay_server_url', other);
    expect(await content(), 'other.test-1');
    await prefs.setBool(SettingsKeys.danmakuConvertToSimplified, false);
    expect(await content(), 'other.test-0');
    await DanmakuCacheManager.maintainRecoverableCache(() async {});
    await prefs.setBool(SettingsKeys.danmakuConvertToSimplified, true);
    expect(await content(), 'other.test-1');
    await prefs.setString('dandanplay_server_url', fixture);
    expect(await content(), 'fixture.test-1');
    expect(calls, hasLength(3));
    final cached = await DanmakuCacheManager.getDanmakuFromCache(id);
    expect(cached!.single['content'], 'fixture.test-1');
  },
      (url) => response([
            {...row, 'm': '${url.host}-${url.queryParameters['chConvert']}'}
          ]));

  test('switching servers does not share an in-flight download', () async {
    final started = Completer<void>();
    final release = Completer<void>();
    await http.runWithClient(() async {
      final previous = read();
      await started.future;
      await prefs.setString('dandanplay_server_url', other);
      try {
        final fresh = await read().timeout(const Duration(seconds: 2));
        expect(fresh['comments'].single['content'], 'other.test');
      } finally {
        release.complete();
        await previous;
      }
      final latest = await read();
      expect(latest['comments'].single['content'], 'other.test');
    },
        () => MockClient((request) async {
              if (request.url.host == 'fixture.test') {
                started.complete();
                await release.future;
              }
              return response([
                {...row, 'm': request.url.host}
              ]);
            }));
  });

  test('strict single-row parsing keeps reporting invalid inputs', () {
    expect(() => parseDandanplayComment({'p': '1', 'm': 'x'}),
        throwsFormatException);
  });
}
