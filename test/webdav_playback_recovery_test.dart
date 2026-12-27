import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/models/playable_item.dart';
import 'package:nipaplay/next/player/sources/resolver.dart';
import 'package:nipaplay/security/credential_store.dart';
import 'package:nipaplay/security/credential_vault.dart';
import 'package:nipaplay/services/webdav_proxy_service.dart';
import 'package:nipaplay/services/webdav_service.dart';
import 'package:nipaplay/utils/external_player_utils.dart';
import 'package:nipaplay/utils/media_identity_resolver.dart';
import 'package:nipaplay/utils/media_source_utils.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'security/memory_vault.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  final service = WebDAVService.instance;
  final proxy = WebDAVProxyService.instance;
  const folder = '/动画/第 1 季+特典';
  const file = '$folder/01 #1%2F剪辑 & 片段.mkv';
  const name = '本机 放映室';
  late String id, stable, origin;
  late HttpServer server;
  late HttpClient client;
  late MemoryVault vault;
  late CredentialRef ref;
  late List<Uri> hits;

  String oldProxy({String? conn, String path = file, int port = 12456}) =>
      Uri.http('127.0.0.1:$port', '/webdav/stream',
          {'conn': conn ?? id, 'path': path}).toString();

  Future<void> readStream(String url) async {
    final uri = Uri.parse(url);
    expect(uri.host, '127.0.0.1');
    expect(uri.port, proxy.port);
    expect(uri.queryParameters['conn'], id);
    expect(uri.queryParameters['path'], file);
    final res = await (await client.getUrl(uri)).close();
    final data = await res.fold<List<int>>([], (a, b) => a..addAll(b));
    expect(res.statusCode, HttpStatus.ok);
    expect(data, [1, 2, 3]);
    expect(hits.last.pathSegments.last, '01 #1/剪辑 & 片段.mkv');
    expect(hits.last.pathSegments[2], '第 1 季+特典');
    expect(hits.last.query, isEmpty);
  }

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
    origin = 'http://127.0.0.1:${server.port}';
    id = 'dav-${server.port}';
    stable = MediaSourceUtils.buildWebDavPath(id, file);
    hits = [];
    server.listen((request) async {
      hits.add(request.uri);
      request.response.add([1, 2, 3]);
      await request.response.close();
    });
    ref = CredentialRef('webdav_connections', id);
    vault = MemoryVault()..values[ref] = 'fixture-only';
    final previous = CredentialStore.instance;
    CredentialStore.instance =
        CredentialStore(vault, desktop: true, platform: TargetPlatform.macOS);
    addTearDown(() => CredentialStore.instance = previous);
    SharedPreferences.setMockInitialValues({
      'webdav_connections': jsonEncode([
        {
          'id': id,
          'url': '$origin/dav/',
          'wanUrl': '',
          'name': name,
          'username': 'test',
          'password': ref.placeholder,
          'credentialOrigin': origin,
        }
      ]),
      'webdav_proxy_port': 0,
    });
  });

  tearDown(() async {
    client.close(force: true);
    await proxy.stop();
    await server.close(force: true);
  });

  test('a second metadata load keeps an active playback stream usable',
      () async {
    final url =
        await MediaSourceUtils.resolveWebDavPathToUrlInitialized(stable);
    await readStream(url!);
    await service.initialize();
    await readStream(url);
  });

  test('opening the Next detail context never disrupts its source', () async {
    final plan =
        await NextSourceResolver().resolve(PlayableItem(videoPath: stable));
    expect(plan.source.locator, stable);
    await readStream(plan.source.uri);
  });

  test(
      'proxy locators of either generation recover the stable file and identity',
      () async {
    await service.initialize();
    for (final conn in [id, name]) {
      final legacy = oldProxy(conn: conn);
      expect(MediaSourceUtils.migratePath(legacy), stable);
      expect(service.resolveMediaPath(legacy)?.relativePath, file);
      expect(MediaIdentityResolver.forPath(legacy),
          MediaIdentityResolver.forPath(stable));
      expect(MediaIdentityResolver.forPath(oldProxy(conn: conn, port: 23345)),
          MediaIdentityResolver.forPath(stable));
    }
    expect(vault.reads, isEmpty);
  });

  test('cold resolution rebinds a saved loopback URL to this listener',
      () async {
    final url =
        await MediaSourceUtils.resolveWebDavPathToUrlInitialized(oldProxy());
    expect(url, isNotNull);
    await readStream(url!);
  });

  test('external playback does not hand out a stale actual URL', () async {
    final url = await resolveExternalPlayerMediaPath(
        PlayableItem(videoPath: stable, actualPlayUrl: oldProxy()));
    expect(url, isNotNull);
    await readStream(url!);
  });

  test('Next reopens legacy media with a stable locator and fresh transport',
      () async {
    final plan =
        await NextSourceResolver().resolve(PlayableItem(videoPath: oldProxy()));
    expect(plan.source.locator, stable);
    expect(plan.item.videoPath, stable);
    await readStream(plan.source.uri);
  });

  test('a missing reference never migrates to an unrelated configured source',
      () async {
    await service.initialize();
    final stale = oldProxy(conn: 'deleted-library');
    expect(
        MediaSourceUtils.migratePath(stale), 'webdav://deleted-library$file');
    expect(await MediaSourceUtils.resolveWebDavPathToUrlInitialized(stale),
        isNull);
    expect(hits, isEmpty);
    expect(vault.reads, isEmpty);
  });

  test(
      'a service URL with an unrelated base or malformed query remains untouched',
      () async {
    await service.initialize();
    for (final path in [
      'https://video.invalid/webdav/stream?conn=$id&path=/show.mkv',
      'https://video.invalid/webdav/other.mkv',
      'http://127.0.0.1:12456/webdav/stream?conn=$id',
      'http://127.0.0.1:12456/webdav/stream?path=/show.mkv',
    ]) {
      expect(MediaSourceUtils.migratePath(path), path);
    }
  });
}
