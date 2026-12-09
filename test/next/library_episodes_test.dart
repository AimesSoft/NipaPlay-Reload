import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipa_harness/nipa_harness.dart';
import 'package:nipaplay/next/media/metadata_provider.dart';
import 'package:nipaplay/next/mesh/library_capability.dart';

import 'media_test_support.dart';

/// media.library.episodes: one work as stored, work → release → episode →
/// files and sources, with facts and no verdicts.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late MediaFixture f;
  late String workId, releaseId, episodeId, fileId;

  setUp(() async {
    f = MediaFixture();
    await f.open(sources: ['tmdb', 'dandanplay']);
    fileId = await f.file('ep1.mkv');
    final bound = await f.call('media.identity.bind_batch', {
      'requestId': 'normal-ep1',
      'entries': [tmdbBinding(fileId)]
    });
    final entry = (bound['entries'] as List).single as Map;
    workId = entry['workId'] as String;
    releaseId = entry['releaseId'] as String;
    episodeId = (entry['episodeIds'] as List).single as String;
  });
  tearDown(() => f.close());

  test('lists releases, episodes, files with path existence and source states',
      () async {
    // A local episode whose only file has since left the disk.
    final gone = await f.file('ep2.mkv');
    await f.call('media.entities.put_batch', {
      'requestId': 'local-2',
      'reason': '本地目录',
      'entries': [
        {
          'entityId': 'episode-local-2',
          'kind': 'episode',
          'parentId': releaseId,
          'title': '第2集',
          'number': '2',
          'season': 1,
          'fileIds': [gone],
        }
      ],
    });
    final goneLocator = (await f.identities.locations(gone)).single['locator'];
    await File(goneLocator as String).delete();
    // A refresh of the first episode that failed.
    f.tmdb.handlers['/3/tv/9001/season/1/episode/1'] = (_) =>
        throw const Failure(FailureCode.unavailable,
            'tmdb authentication or quota authorization required.');
    final refresh = await f.call('media.metadata.refresh',
        {'ref': mediaEpisodeRef(1), 'requestId': 'refresh-ep1'});
    await waitForJob(f.engine,
        (refresh['job'] as Map)['jobId'] as String, JobState.failed);

    final view =
        await f.call('media.library.episodes', {'workId': workId});
    expect(view['workId'], workId);
    expect(view['onThisDevice'], true);
    expect([for (final s in (view['sources'] as List).cast<Map>()) s['ref']],
        contains(equals(mediaWorkRef)));
    final release = (view['releases'] as List).single as Map;
    expect(release['releaseId'], releaseId);
    expect(release['season'], 1);
    final episodes = (release['episodes'] as List).cast<Map>();
    expect([for (final e in episodes) e['episodeId']],
        [episodeId, 'episode-local-2']);

    final first = episodes[0];
    expect(first['number'], '1');
    expect(first['localOnly'], false);
    final file = (first['files'] as List).single as Map;
    expect(file['fileId'], fileId);
    expect(file['relation'], 'exact');
    final location = (file['locations'] as List).single as Map;
    expect(location['deviceId'], 'fixture-device');
    expect(location['exists'], true);
    final source = (first['sources'] as List).single as Map;
    expect(source['ref'], mediaEpisodeRef(1));
    expect(source['relation'], 'exact');
    expect((source['snapshot'] as Map)['saved'], true);
    final error = source['lastFetchError'] as Map;
    expect(error['via'], 'media.metadata.refresh');
    expect(error['state'], 'failed');
    expect((error['error'] as Map)['code'], 'unavailable');
    expect(error['snapshotSavedAfter'], false);

    final local = episodes[1];
    expect(local['localOnly'], true);
    expect(local['sources'], isEmpty);
    final localFile = (local['files'] as List).single as Map;
    expect(localFile['relation'], 'local_catalog');
    expect(((localFile['locations'] as List).single as Map)['exists'], false,
        reason: jsonEncode(localFile));
  });

  test('an ingest fetch failure is the source\'s last fetch error', () async {
    f.tmdb.handlers['/3/tv/9001/season/1/episode/1'] = (_) => throw ProviderRetry(
        'tmdb',
        DateTime.now().toUtc().add(const Duration(seconds: 30)),
        'Network unavailable.');
    final input = {
      'requestId': 'again',
      'reason': '再取一次第一集资料',
      'entries': [
        {
          'fileId': fileId,
          'workId': workId,
          'episodeId': episodeId,
          'sources': [mediaEpisodeRef(1)]
        }
      ],
    };
    final preview = await f.call('media.library.ingest_episodes', input);
    await f.call('media.library.ingest_episodes',
        {...input, 'expectedPlan': preview['expectedPlan']});
    final view = await f.call('media.library.episodes', {'workId': workId});
    final source = ((((view['releases'] as List).single as Map)['episodes']
                as List)
            .single as Map)['sources'] as List;
    final error = (source.single as Map)['lastFetchError'] as Map;
    expect(error['via'], 'media.library.ingest_episodes');
    expect(error['requestId'], 'again');
    expect(error['state'], 'failed');
    expect((error['error'] as Map)['retryable'], true);
  });

  test('a merged mesh-work ID reads this device\'s work and lists the owners',
      () async {
    f.service.mergedWorkIds = (id) async => id == 'mesh-work:here'
        ? [workId]
        : throw const Failure(FailureCode.invalidInput, 'not on this device');
    f.service.mergedTargets = (ids) async => {
          'entries': [
            {
              'workId': ids.single,
              'targets': [
                if (ids.single == 'mesh-work:here')
                  {
                    'deviceId': 'fixture-device',
                    'workId': workId,
                    'local': true,
                    'online': true,
                    'reason': null,
                    'episodes': [{}]
                  },
                {
                  'deviceId': 'other-device',
                  'workId': 'work-on-other',
                  'local': false,
                  'online': false,
                  'reason': 'source_device_offline',
                  'episodes': [{}, {}]
                },
              ]
            }
          ]
        };
    final here =
        await f.call('media.library.episodes', {'workId': 'mesh-work:here'});
    expect(here['workId'], workId);
    expect(here['requestedWorkId'], 'mesh-work:here');
    expect(here['onThisDevice'], true);
    expect(((here['releases'] as List).single as Map)['releaseId'], releaseId);
    expect([for (final d in (here['devices'] as List).cast<Map>()) d['deviceId']],
        ['fixture-device', 'other-device']);
    final elsewhere =
        await f.call('media.library.episodes', {'workId': 'mesh-work:there'});
    expect(elsewhere['onThisDevice'], false);
    expect(elsewhere['releases'], isEmpty);
    expect(((elsewhere['devices'] as List).single as Map)['workId'],
        'work-on-other');
  });

  test('readable: a missing file gives way to another file of the episode with its own range',
      () async {
    final db = f.identities.database;
    final cut = await f.file('ep1-cut.mkv');
    // ep1.mkv carries the episode as a range; the other file is the episode.
    await db.update('media_file_episodes', {'start_ms': 60000, 'end_ms': 1500000},
        where: 'file_id=? AND episode_id=?', whereArgs: [fileId, episodeId]);
    await db.insert('media_file_episodes', {
      'file_id': cut,
      'episode_id': episodeId,
      'relation': 'exact',
      'ordinal': 0,
      'start_ms': null,
      'end_ms': null,
    });
    final missing = (await f.identities.locations(fileId)).single['locator'] as String;
    final present = (await f.identities.locations(cut)).single['locator'] as String;
    await File(missing).delete();
    final result = await readableOnDisk(
        db, 'fixture-device', () async => episodeId, 'mesh-episode:ep1', {
      'episodeId': 'mesh-episode:ep1',
      'path': missing,
      'fileId': fileId,
      'startMs': 60000,
      'endMs': 1500000,
      'sample': 'sample-of-the-missing-file',
      'facts': {'video': 'the missing file\'s streams'},
      'local': true,
    });
    expect(result['path'], present);
    expect(result['fileId'], cut);
    expect(result['startMs'], 0);
    expect(result['endMs'], isNull);
    expect(result.containsKey('facts'), false);
    expect(result.containsKey('sample'), false);
    expect(result['skippedMissing'], [
      {'path': missing, 'fileId': fileId}
    ]);
  });
}
