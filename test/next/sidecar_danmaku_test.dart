import 'dart:io';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/next/danmaku/sidecar.dart';
import 'package:nipaplay/next/danmaku/sidecar_index.dart';
import 'package:nipaplay/next/ui_data/heat.dart';
import 'package:nipaplay/utils/local_danmaku_match.dart';
import 'danmaku_test_support.dart';
import 'package:path/path.dart' as ppath;

void main() {
  late DanmakuFixture f;
  setUp(() async {
    f = DanmakuFixture();
    await f.open();
  });
  tearDown(() => f.close());

  test(
      'sidecar references refresh without copied content and retain controls when missing',
      () async {
    final path = ppath.join(f.root.path, 'episode.mkv');
    final id = await f.file(path: path);
    final xml = File(ppath.join(f.root.path, 'episode.xml'));
    Future<void> write(String text, int seconds) => xml
        .writeAsString(
            '<i><chatserver>youku</chatserver><chatid>opaque-youku-id</chatid>'
            '<d p="$seconds,1,25,16777215,1,0,sender,123">$text</d></i>')
        .then((_) {});
    await write('SIDE-CAR-TEXT-ONE', 1);
    final indexer = SidecarIndexer(f.service.store, () async {});
    expect(await indexer.inspect(id, path), isTrue);
    var b = (await f.service.store.bindings(id)).single;
    final key = b['cache_key'] as String;
    expect((b['local_file'] as Map)['platform'], 'youku');
    expect((b['local_file'] as Map)['platformVideoId'], 'opaque-youku-id');
    expect((b['local_file'] as Map)['count'], 1);
    expect(await f.service.store.db.query('danmaku_cache_chunks'), isEmpty);
    expect(jsonEncode(await f.service.store.db.query('danmaku_bindings')),
        isNot(contains('SIDE-CAR-TEXT')));
    expect(
        (await f.service.store.entries(key)).single.text, 'SIDE-CAR-TEXT-ONE');
    await f.service.refreshCurrent();
    final installs = f.player.installCount;
    await f.service.refreshCurrent();
    expect(f.player.installCount, installs);
    expect(f.player.managedTracks, {b['id']});
    final revision = b['revision'];
    await indexer.inspect(id, path);
    expect((await f.service.store.bindings(id)).single['revision'], revision);
    await f.call('danmaku.offset',
        {'bindingId': b['id'], 'revision': revision, 'offsetMs': 2000});
    await write('SIDE-CAR-TEXT-TWO-LONGER', 2);
    await indexer.inspect(id, path);
    b = (await f.service.store.bindings(id)).single;
    expect(b['id'], key.substring(8));
    expect(b['offset_ms'], 2000);
    expect((await f.service.store.entries(key)).single.text,
        'SIDE-CAR-TEXT-TWO-LONGER');
    await xml.delete();
    expect(await indexer.inspect(id, path), isFalse);
    b = (await f.service.store.bindings(id)).single;
    expect((b['local_file'] as Map)['available'], false);
    expect((b['local_file'] as Map)['readAt'], isNotNull);
    expect(b['cache_key'], isNull);
    await f.service.refreshCurrent();
    expect(f.player.managedTracks, isEmpty);
    await write('RETURNED', 3);
    await indexer.inspect(id, path);
    expect((await f.service.store.bindings(id)).single['id'], b['id']);
    expect((await f.service.store.bindings(id)).single['offset_ms'], 2000);
  });

  test(
      'explicit import of a discovered path replaces the pointer pool without a duplicate',
      () async {
    final path = ppath.join(f.root.path, 'episode.mkv');
    final id = await f.file(path: path);
    final xml = File(ppath.join(f.root.path, 'episode.xml'));
    await xml.writeAsString('<i><d p="1,1,25,16777215,1,0,s,1">before</d></i>');
    final indexer = SidecarIndexer(f.service.store, () async {});
    await indexer.inspect(id, path);
    final initial = (await f.service.store.bindings(id)).single;
    final result = await f.call('danmaku.import', {
      'entityId': id,
      'filePath': xml.path,
      'platform': 'local',
      'platformVideoId': xml.path
    });
    expect(result['bindingId'], initial['id']);
    await indexer.inspect(id, path);
    final binding = (await f.service.store.bindings(id)).single;
    expect(binding['local_file'], isNull);
    expect(
        (await f.service.store.entries(binding['cache_key'] as String))
            .single
            .text,
        'before');
    expect(await f.service.store.bindings(id), hasLength(1));
  });

  test('shared Classic ranking and parse fallback stay identical', () async {
    final path = ppath.join(f.root.path, 'episode.mkv');
    final id = await f.file(path: path);
    await File(ppath.join(f.root.path, 'episode.xml')).writeAsString('invalid');
    await File(ppath.join(f.root.path, 'episode.json')).writeAsString(
        '[{"time":1,"content":"valid","type":"scroll","color":16777215}]');
    await File(ppath.join(f.root.path, 'episode-comment.xml'))
        .writeAsString('invalid-too');
    final candidates = await localDanmakuCandidates(path);
    expect(candidates.map((p) => ppath.basename(p)),
        ['episode-comment.xml', 'episode.xml', 'episode.json']);
    final indexer = SidecarIndexer(f.service.store, () async {});
    await indexer.inspect(id, path);
    expect(
        ((await f.service.store.bindings(id)).single['local_file']
            as Map)['path'],
        ppath.join(f.root.path, 'episode.json'));
  });

  test(
      'episode heat uses saved timing facts after source removal without inventing text',
      () async {
    final path = ppath.join(f.root.path, 'episode.mkv');
    final id = await f.file(path: path);
    final xml = File(ppath.join(f.root.path, 'episode.xml'));
    await xml.writeAsString('<i><d p="1,1,25,16777215,1,0,s,1">text</d></i>');
    final indexer = SidecarIndexer(f.service.store, () async {});
    await indexer.inspect(id, path);
    // The entity itself also supports the same track projection as linked episodes.
    await xml.delete();
    expect(await EpisodeHeat(f.service.store).load(id, 60000), isNotNull);
    await indexer.inspect(id, path);
    expect(await EpisodeHeat(f.service.store).load(id, 60000), isNull);
  });

  for (final bulk in [false, true]) {
    test('fallback keeps controls and records one change (bulk=$bulk)',
        () async {
      final path = ppath.join(f.root.path, 'ep01.mkv');
      final id = await f.file(path: path);
      final store = f.service.store;
      final xml = File(ppath.join(f.root.path, 'ep01.xml'));
      final json = File(ppath.join(f.root.path, 'ep01.json'));
      var notified = 0;
      final indexer = SidecarIndexer(store, () async => notified++);
      addTearDown(indexer.close);
      Future<int> scan() async {
        if (bulk) {
          final summary = await reconcileSidecarIndex(
            store: store,
            db: store.db,
            locations: [
              {'file_id': id, 'locator': path}
            ],
          );
          expect(summary['failed'], 0);
          return summary['changed'] as int;
        }
        final before = notified;
        await indexer.inspect(id, path);
        return notified - before;
      }

      await xml.writeAsString('<i><d p="1,1,25,255,0,0,s,1">优先</d></i>');
      expect(await scan(), 1);
      final old = (await store.bindings(id)).single;
      await f.call('danmaku.offset', {
        'bindingId': old['id'],
        'revision': old['revision'],
        'offsetMs': 700
      });
      await xml.writeAsString('damaged');
      await json.writeAsString('[{"time":2.125,"content":"可用"}]');
      expect(await scan(), 1);
      final fallback = (await store.bindings(id)).single;
      expect((fallback['local_file'] as Map)['path'], json.path);
      expect(fallback['id'], old['id']);
      expect(fallback['revision'], (old['revision'] as int) + 2);
      expect(fallback['offset_ms'], 700);
      expect((await store.entries(fallback['cache_key'] as String)).single.text,
          '可用');
      expect(await scan(), 0);
      await json.writeAsString('broken');
      expect(await scan(), 1);
      final unavailable = (await store.bindings(id)).single;
      expect(unavailable['revision'], (fallback['revision'] as int) + 1);
      expect(unavailable['cache_key'], isNull);
      expect((unavailable['local_file'] as Map)['available'], isFalse);
      expect(await scan(), 0);
      expect((await store.bindings(id)).single['revision'],
          unavailable['revision']);
    });
  }

  test(
      'a catalogue pass retires old cross-episode pointers without erasing files',
      () async {
    final store = f.service.store;
    final locations = <Map<String, Object?>>[];
    for (final number in [1, 10, 11]) {
      final path = ppath.join(f.root.path, 'EP$number.mkv');
      await File(path).create();
      final id = await f.file(path: path, size: number);
      locations.add({'file_id': id, 'locator': path});
    }
    final xml = await File(ppath.join(f.root.path, 'EP10.xml'))
        .writeAsString('<i><d p="1,1,25,255,0,0,s,1">十</d></i>');
    final old = await readSidecarFacts(xml.path);
    final first = locations.first['file_id'] as String;
    await store.recordSidecar(first, old);
    final result = await reconcileSidecarIndex(
        store: store, db: store.db, locations: locations);
    expect(result['changed'], 2);
    expect(result['failed'], 0);
    expect((await store.bindings(first)).single['cache_key'], isNull);
    final correct =
        (await store.bindings(locations[1]['file_id'] as String)).single;
    expect(
        (await store.entries(correct['cache_key'] as String)).single.text, '十');
    expect(await store.bindings(locations[2]['file_id'] as String), isEmpty);
    expect(await xml.exists(), isTrue);
    final repeated = await reconcileSidecarIndex(
        store: store, db: store.db, locations: locations);
    expect(repeated['changed'], 0);
  });
}
