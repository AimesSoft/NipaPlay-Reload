import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipa_harness/nipa_harness.dart';
import 'package:nipaplay/next/capabilities/download_capability.dart';
import 'package:nipaplay/next/capabilities/download_metadata_capability.dart';
import 'package:nipaplay/next/downloads/download_backend.dart';
import 'package:nipaplay/next/downloads/download_executor.dart';
import 'package:nipaplay/next/downloads/download_service.dart';
import 'package:nipaplay/next/downloads/download_source.dart';
import 'package:nipaplay/next/downloads/http_download_backend.dart';

import '../../packages/nipa_harness/test/task_support.dart';
import 'download_test_support.dart';
import 'package:path/path.dart' as ppath;

Uint8List bytesOf(int n) =>
    Uint8List.fromList([for (var i = 0; i < n; i++) (i * 31 + 7) & 0xff]);

class _ObservedClient extends Fake implements HttpClient {
  final delegate = HttpClient()..findProxy = (_) => 'DIRECT';
  int closes = 0;
  @override
  void close({bool force = false}) {
    closes++;
    delegate.close(force: force);
  }

  @override
  set autoUncompress(bool value) => delegate.autoUncompress = value;
  @override
  set connectionTimeout(Duration? timeout) =>
      delegate.connectionTimeout = timeout;
  @override
  Future<HttpClientRequest> getUrl(Uri url) => delegate.getUrl(url);
  @override
  Future<HttpClientRequest> headUrl(Uri url) => delegate.headUrl(url);
}

final class Resource {
  Resource(this.bytes);
  Uint8List bytes;
  bool ranges = true, denyHead = false;
  bool ignoreIfRange = false;
  int? rangeLimit;
  String? rangeDescription;
  String? disposition, etag;
  int? status;
  String? redirectTo;

  /// Drop the connection once after this many body bytes.
  int? dropAfter;
  Completer<void>? beforeDrop;

  /// Hang (until [release] completes, or forever) after this many body bytes.
  int? holdAt;
  Completer<void>? release;

  /// Per range start: drop that segment's connection once after this many
  /// body bytes / hold only that segment's connection at this many bytes.
  final dropAt = <int, int>{};
  final holdAtStart = <int, int>{};
}

final class TestServer {
  final resources = <String, Resource>{};
  final ports = <int>{};
  final requests = <({String method, String path, String? range})>[];
  late HttpServer server;
  String url(String path) => 'http://127.0.0.1:${server.port}$path';

  Future<void> start() async {
    server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((request) async {
      try {
        await _handle(request);
      } catch (_) {
        // The client went away (pause, cancel): not the server's problem.
      }
    });
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    final path = request.uri.path;
    ports.add(request.connectionInfo!.remotePort);
    final range = request.headers.value('range');
    requests.add((method: request.method, path: path, range: range));
    final res = resources[path];
    if (res == null) {
      response.statusCode = 404;
      await response.close();
      return;
    }
    if (res.redirectTo != null) {
      response.statusCode = 302;
      response.headers.set('location', res.redirectTo!);
      await response.close();
      return;
    }
    if (res.status != null) {
      response.statusCode = res.status!;
      await response.close();
      return;
    }
    if (request.method == 'HEAD' && res.denyHead) {
      response.statusCode = 405;
      await response.close();
      return;
    }
    var start = 0;
    var end = res.bytes.length;
    final ifRange = request.headers.value('if-range');
    final rangeHonoured =
        res.ignoreIfRange || ifRange == null || ifRange == res.etag;
    if (res.ranges && range != null && rangeHonoured) {
      final match = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range);
      if (match != null) {
        start = int.parse(match.group(1)!);
        if (match.group(2)!.isNotEmpty) {
          end = (int.parse(match.group(2)!) + 1).clamp(0, res.bytes.length);
        }
        if (res.rangeLimit case final limit?) {
          end = end.clamp(start, start + limit);
        }
        response.statusCode = 206;
        response.headers.set(
            'content-range',
            res.rangeDescription ??
                'bytes $start-${end - 1}/${res.bytes.length}');
      }
    }
    final held = res.holdAtStart[start];
    final dropped = res.dropAt[start];
    if (res.beforeDrop != null) response.bufferOutput = false;
    if (res.ranges) response.headers.set('accept-ranges', 'bytes');
    if (res.disposition != null) {
      response.headers.set('content-disposition', res.disposition!);
    }
    if (res.etag != null) response.headers.set('etag', res.etag!);
    response.headers.contentType = ContentType('application', 'octet-stream');
    response.contentLength = end - start;
    if (request.method == 'HEAD') {
      await response.close();
      return;
    }
    var sent = 0;
    while (start + sent < end) {
      if (dropped != null &&
          sent >= dropped &&
          res.dropAt.remove(start) != null) {
        await response.flush();
        await res.beforeDrop?.future;
        try {
          await response.close();
        } catch (_) {}
        return;
      }
      if (held != null && sent >= held) {
        await (res.release ??= Completer<void>()).future;
        res.holdAtStart.remove(start);
      }
      if (res.dropAfter != null && sent >= res.dropAfter!) {
        res.dropAfter = null;
        await response.flush();
        // Closing short of Content-Length tears the connection down.
        try {
          await response.close();
        } catch (_) {}
        return;
      }
      if (res.holdAt != null && sent >= res.holdAt!) {
        await (res.release ??= Completer<void>()).future;
        res.holdAt = null;
      }
      var limit =
          res.holdAt != null && sent < res.holdAt! ? start + res.holdAt! : end;
      if (held != null && res.holdAtStart.containsKey(start) && sent < held) {
        limit = start + held;
      }
      if (dropped != null && res.dropAt.containsKey(start) && sent < dropped) {
        limit = start + dropped;
      }
      final upTo = (start + sent + 8192).clamp(0, limit);
      response.add(res.bytes.sublist(start + sent, upTo));
      sent = upTo - start;
      await response.flush();
    }
    await response.close();
  }

  Future<void> stop() => server.close(force: true);
}

void main() {
  late Directory root, downloadsDirectory;
  late TestServer server;
  late HttpDownloadBackend http;
  late FakeDownloadLibrary library;
  late DownloadExecutor executor;
  late TaskEngine engine;
  late JobStore store;
  late DownloadService downloads;
  late Harness harness;
  var skew = Duration.zero;
  HttpClient Function()? customClient;

  HttpDownloadBackend newBackend() => HttpDownloadBackend(
      defaultDirectory: () async => downloadsDirectory.path,
      stateDirectory: Directory(ppath.join(root.path, 'state')),
      clientFactory: () =>
          customClient?.call() ?? (HttpClient()..findProxy = (_) => 'DIRECT'),
      clock: () => DateTime.now().toUtc().add(skew),
      retryDelay: (_) => const Duration(milliseconds: 20),
      idleTimeout: const Duration(seconds: 5));

  Future<void> connect({Duration stallAfter = const Duration(minutes: 5)}) async {
    final backends = DownloadBackends([http]);
    executor = DownloadExecutor(
        backends: backends,
        library: library,
        isEnabled: () async => true,
        pollInterval: const Duration(milliseconds: 10),
        importRetryDelay: const Duration(milliseconds: 100),
        stallAfter: stallAfter);
    engine = TaskEngine(
        store: store,
        ownerDeviceId: 'device-test',
        executors: [executor]);
    executor.engine = engine;
    downloads = DownloadService(
        engine: engine,
        executor: executor,
        backends: backends,
        library: library);
    harness = Harness([
      TaskCapability(engine),
      DownloadCapability(
          downloads: downloads,
          sources: DownloadSources(Directory(ppath.join(root.path, 'metadata')))),
      DownloadMetadataCapability(
          DownloadSources(Directory(ppath.join(root.path, 'metadata'))),
          () async => true,
          httpBackend: http),
    ]);
    await engine.start();
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('next-http-download-');
    downloadsDirectory = await Directory(ppath.join(root.path, 'downloads')).create();
    server = TestServer();
    await server.start();
    http = newBackend();
    store = MemoryJobStore();
    library = FakeDownloadLibrary();
    skew = Duration.zero;
    await connect();
  });
  tearDown(() async {
    final jobs = await engine.list();
    await engine.close();
    for (final job in jobs) {
      await executor.quiesce(job.jobId);
    }
    await http.close();
    await server.stop();
    await root.delete(recursive: true);
  });

  Future<JsonMap> call(String action, JsonMap input) async {
    final outcome = await harness.invokeJson(
        action, input, Invocation(origin: 'mcp', id: 'http-test'));
    expect(outcome, isA<Completed>(), reason: '${outcome.toEnvelope()}');
    final result = (outcome as Completed).value.toJson();
    expect(harness.lookup(action)!.spec.output.validate(result), isEmpty);
    return result;
  }

  Future<String> add(String path, {JsonMap? extra}) async {
    final result = await call('download.add', {
      'source': server.url(path),
      'backend': {'kind': 'http'},
      ...?extra,
    });
    return (result['job'] as Map)['jobId'] as String;
  }

  Future<void> eventually(Future<bool> Function() condition,
      {String? reason}) async {
    final deadline = DateTime.now().add(const Duration(seconds: 6));
    while (!await condition()) {
      if (DateTime.now().isAfter(deadline)) fail(reason ?? 'condition never held');
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  Future<DownloadSnapshot> snapshot(String jobId) async =>
      (await downloads.snapshot(jobId))!;

  Future<void> bytesAtLeast(String jobId, int bytes) => eventually(
      () async => ((await downloads.snapshot(jobId))?.completed ?? 0) >= bytes,
      reason: 'download never reached $bytes bytes');

  test('a video downloads, is registered and the receipt says it was not checked',
      () async {
    final data = bytesOf(100000);
    server.resources['/media/Sintel.mkv'] = Resource(data);
    final jobId = await add('/media/Sintel.mkv');
    final done = await untilState(engine, jobId, JobState.succeeded);
    final file = File(ppath.join(downloadsDirectory.path, 'Sintel.mkv'));
    expect(await file.readAsBytes(), data);
    expect(File('${file.path}.nipaplay-part').existsSync(), false);
    expect(library.scans.single, [file.path]);
    final details = done.receipt!.details;
    expect(details['downloadComplete'], true);
    expect(details['checksum'], {
      'algorithm': 'sha256',
      'requested': false,
      'expected': null,
      'actual': sha256.convert(data).toString(),
      'matched': null,
    });
    final row = (details['files'] as List).single as Map;
    expect(row['imported'], true);
    expect(row['expectedSize'], data.length);
    expect(done.checkpoint['completedFiles'], hasLength(1));
    final read = await call('download.read', {'jobId': jobId});
    final task = read['task'] as Map;
    expect(task['infoHash'], startsWith('http-'));
    expect(task['title'], 'Sintel.mkv');
    expect(task['totalBytes'], data.length);
    expect((task['health'] as Map)['connectedPeers'], isNull);
    expect(((task['health'] as Map)['http'] as Map)['statusCode'], 200);
    expect((task['files'] as List).single['playable'], true);
  });

  test('a zip is reported as it is: not a video, not unpacked, not imported',
      () async {
    server.resources['/Sintel.2010.4k.mkv.zip'] = Resource(bytesOf(5000));
    final jobId = await add('/Sintel.2010.4k.mkv.zip');
    final done = await untilState(engine, jobId, JobState.succeeded);
    final row = (done.receipt!.details['files'] as List).single as Map;
    expect(row['imported'], false);
    expect(row['reason'], 'not_video');
    expect(library.scans, isEmpty);
    expect(downloadsDirectory.listSync().map((e) => ppath.basename(e.path)),
        ['Sintel.2010.4k.mkv.zip']);
  });

  test('the server names the file; a taken name is never overwritten',
      () async {
    server.resources['/get'] = Resource(bytesOf(10))
      ..disposition = 'attachment; filename="ignored.bin"; filename*=UTF-8\'\'%E5%8F%B2.mkv';
    server.resources['/a%20b.bin'] = Resource(bytesOf(20));
    final existing = File(ppath.join(downloadsDirectory.path, 'a b.bin'));
    await existing.writeAsString('mine');
    final first = await add('/get?id=1');
    final second = await add('/a%20b.bin');
    await untilState(engine, first, JobState.succeeded);
    await untilState(engine, second, JobState.succeeded);
    expect(File(ppath.join(downloadsDirectory.path, '史.mkv')).existsSync(), true);
    expect(await existing.readAsString(), 'mine');
    expect((await File(ppath.join(downloadsDirectory.path, 'a b (1).bin')).readAsBytes()),
        bytesOf(20));
    // Path traversal in the server's name is cut down to one component.
    server.resources['/x'] = Resource(bytesOf(3))
      ..disposition = 'attachment; filename="../../evil.bin"';
    await untilState(engine, await add('/x'), JobState.succeeded);
    expect(File(ppath.join(downloadsDirectory.path, 'evil.bin')).existsSync(), true);
    expect(File(ppath.join(root.path, 'evil.bin')).existsSync(), false);
  });

  test('a dropped connection resumes with Range from where it stopped',
      () async {
    final data = bytesOf(200000);
    server.resources['/big.mkv'] = Resource(data)
      ..dropAfter = 60000
      ..etag = '"v1"';
    final jobId = await add('/big.mkv');
    final done = await untilState(engine, jobId, JobState.succeeded);
    expect(await File(ppath.join(downloadsDirectory.path, 'big.mkv')).readAsBytes(), data);
    final gets = server.requests.where((r) => r.method == 'GET').toList();
    expect(gets.length, greaterThanOrEqualTo(2));
    expect(gets.first.range, isNull);
    expect(gets[1].range, matches(RegExp(r'^bytes=\d+-$')));
    expect(gets[1].range, isNot('bytes=0-'));
    final task = (await call('download.read', {'jobId': jobId}))['task'] as Map;
    final facts = (task['health'] as Map)['http'] as Map;
    expect(facts['resume'], 'confirmed');
    expect(facts['retries'], greaterThanOrEqualTo(1));
    expect(done.receipt!.details['downloadComplete'], true);
  });

  test('a server without Range starts over and still finishes', () async {
    final data = bytesOf(120000);
    server.resources['/plain.mkv'] = Resource(data)
      ..ranges = false
      ..dropAfter = 50000;
    final jobId = await add('/plain.mkv');
    await untilState(engine, jobId, JobState.succeeded);
    expect(
        await File(ppath.join(downloadsDirectory.path, 'plain.mkv')).readAsBytes(), data);
    final task = (await call('download.read', {'jobId': jobId}))['task'] as Map;
    final facts = (task['health'] as Map)['http'] as Map;
    expect(facts['acceptRanges'], isNull);
    expect(facts['resume'], 'ignored');
    final gets = server.requests.where((r) => r.method == 'GET').toList();
    expect(gets.length, greaterThanOrEqualTo(2));
    expect(gets[1].range, startsWith('bytes='));
  });

  test('a matching checksum is recorded as matched', () async {
    final data = bytesOf(30000);
    server.resources['/c.mkv'] = Resource(data);
    final jobId = await add('/c.mkv', extra: {
      'checksum': {
        'algorithm': 'md5',
        'value': md5.convert(data).toString().toUpperCase()
      }
    });
    final done = await untilState(engine, jobId, JobState.succeeded);
    expect(done.receipt!.details['checksum'], {
      'algorithm': 'md5',
      'requested': true,
      'expected': md5.convert(data).toString(),
      'actual': md5.convert(data).toString(),
      'matched': true,
    });
  });

  test('a checksum mismatch fails the task with both values and keeps the data',
      () async {
    final data = bytesOf(30000);
    server.resources['/bad.mkv'] = Resource(data);
    final wrong = sha256.convert(utf8.encode('other')).toString();
    final jobId = await add('/bad.mkv',
        extra: {'checksum': {'algorithm': 'sha256', 'value': wrong}});
    final failed = await untilState(engine, jobId, JobState.failed);
    final checksum = failed.receipt!.details['checksum'] as Map;
    expect(checksum['expected'], wrong);
    expect(checksum['actual'], sha256.convert(data).toString());
    expect(checksum['matched'], false);
    expect(failed.error!.message, contains(wrong));
    expect(failed.error!.message, contains(sha256.convert(data).toString()));
    expect(File(ppath.join(downloadsDirectory.path, 'bad.mkv')).existsSync(), false);
    expect(File(ppath.join(downloadsDirectory.path, 'bad.mkv.nipaplay-part')).existsSync(),
        true);
    expect(library.scans, isEmpty);
  });

  test('bad checksum input and non-http sources are refused', () async {
    for (final source in [
      'file:///etc/passwd',
      'ftp://example.com/a.mkv',
      'magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567',
      '/tmp/a.torrent'
    ]) {
      final outcome = await harness.invokeJson(
          'download.add',
          {'source': source, 'backend': {'kind': 'http'}},
          Invocation(origin: 'mcp'));
      expect(outcome, isA<Failed>(), reason: source);
      expect((outcome as Failed).failure.code, FailureCode.invalidInput);
    }
    final bad = await harness.invokeJson(
        'download.add',
        {
          'source': server.url('/a'),
          'backend': {'kind': 'http'},
          'checksum': {'algorithm': 'md5', 'value': 'abc'}
        },
        Invocation(origin: 'mcp'));
    expect(bad, isA<Failed>());
    final withBuiltin = await harness.invokeJson(
        'download.add',
        {
          'source': server.url('/a'),
          'backend': {'kind': 'builtin'},
          'checksum': {'algorithm': 'md5', 'value': 'a' * 32}
        },
        Invocation(origin: 'mcp'));
    expect(withBuiltin, isA<Failed>());
    expect(await engine.list(type: 'download'), isEmpty);
    expect(server.requests, isEmpty);
    expect(
        () => HttpDownloadBackend.prepare('file:///tmp/x'), throwsA(isA<Failure>()));
  });

  test('the identity is its own, ignores the fragment and is stable', () {
    final a = HttpDownloadBackend.prepare('http://Example.com:80/a/b.mkv#x');
    final b = HttpDownloadBackend.prepare('http://example.com/a/b.mkv');
    final c = HttpDownloadBackend.prepare('https://example.com/a/b.mkv');
    expect(a.infoHash, b.infoHash);
    expect(a.infoHash, isNot(c.infoHash));
    expect(a.infoHash, matches(RegExp(r'^http-[0-9a-f]{40}$')));
    expect(a.title, 'b.mkv');
  });

  test('pause stops the transfer; resume continues with Range', () async {
    final data = bytesOf(160000);
    final resource = Resource(data)..holdAt = 40000;
    server.resources['/p.mkv'] = resource;
    final jobId = await add('/p.mkv');
    await bytesAtLeast(jobId, 20000);
    await call('download.set_paused', {'jobId': jobId, 'paused': true});
    expect((await engine.get(jobId)).state, JobState.paused);
    final paused = await snapshot(jobId);
    expect(paused.paused, true);
    expect(paused.state, 'paused');
    resource.release!.complete();
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect((await snapshot(jobId)).completed, paused.completed,
        reason: 'no bytes arrive while paused');
    await call('download.set_paused', {'jobId': jobId, 'paused': false});
    final done = await untilState(engine, jobId, JobState.succeeded);
    expect(await File(ppath.join(downloadsDirectory.path, 'p.mkv')).readAsBytes(), data);
    final gets = server.requests.where((r) => r.method == 'GET').toList();
    expect(gets.last.range, 'bytes=${paused.completed}-');
    expect(done.receipt!.details['downloadComplete'], true);
  });

  test('cancel keeps the partial file; remove forgets the session', () async {
    server.resources['/c.mkv'] = Resource(bytesOf(160000))..holdAt = 30000;
    final jobId = await add('/c.mkv');
    await bytesAtLeast(jobId, 15000);
    await engine.cancel(jobId);
    final cancelled = await untilState(engine, jobId, JobState.cancelled);
    expect(cancelled.receipt!.details['reason'], 'cancelled_incomplete');
    expect(
        File(ppath.join(downloadsDirectory.path, 'c.mkv.nipaplay-part')).existsSync(), true);
    expect(File(ppath.join(downloadsDirectory.path, 'c.mkv')).existsSync(), false);
    expect(library.scans, isEmpty);
    await call('download.remove', {'jobId': jobId});
    expect(await http.list(), isEmpty);
    expect(
        File(ppath.join(downloadsDirectory.path, 'c.mkv.nipaplay-part')).existsSync(), true);
  });

  test('delete removes the session, the file and its partial data', () async {
    server.resources['/d.mkv'] = Resource(bytesOf(20000));
    final jobId = await add('/d.mkv');
    await untilState(engine, jobId, JobState.succeeded);
    await downloads.remove(jobId, deleteData: true);
    expect(await http.list(), isEmpty);
    expect(downloadsDirectory.listSync(), isEmpty);
    // While running: the partial file goes too.
    server.resources['/e.mkv'] = Resource(bytesOf(160000))..holdAt = 30000;
    final running = await add('/e.mkv');
    await bytesAtLeast(running, 15000);
    await downloads.remove(running, deleteData: true);
    expect(downloadsDirectory.listSync(), isEmpty);
    expect((await engine.get(running)).state, JobState.cancelled);
  });

  test('a 404 fails the task; the server being down is retried', () async {
    final missing = await add('/nothing.mkv');
    final failed = await untilState(engine, missing, JobState.failed);
    expect(failed.error!.code, FailureCode.notFound);
    expect(failed.error!.retryable, false);
    server.resources['/busy.mkv'] = Resource(bytesOf(10))..status = 503;
    final busy = await add('/busy.mkv');
    await untilState(engine, busy, JobState.waitingRetry);
    await engine.cancel(busy);
  });

  test('five minutes without a byte is a stall, retries do not count as progress',
      () async {
    // The rule itself, with an injected clock.
    final resource = Resource(bytesOf(150000))..holdAt = 20000;
    server.resources['/s.mkv'] = resource;
    final jobId = await add('/s.mkv');
    await bytesAtLeast(jobId, 10000);
    var health = (await snapshot(jobId)).health!;
    expect(health['secondsWithoutProgress'], lessThan(60));
    skew = const Duration(minutes: 6);
    health = (await snapshot(jobId)).health!;
    expect(health['secondsWithoutProgress'], greaterThanOrEqualTo(300));
    expect(health['lastProgressAt'], isNotNull);
    await engine.cancel(jobId);
    await untilState(engine, jobId, JobState.cancelled);
  });

  test('the executor records a stall when the server stops and stays down',
      () async {
    await engine.close();
    await connect(stallAfter: const Duration(seconds: 1));
    final resource = Resource(bytesOf(150000))..dropAfter = 30000;
    server.resources['/t.mkv'] = resource;
    final jobId = await add('/t.mkv');
    await bytesAtLeast(jobId, 20000);
    // From now on every attempt is answered with an error: retries, no bytes.
    resource.status = 503;
    await eventually(() async {
      final job = await engine.get(jobId);
      return (job.checkpoint['stalls'] as List? ?? []).isNotEmpty;
    }, reason: 'no stall was recorded');
    final stall = ((await engine.get(jobId)).checkpoint['stalls'] as List).first
        as Map;
    expect(stall['completedBytes'], greaterThanOrEqualTo(20000));
    expect(stall['connectedPeers'], isNull);
    final health = (await snapshot(jobId)).health!;
    expect(((health['http']) as Map)['lastError'], contains('503'));
    // The server comes back: the stretch closes and the file completes.
    resource.status = null;
    await untilState(engine, jobId, JobState.succeeded);
    expect((await engine.get(jobId)).checkpoint['stalls'], hasLength(1));
  });

  test('a restart resumes the session from the partial file', () async {
    final data = bytesOf(180000);
    final resource = Resource(data)..holdAt = 50000;
    server.resources['/r.mkv'] = resource;
    final jobId = await add('/r.mkv');
    await bytesAtLeast(jobId, 30000);
    final stopped = (await snapshot(jobId)).completed;
    // The process ends: engine and backend go away, the server hangs on.
    await engine.close();
    await executor.quiesce(jobId);
    await http.close();
    resource.holdAt = null;
    resource.release?.complete();
    http = newBackend();
    await connect();
    final done = await untilState(engine, jobId, JobState.succeeded);
    expect(await File(ppath.join(downloadsDirectory.path, 'r.mkv')).readAsBytes(), data);
    final gets = server.requests.where((r) => r.method == 'GET').toList();
    expect(gets.last.range, matches(RegExp(r'^bytes=\d+-$')));
    expect(int.parse(gets.last.range!.substring(6, gets.last.range!.length - 1)),
        greaterThanOrEqualTo(stopped - 8192));
    expect(done.receipt!.details['downloadComplete'], true);
  });

  test('preview gives the server facts without creating a task or a file',
      () async {
    final data = bytesOf(4096);
    server.resources['/final/Sintel.mkv'] = Resource(data)
      ..etag = '"abc"'
      ..disposition = 'attachment; filename=Sintel%204K.mkv';
    server.resources['/go'] = Resource(Uint8List(0))
      ..redirectTo = '/final/Sintel.mkv';
    final facts = await call('download.preview',
        {'source': server.url('/go'), 'backend': {'kind': 'http'}});
    expect(facts['statusCode'], 200);
    expect(facts['method'], 'HEAD');
    expect(facts['url'], server.url('/go'));
    expect(facts['finalUrl'], server.url('/final/Sintel.mkv'));
    expect(facts['redirects'], 1);
    expect(facts['contentLength'], data.length);
    expect(facts['contentType'], 'application/octet-stream');
    expect(facts['acceptRanges'], true);
    expect(facts['fileName'], 'Sintel%204K.mkv');
    expect(facts['etag'], '"abc"');
    expect(server.requests.every((r) => r.method == 'HEAD'), true);
    expect(await engine.list(type: 'download'), isEmpty);
    expect(downloadsDirectory.listSync(), isEmpty);
  });

  test('preview falls back to a one-byte Range GET when HEAD is refused',
      () async {
    server.resources['/nohead.bin'] = Resource(bytesOf(5000))..denyHead = true;
    server.resources['/norange.bin'] = Resource(bytesOf(7000))
      ..denyHead = true
      ..ranges = false;
    final facts = await call('download.preview',
        {'source': server.url('/nohead.bin'), 'backend': {'kind': 'http'}});
    expect(facts['method'], 'GET Range 0-0');
    expect(facts['statusCode'], 206);
    expect(facts['contentLength'], 5000);
    expect(facts['acceptRanges'], true);
    expect(facts['fileName'], 'nohead.bin');
    expect(server.requests.map((r) => r.range), [null, 'bytes=0-0']);
    final unranged = await call('download.preview',
        {'source': server.url('/norange.bin'), 'backend': {'kind': 'http'}});
    expect(unranged['statusCode'], 200);
    expect(unranged['acceptRanges'], false);
    expect(unranged['contentLength'], 7000);
    final missing = await call('download.preview',
        {'source': server.url('/missing'), 'backend': {'kind': 'http'}});
    expect(missing['statusCode'], 404);
    final refused = await harness.invokeJson(
        'download.preview',
        {'source': 'file:///etc/hosts', 'backend': {'kind': 'http'}},
        Invocation(origin: 'mcp'));
    expect(refused, isA<Failed>());
  });

  test('createFolderForTask and downloadDirectory place the file', () async {
    server.resources['/folder.mkv'] = Resource(bytesOf(100));
    final elsewhere = await Directory(ppath.join(root.path, 'elsewhere')).create();
    final jobId = await add('/folder.mkv', extra: {
      'downloadDirectory': elsewhere.path,
      'createFolderForTask': true
    });
    await untilState(engine, jobId, JobState.succeeded);
    expect(File(ppath.join(elsewhere.path, 'folder', 'folder.mkv')).existsSync(), true);
    await downloads.remove(jobId, deleteData: true);
    expect(Directory(ppath.join(elsewhere.path, 'folder')).existsSync(), false);
  });

  // ------------------------------------------------------------ connections

  List<int> rangeStarts(Iterable<String?> ranges) => [
        for (final r in ranges)
          if (r != null) int.parse(RegExp(r'bytes=(\d+)-').firstMatch(r)![1]!)
      ];

  Future<Map> httpFacts(String jobId) async {
    final task = (await call('download.read', {'jobId': jobId}))['task'] as Map;
    return (task['health'] as Map)['http'] as Map;
  }

  test('four connections fetch four ranges into one file and the checksum holds',
      () async {
    final data = bytesOf(400000);
    server.resources['/par.mkv'] = Resource(data);
    final jobId = await add('/par.mkv', extra: {
      'connections': 4,
      'checksum': {
        'algorithm': 'sha256',
        'value': sha256.convert(data).toString()
      }
    });
    final done = await untilState(engine, jobId, JobState.succeeded);
    expect(await File(ppath.join(downloadsDirectory.path, 'par.mkv')).readAsBytes(), data);
    expect(File(ppath.join(downloadsDirectory.path, 'par.mkv.nipaplay-part')).existsSync(),
        false);
    expect((done.receipt!.details['checksum'] as Map)['matched'], true);
    final ranged = server.requests
        .where((r) => r.method == 'GET' && r.range != null)
        .map((r) => r.range)
        .toList();
    expect(ranged.toSet(), hasLength(4));
    expect(ranged, everyElement(matches(RegExp(r'^bytes=\d+-\d+$'))));
    expect(rangeStarts(ranged).toSet(), {0, 100000, 200000, 300000});
    final facts = await httpFacts(jobId);
    final connections = facts['connections'] as Map;
    expect(connections['requested'], 4);
    expect(connections['used'], 4);
    expect(connections['reason'], isNull);
    final segments = (connections['segments'] as List).cast<Map>();
    expect(segments.map((s) => s['completedBytes']).reduce((a, b) => a + b),
        data.length);
    final task = (await call('download.read', {'jobId': jobId}))['task'] as Map;
    expect(task['completedBytes'], data.length);
  });

  test('a segment that loses its connection resumes alone', () async {
    final data = bytesOf(400000);
    server.resources['/drop.mkv'] = Resource(data)
      ..etag = '"d1"'
      ..dropAt[100000] = 30000;
    final jobId = await add('/drop.mkv', extra: {'connections': 4});
    await untilState(engine, jobId, JobState.succeeded);
    expect(await File(ppath.join(downloadsDirectory.path, 'drop.mkv')).readAsBytes(), data);
    final starts = rangeStarts(server.requests
        .where((r) => r.method == 'GET')
        .map((r) => r.range));
    expect(starts.where((s) => s == 0), hasLength(1));
    expect(starts.where((s) => s == 200000), hasLength(1));
    expect(starts.where((s) => s == 300000), hasLength(1));
    final again = starts.where((s) => s > 100000 && s < 200000).toList();
    expect(again, hasLength(1), reason: 'only the dropped segment asks again');
    expect((await httpFacts(jobId))['retries'], greaterThanOrEqualTo(1));
  });

  test('pause and resume continue every segment from what it holds', () async {
    final data = bytesOf(400000);
    final resource = Resource(data)
      ..holdAt = 20000
      ..etag = '"p1"';
    server.resources['/pp.mkv'] = resource;
    final jobId = await add('/pp.mkv', extra: {'connections': 4});
    await bytesAtLeast(jobId, 65536);
    await call('download.set_paused', {'jobId': jobId, 'paused': true});
    final paused = await snapshot(jobId);
    expect(paused.state, 'paused');
    final before = server.requests.length;
    resource.release!.complete();
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect((await snapshot(jobId)).completed, paused.completed);
    await call('download.set_paused', {'jobId': jobId, 'paused': false});
    await untilState(engine, jobId, JobState.succeeded);
    expect(await File(ppath.join(downloadsDirectory.path, 'pp.mkv')).readAsBytes(), data);
    final later = rangeStarts(
        server.requests.skip(before).where((r) => r.method == 'GET').map((r) => r.range));
    expect(later, isNotEmpty);
    expect(later.toSet().intersection({0, 100000, 200000, 300000}), isEmpty,
        reason: 'segments continue after the bytes they already hold');
  });

  test('a restart continues from the recorded segment ranges', () async {
    final data = bytesOf(400000);
    final resource = Resource(data)
      ..holdAt = 20000
      ..etag = '"r1"';
    server.resources['/rs.mkv'] = resource;
    final jobId = await add('/rs.mkv', extra: {'connections': 4});
    await bytesAtLeast(jobId, 65536);
    await engine.close();
    await executor.quiesce(jobId);
    await http.close();
    final before = server.requests.length;
    resource.holdAt = null;
    resource.release?.complete();
    http = newBackend();
    await connect();
    await untilState(engine, jobId, JobState.succeeded);
    expect(await File(ppath.join(downloadsDirectory.path, 'rs.mkv')).readAsBytes(), data);
    final later = rangeStarts(
        server.requests.skip(before).where((r) => r.method == 'GET').map((r) => r.range));
    expect(later, isNotEmpty);
    expect(later.toSet().intersection({0, 100000, 200000, 300000}), isEmpty);
  });

  test('a server without Range falls back to one connection and says why',
      () async {
    final data = bytesOf(90000);
    server.resources['/nr.mkv'] = Resource(data)..ranges = false;
    final jobId = await add('/nr.mkv', extra: {'connections': 8});
    await untilState(engine, jobId, JobState.succeeded);
    expect(await File(ppath.join(downloadsDirectory.path, 'nr.mkv')).readAsBytes(), data);
    expect(server.requests.every((r) => r.range == null), true);
    final connections = (await httpFacts(jobId))['connections'] as Map;
    expect(connections['requested'], 8);
    expect(connections['used'], 1);
    expect(connections['reason'], 'no_range');
    expect(connections.containsKey('segments'), false);
  });

  test('a single connection reports requested 1, used 1', () async {
    server.resources['/one.mkv'] = Resource(bytesOf(5000));
    final jobId = await add('/one.mkv');
    await untilState(engine, jobId, JobState.succeeded);
    expect((await httpFacts(jobId))['connections'],
        {'requested': 1, 'used': 1, 'reason': null});
  });

  test('connections outside 1-8 and on other backends are refused', () async {
    for (final value in [0, 9, -1]) {
      final outcome = await harness.invokeJson(
          'download.add',
          {
            'source': server.url('/a'),
            'backend': {'kind': 'http'},
            'connections': value
          },
          Invocation(origin: 'mcp'));
      expect(outcome, isA<Failed>(), reason: '$value');
      expect((outcome as Failed).failure.code, FailureCode.invalidInput);
    }
    final builtin = await harness.invokeJson(
        'download.add',
        {
          'source': 'magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567',
          'backend': {'kind': 'builtin'},
          'connections': 4
        },
        Invocation(origin: 'mcp'));
    expect(builtin, isA<Failed>());
    expect((builtin as Failed).failure.code, FailureCode.invalidInput);
    expect(await engine.list(type: 'download'), isEmpty);
    expect(server.requests, isEmpty);
  });

  test('stall means no segment received a byte', () async {
    final resource = Resource(bytesOf(400000))
      ..holdAt = 20000
      ..etag = '"s1"';
    server.resources['/ms.mkv'] = resource;
    final jobId = await add('/ms.mkv', extra: {'connections': 4});
    await bytesAtLeast(jobId, 65536);
    skew = const Duration(minutes: 6);
    var health = (await snapshot(jobId)).health!;
    expect(health['secondsWithoutProgress'], greaterThanOrEqualTo(300));
    // One segment moving again is progress for the download.
    skew = Duration.zero;
    resource.release!.complete();
    await untilState(engine, jobId, JobState.succeeded);
    health = (await snapshot(jobId)).health!;
    expect(health['secondsWithoutProgress'], lessThan(60));
  });

  test('content that changed under If-Range starts the download over', () async {
    final data = bytesOf(200000);
    final changed = Uint8List.fromList([for (final b in data) (b + 1) & 0xff]);
    final resource = Resource(data)
      ..holdAt = 20000
      ..etag = '"v1"';
    server.resources['/chg.mkv'] = resource;
    final jobId = await add('/chg.mkv', extra: {'connections': 2});
    await bytesAtLeast(jobId, 32768);
    await call('download.set_paused', {'jobId': jobId, 'paused': true});
    resource
      ..bytes = changed
      ..etag = '"v2"'
      ..holdAt = null;
    resource.release!.complete();
    await call('download.set_paused', {'jobId': jobId, 'paused': false});
    await untilState(engine, jobId, JobState.succeeded);
    expect(await File(ppath.join(downloadsDirectory.path, 'chg.mkv')).readAsBytes(), changed);
    final facts = await httpFacts(jobId);
    expect(facts['resume'], 'ignored');
    expect(facts['etag'], '"v2"');
    expect((facts['connections'] as Map)['used'], 2);
  });

  test('URL file names are decoded exactly once', () async {
    const literal = 'show%20captions.mkv';
    final encoded = Uri.encodeComponent(literal);
    server.resources['/$encoded'] = Resource(bytesOf(800));
    final request = HttpDownloadBackend.prepare(server.url('/$encoded'));
    expect(request.title, literal);
    final item = await http.add(request);
    expect(item.title, literal);
    await eventually(() async => (await http.read(item.handle)).finished);
    expect(
        await File(ppath.join(downloadsDirectory.path, literal)).readAsBytes(),
        bytesOf(800));
  });

  test('long names keep whole Unicode scalars and a useful extension',
      () async {
    for (final (i, (name, expected)) in [
      ('x${'🎬' * 100}.mkv', 'x${'🎬' * 48}.mkv'),
      ('${'第' * 100}.mp4', '${'第' * 65}.mp4'),
      ('a.${'b' * 255}', 'a.${'b' * 198}'),
    ].indexed) {
      final path = '/file/$i';
      server.resources[path] = Resource(bytesOf(800))
        ..disposition =
            "attachment; filename*=UTF-8''${Uri.encodeComponent(name)}";
      final preview = await call('download.preview', {
        'source': server.url(path),
        'backend': {'kind': 'http'}
      });
      expect(preview['fileName'], expected);
      final item =
          await http.add(HttpDownloadBackend.prepare(server.url(path)));
      expect(item.title, expected);
      expect(utf8.encode(item.title).length, lessThanOrEqualTo(200));
      await eventually(() async => (await http.read(item.handle)).finished);
      expect(
          await File(ppath.join(downloadsDirectory.path, expected))
              .readAsBytes(),
          bytesOf(800));
    }
  });

  test('preview never claims the size of the probe as the complete file',
      () async {
    final item = Resource(bytesOf(15000))..denyHead = true;
    server.resources['/fragment.bin'] = item;
    for (final (range, total, valid) in [
      ('bytes 0-0/*', null, true),
      ('Bytes 0-0/15000', 15000, true),
      ('bytes 0-1/15000', null, false),
      ('bytes 4-4/15000', null, false),
      ('bytes 0-0/0', null, false),
      ('bytes 0-0/99999999999999999999999', null, false),
    ]) {
      item.rangeDescription = range;
      final facts = await call('download.preview', {
        'source': server.url('/fragment.bin'),
        'backend': {'kind': 'http'}
      });
      expect(facts['contentLength'], total, reason: range);
      expect(facts['acceptRanges'], valid, reason: range);
    }
  });

  for (final connections in [1, 2]) {
    test(
        'changed validators on 206 cannot mix earlier and new media with $connections connections',
        () async {
      final data = bytesOf(160000);
      final next = Uint8List.fromList([for (final b in data) b ^ 0x7f]);
      final clip = Resource(data)
        ..holdAt = 18000
        ..ignoreIfRange = true
        ..etag = '"before"';
      server.resources['/edition.mkv'] = clip;
      final id = await add('/edition.mkv', extra: {'connections': connections});
      await bytesAtLeast(id, 16000);
      await call('download.set_paused', {'jobId': id, 'paused': true});
      clip
        ..bytes = next
        ..etag = '"after"'
        ..holdAt = null;
      clip.release!.complete();
      await call('download.set_paused', {'jobId': id, 'paused': false});
      await untilState(engine, id, JobState.succeeded);
      final file =
          await File(ppath.join(downloadsDirectory.path, 'edition.mkv'))
              .readAsBytes();
      expect(file, orderedEquals(next));
      expect((await httpFacts(id))['etag'], '"after"');
    });

    test(
        'short valid 206 windows continue without repeated failures with $connections connections',
        () async {
      final data = bytesOf(180000);
      final clip = Resource(data)..rangeLimit = 16384;
      if (connections == 1) clip.dropAfter = 24000;
      server.resources['/windows.mkv'] = clip;
      final id = await add('/windows.mkv', extra: {'connections': connections});
      await untilState(engine, id, JobState.succeeded);
      final file =
          await File(ppath.join(downloadsDirectory.path, 'windows.mkv'))
              .readAsBytes();
      expect(file, orderedEquals(data));
      expect((await httpFacts(id))['retries'], connections == 1 ? 1 : 0);
    });
    test(
        'unusable ranges fall back to a complete response with $connections connections',
        () async {
      final data = bytesOf(160000);
      final clip = Resource(data)..rangeDescription = 'bytes 0-0/0';
      if (connections == 1) clip.dropAfter = 24000;
      server.resources['/broken.mkv'] = clip;
      final id = await add('/broken.mkv', extra: {'connections': connections});
      await untilState(engine, id, JobState.succeeded);
      final file = await File(ppath.join(downloadsDirectory.path, 'broken.mkv'))
          .readAsBytes();
      expect(file, orderedEquals(data));
      final gets = server.requests.where((request) => request.method == 'GET');
      expect(gets.where((request) => request.range == null), hasLength(2));
      expect(gets.where((request) => request.range != null), isNotEmpty);
      expect(gets.length, lessThan(8));
    });
  }

  test('a dropped capped range resumes from its last written byte', () async {
    final data = bytesOf(192 * 1024);
    final release = Completer<void>();
    server.resources['/drop.bin'] = Resource(data)
      ..rangeLimit = 8192
      ..dropAt[8192] = 2048
      ..beforeDrop = release;
    final job = await add('/drop.bin', extra: {'connections': 2});
    await bytesAtLeast(job, data.length ~/ 2 + 10240);
    release.complete();
    await untilState(engine, job, JobState.succeeded);
    expect(
        await File(ppath.join(downloadsDirectory.path, 'drop.bin'))
            .readAsBytes(),
        orderedEquals(data));
    expect(
        server.requests.any(
            (request) => request.range?.startsWith('bytes=10240-') == true),
        isTrue,
        reason: server.requests.map((r) => r.range).toList().toString());
    expect((await httpFacts(job))['retries'], 1);
    expect(server.ports.length, lessThanOrEqualTo(4));
  });

  for (final restart in [false, true]) {
    test(
        'a truncated part only retains bytes still on disk after ${restart ? 'restart' : 'pause'}',
        () async {
      final data = bytesOf(400000);
      final clip = Resource(data)
        ..holdAt = 20000
        ..etag = '"r1"';
      server.resources['/trimmed.mkv'] = clip;
      final id = await add('/trimmed.mkv', extra: {'connections': 4});
      await bytesAtLeast(id, 65536);
      await call('download.set_paused', {'jobId': id, 'paused': true});
      if (restart) {
        await engine.close();
        await executor.quiesce(id);
        await http.close();
      }
      final path = ppath.join(downloadsDirectory.path, 'trimmed.mkv');
      final part =
          await File('$path.nipaplay-part').open(mode: FileMode.append);
      await part.truncate(110000);
      await part.close();
      clip.holdAt = null;
      clip.release?.complete();
      final before = server.requests.length;
      if (restart) {
        http = newBackend();
        await connect();
      }
      await call('download.set_paused', {'jobId': id, 'paused': false});
      await untilState(engine, id, JobState.succeeded);
      final resumed =
          rangeStarts(server.requests.skip(before).map((r) => r.range));
      expect(resumed, containsAll([110000, 200000, 300000]));
      expect(await File(path).readAsBytes(), orderedEquals(data));
    });
  }

  test('concurrent downloads of the same URL share a single transfer',
      () async {
    final data = bytesOf(100000);
    final clip = Resource(data)..holdAt = 20000;
    server.resources['/shared.bin'] = clip;
    final request = HttpDownloadBackend.prepare(server.url('/shared.bin'));
    final results =
        await Future.wait([for (var i = 0; i < 6; i++) http.add(request)]);
    expect(results.map((item) => item.handle).toSet(), hasLength(1));
    expect(server.requests, hasLength(1));
    clip.holdAt = null;
    clip.release?.complete();
    await eventually(
        () async => (await http.read(results.first.handle)).finished);
    expect(
        await File(ppath.join(downloadsDirectory.path, 'shared.bin'))
            .readAsBytes(),
        orderedEquals(data));
  });

  test('concurrent same-name downloads reserve independent output paths',
      () async {
    final calls = <Future<DownloadSnapshot>>[];
    for (var i = 0; i < 6; i++) {
      final path = '/source/$i';
      server.resources[path] = Resource(bytesOf(60000 + i))
        ..disposition = 'attachment; filename="same.bin"'
        ..holdAt = 2000;
      calls.add(http.add(HttpDownloadBackend.prepare(server.url(path))));
    }
    final results = await Future.wait(calls);
    expect(results.map((item) => item.title).toSet(), hasLength(6));
    for (final resource in server.resources.values) {
      resource.holdAt = null;
      resource.release?.complete();
    }
    await eventually(
        () async => (await http.list()).every((item) => item.finished));
    for (final (i, item) in results.indexed) {
      expect(
          await File(ppath.join(downloadsDirectory.path, item.title))
              .readAsBytes(),
          orderedEquals(bytesOf(60000 + i)));
    }
  });

  test('closing a segmented transfer only closes live response clients once',
      () async {
    final clients = <_ObservedClient>[];
    customClient = () {
      final client = _ObservedClient();
      clients.add(client);
      return client;
    };
    addTearDown(() => customClient = null);
    server.resources['/many.bin'] = Resource(bytesOf(192 * 1024))
      ..rangeLimit = 4096;
    final job = await add('/many.bin', extra: {'connections': 2});
    await untilState(engine, job, JobState.succeeded);
    expect(server.requests.length, greaterThan(40));
    expect(clients.map((client) => client.closes), everyElement(1));
    expect(server.ports.length, lessThanOrEqualTo(3));
  });
}
