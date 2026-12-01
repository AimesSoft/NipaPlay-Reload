import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipa_harness/nipa_harness.dart';
import 'package:nipaplay/next/media/identity_store.dart';
import 'package:nipaplay/next/media/source_catalog_cleanup.dart';
import 'package:nipaplay/next/media_sources/metadata.dart';

import 'media_test_support.dart';

const _source = 'smb:nas';

/// The browse placeholder IDs of one SMB/WebDAV file item.
({String work, String release, String episode}) _placeholder(String item) => (
      work: sourceCatalogId('work', _source, item),
      release: sourceCatalogId('release', _source, '$item/default'),
      episode: sourceCatalogId('episode', _source, item),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late MediaFixture f;
  setUp(() async {
    f = MediaFixture();
    await f.open();
  });
  tearDown(() => f.close());

  Future<void> browse(String fileId, String item) =>
      f.identities.observeSourceCatalog(sourceCatalogRecords(_source, {
        'id': item,
        'kind': 'File',
        'name': '$item.mkv',
        'fileId': fileId,
      }));

  Future<List<Map<String, Object?>>> links(String fileId) => f.jobs.database
      .query('media_file_episodes', where: 'file_id=?', whereArgs: [fileId]);

  Future<Map<String, Object?>> attributes(String id) async =>
      (await f.identities.entity(id))['attributes'] as Map<String, Object?>;

  Future<void> bind(String fileId, String requestId, {int episode = 1}) =>
      f.call('media.identity.bind_batch', {
        'requestId': requestId,
        'entries': [
          tmdbBinding(fileId, episodes: [episode])
        ],
      });

  Future<List<Map<String, Object?>>> undoReceipts() => f.jobs.database.query(
      'media_binding_operations',
      where: "id LIKE 'media.entities.remove_batch-%'");

  test(
      'binding a browsed file drops its source_catalog link and tombstones the placeholder; restore undoes it',
      () async {
    final file = await f.file('E01.mkv');
    await browse(file, 'E01');
    final ids = _placeholder('E01');
    expect((await links(file)).single['relation'], 'source_catalog');
    expect((await links(file)).single['episode_id'], ids.episode);

    await bind(file, 'bind-placeholder');

    final after = await links(file);
    expect(after.where((l) => l['relation'] == 'source_catalog'), isEmpty);
    expect(after.single['relation'], 'exact');
    for (final id in [ids.episode, ids.release, ids.work]) {
      final attrs = await attributes(id);
      expect(attrs['removed'], true, reason: id);
      expect(attrs['removedReason'], sourceCatalogSupersededReason);
      // Nothing is deleted: the entity, its source binding and snapshot stay.
      expect(attrs['sourceCatalog'], isNotNull);
    }
    final receipts = await undoReceipts();
    expect(receipts, hasLength(1));
    final receipt = decodeMediaJson(receipts.single['result']);
    expect(receipt['undoId'], receipts.single['id']);

    // The undoId is discoverable in the change history.
    final change = await f.jobs.database.query('body_changes',
        where: 'type=? AND subject_id=?',
        whereArgs: [sourceCatalogSupersededChange, receipt['undoId']]);
    expect(decodeMediaJson(change.single['facts'])['entityIds'],
        containsAll([ids.episode, ids.release, ids.work]));

    await f.call('media.entities.restore', {'undoId': receipt['undoId']});
    for (final id in [ids.episode, ids.release, ids.work]) {
      expect((await attributes(id))['removed'], isNot(true), reason: id);
    }
    // The file keeps its explicit episode and gets its placeholder link back.
    Future<Set<Object?>> relations() async =>
        {for (final link in await links(file)) link['relation']};
    expect(await relations(), {'exact', 'source_catalog'});
    expect(
        (await links(file)).singleWhere(
            (l) => l['relation'] == 'source_catalog')['episode_id'],
        ids.episode);

    // The restore sticks: a later browse or startup sweep does not hide it.
    await browse(file, 'E01');
    await sweepSupersededSourceCatalog(f.jobs.database);
    expect(await relations(), {'exact', 'source_catalog'});
    for (final id in [ids.episode, ids.release, ids.work]) {
      expect((await attributes(id))['removed'], isNot(true), reason: id);
    }
    expect(await undoReceipts(), hasLength(1));
  });

  test('a placeholder with an override or saved progress is kept', () async {
    final edited = await f.file('E01.mkv');
    final watched = await f.file('E02.mkv');
    await browse(edited, 'E01');
    await browse(watched, 'E02');
    final e1 = _placeholder('E01'), e2 = _placeholder('E02');
    await f.identities
        .overrideField(e1.work, 'title', '我的标题', Invocation(origin: 'gui'));
    // As the Mesh projection writes it: base64url with the padding stripped.
    final ref = 'mesh-ref:${base64Url.encode(utf8.encode(jsonEncode([
          'fixture-device',
          e2.episode
        ]))).replaceAll('=', '')}';
    await f.jobs.database.insert('ui_cache', {
      'id': 'mesh:progress',
      'fingerprint': 'fixture',
      'payload': jsonEncode({
        ref: {
          'progress': 0.5,
          'at': '2026-01-01T00:00:00Z',
          'writer': 'fixture-device'
        }
      })
    });

    await bind(edited, 'bind-edited');
    await bind(watched, 'bind-watched', episode: 2);

    // Links are always dropped; only what nothing holds is hidden.
    for (final file in [edited, watched]) {
      expect((await links(file)).where((l) => l['relation'] == 'source_catalog'),
          isEmpty);
    }
    expect((await attributes(e1.episode))['removed'], true);
    expect((await attributes(e1.work))['removed'], isNot(true));
    expect((await attributes(e2.episode))['removed'], isNot(true));
    expect((await attributes(e2.release))['removed'], isNot(true));
    expect((await attributes(e2.work))['removed'], isNot(true));
  });

  test('browsing again after binding neither re-links nor resurrects',
      () async {
    final file = await f.file('E01.mkv');
    await browse(file, 'E01');
    await bind(file, 'bind-then-browse');
    final ids = _placeholder('E01');
    final receipts = (await undoReceipts()).length;

    await browse(file, 'E01');
    expect((await links(file)).single['relation'], 'exact');
    expect((await attributes(ids.work))['removed'], true);
    expect((await undoReceipts()).length, receipts);

    // A new source item for the same, already-bound file never shows either.
    await browse(file, 'renamed');
    final renamed = _placeholder('renamed');
    expect((await links(file)).single['relation'], 'exact');
    for (final id in [renamed.episode, renamed.release, renamed.work]) {
      expect((await attributes(id))['removed'], true, reason: id);
    }

    // Once the file has no other home again, a browse brings it back.
    await f.jobs.database
        .delete('media_file_episodes', where: 'file_id=?', whereArgs: [file]);
    await browse(file, 'E01');
    expect((await links(file)).single['relation'], 'source_catalog');
    for (final id in [ids.episode, ids.release, ids.work]) {
      expect((await attributes(id))['removed'], isNot(true), reason: id);
    }
  });

  /// A file an earlier build bound explicitly while leaving its `E01`
  /// placeholder link behind (the bind path did not clean up yet).
  Future<String> boundEarlier() async {
    final file = await f.file('E01.mkv');
    final carrier = await f.file('carrier.mkv');
    await browse(carrier, 'E01');
    await bind(file, 'bind-earlier');
    await f.jobs.database.update('media_file_episodes', {'file_id': file},
        where: "file_id=? AND relation='source_catalog'",
        whereArgs: [carrier]);
    return file;
  }

  Future<Set<Object?>> relations(String fileId) async =>
      {for (final link in await links(fileId)) link['relation']};

  test('startup sweep cleans files bound by earlier builds, once', () async {
    final db = f.jobs.database;
    final file = await boundEarlier();
    final untouched = await f.file('E02.mkv');
    await browse(untouched, 'E02');
    expect(await relations(file), {'exact', 'source_catalog'});

    final undoId = await sweepSupersededSourceCatalog(db);

    expect((await links(file)).single['relation'], 'exact');
    final ids = _placeholder('E01');
    for (final id in [ids.episode, ids.release, ids.work]) {
      expect((await attributes(id))['removed'], true, reason: id);
    }
    // A file known only through its source keeps its placeholder.
    expect((await links(untouched)).single['relation'], 'source_catalog');
    expect((await attributes(_placeholder('E02').work))['removed'], isNot(true));
    expect((await undoReceipts()).single['id'], undoId);

    expect(await sweepSupersededSourceCatalog(db), isNull);
    expect(await undoReceipts(), hasLength(1));

    // The receipt carries the dropped link: restore puts it back.
    await f.call('media.entities.restore', {'undoId': undoId});
    expect(await relations(file), {'exact', 'source_catalog'});
    expect(await sweepSupersededSourceCatalog(db), isNull);
  });

  test('an automatic Classic match does not supersede the placeholder',
      () async {
    final db = f.jobs.database;
    final file = await boundEarlier();
    // The file's identity is a Classic guess, not an explicit binding.
    await db.update('media_bindings', {'source': 'classic_match'},
        where: 'entity_id=?', whereArgs: [file]);

    expect(await sweepSupersededSourceCatalog(db), isNull);
    await browse(file, 'E01');

    final ids = _placeholder('E01');
    expect(await relations(file), {'exact', 'source_catalog'});
    for (final id in [ids.episode, ids.release, ids.work]) {
      expect((await attributes(id))['removed'], isNot(true), reason: id);
    }
    expect(await undoReceipts(), isEmpty);
  });

  test('unreadable attributes neither break the sweep nor get hidden',
      () async {
    final db = f.jobs.database;
    final file = await boundEarlier();
    final ids = _placeholder('E01');
    await db.update('media_entities', {'attributes': '{not json'},
        where: 'id=?', whereArgs: [ids.release]);

    await sweepSupersededSourceCatalog(db);

    // The readable episode goes; the unreadable release (and so its work)
    // is left as it is.
    expect((await links(file)).single['relation'], 'exact');
    expect((await attributes(ids.episode))['removed'], true);
    expect(
        (await db.query('media_entities',
                where: 'id=?', whereArgs: [ids.release]))
            .single['attributes'],
        '{not json');
    expect((await attributes(ids.work))['removed'], isNot(true));
  });

  test('a failing sweep does not keep the database from opening', () async {
    final file = await boundEarlier();
    await f.jobs.database.execute(
        'CREATE TRIGGER fixture_no_tombstone BEFORE UPDATE ON media_entities '
        "WHEN NEW.attributes LIKE '%$sourceCatalogSupersededReason%' "
        "BEGIN SELECT RAISE(ABORT, 'fixture'); END");

    await f.reopen();

    // The sweep rolled back; the database is open and usable.
    expect(await relations(file), {'exact', 'source_catalog'});
    await f.jobs.database.execute('DROP TRIGGER fixture_no_tombstone');
    await f.reopen();
    expect((await links(file)).single['relation'], 'exact');
  });

  test('a browse revives every hidden parent, not only the first', () async {
    final db = f.jobs.database;
    final file = await f.file('E01.mkv');
    await browse(file, 'E01');
    await bind(file, 'bind-revive');
    final ids = _placeholder('E01');
    // The episode is shown again while its release and work stay hidden.
    final episode = await attributes(ids.episode)
      ..remove('removed')
      ..remove('removedReason');
    await db.update('media_entities', {'attributes': jsonEncode(episode)},
        where: 'id=?', whereArgs: [ids.episode]);
    // Unbound: the file has no other home again.
    await db.delete('media_file_episodes',
        where: 'file_id=?', whereArgs: [file]);

    await browse(file, 'E01');

    expect((await links(file)).single['relation'], 'source_catalog');
    for (final id in [ids.episode, ids.release, ids.work]) {
      expect((await attributes(id))['removed'], isNot(true), reason: id);
    }
  });

  test('a browse does not revive a parent hidden for another reason',
      () async {
    final db = f.jobs.database;
    final file = await f.file('E01.mkv');
    await browse(file, 'E01');
    await bind(file, 'bind-other-reason');
    final ids = _placeholder('E01');
    final work = await attributes(ids.work)
      ..remove('removedReason');
    await db.update('media_entities', {'attributes': jsonEncode(work)},
        where: 'id=?', whereArgs: [ids.work]);
    await db.delete('media_file_episodes',
        where: 'file_id=?', whereArgs: [file]);

    await browse(file, 'E01');

    expect((await attributes(ids.episode))['removed'], isNot(true));
    expect((await attributes(ids.release))['removed'], isNot(true));
    expect((await attributes(ids.work))['removed'], true);
  });

  test('a placeholder work on a home shelf is kept', () async {
    final file = await f.file('E01.mkv');
    await browse(file, 'E01');
    final ids = _placeholder('E01');
    await f.jobs.database.insert('ui_shelves', {
      'id': 'fixture-shelf',
      'payload': jsonEncode({
        'title': '推荐',
        'placement': 'shelf',
        'items': [
          {'workId': ids.work}
        ]
      }),
      'updated_at': '2026-01-01T00:00:00Z'
    });

    await bind(file, 'bind-shelved');

    expect((await attributes(ids.episode))['removed'], true);
    expect((await attributes(ids.release))['removed'], true);
    expect((await attributes(ids.work))['removed'], isNot(true));
  });
}
