import 'dart:io';
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipa_harness/nipa_harness.dart';
import 'package:nipaplay/next/media/providers.dart';
import 'package:nipaplay/next/next_core.dart';
import 'package:nipaplay/next/danmaku/source.dart';
import 'package:nipaplay/next/tasks/sqlite_job_store.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'download_test_support.dart';
import 'media_test_support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root, mediaFolder;
  late FakeDownloadBackend backend;
  late FakeDownloadLibrary library;
  late MemoryClassic classic;
  late FixtureTransport tmdb, dandanplay;
  late NextCore core;

  NextCore createCore() => NextCore(
        root: root,
        databaseFactory: databaseFactoryFfi,
        downloadBackend: backend,
        downloadLibrary: library,
        isDownloaderEnabled: () async => true,
        loadImportedKeys: () async => library.importedKeys,
        downloadRefreshInterval: const Duration(milliseconds: 20),
        classic: classic,
        authorizedRoots: () => [mediaFolder.path],
        mediaDurationProbe: (_) async => 1440000,
        mediaSubtitleProbe: (_) async => {'subtitles': <Object?>[]},
        mediaProviders: [
          TmdbMetadataProvider(tmdb),
          DandanplayMetadataProvider(dandanplay),
        ],
      );

  Future<JsonMap> call(Harness harness, String action, JsonMap input) async {
    final outcome =
        await harness.invokeJson(action, input, Invocation(origin: 'mcp'));
    expect(outcome, isA<Completed>(), reason: '${outcome.toEnvelope()}');
    return (outcome as Completed).value.toJson();
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    sqfliteFfiInit();
    root = await Directory.systemTemp.createTemp('next-core-');
    mediaFolder = await Directory('${root.path}/media').create();
    backend = FakeDownloadBackend(root);
    library = FakeDownloadLibrary();
    classic = MemoryClassic();
    tmdb = FixtureTransport('tmdb');
    dandanplay = FixtureTransport('dandanplay');
  });
  tearDown(() async {
    await core.close();
    await root.delete(recursive: true);
  });

  test('startup shares the first catalogue with home and retries recheck disk',
      () async {
    core = createCore();
    await core.ready;
    core.startup.register('mesh', 'Mesh', () async {});
    core.startup.register('scan', 'Scan', () async {});
    final catalogue = core.uiData.meshLibrary!;
    final home = catalogue.prepareIndex();
    await core.startNipa();
    await Future.wait([home, core.startup.run('library')]);
    expect(catalogue.builds, 1);
    expect(catalogue.compositions, 1);

    await core.startup.run('library');
    expect(catalogue.compositions, 2);
  });

  test('optional startup failures leave the agent endpoint actions usable and retryable', () async {
    core = createCore();
    await core.ready;
    final blocked = Completer<void>();
    var denied = true;
    core.startup.register('library', '目录', () => blocked.future);
    core.startup.register('indexers', '索引', () async {
      if (denied) throw const FileSystemException('permission denied', '/fixture/subtitles');
    });
    // Avoid external Mesh enrollment in this startup-boundary fixture.
    core.startup.register('mesh', 'Mesh', () async {});
    try {
      await core.startNipa().timeout(const Duration(seconds: 2));
      await core.startup.run('indexers');
      final harness = Harness(core.capabilities);
      final status = await call(harness, 'diagnostics.startup', {});
      expect(core.nipaRunning, true);
      expect(status['state'], 'degraded', reason: jsonEncode(status));
      final components = status['components'] as List;
      expect(components.firstWhere((s) => s['id'] == 'library')['state'], 'starting');
      expect(components.firstWhere((s) => s['id'] == 'indexers')['error']['message'], contains('permission denied'));
      denied = false;
      final accepted = await call(harness, 'diagnostics.recover', {'operation': 'startup.retry', 'component': 'indexers'});
      expect(accepted['requested'], ['indexers']);
    } finally {
      blocked.complete();
      await core.startup.pause();
    }
  });

  test('Classic and Harness share live download and media tasks without Labs',
      () async {
    core = createCore();
    await core.ready;
    final harness = Harness(core.capabilities);
    expect(core.danmaku.service.sources.keys, ['dandanplay', 'local']);
    for (final action in [
      'sessions.status',
      'sessions.logout',
      'ui.open_platform_login'
    ]) {
      expect(harness.lookup(action), isNull);
    }
    for (final action in ['danmaku.fetch', 'danmaku.attach']) {
      expect(harness.lookup(action)!.spec.input.properties,
          isNot(contains('credentialRef')));
    }
    expect(core.downloads.engine, same(core.engine));
    expect(core.media.service.engine, same(core.engine));
    expect(core.danmaku.service.engine, same(core.engine));
    expect(core.media.service.store.database,
        same((core.engine.store as SqliteJobStore).database));
    expect(core.danmaku.service.store.db,
        same((core.engine.store as SqliteJobStore).database));
    final db = core.media.service.store.database;
    expect(await db.getVersion(), 31);
    expect(await db.query('settings_changes'), isEmpty);
    expect(await db.query('danmaku_bindings'), isEmpty);
    expect((await db.rawQuery('PRAGMA foreign_key_check')), isEmpty);

    // A session that appears after startup outside Next (no download task is
    // active, so the backend is not watched: downloads/README.md) is taken in
    // by the next refresh the person asks for, or the next start.
    backend.present = true;
    await backend.finish();
    expect(await core.engine.list(type: 'download'), isEmpty);
    await core.downloads.refresh();
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while ((await core.engine.list(type: 'download')).isEmpty) {
      if (DateTime.now().isAfter(deadline)) fail('Session was not adopted.');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    final download = (await core.engine.list(type: 'download')).single;
    await waitForJob(core.engine, download.jobId, JobState.succeeded);
    expect(library.scans, hasLength(1));
    expect(backend.additions, 0);

    await File('${mediaFolder.path}/长安十二时辰 S01E01.mkv')
        .writeAsString('offline media');
    final scan = await call(harness, 'media.library.scan', {
      'root': mediaFolder.path,
      'requestId': 'core-scan',
    });
    final scanned = await waitForJob(core.engine,
        (scan['job'] as JsonMap)['jobId'] as String, JobState.succeeded);
    final fileId =
        (scanned.receipt!.details['fileIds'] as List).single as String;
    await call(harness, 'media.identity.bind_batch', {
      'requestId': 'core-bind',
      'entries': [tmdbBinding(fileId)]
    });
    expect((await call(harness, 'media.library.works', {}))['works'],
        hasLength(1));
    final listed = (await call(harness, 'task.list', {}))['jobs'] as List;
    expect(listed.map((job) => (job as JsonMap)['type']),
        containsAll(['download', 'media.scan']));
    expect(
        listed
            .every((job) => (job as JsonMap)['ownerDeviceId'] == core.deviceId),
        isTrue);
  });

  test('startup recovers both domains using the persisted device and database',
      () async {
    backend.present = true;
    core = createCore();
    await core.ready;
    await core.downloads.ready;
    final deviceId = core.deviceId;
    final download = (await core.engine.list(type: 'download')).single;
    await waitForJob(core.engine, download.jobId, JobState.running);
    final file = await File('${mediaFolder.path}/长安十二时辰 S01E01.mkv')
        .writeAsString('offline media');
    final fileId = await core.media.service.index(file.path);
    await call(Harness(core.capabilities), 'media.identity.bind_batch', {
      'requestId': 'restart-bind',
      'entries': [tmdbBinding(fileId)]
    });
    final bindings =
        await core.media.service.store.database.query('media_bindings');
    await core.close();
    await backend.finish();

    core = createCore();
    await core.ready;
    expect(core.deviceId, deviceId);
    await waitForJob(core.engine, download.jobId, JobState.succeeded);
    expect(await core.media.service.store.database.query('media_bindings'),
        bindings);
    expect(await core.engine.list(type: 'download'), hasLength(1));
    expect(await core.engine.list(type: 'media.identify'), isEmpty);
    expect(library.scans, hasLength(1));
    expect(backend.additions, 0);
    expect((await core.engine.store.events(download.jobId)).map((e) => e.kind),
        contains('interrupted'));
  });

  test(
      'Core registers and resumes persisted danmaku execution before a player is bound',
      () async {
    core = createCore();
    await core.ready;
    final fileId = await core.media.service.store
        .ensureFile('${mediaFolder.path}/fixture.mkv');
    final bindingId = await core.danmaku.service.store.attach(
        fileId,
        const DanmakuVideo(
            sourceId: 'bilibili',
            videoId: '101',
            title: '合成',
            durationMs: 720000,
            objectType: 'cid'),
        '合成证据',
        null,
        Invocation(origin: 'mcp'));
    final date = DateTime.now().toUtc();
    final job = Job(
        jobId: 'core-danmaku-align',
        type: 'danmaku.align',
        title: 'Persisted legacy alignment',
        state: JobState.needsDecision,
        phase: 'estimate',
        progress: JobProgress(completed: 0, unit: 'anchors'),
        createdAt: date,
        updatedAt: date,
        ownerDeviceId: core.deviceId,
        revision: 0,
        sideEffectCommitted: true,
        input: {'bindingId': bindingId, 'bindingRevision': 0},
        decision: const Decision(prompt: 'Persisted choice', options: [
          DecisionOption(
              label: 'Apply',
              call: ActionCall('danmaku.align_apply',
                  {'jobId': 'core-danmaku-align', 'revision': 0}))
        ]));
    await core.engine.store.commit(
        job,
        JobEvent(
            jobId: job.jobId,
            revision: 0,
            kind: 'needs_decision',
            at: date,
            snapshot: job.toJson()),
        expectedRevision: null);
    await core.danmaku.service.store.db.insert('danmaku_alignment_candidates', {
      'job_id': job.jobId,
      'binding_id': bindingId,
      'binding_revision': 0,
      'state': 'proposed',
      'payload': jsonEncode({
        'method': 'manualAnchors',
        'offsetMs': 500,
        'anchors': [
          {'sourceTimeMs': 1000, 'mediaTimeMs': 500, 'evidence': '合成锚点'}
        ],
        'maxResidualMs': 0,
        'confidence': 'insufficientEvidence',
        'confirmed': false,
        'applicableRange': 'requested media version',
        'autoApply': false
      })
    });
    expect(core.danmaku.service.player.target, isNull);
    await core.close();
    core = createCore();
    await core.ready;
    final pending = await core.engine.get(job.jobId);
    expect(pending.state, JobState.needsDecision);
    final option = pending.decision!.options
        .firstWhere((option) => option.call.actionId == 'danmaku.align_apply')
        .call;
    await call(Harness(core.capabilities), option.actionId, option.input);
    await waitForJob(core.engine, job.jobId, JobState.succeeded);
    expect((await core.danmaku.service.store.binding(bindingId))['offset_ms'],
        500);
    final catalog =
        await call(Harness(core.capabilities), 'danmaku.sources', {});
    expect((catalog['sources'] as List).map((source) => source['sourceId']),
        contains('local'));
  });

  test('startup delivers pending Classic media projections without an Agent',
      () async {
    core = createCore();
    await core.ready;
    final file = await File('${mediaFolder.path}/Hash Sample S01E01.mkv')
        .writeAsString('offline media');
    final fileId = await core.media.service.index(file.path);
    classic.rejectReadback = true;
    final outcome = await Harness(core.capabilities).invokeJson(
        'media.identity.bind_batch',
        {
          'requestId': 'projection-bind',
          'entries': [dandanplayBinding(fileId)]
        },
        Invocation(origin: 'mcp'));
    expect(outcome, isA<Failed>());
    expect(await core.media.service.store.pendingProjections(), hasLength(1));
    final bindings =
        await core.media.service.store.database.query('media_bindings');
    await core.close();
    classic.rejectReadback = false;
    core = createCore();
    await core.ready;
    final repair = (await core.engine.list(type: 'media.project')).single;
    await waitForJob(core.engine, repair.jobId, JobState.succeeded);
    expect(await core.media.service.store.pendingProjections(), isEmpty);
    expect(await core.media.service.store.database.query('media_bindings'),
        bindings);
  });
}
