import 'dart:async';

import 'package:nipa_harness/nipa_harness.dart';

import 'media_service.dart';
import 'identity_store.dart' show decodeMediaJson, stableMediaId;
import 'metadata_provider.dart';
import 'scan_entries.dart';

List<JobExecutor> mediaExecutors(MediaService service) => [
      _ScanExecutor(service),
      _RefreshExecutor(service),
      _ProjectionExecutor(service)
    ];

final class _ProjectionExecutor implements JobExecutor {
  const _ProjectionExecutor(this.service);
  final MediaService service;
  @override
  String get type => 'media.project';
  @override
  Future<void> execute(JobContext context) => _run(context);
  @override
  Future<void> recover(JobContext context) => _run(context);
  Future<void> _run(JobContext context) async {
    final control = _Control(context);
    final fileId = context.job.input['fileId'] as String;
    if (await control.stop({'fileId': fileId, 'projectionVerified': false})) {
      return;
    }
    await context.running(phase: 'project');
    await service.mutate(() => service.projection.drain(fileId: fileId));
    if (await control.stop({'fileId': fileId, 'projectionVerified': false})) {
      return;
    }
    await context.markSideEffectCommitted();
    await context.report(phase: 'verify');
    if ((await service.store.pendingProjections(fileId: fileId)).isNotEmpty) {
      throw const Failure(
          FailureCode.unavailable, 'Projection remains pending.');
    }
    await context.succeed(JobReceipt(
        verification: VerificationLevel.verified,
        details: {'fileId': fileId, 'projectionVerified': true}));
  }
}

final class _Control {
  _Control(this.context) {
    stopped = context.job.cancelRequestedAt != null;
    context.stopRequested.then((_) {
      stopped = true;
      _cancelProbe();
    });
  }
  final JobContext context;
  bool stopped = false;
  Completer<void>? _activeProbe;

  void _cancelProbe() {
    final active = _activeProbe;
    if (active != null && !active.isCompleted) active.complete();
  }

  // Only the current file needs to observe cancellation. Keeping each probe
  // subscribed to the job would also retain its process until the scan ends.
  Future<JsonMap?> probe(MediaService service, String path) async {
    if (stopped) return null;
    final cancel = _activeProbe = Completer<void>();
    try {
      return await Future.any<JsonMap?>([
        service.probe(path, stopRequested: cancel.future),
        cancel.future.then((_) => null),
      ]).timeout(const Duration(seconds: 30), onTimeout: () {
        _cancelProbe();
        throw Failure(FailureCode.unavailable,
            'File probe timed out after 30 seconds: $path',
            details: {'stage': 'probe', 'path': path});
      });
    } finally {
      _activeProbe = null;
    }
  }

  Future<bool> stop(JsonMap details) async {
    if (!stopped) return false;
    final current = await context.snapshot();
    if (current.cancelRequestedAt != null) {
      await context.cancelled(JobReceipt(
          verification: VerificationLevel.acknowledged, details: details));
    }
    return true;
  }
}

final class _ScanExecutor implements JobExecutor {
  const _ScanExecutor(this.service);
  final MediaService service;
  @override
  String get type => 'media.scan';
  @override
  Future<void> execute(JobContext context) => _run(context);
  @override
  Future<void> recover(JobContext context) => _run(context);
  Future<void> _run(JobContext context) async {
    final control = _Control(context);
    if (await control.stop({'reason': 'scan_stopped'})) return;
    await context.running(phase: 'enumerate');
    final root = await service
        .authorizedPath(context.job.input['root'] as String, directory: true);
    final db = service.store.database;
    var discovered = (await db.rawQuery(
            'SELECT COUNT(*) AS n FROM media_scan_items WHERE job_id=?',
            [context.job.jobId]))
        .single['n'] as int;
    final reprobeAll = context.job.input['reprobe'] == 'all';
    // Carried by progress reports, so a resumed scan keeps its count.
    var reusedProbes = context.job.checkpoint['reusedProbes'] as int? ?? 0;
    // A file whose probe is reused is reported with the next file probed or
    // after a second, not one by one.
    final sinceReport = Stopwatch()..start();
    var progressBehind = false;
    Future<void> reportProgress() async {
      sinceReport.reset();
      progressBehind = false;
      await context.report(
          progress: JobProgress(completed: discovered, unit: 'files'),
          checkpoint: {'reusedProbes': reusedProbes});
    }

    // Receipts travel to Nipa's turns and across devices: list the first
    // [_listedScanFacts] of each kind and count the rest.
    final probeErrors = <JsonMap>[];
    final discFiles = <JsonMap>[];
    var failedProbes = 0;
    var discFileCount = 0;
    void noteDisc(String path, JsonMap? disc) {
      if (disc == null) return;
      discFileCount++;
      if (discFiles.length < _listedScanFacts) {
        discFiles.add({'path': path, 'disc': disc});
      }
    }

    // A directory that cannot be listed (on Windows one deeper than 259
    // characters, without the system's long path setting) is left out and
    // reported; the rest of the folder is still scanned.
    final unreadable = <String>[];
    var unreadableCount = 0;
    String? unreadableReason;
    {
      final batches = scanEntries(root, stopRequested: context.stopRequested,
          onListingError: (error) {
        unreadableCount++;
        if (unreadable.length < 5 && error.path != null) {
          unreadable.add(error.path!);
        }
        unreadableReason ??=
            'os error ${error.osError?.errorCode}: ${error.osError?.message ?? error.message}';
      });
      await for (final batch in batches) {
        for (var i = 0; i < batch.length; i++) {
          final entry = batch[i];
          if (entry.locator != null) continue;
          // Only the host can check links against the current permissions.
          try {
            final locator = await service.authorizedPath(entry.path);
            batch[i] = (
              path: entry.path,
              locator: locator,
              bytes: entry.bytes,
              modifiedAt: entry.modifiedAt,
              disc: entry.disc
            );
          } on Failure {
            // Leave it for the ordinary probe to report in the receipt.
          }
        }
        if (control.stopped) break;
        final (added, recorded) =
            await _recorded(context.job.jobId, batch, reprobeAll);
        discovered += added;
        reusedProbes += added;
        if (added > 0) {
          progressBehind = true;
          if (sinceReport.elapsed >= const Duration(seconds: 1)) {
            await reportProgress();
          }
        }
        for (final entry in batch) {
          if (control.stopped &&
              await control
                  .stop({'discovered': discovered, 'indexed': discovered})) {
            return;
          }
          final disc = entry.disc;
          if (recorded.contains(entry.locator)) {
            noteDisc(entry.path, disc);
            continue;
          }
          await context
              .report(phase: 'probe', details: {'currentPath': entry.path});
          // Race only read-only work. A cancelled/timed-out probe must never
          // resume later and write an index behind the task engine's back.
          final JsonMap? info;
          try {
            info = await control.probe(service, entry.path);
            if (await control
                .stop({'discovered': discovered, 'indexed': discovered})) {
              return;
            }
          } on Failure catch (error) {
            if (await control.stop({'indexed': discovered})) return;
            if (probeErrors.length < _listedScanFacts) {
              final message = error.message;
              probeErrors.add({
                'path': entry.path,
                'code': error.code.name,
                'message': message.length > 512
                    ? '${message.substring(0, 512)}…'
                    : message,
                if (disc != null) 'disc': disc,
              });
            }
            failedProbes++;
            continue;
          }
          if (info == null) return;
          final indexedInfo = info;
          final path = await service.authorizedPath(entry.path);
          await context.report(phase: 'index');
          final fileId = await service.mutate(() async {
            // Cancellation can also arrive while waiting for the mutation queue.
            if (control.stopped) return null;
            final id = await service.store
                .registerFile(path, indexedInfo, via: 'local_scan');
            await service.projection.drain(fileId: id);
            return id;
          });
          if (await control
              .stop({'discovered': discovered, 'indexed': discovered})) {
            return;
          }
          if (fileId == null) return;
          noteDisc(entry.path, disc);
          final file = await service.store.entity(fileId);
          discovered += await db.rawUpdate(
              'INSERT OR IGNORE INTO media_scan_items '
              '(job_id,file_id,file_revision) VALUES (?,?,?)',
              [context.job.jobId, fileId, file['revision']]);
          recorded.add(path);
          await context.markSideEffectCommitted();
          await reportProgress();
        }
      }
    }
    final items = await db.query('media_scan_items',
        columns: ['file_id'],
        where: 'job_id = ?',
        whereArgs: [context.job.jobId]);
    if (await control.stop({'indexed': items.length})) return;
    if (progressBehind) await reportProgress();
    final hasErrors = failedProbes > 0 || unreadableCount > 0;
    final outcome = !hasErrors
        ? 'success'
        : items.isEmpty
            ? 'failure'
            : 'partial';
    final receipt =
        JobReceipt(verification: VerificationLevel.verified, details: {
      'outcome': outcome,
      'indexed': items.length,
      'reusedProbes': reusedProbes,
      'failedProbes': failedProbes,
      if (probeErrors.isNotEmpty) 'probeErrors': probeErrors,
      if (failedProbes > probeErrors.length)
        'probeErrorsOmitted': failedProbes - probeErrors.length,
      if (discFiles.isNotEmpty) 'discFiles': discFiles,
      if (discFileCount > discFiles.length)
        'discFilesOmitted': discFileCount - discFiles.length,
      'fileIds': [for (final row in items) row['file_id']],
      if (unreadableCount > 0)
        'unreadableDirectories': {
          'count': unreadableCount,
          'examples': unreadable,
          'reason': unreadableReason,
        },
    });
    if (outcome == 'failure') {
      await context.fail(
          Failure(
              FailureCode.unavailable,
              'No files were indexed: $failedProbes probe failures, '
              '$unreadableCount unreadable directories. See the scan receipt.'),
          receipt);
    } else {
      await context.succeed(receipt);
    }
  }

  /// Check only files on this device. The insert and the recovery lookup run
  /// together so that a resumed scan and links to the same file count once.
  /// Matching both fields also excludes location-only probes. An explicit
  /// full scan skips reuse but still honours this job's existing checkpoints.
  Future<(int, Set<String>)> _recorded(
      String jobId, List<ScanEntry> entries, bool reprobeAll) async {
    final files = entries.where((e) => e.locator != null).toList();
    if (files.isEmpty) return (0, <String>{});
    final batch = service.store.database.batch();
    final owner = service.store.ownerDeviceId;
    if (!reprobeAll) {
      final values = List.filled(files.length, '(?,?,?)').join(',');
      // Start with the bounded list, then use the unique location index.
      // A reordered join can revisit every local file for every batch.
      batch.rawUpdate('''INSERT OR IGNORE INTO media_scan_items
            (job_id, file_id, file_revision)
          WITH scanned(locator, bytes, modified) AS (VALUES $values)
          SELECT ?, e.id, e.revision FROM scanned s
          CROSS JOIN media_locations l
          JOIN media_entities e ON e.id=l.file_id
          WHERE l.locator=s.locator AND l.source='local'
          AND l.owner_device_id=? AND l.available=1
          AND json_extract(e.attributes, '\$.probe.size')=s.bytes
          AND json_extract(e.attributes, '\$.probe.modifiedAt')=s.modified''', [
        for (final file in files) ...[
          file.locator,
          file.bytes,
          file.modifiedAt
        ],
        jobId,
        owner
      ]);
    }
    final marks = List.filled(files.length, '?').join(',');
    batch.rawQuery('''SELECT l.locator FROM media_locations l
        JOIN media_scan_items i ON i.file_id=l.file_id AND i.job_id=?
        WHERE l.source='local' AND l.owner_device_id=?
        AND l.locator IN ($marks)''',
        [jobId, owner, for (final file in files) file.locator]);
    final results = await batch.commit();
    return (
      reprobeAll ? 0 : results.first as int,
      {for (final row in results.last as List) row['locator'] as String}
    );
  }
}

const _listedScanFacts = 200;

final class _RefreshExecutor implements JobExecutor, JobReconciler {
  const _RefreshExecutor(this.service);
  final MediaService service;
  @override
  String get type => 'media.metadata.refresh';
  @override
  Future<void> execute(JobContext context) => _run(context);
  @override
  Future<void> recover(JobContext context) async {
    JobReceipt? receipt;
    try {
      receipt = await _storedResult(context.job);
    } on Failure catch (error) {
      if (error.code != FailureCode.conflict) rethrow;
    }
    if (receipt == null) return _run(context);
    await context.markSideEffectCommitted(
        checkpoint: {'snapshotId': receipt.details['snapshotId']});
    if (context.job.cancelRequestedAt != null) {
      await context.cancelled(receipt);
    } else {
      await context.succeed(receipt);
    }
  }

  Future<void> _run(JobContext context) async {
    final control = _Control(context);
    if (await control.stop({'refreshed': false})) return;
    await context.running(phase: 'fetch');
    final ref = ExternalRef.fromJson(
        Map<String, Object?>.from(context.job.input['ref'] as Map));
    final String id;
    if (context.job.checkpoint['snapshotId'] != null) {
      id = context.job.checkpoint['snapshotId'] as String;
    } else {
      final MetadataRecord record;
      try {
        final fetched = await Future.any<MetadataRecord?>([
          service
              .provider(ref.provider)
              .get(ref, language: context.job.input['language'] as String),
          context.stopRequested.then((_) => null),
        ]).timeout(const Duration(seconds: 60), onTimeout: () {
          throw const Failure(FailureCode.unavailable,
              'Metadata fetch timed out before persistence.');
        });
        if (await control.stop({'refreshed': false})) return;
        if (fetched == null) return;
        record = fetched;
      } on ProviderRetry catch (error) {
        if (await control.stop({'refreshed': false})) return;
        final retries = (context.job.checkpoint['retries'] as int?) ?? 0;
        if (retries >= 3) {
          throw Failure(FailureCode.unavailable,
              '${error.provider} retry budget exhausted: ${error.reason}');
        }
        await context.retryAt(
            error.at,
            Failure(
                FailureCode.unavailable, '${error.provider}: ${error.reason}',
                retryable: true),
            checkpoint: {'retries': retries + 1});
        return;
      }
      if (await control.stop({'refreshed': false})) return;
      await context.report(phase: 'persist');
      id = await service.store.saveSnapshot(record,
          onCommitted: (snapshotId) async {
        await context
            .markSideEffectCommitted(checkpoint: {'snapshotId': snapshotId});
        await context.report(phase: 'notify');
      }, onNotificationError: (error) async {
        await context.report(details: {
          ...context.job.details,
          'notificationStatus': 'unconfirmed',
          'notificationError': error is TimeoutException
              ? 'notification_timeout'
              : 'notification_failed',
          'metadataCommitted': true,
        });
      });
    }
    await context.report(phase: 'verify');
    await context.succeed(await _verify(context.job, id));
  }

  @override
  Future<JobReceipt> reconcile(Job job) async {
    if (service.engine.isActive(job.jobId) &&
        !{'notify', 'verify'}.contains(job.phase)) {
      throw const Failure(FailureCode.conflict,
          'Executor may still fetch or persist data; it cannot be detached safely.');
    }
    return _storedResult(job);
  }

  Future<JobReceipt> _storedResult(Job job) async {
    final known = job.checkpoint['snapshotId'] as String?;
    if (known != null) return _verify(job, known, reconciled: true);
    // Older jobs did not checkpoint until notification delivery returned.
    // Verify the requested result (ref, language, time, detail acquisition),
    // without claiming which invocation produced a matching snapshot.
    final rows = await service.store.database.query('media_snapshots',
        columns: ['id'],
        where: 'object_id=? AND language=? AND fetched_at>=? '
            r"AND json_extract(fields, '$.acquisition.kind')='detail'",
        whereArgs: [
          stableMediaId('object', job.input['ref'] as Map),
          job.input['language'],
          job.createdAt.toUtc().toIso8601String()
        ],
        orderBy: 'fetched_at DESC',
        limit: 1);
    if (rows.isEmpty) {
      throw const Failure(FailureCode.conflict,
          'No persisted detail snapshot satisfies this refresh; task left unchanged.');
    }
    return _verify(job, rows.single['id'] as String, reconciled: true);
  }

  Future<JobReceipt> _verify(Job job, String id,
      {bool reconciled = false}) async {
    final rows = await service.store.database
        .query('media_snapshots', where: 'id = ?', whereArgs: [id]);
    if (rows.length != 1) {
      throw const Failure(
          FailureCode.conflict, 'Metadata snapshot readback failed.');
    }
    final row = rows.single;
    final fields = decodeMediaJson(row['fields']);
    final fetchedAt = DateTime.tryParse(row['fetched_at'] as String);
    if (stableMediaId('object', fields['ref'] as Map) !=
            stableMediaId('object', job.input['ref'] as Map) ||
        row['language'] != job.input['language'] ||
        fetchedAt == null ||
        fetchedAt.isBefore(job.createdAt)) {
      throw const Failure(
          FailureCode.conflict, 'Snapshot does not satisfy this refresh.');
    }
    return JobReceipt(verification: VerificationLevel.verified, details: {
      'snapshotId': id,
      'refreshed': true,
      'ref': job.input['ref'],
      'acquisition': fields['acquisition'],
      'childrenRefreshed': false,
      'identityChanged': false,
      'userOverridesPreserved': true,
      if (job.details['notificationStatus'] != null)
        'notificationStatus': job.details['notificationStatus'],
      if (reconciled) ...{
        'reconciledFromStoredSnapshot': true,
        'originalExecutionCompletionProven': false,
        'notificationStatus': 'unconfirmed',
        'operationReexecuted': false,
      },
    });
  }
}
