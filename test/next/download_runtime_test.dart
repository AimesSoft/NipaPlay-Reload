import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipa_harness/nipa_harness.dart';
import 'package:nipaplay/constants/settings_keys.dart';
import 'package:nipaplay/next/next_core.dart';
import 'package:nipaplay/utils/settings_storage.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:nipaplay/services/scan_service.dart';

import '../../packages/nipa_harness/test/task_support.dart';
import 'download_test_support.dart';
import 'media_test_support.dart';

NextCore createCore({
  required Directory root,
  required FakeDownloadBackend backend,
  required FakeDownloadLibrary library,
  required Future<bool> Function() isEnabled,
  required Future<Set<String>> Function() loadImportedKeys,
}) =>
    NextCore(
      root: root,
      databaseFactory: databaseFactoryFfi,
      downloadBackend: backend,
      downloadLibrary: library,
      isDownloaderEnabled: isEnabled,
      loadImportedKeys: loadImportedKeys,
      classic: MemoryClassic(),
      authorizedRoots: () => [root.path],
      mediaProviders: const [],
    );

/// A qBittorrent whose machine accepts connections and never answers,
/// configured in [root].
final class SilentQbittorrent {
  SilentQbittorrent._(this._server) {
    _server.listen((socket) {
      _sockets.add(socket);
      socket.listen((_) {
        if (!asked.isCompleted) asked.complete();
      }, onError: (Object _) {});
    });
  }
  final ServerSocket _server;
  final _sockets = <Socket>[];

  /// A request has arrived.
  final asked = Completer<void>();

  static Future<SilentQbittorrent> start(Directory root) async {
    final fake = SilentQbittorrent._(
        await ServerSocket.bind(InternetAddress.loopbackIPv4, 0));
    addTearDown(() async {
      fake.hangUp();
      await fake._server.close();
    });
    await File('${root.path}/qbittorrent.json').writeAsString(jsonEncode({
      'entries': [
        {
          'id': 'seedbox',
          'name': 'Seedbox',
          'address': 'http://127.0.0.1:${fake._server.port}',
          'local': false,
          'hasLogin': false,
        }
      ]
    }));
    return fake;
  }

  void hangUp() {
    for (final socket in _sockets) {
      socket.destroy();
    }
  }
}

/// Closes [core] while a download still waits for [silent]: closing lets the
/// worker finish its request, which ends once the engine is closed.
Future<void> closeWaiting(NextCore core, SilentQbittorrent silent) async {
  final engineClosed = core.engine.changes.drain<void>();
  final closing = core.close();
  await engineClosed;
  silent.hangUp();
  await closing;
}

void main() {
  // The application's first frame waits for NextCore.ready. Room for a busy
  // machine, and still well below the 20 s a silent qBittorrent used to cost.
  const startup = Duration(seconds: 10);

  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));
  setUpAll(sqfliteFfiInit);
  test('Next startup policy preserves Classic when the endpoint stays enabled',
      () async {
    SharedPreferences.setMockInitialValues({
      'labs_enable_agent_endpoint': true,
      'labs_use_next_interface': false,
      'next_startup_scan_enabled': false,
    });
    final root = await Directory.systemTemp.createTemp('x55-classic-startup-');
    final runtime = createCore(
        root: root,
        backend: FakeDownloadBackend(root),
        library: FakeDownloadLibrary(),
        isEnabled: () async => false,
        loadImportedKeys: () async => {});
    addTearDown(() async {
      await runtime.close();
      await root.delete(recursive: true);
    });
    await runtime.ready;
    var calls = 0;
    final classic = ScanService.forTesting(
        completedFilesProcessor: (_) async => [],
        startupAction: () async { calls++; });
    addTearDown(classic.dispose);
    await classic.startStartupRefresh();
    expect(calls, 1);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('labs_use_next_interface', true);
    final next = ScanService.forTesting(
        completedFilesProcessor: (_) async => [],
        startupAction: () async { calls++; });
    addTearDown(next.dispose);
    await next.startStartupRefresh();
    expect(calls, 1);
  });
  test('unidentified downloads stay complete across observation and restart',
      () async {
    final root =
        await Directory.systemTemp.createTemp('download-unidentified-');
    final backend = FakeDownloadBackend(root)..present = true;
    await backend.finish();
    final library = FakeDownloadLibrary()..identify = false;
    NextCore createRuntime() => createCore(
        root: root,
        backend: backend,
        library: library,
        isEnabled: () async => true,
        loadImportedKeys: () async => library.importedKeys);
    var runtime = createRuntime();
    addTearDown(() async {
      await runtime.close();
      await root.delete(recursive: true);
    });
    await runtime.ready;
    await runtime.downloads.ready;
    final job = (await runtime.engine.list()).single;
    final done =
        await untilState(runtime.engine, job.jobId, JobState.succeeded);
    expect(
        (done.receipt!.details['files'] as List).single,
        allOf(containsPair('imported', false),
            containsPair('identificationPending', true)));
    await runtime.downloads.refresh();
    await runtime.downloads.refresh();
    expect(library.scans, hasLength(1));
    await runtime.close();
    runtime = createRuntime();
    await runtime.ready;
    expect(await runtime.engine.list(), hasLength(1));
    expect((await runtime.engine.get(job.jobId)).toJson(), done.toJson());
    expect(library.scans, hasLength(1));
  });

  test('observation keeps cancelled data paused until an explicit resume',
      () async {
    final root = await Directory.systemTemp.createTemp('download-cancelled-');
    final backend = FakeDownloadBackend(root)..present = true;
    await backend.finish();
    final library = FakeDownloadLibrary();
    final entered = Completer<void>(), release = Completer<void>();
    backend.onReadSize = (_) async {
      if (!entered.isCompleted) entered.complete();
      await release.future;
    };
    final runtime = createCore(
        root: root,
        backend: backend,
        library: library,
        isEnabled: () async => true,
        loadImportedKeys: () async => library.importedKeys);
    addTearDown(() async {
      await runtime.close();
      await root.delete(recursive: true);
    });
    await runtime.ready;
    await entered.future;
    final job = (await runtime.engine.list()).single;
    await runtime.engine.cancel(job.jobId);
    release.complete();
    final done =
        await untilState(runtime.engine, job.jobId, JobState.cancelled);
    await runtime.downloads.refresh();
    await runtime.downloads.refresh();
    expect(await runtime.engine.list(), hasLength(1));
    expect(backend.paused, true);
    expect(library.scans, isEmpty);
    expect((await runtime.engine.get(job.jobId)).toJson(), done.toJson());
    await runtime.downloads.downloads.resume(job.jobId);
    await runtime.downloads.refresh();
    final resumed = (await runtime.engine.list()).last;
    expect(resumed.jobId, isNot(job.jobId));
    await untilState(runtime.engine, resumed.jobId, JobState.succeeded);
    expect(library.scans, hasLength(1));
    expect(backend.additions, 0);
  });

  test(
      'application service startup adopts the session and imports without a page or Labs',
      () async {
    final root = await Directory.systemTemp.createTemp('download-startup-');
    final backend = FakeDownloadBackend(root)..present = true;
    await backend.finish();
    final library = FakeDownloadLibrary();
    final runtime = createCore(
        root: root,
        backend: backend,
        library: library,
        isEnabled: () async => true,
        loadImportedKeys: () async => library.importedKeys);
    addTearDown(() async {
      await runtime.close();
      await root.delete(recursive: true);
    });
    await runtime.ready;
    await runtime.downloads.ready;
    final job = (await runtime.engine.list(type: 'download')).single;
    final done =
        await untilState(runtime.engine, job.jobId, JobState.succeeded);
    await runtime.downloads.refresh();
    expect(done.receipt!.verification, VerificationLevel.verified);
    expect(
        runtime.downloads.autoScannedKeys, contains('$testHash|${root.path}'));
    expect(backend.additions, 0);
    expect(library.scans, hasLength(1));
    await runtime.downloads.refresh();
    expect(await runtime.engine.list(type: 'download'), hasLength(1));
    expect(library.scans, hasLength(1));
  });

  test(
      'disabled startup does not initialize the session; enabling starts observation',
      () async {
    final root = await Directory.systemTemp.createTemp('download-disabled-');
    final backend = FakeDownloadBackend(root)..present = true;
    await backend.finish();
    final library = FakeDownloadLibrary();
    SharedPreferences.setMockInitialValues({SettingsKeys.downloaderEnabled: false});
    final runtime = createCore(
        root: root,
        backend: backend,
        library: library,
        isEnabled: () => SettingsStorage.loadBool(SettingsKeys.downloaderEnabled),
        loadImportedKeys: () async => library.importedKeys);
    addTearDown(() async {
      await runtime.close();
      await root.delete(recursive: true);
    });
    await runtime.ready;
    expect(backend.initializations, 0);
    expect(await runtime.engine.list(), isEmpty);
    await SettingsStorage.saveBool(SettingsKeys.downloaderEnabled, true);
    await runtime.downloads.refresh();
    final job = (await runtime.engine.list()).single;
    await untilState(runtime.engine, job.jobId, JobState.succeeded);
    expect(backend.initializations, greaterThan(0));
  });

  test('disabled jobs write no retry events and wake on the persisted setting',
      () async {
    SharedPreferences.setMockInitialValues({SettingsKeys.downloaderEnabled: false});
    final root = await Directory.systemTemp.createTemp('download-parked-');
    final backend = FakeDownloadBackend(root);
    final library = FakeDownloadLibrary();
    NextCore open() => createCore(
        root: root, backend: backend, library: library,
        isEnabled: () => SettingsStorage.loadBool(SettingsKeys.downloaderEnabled),
        loadImportedKeys: () async => library.importedKeys);
    var runtime = open();
    addTearDown(() async {
      await runtime.close();
      await root.delete(recursive: true);
    });
    await runtime.ready;
    Future<Job> submit() => runtime.engine.submit(type: 'download',
        title: 'Parked', input: testRequest.toJson(),
        details: {'backend': backend.reference.toJson()});
    final survivor = await submit();
    final paused = await submit();
    final cancelled = await submit();
    await runtime.downloads.downloads.pause(paused.jobId);
    await runtime.engine.cancel(cancelled.jobId);
    await runtime.close();
    runtime = open();
    await runtime.ready;

    await Future<void>.delayed(const Duration(milliseconds: 5200));
    expect(await runtime.engine.store.events(survivor.jobId), hasLength(1));
    expect((await runtime.engine.get(survivor.jobId)).state, JobState.queued);
    expect(backend.initializations, 0);
    expect(backend.additions, 0);
    expect((await runtime.engine.get(paused.jobId)).state, JobState.paused);
    expect((await runtime.engine.get(cancelled.jobId)).state, JobState.cancelled);
    await SettingsStorage.saveBool(SettingsKeys.downloaderEnabled, true);
    await backend.addEntered.future.timeout(const Duration(seconds: 2));
    expect((await runtime.engine.get(survivor.jobId)).state, JobState.running);
    expect((await runtime.engine.get(paused.jobId)).state, JobState.paused);
    expect((await runtime.engine.get(cancelled.jobId)).state, JobState.cancelled);
  });

  test(
      'automatic import disabled still verifies download; enabling imports the completed session',
      () async {
    final root = await Directory.systemTemp.createTemp('download-no-import-');
    final backend = FakeDownloadBackend(root)..present = true;
    await backend.finish();
    final library = FakeDownloadLibrary()..autoImport = false;
    final runtime = createCore(
        root: root,
        backend: backend,
        library: library,
        isEnabled: () async => true,
        loadImportedKeys: () async => library.importedKeys);
    addTearDown(() async {
      await runtime.close();
      await root.delete(recursive: true);
    });
    await runtime.ready;
    await runtime.downloads.ready;
    final first = (await runtime.engine.list()).single;
    final done =
        await untilState(runtime.engine, first.jobId, JobState.succeeded);
    expect((done.receipt!.details['files'] as List).single,
        containsPair('reason', 'auto_import_disabled'));
    expect(library.scans, isEmpty);
    library.autoImport = true;
    await runtime.downloads.refresh();
    final import = (await runtime.engine.list()).last;
    await untilState(runtime.engine, import.jobId, JobState.succeeded);
    expect((await runtime.engine.get(first.jobId)).toJson(), done.toJson());
    expect(library.scans, hasLength(1));
  });

  test('a restored paused download stays paused and is not duplicated',
      () async {
    final root = await Directory.systemTemp.createTemp('download-paused-');
    final backend = FakeDownloadBackend(root)
      ..present = true
      ..paused = true;
    final library = FakeDownloadLibrary();
    final runtime = createCore(
        root: root,
        backend: backend,
        library: library,
        isEnabled: () async => true,
        loadImportedKeys: () async => library.importedKeys);
    addTearDown(() async {
      await runtime.close();
      await root.delete(recursive: true);
    });
    await runtime.ready;
    await runtime.downloads.ready;
    final first = (await runtime.engine.list()).single;
    await untilState(runtime.engine, first.jobId, JobState.paused);
    await runtime.downloads.refresh();
    expect(await runtime.engine.list(), hasLength(1));
    expect(backend.resumes, 0);
    expect(backend.additions, 0);
  });

  test(
      'an offline backend does not prevent reading tasks or retrying session observation',
      () async {
    final root = await Directory.systemTemp.createTemp('download-offline-');
    final backend = FakeDownloadBackend(root)..online = false;
    final library = FakeDownloadLibrary();
    final runtime = createCore(
        root: root,
        backend: backend,
        library: library,
        isEnabled: () async => true,
        loadImportedKeys: () async => library.importedKeys);
    addTearDown(() async {
      await runtime.close();
      await root.delete(recursive: true);
    });
    await runtime.ready;
    await runtime.downloads.ready;
    expect(runtime.downloads.lastSessionError!.code, FailureCode.unavailable);
    expect(await runtime.engine.list(), isEmpty);
    backend.online = true;
    backend.present = true;
    await backend.finish();
    await runtime.downloads.refresh();
    final job = (await runtime.engine.list()).single;
    await untilState(runtime.engine, job.jobId, JobState.succeeded);
  });

  test('a session removed outside Next is noticed at startup and on refresh',
      () async {
    final root = await Directory.systemTemp.createTemp('download-vanished-');
    final backend = FakeDownloadBackend(root)..present = true;
    await backend.finish();
    final library = FakeDownloadLibrary();
    NextCore createRuntime() => createCore(
        root: root,
        backend: backend,
        library: library,
        isEnabled: () async => true,
        loadImportedKeys: () async => library.importedKeys);
    var runtime = createRuntime();
    addTearDown(() async {
      await runtime.close();
      await root.delete(recursive: true);
    });
    await runtime.ready;
    await runtime.downloads.ready;
    final job = (await runtime.engine.list()).single;
    final done =
        await untilState(runtime.engine, job.jobId, JobState.succeeded);
    await runtime.downloads.refresh();
    expect((await runtime.engine.get(job.jobId)).toJson(), done.toJson());
    // Classic forgets it while Next runs.
    backend.present = false;
    await runtime.downloads.refresh();
    final seen = await runtime.engine.get(job.jobId);
    expect(seen.receipt!.details['sessionPresent'], false);
    expect(seen.receipt!.details.containsKey('dataDeleted'), isFalse);
    expect(seen.receipt!.details['observedMissingAt'], isNotNull);
    await runtime.downloads.refresh();
    expect((await runtime.engine.get(job.jobId)).toJson(), seen.toJson());
    // Forgotten while Next was closed: noticed on the next start.
    backend.present = true;
    await runtime.close();
    runtime = createRuntime();
    await runtime.ready;
    await runtime.downloads.refresh();
    final again = (await runtime.engine.list(type: 'download'))
        .where((j) => j.jobId != job.jobId)
        .single;
    await untilState(runtime.engine, again.jobId, JobState.succeeded);
    backend.present = false;
    await runtime.close();
    runtime = createRuntime();
    await runtime.ready;
    await runtime.downloads.ready;
    final restarted = await runtime.engine.get(again.jobId);
    expect(restarted.receipt!.details['sessionPresent'], false);
  });

  test('a qBittorrent that never answers holds back neither startup, nor local downloads, nor closing',
      () async {
    await HttpOverrides.runZoned(() async {
      final root = await Directory.systemTemp.createTemp('download-silent-');
      final silent = await SilentQbittorrent.start(root);
      final backend = FakeDownloadBackend(root)..present = true;
      final runtime = createCore(
          root: root,
          backend: backend,
          library: FakeDownloadLibrary(),
          isEnabled: () async => true,
          loadImportedKeys: () async => {});
      addTearDown(() => root.delete(recursive: true));
      await runtime.ready.timeout(startup);
      await runtime.downloads.ready.timeout(startup);
      expect(await runtime.engine.list(type: 'download'), hasLength(1));
      // It really is being waited for, and not a second time.
      await silent.asked.future.timeout(startup);
      await runtime.downloads.refresh().timeout(startup);
      await runtime.close().timeout(startup);
    }, createHttpClient: (context) => _RealHttp().createHttpClient(context));
  });

  test('a torrent session that does not open does not hold back startup',
      () async {
    final root = await Directory.systemTemp.createTemp('download-slow-disk-');
    final opened = Completer<void>();
    final backend = FakeDownloadBackend(root)
      ..present = true
      ..initializeGate = opened.future;
    final runtime = createCore(
        root: root,
        backend: backend,
        library: FakeDownloadLibrary(),
        isEnabled: () async => true,
        loadImportedKeys: () async => {});
    addTearDown(() async {
      if (!opened.isCompleted) opened.complete();
      await runtime.close();
      await root.delete(recursive: true);
    });
    await runtime.ready.timeout(startup);
    expect(await runtime.engine.list(type: 'download'), isEmpty);
    opened.complete();
    await runtime.downloads.ready.timeout(startup);
    expect(await runtime.engine.list(type: 'download'), hasLength(1));
  });

  test('a recovered qBittorrent download finds its backend already configured',
      () async {
    await HttpOverrides.runZoned(() async {
      final root = await Directory.systemTemp.createTemp('download-recover-');
      final silent = await SilentQbittorrent.start(root);
      NextCore createRuntime() => createCore(
          root: root,
          backend: FakeDownloadBackend(root),
          library: FakeDownloadLibrary(),
          isEnabled: () async => true,
          loadImportedKeys: () async => {});
      addTearDown(() => root.delete(recursive: true));
      var runtime = createRuntime();
      await runtime.ready.timeout(startup);
      final job = await runtime.engine.submit(
          type: 'download',
          title: 'Episode',
          input: testRequest.toJson(),
          details: {
            'backend': {'kind': 'qbittorrent', 'id': 'seedbox'}
          },
          phase: 'downloading');
      await silent.asked.future.timeout(startup);
      await closeWaiting(runtime, silent);
      runtime = createRuntime();
      await runtime.ready.timeout(startup);
      await runtime.downloads.ready.timeout(startup);
      final events = await runtime.media.service.store.database
          .query('job_events', where: 'job_id=?', whereArgs: [job.jobId]);
      final errors = [
        for (final row in events)
          ((jsonDecode(row['snapshot'] as String) as Map)['error']
              as Map?)?['message']
      ];
      expect(events.map((row) => row['kind']), contains('interrupted'));
      expect(errors.nonNulls, everyElement(isNot(contains('not configured'))));
      await closeWaiting(runtime, silent);
    }, createHttpClient: (context) => _RealHttp().createHttpClient(context));
  });
}

/// The test binding answers every request with 400; these tests need sockets.
final class _RealHttp extends HttpOverrides {}
