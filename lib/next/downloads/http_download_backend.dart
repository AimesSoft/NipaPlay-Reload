import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:nipa_harness/nipa_harness.dart';
import 'package:nipaplay/models/torrent_task.dart';
import 'package:nipaplay/services/app_http_proxy.dart';
import 'package:nipaplay/services/system_proxy_service.dart';
import 'package:nipaplay/utils/http_byte_range.dart';
import 'package:path/path.dart' as p;

import 'download_backend.dart';
import 'download_paths.dart';

/// A plain HTTP(S) file download: one URL, one file. The agent chose HTTP
/// explicitly (`backend: {kind: "http"}`); nothing here guesses what the file
/// is. Sessions are the backend's own (a JSON file each under [stateDirectory]),
/// the partial data lives next to the final path as `NAME.nipaplay-part` and is
/// renamed only once complete and, if asked, checksum-verified, so the media
/// scanner never sees half a file.
final class HttpDownloadBackend implements DownloadBackend, RecoverableDownloadBackend {
  HttpDownloadBackend(
      {required this.defaultDirectory,
      this.stateDirectory,
      HttpClient Function()? clientFactory,
      DateTime Function()? clock,
      Duration Function(int failures)? retryDelay,
      this.connectTimeout = const Duration(seconds: 30),
      this.idleTimeout = const Duration(seconds: 60)})
      : _clientFactory = clientFactory,
        _now = clock ?? (() => DateTime.now().toUtc()),
        _retryDelay = retryDelay ?? _defaultRetryDelay;

  static const kind = 'http';
  static const partSuffix = '.nipaplay-part';
  static const checksumAlgorithms = ['md5', 'sha1', 'sha256'];

  /// The download directory setting builtin uses.
  final Future<String> Function() defaultDirectory;

  /// Where sessions are kept; the runtime sets it once the data root is known.
  Directory? stateDirectory;
  final HttpClient Function()? _clientFactory;
  final DateTime Function() _now;
  final Duration Function(int failures) _retryDelay;
  final Duration connectTimeout, idleTimeout;

  static Duration _defaultRetryDelay(int failures) =>
      Duration(seconds: [1, 2, 5, 10, 30][(failures - 1).clamp(0, 4)]);

  final _sessions = <String, _Session>{};
  final _adding = <String, (_TransferStop, Future<DownloadSnapshot>)>{};
  Future<void>? _loaded;
  bool get hasLoadedState => _loaded != null;
  bool _closed = false;

  @override
  DownloadBackendRef get reference => const DownloadBackendRef(kind: kind);
  @override
  String? get credentialRef => null;

  /// Validates [source] and derives the identity: `http-` plus the SHA-1 of
  /// the request URL without fragment, scheme and host lower-cased, default
  /// port dropped. The prefix keeps it apart from BT info hashes.
  static DownloadRequest prepare(String source,
      {String? downloadDirectory,
      bool? createFolderForTask,
      JsonMap? checksum}) {
    final uri = _parse(source);
    if (checksum != null) {
      final algorithm = checksum['algorithm'];
      final value = checksum['value'];
      final length = const {'md5': 32, 'sha1': 40, 'sha256': 64}[algorithm];
      if (length == null ||
          value is! String ||
          !RegExp('^[0-9a-fA-F]{$length}\$').hasMatch(value)) {
        throw const Failure(FailureCode.invalidInput,
            'checksum needs algorithm md5, sha1 or sha256 and a hexadecimal value of that length.');
      }
    }
    final normalized = _normalize(uri);
    return DownloadRequest(
        source: source.trim(),
        infoHash: 'http-${sha1.convert(utf8.encode(normalized))}',
        title: _urlName(uri) ?? uri.host,
        downloadDirectory: downloadDirectory,
        createFolderForTask: createFolderForTask,
        checksum: checksum == null
            ? null
            : {
                'algorithm': checksum['algorithm'],
                'value': (checksum['value'] as String).toLowerCase()
              });
  }

  static Uri _parse(String source) {
    final uri = Uri.tryParse(source.trim());
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      throw const Failure(FailureCode.invalidInput,
          'The http backend only downloads http:// and https:// addresses.');
    }
    if (uri.host.isEmpty) {
      throw const Failure(
          FailureCode.invalidInput, 'The address must contain a host.');
    }
    return uri;
  }

  static String _normalize(Uri uri) {
    final defaultPort = uri.scheme == 'https' ? 443 : 80;
    final path = uri.path.isEmpty ? '/' : uri.normalizePath().path;
    return '${uri.scheme}://${uri.userInfo.isEmpty ? '' : '${uri.userInfo}@'}'
        '${uri.host}${uri.port == defaultPort ? '' : ':${uri.port}'}$path'
        '${uri.hasQuery ? '?${uri.query}' : ''}';
  }

  // ---------------------------------------------------------------- client

  HttpClient _client() {
    final client = (_clientFactory ?? _systemClient)();
    client.autoUncompress = false;
    client.connectionTimeout = connectTimeout;
    return client;
  }

  /// The same proxy resolution the rest of the app uses: the HTTP proxy
  /// setting, else the system proxy; certificate trust comes from the global
  /// HttpOverrides. Loopback is never proxied.
  static HttpClient _systemClient() => HttpClient()
    ..findProxy = (uri) => uri.host == 'localhost' ||
            InternetAddress.tryParse(uri.host)?.isLoopback == true
        ? 'DIRECT'
        : AppHttpProxy.findProxy(uri, SystemProxyService.instance.findProxy);

  Future<_Opened> _open(Uri uri,
      {int offset = 0,
      String? ifRange,
      _TransferStop? abort,
      _DownloadConnection? reuse,
      String method = 'GET',
      String? range}) async {
    if (reuse == null) await _ensureProxySettings();
    if (abort?.isStopped == true) throw const HttpException('Transfer stopped');
    final connection = reuse ?? _DownloadConnection(_client());
    final client = connection.client;
    final detach = abort?.listen(connection.close);
    try {
      final request = method == 'HEAD'
          ? await client.headUrl(uri).timeout(connectTimeout)
          : await client.getUrl(uri).timeout(connectTimeout);
      request.followRedirects = true;
      request.maxRedirects = 10;
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      if (range != null) {
        request.headers.set(HttpHeaders.rangeHeader, range);
        if (ifRange != null) request.headers.set('if-range', ifRange);
      } else if (offset > 0) {
        request.headers.set(HttpHeaders.rangeHeader, 'bytes=$offset-');
        if (ifRange != null) request.headers.set('if-range', ifRange);
      }
      final response = await request.close().timeout(connectTimeout);
      var finalUri = uri;
      for (final hop in response.redirects) {
        finalUri = finalUri.resolveUri(hop.location);
      }
      if (abort?.isStopped == true) {
        throw const HttpException('Transfer stopped');
      }
      return _Opened(connection, response, finalUri);
    } catch (_) {
      connection.close();
      rethrow;
    } finally {
      detach?.call();
    }
  }

  Future<void> _ensureProxySettings() async {
    if (_clientFactory == null) await SystemProxyService.instance.initialize();
  }

  // --------------------------------------------------------------- preview

  /// Facts about [source] without downloading it or creating a task: HEAD,
  /// or a GET of `Range: bytes=0-0` (closed after the headers) when the
  /// server will not answer HEAD.
  Future<JsonMap> preview(String source) async {
    final uri = _parse(source);
    await _ensureProxySettings();
    _Opened? opened;
    var method = 'HEAD';
    try {
      try {
        opened = await _open(uri, method: 'HEAD');
        if (opened.response.statusCode >= 400) {
          opened.connection.close();
          opened = null;
        }
      } on Exception catch (_) {
        opened = null;
      }
      if (opened == null) {
        method = 'GET';
        opened = await _open(uri, method: 'GET', range: 'bytes=0-0');
      }
      final r = opened.response;
      final headers = r.headers;
      final partial = r.statusCode == HttpStatus.partialContent;
      final range = partial ? _responseRange(r) : null;
      final validProbe = range != null && range.start == 0;
      // A one-byte probe's Content-Length is never the whole file size.
      final length = partial
          ? (validProbe ? range.total : null)
          : (r.contentLength >= 0 ? r.contentLength : null);
      final advertised =
          (headers.value(HttpHeaders.acceptRangesHeader) ?? '').toLowerCase();
      return {
        'backend': kind,
        'url': uri.toString(),
        'finalUrl': opened.uri.toString(),
        'redirects': r.redirects.length,
        'statusCode': r.statusCode,
        'method': method == 'HEAD' ? 'HEAD' : 'GET Range 0-0',
        'contentLength': length,
        'contentType': headers.value(HttpHeaders.contentTypeHeader),
        'acceptRanges':
            method == 'GET' ? validProbe : advertised.contains('bytes'),
        'fileName': _responseName(headers, opened.uri),
        'lastModified': headers.value(HttpHeaders.lastModifiedHeader),
        'etag': headers.value(HttpHeaders.etagHeader),
      };
    } on Exception catch (error) {
      throw _classify(error, 'Preview');
    } finally {
      if (opened != null) opened.connection.close();
    }
  }

  // ----------------------------------------------------------------- state

  @override
  Future<void> initialize() => _loaded ??= _load();

  Future<void> _load() async {
    final directory = stateDirectory;
    if (directory == null) {
      throw const Failure(FailureCode.internal,
          'The http download backend has no state directory.');
    }
    if (!await directory.exists()) return;
    await for (final entry in directory.list()) {
      if (entry is! File || !entry.path.endsWith('.json')) continue;
      try {
        final session = _Session.fromJson(
            jsonDecode(await entry.readAsString()) as JsonMap, _now());
        session.bytes = await _diskBytes(session);
        _sessions[session.id] = session;
      } on Object {
        // An unreadable record is not a download; leave the file alone.
      }
    }
  }

  @override
  void recoverTransfer(String handle) {
    final session = _session(handle);
    if (!session.paused && !session.finished && session.failure == null) {
      _start(session, null);
    }
  }

  Future<int> _diskBytes(_Session s) async {
    final done = File(s.filePath);
    if (s.finished) return await done.exists() ? await done.length() : 0;
    final part = File(s.partPath);
    final segments = s.segments;
    final length = await part.exists() ? await part.length() : 0;
    if (segments != null) {
      await _recoverSegments(s, length);
      return s.bytes;
    }
    return length;
  }

  /// A partial file can be truncated while paused or between launches. Cap
  /// every range before preallocation creates a zero-filled tail. Save any
  /// correction first so another restart cannot mistake those zeros for data.
  Future<void> _recoverSegments(_Session s, int length) async {
    var changed = false;
    var saved = 0;
    for (final segment in s.segments!) {
      final available =
          (length - segment.start).clamp(0, segment.end - segment.start);
      final done = segment.done.clamp(0, available);
      changed |= done != segment.done;
      segment.done = done;
      saved += done;
    }
    s.bytes = saved;
    if (changed) await _persist(s);
  }

  /// Writes are serialized: segment progress is saved while workers run, and
  /// two writers must never share the temporary file.
  Future<void> _persist(_Session s) {
    final next = s.persisting.then((_) => _write(s));
    s.persisting = next.then((_) {}, onError: (Object _) {});
    return next;
  }

  void _persistSoon(_Session s) {
    if (s.sinceSaved.elapsedMilliseconds < 300) return;
    s.sinceSaved.reset();
    unawaited(_persist(s).catchError((Object _) {}));
  }

  Future<void> _write(_Session s) async {
    final directory = stateDirectory!;
    await directory.create(recursive: true);
    final file = File(p.join(directory.path, '${s.id}.json'));
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(jsonEncode(s.toJson()), flush: true);
    await temp.rename(file.path);
  }

  Future<void> close() async {
    _closed = true;
    for (final (stop, _) in _adding.values) {
      stop.stop();
    }
    for (final session in _sessions.values) {
      session.stop?.stop();
    }
    await Future.wait([
      // The caller of add() receives any error, including cancellation.
      for (final (_, result) in _adding.values)
        result.then<void>((_) {}, onError: (Object _) {}),
      for (final session in _sessions.values)
        if (session.worker != null) session.worker!
    ]);
  }

  // --------------------------------------------------------------- reading

  @override
  Future<List<DownloadSnapshot>> list() async {
    await initialize();
    return [for (final s in _sessions.values) _snapshot(s, observe: false)];
  }

  @override
  Future<DownloadSnapshot> read(String handle) async {
    await initialize();
    return _snapshot(_session(handle));
  }

  _Session _session(String handle) =>
      _sessions[handle] ??
      (throw const Failure(
          FailureCode.notFound, 'HTTP download session is missing.'));

  @override
  Future<int?> readSize(DownloadFile file) async {
    final local = File(file.location.path);
    return await local.exists() ? await local.length() : null;
  }

  DownloadSnapshot _snapshot(_Session s, {bool observe = true}) {
    final now = _now();
    final size = s.expectedSize;
    final progressBase =
        s.lastProgress != null && s.lastProgress!.isAfter(s.idleSince)
            ? s.lastProgress!
            : s.idleSince;
    final previousBytes = s.readBytes ?? s.bytes;
    final sampleSeconds = s.readAt == null
        ? 0.0
        : now.difference(s.readAt!).inMilliseconds / 1000;
    if (observe) {
      s.readBytes = s.bytes;
      s.readAt = now;
    }
    s.samples.removeWhere(
        (sample) => now.difference(sample.at) > const Duration(seconds: 5));
    final speed = s.finished || s.paused || s.samples.isEmpty
        ? 0
        : ((s.received - s.samples.first.received) /
                (now.difference(s.samples.first.at).inMilliseconds / 1000)
                    .clamp(1.0, 5.0))
            .round();
    final state = s.failure != null
        ? 'failed'
        : s.finished
            ? 'finished'
            : s.verifying
                ? 'verifying'
                : s.paused
                    ? 'paused'
                    : s.lastError != null
                        ? 'retrying'
                        : 'downloading';
    final file = DownloadFile(
        location: DownloadLocation(path: s.filePath, isLocal: true),
        expectedSize: size ?? 0,
        isVideo: TorrentTaskFile.videoExtensions
            .contains(p.extension(s.fileName).toLowerCase()),
        completedBytes: s.finished || size != null ? s.bytes : null);
    return DownloadSnapshot(
      handle: s.id,
      infoHash: s.infoHash,
      title: s.fileName,
      output: DownloadLocation(path: s.outputDirectory, isLocal: true),
      completed: s.bytes,
      total: size ?? 0,
      finished: s.finished,
      paused: s.paused,
      state: state,
      downloadSpeedBytesPerSecond: speed,
      failure: s.failure,
      checksum: s.checksum,
      health: {
        'observedAt': now.toIso8601String(),
        'observingSince': s.idleSince.toIso8601String(),
        'lastProgressAt': s.lastProgress?.toIso8601String(),
        'secondsWithoutProgress': now.difference(progressBase).inSeconds,
        'sampleSeconds': sampleSeconds,
        'checkedBytesChange': s.bytes - previousBytes,
        'connectedPeers': null,
        'seenPeers': null,
        'connectingPeers': null,
        'queuedPeers': null,
        'deadPeers': null,
        'sources': null,
        'seeders': null,
        'pieceAvailability': null,
        'availabilityReason': 'HTTP downloads have a single server, no peers',
        'fileSelectionSupported': false,
        'filePrioritySupported': false,
        'http': {
          'url': s.url,
          'finalUrl': s.finalUrl,
          'statusCode': s.statusCode,
          'contentType': s.contentType,
          'acceptRanges': s.acceptRanges,
          'resume': s.resume,
          'etag': s.etag,
          'lastModified': s.lastModified,
          'partialFile': s.finished ? null : s.partPath,
          'connections': {
            'requested': s.connectionsRequested,
            'used': s.connectionsUsed,
            'reason': s.connectionsReason,
            if (s.segments != null)
              'segments': [
                for (final segment in s.segments!)
                  {
                    'start': segment.start,
                    'end': segment.end,
                    'completedBytes': segment.done,
                  }
              ],
          },
          'retries': s.retries,
          'lastError': s.lastError,
          'lastErrorAt': s.lastErrorAt?.toIso8601String(),
        },
      },
      files: [file],
    );
  }

  // ------------------------------------------------------------------- add

  @override
  Future<DownloadSnapshot> add(DownloadRequest request,
      {Future<void>? stopRequested}) async {
    await initialize();
    final uri = _parse(request.source);
    final id = request.infoHash.startsWith('http-')
        ? request.infoHash.substring(5)
        : sha1.convert(utf8.encode(_normalize(uri))).toString();
    if (_closed) throw const DownloadAddStopped();
    final known = _sessions[id];
    if (known != null) return _snapshot(known);
    // Overlapping adds for the same URL share both the initial response and
    // the state file. No second writer can publish the same session.
    final pending = _adding[id];
    if (pending != null) return pending.$2;
    final abort = _TransferStop();
    unawaited(stopRequested?.then((_) => abort.stop()));
    final result = _add(request, uri, id, abort).whenComplete(() {
      _adding.remove(id);
    });
    _adding[id] = (abort, result);
    return result;
  }

  Future<DownloadSnapshot> _add(
      DownloadRequest request, Uri uri, String id, _TransferStop abort) async {
    File? reserved;
    _Opened opened;
    var handedOver = false;
    try {
      opened = await _open(uri, abort: abort);
    } on Exception catch (error) {
      if (abort.isStopped) throw const DownloadAddStopped();
      throw _classify(error, 'Download');
    }
    try {
      final status = opened.response.statusCode;
      if (status != 200) {
        final failure = _statusFailure(status, opened.response.reasonPhrase);
        throw failure ?? _transientStatus(status, opened.response.reasonPhrase);
      }
      final headers = opened.response.headers;
      final name = _responseName(headers, opened.uri);
      var directory = request.downloadDirectory ?? await defaultDirectory();
      if (request.createFolderForTask == true) {
        directory = p.join(directory, p.withoutExtension(name));
      }
      final created = !await Directory(directory).exists();
      await Directory(directory).create(recursive: true);
      final (fileName, part) = await _reservePart(directory, name);
      reserved = part;
      final advertised =
          (headers.value(HttpHeaders.acceptRangesHeader) ?? '').toLowerCase();
      final session = _Session(
          id: id,
          infoHash: request.infoHash,
          url: request.source.trim(),
          outputDirectory: p.normalize(directory),
          fileName: fileName,
          createdFolder: created && request.createFolderForTask == true,
          checksumRequest: request.checksum,
          now: _now());
      session.finalUrl = opened.uri.toString();
      session.statusCode = status;
      session.expectedSize = opened.response.contentLength >= 0
          ? opened.response.contentLength
          : null;
      session.contentType = headers.value(HttpHeaders.contentTypeHeader);
      session.etag = headers.value(HttpHeaders.etagHeader);
      session.lastModified = headers.value(HttpHeaders.lastModifiedHeader);
      session.acceptRanges = advertised.isEmpty
          ? null
          : advertised.contains('bytes')
              ? true
              : false;
      if (abort.isStopped) throw const DownloadAddStopped();
      _plan(session, request.connections ?? 1);
      await _persist(session);
      _sessions[id] = session;
      reserved = null; // Owned by the committed session, including after pause.
      if (session.segments == null) {
        handedOver = true;
        _start(session, opened);
      } else {
        // The first response was a whole-file GET; the segments ask for
        // their own ranges.
        _start(session, null);
      }
      return _snapshot(session);
    } finally {
      if (!handedOver) opened.connection.close();
      if (reserved != null) {
        try {
          await reserved.delete();
        } on FileSystemException {
          // Preserve the original error if cleanup itself is unavailable.
        }
      }
    }
  }

  /// Exclusive creation also covers two different URLs that resolve to the
  /// same file name before either session has finished saving its state.
  Future<(String, File)> _reservePart(String directory, String name) async {
    final extension = p.extension(name);
    final stem = p.basenameWithoutExtension(name);
    for (var n = 0;; n++) {
      final candidate = n == 0 ? name : '$stem ($n)$extension';
      final path = p.normalize(p.join(directory, candidate));
      final part = File('$path$partSuffix');
      if (_sessions.values
              .any((s) => s.filePath == path || s.filePath == part.path) ||
          await FileSystemEntity.type(path, followLinks: false) !=
              FileSystemEntityType.notFound) {
        continue;
      }
      try {
        return (candidate, await part.create(exclusive: true));
      } on PathExistsException {
        continue;
      }
    }
  }

  // ------------------------------------------------------------- controls

  @override
  Future<void> pause(String handle) async {
    final s = _session(handle);
    s.paused = true;
    await _stop(s);
    await _persist(s);
  }

  @override
  Future<void> resume(String handle) async {
    final s = _session(handle);
    if (s.failure != null) {
      throw Failure(FailureCode.conflict,
          'The download failed (${s.failure!.message}); remove it and add it again.');
    }
    final wasPaused = s.paused;
    s.paused = false;
    if (wasPaused) {
      s.idleSince = _now();
      s.lastProgress = null;
    }
    await _persist(s);
    if (!s.finished) _start(s, null);
  }

  @override
  Future<void> remove(String handle) async {
    final s = _session(handle);
    await _stop(s);
    _sessions.remove(handle);
    await s.persisting;
    final record = File(p.join(stateDirectory!.path, '$handle.json'));
    if (await record.exists()) await record.delete();
  }

  @override
  Future<void> delete(String handle) async {
    final s = _session(handle);
    await checkedDownloadPath(s.outputDirectory, s.filePath);
    await checkedDownloadPath(s.outputDirectory, s.partPath);
    await remove(handle);
    for (final path in [s.filePath, s.partPath]) {
      final file = File(path);
      if (await file.exists()) await file.delete();
    }
    if (s.createdFolder) {
      final directory = Directory(s.outputDirectory);
      if (await directory.exists() && await directory.list().isEmpty) {
        await directory.delete();
      }
    }
  }

  Future<void> _stop(_Session s) async {
    s.stop?.stop();
    await s.worker;
  }

  // ---------------------------------------------------------------- worker

  void _start(_Session s, _Opened? first) {
    if (s.worker != null || _closed) {
      first?.connection.close();
      return;
    }
    final stop = s.stop = _TransferStop();
    s.worker = _work(s, first, stop).whenComplete(() {
      s.worker = null;
      s.stop = null;
    });
  }

  Future<void> _work(_Session s, _Opened? first, _TransferStop stop) async {
    if (s.segments != null) {
      first?.connection.close();
      first = null;
      if (await _workSegments(s, stop)) return;
    }
    await _workSingle(s, first, stop);
  }

  Future<void> _workSingle(
      _Session s, _Opened? first, _TransferStop stop) async {
    var failures = 0;
    while (!stop.isStopped && !_closed) {
      _Opened? opened = first;
      first = null;
      final before = s.received;
      try {
        var offset = 0;
        if (opened == null) {
          offset = await _partBytes(s);
          if (offset > 0 && s.acceptRanges == false) {
            await _truncate(s);
            offset = 0;
          }
          opened = await _open(Uri.parse(s.url),
              offset: offset, ifRange: _validator(s), abort: stop);
        }
        var outcome = await _receive(s, opened, offset, stop);
        while (outcome == _Outcome.nextRange && !stop.isStopped) {
          offset = s.bytes;
          opened = await _open(Uri.parse(s.url),
              offset: offset,
              ifRange: _validator(s),
              abort: stop,
              reuse: opened!.connection);
          outcome = await _receive(s, opened, offset, stop);
        }
        if (stop.isStopped || outcome == _Outcome.aborted) return;
        if (outcome == _Outcome.restart) {
          failures = 0;
          continue;
        }
        s.lastError = null;
        await _finalize(s);
        return;
      } on Failure catch (failure) {
        if (!failure.retryable) {
          s.failure = failure;
          s.lastError = null;
          await _persist(s);
          return;
        }
        s.noteError(failure.message, _now());
      } on Exception catch (error) {
        if (stop.isStopped) return;
        final failure = _classify(error, 'Download');
        if (!failure.retryable) {
          s.failure = failure;
          await _persist(s);
          return;
        }
        s.noteError(failure.message, _now());
      } finally {
        opened?.connection.close();
      }
      if (stop.isStopped) return;
      failures = s.received > before ? 1 : failures + 1;
      s.retries++;
      await stop.wait(_retryDelay(failures));
    }
  }

  // -------------------------------------------------------------- segments

  /// Decides how many connections this download uses: one unless the agent
  /// asked for more and the server sent `Accept-Ranges: bytes` and a length.
  void _plan(_Session s, int requested) {
    s.connectionsRequested = requested;
    s.connectionsUsed = 1;
    s.connectionsReason = null;
    s.segments = null;
    if (requested <= 1) return;
    final size = s.expectedSize;
    if (s.acceptRanges != true) {
      s.connectionsReason = 'no_range';
    } else if (size == null) {
      s.connectionsReason = 'unknown_length';
    } else if (size < 2) {
      s.connectionsReason = 'too_small';
    } else {
      final used = requested < size ? requested : size;
      final step = size ~/ used;
      s.segments = [
        for (var i = 0; i < used; i++)
          _Segment(i * step, i == used - 1 ? size : (i + 1) * step)
      ];
      s.connectionsUsed = used;
      s.connectionsReason = used < requested ? 'too_small' : null;
    }
  }

  String? _validator(_Session s) =>
      s.etag != null && !s.etag!.startsWith('W/') ? s.etag : s.lastModified;

  /// Runs the segments in parallel until the file is complete, stopped or
  /// failed. Returns true when the worker is finished, false when the server
  /// turned out not to serve ranges and the single connection must go on.
  Future<bool> _workSegments(_Session s, _TransferStop stop) async {
    var replans = 0;
    while (!stop.isStopped && !_closed) {
      final segments = s.segments!;
      final total = s.expectedSize!;
      final part = File(s.partPath);
      try {
        final handle = await part.open(mode: FileMode.append);
        try {
          final length = await handle.length();
          await _recoverSegments(s, length);
          if (length != total) await handle.truncate(total);
        } finally {
          await handle.close();
        }
      } on FileSystemException catch (error) {
        s.noteError(error.toString(), _now());
        await stop.wait(_retryDelay(1));
        continue;
      }
      final halt = _TransferStop();
      var next = _Switch.none;
      void leave(_Switch why) {
        if (next == _Switch.none) next = why;
        halt.stop();
      }

      final detach = stop.listen(halt.stop);
      try {
        await Future.wait([
          for (final segment in segments)
            if (!segment.complete) _runSegment(s, segment, halt, leave)
        ]);
      } finally {
        detach();
        halt.stop();
      }
      if (stop.isStopped || _closed || s.failure != null) {
        await _persist(s);
        return true;
      }
      if (next == _Switch.single || (next == _Switch.replan && ++replans > 3)) {
        s.connectionsUsed = 1;
        s.connectionsReason ??= 'range_ignored';
        s.segments = null;
        await _truncate(s);
        await _persist(s);
        return false;
      }
      if (next == _Switch.replan) {
        await _truncate(s);
        _plan(s, s.connectionsRequested);
        await _persist(s);
        if (s.segments == null) return false;
        continue;
      }
      if (segments.every((segment) => segment.complete)) {
        s.lastError = null;
        await _finalize(s);
        return true;
      }
    }
    await _persist(s);
    return true;
  }

  Future<void> _runSegment(_Session s, _Segment segment, _TransferStop halt,
      void Function(_Switch) leave) async {
    var failures = 0;
    while (!halt.isStopped && !segment.complete) {
      final before = segment.done;
      _Opened? opened;
      try {
        _Outcome outcome;
        do {
          opened = await _open(Uri.parse(s.url),
              range: 'bytes=${segment.next}-${segment.end - 1}',
              ifRange: _validator(s),
              abort: halt,
              reuse: opened?.connection);
          outcome = await _receiveSegment(s, segment, opened, halt, leave);
        } while (outcome == _Outcome.nextRange && !halt.isStopped);
        if (halt.isStopped || outcome == _Outcome.aborted) return;
        if (segment.complete) {
          segment.error = null;
          _refreshError(s);
          return;
        }
        throw Failure(FailureCode.unavailable,
            'The server ended a segment at ${segment.done} of ${segment.end - segment.start} bytes.',
            retryable: true);
      } on Failure catch (failure) {
        if (halt.isStopped) return;
        if (!failure.retryable) {
          s.failure = failure;
          s.lastError = null;
          halt.stop();
          return;
        }
        segment.error = failure.message;
        s.noteError(failure.message, _now());
      } on Exception catch (error) {
        if (halt.isStopped) return;
        final failure = _classify(error, 'Download');
        if (!failure.retryable) {
          s.failure = failure;
          halt.stop();
          return;
        }
        segment.error = failure.message;
        s.noteError(failure.message, _now());
      } finally {
        opened?.connection.close();
      }
      if (halt.isStopped) return;
      failures = segment.done > before ? 1 : failures + 1;
      s.retries++;
      await halt.wait(_retryDelay(failures));
    }
  }

  void _refreshError(_Session s) {
    s.lastError = s.segments?.where((x) => x.error != null).firstOrNull?.error;
  }

  Future<_Outcome> _receiveSegment(_Session s, _Segment segment, _Opened opened,
      _TransferStop halt, void Function(_Switch) leave) async {
    final response = opened.response;
    final status = response.statusCode;
    final headers = response.headers;
    final anyDone = s.segments!.any((x) => x.done > 0);
    if (status == HttpStatus.ok ||
        status == HttpStatus.requestedRangeNotSatisfiable) {
      // The range was not honoured, or the file under it changed (If-Range).
      final length =
          response.contentLength >= 0 ? response.contentLength : null;
      final etag = headers.value(HttpHeaders.etagHeader);
      final modified = headers.value(HttpHeaders.lastModifiedHeader);
      final changed =
          status == HttpStatus.ok && _representationChanged(s, headers, length);
      if (status == HttpStatus.ok) {
        s.etag = etag ?? s.etag;
        s.lastModified = modified ?? s.lastModified;
        if (length != null) s.expectedSize = length;
      }
      if (anyDone || changed) {
        s.resume = 'ignored';
        leave(_Switch.replan);
      } else {
        s.connectionsReason =
            status == HttpStatus.ok ? 'range_ignored' : 'range_unusable';
        leave(_Switch.single);
      }
      return _Outcome.aborted;
    }
    if (status != HttpStatus.partialContent) {
      throw _statusFailure(status, response.reasonPhrase) ??
          _transientStatus(status, response.reasonPhrase);
    }
    final range = _responseRange(response);
    if (range != null && _representationChanged(s, headers, range.total)) {
      // A gateway may return 206 even after the representation changes.
      // Retire every old segment before accepting bytes of the new edition.
      s.etag = headers.value(HttpHeaders.etagHeader);
      s.lastModified = headers.value(HttpHeaders.lastModifiedHeader);
      if (range.total != null) s.expectedSize = range.total;
      s.resume = 'rejected';
      leave(_Switch.replan);
      return _Outcome.aborted;
    }
    if (range == null ||
        range.start != segment.next ||
        range.end >= segment.end) {
      s.resume = 'rejected';
      if (anyDone) {
        leave(_Switch.replan);
      } else {
        s.connectionsReason = 'range_unusable';
        leave(_Switch.single);
      }
      return _Outcome.aborted;
    }
    s.etag ??= headers.value(HttpHeaders.etagHeader);
    s.lastModified ??= headers.value(HttpHeaders.lastModifiedHeader);
    if (segment.done > 0) s.resume = 'confirmed';
    s.statusCode = status;
    s.finalUrl = opened.uri.toString();
    await _writeResponse(s, response, halt, range: range, segment: segment);
    if (halt.isStopped && !segment.complete) return _Outcome.aborted;
    if (!segment.complete && segment.next == range.end + 1) {
      return _Outcome.nextRange;
    }
    return _Outcome.done;
  }

  Future<int> _partBytes(_Session s) async {
    final part = File(s.partPath);
    return await part.exists() ? await part.length() : 0;
  }

  Future<void> _truncate(_Session s) async {
    final part = File(s.partPath);
    if (await part.exists()) await part.writeAsBytes(const [], flush: true);
    s.bytes = 0;
  }

  Future<_Outcome> _receive(
      _Session s, _Opened opened, int offset, _TransferStop stop) async {
    final response = opened.response;
    final status = response.statusCode;
    final headers = response.headers;
    if (status == HttpStatus.requestedRangeNotSatisfiable && offset > 0) {
      final range = headers.value(HttpHeaders.contentRangeHeader);
      if (s.expectedSize == offset &&
          range?.toLowerCase() == 'bytes */$offset' &&
          !_representationChanged(s, headers, offset)) {
        return _Outcome.done;
      }
      await _truncate(s);
      s.resume = 'rejected';
      return _Outcome.restart;
    }
    if (status != 200 && status != 206) {
      throw _statusFailure(status, response.reasonPhrase) ??
          _transientStatus(status, response.reasonPhrase);
    }
    var start = offset;
    final range = status == 206 ? _responseRange(response) : null;
    if (status == 206) {
      if (range == null ||
          range.start != offset ||
          (range.total == null && s.expectedSize == null) ||
          (offset > 0 && _representationChanged(s, headers, range.total))) {
        await _truncate(s);
        s.resume = 'rejected';
        if (offset == 0) {
          throw const Failure(FailureCode.unavailable,
              'The server returned an unusable byte range.');
        }
        return _Outcome.restart;
      }
      if (range.total != null) s.expectedSize = range.total;
      s.etag ??= headers.value(HttpHeaders.etagHeader);
      s.lastModified ??= headers.value(HttpHeaders.lastModifiedHeader);
      s.resume = 'confirmed';
    } else {
      if (offset > 0) {
        // Range ignored (or the file changed under If-Range): from the top.
        await _truncate(s);
        start = 0;
        s.resume = 'ignored';
      }
      s.expectedSize =
          response.contentLength >= 0 ? response.contentLength : null;
      s.etag = headers.value(HttpHeaders.etagHeader);
      s.lastModified = headers.value(HttpHeaders.lastModifiedHeader);
    }
    s.statusCode = status;
    s.finalUrl = opened.uri.toString();
    s.bytes = start;
    await _writeResponse(s, response, stop, range: range);
    if (stop.isStopped) return _Outcome.aborted;
    // Some origins cap an open-ended range. Advance after a complete
    // fragment without treating that cap as a network failure.
    if (range != null &&
        s.bytes == range.end + 1 &&
        s.bytes < (s.expectedSize ?? 0)) {
      return _Outcome.nextRange;
    }
    final expected = s.expectedSize;
    if (expected != null && s.bytes != expected) {
      if (s.bytes > expected) await _truncate(s);
      throw Failure(FailureCode.unavailable,
          'The server ended the transfer at ${s.bytes} of $expected bytes.',
          retryable: true);
    }
    return _Outcome.done;
  }

  /// Read one chunk at a time. A stop interrupts a pending read but lets an
  /// ongoing disk write finish before closing or reusing the file handle.
  Future<void> _writeResponse(
    _Session s,
    HttpClientResponse response,
    _TransferStop stop, {
    HttpByteRange? range,
    _Segment? segment,
  }) async {
    if (stop.isStopped) return;
    final append = segment != null || s.bytes > 0;
    final file = await File(s.partPath)
        .open(mode: append ? FileMode.append : FileMode.write);
    final chunks = StreamIterator<List<int>>(response.timeout(idleTimeout));
    final detach = stop.listen(() => unawaited(chunks.cancel()));
    try {
      if (segment != null) await file.setPosition(segment.next);
      var remaining = range?.length;
      while (!stop.isStopped && await chunks.moveNext()) {
        if (stop.isStopped) break;
        final data = chunks.current;
        if (remaining != null && data.length > remaining) {
          throw const Failure(FailureCode.unavailable,
              'The server sent more bytes than the declared range.');
        }
        if (data.isEmpty) continue;
        await file.writeFrom(data);
        if (remaining != null) remaining -= data.length;
        s.recordBytes(data.length, _now());
        if (segment == null) {
          s.lastError = null;
        } else {
          segment.done += data.length;
          segment.error = null;
          _refreshError(s);
          _persistSoon(s);
        }
      }
    } finally {
      detach();
      unawaited(chunks.cancel());
      await file.close();
    }
  }

  Future<void> _finalize(_Session s) async {
    s.verifying = true;
    try {
      final requested = s.checksumRequest;
      final algorithm = (requested?['algorithm'] as String?) ?? 'sha256';
      final path = s.partPath;
      final actual = await Isolate.run(() => _hashFile(path, algorithm));
      final expected = requested?['value'] as String?;
      final matched = expected == null ? null : expected == actual;
      s.checksum = {
        'algorithm': algorithm,
        'requested': expected != null,
        'expected': expected,
        'actual': actual,
        'matched': matched,
        if (matched == false) 'file': s.partPath,
      };
      if (matched == false) {
        s.failure = Failure(FailureCode.conflict,
            'Checksum mismatch ($algorithm): expected $expected, actual $actual. The downloaded data is kept at ${s.partPath}.',
            details: {'checksum': s.checksum});
      } else {
        if (await FileSystemEntity.type(s.filePath, followLinks: false) !=
            FileSystemEntityType.notFound) {
          s.failure = Failure(FailureCode.conflict,
              'A file appeared at ${s.filePath} during the download; the data is kept at ${s.partPath}.');
        } else {
          await File(s.partPath).rename(s.filePath);
          s.expectedSize = s.bytes;
          s.finished = true;
        }
      }
    } on FileSystemException catch (error) {
      s.noteError(error.toString(), _now());
    } finally {
      s.verifying = false;
      await _persist(s);
    }
  }

  // ----------------------------------------------------------- classifying

  Failure _classify(Exception error, String what) {
    if (error is Failure) return error;
    if (error is HandshakeException || error is CertificateException) {
      return Failure(FailureCode.unavailable, '$what failed: $error');
    }
    return Failure(FailureCode.unavailable, '$what failed: $error',
        retryable: true);
  }

  /// Statuses where asking again will not help; null for the rest.
  Failure? _statusFailure(int status, String reason) {
    if (status < 400 || status >= 500) return null;
    if (status == 408 || status == 429) return null;
    return Failure(
        status == 404 || status == 410
            ? FailureCode.notFound
            : FailureCode.unavailable,
        'The server answered HTTP $status $reason.');
  }

  Failure _transientStatus(int status, String reason) => Failure(
      FailureCode.unavailable, 'The server answered HTTP $status $reason.',
      retryable: true);

  // ---------------------------------------------------------------- naming

  static String _responseName(HttpHeaders headers, Uri finalUri) {
    final raw =
        _sanitize(_dispositionName(headers.value('content-disposition')) ?? '');
    if (raw.isNotEmpty) return raw;
    final fromUrl = _sanitize(_urlName(finalUri) ?? '');
    return fromUrl.isNotEmpty ? fromUrl : 'download';
  }

  // Uri.pathSegments has already decoded each segment. A literal "%20"
  // in a file name must survive an encoded URL ending in "%2520".
  static String? _urlName(Uri uri) =>
      uri.pathSegments.where((segment) => segment.isNotEmpty).lastOrNull;

  static String? _dispositionName(String? header) {
    if (header == null) return null;
    final extended =
        RegExp(r'(?:^|[;\s])filename\*\s*=\s*([^;]+)', caseSensitive: false)
            .firstMatch(header);
    if (extended != null) {
      final parts = extended.group(1)!.trim().split("'");
      if (parts.length >= 3) {
        final charset = parts[0].toLowerCase();
        final encoded = parts.sublist(2).join("'");
        final bytes = <int>[];
        for (var i = 0; i < encoded.length; i++) {
          if (encoded[i] == '%' && i + 2 < encoded.length + 0) {
            final value =
                int.tryParse(encoded.substring(i + 1, i + 3), radix: 16);
            if (value != null) {
              bytes.add(value);
              i += 2;
              continue;
            }
          }
          bytes.addAll(utf8.encode(encoded[i]));
        }
        return charset.contains('8859') || charset == 'latin1'
            ? latin1.decode(bytes)
            : utf8.decode(bytes, allowMalformed: true);
      }
    }
    final plain = RegExp(
            r'(?:^|[;\s])filename\s*=\s*(?:"((?:[^"\\]|\\.)*)"|([^;]+))',
            caseSensitive: false)
        .firstMatch(header);
    if (plain == null) return null;
    return plain.group(1)?.replaceAllMapped(RegExp(r'\\(.)'), (m) => m[1]!) ??
        plain.group(2)!.trim();
  }

  /// A server-given name becomes one path component: directories dropped,
  /// control characters (and on Windows the characters it forbids) replaced.
  static String _sanitize(String name) {
    var base =
        name.split(RegExp(r'[/\\]')).where((s) => s.isNotEmpty).lastOrNull ??
            '';
    base = base.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), '_');
    if (Platform.isWindows) base = base.replaceAll(RegExp(r'[:*?"<>|]'), '_');
    base = base.trim();
    if (base == '.' || base == '..') return '';
    const limit = 200;
    final encoded = utf8.encode(base);
    if (encoded.length <= limit) return base;
    // Keep the suffix if it leaves room for at least one Unicode scalar.
    // Only step over continuation bytes at the cut, even for huge names.
    var extension = p.extension(base);
    var end = limit - utf8.encode(extension).length;
    if (end < 4) {
      end = limit;
      extension = '';
    }
    while (encoded[end] & 0xc0 == 0x80) {
      end--;
    }
    return utf8.decode(encoded.sublist(0, end)) + extension;
  }

  static HttpByteRange? _responseRange(HttpClientResponse response) =>
      HttpByteRange.parse(
        response.headers.value(HttpHeaders.contentRangeHeader),
        contentLength: response.contentLength,
      );

  static bool _representationChanged(
      _Session session, HttpHeaders headers, int? total) {
    final tag = headers.value(HttpHeaders.etagHeader);
    final modified = headers.value(HttpHeaders.lastModifiedHeader);
    return (tag != null && session.etag != null && tag != session.etag) ||
        (modified != null &&
            session.lastModified != null &&
            modified != session.lastModified) ||
        (total != null &&
            session.expectedSize != null &&
            total != session.expectedSize);
  }
}

Future<String> _hashFile(String path, String algorithm) async {
  final hash = switch (algorithm) {
    'md5' => md5,
    'sha1' => sha1,
    _ => sha256,
  };
  return (await hash.bind(File(path).openRead()).first).toString();
}

enum _Outcome { done, aborted, restart, nextRange }

/// One byte range [start, end) fetched on its own connection; [done] bytes
/// from [start] are on disk.
final class _Segment {
  _Segment(this.start, this.end);
  final int start, end;
  int done = 0;
  String? error;
  int get next => start + done;
  bool get complete => done >= end - start;
}

/// What stopped a round of parallel segments.
enum _Switch { none, single, replan }

/// A transfer may serve thousands of ranges. Unsubscribe completed HTTP
/// requests as soon as they finish so pause only touches active operations.
final class _TransferStop {
  final _listeners = <void Function()>{};
  bool isStopped = false;

  void Function() listen(void Function() cancel) {
    if (isStopped) {
      cancel();
      return () {};
    }
    _listeners.add(cancel);
    return () => _listeners.remove(cancel);
  }

  void stop() {
    if (isStopped) return;
    isStopped = true;
    final listeners = _listeners.toList(growable: false);
    _listeners.clear();
    for (final cancel in listeners) {
      cancel();
    }
  }

  Future<void> wait(Duration delay) async {
    if (isStopped) return;
    final done = Completer<void>();
    void finish() {
      if (!done.isCompleted) done.complete();
    }

    final timer = Timer(delay, finish);
    final detach = listen(finish);
    try {
      await done.future;
    } finally {
      detach();
      timer.cancel();
    }
  }
}

/// A fully consumed range can reuse its worker's keep-alive connection.
/// Cancellation and normal cleanup may both retire the same connection.
final class _DownloadConnection {
  _DownloadConnection(this.client);
  final HttpClient client;
  bool _closed = false;

  void close() {
    if (_closed) return;
    _closed = true;
    client.close(force: true);
  }
}

final class _Opened {
  _Opened(this.connection, this.response, this.uri);
  final _DownloadConnection connection;
  final HttpClientResponse response;
  final Uri uri;
}

final class _Session {
  _Session(
      {required this.id,
      required this.infoHash,
      required this.url,
      required this.outputDirectory,
      required this.fileName,
      required this.createdFolder,
      required this.checksumRequest,
      required DateTime now})
      : idleSince = now;

  final String id, infoHash, url, outputDirectory;
  final bool createdFolder;
  final JsonMap? checksumRequest;
  String fileName;
  String get filePath => p.normalize(p.join(outputDirectory, fileName));
  String get partPath => '$filePath${HttpDownloadBackend.partSuffix}';
  int? expectedSize;
  String? finalUrl, contentType, etag, lastModified;
  int? statusCode;
  bool? acceptRanges;
  String resume = 'untested';

  /// What the agent asked for, what is in use and why they differ. More than
  /// one connection means [segments] is set.
  int connectionsRequested = 1, connectionsUsed = 1;
  String? connectionsReason;
  List<_Segment>? segments;
  bool paused = false, finished = false;
  Failure? failure;
  JsonMap? checksum;

  // This process only.
  int bytes = 0;
  int received = 0;
  int retries = 0;
  bool verifying = false;
  String? lastError;
  DateTime? lastErrorAt, lastProgress;
  DateTime idleSince;
  int? readBytes;
  DateTime? readAt;
  final samples = <({DateTime at, int received})>[];
  Future<void>? worker;
  _TransferStop? stop;
  Future<void> persisting = Future.value();
  final sinceSaved = Stopwatch()..start();

  void recordBytes(int length, DateTime now) {
    bytes += length;
    received += length;
    lastProgress = now;
    // Bound the five-second speed window even with many tiny HTTP chunks
    // and no observers polling the task.
    if (samples.isNotEmpty && now.isBefore(samples.last.at)) samples.clear();
    if (samples.isEmpty ||
        now.difference(samples.last.at) >= const Duration(milliseconds: 100)) {
      samples.removeWhere(
          (sample) => now.difference(sample.at) > const Duration(seconds: 5));
      samples.add((at: now, received: received));
    }
  }

  void noteError(String message, DateTime now) {
    lastError = message;
    lastErrorAt = now;
  }

  JsonMap toJson() => {
        'id': id,
        'infoHash': infoHash,
        'url': url,
        'outputDirectory': outputDirectory,
        'fileName': fileName,
        'createdFolder': createdFolder,
        'checksumRequest': checksumRequest,
        'expectedSize': expectedSize,
        'finalUrl': finalUrl,
        'contentType': contentType,
        'etag': etag,
        'lastModified': lastModified,
        'statusCode': statusCode,
        'acceptRanges': acceptRanges,
        'resume': resume,
        'connections': {
          'requested': connectionsRequested,
          'used': connectionsUsed,
          'reason': connectionsReason,
          if (segments != null)
            'segments': [
              for (final segment in segments!)
                [segment.start, segment.end, segment.done]
            ],
        },
        'paused': paused,
        'finished': finished,
        'checksum': checksum,
        if (failure != null)
          'failure': {
            'code': failure!.code.wireName,
            'message': failure!.message,
          },
      };

  factory _Session.fromJson(JsonMap json, DateTime now) {
    final s = _Session(
        id: json['id'] as String,
        infoHash: json['infoHash'] as String,
        url: json['url'] as String,
        outputDirectory: json['outputDirectory'] as String,
        fileName: json['fileName'] as String,
        createdFolder: json['createdFolder'] as bool,
        checksumRequest:
            (json['checksumRequest'] as Map?)?.cast<String, Object?>(),
        now: now)
      ..expectedSize = json['expectedSize'] as int?
      ..finalUrl = json['finalUrl'] as String?
      ..contentType = json['contentType'] as String?
      ..etag = json['etag'] as String?
      ..lastModified = json['lastModified'] as String?
      ..statusCode = json['statusCode'] as int?
      ..acceptRanges = json['acceptRanges'] as bool?
      ..resume = json['resume'] as String? ?? 'untested'
      ..connectionsRequested =
          (json['connections'] as Map?)?['requested'] as int? ?? 1
      ..connectionsUsed = (json['connections'] as Map?)?['used'] as int? ?? 1
      ..connectionsReason = (json['connections'] as Map?)?['reason'] as String?
      ..segments = [
        for (final row
            in ((json['connections'] as Map?)?['segments'] as List?) ??
                const [])
          _Segment((row as List)[0] as int, row[1] as int)..done = row[2] as int
      ]
      ..paused = json['paused'] as bool
      ..finished = json['finished'] as bool
      ..checksum = (json['checksum'] as Map?)?.cast<String, Object?>();
    if (s.segments!.isEmpty) s.segments = null;
    if (json['failure'] case final Map failure) {
      s.failure = Failure(
          FailureCode.values.firstWhere((c) => c.wireName == failure['code'],
              orElse: () => FailureCode.unavailable),
          failure['message'] as String,
          details: s.checksum == null ? const {} : {'checksum': s.checksum});
    }
    return s;
  }
}
