import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipa_harness/nipa_harness.dart';
import 'package:nipaplay/constants/settings_keys.dart';
import 'package:nipaplay/next/downloads/builtin_download_backend.dart';
import 'package:nipaplay/next/downloads/download_backend.dart';
import 'package:nipaplay/next/downloads/download_runtime.dart';
import 'package:nipaplay/services/torrent_download_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../packages/nipa_harness/test/task_support.dart';
import 'download_test_support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bt-policy-');
    SharedPreferences.setMockInitialValues(
        {SettingsKeys.torrentDownloadDirectory: root.path});
  });
  tearDown(() async => root.delete(recursive: true));

  TorrentDownloadService service(Future<void> Function(String) init) =>
      TorrentDownloadService.forTesting(
          isIos: () => false,
          getDownloadsDirectory: () async => root,
          directoryExists: (_) async => true,
          initializeSession: init);

  Future<DownloadRuntime> start(DownloadBackend backend,
      {bool enabled = true}) async {
    final runtime = DownloadRuntime(
        backend: backend,
        library: FakeDownloadLibrary(),
        isEnabled: () async => true,
        loadImportedKeys: () async => {},
        supportsDownloads: true);
    final engine = TaskEngine(
        store: MemoryJobStore(),
        ownerDeviceId: 'local',
        executors: [runtime.executor]);
    runtime.attach(engine, root);
    await runtime.updateAdmission(setting: enabled);
    await engine.start();
    await runtime.start();
    addTearDown(() async {
      await runtime.stop();
      await engine.close();
      runtime.dispose();
    });
    return runtime;
  }

  test(
      'cold observation and Classic list do not initialize or remove builtin sessions',
      () async {
    var calls = 0;
    final local = service((_) async {
      calls++;
    });
    final runtime = await start(BuiltinDownloadBackend(local));
    expect(await local.listTasks(), isEmpty);
    await runtime.refresh();
    expect((await runtime.engineStatus()).first['sessionInitialized'], false);
    expect(calls, 0);
    await runtime.updateAdmission(setting: false);
    await expectLater(local.initialize(), throwsStateError);
    await expectLater(
        runtime.downloads.add(testRequest), throwsA(isA<Failure>()));
    expect(calls, 0);
  });

  test(
      'disable invalidates initialization but seeding changes preserve a live session',
      () async {
    var calls = 0;
    final entered = Completer<void>(), release = Completer<void>();
    final local = service((_) async {
      if (++calls == 1) {
        entered.complete();
        await release.future;
      }
    });
    await local.configure(enabled: true, seedAfterCompletion: false);
    final pending = expectLater(local.initialize(), throwsStateError);
    await entered.future;
    await local.configure(enabled: false, seedAfterCompletion: false);
    await local.configure(enabled: true, seedAfterCompletion: false);
    release.complete();
    await pending;
    expect(local.sessionInitialized, false);
    await local.initialize();
    expect(local.sessionInitialized, true);
    await local.configure(enabled: true, seedAfterCompletion: true);
    expect(local.sessionInitialized, true);
    await local.configure(enabled: true, seedAfterCompletion: false);
    await local.initialize();
    expect(calls, 2);
  });

  test('seeding changes do not restart a pending initialization', () async {
    final entered = Completer<void>(), release = Completer<void>();
    var calls = 0;
    final local = service((_) async {
      calls++;
      entered.complete();
      await release.future;
    });
    await local.configure(enabled: true, seedAfterCompletion: false);
    final init = local.initialize();
    await entered.future;
    await local.configure(enabled: true, seedAfterCompletion: true);
    release.complete();
    await init;
    await local.initialize();
    expect(local.sessionInitialized, true);
    expect(calls, 1);
  });

  test('both seeding transitions keep the same running download', () async {
    final local = FakeDownloadBackend(root);
    final runtime = await start(local);
    final job = await runtime.downloads.add(testRequest);
    await local.addEntered.future;
    for (final seed in [true, false]) {
      await runtime.updateAdmission(seedAfterCompletion: seed);
      expect((await runtime.engine.get(job.jobId)).state, JobState.running);
      expect(local.pauses, 0);
      expect(local.resumes, 0);
      expect(local.initializations, 1);
      expect(local.additions, 1);
    }
    await runtime.downloads.pause(job.jobId);
  });

  test('disabling pauses only local work and leaves HTTP and Seedbox admitted',
      () async {
    final local = FakeDownloadBackend(root);
    final runtime = await start(local);
    final job = await runtime.downloads.add(testRequest);
    await local.addEntered.future;
    await runtime.updateAdmission(setting: false);
    await runtime.executor.quiesce(job.jobId);
    expect((await runtime.engine.get(job.jobId)).state, JobState.paused);
    await expectLater(
        runtime.downloads.resume(job.jobId), throwsA(isA<Failure>()));
    for (final kind in ['http', 'qbittorrent']) {
      final ref = DownloadBackendRef(kind: kind, id: 'test');
      final remote = FakeDownloadBackend(root, reference: ref);
      runtime.downloads.backends.register(remote);
      final other = await runtime.downloads.add(testRequest, backend: ref);
      await remote.addEntered.future.timeout(const Duration(seconds: 2));
      await runtime.downloads.pause(other.jobId);
    }
    await runtime.updateAdmission(setting: true);
    expect((await runtime.engine.get(job.jobId)).state, JobState.paused);
    expect(local.resumes, 0);
  });

  test('standalone initialization honors a disabled persisted setting',
      () async {
    SharedPreferences.setMockInitialValues({
      SettingsKeys.torrentDownloadDirectory: root.path,
      SettingsKeys.downloaderEnabled: false,
    });
    var calls = 0;
    final local = service((_) async {
      calls++;
    });
    await expectLater(local.initialize(), throwsStateError);
    expect(await local.listTasks(), isEmpty);
    expect(calls, 0);
  });

  test('a complete paused torrent verifies and imports without resuming',
      () async {
    final local = FakeDownloadBackend(root)
      ..present = true
      ..paused = true;
    await local.finish();
    final runtime = await start(local);
    final job = (await runtime.engine.list()).single;
    final done =
        await untilState(runtime.engine, job.jobId, JobState.succeeded);
    expect(done.receipt!.details['paused'], true);
    expect(done.receipt!.details['downloadComplete'], true);
    expect(local.resumes, 0);
    expect(local.additions, 0);
  });

  test('disable stops an in-flight add, reopening does not repeat it',
      () async {
    final local = FakeDownloadBackend(root)..stopAddBeforeCommit = true;
    final runtime = await start(local);
    final job = await runtime.downloads.add(testRequest);
    await local.addEntered.future;
    await Future.wait([
      runtime.updateAdmission(seedAfterCompletion: true),
      runtime.updateAdmission(setting: false),
      runtime.updateAdmission(setting: true),
    ]);
    await runtime.executor.quiesce(job.jobId);
    expect((await runtime.engine.get(job.jobId)).state, JobState.paused);
    expect(local.initializations, 1);
    expect(local.additions, 0);
  });
}
