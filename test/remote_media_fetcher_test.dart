import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/utils/remote_media_fetcher.dart';

void main() {
  late HttpServer server;
  late Uri uri;
  late List<String> requests;
  late FutureOr<void> Function(HttpRequest) respond;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    uri = Uri.parse('http://127.0.0.1:${server.port}/episode.mkv?key=example');
    requests = [];
    server.listen((req) async {
      requests.add(req.method);
      await respond(req);
      await req.response.close();
    });
  });
  tearDown(() => server.close(force: true));

  Future<RemoteMediaHead> fetch() => RemoteMediaFetcher.fetchHead(
        uri,
        userAgent: 'TestMediaPlayer/1',
      );

  void serve({
    int? headSize,
    int status = 206,
    String? range = 'bytes 0-5/6',
    String? contentType,
    String? contentEncoding,
    String data = 'abcdef',
    int? webDavSize,
  }) {
    respond = (request) {
      final response = request.response;
      if (request.method == 'HEAD') {
        if (headSize == null) {
          response.statusCode = 405;
        } else {
          response.contentLength = headSize;
        }
      } else if (request.method == 'PROPFIND') {
        if (webDavSize == null) {
          response.statusCode = 405;
          return;
        }
        response.statusCode = 207;
        response.write('<D:multistatus xmlns:D="DAV:"><D:response><D:propstat>'
            '<D:prop><D:getcontentlength>$webDavSize</D:getcontentlength></D:prop>'
            '</D:propstat></D:response></D:multistatus>');
      } else {
        response.statusCode = status;
        if (range != null) response.headers.set('content-range', range);
        if (contentType != null) {
          response.headers.set('content-type', contentType);
        }
        if (contentEncoding != null) {
          response.headers.set('content-encoding', contentEncoding);
        }
        final bytes = utf8.encode(data);
        response.contentLength = bytes.length;
        response.add(bytes);
      }
    };
  }

  for (final code in [401, 403, 404, 416, 500, 503]) {
    test('HTTP $code cannot be hashed as video content', () async {
      serve(status: code, range: null);
      await expectLater(
          fetch(),
          throwsA(isA<HttpException>()
              .having((e) => e.message, 'status', contains('$code'))
              .having((e) => e.toString(), 'URL omitted',
                  isNot(contains('key=example')))));
      expect(requests, ['HEAD', 'GET']);
    });
  }

  for (final range in [
    'bytes 5-10/11',
    'bytes 0-7/6',
    'bytes 0-2/6',
    'bytes 0-5/5',
    'nonsense/6',
    'bytes 0-5/*',
    null,
  ]) {
    test('206 rejects invalid or unverifiable byte ranges ($range)', () async {
      serve(range: range);
      await expectLater(fetch(), throwsA(isA<HttpException>()));
    });
  }

  for (final type in [
    'text/html; charset=utf-8',
    'application/problem+json',
    'application/xml',
    'multipart/byteranges'
  ]) {
    test('a successful response containing $type is not media', () async {
      serve(status: 200, range: null, contentType: type);
      await expectLater(fetch(), throwsA(isA<HttpException>()));
    });
  }

  test('a login page disguised as a file never becomes a match', () async {
    serve(
        status: 200,
        range: null,
        data: '\uFEFF \n<!DocType HTML><title>Sign in</title>');
    await expectLater(fetch(), throwsA(isA<HttpException>()));
  });
  test('unexpected transfer compression cannot change the media digest',
      () async {
    serve(contentEncoding: 'gzip');
    await expectLater(fetch(), throwsA(isA<HttpException>()));
  });
  test('a valid range total takes precedence over a stale HEAD', () async {
    serve(headSize: 2);
    final result = await fetch();
    expect(result.fileSize, 6);
    expect(result.bytesHashed, 6);
    expect(result.hash, 'e80b5017098950fc58aad83c8c14978e');
    expect(requests, ['HEAD', 'GET']);
  });
  test('servers ignoring Range still provide valid 200 content', () async {
    serve(status: 200, range: null);
    final result = await fetch();
    expect(result.fileName, 'episode.mkv');
    expect(result.fileSize, 6);
    expect(result.hash, 'e80b5017098950fc58aad83c8c14978e');
  });
  test('WebDAV supplies a missing total, never the fragment length', () async {
    serve(range: 'bytes 0-5/*', webDavSize: 6);
    final result = await fetch();
    expect(requests, ['HEAD', 'GET', 'PROPFIND']);
    expect(result.fileSize, 6);
    expect(result.hash, 'e80b5017098950fc58aad83c8c14978e');
  });
  test('a partial response shorter than the requested sample is rejected',
      () async {
    serve(range: 'bytes 0-5/100');
    await expectLater(fetch(), throwsA(isA<HttpException>()));
  });
  test('the decoded last URL segment is a readable filename', () async {
    serve(status: 200, range: null);
    uri = uri.replace(pathSegments: ['目录', '影片 第1集.mkv']);
    final result = await fetch();
    expect(result.fileName, '影片 第1集.mkv');
  });

  test('the resource name can come from query metadata', () async {
    serve(status: 200, range: null);
    uri = uri.replace(queryParameters: {'filePath': r'D:\动画\第一集.mkv'});
    final result = await fetch();
    expect(result.fileName, '第一集.mkv');
  });

  test('a valid HEAD total can fill an unknown length in Content-Range',
      () async {
    serve(headSize: 6, range: 'BYTES 0-5/*');
    final result = await fetch();
    expect(result.fileSize, 6);
    expect(result.bytesHashed, 6);
    expect(requests, ['HEAD', 'GET']);
  });

  for (final retain in [false, true]) {
    test('Dart hashes multiple blocks in order (retainFallbackBytes=$retain)',
        () async {
      final data = Uint8List(1200001);
      for (var i = 0; i < data.length; i++) {
        data[i] = i % 251;
      }
      respond = (request) {
        final response = request.response..contentLength = data.length;
        if (request.method == 'HEAD') return;
        response
          ..statusCode = HttpStatus.partialContent
          ..headers.set(HttpHeaders.contentRangeHeader,
              'bytes 0-${data.length - 1}/${data.length}')
          ..add(Uint8List.sublistView(data, 0, 524287))
          ..add(Uint8List.sublistView(data, 524287, 1048578))
          ..add(Uint8List.sublistView(data, 1048578));
      };

      final sample = await RemoteMediaFetcher.fetchHead(uri,
          userAgent: 'CustomBytes/1', retainFallbackBytes: retain);
      expect(sample.bytesHashed, data.length);
      expect(sample.fileSize, data.length);
      final expectedHash = md5.convert(data).toString();
      expect(sample.hash, expectedHash);
      expect(sample.headBytes.length, retain ? data.length : 0);
      if (retain) {
        expect(md5.convert(sample.headBytes).toString(), expectedHash);
      }
    });
  }

  test('a large login page also fails validation in the hash worker', () async {
    serve(status: 200, range: null, data: "<html>${' ' * 100000}");
    await expectLater(
      RemoteMediaFetcher.fetchHead(uri, userAgent: 'CustomBytes/1'),
      throwsA(isA<HttpException>()),
    );
  });

  test('a stalled Dart response body times out after the headers arrive',
      () async {
    final release = Completer<void>();
    final started = Completer<void>();
    respond = (request) async {
      if (request.method == 'HEAD') {
        request.response.contentLength = 6;
        return;
      }
      request.response
        ..statusCode = HttpStatus.partialContent
        ..headers.set('content-range', 'bytes 0-5/6')
        ..add([0, 1]);
      await request.response.flush();
      started.complete();
      await release.future;
    };
    try {
      final response = RemoteMediaFetcher.fetchHead(uri,
          userAgent: 'SlowTest/1', timeout: const Duration(milliseconds: 500));
      await expectLater(response, throwsA(isA<TimeoutException>()));
      expect(started.isCompleted, isTrue);
    } finally {
      release.complete();
    }
  });
  for (final behavior in [
    'stable',
    'changed tag',
    'changed size',
    'overlap',
    'restart'
  ]) {
    test('a server caps each range to two bytes ($behavior)', () async {
      final ranges = <String?>[];
      final validators = <String?>[];
      respond = (request) {
        final response = request.response;
        if (request.method == 'HEAD') {
          response.contentLength = 6;
          return;
        }
        final n = ranges.length;
        ranges.add(request.headers.value(HttpHeaders.rangeHeader));
        validators.add(request.headers.value(HttpHeaders.ifRangeHeader));
        final start = n > 0 && behavior == 'overlap' ? 1 : n * 2;
        final size = n > 0 && behavior == 'changed size' ? 8 : 6;
        final tag = n > 0 && behavior == 'changed tag' ? '"new"' : '"first"';
        response.statusCode = n > 0 && behavior == 'restart' ? 200 : 206;
        response.headers
            .set('content-range', 'bytes $start-${start + 1}/$size');
        response.headers.set('etag', tag);
        response.contentLength = 2;
        response.add([97 + start, 98 + start]);
      };
      if (behavior == 'stable') {
        final result = await fetch();
        expect(result.hash, 'e80b5017098950fc58aad83c8c14978e');
        expect(result.fileSize, 6);
        expect(result.bytesHashed, 6);
        expect(ranges, ['bytes=0-16777215', 'bytes=2-5', 'bytes=4-5']);
        expect(validators, [null, '"first"', '"first"']);
      } else {
        await expectLater(fetch(), throwsA(isA<HttpException>()));
        expect(ranges, hasLength(2));
      }
    });
  }
  test('slow but continuous chunks still obey the whole sample budget',
      () async {
    final release = Completer<void>();
    Timer? timer;
    var sent = 0;
    respond = (request) async {
      if (request.method == 'HEAD') {
        request.response.contentLength = 49152;
        return;
      }
      final response = request.response
        ..bufferOutput = false
        ..statusCode = HttpStatus.partialContent
        ..headers.set('content-range', 'bytes 0-49151/49152');
      void send() {
        response.add(Uint8List(8192));
        if (++sent == 6) {
          timer?.cancel();
          release.complete();
        }
      }

      send();
      timer = Timer.periodic(const Duration(milliseconds: 180), (_) => send());
      await release.future;
    };
    try {
      await expectLater(
        RemoteMediaFetcher.fetchHead(uri,
            userAgent: 'SlowTest/1',
            timeout: const Duration(milliseconds: 650)),
        throwsA(isA<TimeoutException>()),
      );
      expect(sent, inInclusiveRange(2, 5));
    } finally {
      // A flush after client cancellation may never complete on some sockets.
      timer?.cancel();
      if (!release.isCompleted) release.complete();
    }
  });
}
