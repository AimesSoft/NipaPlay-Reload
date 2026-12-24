import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/services/subtitle_service.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  final service = SubtitleService();
  late Directory dir;
  late String video;
  late List<Map<String, dynamic>> entries;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('subtitle-persistence-');
    video =
        (await File(p.join(dir.path, 'show.mkv')).writeAsString('video')).path;
    entries = [
      for (final name in ['a.srt', 'b.srt', 'c.srt', 'd.srt'])
        {
          'name': name,
          'type': 'srt',
          'path':
              (await File(p.join(dir.path, name)).writeAsString('text')).path,
          'isActive': false,
        },
    ];
    service.clearAllCache();
  });
  tearDown(() async {
    service.clearAllCache();
    await dir.delete(recursive: true);
  });

  test('simultaneous menu registrations retain each unique path exactly once',
      () async {
    await Future.wait([
      for (final entry in entries) service.addExternalSubtitle(video, entry),
      service.addExternalSubtitle(video, entries.first),
    ]);
    service.clearCache(video);
    final stored = await service.loadExternalSubtitles(video);
    expect(stored.map((e) => e['name']),
        unorderedEquals(entries.map((e) => e['name'])));
  });

  test(
      'menu clients cannot mutate each other or a pending write through a cached list',
      () async {
    await service.addExternalSubtitles(video, entries);
    final first = await service.loadExternalSubtitles(video);
    first[0]['name'] = 'mutated';
    first.removeAt(1);
    final second = await service.loadExternalSubtitles(video);
    expect(second, entries);
    expect(second.first['name'], 'a.srt');
  });

  test('removing an earlier row keeps the remembered path and fixes its index',
      () async {
    final current = entries[2]['path'] as String;
    await service.addExternalSubtitles(video, entries, activePath: current);
    expect(await service.getLastActiveSubtitleIndex(video), 2);
    await service.removeExternalSubtitle(video, 0);
    expect(await service.getLastActiveSubtitleIndex(video), 1);
    final stored = await service.loadExternalSubtitles(video);
    expect(stored[1]['path'], current);
    expect(stored[1]['isActive'], true);
    await service.removeExternalSubtitle(video, 1);
    expect(await service.getLastActiveSubtitleIndex(video), isNull);
  });

  test('clearing active subtitles removes the remembered index', () async {
    await service.addExternalSubtitles(video, entries,
        activePath: entries.last['path'] as String);
    await service.setExternalSubtitleActive(video, -1, false);
    expect(await service.getLastActiveSubtitleIndex(video), isNull);
    expect(
        (await service.loadExternalSubtitles(video))
            .any((s) => s['isActive'] == true),
        isFalse);
  });

  test(
      'an externally deleted file cannot shift selection onto a different track',
      () async {
    await service.addExternalSubtitles(video, entries,
        activePath: entries.last['path'] as String);
    await File(entries.first['path'] as String).delete();
    final visible = await service.loadExternalSubtitles(video);
    expect(visible, hasLength(3));
    final saved = await service.readExternalSubtitlePreferences(video);
    expect(saved.subtitles[saved.activeIndex!]['path'], entries.last['path']);
    final prefs = await SharedPreferences.getInstance();
    final decoded =
        jsonDecode(prefs.getString('external_subtitles_show.mkv-5')!) as List;
    expect(decoded.where((item) => item['isActive'] == true).single['path'],
        entries.last['path']);
  });
}
