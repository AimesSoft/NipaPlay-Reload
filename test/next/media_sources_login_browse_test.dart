import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipa_harness/nipa_harness.dart';
import 'package:nipaplay/next/media/identity_store.dart';
import 'package:nipaplay/next/media_sources/capability.dart';
import 'package:nipaplay/next/media_sources/service.dart';
import 'package:nipaplay/next/tasks/sqlite_job_store.dart';
import 'package:nipaplay/security/credential_store.dart';
import 'package:nipaplay/utils/auto_sync_settings.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../security/memory_vault.dart';

const _listing = '''<?xml version="1.0"?>
<D:multistatus xmlns:D="DAV:"><D:response>
<D:href>/files/%E5%89%A7%E5%90%8D/</D:href><D:propstat><D:prop>
<D:resourcetype><D:collection/></D:resourcetype></D:prop>
<D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response><D:response>
<D:href>/files/%E5%89%A7%E5%90%8D/episode%2C1.mp4</D:href>
<D:propstat><D:prop><D:displayname>episode,1.mp4</D:displayname>
<D:getcontentlength>42</D:getcontentlength>
<D:getlastmodified>Sun, 25 May 2025 14:38:57 GMT</D:getlastmodified>
<D:resourcetype/></D:prop><D:status>HTTP/1.1 200 OK</D:status>
</D:propstat></D:response></D:multistatus>''';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late SqliteJobStore jobs;
  late IdentityStore store;
  late MediaSourcesService sources;
  late TaskEngine engine;
  late Harness harness;
  late CredentialStore previous;
  late HttpOverrides? previousHttp;
  late HttpServer fixture;

  /// Every request the WebDAV fixture received.
  late List<HttpRequest> requests;

  /// The status the fixture answers with; 207 carries [_listing].
  var status = 207;

  /// How long the fixture takes to answer.
  var delay = Duration.zero;

  setUp(() async {
    AutoSyncSettings.resetForTesting();
    previous = CredentialStore.instance;
    CredentialStore.instance = CredentialStore(MemoryVault(), desktop: true);
    SharedPreferences.setMockInitialValues({
      'server_profiles': '[]',
      'smb_connections': '[]',
      'webdav_connections': '[]'
    });
    PackageInfo.setMockInitialValues(
        appName: 'NipaPlay',
        packageName: 'nipaplay',
        version: 'test',
        buildNumber: '1',
        buildSignature: '');
    previousHttp = HttpOverrides.current;
    HttpOverrides.global = _DirectHttp();
    status = 207;
    delay = Duration.zero;
    requests = [];
    fixture = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    fixture.listen((request) async {
      requests.add(request);
      if (delay > Duration.zero) await Future<void>.delayed(delay);
      // The client's ping is an OPTIONS that must answer 200.
      final ping = request.method == 'OPTIONS' && status == 207;
      request.response.statusCode = ping ? 200 : status;
      if (status == 207 && !ping) {
        request.response
          ..headers.contentType = ContentType('application', 'xml')
          ..write(_listing);
      }
      await request.response.close();
    });
    sqfliteFfiInit();
    root = await Directory.systemTemp.createTemp('nipa-source-login-browse-');
    jobs = await SqliteJobStore.open(root, factory: databaseFactoryFfi);
    store = IdentityStore(jobs.database, 'test-device');
    sources = MediaSourcesService(store)
      ..passwordLoginWait = const Duration(seconds: 10);
    await sources.initialize();
    engine = TaskEngine(
        store: jobs,
        ownerDeviceId: 'test-device',
        executors: mediaSourcesExecutors(sources));
    sources.engine = engine;
    harness =
        Harness([MediaSourcesCapability(sources), TaskCapability(engine)]);
    await engine.start();
  });
  tearDown(() async {
    await engine.close();
    await sources.close();
    await store.closeEvents();
    await jobs.database.close();
    await root.delete(recursive: true);
    await fixture.close(force: true);
    HttpOverrides.global = previousHttp;
    CredentialStore.instance = previous;
  });

  Future<Outcome<JsonEncodable>> invoke(String name, JsonMap input) =>
      harness.invokeJson(name, input, Invocation(origin: 'test'));

  Future<JsonMap> call(String name, JsonMap input) async {
    final outcome = await invoke(name, input);
    expect(outcome, isA<Completed>(), reason: jsonEncode(outcome.toEnvelope()));
    final result = (outcome as Completed).value.toJson();
    expect(harness.lookup(name)!.spec.output.validate(result), isEmpty);
    return result;
  }

  Future<String> addSource() async {
    final added = await call('media.sources.add', {
      'type': 'webdav',
      'name': 'Fixture',
      'url': 'http://127.0.0.1:${fixture.port}',
      'username': 'viewer'
    });
    return (added['source'] as Map)['sourceId'] as String;
  }

  const authorization =
      'The user asked to log in to this WebDAV server with this password.';

  test('a password login answers with the verified outcome', () async {
    final id = await addSource();
    final login = await call('media.sources.login', {
      'sourceId': id,
      'password': 'user-given-secret',
      'userAuthorization': authorization
    });
    expect(login['method'], 'password');
    expect(login['jobId'], isA<String>());
    expect(login['state'], 'succeeded', reason: jsonEncode(login));
    expect(login['connected'], true);
    expect(login.containsKey('error'), false);
    expect(jsonEncode(login), isNot(contains('user-given-secret')));
  });

  test('a failed password login says so and carries the error', () async {
    final id = await addSource();
    status = 401;
    final login = await call('media.sources.login', {
      'sourceId': id,
      'method': 'password',
      'password': 'wrong-secret',
      'userAuthorization': authorization
    });
    expect(login['jobId'], isA<String>());
    expect(login['state'], 'failed', reason: jsonEncode(login));
    expect(login['connected'], false);
    expect((login['error'] as Map)['message'], isA<String>());
    expect(jsonEncode(login), isNot(contains('wrong-secret')));
  });

  test('a password login still running says nothing of connected yet',
      () async {
    final id = await addSource();
    delay = const Duration(seconds: 2);
    sources.passwordLoginWait = const Duration(milliseconds: 100);
    final login = await call('media.sources.login', {
      'sourceId': id,
      'method': 'password',
      'password': 'user-given-secret',
      'userAuthorization': authorization
    });
    expect(login['state'], isNot(anyOf('succeeded', 'failed', 'cancelled')),
        reason: jsonEncode(login));
    expect(login.containsKey('connected'), isTrue);
    expect(login['connected'], isNull);
    expect(login.containsKey('error'), false);
    // The job it names still carries the outcome.
    var job = await engine.wait(login['jobId'] as String,
        timeout: const Duration(seconds: 10));
    while (!job.state.isTerminal) {
      job = await engine.wait(job.jobId,
          afterRevision: job.revision, timeout: const Duration(seconds: 10));
    }
    expect(job.state, JobState.succeeded);
  });

  test('a password login still needs userAuthorization', () async {
    final id = await addSource();
    final outcome = await invoke('media.sources.login',
        {'sourceId': id, 'password': 'user-given-secret'});
    expect(outcome, isA<Failed>());
    expect((outcome as Failed).failure.code, FailureCode.invalidInput);
  });

  test('browse accepts path as an alias of parentId', () async {
    final id = await addSource();
    final byPath = await call(
        'media.sources.browse', {'sourceId': id, 'path': '/files/剧名/'});
    final byParent = await call(
        'media.sources.browse', {'sourceId': id, 'parentId': '/files/剧名/'});
    final ids = [
      for (final e in (byPath['entries'] as List).cast<Map>()) e['id']
    ];
    expect(ids, contains('/files/剧名/episode,1.mp4'));
    expect(ids, [
      for (final e in (byParent['entries'] as List).cast<Map>()) e['id']
    ]);

    final before = requests.length;
    final both = await invoke('media.sources.browse',
        {'sourceId': id, 'path': '/files/', 'parentId': '/files/'});
    expect(both, isA<Failed>());
    expect((both as Failed).failure.code, FailureCode.invalidInput);
    for (final path in ['/files/../', '/files/%2e%2e/', 'files/']) {
      final outcome =
          await invoke('media.sources.browse', {'sourceId': id, 'path': path});
      expect(outcome, isA<Failed>(), reason: path);
      expect((outcome as Failed).failure.code, FailureCode.invalidInput);
    }
    expect(requests.length, before);
  });
}

class _DirectHttp extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)..findProxy = (_) => 'DIRECT';
}
