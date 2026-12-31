import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipa_harness/nipa_harness.dart';
import 'package:nipaplay/next/capabilities/seedbox_capability.dart';
import 'package:nipaplay/next/downloads/qbittorrent_hub.dart';

import '../security/memory_vault.dart';
import 'fake_qbittorrent.dart';

const _hash = '0123456789abcdef0123456789abcdef01234567';
const _auth = 'Test user explicitly approved this operation on the test box';
const _target = {'hash': _hash, 'userAuthorization': _auth};
const _secret = 'sensitive-test-credential';
const _announce =
    'https://private.invalid/opaque-value/announce?passkey=hidden';

void main() {
  late Directory temp;
  late QbittorrentHub hub;
  late Harness harness;
  late File journal;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('seedbox-actions-');
    hub = QbittorrentHub(
        file: File('${temp.path}/backends.json'), vault: MemoryVault());
    journal = File('${temp.path}/audit.jsonl');
    harness = Harness([SeedboxCapability(qbittorrent: hub)],
        observers: [JsonlJournal(journal)]);
  });
  tearDown(() async {
    await hub.close();
    await temp.delete(recursive: true);
  });

  Future<JsonMap> call(String op, [JsonMap input = const {}]) async =>
      (await harness.invokeJson('download.seedbox.$op', {'id': 'box', ...input},
              Invocation(origin: 'mesh:test')))
          .toEnvelope();
  Future<JsonMap> result(String op, [JsonMap input = const {}]) async {
    final env = await call(op, input);
    expect(env['status'], 'completed', reason: jsonEncode(env));
    return env['result'] as JsonMap;
  }

  Future<FakeQbittorrent> box({bool v5 = true}) async {
    final fake = FakeQbittorrent(v5: v5, password: _secret)
      ..basePath = '/box'
      ..requireBasicAuth = true;
    await fake.start();
    addTearDown(fake.stop);
    fake.torrents[_hash] = FakeTorrent(_hash, 'episode.mkv', '/private', [
      FakeFile('sub/episode.mkv', 500, progress: 0.25),
      FakeFile(_announce, 100),
      FakeFile(_secret, 22),
    ]);
    await hub.save(
        name: 'Box',
        address: fake.address.toString(),
        local: false,
        username: fake.username,
        password: fake.password);
    return fake;
  }

  for (final v5 in [false, true]) {
    test(
        'qB ${v5 ? 5 : 4} untracked torrent, proxy login, renewal and single-target controls',
        () async {
      final fake = await box(v5: v5);
      final list = await result('list');
      expect((list['torrents'] as List).single['hash'], _hash);
      expect(fake.basicChallenges, 1);
      expect(fake.logins, 1);
      fake.expireSession();
      final paused =
          await result('pause', {..._target, 'hash': _hash.toUpperCase()});
      expect(paused['accepted'], true);
      expect(fake.logins, 2);
      expect(fake.torrents[_hash]!.paused, true);
      final health = await result('health', {'hash': _hash});
      expect(health['paused'], true);
      expect(health['connectedSeeds'], 1);
      expect(health['completedBytes'], 125);
      await result('resume', _target);
      expect(fake.torrents[_hash]!.paused, false);
      final files = await result('files', {'hash': _hash, 'limit': 1});
      expect(files['nextOffset'], 1);
      expect((files['files'] as List).first['name'], 'sub/episode.mkv');
      final remaining = await result('files', {'hash': _hash, 'offset': 1});
      expect(remaining['nextOffset'], isNull);
      expect((remaining['files'] as List).map((e) => e['name']),
          everyElement('[redacted]'));
      final limits = await result('limits.set', {
        'scope': 'session',
        'downloadBytesPerSecond': 123,
        'userAuthorization': _auth
      });
      expect((limits['actual'] as Map)['downloadBytesPerSecond'], 123);
      expect(
          (await result(
              'limits.get', {'scope': 'session'}))['alternativeLimitsActive'],
          false);
      expect(fake.deletions, isEmpty);
      final log = await journal.readAsString();
      for (final marker in [
        _secret,
        'private.invalid',
        'opaque-value',
        '127.0.0.1',
        '/private',
        'passkey',
        'sid2x'
      ]) {
        expect(log, isNot(contains(marker)));
      }
    });
  }
  test(
      'invalid targets, missing consent and non-allowlisted operations never make a request',
      () async {
    final fake = await box();
    for (final op in [
      'pause',
      'resume',
      'reannounce',
      'recheck',
      'queue',
      'limits.set'
    ]) {
      final base = <String, Object?>{
        'hash': _hash,
        if (op == 'queue') 'position': 'top',
        if (op == 'limits.set') ...{
          'scope': 'torrent',
          'uploadBytesPerSecond': 0
        }
      };
      expect((await call(op, base))['status'], 'failed');
      expect((await call(op, {...base, 'userAuthorization': '   '}))['status'],
          'failed');
    }
    for (final hash in [
      'all',
      'a' * 41,
      'g' * 40,
      '$_hash|all',
      '$_hash\n',
      '$_hash|$_hash'
    ]) {
      expect((await call('pause', {..._target, 'hash': hash}))['status'],
          'failed');
    }
    for (final entry in <(String, JsonMap)>[
      ('pause', {..._target, 'id': 'missing'}),
      ('delete', _target),
      ('remove', _target),
      ('queue', {..._target, 'position': 'delete'}),
      ('health', {'hash': _hash, 'endpoint': 'torrents/delete'}),
      (
        'limits.set',
        {..._target, 'scope': 'session', 'uploadBytesPerSecond': 45}
      ),
      (
        'limits.set',
        {
          'userAuthorization': _auth,
          'scope': 'torrent',
          'downloadBytesPerSecond': 42
        }
      ),
      ('limits.set', {..._target, 'scope': 'torrent'}),
      (
        'limits.set',
        {..._target, 'scope': 'torrent', 'uploadBytesPerSecond': -2}
      ),
      ('session', {'url': 'http://bad.invalid'}),
      ('list', {'limit': 501}),
    ]) {
      expect((await call(entry.$1, entry.$2))['status'], 'failed');
    }
    expect(fake.requests, isEmpty);
    final missing = await call('recheck', {..._target, 'hash': 'b' * 64});
    expect((missing['error'] as Map)['code'], 'not_found');
    expect(fake.requests.where((p) => p.contains('recheck')), isEmpty);
    expect(fake.deletions, isEmpty);
  });

  test(
      'typed diagnostics and fixed WebUI writes; tracker details and failures never expose raw text',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final writes = <String>[];
    var upload = 25, download = 10;
    var reject = false;
    server.listen((req) async {
      final ep = req.uri.path.substring('/api/v2/'.length);
      final out = req.response;
      if (req.method == 'POST') {
        final form = Uri.splitQueryString(await utf8.decoder.bind(req).join());
        expect(form['hashes'], _hash);
        writes.add(ep);
        if (reject) {
          out.statusCode = 409;
          out.write(_announce);
        }
        if (ep == 'torrents/setUploadLimit') upload = int.parse(form['limit']!);
        if (ep == 'torrents/setDownloadLimit') {
          download = int.parse(form['limit']!);
        }
      } else {
        switch (ep) {
          case 'transfer/info':
            out.write(jsonEncode({
              'connection_status': 'firewalled',
              'dht_nodes': 321,
              'dl_info_speed': 900,
              'up_info_speed': 170,
              'dl_info_data': 998,
              'up_info_data': 152,
              'extra': _announce
            }));
          case 'torrents/info':
            out.write(jsonEncode([
              {
                'hash': _hash,
                'name': _announce,
                'state': _announce,
                'save_path': _announce,
                'tracker': _announce,
                'magnet_uri': _announce,
                'availability': 0.8,
                'dl_limit': download,
                'up_limit': upload
              },
              if (req.uri.queryParameters['limit'] == '2')
                {'hash': 'b' * 64, 'name': 'second'}
            ]));
          case 'torrents/trackers':
            expect(req.uri.queryParameters['hash'], _hash);
            if (reject) {
              out.statusCode = 500;
              out.write(_announce);
              break;
            }
            out.write(jsonEncode([
              {
                'url': _announce,
                'msg': 'connection timed out $_announce',
                'num_peers': 20,
                'num_seeds': 2,
                'status': 4,
                'tier': 1
              },
              {'url': '** [DHT] **', 'status': 2, 'num_peers': 5},
              {
                'url': 'udp://private.invalid:200/secret',
                'status': 4,
                'msg': 'invalid passkey: hidden'
              },
              {
                'url': _announce,
                'status': 1,
                'msg': 'opaque-value',
                'tier': _announce
              },
            ]));
          default:
            out.statusCode = 404;
        }
      }
      await out.close();
    });
    await hub.save(
        name: 'Box', address: 'http://127.0.0.1:${server.port}', local: false);
    final session = await result('session');
    expect(session['dhtNodes'], 321);
    expect(session['connectionStatus'], 'firewalled');
    expect(session['downloadBytesPerSecond'], 900);
    expect(session['uploadBytesPerSecond'], 170);
    final info = await result('health', {'hash': _hash});
    expect(info['availability'], 0.8);
    expect(info['state'], 'unknown');
    expect(info['name'], '[redacted]');
    expect((await result('list', {'limit': 1}))['nextOffset'], 1);
    final trackers =
        (await result('trackers', {'hash': _hash}))['trackers'] as List;
    expect(trackers.first['messageCategory'], 'timeout');
    expect(trackers.first['protocol'], 'https');
    expect(trackers.first['status'], 'not_working');
    expect(trackers[1]['kind'], 'dht');
    expect(trackers[2]['messageCategory'], 'access_denied');
    expect(trackers.last['tier'], isNull);
    for (final cmd in ['reannounce', 'recheck']) {
      expect((await result(cmd, _target))['accepted'], true);
    }
    for (final pos in ['up', 'down', 'top', 'bottom']) {
      await result('queue', {..._target, 'position': pos});
    }
    await result('limits.set', {
      ..._target,
      'scope': 'torrent',
      'uploadBytesPerSecond': 0,
      'downloadBytesPerSecond': 1200
    });
    final limits =
        await result('limits.get', {'scope': 'torrent', 'hash': _hash});
    expect(limits['actual'],
        {'uploadBytesPerSecond': 0, 'downloadBytesPerSecond': 1200});
    expect(
        writes,
        [
          'reannounce',
          'recheck',
          'increasePrio',
          'decreasePrio',
          'topPrio',
          'bottomPrio',
          'setDownloadLimit',
          'setUploadLimit'
        ].map((s) => 'torrents/$s'));
    reject = true;
    final conflict = await call('queue', {..._target, 'position': 'bottom'});
    expect((conflict['error'] as Map)['code'], 'conflict');
    final failure = await call('trackers', {'hash': _hash});
    expect(failure['status'], 'failed');
    final text = jsonEncode([session, info, trackers, failure, conflict]) +
        await journal.readAsString();
    for (final marker in [
      'private.invalid',
      'opaque-value',
      '127.0.0.1',
      'passkey',
      'hidden',
      '://'
    ]) {
      expect(text, isNot(contains(marker)));
    }
  });
}
