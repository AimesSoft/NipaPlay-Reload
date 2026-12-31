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
      FakeFile('Token = $_hash', 1),
      FakeFile('passkey=opaque-value', 1),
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
    expect(trackers.first['host'], 'private.invalid');
    expect(trackers.first['detail'], 'Connection timed out');
    expect(trackers[2]['port'], 200);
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
    final batch = await result('batch', {
      'command': 'limits.set',
      'uploadBytesPerSecond': 200,
      'hashes': [_hash],
      'userAuthorization': _auth
    });
    expect((batch['results'] as List).single['applied'], true);
    expect(upload, 200);
    reject = true;
    final conflict = await call('queue', {..._target, 'position': 'bottom'});
    expect((conflict['error'] as Map)['code'], 'conflict');
    final failure = await call('trackers', {'hash': _hash});
    expect(failure['status'], 'failed');
    final text = jsonEncode([session, info, trackers, failure, conflict]) +
        await journal.readAsString();
    for (final marker in [
      'opaque-value',
      '127.0.0.1',
      'passkey',
      'hidden',
      '://'
    ]) {
      expect(text, isNot(contains(marker)));
    }
  });

  for (final v5 in [true, false]) {
    test(
        'qB ${v5 ? 5 : 4} batch normalizes, deduplicates, and reports partial failure',
        () async {
      final fake = await box(v5: v5);
      final input = {
        'command': 'pause',
        'hashes': [_hash, _hash.toUpperCase(), 'a' * 40],
        'userAuthorization': _auth
      };
      expect(
          (await call('batch', {
            ...input,
            'hashes': [_hash, 'all']
          }))['status'],
          'failed');
      expect((await call('batch', {...input, 'command': 'queue'}))['status'],
          'failed');
      expect(
          (await call('batch', {...input, 'userAuthorization': ''}))['status'],
          'failed');
      expect(fake.requests, isEmpty);
      final rows = (await result('batch', input))['results'] as List;
      expect(rows.length, 2);
      expect(rows.first['accepted'], true);
      expect(rows.last['errorCode'], 'not_found');
      expect(fake.torrents[_hash]!.paused, true);
      await result('batch', {
        ...input,
        'command': 'resume',
        'hashes': [_hash]
      });
      expect(fake.torrents[_hash]!.paused, false);
    });
  }

  test(
      'tracker references, settings projection, priorities, shares, peers and diagnostics',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    const name = '[Fansub] R&D + Token [CRC=$_hash] [100%25].mkv';
    const newUrl = 'https://t.example.net/announce?p=private-value';
    const url2 = 'udp://second.example.net:6969/announce';
    final trackers = [_announce];
    final settings = <String, Object>{
      'dht': false,
      'pex': true,
      'listen_port': 5555,
      'queueing_enabled': false,
      'max_connec': 15,
      'max_ratio_act': 0,
      'web_ui_password': _secret,
      'proxy_password': _secret
    };
    var force = false, priority = 1, ratio = -1.0, minutes = -1;
    final writes = <String>[];
    server.listen((req) async {
      final ep = req.uri.path.substring('/api/v2/'.length);
      final out = req.response;
      if (req.method == 'POST') {
        writes.add(ep);
        final form = Uri.splitQueryString(await utf8.decoder.bind(req).join());
        if (ep != 'app/setPreferences') {
          expect(form['hash'] ?? form['hashes'], _hash);
        }
        switch (ep) {
          case 'app/setPreferences':
            final patch = jsonDecode(form['json']!) as JsonMap;
            expect(patch.keys,
                unorderedEquals(['dht', 'queueing_enabled', 'max_connec']));
            if (patch['max_connec'] != 99) {
              settings.addAll(patch.cast<String, Object>());
            }
          case 'torrents/setForceStart':
            force = form['value'] == 'true';
          case 'torrents/setShareLimits':
            ratio = double.parse(form['ratioLimit']!);
            minutes = int.parse(form['seedingTimeLimit']!);
            expect(form['inactiveSeedingTimeLimit'], '6');
          case 'torrents/filePrio':
            expect(form['id'], '4|8');
            priority = int.parse(form['priority']!);
          case 'torrents/editTracker':
            expect(form['origUrl'], _announce);
            trackers.remove(form['origUrl']);
            trackers.add(form['newUrl']!);
          case 'torrents/addTrackers':
            trackers.add(form['urls']!);
          case 'torrents/removeTrackers':
            trackers.remove(form['urls']);
          default:
            fail(ep);
        }
        out.statusCode = 204;
      } else {
        final Object response = switch (ep) {
          'torrents/trackers' => [
              for (final url in trackers)
                {
                  'url': url,
                  'msg': 'HTTP/1.1 403 Forbidden $_announce',
                  'status': 4
                }
            ],
          'torrents/info' => [
              {
                'hash': _hash,
                'name': name,
                'state': 'pausedDL',
                'force_start': force,
                'ratio_limit': ratio,
                'seeding_time_limit': minutes,
                'inactive_seeding_time_limit': 6
              }
            ],
          'app/preferences' => settings,
          'torrents/properties' => {
              'nb_connections': 14,
              'save_path': _announce,
              'reannounce': 60
            },
          'sync/torrentPeers' => {
              'peers': {
                'ignored': {
                  'ip': '192.0.2.20',
                  'client': 'peer-client',
                  'flags': 'D',
                  'port': 4567,
                  'extra': _announce
                }
              }
            },
          'torrents/files' => [
              for (final index in [4, 8])
                {
                  'name': name,
                  'index': index,
                  'size': 10,
                  'priority': priority,
                  'progress': 0.1
                }
            ],
          _ => throw StateError(ep),
        };
        out.write(jsonEncode(response));
      }
      await out.close();
    });
    await hub.save(
        name: 'Box', address: 'http://127.0.0.1:${server.port}', local: false);
    final settingsRead = (await result('preferences.get'))['settings'] as Map;
    expect(settingsRead['max_ratio_act'], 0);
    expect(settingsRead['dht'], false);
    expect(settingsRead.containsKey('proxy_password'), false);
    expect(
        (await call('preferences.set', {
          'settings': {'web_ui_port': 8888},
          'userAuthorization': _auth
        }))['status'],
        'failed');
    expect(
        (await call('preferences.set', {
          'settings': {'dht': true}
        }))['status'],
        'failed');
    expect(
        (await call('files.priority', {
          ..._target,
          'indices': [4, 7],
          'priority': 6
        }))['status'],
        'failed');
    expect(
        (await call('trackers.add', {
          ..._target,
          'url': 'https://bad.example\nhttp://other.example'
        }))['status'],
        'failed');
    expect(
        (await call('preferences.set', {
          'settings': {'lsd': true},
          'userAuthorization': _auth
        }))['status'],
        'failed');
    expect(writes, isEmpty);
    expect(
        (await result('preferences.set', {
          'settings': {'dht': true, 'queueing_enabled': true, 'max_connec': 35},
          'userAuthorization': _auth
        }))['applied'],
        true);
    expect(
        (await result('preferences.set', {
          'settings': {'dht': true, 'queueing_enabled': true, 'max_connec': 99},
          'userAuthorization': _auth
        }))['applied'],
        false);
    final info = await result('health', {'hash': _hash});
    expect(info['name'], name);
    expect(
        ((await result('files', {'hash': _hash}))['files'] as List)
            .first['name'],
        name);
    expect(
        (await result('files.priority', {
          ..._target,
          'indices': [4, 8],
          'priority': 6
        }))['applied'],
        true);
    expect(
        (await result('force_start', {..._target, 'enabled': true}))['applied'],
        true);
    expect(
        (await result('share.set', {
          ..._target,
          'ratioLimit': 1.5,
          'seedingTimeLimit': 123
        }))['applied'],
        true);
    final props = await result('properties', {'hash': _hash});
    expect((props['properties'] as Map)['nb_connections'], 14);
    final peers = await result('peers', {'hash': _hash});
    expect((peers['peers'] as List).single['ip'], '192.0.2.20');
    Future<Map> firstTracker() async =>
        ((await result('trackers', {'hash': _hash}))['trackers'] as List).first
            as Map;
    final tracker = await firstTracker();
    expect(tracker['detail'], 'HTTP 403: Forbidden');
    final edit = {..._target, 'trackerId': tracker['trackerId'], 'url': newUrl};
    expect((await result('trackers.edit', edit))['applied'], true);
    expect((await call('trackers.edit', edit))['status'], 'failed');
    expect((await result('trackers.add', {..._target, 'url': url2}))['applied'],
        true);
    expect(
        (await result('trackers.remove', {
          ..._target,
          'trackerId': (await firstTracker())['trackerId']
        }))['applied'],
        true);
    expect(trackers, [url2]);
    final text = jsonEncode([settingsRead, tracker, props, peers]) +
        await journal.readAsString();
    for (final secret in [
      _secret,
      'private-value',
      'passkey',
      'opaque-value',
      'hidden',
      '/announce'
    ]) {
      expect(text, isNot(contains(secret)));
    }
  });
}
