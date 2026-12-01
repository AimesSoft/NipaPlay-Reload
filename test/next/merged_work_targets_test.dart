import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nipa_harness/nipa_harness.dart';
import 'package:nipaplay/next/capabilities/ui_open.dart';
import 'package:nipaplay/next/media/identity_store.dart';
import 'package:nipaplay/next/media/local_works.dart';
import 'package:nipaplay/next/media/media_capability.dart';
import 'package:nipaplay/next/media/media_executors.dart';
import 'package:nipaplay/next/media/media_service.dart';
import 'package:nipaplay/next/media/providers.dart';
import 'package:nipaplay/next/state/query.dart';
import 'package:nipaplay/next/state/views.dart';
import 'package:nipaplay/next/tasks/sqlite_job_store.dart';
import 'package:nipaplay/next/ui_data/capability.dart';
import 'package:nipaplay/next/ui_data/detail_layout.dart';
import 'package:nipaplay/next/ui_data/service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../security/memory_vault.dart';
import 'media_test_support.dart';

/// The library lists merged IDs (`mesh-work:…`); the actions on this
/// device's catalogue act on the local members behind them (#5).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late SqliteJobStore jobs;
  late TaskEngine engine;
  late UiDataService service;
  late Harness harness;
  late String workId;
  const leftover = 'work-leftover-single-file';
  const mergedId = 'mesh-work:fixture';
  const elsewhere = 'mesh-work:elsewhere';
  late Map<String, List<JsonMap>> targets;

  Future<Outcome> invoke(String id, JsonMap input) =>
      harness.invokeJson(id, input, Invocation(origin: 'mcp'));
  Future<JsonMap> call(String id, JsonMap input) async {
    final outcome = await invoke(id, input);
    expect(outcome, isA<Completed>(), reason: jsonEncode(outcome.toEnvelope()));
    final result = (outcome as Completed).value.toJson();
    expect(harness.lookup(id)!.spec.output.validate(result), isEmpty);
    return result;
  }

  Future<Map> fields(String id) async =>
      (await service.media.store.mergedMetadata(id))['fields'] as Map;

  setUp(() async {
    sqfliteFfiInit();
    root = await Directory.systemTemp.createTemp('merged-work-targets-');
    jobs = await SqliteJobStore.open(root, factory: databaseFactoryFfi);
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawColor(const ui.Color(0xff3366aa), ui.BlendMode.src);
    final image = await recorder.endRecording().toImage(16, 24);
    final Uint8List png = (await image.toByteData(format: ui.ImageByteFormat.png))!
        .buffer
        .asUint8List();
    final client = MockClient((request) async => http.Response.bytes(png, 200));
    final media = MediaService(
        store: IdentityStore(jobs.database, 'fixture'),
        providers: [TmdbMetadataProvider(FixtureTransport('tmdb'))],
        classic: MemoryClassic(),
        authorizedRoots: () => [root.path]);
    engine = TaskEngine(
        store: jobs, ownerDeviceId: 'fixture', executors: mediaExecutors(media));
    media.engine = engine;
    await engine.start();
    service = UiDataService(
        media,
        engine,
        StateCapability([
          StateView(
              name: 'library.files',
              description: 'fixture',
              fields: const ObjectSchema({}),
              read: (offset, limit) async => [])
        ]),
        StateSources(),
        root,
        MemoryVault(),
        artworkClient: client);
    harness = Harness([MediaCapability(media), UiDataCapability(service)]);
    // The identified work of this device.
    final bound = await call('media.identity.bind_batch', {
      'requestId': 'tmdb-only',
      'entries': [
        {
          'kind': 'episode',
          'workRef': mediaWorkRef,
          'releaseRef': mediaReleaseRef,
          'episodeRefs': [mediaEpisodeRef(1)],
          'reason': '作品最初只有 TMDB 身份',
        }
      ],
    });
    workId = ((bound['entries'] as List).single as Map)['workId'] as String;
    // An older single-file work left over from before the show was matched.
    await jobs.database.insert('media_entities', {
      'id': leftover,
      'kind': 'work',
      'revision': 0,
      'attributes': jsonEncode(
          {'title': 'leftover.mkv', 'localOnly': true, 'removed': false}),
    });
    // What media.management.targets says of the merged IDs: the leftover is
    // listed first (as raw rowid order would put it), the identified work
    // second, another device's member last.
    targets = {
      mergedId: [
        {
          'deviceId': 'fixture',
          'workId': leftover,
          'local': true,
          'identified': false,
          'online': true
        },
        {
          'deviceId': 'fixture',
          'workId': workId,
          'local': true,
          'identified': true,
          'online': true
        },
        {
          'deviceId': 'study',
          'workId': 'their-work',
          'local': false,
          'identified': true,
          'online': true
        },
      ],
      elsewhere: [
        {
          'deviceId': 'study',
          'workId': 'their-work',
          'local': false,
          'identified': true,
          'online': false
        },
      ],
    };
    media.mergedWorkTargets = (id) async => targets[id];
  });
  tearDown(() async {
    await service.close();
    await engine.close();
    await root.delete(recursive: true);
  });

  test('localWorksOf puts the identified local member first', () {
    final local = localWorksOf(mergedId, targets[mergedId]);
    expect(local.merged, true);
    expect(local.primary, workId);
    expect(local.ids, [workId, leftover]);
    expect(local.toJson(), {
      'workId': mergedId,
      'primary': workId,
      'memberIds': [workId, leftover]
    });
    expect(() => localWorksOf('mesh-work:unknown', null),
        throwsA(isA<Failure>().having((f) => f.code, 'code', FailureCode.notFound)));
    expect(
        () => localWorksOf(elsewhere, targets[elsewhere]),
        throwsA(isA<Failure>()
            .having((f) => f.code, 'code', FailureCode.invalidInput)
            .having((f) => f.message, 'message', contains('mesh.invoke'))));
  });

  test('media.library.work reads the identified local member of a merged ID',
      () async {
    final direct = await call('media.library.work', {'workId': workId});
    expect(direct.containsKey('merged'), false);
    final result = await call('media.library.work', {'workId': mergedId});
    expect((result['work'] as Map)['workId'], workId);
    expect((result['work'] as Map)['workId'], (direct['work'] as Map)['workId']);
    expect(result['merged'], {
      'workId': mergedId,
      'primary': workId,
      'memberIds': [workId, leftover]
    });

    final remote = await invoke('media.library.work', {'workId': elsewhere});
    expect(remote, isA<Failed>());
    expect((remote as Failed).failure.code, FailureCode.invalidInput);
    expect(remote.failure.message, contains('mesh.invoke'));
    final unknown =
        await invoke('media.library.work', {'workId': 'mesh-work:unknown'});
    expect((unknown as Failed).failure.code, FailureCode.notFound);
  });

  test('media.artwork.set and clear write every local member of a merged ID',
      () async {
    final saved = await call('media.artwork.set', {
      'entries': [
        {
          'entityId': mergedId,
          'kind': 'backdrop',
          'url': 'https://art.test/backdrop.png',
          'source': {'label': 'fixture'}
        }
      ]
    });
    final entries = (saved['entries'] as List).cast<Map>();
    expect(entries.map((e) => e['entityId']), [workId, leftover]);
    expect(entries.every((e) => e['requestedEntityId'] == mergedId), true);
    expect((await fields(workId))['artwork.backdrop'], isA<Map>());
    expect((await fields(leftover))['artwork.backdrop'], isA<Map>());

    final cleared = await call('media.artwork.clear', {
      'entries': [
        {'entityId': mergedId, 'kind': 'backdrop'}
      ]
    });
    expect(((cleared['entries'] as List).single as Map)['localEntityIds'],
        [workId, leftover]);
    expect((await fields(workId))['artwork.backdrop'], isNull);
    expect((await fields(leftover))['artwork.backdrop'], isNull);

    final before = await jobs.database.query('media_overrides');
    final remote = await invoke('media.artwork.set', {
      'entries': [
        {
          'entityId': elsewhere,
          'kind': 'poster',
          'url': 'https://art.test/poster.png',
          'source': {'label': 'fixture'}
        }
      ]
    });
    expect((remote as Failed).failure.code, FailureCode.invalidInput);
    expect(await jobs.database.query('media_overrides'), before);
  });

  test('media.metadata.put on a merged ID writes the work fields on each member',
      () async {
    final result = await call('media.metadata.put', {
      'requestId': 'merged-put',
      'workId': mergedId,
      'language': 'zh-CN',
      'source': {'label': 'fixture'},
      'work': {'title': '合并后的标题', 'year': 2024},
    });
    expect(result['workId'], workId);
    expect((result['merged'] as Map)['memberIds'], [workId, leftover]);
    expect(result['work'], {'title': 'written', 'year': 'written'});
    expect(result['members'], [
      {
        'workId': leftover,
        'work': {'title': 'written', 'year': 'written'}
      }
    ]);
    expect((await fields(workId))['title'], '合并后的标题');
    expect((await fields(leftover))['title'], '合并后的标题');
    expect((await fields(leftover))['year'], 2024);

    final remote = await invoke('media.metadata.put', {
      'requestId': 'remote-put',
      'workId': elsewhere,
      'source': {'label': 'fixture'},
      'work': {'title': '不该写入'},
    });
    expect((remote as Failed).failure.code, FailureCode.invalidInput);
  });

  test('a replayed media.metadata.put answers even when its merged ID is gone',
      () async {
    final input = {
      'requestId': 'merged-replay',
      'workId': mergedId,
      'source': {'label': 'fixture'},
      'work': {'title': '重放的标题'},
    };
    final first = await call('media.metadata.put', input);
    expect(first['workId'], workId);
    final overrides = await jobs.database.query('media_overrides');

    // The mesh index no longer knows the merged ID, or is offline.
    for (final lookup in <Future<List<JsonMap>?> Function(String)>[
      (_) async => null,
      (_) async => throw const Failure(
          FailureCode.unavailable, 'The mesh index is offline.'),
    ]) {
      service.media.mergedWorkTargets = lookup;
      final replay = await call('media.metadata.put', input);
      expect(replay['replayed'], true);
      expect(replay['workId'], workId);
      expect(replay['work'], first['work']);
      expect(replay['members'], first['members']);
      expect(replay['uiFacts'], isA<Map>());
      expect(await jobs.database.query('media_overrides'), overrides);
    }
    // A new request still resolves the ID, and fails.
    final fresh = await invoke(
        'media.metadata.put', {...input, 'requestId': 'merged-fresh'});
    expect((fresh as Failed).failure.code, FailureCode.unavailable);
  });

  test('ui.detail.layout reads the primary member and sets every member',
      () async {
    await service.setDetailLayout({
      'scope': mergedId,
      'rule': {
        'ratings': ['tmdb']
      }
    }, Invocation(origin: 'mcp'));
    final rows = await jobs.database.query('media_overrides',
        where: "field='presentation'", orderBy: 'entity_id');
    expect(rows.map((r) => r['entity_id']).toSet(), {workId, leftover});
    final layout = await service.detailLayout(workId: mergedId);
    expect(layout['workId'], workId);
  });

  test('ui.open opens the local work of a merged ID', () async {
    final opened = <String>[];
    final action = UiOpenAction(
        media: () => service.media,
        openWork: (id) async {
          opened.add(id);
          return true;
        });
    final outcome = await action.run(
        const UiOpenValue({'workId': mergedId}), Invocation(origin: 'mcp'));
    expect(outcome, isA<Completed<UiOpenValue>>());
    expect((outcome as Completed<UiOpenValue>).value.value['opened'], true);
    expect(opened, [workId]);
    final away = await action.run(
        const UiOpenValue({'workId': elsewhere}), Invocation(origin: 'mcp'));
    expect((away as Completed<UiOpenValue>).value.value['opened'], false);
    expect(opened, [workId]);
  });
}
