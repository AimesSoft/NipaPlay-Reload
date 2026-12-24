import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/services/webdav_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const legacyName = 'nas';
  const legacyUrl = 'http://192.168.3.39:5244/dav/';
  const legacyUsername = 'admin';
  const legacyPassword = 'pw';

  String deriveLegacyId(String url, String username) => const Uuid().v5(
        '6ba7b811-9dad-11d1-80b4-00c04fd430c8',
        'nipaplay:webdav:$url|$username',
      );

  test('加载无 id 的旧连接时按 url|username 派生稳定 id 并可直接解析', () async {
    SharedPreferences.setMockInitialValues({
      'webdav_connections': json.encode([
        {
          'name': legacyName,
          'url': legacyUrl,
          'username': legacyUsername,
          'password': legacyPassword,
        },
      ]),
    });
    final service = WebDAVService.forTesting();
    await service.initialize();

    final legacyId = deriveLegacyId(legacyUrl, legacyUsername);
    expect(service.connections.single.id, legacyId);
    expect(
      service.resolveMediaPath('webdav://$legacyId/D:/Qbit/show/01.mp4'),
      isNotNull,
    );
  });

  test('连接删除重建后，旧条目引用的派生 id 重绑到新连接', () async {
    final newId = const Uuid().v4();
    SharedPreferences.setMockInitialValues({
      'webdav_connections': json.encode([
        {
          'id': newId,
          'name': legacyName,
          'url': legacyUrl,
          'username': legacyUsername,
          'password': legacyPassword,
        },
      ]),
    });
    final service = WebDAVService.forTesting();
    await service.initialize();

    final legacyId = deriveLegacyId(legacyUrl, legacyUsername);
    final resolved =
        service.resolveMediaPath('webdav://$legacyId/D:/Qbit/show/01.mp4');
    expect(resolved, isNotNull);
    expect(resolved!.connection.id, newId);
  });

  test('旧公网地址迁移到 wanUrl 后仍可按旧 id 重绑', () async {
    const publicUrl = 'https://nas.example.com/dav/';
    final newId = const Uuid().v4();
    SharedPreferences.setMockInitialValues({
      'webdav_connections': json.encode([
        {
          'id': newId,
          'name': legacyName,
          'url': publicUrl,
          'username': legacyUsername,
          'password': legacyPassword,
        },
      ]),
    });
    final service = WebDAVService.forTesting();
    await service.initialize();

    expect(service.connections.single.url, isEmpty);
    expect(service.connections.single.wanUrl, publicUrl);
    for (final url in [publicUrl, 'https://nas.example.com/dav']) {
      final legacyId = deriveLegacyId(url, legacyUsername);
      final resolved =
          service.resolveMediaPath('webdav://$legacyId/show/01.mp4');
      expect(resolved, isNotNull);
      expect(resolved!.connection.id, newId);
    }
  });

  test('无 id 的纯公网连接保留按公网地址区分的派生 id', () {
    WebDAVConnection load(String wanUrl) => WebDAVConnection.fromJson({
          'name': legacyName,
          'url': '',
          'wanUrl': wanUrl,
          'username': legacyUsername,
          'password': legacyPassword,
        });
    const firstUrl = 'https://first.example.com/dav/';
    final first = load(firstUrl);
    final second = load('https://second.example.com/dav/');
    expect(
      first.id,
      const Uuid().v5(
        '6ba7b811-9dad-11d1-80b4-00c04fd430c8',
        'nipaplay:webdav:wan:$firstUrl|$legacyUsername',
      ),
    );
    expect(second.id, isNot(first.id));
    expect(load(firstUrl).id, first.id);
  });

  test('URL 与用户名都对不上的旧 id 不做重绑', () async {
    final newId = const Uuid().v4();
    SharedPreferences.setMockInitialValues({
      'webdav_connections': json.encode([
        {
          'id': newId,
          'name': legacyName,
          'url': 'http://10.0.0.2:5005/dav/',
          'username': 'other',
          'password': legacyPassword,
        },
      ]),
    });
    final service = WebDAVService.forTesting();
    await service.initialize();

    final staleId = deriveLegacyId(legacyUrl, legacyUsername);
    expect(
      service.resolveMediaPath('webdav://$staleId/D:/Qbit/show/01.mp4'),
      isNull,
    );
  });

  test('LAN and WAN history strips the matched root before switching routes',
      () async {
    const wan = 'https://fixture.invalid/public/series/';
    SharedPreferences.setMockInitialValues({
      'webdav_connections': jsonEncode([
        {
          'id': 'two-roots',
          'name': legacyName,
          'url': legacyUrl,
          'wanUrl': wan,
          'username': '',
          'password': '',
        }
      ]),
    });
    final service = WebDAVService.forTesting();
    await service.initialize();
    const relative = 'Season%201/episode%2F03%23.mkv';
    for (final preferWan in [false, true]) {
      service.setPreferredAddress('two-roots', useWan: preferWan);
      for (final source in [legacyUrl, wan]) {
        final resolved = service.resolveFileUrl('$source$relative')!;
        expect(resolved.relativePath, '/$relative');
        expect(service.getFileUrl(resolved.connection, resolved.relativePath),
            '${preferWan ? wan : legacyUrl}$relative');
      }
    }
  });

  test('a stable reference takes precedence over another library display name',
      () async {
    SharedPreferences.setMockInitialValues({
      'webdav_connections': jsonEncode([
        {'id': 'aaa', 'name': 'bbb', 'url': legacyUrl},
        {'id': 'bbb', 'name': 'real', 'url': legacyUrl},
      ]),
    });
    final service = WebDAVService.forTesting();
    await service.initialize();
    expect(
        service.resolveMediaPath('webdav://bbb/a.mkv')?.connection.id, 'bbb');
  });

  test('a WAN-only derived ID is recoverable after the connection is recreated',
      () async {
    final record = <String, dynamic>{
      'name': 'WAN',
      'url': '',
      'wanUrl': 'https://fixture.invalid/files/',
      'username': 'member'
    };
    final previous = WebDAVConnection.fromJson(record).id;
    SharedPreferences.setMockInitialValues({
      'webdav_connections': jsonEncode([
        {...record, 'id': 'recreated'}
      ]),
    });
    final service = WebDAVService.forTesting();
    await service.initialize();
    expect(service.resolveMediaPath('webdav://$previous/01.mkv')?.connection.id,
        'recreated');
  });
}
