import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/models/bangumi_model.dart';
import 'package:nipaplay/models/media_library_scope.dart';
import 'package:nipaplay/models/watch_history_model.dart';
import 'package:nipaplay/services/shared_episode_index.dart';
import 'package:nipaplay/utils/local_media_file.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  WatchHistoryItem history(String path) => WatchHistoryItem(
        filePath: path,
        animeName: 'Show',
        animeId: 1,
        episodeId: 11,
        watchProgress: 0,
        lastPosition: 0,
        duration: 0,
        lastWatchTime: DateTime(2026),
        isFromScan: true,
      );

  group('isLocalMediaFileMissing', () {
    test('follows the file on disk', () async {
      final dir = await Directory.systemTemp.createTemp('missing_media_');
      addTearDown(() => dir.delete(recursive: true));
      final video = await File('${dir.path}/第01话.mkv').create();

      expect(await isLocalMediaFileMissing(video.path), isFalse);
      await video.delete();
      expect(await isLocalMediaFileMissing(video.path), isTrue);
    });

    test('never judges sources it cannot stat', () async {
      for (final path in [
        '',
        'http://host/a.mkv',
        'https://host/a.mkv',
        'jellyfin://item',
        'emby://item',
        'webdav://host/a.mkv',
        'smb://host/share/a.mkv',
        'content://provider/document/1',
      ]) {
        expect(await isLocalMediaFileMissing(path), isFalse, reason: path);
      }
    });
  });

  group('hasPlayableFile', () {
    SharedEpisodeIndex index({
      required Set<String> missing,
      List<WatchHistoryItem> matches = const [],
      Object? matchError,
    }) =>
        SharedEpisodeIndex(
          [EpisodeData(id: 11, title: '第1话')],
          const [],
          loadMatches: (animeId, episodeId) async {
            expect((animeId, episodeId), (1, 11));
            if (matchError != null) throw matchError;
            return matches;
          },
          isFileMissing: (path) async => missing.contains(path),
        );

    test('a leftover record without its file is not playable', () async {
      final gone = history('/videos/01.mkv');
      final subject = index(missing: {gone.filePath}, matches: [gone]);

      expect(await subject.hasPlayableFile(1, 11, gone, null), isFalse);
    });

    test('an existing file or a missing record is reported as such', () async {
      final present = history('/videos/01.mkv');
      final subject = index(missing: const {});

      expect(await subject.hasPlayableFile(1, 11, present, null), isTrue);
      expect(await subject.hasPlayableFile(1, 11, null, null), isFalse);
      expect(await subject.hasPlayableFile(1, 11, history(''), null), isFalse);
    });

    test('another version of the episode keeps it playable', () async {
      final gone = history('/videos/01.mkv');
      final other = history('/videos/01 v2.mkv');
      final subject = index(missing: {gone.filePath}, matches: [gone, other]);

      expect(await subject.hasPlayableFile(1, 11, gone, null), isTrue);
    });

    test('versions outside the opened library do not count', () async {
      final gone = history('/videos/01.mkv');
      final remote = history('jellyfin://01');
      final subject = index(missing: {gone.filePath}, matches: [gone, remote]);

      expect(
        await subject.hasPlayableFile(
            1, 11, gone, const MediaLibraryScope(MediaLibraryScopeKind.local)),
        isFalse,
      );
    });

    test('an unreadable database does not hide the result', () async {
      final gone = history('/videos/01.mkv');
      final subject =
          index(missing: {gone.filePath}, matchError: StateError('db'));

      expect(await subject.hasPlayableFile(1, 11, gone, null), isFalse);
    });
  });
}
