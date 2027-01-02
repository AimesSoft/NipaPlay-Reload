import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as image;
import 'package:nipa_harness/nipa_harness.dart';
import 'package:nipaplay/next/danmaku/service.dart';
import 'package:nipaplay/next/danmaku/store.dart';
import 'package:nipaplay/next/headless/ports.dart';
import 'package:nipaplay/next/media/identity_store.dart';
import 'package:nipaplay/next/media/media_service.dart';
import 'package:nipaplay/next/mesh/library.dart' show indexedLocalOpen;
import 'package:nipaplay/next/mesh/library_codec.dart';
import 'package:nipaplay/next/mesh/library_projection.dart';
import 'package:nipaplay/next/mesh/library_worker.dart';
import 'package:nipaplay/next/settings/registry.dart';
import 'package:nipaplay/next/state/query.dart';
import 'package:nipaplay/next/state/views.dart';
import 'package:nipaplay/next/tasks/sqlite_job_store.dart';
import 'package:nipaplay/next/ui_data/ui_data.dart';
import 'package:nipaplay/next/ui_data/service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../security/memory_vault.dart';
import 'package:path/path.dart' as ppath;
import 'support/platform.dart';

Future<JsonMap> _probeInWorker(String path) async => {
      'subtitles': [
        {
          'index': 0,
          'streamIndex': 2,
          'language': 'jpn',
          'title': Isolate.current.debugName == 'next-library'
              ? 'worker-probe'
              : 'main-probe',
          'format': 'ass'
        }
      ]
    };

UiWork _packedWork(PackedWorks packed) {
  return transferredWorkValue(
      (jsonDecode(packed.recordAt(0)) as Map).cast<String, Object?>());
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late SqliteJobStore jobs;
  late UiDataService ui;
  late LibraryWorker worker;
  late List<Uri> artworkRequests;
  setUp(() async {
    sqfliteFfiInit();
    root = await Directory.systemTemp.createTemp('library-worker-');
    jobs = await SqliteJobStore.open(root, factory: databaseFactoryFfi);
    final media = MediaService(
        store: IdentityStore(jobs.database, 'owner'),
        providers: const [],
        classic: NoClassic(),
        authorizedRoots: () => [root.path]);
    final sources = StateSources()..history = () => [];
    final state = StateCapability(publicStateViews(
        media: media,
        settings: SettingsRegistry(jobs.database, const []),
        danmaku: DanmakuService(
            store: DanmakuStore(media.store),
            sources: const [],
            player: NoPlayer()),
        mesh: NoMesh(),
        sources: sources));
    artworkRequests = [];
    ui = UiDataService(media, TaskEngine(store: jobs, ownerDeviceId: 'owner'),
        state, sources, root, MemoryVault(), artworkClient: MockClient((request) async {
      artworkRequests.add(request.url);
      return http.Response.bytes(
          image.encodePng(image.Image(width: 1, height: 1)), 200,
          headers: {'content-type': 'image/png'});
    }));
    worker = LibraryWorker(ui, subtitleProbe: _probeInWorker);
    state.queryWorker = worker.query;
    final db = jobs.database;
    await db.insert('media_entities', {
      'id': 'w',
      'kind': 'work',
      'attributes': jsonEncode({'title': '最初的名字', 'localOnly': true})
    });
    await db.insert('media_entities',
        {'id': 'r', 'kind': 'release', 'parent_id': 'w', 'attributes': '{}'});
    for (var i = 1; i <= 3; i++) {
      await db.insert('media_entities', {
        'id': 'e$i',
        'kind': 'episode',
        'parent_id': 'r',
        'attributes': jsonEncode({'title': '第 $i 集', 'number': '$i'})
      });
    }
  });
  tearDown(() async {
    await worker.close();
    await ui.close();
    await ui.sources.close();
    await jobs.database.close();
    await deleteTestDirectory(root);
  });
  test('worker artwork uses the host HTTP client for work and episode images',
      () async {
    const poster = 'https://artwork.invalid/work.png';
    const still = 'https://artwork.invalid/episode.png';
    await ui.media.store.overrideField(
        'w', 'imageUrl', poster, Invocation(origin: 'test'));
    await ui.media.store.overrideField(
        'e1', 'imageUrl', still, Invocation(origin: 'test'));

    await worker.build('host-artwork');
    final snapshot = await worker.compose({}, {}, null);
    expect(artworkRequests, containsAll([Uri.parse(poster), Uri.parse(still)]));
    final path = snapshot.works.values.single.artwork.poster;
    expect(path, isNotNull);
    expect(await File(path!).exists(), isTrue);
  });

  test('Mesh evidence retains typed metadata for work and episode facts', () async {
    await worker.build('metadata-facts');
    final snapshot = await worker.compose({}, {}, null);
    final work = snapshot.works.values.single;
    for (final id in [work.workId, ...snapshot.episodes[work.workId]!.map((e) => e.episodeId)]) {
      final evidence = await worker.call('evidence', id) as JsonMap;
      final metadata = evidence['metadata'] as JsonMap;
      expect(metadata['fields'], isA<JsonMap>());
      expect(metadata['provenance'], isA<JsonMap>());
      expect(metadata['sources'], isA<List>());
    }
  });
  test('byte catalogue publication survives progress changing between pages',
      () async {
    await worker.build('wire-snapshot');
    final first = await worker.call('snapshot', (
      <String, Object?>{'offset': 0, 'encoding': 'json-base64-v1'},
      1
    )) as JsonMap;
    final retained = await worker.call('snapshot', (
      <String, Object?>{
        'offset': 0,
        'encoding': 'json-base64-v1',
        'version': first['version']
      },
      2
    )) as JsonMap;
    expect(retained['version'], first['version']);
    expect(retained['data'], first['data']);
  });
  test('background build, SQL query, live host relations and progress persist',
      () async {
    await worker.build('one');
    final snapshot = await worker.compose({}, {}, null);
    expect(snapshot.works.values.single.title, '最初的名字');
    expect(snapshot.episodes.values.single, hasLength(3));
    final id = snapshot.aliases['e2']!;
    final update = await worker.call('progress', [
      {'episodeId': id, 'progress': 0.4, 'positionMs': 400, 'durationMs': 1000}
    ]) as LibraryProgress;
    expect(
        update.episodes.values.single
            .singleWhere((e) => e.episodeId == id)
            .progress,
        .4);
    expect((await jobs.database.query('ui_cache', where: "id='mesh:progress'")),
        hasLength(1));
    expect(update.works, hasLength(1));
    final observed =
        update.episodes.values.single.singleWhere((e) => e.episodeId == id);
    expect(observed.runtime, isNull);
    expect(observed.resumePosition, const Duration(milliseconds: 400));
    expect(observed.lastPlayedAt, isNotNull);
    final recent = (await worker.homePlan())
        .shelves
        .singleWhere((s) => s.kind == UiShelfKind.recentlyPlayed);
    expect(recent.items.single.episode?.episodeId, id);
    // SQL readers must run on the worker: replacing the UI reader with a
    // failure leaves this query usable.
    final original = ui.state.views['library.episodes']!;
    ui.state.views[original.name] = StateView(
        name: original.name,
        description: original.description,
        fields: original.fields,
        background: true,
        relations: original.relations,
        read: (_, __) => throw StateError('SQL ran on main'));
    final result = await ui.state.query({
      'view': 'library.episodes',
      'filter': {
        'number': {'eq': '2'}
      },
      'select': ['id', 'title']
    });
    expect(result['rows'], [
      {'id': 'e2', 'title': '第 2 集'}
    ]);
    ui.state.views['live'] = StateView(
        name: 'live',
        description: 'live supplier',
        fields: const ObjectSchema(
            {'id': StringSchema(), 'private': StringSchema(secret: true)}),
        read: (_, __) async => [],
        readAll: () async => const StateRows([
              {'id': 'pushed', 'private': 'never public'}
            ]));
    final live = await ui.state.query({'view': 'live'});
    expect(live['rows'], [
      {'id': 'pushed'}
    ]);
    await worker.build('two');
    final rebuilt = await worker.compose({}, {}, null);
    expect(
        rebuilt.episodes.values.single
            .singleWhere((e) => e.episodeId == id)
            .progress,
        .4);
    final restored =
        rebuilt.episodes.values.single.singleWhere((e) => e.episodeId == id);
    expect(restored.position, observed.position);
    expect(restored.lastPlayedAt, observed.lastPlayedAt);
  });
  test('saved remote hero survives worker restart and identity merging',
      () async {
    await worker.build('hero');
    JsonMap peer(List<String> keys) => {
          'name': '工作站',
          'records': [
            {
              'kind': 'work',
              'id': 'remote-work',
              'keys': keys,
              'added': 1,
              'attributes': <String, Object?>{},
              'metadata': {'fields': <String, Object?>{}},
              'value': workJson(
                  const UiWork(workId: 'remote-work', title: '穹庐下的魔女')),
            }
          ],
        };
    final snapshot = await worker.compose({
      'peer': peer([
        jsonEncode(['tmdb', 'tv', '', '999'])
      ])
    }, {
      'peer': false
    }, null);
    final remote =
        snapshot.works.values.singleWhere((w) => w.title == '穹庐下的魔女');
    expect(remote.next, isNull);
    await jobs.database.insert('ui_shelves', {
      'id': 'hero',
      'updated_at': DateTime.now().toUtc().toIso8601String(),
      'payload': jsonEncode({
        'placement': 'hero',
        'items': [
          {'workId': remote.workId}
        ],
        'note': '穹庐下的魔女',
      })
    });
    final home = await worker.homePlan();
    expect(home.hero?.work.workId, remote.workId);
    expect(home.hero?.pinned, true);
    // A new shared identity changes the public ID; the persisted selection
    // still resolves through its historical members, with no local files.
    final merged = await worker.compose({
      'peer': peer([
        jsonEncode(['bangumi', 'subject', '', '999']),
        jsonEncode(['tmdb', 'tv', '', '999'])
      ])
    }, {
      'peer': false
    }, null);
    final current = merged.works.values.singleWhere((w) => w.title == '穹庐下的魔女');
    expect(current.workId, isNot(remote.workId));
    expect((await worker.homePlan()).hero?.work.workId, current.workId);
  });
  test('the index says which local episode is behind next (#1125)', () async {
    final db = jobs.database;
    for (final n in [2, 3]) {
      final video = File(ppath.join(root.path, 'episode$n.mkv'));
      await video.writeAsString('video $n');
      await db.insert(
          'media_entities', {'id': 'f$n', 'kind': 'file', 'attributes': '{}'});
      await db.insert('media_locations', {
        'id': 'l$n',
        'file_id': 'f$n',
        'source': 'local',
        'owner_device_id': 'owner',
        'locator': video.path,
        'available': 1,
      });
      await db.insert('media_file_episodes', {
        'file_id': 'f$n',
        'episode_id': 'e$n',
        'relation': 'exact',
        'ordinal': 0,
      });
    }
    Future<Object?> indexed([String key = 'nextLocalEpisodeId']) async => jsonDecode(
        (await db.query('next_library_index')).single['facts']
            as String)[key];
    await worker.buildCurrent('owner');
    final snapshot = await worker.compose({}, {}, null);
    final next = snapshot.works.values.single.next!;
    expect(next.playable, isTrue);
    expect(snapshot.localTargets[next.episodeId], 'e2');
    expect(await indexed(), 'e2');
    expect(await indexed('nextLocalFileId'), 'f2');
    Future<Object?> lookup({String owner = 'owner', bool denied = false}) =>
        indexedLocalOpen(db, next.episodeId, owner,
            (path) async => denied ? '' : path, () => false);
    expect(await lookup(), isA<Map>().having((m) => m['fileId'], 'file', 'f2'));
    expect(await lookup(owner: 'other'), isNull);
    expect(await lookup(denied: true), isNull);
    for (final change in [
      "UPDATE media_locations SET available=0 WHERE id='l2'",
      "UPDATE media_locations SET source='remote' WHERE id='l2'",
      "UPDATE media_file_episodes SET start_ms=1 WHERE file_id='f2'",
      "UPDATE media_file_episodes SET end_ms=500 WHERE file_id='f2'",
      "DELETE FROM media_file_episodes WHERE file_id='f2'",
      "UPDATE media_locations SET locator='missing' WHERE id='l2'",
      "INSERT INTO media_locations(id,file_id,source,owner_device_id,locator,available) SELECT 'other',file_id,source,owner_device_id,locator||'x',1 FROM media_locations WHERE id='l2'",
    ]) {
      await db.execute('SAVEPOINT candidate');
      try {
        await db.execute(change);
        expect(await lookup(), isNull, reason: change);
      } finally {
        await db.execute('ROLLBACK TO candidate');
        await db.execute('RELEASE candidate');
      }
    }

    // Watching episode 2 to the end moves next to episode 3, and the index
    // says so without a rebuild.
    await worker.call('progress', [
      {'episodeId': next.episodeId, 'progress': 1.0}
    ]);
    expect(await indexed(), 'e3');
    expect(await indexed('nextLocalFileId'), 'f3');
  });

  test('an unreadable local file does not block the catalogue', () async {
    final db = jobs.database;
    for (var i = 1; i <= 2; i++) {
      final video = File(ppath.join(root.path, 'episode$i.mkv'));
      await video.writeAsString('video $i');
      await db.insert('media_entities',
          {'id': 'f$i', 'kind': 'file', 'attributes': '{}'});
      await db.insert('media_locations', {
        'id': 'l$i',
        'file_id': 'f$i',
        'source': 'local',
        'owner_device_id': 'owner',
        'locator': video.path,
        'available': 1,
      });
      await db.insert('media_file_episodes', {
        'file_id': 'f$i',
        'episode_id': 'e$i',
        'relation': 'exact',
        'ordinal': 0,
      });
    }
    final blocked = ppath.join(root.path, 'episode1.mkv');
    expect((await Process.run('chmod', ['000', blocked])).exitCode, 0);
    expect(await File(blocked).exists(), isTrue);
    await expectLater(File(blocked).open(), throwsA(isA<FileSystemException>()));

    await worker.buildCurrent('owner');
    final snapshot = await worker.compose({}, {}, null);
    final episodes = snapshot.episodes.values.single;
    expect(episodes.singleWhere((e) => e.number == 1).playable, isFalse);
    expect(episodes.singleWhere((e) => e.number == 2).playable, isTrue);
    expect((await db.query('media_locations')).map((r) => r['available']),
        everyElement(1));

    expect((await Process.run('chmod', ['600', blocked])).exitCode, 0);
    // Permissions changed without a catalogue epoch. Normal reads keep the
    // cached projection; explicit recovery must force a fresh filesystem read.
    expect((await worker.buildCurrent('owner')).builds, 0);
    await worker.call('rebuild', 'owner');
    final rebuilt = await worker.compose({}, {}, null);
    expect(
        rebuilt.episodes.values.single
            .singleWhere((e) => e.number == 1)
            .playable,
        isTrue);
  },
      skip: Platform.isWindows ||
          Process.runSync('id', ['-u']).stdout.trim() == '0');
  test('a work\'s files say what their streams are; an older scan asks to be read',
      () async {
    final db = jobs.database;
    for (final (i, probe) in [
      {
        'size': 1000,
        'technical': {
          'container': 'matroska,webm',
          'video': [
            {'codec': 'hevc', 'width': 1920, 'height': 1080}
          ],
          'audio': [
            {'codec': 'flac', 'channels': 2, 'language': 'jpn'}
          ],
        },
      },
      // Scanned before streams were kept.
      {'size': 900, 'durationMs': 1000},
    ].indexed) {
      final video = File(ppath.join(root.path, 'e${i + 1}.mkv'));
      await video.writeAsString('video $i');
      await db.insert('media_entities', {
        'id': 'f${i + 1}',
        'kind': 'file',
        'attributes': jsonEncode({'probe': probe})
      });
      await db.insert('media_locations', {
        'id': 'l${i + 1}',
        'file_id': 'f${i + 1}',
        'source': 'local',
        'owner_device_id': 'owner',
        'locator': video.path,
        'available': 1
      });
      await db.insert('media_file_episodes', {
        'file_id': 'f${i + 1}',
        'episode_id': 'e${i + 1}',
        'relation': 'exact',
        'ordinal': 0
      });
    }
    await worker.build('files');
    final snapshot = await worker.compose({}, {}, null);
    final files = (await worker.call('workFiles', snapshot.works.keys.single)
            as List)
        .cast<Map>();
    expect(files, hasLength(2));
    final read = files.singleWhere((f) => f['fileId'] == 'f1');
    expect(read['known'], isTrue);
    expect((read['video'] as Map)['codec'], 'hevc');
    expect(read['audio'], [
      {'codec': 'flac', 'channels': 2, 'language': 'jpn'}
    ]);
    expect(read.containsKey('unread'), isFalse);
    final older = files.singleWhere((f) => f['fileId'] == 'f2');
    expect(older['unread'], isTrue);
    expect(older['size'], 900);
  });

  test('startup indexers scan, parse and commit in the library worker',
      () async {
    await worker.warm();
    final folder = await Directory(ppath.join(root.path, 'media')).create();
    final video = File(ppath.join(folder.path, 'episode.mkv'));
    await video.writeAsString('video');
    await File(ppath.join(folder.path, 'episode.xml')).writeAsString(
        '<i><d p="1,1,25,16777215,1,0,s,1">sidecar text</d></i>');
    await File(ppath.join(folder.path, 'episode.zh.srt'))
        .writeAsString('1\n00:00:00,000 --> 00:00:01,000\n字幕\n');
    final db = jobs.database;
    await db.insert('media_entities', {
      'id': 'index-file',
      'kind': 'file',
      'attributes': jsonEncode({
        'probe': {'durationMs': 1000}
      })
    });
    await db.insert('media_locations', {
      'id': 'index-location',
      'file_id': 'index-file',
      'source': 'local',
      'owner_device_id': 'owner',
      'locator': video.path,
      'available': 1
    });

    final result = await worker.reconcileIndexers(
      danmaku: true,
      subtitles: true,
      subtitlePreferences: const {
        'videoSubtitleMap': '{}',
        'languageMode': 'auto',
        'traditional': false,
        'values': <String, Object?>{},
      },
    );
    expect((result['sidecars'] as Map)['changed'], 1);
    expect((result['subtitles'] as Map)['changed'], 1);
    final bindings = await db.query('danmaku_bindings');
    expect(bindings, hasLength(1));
    expect((jsonDecode(bindings.single['local_file'] as String) as Map)['path'],
        ppath.join(folder.path, 'episode.xml'));
    final subtitle =
        jsonDecode((await db.query('file_subtitles')).single['facts'] as String)
            as Map;
    expect(
        ((subtitle['tracks'] as List)
                .firstWhere((track) => (track as Map)['origin'] == 'embedded')
            as Map)['title'],
        'worker-probe');
    expect(
        (subtitle['tracks'] as List)
            .where((track) => (track as Map)['origin'] == 'sidecar'),
        hasLength(1));

    final unchanged = await worker.reconcileIndexers(
      danmaku: true,
      subtitles: true,
      subtitlePreferences: const {
        'videoSubtitleMap': '{}',
        'languageMode': 'auto',
        'traditional': false,
        'values': <String, Object?>{},
      },
    );
    expect((unchanged['sidecars'] as Map)['changed'], 0);
    expect((unchanged['subtitles'] as Map)['changed'], 0);
  });

  test('prepare runs the complete index loop in the worker', () async {
    final first = await worker.prepare(
        owner: 'owner',
        peers: const {},
        peerRevision: 0,
        online: const {},
        onlineRevision: 0,
        account: null,
        composedStamp: null);
    expect(first.builds, 1);
    expect(first.composed, isTrue);
    expect(first.snapshot, isNull);
    final packed = await worker.works();
    expect(packed.length, 1);
    expect(_packedWork(packed).title, '最初的名字');

    final unchanged = await worker.prepare(
        owner: 'owner',
        peers: const {},
        peerRevision: 0,
        online: const {},
        onlineRevision: 0,
        account: null,
        composedStamp: first.compositionStamp);
    expect(unchanged.builds, 0);
    expect(unchanged.composed, isFalse);
    expect(unchanged.snapshot, isNull);
    expect(unchanged.compositionStamp, first.compositionStamp);

    final peerChanged = await worker.prepare(
        owner: 'owner',
        peers: const {},
        peerRevision: 1,
        online: const {},
        onlineRevision: 0,
        account: null,
        composedStamp: first.compositionStamp);
    expect(peerChanged.builds, 0);
    expect(peerChanged.composed, isTrue);
    expect(peerChanged.snapshot, isNull);

    await jobs.database.update(
        'media_entities',
        {
          'attributes': jsonEncode({'title': '改过的名字', 'localOnly': true})
        },
        where: 'id=?',
        whereArgs: ['w']);
    final rebuilt = await worker.prepare(
        owner: 'owner',
        peers: const {},
        peerRevision: 1,
        online: const {},
        onlineRevision: 0,
        account: null,
        composedStamp: peerChanged.compositionStamp);
    expect(rebuilt.builds, 1);
    expect(rebuilt.composed, isTrue);
    expect(_packedWork(await worker.works()).title, '改过的名字');
  });
  test('activity pages preserve large scan receipts, cursors and warnings',
      () async {
    final files = List.generate(1500, (i) => 'file-$i');
    final at = DateTime.utc(2026);
    final scan = Job(
      jobId: 'scan',
      type: 'media.scan',
      title: '扫描媒体库',
      state: JobState.succeeded,
      phase: 'done',
      progress: JobProgress(completed: files.length, unit: 'files'),
      createdAt: at,
      updatedAt: at,
      ownerDeviceId: 'owner',
      revision: 0,
      receipt: JobReceipt(
          verification: VerificationLevel.verified,
          details: {'fileIds': files}),
    );
    await jobs.commit(
        scan,
        JobEvent(
            jobId: scan.jobId,
            revision: 0,
            kind: 'succeeded',
            at: at,
            snapshot: scan.toJson()),
        expectedRevision: null);
    final page = await worker.activityRowsPage((
      ppath.join(root.path, 'repo'),
      ppath.join(root.path, 'journal.jsonl'),
      'owner',
      const {},
      const {}
    ), 0, 2);
    expect(page!.total, 2);
    expect(page.warnings, contains('activity.journal_absent'));
    const query = {'view': 'activity', 'limit': 1};
    final first = await worker.query(query);
    final second = await worker.query({...query, 'cursor': first['nextCursor']});
    expect(second['nextCursor'], isNull);
    expect(first['warnings'], page.warnings);
    final rows = [...first['rows'] as List, ...second['rows'] as List];
    expect(rows.map((row) => row['id']), page.rows.map((row) => row['id']));
    for (final row in rows) {
      expect(row['entityIds'], files);
    }
  });

  test('exit fails a pending query and the next queued call can recover',
      () async {
    final reading = Completer<void>();
    final release = Completer<void>();
    ui.state.views['slow'] = StateView(
        name: 'slow',
        description: 'Waiting on a host read',
        fields: const ObjectSchema({'id': StringSchema()}),
        read: (_, __) async {
          if (!reading.isCompleted) reading.complete();
          await release.future;
          return [];
        });
    final epoch = await worker.catalogueEpoch();
    final pending = expectLater(worker.query({'view': 'slow'}), throwsStateError);
    try {
      await reading.future.timeout(const Duration(seconds: 5));
      final queued = worker.catalogueEpoch();
      worker.killWorkerForTest();
      await pending.timeout(const Duration(seconds: 5));
      expect(await queued.timeout(const Duration(seconds: 5)), epoch);
    } finally {
      // A late host response to the old port must leave the new worker alone.
      release.complete();
    }
    expect(await worker.catalogueEpoch(), epoch);
  });

  test('a worker that ends on its own is replaced by the next request',
      () async {
    await worker.build('one');
    final snapshot = await worker.compose({}, {}, null);
    final id = snapshot.aliases['e1']!;
    // The worker serving after compose is killed like a crash would.
    await worker.call('sources', (null, null, <String>[]));
    worker.killWorkerForTest();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    // A query must wait for and replace the exited worker instead of silently
    // reading the same tables on the UI isolate.
    final activity = await worker.activityRows((
      ppath.join(root.path, 'repo'),
      ppath.join(root.path, 'journal.jsonl'),
      'owner',
      const {},
      const {}
    )).timeout(const Duration(seconds: 20));
    expect(activity, isNotNull);
    expect(activity!.$4, contains('activity.journal_absent'));
    final update = await worker.call('progress', [
      {'episodeId': id, 'progress': 0.2, 'positionMs': 200, 'durationMs': 1000}
    ]).timeout(const Duration(seconds: 20)) as LibraryProgress;
    expect(
        update.episodes.values.single
            .singleWhere((e) => e.episodeId == id)
            .progress,
        .2);
  });
  test('invalid batch is atomic and closed workers reject new requests',
      () async {
    await worker.build('one');
    final snapshot = await worker.compose({}, {}, null);
    await expectLater(
        worker.call('progress', [
          {'episodeId': snapshot.aliases['e1'], 'progress': 0.3},
          {'episodeId': 'unknown', 'progress': 0.5}
        ]),
        throwsA(isA<Failure>()));
    expect(await jobs.database.query('ui_cache', where: "id='mesh:progress'"),
        isEmpty);
    await worker.close();
    await expectLater(worker.call('build', 'after close'), throwsStateError);
  });
}
