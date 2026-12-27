import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/services/webdav_proxy_service.dart';
import 'package:nipaplay/services/webdav_service.dart';
import 'package:nipaplay/utils/media_source_utils.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  final proxy = WebDAVProxyService.instance;
  late HttpClient client;
  late HttpServer origin;
  late Uri media;
  late List<HttpRequest> requests;
  late void Function(HttpRequest request) serve;
  const version = '"clip-v2"';
  const date = 'Tue, 19 Nov 2024 05:10:01 GMT';
  const filename = 'inline; filename="lesson.mp4"';

  setUp(() async {
    client = HttpClient();
    requests = [];
    origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    origin.listen((request) async {
      requests.add(request);
      serve(request);
      await request.response.close();
    });
    final connection = WebDAVConnection(
      id: 'fixture',
      name: 'mock source',
      url: 'http://127.0.0.1:${origin.port}/dav/',
      username: 'demo',
      password: 'placeholder',
    );
    SharedPreferences.setMockInitialValues({
      'webdav_connections': jsonEncode([connection.toJson()]),
      'webdav_proxy_port': 0,
    });
    media = Uri.parse((await MediaSourceUtils.resolveWebDavPathToUrlInitialized(
        'webdav://fixture/lesson.mp4'))!);
  });

  tearDown(() async {
    client.close(force: true);
    await proxy.stop();
    await origin.close(force: true);
  });

  Future<HttpClientResponse> open(
      {String method = 'GET', String? range, String? validator}) async {
    final req = await client.openUrl(method, media);
    if (range != null) req.headers.set(HttpHeaders.rangeHeader, range);
    if (validator != null) {
      req.headers.set(HttpHeaders.ifRangeHeader, validator);
    }
    return req.close();
  }

  test('a seek uses identity bytes, If-Range and the origin validators',
      () async {
    serve = (request) {
      request.response
        ..statusCode = 206
        ..headers.set(HttpHeaders.contentRangeHeader, 'bytes 20-22/500')
        ..headers.set(HttpHeaders.etagHeader, version)
        ..headers.set(HttpHeaders.lastModifiedHeader, date)
        ..headers.set('content-disposition', filename)
        ..add([20, 21, 22]);
    };
    final res = await open(range: 'bytes=20-22', validator: version);
    expect(await res.fold<List<int>>([], (a, b) => a..addAll(b)), [20, 21, 22]);
    expect(res.statusCode, 206);
    final headers = requests.single.headers;
    expect(headers.value(HttpHeaders.acceptEncodingHeader), 'identity');
    expect(headers.value(HttpHeaders.ifRangeHeader), version);
    expect(res.headers.value(HttpHeaders.etagHeader), version);
    expect(res.headers.value(HttpHeaders.lastModifiedHeader), date);
    expect(res.headers.value('content-disposition'), filename);
    expect(res.contentLength, 3);
  });

  for (final code in [405, 501]) {
    test('HEAD $code uses a one-byte GET and reports the complete file size',
        () async {
      serve = (request) {
        final response = request.response;
        if (request.method == 'HEAD') {
          response.statusCode = code;
        } else {
          response
            ..statusCode = 206
            ..headers.set(HttpHeaders.contentTypeHeader, 'video/mp4')
            ..headers
                .set(HttpHeaders.contentRangeHeader, 'bytes 0-0/5242880000')
            ..contentLength = 1
            ..add([1]);
        }
      };
      final res = await open(method: 'HEAD');
      await res.drain<void>();
      expect(res.statusCode, 200);
      expect(res.contentLength, 5242880000);
      expect(res.headers.value(HttpHeaders.contentTypeHeader), 'video/mp4');
      expect(res.headers.value(HttpHeaders.contentRangeHeader), isNull);
      expect(requests.map((r) => r.method), ['HEAD', 'GET']);
      expect(requests.last.headers.value(HttpHeaders.rangeHeader), 'bytes=0-0');
    });
  }

  test('an out-of-range seek reports the server file size', () async {
    serve = (req) {
      req.response
        ..statusCode = 416
        ..headers.set(HttpHeaders.contentRangeHeader, 'bytes */44')
        ..write('server-specific error');
    };
    final res = await open(range: 'bytes=80-');
    final body = await utf8.decoder.bind(res).join();
    expect(res.statusCode, 416);
    expect(res.headers.value(HttpHeaders.contentRangeHeader), 'bytes */44');
    expect(body, isNot(contains('server-specific')));
  });

  test('a failed HEAD for a missing file never starts a full download',
      () async {
    serve = (req) => req.response.statusCode = 404;
    final response = await open(method: 'HEAD');
    await response.drain<void>();
    expect(response.statusCode, 404);
    expect(requests.map((r) => r.method), ['HEAD']);
  });

  test('a server without byte support does not advertise random access',
      () async {
    serve = (req) {
      req.response
        ..contentLength = 3
        ..add([1, 2, 3]);
    };
    final response = await open(range: 'bytes=2-');
    await response.drain<void>();
    expect(response.statusCode, 200);
    expect(
        response.headers.value(HttpHeaders.acceptRangesHeader), isNot('bytes'));
  });
}
