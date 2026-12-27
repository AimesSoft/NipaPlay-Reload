import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipa_harness/nipa_harness.dart';
import 'package:nipaplay/next/danmaku/store.dart';
import 'package:nipaplay/next/media/identity_store.dart';
import 'package:nipaplay/next/media/library_reads.dart';
import 'package:nipaplay/next/next_database.dart';
import 'package:nipaplay/next/subtitles/episode_subtitles.dart';
import 'package:nipaplay/next/ui_data/heat.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/big_profile.dart';
import 'support/platform.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late BigProfile profile;
  late Database db;
  late IdentityStore store;

  setUp(() async {
    sqfliteFfiInit();
    final root = await Directory.systemTemp.createTemp('catalogue-reads-');
    addTearDown(() => deleteTestDirectory(root));
    profile = await buildBigProfile(root,
        spec: const BigProfileSpec(
            works: 2,
            episodesPerWork: 4,
            danmakuEpisodes: 2,
            danmakuPerEpisode: 8,
            jobs: 0,
            followups: 0,
            hookEvents: 0,
            calendarAnime: 0,
            journalBytes: 0,
            chatEventBytes: 0));
    db = await openNextDatabase(root, factory: databaseFactoryFfi);
    addTearDown(db.close);
    store = IdentityStore(db, profile.deviceId);
  });

  Future<LibraryReads> catalogue() async {
    final reads = LibraryReads(store);
    await reads.prepareCatalogue(await db.query('media_entities',
        where: "kind<>'file'", orderBy: 'rowid'));
    return reads;
  }

  test('a catalogue and a detail read agree on priority and edit provenance',
      () async {
    final work = profile.workIds.first;
    const release = 'release-perf-0';
    final episode = profile.episodeIds.first;
    await db.insert('media_presentation', {
      'id': 'global',
      'payload': jsonEncode({
        'sources': {
          'title': ['dandanplay', 'tmdb']
        }
      }),
      'updated_at': DateTime.utc(2026).toIso8601String(),
      'origin': 'gui',
      'invocation_id': 'global'
    });
    // The same provider snapshot belongs to both the work and its release.
    // Include a later Classic observation and tied edits on the two members.
    await db.insert('media_snapshots', {
      'id': 'classic',
      'object_id': 'object-perf-ddp-anime-0',
      'language': 'zh-CN',
      'fetched_at': '2099-01-01T00:00:00Z',
      'fields': jsonEncode({
        'source': 'classic_match',
        'metadata': {'title': '经典匹配'}
      })
    });
    for (final id in [release, work]) {
      await db.insert('media_overrides', {
        'entity_id': id,
        'field': 'studio',
        'value': jsonEncode('edit-$id'),
        'changed_at': '2026-01-01T00:00:00Z',
        'invocation_id': 'edit-$id'
      });
    }
    final reads = await catalogue();
    for (final id in [...profile.workIds, ...profile.episodeIds]) {
      expect(await reads.metadata(id), await store.mergedMetadata(id),
          reason: id);
    }
    final fields = (await reads.metadata(work))['fields'] as Map;
    expect(fields['studio'], 'edit-$work');
    expect(reads.episodesOf(work)!.map((r) => r['id']),
        profile.episodeIds.take(4));
    expect(reads.isFilm(work, const {'film': true}), isFalse);
    expect(reads.artworkIdentities(episode)!.first['provider'], 'tmdb');
    final original = await reads.metadata(episode);
    await store.overrideField(
        episode, 'title', '新标题', Invocation(origin: 'gui'));
    expect(await reads.metadata(episode), same(original));
    final next = await catalogue();
    expect(await next.metadata(episode), await store.mergedMetadata(episode));
    expect(
        (await next.metadata(episode))['fields'], containsPair('title', '新标题'));
  });

  test('tracks match individual reads for ranged, stale and aliased files',
      () async {
    final first = profile.fileIds[0], alias = profile.fileIds[2];
    final episode = profile.episodeIds.first;
    await db.insert('media_file_episodes', {
      'file_id': first,
      'episode_id': profile.episodeIds[1],
      'relation': 'exact',
      'ordinal': 1,
      'start_ms': 4000,
      'end_ms': 9000,
    });
    await db.insert('media_file_aliases',
        {'old_id': alias, 'file_id': first, 'archived': '{}'});
    final binding = (await db.query('danmaku_bindings',
            where: 'entity_id=?', whereArgs: [first]))
        .single;
    await db.insert('danmaku_bindings',
        {...binding, 'id': 'episode-binding', 'entity_id': episode});
    await db.update('danmaku_bindings', {'entity_revision': 42},
        where: 'entity_id=?', whereArgs: [profile.fileIds[1]]);
    final heat = EpisodeHeat(DanmakuStore(store));
    final reads = await catalogue();
    for (final id in profile.episodeIds) {
      expect(await heat.tracks(id, reads: reads), await heat.tracks(id),
          reason: id);
    }
    final direct = await heat.tracks(episode, reads: reads);
    expect(direct.single['id'], 'episode-binding');
    final timed = await heat.tracks(profile.episodeIds[1], reads: reads);
    expect(timed.single['start'], 4000);
    expect(timed.single['end'], 9000);
    expect(
        (await heat.tracks(profile.episodeIds[2], reads: reads)).single['id'],
        binding['id']);
  });

  test('bulk subtitles preserve selection, pending files and canonical IDs',
      () async {
    final first = profile.fileIds[0], alias = profile.fileIds[2];
    await db.insert('media_file_aliases',
        {'old_id': alias, 'file_id': first, 'archived': '{}'});
    await db.insert('file_subtitles', {
      'file_id': first,
      'facts': jsonEncode({
        'fileId': first,
        'revision': 2,
        'tracks': [
          {'id': 'en', 'language': 'en'},
          {'id': 'zh', 'language': 'zh-Hans'}
        ],
        'selection': {'trackId': 'zh', 'basis': 'explicit'}
      })
    });
    final all = await readCatalogueSubtitles(db);
    for (final id in profile.episodeIds) {
      final individual = await readEpisodeSubtitles(db, id);
      expect(all[id]!.files, individual.files);
      expect(all[id]!.tracks, individual.tracks);
    }
    expect(
        all[profile.episodeIds[1]]!.files.single['embeddedStatus'], 'pending');
    final tracks = all[profile.episodeIds[2]]!.tracks;
    expect(tracks.last['fileId'], alias);
    expect(tracks.last['selected'], isTrue);
    expect(tracks.first['selected'], isFalse);
  });
}
