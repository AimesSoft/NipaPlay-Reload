import 'dart:async';
import 'dart:io';

import 'package:nipa_harness/nipa_harness.dart';

import 'download_backend.dart';
import 'download_paths.dart';

final class DownloadExecutor implements JobExecutor {
  DownloadExecutor(
      {required this.backends,
      required this.library,
      required this.isEnabled,
      this.otherBackendsEnabled,
      this.pollInterval = const Duration(seconds: 5),
      this.importRetryDelay = const Duration(minutes: 1),
      this.stallAfter = const Duration(minutes: 5)});
  final DownloadBackends backends;
  final DownloadLibrary library;
  final Future<bool> Function() isEnabled;
  final bool Function()? otherBackendsEnabled;
  Future<bool> enabledFor(DownloadBackendRef? ref) async =>
      (ref?.kind ?? 'builtin') == 'builtin'
          ? await isEnabled()
          : otherBackendsEnabled?.call() ?? true;

  Future<void> requireEnabled(DownloadBackendRef ref) async {
    if (!await enabledFor(ref)) {
      throw const Failure(FailureCode.unavailable, 'Downloader is disabled.');
    }
  }

  final _builtinWorkers = <String>{};
  Future<void> pauseBuiltinWorkers() async {
    for (final id in _builtinWorkers.toList()) {
      try {
        await engine.pause(id);
      } on Failure catch (failure) {
        if (failure.code != FailureCode.conflict) rethrow;
      }
    }
  }

  final Duration pollInterval, importRetryDelay;

  /// How long a download goes without a new byte before that is a fact
  /// worth telling whoever started it.
  final Duration stallAfter;
  late TaskEngine engine;
  final Map<String, Completer<void>> _workers = {};
  @override
  String get type => 'download';

  Future<void> quiesce(String jobId) async {
    await _workers[jobId]?.future;
  }

  @override
  Future<void> execute(JobContext context) => _run(context);
  @override
  Future<void> recover(JobContext context) => _run(context);

  Future<void> _run(JobContext context) async {
    final done = Completer<void>();
    _workers[context.job.jobId] = done;
    var stopped = false;
    // True while the engine is being asked to add the download: it has not
    // produced metadata, so a failure here is time without any byte.
    var adding = false;
    unawaited(context.stopRequested.then((_) => stopped = true));
    DownloadSnapshot? task;
    final files = <JsonMap>[];
    try {
      final ref = DownloadBackendRef.ofJob(context.job);
      if (ref.kind == 'builtin') _builtinWorkers.add(context.job.jobId);
      if (!await enabledFor(ref)) {
        if (context.job.cancelRequestedAt != null) {
          await context.cancelled(JobReceipt(
              verification: VerificationLevel.unverified,
              details: {
                'files': context.job.checkpoint['files'] ?? [],
                'reason': 'backend_disabled'
              }));
        } else if (!stopped) {
          await engine.pause(context.job.jobId);
        }
        return;
      }
      if (stopped && context.job.cancelRequestedAt == null) return;
      final backend = backends.resolve(ref);
      // Cancellation must not open a cold local session to inspect it.
      if (ref.kind != 'builtin' || context.job.cancelRequestedAt == null) {
        await backend.initialize();
      }
      if (stopped && context.job.cancelRequestedAt == null) return;
      if (backend is SessionDownloadBackend &&
          !(backend as SessionDownloadBackend).sessionInitialized &&
          context.job.cancelRequestedAt != null) {
        await context.cancelled(JobReceipt(
            verification: VerificationLevel.unverified,
            details: {
              'files': context.job.checkpoint['files'] ?? [],
              'reason': 'session_cold'
            }));
        return;
      }
      final request = DownloadRequest.fromJson(context.job.input);
      final matches = (await backend.list())
          .where((task) => task.infoHash == request.infoHash);
      if (matches.isNotEmpty) task = await backend.read(matches.single.handle);
      if (task != null && !stopped && backend is RecoverableDownloadBackend) {
        (backend as RecoverableDownloadBackend).recoverTransfer(task.handle);
      }
      if (task == null) {
        if (context.job.cancelRequestedAt != null) {
          if (context.job.sideEffectCommitted) {
            await context.cancelled(
                JobReceipt(verification: VerificationLevel.verified, details: {
              'files': await _readRemovedFiles(backend, context.job),
              'reason': 'removed',
              'sessionPresent': false
            }));
          } else {
            await context.cancelled(JobReceipt(
                verification: VerificationLevel.unverified,
                details: {'files': [], 'reason': 'cancelled_before_add'}));
          }
          return;
        }
        if (context.job.sideEffectCommitted ||
            context.job.input['adopted'] == true) {
          await context.fail(
              const Failure(FailureCode.notFound,
                  'Download is absent from its backend session.'),
              JobReceipt(
                  verification: VerificationLevel.unverified,
                  details: {'files': [], 'reason': 'session_missing'}));
          return;
        }
        if (stopped) return;
        adding = true;
        task = await backend.add(request, stopRequested: context.stopRequested);
        adding = false;
      }
      // A crash between native add and this checkpoint is reconciled by hash.
      if (!stopped || context.job.cancelRequestedAt != null) {
        await context.markSideEffectCommitted(checkpoint: {
          ...context.job.checkpoint,
          'completedFiles': context.job.checkpoint['completedFiles'] ??
              context.job.input['completedFiles'] ??
              [],
          'infoHash': task.infoHash,
          'handle': task.handle,
          'output': task.output.path,
          'files': [
            for (final file in task.files)
              {
                'path': file.location.path,
                'expectedSize': file.expectedSize,
                'local': file.location.isLocal,
                'included': file.included,
              }
          ],
        });
      }
      if (!stopped) {
        await context.report(details: {
          ...context.job.details,
          'downloadTitle': task.title,
        });
        await _noteMetadata(context);
      }
      while (true) {
        if (stopped) {
          if (context.job.cancelRequestedAt == null) {
            // Pause retires this context. Native operations must also stop.
            if (context.job.state == JobState.paused && !task!.paused) {
              await backend.pause(task.handle);
            }
            return;
          }
          await _finishCancelled(context, backend, task!, files,
              reason: task.finished
                  ? 'cancelled_before_import'
                  : 'cancelled_incomplete');
          return;
        }
        task = await backend.read(task!.handle);
        if (task.failure case final failure?) {
          await _verify(backend, task, files, requireComplete: false);
          await context.fail(
              failure,
              JobReceipt(verification: VerificationLevel.unverified, details: {
                'files': files,
                'reason': failure.message,
                if (task.checksum != null) 'checksum': task.checksum,
              }));
          return;
        }
        if (task.error != null && task.error!.isNotEmpty) {
          if (context.job.state == JobState.interrupted) {
            await context.running();
          }
          await context.retryAt(DateTime.now().toUtc().add(importRetryDelay),
              Failure(FailureCode.unavailable, task.error!, retryable: true));
          return;
        }
        if (task.paused && !task.finished && !stopped) {
          await engine.pause(context.job.jobId);
          return;
        }
        if (context.job.state == JobState.interrupted) await context.running();
        await _completedFiles(context, backend, task);
        if (stopped) continue;
        if (task.finished) break;
        await _noteStall(context, task);
        await context.report(
            phase: 'downloading',
            details: {
              ...context.job.details,
              'downloadTitle': task.title,
              'downloadBytesPerSecond': task.downloadSpeedBytesPerSecond,
            },
            progress: JobProgress(
                completed: task.completed,
                total: task.total > 0 ? task.total : null,
                unit: 'bytes'));
        await Future.any(
            [Future<void>.delayed(pollInterval), context.stopRequested]);
      }
      await context.report(
          phase: 'verifying',
          progress: JobProgress(
              completed: 0, total: task.files.length, unit: 'files'));
      final valid = await _verify(backend, task, files, requireComplete: true);
      if (stopped && context.job.cancelRequestedAt == null) return;
      if (context.job.cancelRequestedAt != null) {
        await _finishCancelled(context, backend, task, files,
            reason: 'cancelled_before_import');
        return;
      }
      await context.report(
          progress: JobProgress(
              completed: files.length, total: files.length, unit: 'files'));
      if (!valid) {
        const error = Failure(FailureCode.conflict,
            'Completed download files are missing or have incorrect sizes.',
            retryable: true);
        await context.retryAt(
            DateTime.now().toUtc().add(importRetryDelay), error,
            checkpoint: {...context.job.checkpoint, 'files': files});
        return;
      }
      final key = task.importKey;
      final autoImport = await library.enabled;
      final alreadyImported = await library.wasImported(key);
      final localVideos = task.files
          .where((f) => f.included && f.isVideo && f.location.isLocal)
          .toList();
      for (final file in files) {
        final match =
            task.files.singleWhere((f) => f.location.path == file['path']);
        final media = match.included && match.location.isLocal && match.isVideo
            ? await library.lookup(match.location.path)
            : null;
        file['imported'] = media != null;
        if (media != null) file['media'] = media;
        if (media == null) {
          file['reason'] = !match.included
              ? 'not_selected'
              : !match.isVideo
                  ? 'not_video'
                  : !match.location.isLocal
                      ? 'requires_transfer'
                      : alreadyImported
                          ? 'previous_import_record_missing'
                          : !autoImport
                              ? 'auto_import_disabled'
                              : 'not_identified';
        }
        if (media == null &&
            match.included &&
            match.isVideo &&
            match.location.isLocal) {
          file['identificationPending'] = true;
        } else if (media?['identificationPending'] == true) {
          file['identificationPending'] = true;
          file['reason'] = 'not_identified';
        }
      }
      if (stopped && context.job.cancelRequestedAt == null) return;
      if (autoImport && localVideos.isNotEmpty && !alreadyImported) {
        if (context.job.cancelRequestedAt != null) {
          await _finishCancelled(context, backend, task, files,
              reason: 'cancelled_before_import');
          return;
        }
        await context.report(
            phase: 'importing',
            progress: JobProgress(
                completed: 0, total: localVideos.length, unit: 'files'));
        final pending = <DownloadFile>[];
        for (final f in localVideos) {
          final index = task.files.indexOf(f);
          if (!await library.wasImported('${task.importKey}:file:$index') &&
              (files.singleWhere((row) => row['path'] == f.location.path)[
                          'imported'] !=
                      true ||
                  (files.singleWhere(
                              (row) => row['path'] == f.location.path)['media']
                          as Map?)?['classicScanPending'] ==
                      true)) {
            pending.add(f);
          }
        }
        if (pending.isNotEmpty) {
          if (context.job.cancelRequestedAt != null) {
            await _finishCancelled(context, backend, task, files,
                reason: 'cancelled_before_import');
            return;
          }
          if (library.isBusy) {
            await context.retryAt(
                DateTime.now().toUtc().add(pollInterval),
                const Failure(FailureCode.unavailable, 'Media scanner is busy.',
                    retryable: true));
            return;
          }
          await library.importFiles(
              pending.map((f) => f.location.path).toList(), task.output.path);
          for (final file in files) {
            if (localVideos
                .any((video) => video.location.path == file['path'])) {
              final media = await library.lookup(file['path'] as String);
              file['imported'] = media != null;
              if (media != null) {
                file['media'] = media;
                if (media['identificationPending'] == true) {
                  file['identificationPending'] = true;
                  file['reason'] = 'not_identified';
                } else {
                  file.remove('reason');
                  file.remove('identificationPending');
                }
              }
            }
          }
        }
        if (stopped && context.job.cancelRequestedAt == null) return;
        final imported = files.where((row) => row['imported'] == true).length;
        await context.report(
            progress: JobProgress(
                completed: imported, total: localVideos.length, unit: 'files'));
        if (context.job.cancelRequestedAt == null) {
          await library.markImported(key);
        }
      } else if (autoImport &&
          task.output.isLocal &&
          localVideos.isEmpty &&
          context.job.cancelRequestedAt == null) {
        await library.markImported(key);
      }
      if (stopped && context.job.cancelRequestedAt == null) return;
      if (context.job.cancelRequestedAt != null) {
        await _finishCancelled(context, backend, task, files);
        return;
      }
      await context.succeed(_receipt(task, files));
    } on FileSystemException catch (error) {
      if (stopped && context.job.cancelRequestedAt == null) return;
      final failure =
          Failure(FailureCode.unavailable, error.toString(), retryable: true);
      if (context.job.cancelRequestedAt != null) {
        await context.fail(
            failure,
            JobReceipt(
                verification: VerificationLevel.unverified,
                details: {'files': files, 'reason': error.toString()}));
      } else {
        await context.retryAt(
            DateTime.now().toUtc().add(importRetryDelay), failure,
            checkpoint: {...context.job.checkpoint, 'files': files});
      }
    } on DownloadAddStopped {
      if (context.job.cancelRequestedAt != null) {
        await context.cancelled(JobReceipt(
            verification: VerificationLevel.unverified,
            details: {'files': [], 'reason': 'cancelled_before_add'}));
      }
    } on Failure catch (failure) {
      if (stopped && context.job.cancelRequestedAt == null) return;
      if (failure.code == FailureCode.unavailable &&
          failure.retryable &&
          context.job.cancelRequestedAt == null) {
        await context.retryAt(
            DateTime.now().toUtc().add(importRetryDelay), failure,
            checkpoint: adding ? _stallBeforeMetadata(context, failure) : null);
      } else {
        await context.fail(
            failure,
            JobReceipt(
                verification: VerificationLevel.unverified,
                details: {'files': files, 'reason': failure.message}));
      }
    } finally {
      _builtinWorkers.remove(context.job.jobId);
      _workers.remove(context.job.jobId);
      done.complete();
    }
  }

  Future<void> _completedFiles(JobContext context, DownloadBackend backend,
      DownloadSnapshot task) async {
    final completed = (context.job.checkpoint['completedFiles'] as List? ?? [])
        .cast<JsonMap>()
        .toList();
    for (var index = 0; index < task.files.length; index++) {
      final file = task.files[index];
      if (!file.included ||
          !file.complete ||
          completed.any((row) => row['index'] == index)) {
        continue;
      }
      if (file.location.isLocal) {
        await checkedDownloadPath(task.output.path, file.location.path);
      }
      final size = await backend.readSize(file);
      if (size != file.expectedSize) continue;
      final scanKey = '${task.importKey}:file:$index';
      if (file.isVideo &&
          file.location.isLocal &&
          await library.enabled &&
          !await library.wasImported(scanKey)) {
        if (library.isBusy) continue;
        await library.importFiles([file.location.path], task.output.path);
        await library.markImported(scanKey);
      }
      final media = file.isVideo && file.location.isLocal
          ? await library.lookup(file.location.path)
          : null;
      completed.add({
        'objectId': '${context.job.jobId}:$index',
        'jobId': context.job.jobId,
        'index': index,
        'path': file.location.path,
        if (file.location.isLocal)
          'canonicalPath':
              await File(file.location.path).resolveSymbolicLinks(),
        'expectedSize': file.expectedSize,
        'actualSize': size,
        'completedBytes': file.completedBytes,
        'complete': true,
        'verification': 'verified',
        'local': file.location.isLocal,
        'included': file.included,
        'isVideo': file.isVideo,
        'imported': media != null,
        if (media != null) 'media': media,
        if (file.isVideo &&
            (media == null || media['identificationPending'] == true))
          'identificationPending': true,
        'completedAt': DateTime.now().toUtc().toIso8601String(),
      });
      // Persist before task observers publish the file event. Recovery reads this fact.
      await context.report(checkpoint: {
        ...context.job.checkpoint,
        'completedFiles': completed.toList(),
      });
    }
  }

  /// Each stretch without progress is recorded once, with what the engine
  /// saw; it closes when a byte is seen after it began. Time without
  /// progress restarts with the process, so only an observed byte closes it.
  Future<void> _noteStall(JobContext context, DownloadSnapshot task) async {
    final health = task.health;
    final seconds = health?['secondsWithoutProgress'];
    if (seconds is! int) return;
    final stalls = [
      for (final s in context.job.checkpoint['stalls'] as List? ?? [])
        Map<String, Object?>.from(s as Map)
    ];
    final open =
        stalls.lastOrNull?['resumedAt'] == null ? stalls.lastOrNull : null;
    final now = DateTime.now().toUtc();
    if (open != null) {
      final progressAt = health!['lastProgressAt'] as String?;
      if (progressAt == null ||
          !DateTime.parse(progressAt)
              .isAfter(DateTime.parse(open['at'] as String))) {
        return;
      }
      open['resumedAt'] = progressAt;
    } else {
      if (seconds < stallAfter.inSeconds) return;
      stalls.add({
        'index': stalls.length,
        'at': now.toIso8601String(),
        'secondsWithoutProgress': seconds,
        'completedBytes': task.completed,
        'totalBytes': task.total > 0 ? task.total : null,
        'connectedPeers': health!['connectedPeers'],
        'seenPeers': health['seenPeers'],
        'deadPeers': health['deadPeers'],
      });
    }
    await context
        .report(checkpoint: {...context.job.checkpoint, 'stalls': stalls});
  }

  /// Metadata that never arrives is the commonest stall of a dead torrent.
  /// Counted from submission, since retrying the add is not progress. The
  /// entry is written once; [_noteMetadata] closes it. Peer counts are not
  /// known before the engine has a session, so they stay null.
  JsonMap? _stallBeforeMetadata(JobContext context, Failure failure) {
    final job = context.job;
    final now = DateTime.now().toUtc();
    final waited = now.difference(job.createdAt);
    if (waited < stallAfter ||
        (job.checkpoint['stalls'] as List?)?.isNotEmpty == true) {
      return null;
    }
    return {
      ...job.checkpoint,
      'stalls': [
        {
          'index': 0,
          'at': now.toIso8601String(),
          'secondsWithoutProgress': waited.inSeconds,
          'completedBytes': 0,
          'totalBytes': null,
          'connectedPeers': null,
          'seenPeers': null,
          'deadPeers': null,
          'metadata': false,
          'error': {'code': failure.code.wireName, 'message': failure.message},
        }
      ]
    };
  }

  /// Metadata arrived: the stretch before it is over.
  Future<void> _noteMetadata(JobContext context) async {
    final stalls = [
      for (final s in context.job.checkpoint['stalls'] as List? ?? [])
        Map<String, Object?>.from(s as Map)
    ];
    final open = stalls.lastOrNull;
    if (open == null ||
        open['resumedAt'] != null ||
        open['metadata'] != false) {
      return;
    }
    open['resumedAt'] = DateTime.now().toUtc().toIso8601String();
    await context
        .report(checkpoint: {...context.job.checkpoint, 'stalls': stalls});
  }

  Future<void> _finishCancelled(JobContext context, DownloadBackend backend,
      DownloadSnapshot task, List<JsonMap> files,
      {String? reason}) async {
    if (!task.paused) await backend.pause(task.handle);
    task = await backend.read(task.handle);
    // qBittorrent applies a stop a moment after it answers.
    for (var i = 0; !task.paused && i < 30; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 300));
      task = await backend.read(task.handle);
    }
    if (!task.paused) {
      throw const Failure(
          FailureCode.conflict, 'Download backend did not stop the torrent.');
    }
    await _verify(backend, task, files, requireComplete: false);
    // A file's size says nothing here: the engine allocates every file at
    // full size up front. Only files it verified are read, and read-only:
    // a cancelled download registers nothing.
    final verified = {
      for (final f in context.job.checkpoint['completedFiles'] as List? ?? [])
        (f as Map)['path']
    };
    for (final row in files) {
      row['retained'] = row['actualSize'] != null;
      final file =
          task.files.singleWhere((f) => f.location.path == row['path']);
      final complete = task.finished || verified.contains(file.location.path);
      row['complete'] = complete;
      final media =
          complete && file.included && file.isVideo && file.location.isLocal
              ? await library.registered(file.location.path)
              : null;
      row['imported'] = media != null;
      if (media != null) {
        row['media'] = media;
        if (media['identificationPending'] == true) {
          row['identificationPending'] = true;
          row['reason'] = 'not_identified';
        }
      } else if (!row.containsKey('reason')) {
        row['reason'] = !file.included
            ? 'not_selected'
            : !file.isVideo
                ? 'not_video'
                : !file.location.isLocal
                    ? 'requires_transfer'
                    : task.finished && reason == null
                        ? 'not_identified'
                        : reason ?? 'cancelled_before_import';
      }
      if (media == null &&
          file.included &&
          file.isVideo &&
          file.location.isLocal &&
          task.finished) {
        row['identificationPending'] = true;
      }
    }
    await context.cancelled(_receipt(task, files, reason: reason));
  }

  Future<bool> _verify(
      DownloadBackend backend, DownloadSnapshot task, List<JsonMap> rows,
      {required bool requireComplete}) async {
    rows.clear();
    var valid = task.files.isNotEmpty || task.total == 0;
    for (final file in task.files) {
      if (file.location.isLocal) {
        await checkedDownloadPath(task.output.path, file.location.path);
      }
      final size = await backend.readSize(file);
      final matches = size == file.expectedSize;
      valid = valid && (!file.included || matches);
      rows.add({
        'path': file.location.path,
        'expectedSize': file.expectedSize,
        'actualSize': size,
        if (size != null && file.location.isLocal)
          'canonicalPath':
              await File(file.location.path).resolveSymbolicLinks(),
        'local': file.location.isLocal,
        'included': file.included,
        'imported': false,
        if (!file.included)
          'reason': 'not_selected'
        else if (!matches)
          'reason': size == null ? 'missing' : 'size_mismatch'
      });
    }
    return !requireComplete || valid;
  }

  Future<List<JsonMap>> _readRemovedFiles(DownloadBackend backend, Job job) =>
      readRemovedFiles(backend, library, job);

  JobReceipt _receipt(DownloadSnapshot task, List<JsonMap> files,
          {String? reason}) =>
      JobReceipt(verification: VerificationLevel.verified, details: {
        'infoHash': task.infoHash,
        'outputDirectory': task.output.path,
        'downloadComplete': task.finished,
        'paused': task.paused,
        'files': files,
        if (task.checksum != null) 'checksum': task.checksum,
        'fileIds': {
          for (final row in files)
            if ((row['media'] as Map?)?['fileId'] case final String id) id
        }.toList(),
        'workIds': {
          for (final row in files)
            ...?((row['media'] as Map?)?['workIds'] as List?)
        }.toList(),
        if (reason != null) 'reason': reason
      });
}

/// Re-reads each manifest file of [job] after its session was removed:
/// what is still on disk (actualSize, retained) and whether the library
/// already holds it (imported; read-only, never registers a path).
Future<List<JsonMap>> readRemovedFiles(
    DownloadBackend backend, DownloadLibrary library, Job job) async {
  final files = <JsonMap>[];
  for (final row in (job.checkpoint['files'] as List? ?? []).cast<JsonMap>()) {
    final size = await backend.readSize(DownloadFile(
        location: DownloadLocation(
            path: row['path'] as String, isLocal: row['local'] as bool),
        expectedSize: row['expectedSize'] as int,
        isVideo: false));
    files.add({
      'path': row['path'],
      'expectedSize': row['expectedSize'],
      'actualSize': size,
      'retained': size != null,
      // Read-only: a file still on disk that the library already holds.
      // Nothing is registered by looking.
      'imported': size != null &&
          await library.registered(row['path'] as String) != null,
    });
  }
  return files;
}
