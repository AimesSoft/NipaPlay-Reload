import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/providers/emby_provider.dart';
import 'package:nipaplay/providers/jellyfin_provider.dart';
import 'package:nipaplay/services/emby_service.dart';
import 'package:nipaplay/services/jellyfin_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A media server whose libraries answer until [down], and [broken] ones
/// never do.
class _Server {
  _Server._(this._server, this.prefix);
  final HttpServer _server;
  final String prefix;
  bool down = false;
  final Set<String> broken = {};

  String get url => 'http://${_server.address.address}:${_server.port}';

  static Future<_Server> start(String prefix) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final fake = _Server._(server, prefix);
    server.listen(fake._handle);
    return fake;
  }

  Future<void> _handle(HttpRequest request) async {
    final path = request.uri.path;
    final parent = request.uri.queryParameters['ParentId'];
    final library = path.split('/').last;
    final failing = down ||
        broken.contains(parent) ||
        (path.startsWith('$prefix/Users/u/Items/') && broken.contains(library));
    request.response.headers.contentType = ContentType.json;
    if (failing) {
      request.response.statusCode = HttpStatus.serviceUnavailable;
    } else if (path.startsWith('$prefix/Users/u/Items/')) {
      request.response.write('{"CollectionType":"tvshows"}');
    } else if (path == '$prefix/Users/u/Items' || path == '$prefix/Items') {
      final movies = request.uri.queryParameters['IncludeItemTypes'] == 'Movie';
      request.response.write(jsonEncode({
        'Items': [
          {
            'Id': '${movies ? 'movie' : 'series'}-$parent',
            'Name': 'item $parent',
            'Type': movies ? 'Movie' : 'Series',
            'DateCreated': '2026-12-01T00:00:00Z',
          }
        ],
        'TotalRecordCount': 1,
      }));
    } else {
      request.response.statusCode = HttpStatus.notFound;
    }
    await request.response.close();
  }

  Future<void> close() => _server.close(force: true);
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  // A refresh that reaches no library used to come back as an empty list
  // and replace what was shown (#1184).
  group('Emby', () {
    late _Server server;
    late EmbyService service;
    setUp(() async {
      server = await _Server.start('/emby');
      service = EmbyService.instance;
      service.currentProfile = null;
      service.serverUrl = server.url;
      service.userId = 'u';
      service.accessToken = 't';
      service.isConnected = true;
      service.selectedLibraryIds = ['a', 'b'];
    });
    tearDown(() async {
      service.isConnected = false;
      service.selectedLibraryIds = [];
      await server.close();
    });

    test('an unreachable server keeps the library until a reload succeeds',
        () async {
      final provider = EmbyProvider();
      addTearDown(provider.dispose);
      await provider.loadMediaItems();
      await provider.loadMovieItems();
      expect(provider.mediaItems, hasLength(2));
      expect(provider.movieItems, hasLength(2));

      server.down = true;
      await provider.loadMediaItems();
      await provider.loadMovieItems();
      expect(provider.mediaItems, hasLength(2));
      expect(provider.movieItems, hasLength(2));
      expect(provider.hasError, isTrue);

      server.down = false;
      await provider.loadMediaItems();
      expect(provider.mediaItems, hasLength(2));
      expect(provider.hasError, isFalse);
    });

    test('one failing library still returns the others', () async {
      server.broken.add('b');
      final items = await service.getLatestMediaItems();
      expect(items.map((item) => item.id), ['series-a']);
      final movies = await service.getLatestMovies();
      expect(movies.map((item) => item.id), ['movie-a']);
    });
  });

  group('Jellyfin', () {
    late _Server server;
    late JellyfinService service;
    setUp(() async {
      server = await _Server.start('');
      service = JellyfinService.instance;
      service.currentProfile = null;
      service.serverUrl = server.url;
      service.userId = 'u';
      service.accessToken = 't';
      service.isConnected = true;
      service.selectedLibraryIds = ['a', 'b'];
    });
    tearDown(() async {
      service.isConnected = false;
      service.selectedLibraryIds = [];
      await server.close();
    });

    test('an unreachable server keeps the library until a reload succeeds',
        () async {
      final provider = JellyfinProvider();
      addTearDown(provider.dispose);
      await provider.loadMediaItems();
      await provider.loadMovieItems();
      expect(provider.mediaItems, hasLength(2));
      expect(provider.movieItems, hasLength(2));

      server.down = true;
      await provider.loadMediaItems();
      await provider.loadMovieItems();
      expect(provider.mediaItems, hasLength(2));
      expect(provider.movieItems, hasLength(2));
      expect(provider.hasError, isTrue);

      server.down = false;
      await provider.loadMediaItems();
      expect(provider.mediaItems, hasLength(2));
      expect(provider.hasError, isFalse);
    });

    test('one failing library still returns the others', () async {
      server.broken.add('b');
      final items = await service.getLatestMediaItems();
      expect(items.map((item) => item.id), ['series-a']);
      final movies = await service.getLatestMovies();
      expect(movies.map((item) => item.id), ['movie-a']);
    });
  });
}
