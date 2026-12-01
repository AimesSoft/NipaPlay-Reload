import 'package:nipa_harness/nipa_harness.dart';

import '../downloads/download_backend.dart';
import '../downloads/download_service.dart';
import '../downloads/download_source.dart';
import '../downloads/download_paths.dart';
import '../downloads/http_download_backend.dart';
import '../downloads/qbittorrent_download_backend.dart';
import '../downloads/qbittorrent_hub.dart';
import 'classic_action.dart';
import 'download_backends.dart';

final _downloadJobSchema = ObjectSchema({
  ...jobSnapshotSchema.properties,
  'backend': const ObjectSchema({
    'kind': StringSchema(minLength: 1),
    'id': StringSchema(minLength: 1),
  }, required: [
    'kind'
  ]),
}, required: [
  ...jobSnapshotSchema.required,
  'backend'
], additionalProperties: true);

const _backendSchema = ObjectSchema({
  'kind': StringSchema(minLength: 1),
  'id': StringSchema(minLength: 1),
}, required: [
  'kind'
]);
const _idSchema = StringSchema(minLength: 1);
const _idsSchema = ArraySchema(_idSchema);
const _downloadTaskSchema = ObjectSchema({
  'handle': _idSchema,
  'infoHash': _idSchema,
  'title': StringSchema(),
  'outputDirectory': _idSchema,
  'local': BooleanSchema(),
  'completedBytes': IntegerSchema(minimum: 0),
  'totalBytes': IntegerSchema(minimum: 0),
  'finished': BooleanSchema(),
  'paused': BooleanSchema(),
  'error': StringSchema(nullable: true),
  'state': StringSchema(),
  'downloadSpeedBytesPerSecond': IntegerSchema(minimum: 0),
  'uploadSpeedBytesPerSecond': IntegerSchema(minimum: 0),
  'health': ObjectSchema({}, additionalProperties: true),
  'checksum': ObjectSchema({}, additionalProperties: true),
  'disk': ObjectSchema({}, additionalProperties: true),
  'files': ArraySchema(ObjectSchema({
    'index': IntegerSchema(minimum: 0),
    'path': _idSchema,
    'local': BooleanSchema(),
    'expectedSize': IntegerSchema(minimum: 0),
    'included': BooleanSchema(),
    'isVideo': BooleanSchema(),
    'completedBytes': IntegerSchema(minimum: 0, nullable: true),
    'actualSize': IntegerSchema(minimum: 0, nullable: true),
    'complete': BooleanSchema(),
    'playable': BooleanSchema(),
    'playbackUnavailableReason': StringSchema(),
    'streamable': BooleanSchema(),
    'imported': BooleanSchema(),
    'identificationPending': BooleanSchema(),
    'media': ObjectSchema({}, additionalProperties: true),
  }, required: [
    'index',
    'path',
    'local',
    'expectedSize',
    'included',
    'isVideo'
  ])),
}, required: [
  'handle',
  'infoHash',
  'title',
  'outputDirectory',
  'local',
  'completedBytes',
  'totalBytes',
  'finished',
  'paused',
  'error',
  'files'
], nullable: true);

final class DownloadCapability implements Capability {
  DownloadCapability(
      {required DownloadService downloads,
      required DownloadSources sources,
      QbittorrentHub? qbittorrent,
      InvocationObserver? deleteAudit})
      : actions = [
          if (qbittorrent != null) ...downloadBackendActions(qbittorrent),
          for (final operation in ['get', 'set'])
            ClassicAction(ActionSpec(id: 'download.limits.$operation', title: '下载会话限速 $operation',
              description: '真实原生内置会话的上传/下载字节预算。0 移除限制，正值至少 16384 字节/秒；省略方向保持现值。返回原生读回值。尚未初始化会话时 applied=false；不自动启动下载器，不改变网关限流。会话重建恢复无限制。可选 backend {kind: "qbittorrent", id} 改为读写那个 qBittorrent 的全局限速（0 不限速，正值任意字节/秒；它开着备用限速时实际生效的是备用值，alternativeLimitsActive 会说明）。',
              effect: operation == 'get' ? Effect.read : Effect.write,
              input: ObjectSchema({
                'backend': _backendSchema,
                if (operation == 'set') ...const {
                  'downloadBytesPerSecond': IntegerSchema(minimum: 0, maximum: 4294967295),
                  'uploadBytesPerSecond': IntegerSchema(minimum: 0, maximum: 4294967295)},
              }),
              output: const ObjectSchema({}, additionalProperties: true)), (input, _) async {
                final ref = input['backend'] == null
                    ? const DownloadBackendRef.builtin()
                    : DownloadBackendRef.fromJson(input['backend'] as JsonMap);
                final limits = {...input}..remove('backend');
                if (operation == 'set' && limits.isEmpty) {
                  throw const Failure(FailureCode.invalidInput, 'Provide at least one bandwidth direction.');
                }
                return downloads.bandwidth(limits, ref: _resolveRef(downloads, ref));
              }),
          for (final operation in [
            'add',
            'set_paused',
            'pause',
            'resume',
            'read',
            'select_files',
            'import',
            'remove',
            'delete'
          ])
            _DownloadAction(downloads, sources, operation, deleteAudit),
          _WaitFilesAction(downloads),
        ];
  @override
  final List<Action> actions;
}

final class _DownloadJson implements JsonEncodable {
  const _DownloadJson(this.json);
  final JsonMap json;
  @override
  JsonMap toJson() => json;
}

/// A reference that names a configured backend. A qBittorrent is told apart
/// by its id; without one the answer lists the ids there are.
DownloadBackendRef _resolveRef(DownloadService downloads, DownloadBackendRef ref) {
  if (ref.kind == QbittorrentDownloadBackend.kind && ref.id == null) {
    final ids = [
      for (final backend in downloads.backends.values)
        if (backend is QbittorrentDownloadBackend) backend.id
    ];
    throw Failure(
        FailureCode.invalidInput,
        ids.isEmpty
            ? 'No qBittorrent is configured.'
            : 'Say which qBittorrent: backend {kind: "qbittorrent", id} with id one of ${ids.join(', ')}.');
  }
  return ref;
}

final class _DownloadAction extends Action<_DownloadJson, _DownloadJson> {
  _DownloadAction(
      this.downloads, this.sources, this.operation, InvocationObserver? audit)
      : deletion = Harness([_DeleteCapability(downloads)],
            observers: [if (audit != null) audit]);
  final DownloadService downloads;
  final DownloadSources sources;
  final String operation;
  final Harness deletion;

  @override
  ActionSpec get spec => ActionSpec(
        id: 'download.$operation',
        title: '$operation download',
        description: switch (operation) {
          'add' =>
            'Give exactly one of source (a string) or sources (an array of strings); each string is a magnet URI, an HTTP(S) torrent URL or a local .torrent path, never an object. Options (backend, downloadDirectory, createFolderForTask, fileIndices, connections, category, checksum) are top-level fields next to source/sources, not inside them, and apply to every source of a batch. Example: {"source": "magnet:?xt=urn:btih:...", "backend": {"kind": "qbittorrent", "id": "home"}, "downloadDirectory": "/data/anime"}. Optional downloadDirectory and createFolderForTask override defaults for these new tasks without changing settings. Returns queued jobs after metadata validation, deduplicated by backend and infoHash; an existing task keeps its original directory. Batch results preserve input order and individual failures. With backend {kind: "http"} the source is instead an http:// or https:// address of one file, downloaded as it is (no torrent, no unpacking, no guessing what it is): the file lands in downloadDirectory or the download directory setting (inside a folder named after the file only when createFolderForTask is true) under the name the server gives (Content-Disposition filename, else the last path segment of the final URL), never over an existing file (a taken name gets " (1)", " (2)" ...). The data is written to NAME.nipaplay-part and renamed when complete, so a partial file is never in the library. Pause, resume, cancel and restart continue with a Range request when the server honours it, otherwise from the start. Optional connections (integer 1-8, default 1) splits the file into that many byte ranges fetched in parallel over separate connections into the same NAME.nipaplay-part; only when the server sends Accept-Ranges: bytes and a Content-Length, otherwise one connection is used. health.http.connections always says {requested, used, reason} (reason null when used equals requested; no_range, unknown_length, too_small or range_ignored otherwise) and, when more than one connection is used, the start, end and completedBytes of each segment. completedBytes is the sum of the segments, a stall means no segment received a byte, and a failing segment is retried on its own; resume after pause, cancel or restart continues every segment from the bytes it already holds. Optional checksum {algorithm: md5|sha1|sha256, value} is compared after the last byte; a mismatch fails the task and the receipt and failure carry expected and actual values (the data stays as NAME.nipaplay-part); without checksum the receipt still records the computed sha256 with matched null. Connection failures and 5xx/408/429 answers are retried and count as no progress (download.stalled applies); other 4xx answers fail the task. The task identity infoHash is "http-" plus the SHA-1 of the normalized URL (fragment removed). Video files are registered like any download; other files (a zip) are reported as not_video and left as they are. Other schemes are refused. With backend {kind: "qbittorrent", id} the torrent (a magnet, or a .torrent path or address as for the builtin engine) is added to that configured qBittorrent instead (the state view downloads.engine lists them: id, name, online, local, version); the id is required. downloadDirectory is the save path on the machine qBittorrent runs on (omitted: its own default; for a remote one it is a path there and is not checked here), createFolderForTask becomes its content layout (Subfolder or NoSubfolder), the optional category is the qBittorrent category, fileIndices are applied as file priorities (0 or normal) and, for a magnet, as soon as its metadata arrives. qBittorrent keeps and seeds the torrent; pause, resume, remove and delete act on it there. Paths in the task are qBittorrent\'s own: for a qBittorrent on this computer they are local files and are scanned and imported like any download; for another machine they carry local false, are never opened or imported here, and the files stay where they are until something else brings them (receipt reason requires_transfer). download.completed and download.file_completed still fire, with the backend in their data. The task is only tracked, never adopted: torrents already in a qBittorrent are not tracked until download.add names them (the same magnet or file is recognised by its hash and not added twice).',
          'set_paused' =>
            'Set paused for jobId or jobIds, including downloading and seeding. Returns persisted jobs and individual batch failures.',
          'pause' =>
            'Compatibility alias for download.set_paused with paused=true.',
          'resume' =>
            'Compatibility alias for download.set_paused with paused=false.',
          'read' =>
            'Read checked bytes, completeness and playback facts per file, live peer counts, progress observation times and available disk bytes for jobId or jobIds. A completed, registered video file carries its current library entry as media: fileId, workIds and episodes, each episode with the identity sources of its link to the file (see download.file_completed). Unknown seed/piece availability is null. Completed seeding tasks remain readable. File events use objectId JOB_ID:FILE_INDEX.',
          'select_files' =>
            'Replace the included file indices for jobId or jobIds without deleting data or changing paths. Empty selects none. The builtin engine supports inclusion changes, not file priority. Readback verifies the selection. Expanding a finished selection returns a new observation job; the previous receipt is preserved.',
          'import' =>
            'Register verified completed local video files for jobId or jobIds in Next, without choosing metadata identities or invoking Classic matching. Verifies file sizes first; returns current imported/identification status. Use media.hash.match and media.metadata tools for candidates, then bind explicitly. Does not rewrite historical download receipts.',
          'remove' =>
            'Remove session entries for jobId or jobIds, keeping downloaded files. A job that had already ended keeps its state, and its receipt then records sessionPresent false, removedAt, dataDeleted false and each file re-read (actualSize, retained, imported). Returns per-item persisted jobs and failures.',
          _ =>
            'Delete session entries and data for jobId or jobIds. Each item checks output containment and records its own destructive audit, including failures. With fileIndices (single jobId only), delete just those files of the download: they are unselected, then their data is removed, while the session, the other files and their downloading or seeding stay. The files must be local manifest files inside the output directory; directories and other files are never touched. The preview and the user prompt list only those files. Returns job, task (readback: the files are no longer included, data gone) and deletedFiles. Deleting a whole download that had already ended keeps its state, and its receipt then records sessionPresent false, removedAt, dataDeleted true and each file re-read (actualSize, retained, imported).',
        },
        effect: operation == 'delete'
            ? Effect.destructive
            : operation == 'read'
                ? Effect.read
                : Effect.write,
        input: operation == 'add'
            ? const ObjectSchema({
                'source': _idSchema,
                'sources': _idsSchema,
                'backend': _backendSchema,
                'downloadDirectory': _idSchema,
                'createFolderForTask': BooleanSchema(),
                'fileIndices': ArraySchema(IntegerSchema(minimum: 0)),
                'connections': IntegerSchema(minimum: 1, maximum: 8),
                'category': _idSchema,
                'checksum': ObjectSchema({
                  'algorithm':
                      StringSchema(values: HttpDownloadBackend.checksumAlgorithms),
                  'value': StringSchema(minLength: 32),
                }, required: [
                  'algorithm',
                  'value'
                ]),
              }, oneOfRequired: [
                ['source'],
                ['sources']
              ])
            : ObjectSchema({
                'jobId': _idSchema,
                'jobIds': _idsSchema,
                if (operation == 'set_paused') 'paused': const BooleanSchema(),
                if (operation == 'select_files')
                  'fileIndices': const ArraySchema(IntegerSchema(minimum: 0)),
                if (operation == 'delete')
                  'fileIndices': const ArraySchema(IntegerSchema(minimum: 0),
                      minItems: 1),
              }, required: [
                if (operation == 'set_paused') 'paused',
                if (operation == 'select_files') 'fileIndices'
              ], oneOfRequired: const [
                ['jobId'],
                ['jobIds']
              ]),
        output: ObjectSchema({
          'job': _downloadJobSchema,
          'task': _downloadTaskSchema,
          'deletedFiles': const ArraySchema(ObjectSchema({
            'index': IntegerSchema(minimum: 0),
            'path': _idSchema,
          }, required: [
            'index',
            'path'
          ])),
          'results': ArraySchema(ObjectSchema({
            'index': const IntegerSchema(minimum: 0),
            'source': _idSchema,
            'jobId': _idSchema,
            'status': const StringSchema(values: ['completed', 'failed']),
            'job': _downloadJobSchema,
            'task': _downloadTaskSchema,
            'error': const ObjectSchema({}, additionalProperties: true),
          }, required: const [
            'index',
            'status'
          ], oneOfRequired: const [
            ['job'],
            ['error']
          ])),
        }, oneOfRequired: const [
          ['job'],
          ['results']
        ]),
      );

  @override
  _DownloadJson decodeInput(JsonMap json) => _DownloadJson(json);

  Future<JsonMap> _operate(
      String target, JsonMap json, Invocation invocation) async {
    if (operation == 'delete') {
      final outcome = await deletion.invokeJson(
          'download.delete',
          {
            'jobId': target,
            if (json['fileIndices'] != null) 'fileIndices': json['fileIndices']
          },
          invocation);
      switch (outcome) {
        case Completed(:final value):
          return value.toJson();
        case Failed(:final failure):
          throw failure;
        case NeedsDecision():
          throw StateError('Delete does not produce decisions.');
      }
    }
    final Job job;
    if (operation == 'add') {
      final ref = _resolveRef(
          downloads,
          json['backend'] == null
              ? const DownloadBackendRef.builtin()
              : DownloadBackendRef.fromJson(json['backend'] as JsonMap));
      if (ref.kind != QbittorrentDownloadBackend.kind &&
          json['category'] != null) {
        throw const Failure(FailureCode.invalidInput,
            'category is only supported by the qbittorrent backend.');
      }
      if (ref.kind != HttpDownloadBackend.kind && json['checksum'] != null) {
        throw const Failure(FailureCode.invalidInput,
            'checksum is only supported by the http backend.');
      }
      if (ref.kind != HttpDownloadBackend.kind && json['connections'] != null) {
        throw const Failure(FailureCode.invalidInput,
            'connections is only supported by the http backend.');
      }
      final chosen = downloads.backends.resolve(ref);
      if (!await downloads.executor.isEnabled()) {
        throw const Failure(FailureCode.unavailable, 'Downloader is disabled.');
      }
      final directory = json['downloadDirectory'] as String?;
      if (directory != null) {
        // A directory on another machine is that machine's path: only its
        // qBittorrent can say whether it is valid.
        if (chosen is QbittorrentDownloadBackend && !chosen.local) {
          if (directory.trim().isEmpty || directory != directory.trim()) {
            throw const Failure(FailureCode.invalidInput,
                'Use a directory without surrounding whitespace.');
          }
        } else {
          validateDownloadDirectory(directory);
        }
      }
      final isHttp = ref.kind == HttpDownloadBackend.kind;
      if (isHttp && json['fileIndices'] != null) {
        throw const Failure(FailureCode.invalidInput,
            'The http backend downloads one file; fileIndices does not apply.');
      }
      final prepared = isHttp
          ? HttpDownloadBackend.prepare(target,
              checksum: json['checksum'] as JsonMap?)
          : await sources.prepare(target);
      final indices = (json['fileIndices'] as List?)?.cast<int>();
      if (indices != null && indices.toSet().length != indices.length) {
        throw const Failure(
            FailureCode.invalidInput, 'File indices must be unique.');
      }
      job = await downloads.add(
          DownloadRequest(
            source: prepared.source,
            infoHash: prepared.infoHash,
            title: prepared.title,
            downloadDirectory: directory,
            createFolderForTask: json['createFolderForTask'] as bool?,
            fileIndices: (json['fileIndices'] as List?)?.cast<int>(),
            checksum: prepared.checksum,
            connections: isHttp ? json['connections'] as int? : null,
            category: json['category'] as String?,
          ),
          backend: ref,
          invocation: invocation);
    } else if (operation == 'read') {
      return downloads.read(target);
    } else if (operation == 'import') {
      return downloads.importCompleted(target);
    } else if (operation == 'select_files') {
      return downloads.selectFiles(
          target, (json['fileIndices'] as List).cast<int>());
    } else {
      job = switch (operation) {
        'pause' => await downloads.pause(target),
        'resume' => await downloads.resume(target),
        'set_paused' => json['paused'] as bool
            ? await downloads.pause(target)
            : await downloads.resume(target),
        _ => await downloads.remove(target),
      };
    }
    return {'job': job.toJson()};
  }

  @override
  Future<Outcome<_DownloadJson>> run(
      _DownloadJson input, Invocation invocation) async {
    final json = input.json;
    if (operation == 'delete' &&
        json['fileIndices'] != null &&
        json.containsKey('jobIds')) {
      throw const Failure(FailureCode.invalidInput,
          'fileIndices are per download; use jobId, not jobIds.');
    }
    final field = operation == 'add' ? 'source' : 'jobId';
    final batchField = operation == 'add' ? 'sources' : 'jobIds';
    if (operation == 'add') _checkSources(json);
    if (!json.containsKey(batchField)) {
      return Completed(_DownloadJson(
          await _operate(json[field] as String, json, invocation)));
    }
    final targets = (json[batchField] as List).cast<String>();
    final results = <JsonMap>[];
    for (var i = 0; i < targets.length; i++) {
      final identity = {'index': i, field: targets[i]};
      try {
        results.add({
          ...identity,
          'status': 'completed',
          ...await _operate(targets[i], json,
              Invocation(origin: invocation.origin, id: '${invocation.id}/$i'))
        });
      } on Failure catch (failure) {
        results
            .add({...identity, 'status': 'failed', 'error': failure.toJson()});
      } catch (error) {
        results.add({
          ...identity,
          'status': 'failed',
          'error':
              Failure(FailureCode.internal, 'Download operation failed: $error')
                  .toJson()
        });
      }
    }
    return Completed(_DownloadJson({'results': results}));
  }

  /// A source is a plain string; options sit next to it, not inside it.
  static void _checkSources(JsonMap json) {
    const what =
        'a magnet URI, an HTTP(S) torrent URL or a local .torrent path; '
        'put options such as backend or downloadDirectory next to it as '
        'top-level fields';
    if (json.containsKey('source') && json['source'] is! String) {
      throw const Failure(
          FailureCode.invalidInput, 'source must be a string: $what.');
    }
    final many = json['sources'];
    if (json.containsKey('sources') &&
        (many is! List || many.any((source) => source is! String))) {
      throw const Failure(FailureCode.invalidInput,
          'sources must be an array of strings, each $what.');
    }
  }
}

final class _DeleteCapability implements Capability {
  _DeleteCapability(DownloadService downloads)
      : actions = [_DeleteAction(downloads)];
  @override
  final List<Action> actions;
}

final class _DeleteAction extends Action<_DownloadJson, _DownloadJson> {
  _DeleteAction(this.downloads);
  final DownloadService downloads;
  @override
  ActionSpec get spec => ActionSpec(
        id: 'download.delete',
        title: 'Delete download',
        description:
            'Delete one session and its contained data, or only the files at fileIndices.',
        effect: Effect.destructive,
        input: const ObjectSchema({
          'jobId': _idSchema,
          'fileIndices': ArraySchema(IntegerSchema(minimum: 0), minItems: 1),
        }, required: [
          'jobId'
        ]),
        output: ObjectSchema({
          'job': _downloadJobSchema,
          'task': _downloadTaskSchema,
          'deletedFiles': const ArraySchema(ObjectSchema({
            'index': IntegerSchema(minimum: 0),
            'path': _idSchema,
          }, required: [
            'index',
            'path'
          ])),
        }, required: const [
          'job'
        ]),
      );
  @override
  _DownloadJson decodeInput(JsonMap json) => _DownloadJson(json);
  @override
  Future<Outcome<_DownloadJson>> run(
          _DownloadJson input, Invocation invocation) async =>
      Completed(_DownloadJson(input.json['fileIndices'] != null
          ? await downloads.deleteFiles(input.json['jobId'] as String,
              (input.json['fileIndices'] as List).cast<int>())
          : {
              'job': (await downloads.remove(input.json['jobId'] as String,
                      deleteData: true))
                  .toJson()
            }));
}

final class _WaitFilesAction extends Action<_DownloadJson, _DownloadJson> {
  _WaitFilesAction(this.downloads);
  final DownloadService downloads;
  @override
  ActionSpec get spec => const ActionSpec(
        id: 'download.wait_files',
        title: 'Wait for download files',
        description:
            'Wait until a video file of the download jobId is complete, verified and registered in the library, and return it. known lists the file indices you have already handled; those are never returned again. Each file has the same facts as an entry of download.read task.files, including media. Returns at once if such files already exist. Otherwise it returns when one completes, when the download has ended (state succeeded, failed or cancelled: ended is true and files holds every remaining one, possibly none), or after waitSeconds (default 300, at most 300) with no files and timedOut true. Reports facts only; it binds nothing.',
        effect: Effect.read,
        input: ObjectSchema({
          'jobId': _idSchema,
          'known': ArraySchema(IntegerSchema(minimum: 0)),
          'waitSeconds': IntegerSchema(minimum: 0, maximum: 300),
        }, required: [
          'jobId'
        ]),
        output: ObjectSchema({
          'jobId': _idSchema,
          'state': StringSchema(),
          'files': ArraySchema(ObjectSchema({}, additionalProperties: true)),
          'ended': BooleanSchema(),
          'timedOut': BooleanSchema(),
        }, required: [
          'jobId',
          'state',
          'files',
          'ended',
          'timedOut'
        ]),
      );
  @override
  _DownloadJson decodeInput(JsonMap json) => _DownloadJson(json);
  @override
  Future<Outcome<_DownloadJson>> run(
          _DownloadJson input, Invocation invocation) async =>
      Completed(_DownloadJson(await downloads.waitFiles(
          input.json['jobId'] as String,
          ((input.json['known'] as List?) ?? const []).cast<int>().toSet(),
          (input.json['waitSeconds'] as num?)?.toInt() ?? 300)));
}
