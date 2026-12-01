import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipa_harness/nipa_harness.dart';
import 'package:nipaplay/next/capabilities/download_capability.dart';
import 'package:nipaplay/next/downloads/download_backend.dart';
import 'package:nipaplay/next/downloads/download_executor.dart';
import 'package:nipaplay/next/downloads/download_service.dart';
import 'package:nipaplay/next/downloads/download_source.dart';
import 'package:nipaplay/next/downloads/settle.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../packages/nipa_harness/test/task_support.dart';
import 'download_test_support.dart';

/// Like qBittorrent: stop and delete are answered at once and take effect a
/// few reads later.
final class _LaggingBackend implements DownloadBackend {
  _LaggingBackend(this.inner);
  final FakeDownloadBackend inner;

  /// Reads after a pause that still report the torrent running.
  int pauseLag = 0;

  /// Size reads after a delete that still find the data on disk.
  int deleteLag = 0;
  int _pauseReadsLeft = 0, _deleteReadsLeft = 0;
  int readsAfterPause = 0, sizeReadsAfterDelete = 0;
  final _lingering = <String, List<int>>{};

  @override
  DownloadBackendRef get reference => inner.reference;
  @override
  String? get credentialRef => inner.credentialRef;
  @override
  Future<void> initialize() => inner.initialize();
  @override
  Future<List<DownloadSnapshot>> list() => inner.list();
  @override
  Future<DownloadSnapshot> add(DownloadRequest request,
          {Future<void>? stopRequested}) =>
      inner.add(request, stopRequested: stopRequested);
  @override
  Future<void> resume(String handle) => inner.resume(handle);
  @override
  Future<void> remove(String handle) => inner.remove(handle);

  @override
  Future<void> pause(String handle) async {
    await inner.pause(handle);
    if (pauseLag > 0) {
      inner.paused = false;
      _pauseReadsLeft = pauseLag;
    }
  }

  @override
  Future<DownloadSnapshot> read(String handle) async {
    if (_pauseReadsLeft > 0) {
      readsAfterPause++;
      _pauseReadsLeft--;
      if (_pauseReadsLeft == 0) inner.paused = true;
    }
    return inner.read(handle);
  }

  @override
  Future<void> delete(String handle) async {
    final files = inner.snapshot.files;
    final kept = <String, List<int>>{
      for (final file in files)
        if (await File(file.location.path).exists())
          file.location.path: await File(file.location.path).readAsBytes()
    };
    await inner.delete(handle);
    if (deleteLag > 0) {
      for (final entry in kept.entries) {
        await File(entry.key).writeAsBytes(entry.value);
      }
      _lingering.addAll(kept);
      _deleteReadsLeft = deleteLag;
    }
  }

  @override
  Future<int?> readSize(DownloadFile file) async {
    if (_deleteReadsLeft > 0) {
      sizeReadsAfterDelete++;
      _deleteReadsLeft--;
      if (_deleteReadsLeft == 0) {
        for (final path in _lingering.keys) {
          final lingering = File(path);
          if (await lingering.exists()) await lingering.delete();
        }
        _lingering.clear();
      }
    }
    return inner.readSize(file);
  }
}

void main() {
  group('SettlePolicy', () {
    test('re-reads until the value settles', () async {
      var reads = 0;
      final value = await const SettlePolicy(
              interval: Duration(milliseconds: 1),
              timeout: Duration(seconds: 5))
          .until(() async => ++reads, (int n) => n >= 4);
      expect(value, 4);
      expect(reads, 4);
    });

    test('a value that is settled at once is read once', () async {
      var reads = 0;
      final value = await const SettlePolicy()
          .until(() async => ++reads, (int n) => true);
      expect(value, 1);
    });

    test('returns the last value read when the timeout passes', () async {
      var reads = 0;
      final value = await const SettlePolicy(
              interval: Duration(milliseconds: 5),
              timeout: Duration(milliseconds: 40))
          .until(() async => ++reads, (int n) => false);
      expect(value, reads);
      expect(reads, greaterThan(1));
    });
  });

  group('a backend that stops and deletes asynchronously', () {
    late Directory root;
    late FakeDownloadBackend fake;
    late _LaggingBackend backend;
    late DownloadExecutor executor;
    late TaskEngine engine;
    late DownloadService downloads;
    const settle = SettlePolicy(
        interval: Duration(milliseconds: 5), timeout: Duration(seconds: 3));

    setUp(() async {
      sqfliteFfiInit();
      root = await Directory.systemTemp.createTemp('next-download-settle-');
      fake = FakeDownloadBackend(root);
      backend = _LaggingBackend(fake);
      final backends = DownloadBackends([backend]);
      final library = FakeDownloadLibrary()..identify = false;
      executor = DownloadExecutor(
          backends: backends,
          library: library,
          isEnabled: () async => true,
          pollInterval: const Duration(milliseconds: 10),
          settle: settle);
      engine = TaskEngine(
          store: MemoryJobStore(),
          ownerDeviceId: 'device-test',
          executors: [executor]);
      executor.engine = engine;
      downloads = DownloadService(
          engine: engine,
          executor: executor,
          backends: backends,
          library: library,
          settle: settle);
      await engine.start();
    });
    tearDown(() async {
      final jobs = await engine.list();
      await engine.close();
      for (final job in jobs) {
        await executor.quiesce(job.jobId);
      }
      await root.delete(recursive: true);
    });

    Future<Job> downloading() async {
      final job = await downloads.add(testRequest);
      var current = await engine.get(job.jobId);
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (current.phase != 'downloading' || current.revision < 3) {
        if (DateTime.now().isAfter(deadline)) {
          fail('Expected phase downloading; ${current.toJson()}');
        }
        current = await engine.wait(job.jobId,
            afterRevision: current.revision,
            timeout: const Duration(milliseconds: 20));
      }
      return current;
    }

    test('download.add says a source is a string, not an object', () async {
      final harness = Harness([
        DownloadCapability(
            downloads: downloads,
            sources: DownloadSources(Directory('${root.path}/metadata')))
      ]);
      final spec = harness.lookup('download.add')!.spec;
      expect(spec.description, contains('source (a string)'));
      expect(spec.description, contains('sources (an array of strings)'));
      final outcome = await harness.invokeJson(
          'download.add',
          {
            'source': {'uri': testRequest.source, 'backend': 'builtin'}
          },
          Invocation(origin: 'test'));
      expect(outcome, isA<Failed>());
      final failure = (outcome as Failed).failure;
      expect(failure.code, FailureCode.invalidInput);
      expect(failure.violations.map((v) => v.toJson()),
          contains(equals({'path': '/source', 'message': 'Expected a string.'})));
      expect(fake.additions, 0);
    });

    test('cancelling waits for the torrent to report itself stopped',
        () async {
      final job = await downloading();
      backend.pauseLag = 3;
      await downloads.remove(job.jobId);
      final removed = await engine.get(job.jobId);
      expect(removed.state, JobState.cancelled, reason: '${removed.toJson()}');
      expect(removed.receipt!.details['reason'], 'cancelled_incomplete');
      expect(backend.readsAfterPause, 3);
      expect(fake.removals, 1);
    });

    test('deleting waits for the data to disappear', () async {
      final job = await downloading();
      await File(fake.video.location.path).writeAsString('part');
      backend.deleteLag = 3;
      final removed = await downloads.remove(job.jobId, deleteData: true);
      expect(removed.state, JobState.cancelled, reason: '${removed.toJson()}');
      expect(fake.deletions, 1);
      expect(backend.sizeReadsAfterDelete, 3);
      expect(await File(fake.video.location.path).exists(), isFalse);
    });
  });

  test('reading another kind of job as a download names its type and task.get',
      () async {
    sqfliteFfiInit();
    final sync = FakeExecutor(
        type: 'media.sources.sync',
        onExecute: (context) => context.succeed(verified()));
    final library = FakeDownloadLibrary();
    final backends = DownloadBackends([]);
    final executor = DownloadExecutor(
        backends: backends, library: library, isEnabled: () async => true);
    final engine = TaskEngine(
        store: MemoryJobStore(),
        ownerDeviceId: 'device-test',
        executors: [executor, sync]);
    executor.engine = engine;
    await engine.start();
    addTearDown(engine.close);
    final downloads = DownloadService(
        engine: engine,
        executor: executor,
        backends: backends,
        library: library);
    final job = await engine.submit(type: 'media.sources.sync', title: 'Sync');
    await expectLater(
        downloads.read(job.jobId),
        throwsA(isA<Failure>()
            .having((f) => f.code, 'code', FailureCode.invalidInput)
            .having(
                (f) => f.message,
                'message',
                allOf(contains(job.jobId), contains('media.sources.sync'),
                    contains('task.get')))));
  });
}
