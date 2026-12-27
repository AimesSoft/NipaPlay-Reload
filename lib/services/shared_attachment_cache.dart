import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:nipaplay/constants/media_extensions.dart';
import 'package:nipaplay/utils/font_library.dart';
import 'package:nipaplay/utils/http_byte_range.dart';
import 'package:nipaplay/utils/storage_service.dart';
import 'package:path/path.dart' as p;

/// 音轨和字体共用流式下载逻辑，但分别计算缓存空间。
class SharedAttachmentCache {
  SharedAttachmentCache(
      {required this.fonts, this.maxBytes = 100 * 1024 * 1024});

  final bool fonts;
  final int maxBytes;
  final _pending = <String, Future<String>>{};

  Future<String> ensure({
    required Uri uri,
    required String shareId,
    required String? authorizationHeader,
    required String extension,
    int? size,
    String? lastModified,
    bool forceRefresh = false,
    void Function()? onCacheHit,
  }) async {
    if (kIsWeb) throw UnsupportedError('Web 平台不支持本地附件缓存');
    final ext = extension.isNotEmpty
        ? extension.toLowerCase()
        : (fonts ? '.ttf' : '.mka');
    if (!(fonts ? fontExtensions : audioExtensions).contains(ext)) {
      throw const FormatException('不支持的附件格式');
    }
    final root = await StorageService.getAppStorageDirectory();
    final dir =
        Directory(p.join(root.path, fonts ? 'subtitle_fonts' : 'remote_audio'));
    final request = uri.replace(userInfo: '', fragment: '');
    // 同一链接在不同用户下可能返回不同内容。路径和日志都不保存访问凭据。
    final key = jsonEncode([
      shareId,
      request.toString(),
      authorizationHeader ?? '',
      size,
      lastModified
    ]);
    final name = 'np-remote-${sha256.convert(utf8.encode(key))}$ext';
    final target = File(p.join(dir.path, name));
    final pending = _pending[target.path];
    if (pending != null) return pending;
    if (!forceRefresh) {
      final stat = await target.stat();
      // 查询磁盘期间，可能有另一个调用已开始下载或强制刷新。
      final downloading = _pending[target.path];
      if (downloading != null) return downloading;
      if (stat.type == FileSystemEntityType.file &&
          stat.size > 0 &&
          (size == null || size == stat.size)) {
        onCacheHit?.call();
        return target.path;
      }
    }
    final operation = _load(target, request, authorizationHeader, size);
    _pending[target.path] = operation;
    try {
      return await operation;
    } finally {
      _pending.remove(target.path);
    }
  }

  Future<String> _load(
      File target, Uri uri, String? authorization, int? size) async {
    final dir = target.parent;
    await dir.create(recursive: true);
    final stage = await dir.createTemp('.download-');
    try {
      final tmp = File(p.join(stage.path, 'content'));
      await downloadToFile(
        tmp,
        uri,
        authorization: authorization,
        expectedSize: size,
        timeout: Duration(minutes: fonts ? 2 : 5),
      );
      if (fonts && !await hasFontHeader(tmp)) {
        throw const FormatException('共享媒体返回了无效的字体');
      }
      // 保留上一次完整的缓存，直到新文件全部写入并通过检查。
      await tmp.rename(target.path);
    } finally {
      if (await stage.exists()) await stage.delete(recursive: true);
    }
    await _trim(dir);
    return target.path;
  }

  /// Stream into staging only. The caller publishes the file after validation.
  static Future<void> downloadToFile(
    File file,
    Uri uri, {
    String? authorization,
    int? expectedSize,
    required Duration timeout,
  }) async {
    final dio = Dio(BaseOptions(
      connectTimeout: const Duration(seconds: 15),
      receiveTimeout: timeout,
      sendTimeout: const Duration(seconds: 10),
      responseType: ResponseType.stream,
      headers: {
        HttpHeaders.userAgentHeader: 'NipaPlay',
        HttpHeaders.acceptHeader: '*/*',
        HttpHeaders.acceptEncodingHeader: 'identity',
        if (authorization != null && authorization.isNotEmpty)
          HttpHeaders.authorizationHeader: authorization,
      },
    ));
    try {
      final response = await dio.getUri<ResponseBody>(uri);
      final body = response.data;
      final status = response.statusCode;
      if ((status != 200 && status != 206) || body == null) {
        throw HttpException('共享媒体下载失败 (HTTP $status)');
      }
      final total = completeResponseLength(status, response.headers);
      if (expectedSize != null && total != null && total != expectedSize) {
        throw const HttpException('附件大小已发生变化，请刷新列表');
      }
      final sink = file.openWrite();
      try {
        await sink.addStream(body.stream);
      } finally {
        await sink.close();
      }
      final bytes = await file.length();
      if (bytes == 0 ||
          (total != null && total != bytes) ||
          (expectedSize != null && expectedSize != bytes)) {
        throw const HttpException('附件下载不完整');
      }
    } finally {
      dio.close(force: true);
    }
  }

  /// A nonempty 206 can represent just the beginning of an attachment.
  static int? completeResponseLength(int? status, Headers headers) {
    final encoding = headers.value(HttpHeaders.contentEncodingHeader);
    final length = encoding == null || encoding == 'identity'
        ? int.tryParse(headers.value(HttpHeaders.contentLengthHeader) ?? '')
        : null;
    final contentRange = headers.value(HttpHeaders.contentRangeHeader);
    int? total = length;
    if (status == 206 || contentRange != null) {
      final range = HttpByteRange.parse(contentRange, contentLength: length);
      if (range == null || range.start != 0 || range.total != range.length) {
        throw const HttpException('共享媒体仅返回部分附件');
      }
      total = range.total;
    }
    return total;
  }

  /// 字体库还保存手动导入的文件。仅统计当前下载器生成的名字，
  /// 不根据扩展名清理整个目录，也不删除正在返回或下载的文件。
  Future<void> _trim(Directory dir) async {
    try {
      var total = 0;
      final files = <(File, FileStat)>[];
      await for (final file in dir.list(followLinks: false)) {
        if (file is! File ||
            !isSharedAttachmentStem(p.basenameWithoutExtension(file.path)) ||
            !(fonts ? fontExtensions : audioExtensions)
                .contains(p.extension(file.path))) {
          continue;
        }
        final stat = await file.stat();
        if (stat.type != FileSystemEntityType.file) continue;
        total += stat.size;
        files.add((file, stat));
      }
      if (total <= maxBytes) return;
      files.sort((a, b) => a.$2.modified.compareTo(b.$2.modified));
      for (final (file, stat) in files) {
        if (total <= maxBytes * 8 ~/ 10) break;
        if (_pending.containsKey(file.path)) continue;
        try {
          await file.delete();
          total -= stat.size;
        } on FileSystemException {
          // 文件可能正在被内核使用。
        }
      }
    } on FileSystemException {
      // 清理失败不影响本次下载。
    }
  }
}
