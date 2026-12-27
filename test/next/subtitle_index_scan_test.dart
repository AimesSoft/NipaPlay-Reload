import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/constants/settings_keys.dart';
import 'package:nipaplay/next/subtitles/index_scan.dart';
import 'package:nipaplay/next/subtitles/library.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'media_test_support.dart';

void main() {
  late MediaFixture f;
  late SubtitleLibrary library;
  late SharedPreferences prefs;
  late String id, path, key, traditional, simplified;

  Future<Map<String, Object?>> scan() async => reconcileSubtitleIndex(
        db: f.jobs.database,
        identities: f.identities,
        root: f.root,
        locations: [
          {'file_id': id, 'locator': path}
        ],
        probe: library.probe,
        preferences:
            SubtitleIndexPreferences.fromJson(await library.indexPreferences()),
      );

  Future<String?> selected() async {
    final facts = await library.facts(id);
    final choice = (facts['selection'] as Map?)?['trackId'];
    if (choice == null) return null;
    return (facts['tracks'] as List)
        .singleWhere((t) => t['id'] == choice)['path'] as String?;
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues(
        {SettingsKeys.appLanguageMode: 'traditional'});
    prefs = await SharedPreferences.getInstance();
    f = MediaFixture();
    await f.open();
    library = SubtitleLibrary(f.service, f.root,
        probe: (_) async => {'subtitles': []});
    id = await f.file('Show.S01E01.mkv');
    final base = p.join(f.media.path, 'Show.S01E01');
    path = '$base.mkv';
    key = '${p.basename(path)}-${await File(path).length()}';
    traditional = '$base.TC.srt';
    simplified = '$base.SC.srt';
    for (final file in [traditional, simplified, '$base.en.srt']) {
      await File(file).writeAsString('caption');
    }
  });

  tearDown(() async {
    await library.close();
    await f.close();
  });

  test(
      'interactive and catalogue scans agree, retain explicit off and avoid redundant writes',
      () async {
    expect((await scan())['changed'], 1);
    expect(await selected(), traditional);
    final initial = await library.facts(id);
    await library.inspect(id, path);
    expect(await library.facts(id), initial);
    await prefs.setString(SettingsKeys.appLanguageMode, 'simplified');
    await library.inspect(id, path);
    expect(await selected(), simplified);
    expect((await scan())['changed'], 0);
    await library.select(id, null);
    await prefs.setString(SettingsKeys.appLanguageMode, 'traditional');
    expect((await scan())['changed'], 0);
    expect(await selected(), isNull);
    await library.inspect(id, path);
    expect(await selected(), isNull);
  });

  test('a saved path wins over a stale menu index, even when listed last',
      () async {
    await prefs.setString(
        'video_subtitle_map', jsonEncode({path: traditional}));
    await prefs.setString(
        'external_subtitles_$key',
        jsonEncode([
          {'path': simplified}
        ]));
    await prefs.setInt('last_active_subtitle_$key', 0);
    await library.inspect(id, path);
    expect(await selected(), traditional);
    expect((await scan())['changed'], 0);
    expect(await selected(), traditional);
  });

  test('damaged Classic preferences cannot block scans or mutate user data',
      () async {
    await prefs.setString('video_subtitle_map', '{incomplete');
    await prefs.setString('external_subtitles_$key', '[]not valid');
    final original = {for (final k in prefs.getKeys()) k: prefs.get(k)};
    expect((await scan())['failed'], 0);
    expect(await selected(), traditional);
    await library.inspect(id, path);
    expect(await selected(), traditional);
    expect({for (final k in prefs.getKeys()) k: prefs.get(k)}, original);
  });
}
