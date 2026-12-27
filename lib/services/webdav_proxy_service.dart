import 'dart:async';
import 'dart:io';

import 'package:nipaplay/services/remote_proxy_diagnostics.dart';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_router/shelf_router.dart';

import 'package:nipaplay/services/webdav_service.dart';
import 'package:nipaplay/utils/http_byte_range.dart';
import 'package:nipaplay/utils/webdav_http_auth.dart';

/// WebDAV 本地认证代理。
///
/// MDK/Media Kit 等播放内核只能拿到一个裸 HTTP URL，无法在 401 挑战时完成
/// Digest 协商（MDK 的 `avio.headers` 是静态头，写死后不会随挑战刷新）。
/// 与 SMBProxyService 同型：起一个仅监听回环地址的 shelf 服务，由本服务
/// 代表播放器与 WebDAV 服务器协商 Basic/Digest，并把 Range 请求原样透传为
/// 206 流式响应，保证播放器的 seek/探测行为不受影响。
class WebDAVProxyService {
  static const String _portKey = 'webdav_proxy_port';
  static const int _defaultPort = 33222;
  static const String _userAgent = 'WebDAVFS/3.0 (NipaPlay)';

  WebDAVProxyService._();

  static final WebDAVProxyService instance = WebDAVProxyService._();

  late final _diagnostics =
      RemoteProxyDiagnostics('WebDAV', onResume: _onResume);
  HttpServer? _server;
  int _port = 0;
  bool _isRunning = false;

  bool get isRunning => _isRunning;
  int get port => _port;

  Future<void>? _initializing;
  Future<void>? _stopping;

  @visibleForTesting
  Future<void> closeListenerForTesting() async {
    await _server!.close(force: true);
  }

  Future<void> initialize() async {
    if (kIsWeb) return;
    _diagnostics
        .log('initialize running=$_isRunning pending=${_initializing != null}');
    // A proxy that is stopping must not be handed out again: wait for the
    // stop, then start a fresh one. A stop that begins while this call waits
    // on a shared start or health probe is waited for as well.
    do {
      while (_stopping != null) {
        await _stopping;
      }
      await _ensureListener('initialize-reuse');
    } while (_stopping != null);
  }

  Future<void> _onResume() async {
    if (_stopping == null && _isRunning) {
      await _ensureListener('lifecycle-resumed');
    }
  }

  Future<void> _ensureListener(String reason) async {
    final pending = _initializing ??= _initialize(reason);
    try {
      await pending;
    } finally {
      if (identical(_initializing, pending)) _initializing = null;
    }
  }

  Future<void> _initialize(String reason) async {
    int? previousPort;
    if (_isRunning) {
      if (!await _diagnostics.probe(reason) || _stopping != null) return;
      previousPort = _port;
      _diagnostics.log('heal-start reason=$reason');
      await _closeListener();
    }

    final healthToken = RemoteProxyDiagnostics.newHealthToken();
    // shelf_router 会给每个 GET 路由自动加一个去 body 的 HEAD 路由（并把
    // Content-Length 改成 0），显式的 HEAD 处理必须先于 GET 注册才会生效。
    final router = Router()
      ..add('HEAD', '/webdav/stream', _handleStreamHead)
      ..add('GET', '/webdav/stream', _handleStream)
      ..get(
          '/webdav/health',
          (Request request) => Response.ok('ok', headers: {
                RemoteProxyDiagnostics.healthHeader: healthToken,
              }));

    final handler = _diagnostics.wrap(const Pipeline().addHandler(router.call));

    final prefs = await SharedPreferences.getInstance();
    final savedPort = prefs.getInt(_portKey);

    final portsToTry = <int>[];
    void addPort(int? value) {
      if (value == null) return;
      if (portsToTry.contains(value)) return;
      portsToTry.add(value);
    }

    addPort(previousPort);
    if (previousPort == null || savedPort != 0) addPort(savedPort);
    addPort(_defaultPort);
    addPort(0);

    Object? lastError;
    for (final candidatePort in portsToTry) {
      try {
        _diagnostics.log('bind-attempt candidatePort=$candidatePort');
        _server = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          candidatePort,
        );
        shelf_io.serveRequests(
            _diagnostics.observe(_server!, healthToken: healthToken), handler);
        _port = _server!.port;
        _isRunning = true;
        try {
          await prefs.setInt(_portKey, _port);
        } catch (error) {
          debugPrint('WebDAV proxy port preference could not be saved: $error');
        }
        if (previousPort != null) {
          _diagnostics.log('heal-complete previousPort=$previousPort');
        }
        return;
      } catch (e) {
        _diagnostics.log(
            'bind-failed candidatePort=$candidatePort ${RemoteProxyDiagnostics.errorSummary(e)}');
        lastError = e;
      }
    }

    throw StateError('WebDAVProxyService failed to start: $lastError');
  }

  Future<void> stop() async {
    final stopping = _stopping ??= _stopInternal();
    try {
      await stopping;
    } finally {
      if (identical(_stopping, stopping)) _stopping = null;
    }
  }

  Future<void> _stopInternal() async {
    _diagnostics.log('stop-request running=$_isRunning');
    // Nothing may treat the proxy as usable once a stop has begun.
    _isRunning = false;
    try {
      await _initializing;
    } catch (_) {}
    await _closeListener();
    _diagnostics.log('stop-complete');
  }

  Future<void> _closeListener() async {
    final server = _server;
    _server = null;
    _port = 0;
    _isRunning = false;
    _diagnostics.detach();
    await server?.close(force: true);
  }

  /// 解析稳定路径（webdav://conn/rel 或旧式直链）并生成代理流地址。
  ///
  /// 无法识别路径或找不到连接时返回 null，交由调用方决定回退方式。
  Future<String?> buildStreamUrlForMediaPath(String mediaPath) async {
    await WebDAVService.instance.initialize();
    final resolved = WebDAVService.instance.resolveMediaPath(mediaPath);
    if (resolved == null) return null;
    await resolved.connection.resolvePassword();
    await initialize();
    return buildStreamUrl(resolved.connection, resolved.relativePath);
  }

  /// 生成指定连接文件的回环代理 URL。
  String buildStreamUrl(WebDAVConnection connection, String relativePath) {
    if (!_isRunning || _stopping != null) {
      throw StateError(
          'WebDAV proxy must be initialized before building a stream URL');
    }
    final connReference = connection.id.trim().isNotEmpty
        ? connection.id
        : connection.name.trim();

    final resolvedPort = _port > 0 ? _port : _defaultPort;
    return Uri(
      scheme: 'http',
      host: InternetAddress.loopbackIPv4.address,
      port: resolvedPort,
      path: '/webdav/stream',
      queryParameters: {
        'conn': connReference,
        'path': relativePath,
      },
    ).toString();
  }

  Future<Response> _handleStream(Request request) {
    return _handleStreamInternal(request, headOnly: false);
  }

  Future<Response> _handleStreamHead(Request request) {
    return _handleStreamInternal(request, headOnly: true);
  }

  Future<Response> _handleStreamInternal(
    Request request, {
    required bool headOnly,
  }) async {
    final connReference = request.url.queryParameters['conn']?.trim();
    final rawPath = request.url.queryParameters['path']?.trim();
    if (connReference == null ||
        connReference.isEmpty ||
        rawPath == null ||
        rawPath.isEmpty) {
      return Response(HttpStatus.badRequest, body: 'Missing conn or path');
    }

    final connection =
        WebDAVService.instance.getConnectionByIdOrName(connReference);
    if (connection == null) {
      return Response(HttpStatus.notFound, body: 'WebDAV connection not found');
    }

    // Opening a playlist or sidecar can reload metadata between two byte
    // ranges. Resolve the current connection, including its origin check,
    // before constructing the upstream URL for each request.
    final Uri directUri;
    try {
      await connection.resolvePassword();
      final url = WebDAVService.instance.getFileUrl(connection, rawPath);
      directUri = Uri.parse(url).replace(userInfo: '');
    } on StateError {
      _diagnostics.log('connection-unavailable');
      return Response(HttpStatus.unauthorized,
          body: 'WebDAV connection unavailable');
    } catch (error) {
      _diagnostics.log('connection-error ${error.runtimeType}');
      return Response(HttpStatus.badGateway, body: 'WebDAV connection error');
    }
    final rangeHeader = request.headers['range'];
    var method = headOnly ? 'HEAD' : 'GET';
    var probingLength = false;

    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15)
      // 原样透传字节：自动解压会让透传的 Content-Length/Content-Range 与
      // 实际字节数不一致，Range 播放会错位。
      ..autoUncompress = false;
    // 只有成功交给流式响应时，client 才由 _bindClientToStream 在流结束时关闭；
    // 其余所有出口（认证失败、上游错误、超时、HEAD）都在 finally 里关闭。
    var handedToStream = false;
    try {
      var currentUri = directUri;
      var redirects = 0;
      const maxRedirects = 5;
      final auth = WebDavChallengeAuth(
        username: connection.username,
        password: connection.password,
      );
      HttpClientResponse upstream;

      while (true) {
        // 凭证只发往连接配置的源（scheme + host + port），跨源跳转后不再携带，
        // 也不做乐观 Basic，避免外泄。
        final sameOrigin = _isSameOrigin(currentUri, directUri);
        final authorization = sameOrigin
            ? auth.authorizationHeader(
                method, webDavDigestRequestTarget(currentUri))
            : null;

        final req = await client.openUrl(method, currentUri);
        // 重定向必须手动处理，自动跟随会把 Authorization 带到跳转目标。
        req.followRedirects = false;
        req.headers.set(HttpHeaders.userAgentHeader, _userAgent);
        req.headers.set(HttpHeaders.acceptHeader, '*/*');
        // Seek offsets refer to the original representation on disk.
        req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
        if (probingLength) {
          req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-0');
        } else if (rangeHeader != null) {
          req.headers.set(HttpHeaders.rangeHeader, rangeHeader);
          final validator = request.headers[HttpHeaders.ifRangeHeader];
          if (validator != null) {
            req.headers.set(HttpHeaders.ifRangeHeader, validator);
          }
        }
        if (authorization != null) {
          req.headers.set(HttpHeaders.authorizationHeader, authorization);
        }

        final resp = await req.close().timeout(const Duration(seconds: 30));

        if (resp.statusCode == HttpStatus.unauthorized) {
          await _drainAndAbort(resp, req);
          if (sameOrigin &&
              auth.tryHandleUnauthorized(
                resp.headers.value(HttpHeaders.wwwAuthenticateHeader),
              )) {
            continue; // 按新认证方案重发同一请求
          }
          return Response(
            HttpStatus.unauthorized,
            body: 'WebDAV server rejected credentials',
          );
        }

        if (resp.statusCode >= 300 &&
            resp.statusCode < 400 &&
            redirects < maxRedirects) {
          final location = resp.headers.value(HttpHeaders.locationHeader);
          if (location != null) {
            await _drainAndAbort(resp, req);
            currentUri = currentUri.resolve(location).replace(userInfo: '');
            redirects++;
            continue;
          }
        }

        // Some WebDAV gateways support GET but disable HEAD. A one-byte
        // probe can still supply the representation length to the player.
        if (method == 'HEAD' &&
            (resp.statusCode == HttpStatus.methodNotAllowed ||
                resp.statusCode == HttpStatus.notImplemented)) {
          await _drainAndAbort(resp, req);
          method = 'GET';
          probingLength = true;
          continue;
        }

        if (resp.statusCode >= HttpStatus.badRequest) {
          final status = resp.statusCode;
          final range = status == HttpStatus.requestedRangeNotSatisfiable
              ? resp.headers.value(HttpHeaders.contentRangeHeader)
              : null;
          await _drainAndAbort(resp, req);
          if (probingLength && range == 'bytes */0') {
            return Response.ok(null, headers: {'Content-Length': '0'});
          }
          return Response(status,
              headers: {if (range != null) 'Content-Range': range},
              body: 'WebDAV upstream error (HTTP $status)');
        }

        upstream = resp;
        break;
      }

      final partial = upstream.statusCode == HttpStatus.partialContent;
      final headers = upstream.headers;
      final contentRange = headers.value(HttpHeaders.contentRangeHeader);
      final range = partial
          ? HttpByteRange.parse(contentRange,
              contentLength: upstream.contentLength)
          : null;
      final advertised = headers.value(HttpHeaders.acceptRangesHeader);
      final passthroughHeaders = <String, String>{
        'Content-Type': headers.value(HttpHeaders.contentTypeHeader) ??
            'application/octet-stream',
        'Cache-Control': 'no-cache',
        if (advertised != null || partial)
          'Accept-Ranges': advertised ?? 'bytes',
        if (contentRange != null && !probingLength)
          'Content-Range': contentRange,
        for (final key in [
          HttpHeaders.contentEncodingHeader,
          HttpHeaders.etagHeader,
          HttpHeaders.lastModifiedHeader,
          'content-disposition',
        ])
          if (headers.value(key) case final value?) key: value,
      };

      final int? length;
      if (probingLength && partial) {
        if (range == null || range.start != 0) {
          await _drainAndAbort(upstream, null);
          return Response(HttpStatus.badGateway,
              body: 'Invalid WebDAV byte range');
        }
        length = range.total;
      } else {
        length = upstream.contentLength >= 0
            ? upstream.contentLength
            : range?.length;
      }
      if (length != null) passthroughHeaders['Content-Length'] = '$length';

      if (headOnly) {
        await _drainAndAbort(upstream, null);
        return Response(
            probingLength && partial ? HttpStatus.ok : upstream.statusCode,
            headers: passthroughHeaders);
      }

      final response = Response(
        upstream.statusCode,
        body: _bindClientToStream(upstream, client),
        headers: passthroughHeaders,
      );
      handedToStream = true;
      return response;
    } on TimeoutException {
      _diagnostics.log('upstream-timeout');
      return Response(
        HttpStatus.gatewayTimeout,
        body: 'WebDAV upstream timeout',
      );
    } catch (e) {
      _diagnostics
          .log('upstream-error ${RemoteProxyDiagnostics.errorSummary(e)}');
      return Response(HttpStatus.badGateway, body: 'WebDAV stream error');
    } finally {
      if (!handedToStream) {
        try {
          client.close(force: true);
        } catch (_) {}
      }
    }
  }

  static bool _isSameOrigin(Uri a, Uri b) =>
      a.scheme.toLowerCase() == b.scheme.toLowerCase() &&
      a.host.toLowerCase() == b.host.toLowerCase() &&
      a.port == b.port;

  /// 把上游响应流包装为在完成/出错时关闭 [client] 的流，
  /// 保证播放器 seek 断开连接后 HttpClient 资源被回收。
  Stream<List<int>> _bindClientToStream(
    Stream<List<int>> source,
    HttpClient client,
  ) async* {
    try {
      await for (final chunk in source) {
        yield chunk;
      }
    } finally {
      try {
        client.close(force: true);
      } catch (_) {}
    }
  }

  Future<void> _drainAndAbort(
    HttpClientResponse response,
    HttpClientRequest? request,
  ) async {
    try {
      await response.listen(null).cancel();
    } catch (_) {}
    try {
      request?.abort();
    } catch (_) {}
  }
}
