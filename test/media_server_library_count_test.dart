import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/services/emby_service.dart';
import 'package:nipaplay/services/jellyfin_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Two libraries; the count request of `b` loses its connection.
Future<(HttpServer, List<Uri>)> _server(String prefix, String views) async {
  final requests = <Uri>[];
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) async {
    requests.add(request.uri);
    final parent = request.uri.queryParameters['parentId'];
    if (parent == 'b') {
      final socket = await request.response.detachSocket(writeHeaders: false);
      socket.destroy();
      return;
    }
    request.response.headers.contentType = ContentType.json;
    if (request.uri.path == views) {
      request.response.write(jsonEncode({
        'Items': [
          {'Id': 'a', 'Name': 'A', 'CollectionType': 'tvshows'},
          {'Id': 'b', 'Name': 'B', 'CollectionType': 'movies'},
        ],
      }));
    } else if (parent == 'a') {
      request.response.write(jsonEncode({'Items': [], 'TotalRecordCount': 3}));
    } else {
      request.response.statusCode = HttpStatus.notFound;
    }
    await request.response.close();
  });
  return (server, requests);
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  // A count request that failed used to abort the whole list, so a server
  // with many libraries showed none after one network blip (#1091).
  test('Emby lists every library when one count request fails', () async {
    final (server, requests) = await _server('/emby', '/emby/Users/u/Views');
    final service = EmbyService.instance;
    addTearDown(() async {
      service.isConnected = false;
      service.availableLibraries.clear();
      await server.close(force: true);
    });
    service.currentProfile = null;
    service.serverUrl = 'http://${server.address.address}:${server.port}';
    service.userId = 'u';
    service.accessToken = 't';
    service.isConnected = true;
    service.availableLibraries.clear();

    await service.loadAvailableLibraries();

    expect(service.availableLibraries.map((l) => (l.id, l.totalItems)),
        [('a', 3), ('b', 0)]);
    final counts = requests.where((uri) => uri.queryParameters['parentId'] != null);
    expect(counts.map((uri) => uri.queryParameters['Limit']), everyElement('1'));
  });

  test('Jellyfin lists every library when one count request fails', () async {
    final (server, requests) = await _server('', '/UserViews');
    final service = JellyfinService.instance;
    addTearDown(() async {
      service.isConnected = false;
      service.availableLibraries.clear();
      await server.close(force: true);
    });
    service.currentProfile = null;
    service.serverUrl = 'http://${server.address.address}:${server.port}';
    service.userId = 'u';
    service.accessToken = 't';
    service.isConnected = true;
    service.availableLibraries.clear();

    await service.loadAvailableLibraries();

    expect(service.availableLibraries.map((l) => (l.id, l.totalItems)),
        [('a', 3), ('b', 0)]);
    final counts = requests.where((uri) => uri.queryParameters['parentId'] != null);
    expect(counts.map((uri) => uri.queryParameters['Limit']), everyElement('1'));
  });
}
