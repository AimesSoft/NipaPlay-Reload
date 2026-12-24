import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nipaplay/constants/settings_keys.dart';
import 'package:nipaplay/services/bangumi_service.dart';
import 'package:nipaplay/services/dandanplay_http_client.dart'
    show DandanplayLoginRequired;
import 'package:nipaplay/utils/network_settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SharedPreferences prefs;
  late BangumiService service;
  late List<String> requests;
  var offline = false;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    await NetworkSettings.setDandanplayServerMode(
        DandanplayServerMode.hongKong);
    requests = [];
    offline = false;
    service = BangumiService.forTesting(MockClient((request) async {
      final filter = request.url.queryParameters['filterAdultContent']!;
      requests.add(filter);
      if (offline) throw DandanplayLoginRequired();
      return http.Response(
        jsonEncode({
          'success': true,
          'bangumiList': [
            {'animeId': 1, 'animeTitle': 'Show A', 'airDay': 2},
            if (filter == 'false')
              {'animeId': 2, 'animeTitle': 'Show B', 'isRestricted': true},
          ],
        }),
        200,
      );
    }));
  });

  test('concurrent refreshes load once and callers can edit their own lists',
      () async {
    final calendars = await Future.wait(List.generate(
      12,
      (_) => service.getCalendar(forceRefresh: true),
    ));
    expect(requests, ['true']);
    calendars.first.clear();
    expect(calendars.last.single.name, 'Show A');
    expect((await service.getCalendar()).single.name, 'Show A');
    expect(requests, ['true']);
  });

  test('filter settings have separate disk caches and calendar material',
      () async {
    final all = await service.getCalendar(filterAdultContent: false);
    expect(all.map((a) => a.id), [1, 2]);
    expect((await service.getCalendar()).single.id, 1);
    expect(requests, ['false', 'true']);
    final fromDisk = BangumiService.forTesting(
        MockClient((_) async => throw DandanplayLoginRequired()));
    expect((await fromDisk.getCalendar()).single.id, 1);
    expect(await fromDisk.getCalendar(filterAdultContent: false), hasLength(2));
    expect((await fromDisk.calendarMaterial()).rows(), hasLength(1));
    await prefs.setBool('global_filter_adult_content', false);
    expect((await fromDisk.calendarMaterial()).rows(), hasLength(2));
  });

  test('an offline refresh cannot return results for the opposite filter',
      () async {
    await service.getCalendar(filterAdultContent: false);
    offline = true;
    await expectLater(
        service.getCalendar(), throwsA(isA<DandanplayLoginRequired>()));
    final all = await service.getCalendar(
        filterAdultContent: false, forceRefresh: true);
    expect(all.map((a) => a.id), [1, 2]);
  });

  test('a missing title is reported without retrying', () async {
    var attempts = 0;
    final missing = BangumiService.forTesting(MockClient((_) async {
      attempts++;
      return http.Response('', 404);
    }));
    await expectLater(missing.getAnimeDetails(8),
        throwsA(predicate((error) => error.toString().contains('未找到该番剧'))));
    expect(attempts, 1);
  });

  test('language changes do not reuse a calendar in another script', () async {
    await prefs.setString(SettingsKeys.appLanguageMode, 'simplified');
    expect((await service.getCalendar()).single.language, 'zh');
    await prefs.setString(SettingsKeys.appLanguageMode, 'traditional');
    expect((await service.getCalendar()).single.language, 'zh_Hant');
    await prefs.setString(SettingsKeys.appLanguageMode, 'simplified');
    expect((await service.getCalendar()).single.language, 'zh');
    expect(requests, hasLength(2));
  });
}
