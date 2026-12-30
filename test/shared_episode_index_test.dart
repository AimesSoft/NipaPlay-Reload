import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/themes/nipaplay/widgets/shared_remote_file_picker.dart';
import 'package:nipaplay/models/bangumi_model.dart';
import 'package:nipaplay/models/watch_history_model.dart';
import 'package:nipaplay/models/shared_remote_library.dart';
import 'package:nipaplay/services/shared_episode_index.dart';

void main() {
  EpisodeData row(int id, String title) => EpisodeData(id: id, title: title);
  SharedRemoteEpisode file(String share, String title,
          {int? id, String name = '', bool exists = true}) =>
      SharedRemoteEpisode(
          shareId: share,
          title: title,
          fileName: name,
          streamPath: 'http://server/$share',
          fileExists: exists,
          episodeId: id);

  test('specials and wrong seasons cannot take a regular row', () {
    final rows = [row(1, '第1话'), row(2, 'S02E01')];
    final ova = file('a', '第1话', name: 'Show OVA [01].mkv');
    final regular = file('b', 'Show S02E01', id: 42);
    final ambiguous = SharedEpisodeIndex(rows, [ova, regular]);
    expect(ambiguous[1], isNull);
    expect(ambiguous[2], isNull);
    final index =
        SharedEpisodeIndex([rows.last], [ova, file('c', 'S01E01'), regular]);
    expect(index[2], same(regular));
    expect(SharedEpisodeIndex([row(3, 'SP 01')], [regular])[3], isNull);
  });
  test('reserve exact IDs even when missing and reject contradictory titles',
      () {
    final rows = [row(1, '第1话'), row(2, '第2话')];
    final exact = file('a', '第2话', id: 1);
    final index =
        SharedEpisodeIndex(rows, [exact, file('b', '第2话', name: 'S01E03')]);
    expect(index[1], same(exact));
    expect(index[2], isNull);
    expect(
        SharedEpisodeIndex(rows,
                [file('a', '第2话', id: 1, exists: false), file('b', '第1话')])[1]
            ?.fileExists,
        isFalse);
  });
  test('exact identifiers accept alternate encodes, preferring a live file',
      () {
    final rows = [row(10, '第3话')];
    final missing = file('missing', 'EP03', id: 10, exists: false);
    final hd = file('hd', 'EP03', id: 10);
    final uhd = file('uhd', 'EP03', id: 10);
    final versions = SharedEpisodeIndex(rows, [missing, hd, uhd]);
    expect(versions[10], same(hd));
    expect(versions.unassigned, [uhd]);
    expect(SharedEpisodeIndex(rows, [hd, missing])[10], same(hd));
    for (final crc in ['9E12ABCD', 'ED12ABCD']) {
      final version =
          file('v', '第3话', name: '[Group] Show [03][1080p][$crc].mkv');
      expect(SharedEpisodeIndex(rows, [version])[10], same(version));
    }
  });
  test('a series number does not override explicit metadata', () {
    final rows = [row(5, '第5话')];
    final good =
        file('v', '第5话', name: '[Group] Mob Psycho 100 - 05 [1080p].mkv');
    expect(SharedEpisodeIndex(rows, [good])[5], same(good));
  });
  test('alternate encodes with a consistent remote ID share a row and progress',
      () async {
    final rows = [row(10, '第3话 犯罪预告')];
    final first = file('hd', '第3话', id: 33, name: 'EP03 [1080p].mkv');
    final second = file('uhd', '第3话', id: 33, name: 'EP03 [2160p].mkv');
    final local = WatchHistoryItem(
        filePath: first.streamPath,
        animeName: 'Show',
        animeId: 1,
        episodeId: 10,
        watchProgress: 0.5,
        lastPosition: 500,
        duration: 1000,
        lastWatchTime: DateTime(2026));
    final index = SharedEpisodeIndex(rows, [first, second],
        loadByPath: (path) async => path == local.filePath ? local : null);
    expect(index[10], same(first));
    expect(index.historyId(10), 33);
    expect(index.matchesHistory(10, local), isTrue);
    expect(await index.historyFor(1, 10, null), same(local));
  });
  test('show metadata and episode subtitles do not look like bonus files', () {
    BangumiAnime anime(String name, String type) => BangumiAnime(
        id: 1,
        name: name,
        nameCn: name,
        imageUrl: '',
        language: 'zh',
        dandanplayType: type);
    final rows = [row(10, '第3话')];
    final ova = file('a', '第3话', name: 'Show OVA [03].mkv');
    expect(SharedEpisodeIndex(rows, [ova], anime: anime('Show', 'TV'))[10],
        isNull);
    expect(SharedEpisodeIndex(rows, [ova], anime: anime('Show', 'OVA'))[10],
        same(ova));
    const name = 'Fate EXTRA Last Encore';
    for (final title in ['$name [03].mkv', 'S01E03 犯罪预告.mkv']) {
      final regular = file('b', '第3话', name: title);
      expect(SharedEpisodeIndex(rows, [regular], anime: anime(name, 'TV'))[10],
          same(regular));
    }
  });

  test('compatible versions merge season hints while a conflict stays rejected',
      () {
    final rows = [row(10, 'S01E03')];
    final plain = file('a', 'EP03', id: 33);
    final s1 = file('b', 'S01E03', id: 33);
    final s2 = file('c', 'S02E03', id: 33);
    expect(SharedEpisodeIndex(rows, [plain, s1])[10], same(plain));
    expect(SharedEpisodeIndex(rows, [plain, s2])[10], isNull);
    expect(SharedEpisodeIndex(rows, [s1, s2, plain])[10], isNull);
  });

  test('duplicate server records and old synthetic IDs are not lost', () {
    final rows = [row(10, '第3话'), row(11, '第4话')];
    final a = file('same', 'EP03', id: 10);
    final exact = SharedEpisodeIndex(rows, [a, file('same', 'EP03', id: 10)]);
    expect(exact[10], same(a));
    expect(exact.unassigned, isEmpty);
    final legacy = file('old', 'EP03');
    final index = SharedEpisodeIndex(rows, [legacy]);
    final old = WatchHistoryItem(
        filePath: legacy.streamPath,
        animeName: 'Show',
        animeId: 1,
        episodeId: 123456,
        watchProgress: 0.5,
        lastPosition: 500,
        duration: 1000,
        lastWatchTime: DateTime(2026));
    expect(index.matchesHistory(10, old), isTrue);
    expect(index.matchesHistory(10, old.copyWith(episodeId: 11)), isFalse);
  });
  testWidgets('ambiguous versions are offered for manual selection',
      (tester) async {
    final hd = file('hd', 'EP03', name: 'Show 03 [1080p].mkv');
    final uhd = file('uhd', 'EP03', name: 'Show 03 [2160p].mkv');
    final index = SharedEpisodeIndex([row(10, '第3话')], [hd, uhd]);
    expect(index[10], isNull);
    SharedRemoteEpisode? selected;
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: SharedRemoteFilePicker(
                files: index.unassigned, onSelected: (f) => selected = f))));
    await tester.tap(find.text('其他文件（2）'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(selected, isNull);
    expect(find.text('选择视频文件'), findsNothing);

    await tester.tap(find.text('其他文件（2）'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(uhd.fileName));
    await tester.pumpAndSettle();
    expect(selected, same(uhd));
  }, variant: TargetPlatformVariant.all());

  test('only a unique live stream may supply a fallback', () {
    final rows = [row(10, '第3集')];
    final good = file('a', 'EP03', id: 33);
    for (final duplicate in [
      file('b', '[03]'),
      file('a', 'EP01'),
      file('c', 'EP01', id: 33)
    ]) {
      expect(SharedEpisodeIndex(rows, [good, duplicate])[10], isNull);
    }
    final index =
        SharedEpisodeIndex(rows, [good, file('b', '[03]', exists: false)]);
    expect(index[10], same(good));
    expect(index.historyId(10), 33);
    expect(index.historyId(11), 11);
    expect(rows.indexWhere((row) => index.historyId(row.id) == 33), 0);
  });
}
