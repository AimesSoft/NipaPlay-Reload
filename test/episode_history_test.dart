import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/models/media_library_scope.dart';
import 'package:nipaplay/models/playable_item.dart';
import 'package:nipaplay/models/watch_history_database.dart';
import 'package:nipaplay/models/watch_history_model.dart';
import 'package:nipaplay/services/episode_file_selection_service.dart';
import 'package:nipaplay/models/bangumi_model.dart';
import 'package:nipaplay/models/shared_remote_library.dart';
import 'package:nipaplay/services/shared_episode_index.dart';
import 'package:nipaplay/services/episode_history.dart';
import 'package:nipaplay/utils/storage_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

WatchHistoryItem _item(String path,
        {int episode = 1, int time = 0, bool watched = true}) =>
    WatchHistoryItem(
      animeId: 10,
      episodeId: episode,
      filePath: path,
      animeName: '测试',
      watchProgress: watched ? 0.5 : 0,
      lastPosition: watched ? 5000 : 0,
      duration: 10000,
      isFromScan: !watched,
      lastWatchTime: DateTime(2026).add(Duration(seconds: time)),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const local = MediaLibraryScope(MediaLibraryScopeKind.local);
  late Directory temp;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    temp = await Directory.systemTemp.createTemp('episode-history-');
    StorageService.debugAppStorageDirectoryOverride = temp;
    WatchHistoryManager.resetForTesting();
  });

  tearDown(() async {
    await WatchHistoryDatabase.instance.close();
    WatchHistoryManager.resetForTesting();
    StorageService.debugAppStorageDirectoryOverride = null;
    await temp.delete(recursive: true);
  });

  test('deleted files are unavailable without deleting matches or progress',
      () async {
    final db = WatchHistoryDatabase.instance;
    final file = await File('${temp.path}/episode 1.mkv').create();
    final item = _item(file.path);
    await db.insertOrUpdateWatchHistory(item);
    await db.insertOrUpdateWatchHistory(
        _item('${temp.path}/2.mkv', episode: 2, watched: false));
    await file.delete();

    final missing = await EpisodeHistory.load(10, scope: local);
    expect(missing.byEpisode, isEmpty);
    expect(missing.lastWatched?.lastPosition, 5000);
    expect(await db.getHistoryByAnimeId(10), hasLength(2));
    await file.create();
    final restored = await EpisodeHistory.load(10, scope: local);
    expect(restored.byEpisode.keys, [1]);
    expect(restored.lastWatched?.lastPosition, 5000);
  });

  test('checks paths and file URIs without probing other playback backends',
      () async {
    final file = await File('${temp.path}/第 1 话%20.mkv').create();
    expect(await isEpisodeFileAvailable(file.path), isTrue);
    expect(await isEpisodeFileAvailable(file.uri.toString()), isTrue);
    expect(await isEpisodeFileAvailable(temp.path), isFalse);
    await file.delete();
    expect(await isEpisodeFileAvailable(file.uri.toString()), isFalse);
    for (final path in [
      '',
      '  ',
      r'Z:\missing\fixture.mkv',
      'file:///bad.mkv?x=1'
    ]) {
      expect(await isEpisodeFileAvailable(path), isFalse, reason: path);
    }
    for (final scheme in [
      'http',
      'https',
      'smb',
      'webdav',
      'dav',
      'dandanplay',
      'jellyfin',
      'emby',
      'content',
      'rtsp'
    ]) {
      expect(
          await isEpisodeFileAvailable('$scheme://test.invalid/1.mkv'), isTrue,
          reason: scheme);
    }
  });

  test(
      'one lookup picks the latest available in-scope version, excluding cleared matches',
      () async {
    final first = _item('/v1.mkv');
    final second = _item('/v2.mkv', time: 1);
    final scanned = _item('/scan.mkv', episode: 2, time: 5, watched: false);
    final checked = <String>[];
    var queries = 0;
    final result =
        await EpisodeHistory.load(10, scope: local, loadItems: (id) async {
      expect(id, 10);
      queries++;
      return [
        _item('/offline.mkv', time: 2),
        second,
        first,
        scanned,
        _item('/cleared.mkv', time: 6).withoutMatchInfo(),
        _item('/other.mkv').copyWith(animeId: 11),
        _item('smb://nas/ignored.mkv', time: 10),
        _item('', time: 8),
      ];
    }, isAvailable: (path) async {
      checked.add(path);
      return path != '/offline.mkv';
    });
    expect(queries, 1);
    expect(checked,
        unorderedEquals(['/offline.mkv', '/v1.mkv', '/v2.mkv', '/scan.mkv']));
    expect(result.byEpisode, {1: second, 2: scanned});
    expect(result.lastWatched?.filePath, '/offline.mkv');
  });

  test('a newer scan does not displace an available half-watched version',
      () async {
    final watched = _item('/v1.mkv', time: 1);
    final scanned = _item('/v2.mkv', time: 2, watched: false);
    for (final order in [
      [watched, scanned],
      [scanned, watched]
    ]) {
      final history = await EpisodeHistory.load(10,
          loadItems: (_) async => order, isAvailable: (_) async => true);
      expect(history.lastWatched, same(watched));
      expect(history.byEpisode[1], same(watched));
    }
  });

  test('a missing finished episode remains the cursor, never a target',
      () async {
    final finished = _item('/2.mkv', episode: 2, time: 2)
        .copyWith(lastPosition: 10000, watchProgress: 1);
    final history = await EpisodeHistory.load(10,
        loadItems: (_) async => [
              _item('/1.mkv'),
              finished,
              _item('/3.mkv', episode: 3, watched: false),
            ],
        isAvailable: (path) async => path != '/2.mkv');
    expect(history.lastWatched, same(finished));
    expect(history.byEpisode.keys, [1, 3]);
  });

  test('a remote file with another number supplies progress to its row',
      () async {
    const url = 'http://server/api/v1/stream/first';
    final stored = WatchHistoryItem(
      filePath: url,
      animeName: 'Show',
      animeId: 7,
      episodeId: 900,
      watchProgress: .4,
      lastPosition: 400,
      duration: 1000,
      lastWatchTime: DateTime(2026, 12, 2),
    );
    // A record saved under the row's own number belongs to some other file.
    final unrelated = WatchHistoryItem(
      filePath: 'http://server/api/v1/stream/other',
      animeName: 'Show',
      animeId: 7,
      episodeId: 2,
      watchProgress: .1,
      lastPosition: 100,
      duration: 1000,
      lastWatchTime: DateTime(2026, 12, 1),
    );
    final index = SharedEpisodeIndex(
      [EpisodeData(id: 1, title: '第1话'), EpisodeData(id: 2, title: '第2话')],
      [
        SharedRemoteEpisode(
            shareId: 'first',
            title: '第1话',
            fileName: '',
            streamPath: url,
            fileExists: true,
            episodeId: 900),
        SharedRemoteEpisode(
            shareId: 'second',
            title: '第2话',
            fileName: '',
            streamPath: 'http://server/api/v1/stream/second',
            fileExists: true),
      ],
      loadByPath: (path) async => path == url ? stored : null,
    );
    expect(index.renumbered, unorderedEquals([1, 2]));

    final history = await EpisodeHistory.load(
      7,
      index: index,
      loadItems: (_) async => [unrelated],
      isAvailable: (_) async => true,
    );

    expect(history.byEpisode[1], same(stored));
    expect(history.byEpisode.containsKey(2), isFalse);
    expect(history.lastWatched, same(stored));
    expect(index.matchesHistory(1, history.lastWatched!), isTrue);
  });

  test('a long series bounds concurrent checks and preserves preference order',
      () async {
    final matches = List.generate(1024, (i) => _item('/$i.mkv', episode: i));
    final gate = Completer<void>();
    var checking = 0;
    var peak = 0;
    final pending = availableEpisodeFiles(matches, isAvailable: (path) async {
      checking++;
      if (checking > peak) peak = checking;
      if (path == '/0.mkv') await gate.future;
      await Future<void>.value();
      checking--;
      return path != '/5.mkv';
    });
    await Future<void>.delayed(Duration.zero);
    gate.complete();
    expect(await pending, matches.where((item) => item.episodeId != 5));
    expect(peak, inInclusiveRange(2, 8));
    expect(checking, 0);
  });

  test('the chooser skips missing versions and rechecks the chosen file',
      () async {
    final file = await File('${temp.path}/present.mkv').create();
    final rows = [_item('${temp.path}/missing.mkv'), _item(file.path)];
    var unavailable = 0;
    final service = EpisodeFileSelectionService(
      loadHistory: (_) async => rows.first,
      loadMatches: (_, __) async => rows,
    );
    final request =
        PlayableItem(videoPath: rows.first.filePath, historyItem: rows.first);
    final only = await service.resolve(request,
        choose: (_, __) async => fail('there is only one playable file'));
    expect(only?.videoPath, file.path);
    rows.add(_item('webdav://dav/1.mkv'));
    final selected = await service.resolve(request,
        onUnavailable: () => unavailable++,
        choose: (choices, _) async {
          expect(choices.map((c) => c.history.filePath),
              [file.path, rows.last.filePath]);
          await file.delete();
          return choices.first;
        });
    expect(selected, isNull);
    expect(unavailable, 1);
    rows.removeLast();
    for (final scope in [null, local]) {
      final none = await service.resolve(request.withMediaLibraryScope(scope),
          onUnavailable: () => unavailable++,
          choose: (_, __) async => fail('no files are available'));
      expect(none, isNull);
    }
    expect(unavailable, 3);
  });

  test('cancellation during a file check suppresses stale playback and notices',
      () async {
    final item = _item('/missing.mkv');
    var cancelled = false;
    final service = EpisodeFileSelectionService(
      loadHistory: (_) async => item,
      loadMatches: (_, __) async => [item],
      isAvailable: (_) async {
        cancelled = true;
        return false;
      },
    );
    expect(
        await service.resolve(
          PlayableItem(videoPath: item.filePath, historyItem: item),
          isCancelled: () => cancelled,
          onUnavailable: () => fail('cancelled'),
          choose: (_, __) async => fail('cancelled'),
        ),
        isNull);
  });
}
