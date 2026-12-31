import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:nipa_harness/nipa_harness.dart';
import 'package:nipaplay/models/torrent_add_result.dart';
import 'package:nipaplay/models/torrent_task.dart';
import 'package:nipaplay/services/torrent_download_service.dart';

import '../capabilities/download_capability.dart';
import '../state/change_history.dart';
import '../capabilities/download_metadata_capability.dart';
import '../tasks/sqlite_job_store.dart';
import 'download_backend.dart';
import 'builtin_download_backend.dart';
import 'download_executor.dart';
import 'download_service.dart';
import 'download_source.dart';
import 'http_download_backend.dart';
import 'qbittorrent_download_backend.dart';
import 'qbittorrent_hub.dart';
import '../../security/credential_vault.dart';
import '../system/device_work_policy.dart';
import '../system/foreground.dart';

final class DownloadRuntime extends ChangeNotifier {
  DownloadRuntime(
      {required DownloadBackend backend,
      required DownloadLibrary library,
      required Future<bool> Function() isEnabled,
      required Future<Set<String>> Function() loadImportedKeys,
      Duration refreshInterval = const Duration(seconds: 5),
      bool? supportsDownloads,
      HttpDownloadBackend? httpBackend})
      : _backend = backend,
        http = httpBackend ??
            HttpDownloadBackend(
                defaultDirectory: () =>
                    TorrentDownloadService.instance.getDownloadDirectory()),
        _library = library,
        _enabled = isEnabled,
        _loadImportedKeys = loadImportedKeys,
        _supportsDownloads = supportsDownloads ?? DeviceWorkPolicy.downloads,
        _refreshInterval = refreshInterval {
    _backends = DownloadBackends([backend, http]);
    executor = DownloadExecutor(
        backends: _backends,
        library: library,
        isEnabled: _builtinEnabled,
        otherBackendsEnabled: () => !_closed && _supportsDownloads);
  }
  final _ready = Completer<void>();
  Future<void> get ready => _ready.future;
  late final TaskEngine engine;
  late final DownloadExecutor executor;
  late final DownloadService downloads;
  late final DownloadCapability capability;
  late final DownloadMetadataCapability metadataCapability;
  final DownloadBackend _backend;

  /// Only Next registers this backend; Classic's page never lists it.
  final HttpDownloadBackend http;

  /// The qBittorrents the person added in settings. Null until [attach] is
  /// given a credential vault. Only Next knows them; Classic never lists them.
  QbittorrentHub? qbittorrent;
  final _qbittorrentErrors = <String, Failure>{};
  final DownloadLibrary _library;
  late final DownloadBackends _backends;
  final Future<bool> Function() _enabled;
  final Future<Set<String>> Function() _loadImportedKeys;
  final Duration _refreshInterval;
  final bool _supportsDownloads;
  StreamSubscription<Job>? _jobs;
  final _activeDownloads = <String>{};
  Map<String, Job>? _startupChanges;
  bool _observationStarted = false, _observing = false;
  Failure? lastSessionError;
  final _native = TorrentDownloadService.instance;
  Set<String> autoScannedKeys = const {};
  Map<String, Job> _jobsByHash = const {};
  Timer? _timer;
  Future<void>? _refreshing;
  bool _closed = false;
  bool _admissionEnabled = true;
  int _sessionRevision = 0;
  bool _seedAfterCompletion = false;
  Future<void> _updates = Future.value();
  bool _prepared = false;
  Future<bool> _builtinEnabled() async =>
      !_closed &&
      _supportsDownloads &&
      _admissionEnabled &&
      await _enabled() &&
      !_closed &&
      _admissionEnabled;
  BuiltinDownloadBackend? get _builtin =>
      _backend is BuiltinDownloadBackend ? _backend : null;
  bool get _observable => _builtin?.service.sessionInitialized ?? true;

  void attach(TaskEngine engine, Directory root, {CredentialVault? vault}) {
    this.engine = engine;
    http.stateDirectory ??= Directory('${root.path}/http_downloads');
    if (vault != null) {
      qbittorrent = QbittorrentHub(
          file: File('${root.path}/qbittorrent.json'), vault: vault)
        ..onRegistered = ((QbittorrentDownloadBackend backend) {
          _backends.register(backend);
          _qbittorrentErrors.remove(backend.reference.key);
        })
        ..onRemoved = ((DownloadBackendRef ref) {
          _backends.unregister(ref);
          _qbittorrentErrors.remove(ref.key);
        });
    }
    executor.engine = engine;
    downloads = DownloadService(
        engine: engine,
        executor: executor,
        backends: _backends,
        library: _library);
    capability = DownloadCapability(
        downloads: downloads,
        qbittorrent: qbittorrent,
        deleteAudit: JsonlJournal(File('${root.path}/download-audit.jsonl')),
        sources: DownloadSources(Directory('${root.path}/torrent_sources')));
    metadataCapability = DownloadMetadataCapability(
        DownloadSources(Directory('${root.path}/torrent_sources')),
        _builtinEnabled,
        httpBackend: http);
  }

  Future<void> _prepareBackends() async {
    if (_prepared || !_supportsDownloads) return;
    final hub = qbittorrent;
    if (hub != null) {
      await hub.load();
      for (final backend in hub.backends) {
        _backends.register(backend);
      }
    }
    _prepared = true;
  }

  // The settings registry can publish overlapping notifications. A disable
  // must not be skipped just because an enable arrived while it was draining.
  Future<void> updateAdmission({bool? setting, bool? seedAfterCompletion}) {
    final result =
        _updates.then((_) => _updateAdmission(setting, seedAfterCompletion));
    _updates = result.catchError((Object _) {});
    return result;
  }

  Future<void> _updateAdmission(bool? setting, bool? seed) async {
    if (_closed) return;
    final allowed = _supportsDownloads && setting != false && await _enabled();
    final nextSeed = seed ?? _seedAfterCompletion;
    final reset = !allowed || nextSeed != _seedAfterCompletion;
    if (_closed) return;
    _seedAfterCompletion = nextSeed;
    if (reset) {
      _admissionEnabled = false;
      _sessionRevision++;
      _jobsByHash = const {};
      downloads.clearBuiltinFacts();
      _builtin?.clearObservations();
      await engine.setAdmission(executor.type,
          allowed: false,
          appliesTo: (job) =>
              !_supportsDownloads ||
              DownloadBackendRef.ofJob(job).kind == 'builtin');
      await executor.pauseBuiltinWorkers();
    }
    await _builtin?.service
        .configure(enabled: allowed, seedAfterCompletion: nextSeed);
    await _prepareBackends();
    if (_supportsDownloads) await http.initialize();
    if (_closed) return;
    _admissionEnabled = allowed;
    await engine.setAdmission(executor.type,
        allowed: allowed,
        appliesTo: (job) =>
            !_supportsDownloads ||
            DownloadBackendRef.ofJob(job).kind == 'builtin',
        obsoleteRetry: (job) =>
            job.error?.code == FailureCode.unavailable &&
            job.error?.message == 'Downloader is disabled.');
    _scheduleRefresh(immediate: allowed);
  }

  Future<void> start() {
    _ready.complete(_startObservation());
    return ready;
  }

  Future<void> _startObservation() async {
    if (!_supportsDownloads) return;
    _startupChanges = {};
    _jobs = engine.changes.listen((job) {
      if (job.type != 'download') return;
      final duringStartup = _startupChanges;
      if (duringStartup != null) {
        duringStartup[job.jobId] = job;
        return;
      }
      _trackDownload(job);
      _scheduleRefresh(immediate: true);
    });
    final store = engine.store;
    if (store is SqliteJobStore) {
      _activeDownloads.addAll(await store.observingDownloadIds());
    } else {
      for (final job in await engine.listActive()) {
        if (job.type == 'download') _trackDownload(job);
      }
    }
    for (final job in _startupChanges!.values) {
      _trackDownload(job);
    }
    _startupChanges = null;
    if (_closed) return;
    await _prepareBackends();
    await _observeSession();
    _observationStarted = true;
    _scheduleRefresh();
  }

  void _trackDownload(Job job) {
    if (const {JobState.queued, JobState.running, JobState.cancelling}
        .contains(job.state)) {
      _activeDownloads.add(job.jobId);
    } else {
      _activeDownloads.remove(job.jobId);
    }
  }

  Future<void> _observeSession() async {
    _observing = true;
    NextRefreshMetrics.record('downloads.observation');
    try {
      await refresh();
      lastSessionError = null;
    } on Failure catch (failure) {
      if (failure.code != FailureCode.unavailable || !failure.retryable) {
        rethrow;
      }
      lastSessionError = failure;
      debugPrint('下载后端暂时不可用: ${failure.message}');
      if (!_closed) notifyListeners();
    } finally {
      _observing = false;
    }
  }

  void _scheduleRefresh({bool immediate = false}) {
    if (_closed || !_supportsDownloads || _activeDownloads.isEmpty) {
      _timer?.cancel();
      _timer = null;
      return;
    }
    if (!_observationStarted || _observing || _timer?.isActive == true) return;
    _timer = Timer(immediate ? Duration.zero : _refreshInterval, () async {
      _timer = null;
      if (!immediate) {
        NextRefreshMetrics.record('downloads.observation.periodic');
      }
      try {
        await _observeSession();
      } finally {
        _scheduleRefresh();
      }
    });
  }

  Future<void> refresh() =>
      _refreshing ??= _refresh().whenComplete(() => _refreshing = null);
  Future<void> _refresh() async {
    if (_closed || !_supportsDownloads) return;
    final revision = _sessionRevision;
    bool current() => !_closed && revision == _sessionRevision && _observable;
    final jobsByHash = <String, Job>{};
    Failure? localFailure;
    if (current() && await _builtinEnabled()) {
      try {
        final tasks = await _backend.list();
        for (final task in tasks) {
          if (!current()) break;
          jobsByHash[task.infoHash.toLowerCase()] =
              await downloads.adopt(_backend, task);
        }
        if (current()) {
          await downloads.observeMissingSessions(_backend, tasks,
              candidateIds: await _missingSessionIds(_backend, tasks));
        }
      } on Failure catch (failure) {
        if (current()) localFailure = failure;
      } on StateError {
        if (current()) rethrow;
      }
    }
    if (!_closed) {
      // HTTP sessions are never adopted (they only exist because Next added
      // them); only a session that vanished is noticed.
      if (http.hasLoadedState) {
        final httpTasks = await http.list();
        await downloads.observeMissingSessions(http, httpTasks,
            candidateIds: await _missingSessionIds(http, httpTasks));
      }
      // A qBittorrent is asked independently: one that is off does not stop
      // the others, and its torrents are never adopted (it holds what its
      // owner put there, not only what Next added).
      await Future.wait([
        for (final backend in _backends.values)
          if (backend is QbittorrentDownloadBackend)
            _refreshQbittorrent(backend)
      ]);
    }
    autoScannedKeys = Set.unmodifiable(await _loadImportedKeys());
    if (current()) {
      if (localFailure != null) throw localFailure;
      _jobsByHash = Map.unmodifiable(jobsByHash);
    }
    lastSessionError = null;
    if (!_closed) notifyListeners();
  }

  Future<void> _refreshQbittorrent(QbittorrentDownloadBackend backend) async {
    final key = backend.reference.key;
    try {
      await backend.initialize();
      final tasks = await backend.list();
      await downloads.observeMissingSessions(backend, tasks,
          candidateIds: await _missingSessionIds(backend, tasks));
      _qbittorrentErrors.remove(key);
    } on Failure catch (failure) {
      _qbittorrentErrors[key] = failure;
    } catch (error) {
      _qbittorrentErrors[key] = const Failure(
          FailureCode.unavailable, 'qBittorrent failed.',
          retryable: true);
    }
  }

  /// The SQL store can identify vanished sessions without decoding the
  /// complete download history. Other stores (used by callers and tests) keep
  /// the previous full-list fallback in DownloadService.
  Future<List<String>?> _missingSessionIds(
      DownloadBackend backend, List<DownloadSnapshot> present) async {
    final store = engine.store;
    if (store is! SqliteJobStore) return null;
    return store.missingDownloadSessionIds(
        backendKind: backend.reference.kind,
        backendId: backend.reference.id,
        presentHashes: {for (final task in present) task.infoHash});
  }

  /// What each download backend is doing now: whether downloads are on,
  /// how many tasks it holds in each state, the rate it reports and the
  /// limits set on it. Nothing is started to find out: the backends are
  /// asked independently; a cold builtin session is never opened.
  Future<List<JsonMap>> engineStatus() async {
    final builtinEnabled = await _builtinEnabled();
    final jobs = await engine.list(type: 'download');
    final observedAt = DateTime.now().toUtc().toIso8601String();
    final rows = <JsonMap>[];
    final others = [
      for (final backend in _backends.values)
        if (backend is QbittorrentDownloadBackend) backend
    ];
    for (final backend in [_backend, http, ...others]) {
      final enabled =
          backend == _backend ? builtinEnabled : _supportsDownloads && !_closed;
      final key = backend.reference.key;
      JsonMap? facts;
      if (backend is QbittorrentDownloadBackend) {
        facts = enabled ? await backend.status() : backend.identity;
      }
      final mine = [
        for (final job in jobs)
          // A task without a recorded backend belongs to no engine.
          if (job.details['backend'] case final JsonMap recorded
              when DownloadBackendRef.fromJson(recorded).key == key)
            job
      ];
      int count(bool Function(JobState) match) =>
          mine.where((job) => match(job.state)).length;
      int? down, up;
      String? error;
      if (enabled && facts != null && facts['online'] == false) {
        error = facts['error'] as String? ?? 'unavailable';
      } else if (enabled && (backend != _backend || _observable)) {
        try {
          down = 0;
          up = 0;
          for (final task in await backend.list()) {
            if (task.paused) continue;
            down = down! + (task.downloadSpeedBytesPerSecond ?? 0);
            up = up! + (task.uploadSpeedBytesPerSecond ?? 0);
          }
        } on Failure catch (failure) {
          down = up = null;
          error = failure.code.wireName;
        } catch (_) {
          down = up = null;
          error = 'backend_failed';
        }
      }
      JsonMap? limits;
      if (enabled &&
          backend is BandwidthDownloadBackend &&
          !(facts != null && facts['online'] == false)) {
        try {
          limits = await downloads.bandwidth({}, ref: backend.reference);
        } catch (_) {
          limits = null;
        }
      }
      final actual = (limits?['actual'] as Map?)?.cast<String, Object?>();
      rows.add({
        'backend': backend.reference.kind,
        if (facts != null) ...{
          'id': facts['id'],
          'name': facts['name'],
          'address': facts['address'],
          'local': facts['local'],
          'online': facts['online'],
          'version': facts['version'],
          'apiVersion': facts['apiVersion'],
        },
        'enabled': enabled,
        'running': count((s) => s == JobState.running),
        'queued': count((s) => s == JobState.queued),
        'paused': count((s) => s == JobState.paused),
        'waiting': count((s) => const {
              JobState.waitingRetry,
              JobState.waitingUser,
              JobState.needsDecision,
              JobState.interrupted
            }.contains(s)),
        'finished': count((s) => s.isTerminal),
        'total': mine.length,
        'downloadBytesPerSecond': down,
        'uploadBytesPerSecond': up,
        'limitsSupported': backend is BandwidthDownloadBackend
            ? (limits?['supported'])
            : false,
        'sessionInitialized': backend == _backend && _builtin != null
            ? _observable
            : limits?['sessionInitialized'],
        if (backend == _backend) 'seedAfterCompletion': _seedAfterCompletion,
        'downloadLimitBytesPerSecond': actual?['downloadBytesPerSecond'],
        'uploadLimitBytesPerSecond': actual?['uploadBytesPerSecond'],
        'error': error ??
            (backend == _backend ? lastSessionError?.code.wireName : null),
        'observedAt': observedAt,
      });
    }
    return rows;
  }

  /// What every online qBittorrent holds, asked now: its own torrents, not
  /// only the ones Next tracks. `jobId` is the download task that follows a
  /// torrent (null when none does); naming a torrent in `download.add` makes
  /// one. A qBittorrent that does not answer contributes no rows (its state is
  /// in [engineStatus]); nothing is started.
  Future<List<JsonMap>> qbittorrentTorrents() async {
    if (!_supportsDownloads || _closed) return const [];
    final jobs = await engine.list(type: 'download');
    final tracked = <String, String>{};
    for (final job in jobs) {
      final recorded = job.details['backend'];
      if (recorded is! Map || job.input['infoHash'] is! String) continue;
      if (job.receipt?.details['sessionPresent'] == false) continue;
      tracked['${DownloadBackendRef.fromJson(recorded.cast<String, Object?>()).key}|${job.input['infoHash']}'] =
          job.jobId;
    }
    final rows = <JsonMap>[];
    for (final backend in _backends.values) {
      if (backend is! QbittorrentDownloadBackend) continue;
      try {
        for (final task in await backend.list()) {
          rows.add({
            'id': backend.id,
            'name': backend.name,
            'local': backend.local,
            'infoHash': task.infoHash,
            'title': task.title,
            'state': task.state,
            'paused': task.paused,
            'finished': task.finished,
            'completedBytes': task.completed,
            'totalBytes': task.total,
            'downloadBytesPerSecond': task.downloadSpeedBytesPerSecond,
            'uploadBytesPerSecond': task.uploadSpeedBytesPerSecond,
            'savePath': task.output.path,
            'category': (task.health?['qbittorrent'] as Map?)?['category'],
            'jobId': tracked['${backend.reference.key}|${task.infoHash}'],
          });
        }
      } on Failure {
        continue;
      }
    }
    return rows;
  }

  bool isImporting(TorrentTask task) {
    final job = _jobsByHash[task.infoHash.toLowerCase()];
    return job != null &&
        job.phase == 'importing' &&
        {JobState.running, JobState.cancelling}.contains(job.state);
  }

  Future<void> _adoptNative(int id) async {
    await BodyChanges.fromUser(() async =>
        downloads.adopt(_backend, await _backend.read(id.toString())));
    await refresh();
  }

  Future<TorrentAddResult> addMagnet(String source,
      {required int previewId,
      required String downloadDirectory,
      required bool createFolderForTask}) async {
    await ready;
    final result = await _native.addMagnet(source,
        previewId: previewId,
        downloadDirectory: downloadDirectory,
        createFolderForTask: createFolderForTask);
    await _adoptNative(result.id);
    return result;
  }

  Future<TorrentAddResult> addTorrentFile(String path,
      {required String downloadDirectory,
      required bool createFolderForTask}) async {
    await ready;
    final result = await _native.addTorrentFile(path,
        downloadDirectory: downloadDirectory,
        createFolderForTask: createFolderForTask);
    await _adoptNative(result.id);
    return result;
  }

  Future<Job> _job(int id) async {
    await ready;
    final task = await _backend.read(id.toString());
    return downloads.adopt(_backend, task);
  }

  Future<void> pause(int id) async {
    await BodyChanges.fromUser(
        () async => downloads.pause((await _job(id)).jobId));
  }

  Future<void> resume(int id) async {
    await BodyChanges.fromUser(
        () async => downloads.resume((await _job(id)).jobId));
  }

  Future<void> forget(int id) async {
    await downloads.remove((await _job(id)).jobId);
  }

  Future<void> delete(int id) async {
    await downloads.remove((await _job(id)).jobId, deleteData: true);
  }

  Future<void> stop() async {
    _closed = true;
    _sessionRevision++;
    _timer?.cancel();
    await _updates;
    await engine.retireForShutdown(executor.type);
    await _builtin?.service
        .configure(enabled: false, seedAfterCompletion: false);
    downloads.clearBuiltinFacts();
    _builtin?.clearObservations();
    await _jobs?.cancel();
    await ready;
    // startup 的订阅可能在 stop 开始后才完成登记。
    await _jobs?.cancel();
    await _refreshing;
    await http.close();
  }

  Future<void> quiesce(Iterable<Job> jobs) async {
    for (final job in jobs) {
      await executor.quiesce(job.jobId);
    }
  }
}
