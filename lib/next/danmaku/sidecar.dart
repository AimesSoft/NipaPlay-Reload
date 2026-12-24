import 'dart:async';
import 'dart:io';

import 'package:nipa_harness/nipa_harness.dart';
import 'package:nipaplay/utils/local_danmaku_match.dart';

import '../platform/report_error.dart';
import '../util/slicer.dart';
import 'local_read.dart';
import 'store.dart';

export 'local_read.dart'
    show
        LocalDanmakuTrack,
        readSidecar,
        readSidecarEntries,
        readSidecarFacts,
        readSidecarFactsHere;

/// One reader at a time; indexing never waits for SMB comment reads.
final class SidecarIndexer {
  SidecarIndexer(this.store, this.onChanged);
  final DanmakuStore store;
  final Future<void> Function() onChanged;
  final Map<String, JsonMap> _pending = {};
  StreamSubscription<JsonMap>? _events;
  Future<void>? _worker;
  bool _bulkRunning = false;
  bool _closed = false;
  bool enabled = true;
  String? lastRun, lastError;
  JsonMap get status => {
        'kind': 'danmaku.sidecar',
        'enabled': enabled,
        'running': _worker != null || _bulkRunning,
        'queue': _pending.length,
        'lastRun': lastRun,
        'nextRun': enabled ? 'on file change or indexers.reconcile' : null,
        'error': lastError
      };
  Future<void> setEnabled(bool value) async {
    enabled = value;
    if (value) {
      await reconcile();
      _startPending();
    }
  }

  /// Listens before the catalogue scan starts, so a file registered during the
  /// scan is not lost. The scan itself is submitted separately to the library
  /// worker.
  void watch() {
    _events ??= store.identities.fileChanges.listen(enqueue);
  }

  Future<void> start() async {
    watch();
    // Every file is looked at once now; after that a file is looked at when it
    // is registered or changes, and indexers.reconcile looks at all again.
    await reconcile();
  }

  /// Claims the initial catalogue pass. Events arriving during it stay queued
  /// until the worker has committed its result.
  void beginBulk() {
    if (!enabled || _closed) return;
    _pending.clear();
    _bulkRunning = true;
  }

  void finishBulk(JsonMap? summary, {Object? error}) {
    _bulkRunning = false;
    if (summary != null) {
      lastRun = summary['lastRun'] as String?;
      lastError = summary['error'] as String?;
    } else if (error != null) {
      lastError = error.runtimeType.toString();
    }
    _startPending();
  }

  void _startPending() {
    if (_closed ||
        !enabled ||
        _bulkRunning ||
        _pending.isEmpty ||
        _worker != null) {
      return;
    }
    _worker = _drain().whenComplete(() {
      _worker = null;
      _startPending();
    });
  }

  Future<void> reconcile() async {
    if (!enabled || _closed) return;
    final slice = Slicer();
    for (final row in await store.db.query('media_locations',
        columns: ['file_id', 'locator'],
        where: 'source=? AND owner_device_id=?',
        whereArgs: ['local', store.identities.ownerDeviceId])) {
      enqueue({'fileId': row['file_id'], 'path': row['locator']});
      await slice();
    }
    // The catalogue is built after the initial pass has stored what it saw.
    await _worker;
  }

  void enqueue(JsonMap file) {
    if (_closed || (file['path'] as String).contains('://')) return;
    _pending[file['fileId'] as String] = file;
    if (!enabled) return;
    _startPending();
  }

  Future<void> _drain() async {
    final slice = Slicer();
    final index = LocalDanmakuIndex(background: true);
    while (_pending.isNotEmpty && !_closed && enabled && !_bulkRunning) {
      await slice();
      if (_pending.isEmpty || _closed || !enabled || _bulkRunning) break;
      final id = _pending.keys.first,
          file = _pending.remove(_pending.keys.first)!;
      try {
        await _inspect(id, file['path'] as String, index: index);
        lastRun = DateTime.now().toUtc().toIso8601String();
        lastError = null;
      } catch (error, stack) {
        lastError = error.runtimeType.toString();
        reportNextError(error, stack, 'Next sidecar indexing');
      }
    }
  }

  final _reads = <String, Future<bool>>{};

  Future<bool> inspect(String id, String path) => _inspect(id, path);

  Future<bool> _inspect(String id, String path, {LocalDanmakuIndex? index}) {
    final key = '$id\u0000$path';
    return _reads.putIfAbsent(key, () async {
      try {
        final candidates =
            await (index?.forVideo(path) ?? localDanmakuCandidates(path));
        final result = await inspectSidecarCandidates(
          store,
          id,
          candidates,
          readFacts: readSidecarFacts,
        );
        if (result.changed && !_closed) await onChanged();
        return result.available;
      } finally {
        _reads.remove(key);
      }
    });
  }

  /// Not indexing until [start] again.
  Future<void> pause() async {
    await _events?.cancel();
    _events = null;
    await _worker;
  }

  Future<void> close() async {
    _closed = true;
    await _events?.cancel();
    await _worker;
    await Future.wait(_reads.values);
  }
}

/// Both the catalogue worker and the interactive queue try every eligible
/// candidate before updating the binding. A bad first choice must not mark a
/// playable fallback unavailable or generate two revisions for one change.
Future<({bool available, bool changed})> inspectSidecarCandidates(
  DanmakuStore store,
  String id,
  List<String> candidates, {
  required Future<JsonMap> Function(String path) readFacts,
}) async {
  final bindings = await store.bindings(id);
  final previous = bindings.where((b) => b['local_file'] != null).firstOrNull;
  final old = previous?['local_file'] as JsonMap?;
  final revision = candidates.isEmpty || bindings.isEmpty
      ? null
      : (await store.identities.entity(id))['revision'];
  String? problem;
  for (final candidate in candidates) {
    if (bindings.any((b) =>
        b['status'] == 'accepted' &&
        b['entity_revision'] == revision &&
        b['local_file'] == null &&
        b['cache_key'] != null &&
        (b['provenance'] as JsonMap?)?['filePath'] == candidate)) {
      return (available: true, changed: false);
    }
    if (old?['path'] == candidate &&
        old?['available'] == true &&
        previous?['entity_revision'] == revision) {
      final stat = await File(candidate).stat();
      if (stat.type == FileSystemEntityType.file &&
          old?['size'] == stat.size &&
          old?['modifiedAt'] == stat.modified.toUtc().toIso8601String() &&
          (old?['changedAt'] == null ||
              old?['changedAt'] == stat.changed.toUtc().toIso8601String())) {
        return (available: true, changed: false);
      }
    }
    final JsonMap facts;
    try {
      facts = await readFacts(candidate);
    } on FormatException catch (error) {
      if (old?['path'] == candidate) problem = error.message;
      continue;
    } on FileSystemException catch (error) {
      if (old?['path'] == candidate) problem = error.message;
      continue;
    }
    await store.recordSidecar(id, facts);
    return (available: true, changed: true);
  }
  if (old == null || old['available'] != true) {
    return (available: false, changed: false);
  }
  await store.recordSidecar(id, {
    ...old,
    'available': false,
    'checkedAt': store.now,
    'error': problem ?? 'No readable matching file'
  });
  return (available: false, changed: true);
}
