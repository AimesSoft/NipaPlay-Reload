import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:nipaplay/player_abstraction/player_factory.dart';
import 'package:xml/xml.dart';
import 'package:nipaplay/src/rust/api/media_probe.dart' as rust_media;
import 'package:nipaplay/src/rust/rust_init.dart';
import 'package:nipaplay/utils/http_byte_range.dart';
import 'package:nipaplay/utils/http_user_agent.dart';

/// 获取远程媒体文件的基础信息，并计算前16MB内容的 MD5。
///
/// 弹弹play的识别接口要求提供精确的文件大小和前16MB数据的MD5值。
/// 对于 WebDAV/HTTP 资源，我们在这里统一处理多种服务器行为：
/// - 尝试 HEAD 拿 `Content-Length`
/// - 使用 Range=0-16MB-1 拉取首段；如服务器回 200，则主动截断
/// - 若仍无法确定大小，回退到 WebDAV PROPFIND Depth=0
/// - 自动携带 Basic 认证（来自 URL 的 userInfo）并绕过系统代理（对内网地址）
class RemoteMediaFetcher {
  /// 弹弹play要求的最大哈希长度：前16MB。
  static const int maxHashLength = 16 * 1024 * 1024;
  static const int _maxRequests = 64;

  /// 请求超时时间
  static const Duration defaultTimeout = Duration(seconds: 20);

  /// 获取远程媒体元信息并计算首段哈希；原生路径不把媒体字节传回 Dart。
  static Future<RemoteMediaHead> fetchHead(
    Uri originalUri, {
    String? userAgent,
    Duration timeout = defaultTimeout,
    bool retainFallbackBytes = true,
  }) async {
    if (timeout <= Duration.zero) throw ArgumentError.value(timeout, 'timeout');
    final configuredUserAgent = sanitizeHttpUserAgent(
      userAgent ?? PlayerFactory.getCustomPlayerUA(),
    );
    final effectiveUserAgent = configuredUserAgent.isEmpty
        ? defaultNipaPlayUserAgent
        : configuredUserAgent;
    if (!kIsWeb && effectiveUserAgent == defaultNipaPlayUserAgent) {
      try {
        await ensureRustInitialized();
        final result = await rust_media.probeRemoteMedia(
          originalUrl: originalUri.toString(),
          maxHashLength: maxHashLength,
          timeoutSeconds: (timeout.inMilliseconds / 1000).ceil(),
        );
        return RemoteMediaHead(
          fileName: result.fileName,
          fileSize: result.fileSize.toInt(),
          headBytes: Uint8List(0),
          bytesHashed: result.bytesHashed,
          hash: result.hash,
        );
      } catch (error) {
        // The native probe has already received and validated this response.
        // Retrying HTTP errors would download the same error page twice.
        if (error is String && error.startsWith('远程媒体响应无效')) {
          throw HttpException(error);
        }
        debugPrint('RemoteMediaFetcher: 原生探测失败，回退 Dart (${error.runtimeType})');
      }
    }
    return _fetchHeadWithDart(
      originalUri,
      userAgent: effectiveUserAgent,
      timeout: timeout,
      retainFallbackBytes: retainFallbackBytes,
    );
  }

  static Future<RemoteMediaHead> _fetchHeadWithDart(
    Uri originalUri, {
    required String userAgent,
    required Duration timeout,
    required bool retainFallbackBytes,
  }) async {
    final uri = originalUri.replace(userInfo: '').removeFragment();
    final authHeader = _buildBasicAuthHeader(originalUri);
    final headers = <String, String>{
      'User-Agent': userAgent,
      'Accept': '*/*',
      'Accept-Encoding': 'identity',
      if (authHeader != null) 'Authorization': authHeader,
    };

    // Keep sockets on the application isolate to respect its proxy and
    // certificate settings. Only the CPU-bound digest runs in a worker.
    final client = IOClient(_createHttpClientForUri(originalUri));
    try {
      String? fileName;
      int? headSize;
      try {
        final head = await client
            .send(http.Request('HEAD', uri)
              ..headers.addAll(headers)
              ..persistentConnection = false)
            .timeout(timeout);
        if (head.statusCode == HttpStatus.ok &&
            _isMediaResponse(head.headers)) {
          headSize = head.contentLength;
          fileName = _parseContentDispositionFileName(head.headers);
        }
        await head.stream.drain<void>().timeout(timeout);
      } on Exception catch (error) {
        // Many WebDAV and streaming servers only support GET.
        debugPrint('RemoteMediaFetcher: HEAD 不可用 (${error.runtimeType})');
      }

      final chunks = _MediaSample();
      int? size;
      var received = 0;
      String? etag, modified;
      final clock = Stopwatch()..start();
      Duration remaining() {
        final left = timeout - clock.elapsed;
        if (left <= Duration.zero) {
          throw TimeoutException('远程视频首段读取超时', timeout);
        }
        return left;
      }

      // Some servers cap each 206 response below the requested size. Continue
      // from the exact next byte, under one time budget and a request limit.
      for (var part = 0; part < _maxRequests; part++) {
        final end = math.min(size ?? maxHashLength, maxHashLength) - 1;
        final request = http.Request('GET', uri)
          ..headers.addAll(headers)
          ..headers['Range'] = 'bytes=$received-$end';
        final validator =
            etag != null && !etag.startsWith('W/') ? etag : modified;
        if (validator != null) request.headers['If-Range'] = validator;
        final response = await client.send(request).timeout(remaining());
        final status = response.statusCode;
        if (status != HttpStatus.partialContent &&
            (status != HttpStatus.ok || received > 0)) {
          throw HttpException('远程媒体请求失败 (HTTP $status)');
        }
        if (!_isMediaResponse(response.headers)) {
          throw const HttpException('远程服务器返回了非媒体内容或压缩数据');
        }

        final partial = status == HttpStatus.partialContent;
        final range = partial ? _readRange(response, received) : null;
        final tag = response.headers['etag'];
        final date = response.headers['last-modified'];
        if (received == 0) {
          etag = tag;
          modified = date;
          fileName =
              _parseContentDispositionFileName(response.headers) ?? fileName;
          // A 206 Content-Length describes the fragment, never the whole file.
          size = (partial ? range?.total : response.contentLength) ?? headSize;
        } else if ((tag != null && etag != null && tag != etag) ||
            (date != null && modified != null && date != modified) ||
            (range?.total != null && range!.total != size)) {
          throw const HttpException('远程文件在读取过程中已更改');
        }

        final limit =
            math.min(maxHashLength - received, range?.length ?? maxHashLength);
        // Stream.timeout alone resets after every chunk. Apply the remaining
        // deadline to the full read, then close the client in finally.
        final bodyBudget = remaining();
        final count = await _readFragment(response.stream, chunks, limit)
            .timeout(bodyBudget);
        if (count == 0 || (partial && count != limit)) {
          throw const HttpException('远程视频片段不完整');
        }
        received += count;
        if (size == null || size <= 0) {
          if (!partial && received < maxHashLength) {
            size = received;
          } else {
            final propertyBudget = remaining();
            size = await _fetchFileSizeViaPropfind(client, uri, headers)
                .timeout(propertyBudget);
          }
        }
        if (size == null || size <= 0) {
          throw const HttpException('无法确定远程视频的实际大小');
        }
        final expected = math.min(size, maxHashLength);
        if (received > expected || (range != null && range.end >= size)) {
          throw const HttpException('远程视频字节范围超出文件大小');
        }
        if (received == expected) {
          final sample = await chunks.digest(retainFallbackBytes);
          return RemoteMediaHead(
            fileName: fileName ?? _extractFileNameFromUri(originalUri),
            fileSize: size,
            headBytes: sample.bytes,
            bytesHashed: received,
            hash: sample.hash,
          );
        }
        if (!partial) break;
      }
      throw HttpException('远程视频首段不完整，已收到 $received 字节');
    } on http.ClientException {
      // ClientException includes the original URL, which can contain a token.
      throw const HttpException('远程媒体连接中断或响应不完整');
    } finally {
      client.close();
    }
  }

  static bool _isMediaResponse(Map<String, String> headers) {
    final encoding = headers['content-encoding']?.trim().toLowerCase();
    if (encoding != null && encoding.isNotEmpty && encoding != 'identity') {
      return false;
    }
    final type = headers['content-type']?.split(';').first.trim().toLowerCase();
    if (type == null) return true;
    return !const {
          'text/html',
          'text/xml',
          'application/xml',
          'application/json',
          'multipart/byteranges',
        }.contains(type) &&
        !type.endsWith('+json') &&
        !type.endsWith('+xml');
  }

  static Future<int> _readFragment(
    Stream<List<int>> stream,
    _MediaSample chunks,
    int limit,
  ) async {
    var count = 0;
    await for (final chunk in stream) {
      if (chunk.isEmpty) continue;
      final data = chunk is Uint8List ? chunk : Uint8List.fromList(chunk);
      final take = math.min(limit - count, data.length);
      chunks.add(
          take == data.length ? data : Uint8List.sublistView(data, 0, take));
      count += take;
      if (count == limit) break;
    }
    return count;
  }

  static HttpByteRange _readRange(http.StreamedResponse response, int offset) {
    final range = HttpByteRange.parse(response.headers['content-range'],
        contentLength: response.contentLength);
    if (range == null || range.start != offset) {
      throw const HttpException('远程视频字节范围无效');
    }
    return range;
  }

  static Future<int?> _fetchFileSizeViaPropfind(
    IOClient client,
    Uri uri,
    Map<String, String> baseHeaders,
  ) async {
    final headers = Map<String, String>.from(baseHeaders);
    headers['Depth'] = '0';
    headers['Content-Type'] = 'application/xml; charset="utf-8"';

    final request = http.Request('PROPFIND', uri)
      ..headers.addAll(headers)
      ..persistentConnection = false
      ..body = '''<?xml version="1.0" encoding="utf-8" ?>
<D:propfind xmlns:D="DAV:">
  <D:prop>
    <D:getcontentlength/>
  </D:prop>
</D:propfind>''';

    final response = await client.send(request);
    if (response.statusCode >= 200 && response.statusCode < 300) {
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in response.stream) {
        if (bytes.length + chunk.length > 1024 * 1024) return null;
        bytes.add(chunk);
      }
      return _extractFileSizeFromPropfindXml(
        utf8.decode(bytes.takeBytes(), allowMalformed: true),
      );
    }
    return null;
  }

  static int? _extractFileSizeFromPropfindXml(String xmlBody) {
    try {
      final document = XmlDocument.parse(xmlBody);
      for (final element in document.descendants
          .whereType<XmlElement>()
          .where((node) => node.name.local == 'getcontentlength')) {
        final text = element.innerText.trim();
        if (text.isNotEmpty) {
          final value = int.tryParse(text);
          if (value != null) {
            return value;
          }
        }
      }
    } catch (e) {
      debugPrint('RemoteMediaFetcher: 解析 PROPFIND XML 失败: ${e.runtimeType}');
    }
    return null;
  }

  static String _extractFileNameFromUri(Uri uri) {
    final queryPath = uri.queryParameters['path'] ??
        uri.queryParameters['filePath'] ??
        uri.queryParameters['file'];
    if (queryPath != null) {
      final trimmed = queryPath.trim();
      if (trimmed.isNotEmpty) {
        final lastSlash = trimmed.lastIndexOf('/');
        final lastBackslash = trimmed.lastIndexOf('\\');
        final cutIndex = math.max(lastSlash, lastBackslash);
        final candidate =
            cutIndex >= 0 ? trimmed.substring(cutIndex + 1) : trimmed;
        if (candidate.trim().isNotEmpty) {
          return candidate.trim();
        }
      }
    }

    if (uri.pathSegments.isNotEmpty) {
      for (var i = uri.pathSegments.length - 1; i >= 0; i--) {
        final segment = uri.pathSegments[i];
        if (segment.isNotEmpty) {
          return segment;
        }
      }
    }
    if (uri.path.isNotEmpty) {
      final lastSlash = uri.path.lastIndexOf('/');
      return lastSlash >= 0 ? uri.path.substring(lastSlash + 1) : uri.path;
    }
    return 'video';
  }

  static String? _parseContentDispositionFileName(Map<String, String> headers) {
    String? disposition;
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == 'content-disposition') {
        disposition = entry.value;
        break;
      }
    }

    if (disposition == null || disposition.trim().isEmpty) {
      return null;
    }

    final starMatch = RegExp(
      r'filename\*\s*=\s*([^;]+)',
      caseSensitive: false,
    ).firstMatch(disposition);
    if (starMatch != null) {
      final rawValue = starMatch.group(1)?.trim();
      if (rawValue != null && rawValue.isNotEmpty) {
        final cleaned = _stripQuotes(rawValue);
        final parts = cleaned.split("''");
        final encodedPart = parts.length == 2 ? parts[1] : cleaned;
        try {
          final decoded = Uri.decodeComponent(encodedPart);
          if (decoded.trim().isNotEmpty) {
            return decoded.trim();
          }
        } catch (_) {
          // ignore
        }
      }
    }

    final nameMatch = RegExp(
      r'filename\s*=\s*([^;]+)',
      caseSensitive: false,
    ).firstMatch(disposition);
    if (nameMatch != null) {
      final rawValue = nameMatch.group(1)?.trim();
      if (rawValue != null && rawValue.isNotEmpty) {
        final cleaned = _stripQuotes(rawValue);
        if (cleaned.trim().isNotEmpty) {
          return cleaned.trim();
        }
      }
    }

    return null;
  }

  static String _stripQuotes(String value) {
    var cleaned = value.trim();
    if (cleaned.length >= 2 &&
        ((cleaned.startsWith('"') && cleaned.endsWith('"')) ||
            (cleaned.startsWith("'") && cleaned.endsWith("'")))) {
      cleaned = cleaned.substring(1, cleaned.length - 1);
    }
    return cleaned;
  }

  static String? _buildBasicAuthHeader(Uri uri) {
    if (uri.userInfo.isEmpty) {
      return null;
    }

    final separatorIndex = uri.userInfo.indexOf(':');
    String username;
    String password;
    if (separatorIndex >= 0) {
      username = uri.userInfo.substring(0, separatorIndex);
      password = uri.userInfo.substring(separatorIndex + 1);
    } else {
      username = uri.userInfo;
      password = '';
    }

    username = Uri.decodeComponent(username);
    password = Uri.decodeComponent(password);

    final credentials = base64Encode(utf8.encode('$username:$password'));
    return 'Basic $credentials';
  }

  static HttpClient _createHttpClientForUri(Uri uri) {
    final httpClient = HttpClient();
    httpClient.userAgent = 'NipaPlay/1.0';
    httpClient.autoUncompress = false;
    if (_shouldBypassProxy(uri.host)) {
      httpClient.findProxy = (_) => 'DIRECT';
    }
    return httpClient;
  }

  static bool _shouldBypassProxy(String host) {
    if (host.isEmpty) {
      return false;
    }

    if (host == 'localhost' || host == '127.0.0.1') {
      return true;
    }

    final ip = InternetAddress.tryParse(host);
    if (ip != null) {
      if (ip.type == InternetAddressType.IPv4) {
        final bytes = ip.rawAddress;
        if (bytes.length == 4) {
          final first = bytes[0];
          final second = bytes[1];
          if (first == 10) return true;
          if (first == 127) return true;
          if (first == 192 && second == 168) return true;
          if (first == 172 && second >= 16 && second <= 31) return true;
        }
      } else if (ip.type == InternetAddressType.IPv6) {
        if (ip.isLoopback) {
          return true;
        }
        final firstByte = ip.rawAddress.isNotEmpty ? ip.rawAddress[0] : 0;
        if (firstByte & 0xfe == 0xfc) {
          return true; // fc00::/7 Unique Local Address
        }
      }
    } else {
      if (host.endsWith('.local')) {
        return true;
      }
    }

    return false;
  }
}

/// Transfer short batches as they arrive instead of copying an entire
/// 16 MiB sample at once on the UI thread.
final class _MediaSample {
  static const _blockSize = 512 * 1024;

  final _blocks = <TransferableTypedData>[];
  final _pending = <Uint8List>[];
  int _pendingBytes = 0;

  void add(Uint8List chunk) {
    _pending.add(chunk);
    _pendingBytes += chunk.length;
    if (_pendingBytes >= _blockSize) _flush();
  }

  void _flush() {
    if (_pendingBytes == 0) return;
    _blocks.add(TransferableTypedData.fromList(_pending));
    _pending.clear();
    _pendingBytes = 0;
  }

  Future<({Uint8List bytes, String hash})> digest(bool retain) {
    final small = _blocks.isEmpty && _pendingBytes <= 64 * 1024;
    _flush();
    if (small) return _digest(_blocks, retain);
    return _digestInWorker(_blocks, retain);
  }

  static Future<({Uint8List bytes, String hash})> _digestInWorker(
          List<TransferableTypedData> blocks, bool retain) =>
      Isolate.run(() => _digest(blocks, retain),
          debugName: 'remote-media-hash');

  static Future<({Uint8List bytes, String hash})> _digest(
      List<TransferableTypedData> blocks, bool retain) async {
    final bytes = retain ? BytesBuilder(copy: false) : null;
    var first = true;
    final stream = Stream.fromIterable(blocks).map((block) {
      final data = block.materialize().asUint8List();
      if (first) {
        _checkPrefix(data);
        first = false;
      }
      bytes?.add(data);
      return data;
    });
    final hash = await md5.bind(stream).single;
    return (bytes: bytes?.takeBytes() ?? Uint8List(0), hash: hash.toString());
  }

  static void _checkPrefix(Uint8List bytes) {
    final start = utf8
        .decode(
          Uint8List.sublistView(bytes, 0, math.min(512, bytes.length)),
          allowMalformed: true,
        )
        .trimLeft()
        .toLowerCase();
    if (start.startsWith('<!doctype html') ||
        start.startsWith('<html') ||
        start.startsWith('<?xml')) {
      throw const HttpException('远程服务器返回了网页或 XML 文档');
    }
  }
}

class RemoteMediaHead {
  final String fileName;
  final int fileSize;

  /// 只有 Dart 回退路径且 retainFallbackBytes 为 true 时保留原始首段。
  final Uint8List headBytes;
  final int bytesHashed;
  final String hash;

  const RemoteMediaHead({
    required this.fileName,
    required this.fileSize,
    required this.headBytes,
    required this.bytesHashed,
    required this.hash,
  });
}
