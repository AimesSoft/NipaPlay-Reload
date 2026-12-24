import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:smb_connect/smb_connect.dart';

import 'package:nipaplay/constants/media_extensions.dart';
import 'package:nipaplay/services/shared_attachment_cache.dart';
import 'package:nipaplay/services/smb2_native_service.dart';
import 'package:nipaplay/services/smb_service.dart';
import 'package:nipaplay/services/webdav_service.dart';
import 'package:nipaplay/services/dandanplay_remote_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:nipaplay/utils/player_event_log.dart';
import 'package:nipaplay/utils/media_source_utils.dart';
import 'package:nipaplay/utils/webdav_http_auth.dart';
import 'package:nipaplay/utils/storage_service.dart';
import 'package:nipaplay/utils/subtitle_file_utils.dart';

sealed class RemoteSubtitleCandidate {
  const RemoteSubtitleCandidate();

  String get name;
  String get extension;
  String get sourceLabel;

  /// 服务端声明的文件大小（若已知），用于检测远程字幕是否已变化。
  int? get fileSize => null;

  Map<String, dynamic> menuEntry(String cachedPath) => {
        'path': cachedPath,
        'name': name,
        'type': p.extension(cachedPath).replaceFirst('.', '').toLowerCase(),
        'addTime': DateTime.now().millisecondsSinceEpoch,
        'isActive': false,
        'remoteSource': sourceLabel,
        if (this case WebDavRemoteSubtitleCandidate candidate) ...{
          'remoteType': 'webdav',
          'remoteConn': candidate.connection.name,
          'remotePath': candidate.remotePath,
        },
        if (this case SmbRemoteSubtitleCandidate candidate) ...{
          'remoteType': 'smb',
          'remoteConn': candidate.connection.name,
          'remotePath': candidate.smbPath,
        },
      };

}

class WebDavRemoteSubtitleCandidate extends RemoteSubtitleCandidate {
  final WebDAVConnection connection;
  final String remotePath;

  @override
  final String name;

  @override
  final String extension;

  const WebDavRemoteSubtitleCandidate({
    required this.connection,
    required this.remotePath,
    required this.name,
    required this.extension,
  });

  @override
  String get sourceLabel => 'WebDAV: ${connection.name}';
}

class SmbRemoteSubtitleCandidate extends RemoteSubtitleCandidate {
  final SMBConnection connection;
  final String smbPath;

  @override
  final String name;

  @override
  final String extension;

  const SmbRemoteSubtitleCandidate({
    required this.connection,
    required this.smbPath,
    required this.name,
    required this.extension,
  });

  @override
  String get sourceLabel => 'SMB: ${connection.name}';
}

class DandanplayRemoteSubtitleCandidate extends RemoteSubtitleCandidate {
  final String entryId;
  final String fileName;
  final String? sourceScope;

  @override
  final String name;

  @override
  final String extension;

  @override
  final int? fileSize;

  const DandanplayRemoteSubtitleCandidate({
    required this.entryId,
    required this.fileName,
    this.sourceScope,
    required this.name,
    required this.extension,
    this.fileSize,
  });

  @override
  String get sourceLabel => '弹弹play 远程媒体库';
}

class SharedRemoteSubtitleCandidate extends RemoteSubtitleCandidate {
  final String shareId;
  final String fileName;
  final Uri subtitleUri;
  final String? lastModified;
  final String? authorizationHeader;
  final bool isLikelyMatch;

  @override
  final String name;

  @override
  final String extension;

  @override
  final int? fileSize;

  const SharedRemoteSubtitleCandidate({
    required this.shareId,
    required this.fileName,
    required this.subtitleUri,
    this.lastModified,
    required this.authorizationHeader,
    required this.isLikelyMatch,
    required this.name,
    required this.extension,
    this.fileSize,
  });

  @override
  String get sourceLabel => '共享媒体库';
}

class RemoteAudioCandidate {
  final String shareId;
  final String fileName;
  final Uri audioUri;
  final String? authorizationHeader;
  final bool isLikelyMatch;
  final String name;
  final String extension;
  final int? fileSize;
  final String? lastModified;

  const RemoteAudioCandidate({
    required this.shareId,
    required this.fileName,
    required this.audioUri,
    required this.authorizationHeader,
    required this.isLikelyMatch,
    required this.name,
    required this.extension,
    this.fileSize,
    this.lastModified,
  });
}

class RemoteFontCandidate {
  final String shareId;
  final String fileName;
  final Uri fontUri;
  final String? authorizationHeader;
  final bool isLikelyMatch;
  final String name;
  final String extension;
  final int? fileSize;
  final String? lastModified;

  const RemoteFontCandidate({
    required this.shareId,
    required this.fileName,
    required this.fontUri,
    required this.authorizationHeader,
    required this.isLikelyMatch,
    required this.name,
    required this.extension,
    this.fileSize,
    this.lastModified,
  });
}

typedef _AttachmentItem = ({
  String name,
  String extension,
  int? size,
  String? modified,
  bool matches,
});

typedef _PendingSubtitle = ({
  Future<String> operation,
  Object version,
  bool force,
});

class RemoteSubtitleService {
  RemoteSubtitleService._();

  static final RemoteSubtitleService instance = RemoteSubtitleService._();

  /// A short dandanplay:// ID is only meaningful within one media server.
  /// Do not put stream credentials or account details in preference keys.
  String videoPreferenceKey(String videoPath) {
    if (!videoPath.contains('://')) return videoPath;
    final remote = DandanplayRemoteService.instance;
    if (remote.isDandanplayStreamUrl(videoPath)) {
      final identity = jsonEncode([remote.subtitleCacheScope, videoPath]);
      return 'dandanplay:${sha256.convert(utf8.encode(identity))}';
    }
    final uri = Uri.tryParse(videoPath);
    if (uri != null && uri.userInfo.isNotEmpty) {
      return 'remote:${sha256.convert(utf8.encode(videoPath))}';
    }
    return videoPath;
  }

  bool isPotentialRemoteVideoPath(String videoPath) {
    if (videoPath.isEmpty) return false;
    if (_parseManagedLibraryStreamUrl(videoPath) != null) return true;
    if (_parseSharedRemoteStreamUrl(videoPath) != null) return true;
    final resolvedPath = _resolveManagedStreamPath(videoPath);
    if (resolvedPath.isEmpty) return false;
    if (DandanplayRemoteService.instance.isDandanplayStreamUrl(resolvedPath)) {
      return true;
    }
    if (MediaSourceUtils.isSmbPath(resolvedPath)) return true;
    final uri = Uri.tryParse(resolvedPath);
    if (uri == null) return false;
    final scheme = uri.scheme.toLowerCase();
    if (scheme == 'smb') return true;
    if (scheme == 'webdav' ||
        scheme == 'dav' ||
        scheme == 'webdavs' ||
        scheme == 'davs') {
      return true;
    }
    return scheme == 'http' || scheme == 'https';
  }

  String resolveVideoPathForMatching(String videoPath) {
    return _resolveManagedStreamPath(videoPath);
  }

  Future<List<RemoteSubtitleCandidate>> listCandidatesForVideo(
      String videoPath) async {
    if (kIsWeb || videoPath.isEmpty) return const [];

    List<RemoteSubtitleCandidate> candidates;
    final managedStream = _parseManagedLibraryStreamUrl(videoPath);
    if (managedStream != null) {
      candidates = await _listManagedLibraryCandidates(managedStream);
    } else {
      final sharedStream = _parseSharedRemoteStreamUrl(videoPath);
      if (sharedStream != null) {
        candidates = await _listSharedRemoteCandidates(sharedStream);
      } else {
        candidates = await _listCandidatesForResolvedPath(videoPath);
      }
    }

    logPlayerEvent(
      'Subtitle',
      '远程字幕候选列表: ${candidates.length} 个',
    );
    return candidates;
  }

  Future<List<RemoteSubtitleCandidate>> _listCandidatesForResolvedPath(
      String videoPath) async {
    final resolvedPath = _resolveManagedStreamPath(videoPath);

    if (DandanplayRemoteService.instance.isDandanplayStreamUrl(resolvedPath)) {
      return _listDandanplayCandidates(resolvedPath);
    }

    if (MediaSourceUtils.isSmbPath(resolvedPath)) {
      final uri = Uri.tryParse(resolvedPath);
      if (uri != null && uri.scheme.toLowerCase() == 'smb') {
        return _listSmbCandidatesFromUri(uri);
      }
      return _listSmbCandidates(resolvedPath);
    }

    if (MediaSourceUtils.isNewWebDavPath(resolvedPath)) {
      return _listWebDavCandidates(resolvedPath);
    }

    final uri = Uri.tryParse(resolvedPath);
    if (uri != null) {
      final scheme = uri.scheme.toLowerCase();
      if (scheme == 'webdav' ||
          scheme == 'dav' ||
          scheme == 'webdavs' ||
          scheme == 'davs') {
        return _listWebDavCandidates(_normalizeWebDavUri(uri));
      }
      if (scheme == 'http' || scheme == 'https') {
        return _listWebDavCandidates(resolvedPath);
      }
    }

    return const [];
  }

  /// 清除全部远程字幕缓存（remote_subtitles 目录）。
  /// 多字幕组/字幕更新后缓存可能命中旧文件，调用后下次加载会重新下载。
  Future<void> clearSubtitleCache() async {
    if (kIsWeb) return;
    try {
      final baseDir = await StorageService.getAppStorageDirectory();
      final cacheDir = Directory(p.join(baseDir.path, 'remote_subtitles'));
      if (await cacheDir.exists()) {
        await cacheDir.delete(recursive: true);
      }
    } catch (e) {
      debugPrint('RemoteSubtitleService: 清除字幕缓存失败: $e');
    }
  }

  // A path can refer to different content under another connection or account.
  // The same scope is used when grouping VobSub companions and in-flight work.
  String _scope(RemoteSubtitleCandidate candidate) {
    final parts = switch (candidate) {
      WebDavRemoteSubtitleCandidate(:final connection) => [
          'webdav',
          connection.id,
          connection.url,
          connection.wanUrl,
          connection.username,
        ],
      SmbRemoteSubtitleCandidate(:final connection) => [
          'smb',
          connection.id,
          connection.credentialAuthority,
          connection.domain,
          connection.username,
        ],
      DandanplayRemoteSubtitleCandidate() => [
          'dandanplay',
          candidate.sourceScope ??
              DandanplayRemoteService.instance.subtitleCacheScope,
          candidate.entryId,
        ],
      SharedRemoteSubtitleCandidate() => [
          'shared',
          candidate.shareId,
          candidate.subtitleUri.origin,
          candidate.authorizationHeader ?? '',
        ],
    };
    return sha256.convert(utf8.encode(jsonEncode(parts))).toString();
  }

  String _sourceKey(RemoteSubtitleCandidate candidate) {
    final path = switch (candidate) {
      WebDavRemoteSubtitleCandidate() => candidate.remotePath,
      SmbRemoteSubtitleCandidate() => candidate.smbPath,
      DandanplayRemoteSubtitleCandidate() => candidate.fileName,
      SharedRemoteSubtitleCandidate() =>
        candidate.subtitleUri.replace(userInfo: '', fragment: '').toString(),
    };
    return '${_scope(candidate)}:$path';
  }

  String _sourceDirectory(RemoteSubtitleCandidate candidate) {
    final directory = switch (candidate) {
      WebDavRemoteSubtitleCandidate() => p.posix.dirname(candidate.remotePath),
      SmbRemoteSubtitleCandidate() => p.posix.dirname(candidate.smbPath),
      DandanplayRemoteSubtitleCandidate() => '',
      SharedRemoteSubtitleCandidate() => jsonEncode([
          p.posix.dirname(candidate.subtitleUri.path),
          candidate.subtitleUri.queryParameters['path'],
        ]),
    };
    return '${_scope(candidate)}:$directory';
  }

  RemoteSubtitleCandidate? _findPair(RemoteSubtitleCandidate candidate,
      List<RemoteSubtitleCandidate> candidates, String extension) {
    final name = p.setExtension(candidate.name, extension).toLowerCase();
    for (final other in candidates) {
      if (other.name.toLowerCase() == name &&
          _sourceDirectory(candidate) == _sourceDirectory(other)) return other;
    }
    return null;
  }

  final _pairDownloads = <String, _PendingSubtitle>{};
  final _subtitleDownloads = <String, _PendingSubtitle>{};

  String? _modified(RemoteSubtitleCandidate candidate) =>
      candidate is SharedRemoteSubtitleCandidate
          ? candidate.lastModified
          : null;

  (int?, String?) _version(RemoteSubtitleCandidate candidate) =>
      (candidate.fileSize, _modified(candidate));

  Future<String> _runDownload(
    Map<String, _PendingSubtitle> pending,
    String key,
    Object version,
    bool force,
    Future<String> Function() run,
  ) async {
    while (true) {
      final current = pending[key];
      if (current == null) break;
      if (version == current.version && (!force || current.force)) {
        return current.operation;
      }
      // Serialize publications to the same destination. A different revision
      // must recheck the file, even when the previous request failed.
      try {
        await current.operation;
      } catch (_) {}
    }
    final operation = run();
    pending[key] = (operation: operation, version: version, force: force);
    try {
      return await operation;
    } finally {
      if (identical(pending[key]?.operation, operation)) pending.remove(key);
    }
  }

  Future<String> ensureSubtitleCached(
    RemoteSubtitleCandidate candidate, {
    bool forceRefresh = false,
    List<RemoteSubtitleCandidate> allCandidates = const [],
  }) async {
    if (candidate is DandanplayRemoteSubtitleCandidate &&
        candidate.sourceScope != null &&
        candidate.sourceScope !=
            DandanplayRemoteService.instance.subtitleCacheScope) {
      throw StateError('远程媒体来源已变更');
    }
    final other = switch (candidate.extension.toLowerCase()) {
      '.idx' => _findPair(candidate, allCandidates, '.sub'),
      '.sub' => _findPair(candidate, allCandidates, '.idx'),
      _ => null,
    };
    return _runDownload(
      _subtitleDownloads,
      _sourceKey(candidate),
      (_version(candidate), other == null ? null : _version(other)),
      forceRefresh,
      () => _resolveSubtitleCache(candidate,
          forceRefresh: forceRefresh, allCandidates: allCandidates),
    );
  }

  Future<String> _resolveSubtitleCache(
    RemoteSubtitleCandidate candidate, {
    bool forceRefresh = false,
    List<RemoteSubtitleCandidate> allCandidates = const [],
  }) async {
    final extension = candidate.extension.toLowerCase();
    if (extension == '.idx') {
      final sub = _findPair(candidate, allCandidates, '.sub');
      if (sub == null) throw StateError('VobSub 索引缺少同名 .sub 文件');
      return _ensurePairCached(candidate, sub, forceRefresh: forceRefresh);
    }
    final path = await _ensureSingleSubtitleCached(candidate,
        forceRefresh: forceRefresh);
    if (extension != '.sub' || !isVobSubBinaryFile(path)) return path;
    final idx = _findPair(candidate, allCandidates, '.idx');
    if (idx == null) throw StateError('VobSub 位图字幕缺少同名 .idx 文件');
    return _ensurePairCached(idx, candidate,
        forceRefresh: forceRefresh, cachedSub: File(path));
  }

  Future<String> _ensurePairCached(
      RemoteSubtitleCandidate idx, RemoteSubtitleCandidate sub,
      {required bool forceRefresh, File? cachedSub}) async {
    // Both entry points (.sub and .idx) share the same publication transaction.
    return _runDownload(
      _pairDownloads,
      _sourceKey(idx),
      (_version(idx), _version(sub)),
      forceRefresh,
      () => _downloadPair(idx, sub,
          forceRefresh: forceRefresh, cachedSub: cachedSub),
    );
  }

  // Dart's setLastModified truncates fractions of a second on some volumes.
  // Keep the exact server revision separately and bind it to this local file.
  String _revisionStamp(String modified, FileStat stat) => jsonEncode(
        [modified, stat.size, stat.modified.millisecondsSinceEpoch],
      );

  Future<bool> _matches(RemoteSubtitleCandidate candidate, File file) async {
    final stat = await file.stat();
    final expected = candidate.fileSize;
    if (stat.type != FileSystemEntityType.file ||
        stat.size <= 0 ||
        (expected != null && expected > 0 && expected != stat.size)) {
      return false;
    }
    final modified = _modified(candidate);
    if (modified == null || modified.isEmpty) return true;
    try {
      final stamp = await File('${file.path}.revision').readAsString();
      return stamp == _revisionStamp(modified, stat);
    } on IOException {
      return false;
    } on FormatException {
      return false;
    }
  }

  Future<void> _rememberRevision(
      File file, RemoteSubtitleCandidate candidate) async {
    if (candidate is! SharedRemoteSubtitleCandidate) return;
    final modified = _modified(candidate);
    final stamp = File('${file.path}.revision');
    try {
      if (modified == null || modified.isEmpty) {
        if (await stamp.exists()) await stamp.delete();
      } else {
        await stamp.writeAsString(_revisionStamp(modified, await file.stat()));
      }
    } on FileSystemException {
      // An unavailable revision forces a future recheck, never a partial file.
    }
  }

  Future<String> _downloadPair(
      RemoteSubtitleCandidate idx, RemoteSubtitleCandidate sub,
      {required bool forceRefresh, File? cachedSub}) async {
    final storage = await StorageService.getAppStorageDirectory();
    final hash = sha256.convert(utf8.encode(_sourceKey(idx))).toString();
    final readable = _readableCacheFileName(idx.name, hash, '');
    final root =
        Directory(p.join(storage.path, 'remote_subtitles', '$readable-vobsub'));
    await root.create(recursive: true);
    final manifest = File(p.join(root.path, 'current'));
    Future<String> pairDigest(File index, File bitmap) async {
      final indexHash = await sha1.bind(index.openRead()).first;
      final bitmapHash = await sha1.bind(bitmap.openRead()).first;
      return sha1.convert(utf8.encode('$indexHash:$bitmapHash')).toString();
    }

    Future<String?> readCompletePair({bool checkSize = true}) async {
      if (!await manifest.exists()) return null;
      final generation = (await manifest.readAsString()).trim();
      if (!RegExp(r'^[0-9a-f]{40}$').hasMatch(generation)) return null;
      final index = File(p.join(root.path, generation, 'subtitle.idx'));
      final bitmap = File(p.setExtension(index.path, '.sub'));
      if (!await index.exists() || !await bitmap.exists()) return null;
      if (await index.length() == 0 || !isVobSubBinaryFile(bitmap.path))
        return null;
      if (checkSize &&
          (!await _matches(idx, index) || !await _matches(sub, bitmap))) {
        return null;
      }
      if (await pairDigest(index, bitmap) != generation) return null;
      await registerRemoteSubtitleDisplayName(index.path, idx.name);
      return index.path;
    }

    if (!forceRefresh) {
      final cached = await readCompletePair();
      if (cached != null) return cached;
    }
    final staging = await root.createTemp('download-');
    try {
      final index = File(p.join(staging.path, 'subtitle.idx'));
      final bitmap = File(p.join(staging.path, 'subtitle.sub'));
      await _downloadToFile(idx, index);
      if (cachedSub != null) {
        await cachedSub.copy(bitmap.path);
      } else {
        await _downloadToFile(sub, bitmap);
      }
      final indexSize = await index.length(),
          bitmapSize = await bitmap.length();
      if (indexSize == 0 ||
          !isVobSubBinaryFile(bitmap.path) ||
          (idx.fileSize != null && idx.fileSize != indexSize) ||
          (sub.fileSize != null && sub.fileSize != bitmapSize)) {
        throw StateError('VobSub 字幕对不完整或格式无效');
      }
      // Publish an immutable directory only after both downloads succeed.
      // Existing video mappings keep their complete old pair during refresh.
      final digest = await pairDigest(index, bitmap);
      final destination = Directory(p.join(root.path, digest));
      if (await destination.exists()) {
        final existingIndex = File(p.join(destination.path, 'subtitle.idx'));
        final existingSub = File(p.join(destination.path, 'subtitle.sub'));
        if (!await existingIndex.exists() ||
            !await existingSub.exists() ||
            await existingIndex.length() == 0 ||
            !isVobSubBinaryFile(existingSub.path) ||
            await pairDigest(existingIndex, existingSub) != digest) {
          await destination.delete(recursive: true);
        }
      }
      if (!await destination.exists()) await staging.rename(destination.path);
      await _rememberRevision(
          File(p.join(destination.path, 'subtitle.idx')), idx);
      await _rememberRevision(
          File(p.join(destination.path, 'subtitle.sub')), sub);
      final next = File('${manifest.path}.next');
      await next.writeAsString(digest, flush: true);
      await next.rename(manifest.path);
      final path = p.join(destination.path, 'subtitle.idx');
      await registerRemoteSubtitleDisplayName(path, idx.name);
      return path;
    } catch (_) {
      if (!forceRefresh) {
        final fallback = await readCompletePair(checkSize: false);
        if (fallback != null) return fallback;
      }
      rethrow;
    } finally {
      if (await staging.exists()) await staging.delete(recursive: true);
    }
  }

  Future<String> _ensureSingleSubtitleCached(RemoteSubtitleCandidate candidate,
      {bool forceRefresh = false}) async {
    if (kIsWeb) {
      throw UnsupportedError('Web 平台不支持缓存远程字幕');
    }

    final baseDir = await StorageService.getAppStorageDirectory();
    final cacheDir = Directory(p.join(baseDir.path, 'remote_subtitles'));
    if (!await cacheDir.exists()) {
      await cacheDir.create(recursive: true);
    }

    final extension = candidate.extension.isNotEmpty
        ? candidate.extension.toLowerCase()
        : '.srt';
    // 缓存键不包含 fileSize：dandanplay 等服务端对同一文件两次列表请求可能
    // 返回不同/缺失的 size，size 参与哈希会导致同一字幕每次落到不同缓存名，
    // 配合下载失败就表现为“挂载选中永远无效”。内容变化由下面的 size 比对处理。
    final hash = sha256.convert(utf8.encode(_sourceKey(candidate))).toString();
    // Source identity belongs in the path; equal filenames from different
    // directories must never overwrite a saved video's subtitle mapping.
    final target = File(p.join(
      cacheDir.path,
      _readableCacheFileName(candidate.name, hash, extension),
    ));

    if (!forceRefresh && await _matches(candidate, target)) {
      logPlayerEvent(
        'Subtitle',
        '远程字幕命中缓存: ${candidate.name}（${candidate.sourceLabel}）',
      );
      await registerRemoteSubtitleDisplayName(target.path, candidate.name);
      return target.path;
    }

    final stage = await cacheDir.createTemp('.download-');
    final tmp = File(p.join(stage.path, 'subtitle'));
    try {
      logPlayerEvent(
        'Subtitle',
        '开始下载远程字幕: ${candidate.name}（${candidate.sourceLabel}）',
      );
      await _downloadToFile(candidate, tmp);
      final bytes = await tmp.length();
      final declared = candidate.fileSize;
      if (bytes == 0 ||
          (declared != null && declared > 0 && bytes != declared)) {
        throw const HttpException('字幕文件不完整');
      }
      // 同一文件系统内直接替换；发布失败时已有映射仍指向完整文件。
      await tmp.rename(target.path);
      await _rememberRevision(target, candidate);
      await registerRemoteSubtitleDisplayName(target.path, candidate.name);
      logPlayerEvent(
        'Subtitle',
        '远程字幕下载完成: ${candidate.name} -> ${target.path}',
      );
      return target.path;
    } catch (e) {
      // 刷新失败但本地已有可用缓存（移除字幕后的重新挂载场景）：回退缓存，
      // 不要让一次网络/服务端错误把挂载彻底打断。
      if (!forceRefresh && await target.exists() && await target.length() > 0) {
        debugPrint(
          'RemoteSubtitleService: 刷新远程字幕失败($e)，回退使用本地缓存 ${target.path}',
        );
        logPlayerEvent(
          'Subtitle',
          '远程字幕下载失败（$e），回退使用本地缓存: ${candidate.name}',
          level: 'WARN',
        );
        return target.path;
      }
      logPlayerEvent(
        'Subtitle',
        '远程字幕缓存失败: ${candidate.name}（${candidate.sourceLabel}）: $e',
        level: 'ERROR',
      );
      rethrow;
    } finally {
      if (await stage.exists()) await stage.delete(recursive: true);
    }
  }

  static const String _displayNamePrefsKey = 'remote_subtitle_display_names_v1';

  /// 可读缓存文件名：原名清洗文件系统非法字符并截断，短哈希保证不同源
  /// 同名不冲突（完整哈希仍是缓存键）。iOS「文件」App 直接展示该物理名，
  /// 纯哈希名对用户毫无可读性（用户反馈）。
  String _readableCacheFileName(
      String originalName, String hash, String extension) {
    var base = p.setExtension(originalName, '').trim();
    base = base.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_').trim();
    if (base.isEmpty) base = 'subtitle';
    // Leave room for the source suffix on filesystems with a 255-byte limit.
    final stem = StringBuffer();
    var bytes = 0;
    for (final rune in base.runes.take(80)) {
      bytes += utf8.encode(String.fromCharCode(rune)).length;
      if (bytes > 192) break;
      stem.writeCharCode(rune);
    }
    base = stem.toString();
    final shortHash = hash.substring(0, 16);
    return '$base-$shortHash$extension';
  }

  /// 远程字幕缓存路径 → 原始文件名 的持久化注册表。
  /// 缓存文件名是哈希，跨进程/跨平台（iOS/Windows）读取列表时都要用
  /// 原名展示；下载完成即登记，任何端随时可查。
  Future<void> registerRemoteSubtitleDisplayName(
      String cachedPath, String originalName) async {
    try {
      if (cachedPath.isEmpty || originalName.isEmpty) return;
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_displayNamePrefsKey);
      final Map<String, dynamic> table = raw != null && raw.isNotEmpty
          ? (json.decode(raw) as Map).cast<String, dynamic>()
          : <String, dynamic>{};
      if (table[cachedPath] == originalName) return;
      table[cachedPath] = originalName;
      // 上限保护：注册表只增不减会无限膨胀，超量时丢弃最早写入的一半
      if (table.length > 200) {
        final keys = table.keys.toList();
        for (final key in keys.take(table.length - 100)) {
          table.remove(key);
        }
      }
      await prefs.setString(_displayNamePrefsKey, json.encode(table));
    } catch (e) {
      debugPrint('RemoteSubtitleService: 登记字幕显示名失败: $e');
    }
  }

  /// 查询远程字幕缓存路径的原始文件名；未登记（或条目仍是哈希名）返回 null。
  /// 异步版查询：读持久化注册表，未命中返回 null。
  Future<String?> lookupDisplayName(String cachedPath) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_displayNamePrefsKey);
      if (raw == null || raw.isEmpty) return null;
      final table = (json.decode(raw) as Map).cast<String, dynamic>();
      final name = table[cachedPath]?.toString();
      if (name == null || name.isEmpty) return null;
      return name;
    } catch (_) {
      return null;
    }
  }

  /// 列出远程视频的外挂音轨候选（MKA等）
  Future<List<RemoteAudioCandidate>> listExternalAudioForVideo(
      String videoPath) async {
    if (kIsWeb || videoPath.isEmpty) return const [];

    final sharedStream = _parseSharedRemoteStreamUrl(videoPath);
    if (sharedStream != null) {
      return _listSharedRemoteAudioCandidates(sharedStream);
    }

    return const [];
  }

  /// 列出远程视频的字体候选（TTF/OTF等）
  Future<List<RemoteFontCandidate>> listFontsForVideo(String videoPath) async {
    if (kIsWeb || videoPath.isEmpty) return const [];

    final sharedStream = _parseSharedRemoteStreamUrl(videoPath);
    if (sharedStream != null) {
      return _listSharedRemoteFontCandidates(sharedStream);
    }

    return const [];
  }

  final _audioCache = SharedAttachmentCache(fonts: false);
  final _fontCache = SharedAttachmentCache(fonts: true);

  Future<String> ensureAudioCached(RemoteAudioCandidate candidate,
          {bool forceRefresh = false}) =>
      _audioCache.ensure(
        uri: candidate.audioUri,
        shareId: candidate.shareId,
        authorizationHeader: candidate.authorizationHeader,
        extension: candidate.extension,
        size: candidate.fileSize,
        lastModified: candidate.lastModified,
        forceRefresh: forceRefresh,
      );

  Future<String> ensureFontCached(RemoteFontCandidate candidate,
          {bool forceRefresh = false, VoidCallback? onCacheHit}) =>
      _fontCache.ensure(
        uri: candidate.fontUri,
        shareId: candidate.shareId,
        authorizationHeader: candidate.authorizationHeader,
        extension: candidate.extension,
        size: candidate.fileSize,
        lastModified: candidate.lastModified,
        forceRefresh: forceRefresh,
        onCacheHit: onCacheHit,
      );

  /// ASS font families need not match filenames. Fetch all unique attachments
  /// without queuing an entire directory after the viewer has changed tracks.
  Future<({String directory, bool changed})?> cacheFontsForVideo(
    String videoPath, {
    required bool Function() isCurrent,
  }) async {
    final candidates = await listFontsForVideo(videoPath);
    if (candidates.isEmpty || !isCurrent()) return null;
    int next = 0;
    String? directory;
    bool changed = false;
    Future<void> worker() async {
      while (isCurrent() && next < candidates.length) {
        final candidate = candidates[next++];
        try {
          var hit = false;
          final path =
              await ensureFontCached(candidate, onCacheHit: () => hit = true);
          directory = p.dirname(path);
          if (!hit) changed = true;
        } catch (error) {
          if (kDebugMode) {
            debugPrint('RemoteSubtitleService: 字体不可用 (${error.runtimeType})');
          }
        }
      }
    }

    await Future.wait(
        [for (var i = 0; i < 3 && i < candidates.length; i++) worker()]);
    final path = directory;
    if (path == null || !isCurrent()) return null;
    return (directory: path, changed: changed);
  }

  Future<void> _downloadToFile(
      RemoteSubtitleCandidate candidate, File destination) async {
    if (candidate is WebDavRemoteSubtitleCandidate) {
      await _downloadWebDavSubtitle(candidate, destination);
      return;
    }
    if (candidate is SmbRemoteSubtitleCandidate) {
      await _downloadSmbSubtitle(candidate, destination);
      return;
    }
    if (candidate is DandanplayRemoteSubtitleCandidate) {
      await _downloadDandanplaySubtitle(candidate, destination);
      return;
    }
    if (candidate is SharedRemoteSubtitleCandidate) {
      await _downloadSharedRemoteSubtitle(candidate, destination);
      return;
    }
    throw UnsupportedError('不支持的远程字幕来源');
  }

  Future<List<RemoteSubtitleCandidate>> _listDandanplayCandidates(
      String videoUrl) async {
    final entryId =
        await DandanplayRemoteService.instance.resolveEntryIdForStreamUrl(
      videoUrl,
    );
    if (entryId == null || entryId.isEmpty) return const [];

    final remote = DandanplayRemoteService.instance;
    final scope = remote.subtitleCacheScope;
    final subtitles = await remote.getSubtitleList(entryId);
    if (scope != remote.subtitleCacheScope) return const [];

    final candidateNames =
        subtitles.map((item) => item.fileName.trim().toLowerCase()).toSet();

    final candidates = <RemoteSubtitleCandidate>[];
    for (final item in subtitles) {
      final name = item.fileName.trim();
      if (name.isEmpty) continue;
      final ext = p.extension(name).toLowerCase();
      if (!subtitleExtensions.contains(ext)) continue;
      if (!isVobSubPairCompleteInNames(name, candidateNames)) continue;
      candidates.add(
        DandanplayRemoteSubtitleCandidate(
          entryId: entryId,
          sourceScope: scope,
          fileName: name,
          name: name,
          extension: ext,
          fileSize: item.fileSize,
        ),
      );
    }

    candidates.sort((a, b) => a.name.compareTo(b.name));
    return candidates;
  }

  _ManagedLibraryStreamInfo? _parseManagedLibraryStreamUrl(String videoUrl) {
    final uri = Uri.tryParse(videoUrl);
    if (uri == null) return null;
    final lowerPath = uri.path.toLowerCase();
    if (!lowerPath.contains('/api/media/local/manage/stream')) {
      return null;
    }
    final videoPath = uri.queryParameters['path']?.trim();
    if (videoPath == null || videoPath.isEmpty) {
      return null;
    }
    return _ManagedLibraryStreamInfo(
      streamUri: uri,
      videoPath: videoPath,
    );
  }

  _SharedRemoteStreamInfo? _parseSharedRemoteStreamUrl(String videoUrl) {
    final uri = Uri.tryParse(videoUrl);
    if (uri == null) return null;

    final match =
        RegExp(r'^(.*?/api/media/local/share/episodes/([^/]+)/)stream$')
            .firstMatch(uri.path);
    if (match == null) return null;

    final pathPrefix = match.group(1);
    final shareId = match.group(2);
    if (pathPrefix == null ||
        pathPrefix.isEmpty ||
        shareId == null ||
        shareId.isEmpty) {
      return null;
    }

    return _SharedRemoteStreamInfo(
      streamUri: uri,
      shareId: shareId,
      subtitlesPath: '${pathPrefix}subtitles',
      subtitlePath: '${pathPrefix}subtitle',
      audioPath: '${pathPrefix}audio',
      audioFilePath: '${pathPrefix}audio_file',
      fontsPath: '${pathPrefix}fonts',
      fontPath: '${pathPrefix}font',
    );
  }

  final _pendingListings = <(Uri, String?), Future<List<_AttachmentItem>>>{};

  /// Share overlapping menu and auto-detection requests only. Reopening the
  /// menu must still observe additions and changed versions on the server.
  Future<List<_AttachmentItem>> _listAttachments(
      Uri uri, String? authorization) async {
    final key = (uri, authorization);
    final pending = _pendingListings[key];
    if (pending != null) return pending;
    final operation = _fetchAttachments(uri, authorization);
    _pendingListings[key] = operation;
    try {
      return await operation;
    } finally {
      _pendingListings.remove(key);
    }
  }

  Future<List<_AttachmentItem>> _fetchAttachments(
      Uri uri, String? authorization) async {
    final dio = Dio(BaseOptions(
      connectTimeout: const Duration(seconds: 10),
      receiveTimeout: const Duration(seconds: 15),
      sendTimeout: const Duration(seconds: 10),
      responseType: ResponseType.plain,
      headers: {
        HttpHeaders.acceptHeader: 'application/json',
        HttpHeaders.userAgentHeader: 'NipaPlay',
        if (authorization != null)
          HttpHeaders.authorizationHeader: authorization,
      },
    ));
    try {
      final response = await dio.getUri<String>(uri);
      final body = response.data;
      if (response.statusCode != 200 || body == null || body.isEmpty) {
        return const [];
      }
      final payload = jsonDecode(body);
      if (payload is! Map) return const [];
      final data = payload['data'];
      final rawItems = payload['items'] is List
          ? payload['items']
          : data is Map
              ? data['items']
              : null;
      if (rawItems is! List) return const [];
      final items = <_AttachmentItem>[];
      final seen = <String>{};
      for (final map in rawItems.whereType<Map>()) {
        final name = (map['name']?.toString() ?? '').trim();
        if (name.isEmpty || !seen.add(name)) continue;
        final rawSize = map['size'] ?? map['fileSize'] ?? map['bytes'];
        final size = int.tryParse(rawSize?.toString().trim() ?? '');
        items.add((
          name: name,
          extension: p.posix.extension(name).toLowerCase(),
          size: size != null && size > 0 ? size : null,
          modified: map['lastModified']?.toString(),
          matches: map['isLikelyMatch'] == true,
        ));
      }
      items.sort((a, b) => a.name.compareTo(b.name));
      return items;
    } catch (error) {
      if (kDebugMode) {
        debugPrint('RemoteSubtitleService: 无法读取共享附件列表 (${error.runtimeType})');
      }
      return const [];
    } finally {
      dio.close(force: true);
    }
  }

  Future<List<RemoteSubtitleCandidate>> _listManagedLibraryCandidates(
    _ManagedLibraryStreamInfo info,
  ) =>
      _listSubtitles(
        info.streamUri,
        shareId: 'manage',
        listing: '/api/media/local/manage/subtitles',
        file: '/api/media/local/manage/subtitle',
        parameters: {'path': info.videoPath},
      );

  Future<List<RemoteSubtitleCandidate>> _listSharedRemoteCandidates(
    _SharedRemoteStreamInfo info,
  ) =>
      _listSubtitles(
        info.streamUri,
        shareId: info.shareId,
        listing: info.subtitlesPath,
        file: info.subtitlePath,
      );

  Future<List<RemoteSubtitleCandidate>> _listSubtitles(
    Uri stream, {
    required String shareId,
    required String listing,
    required String file,
    Map<String, String> parameters = const {},
  }) async {
    final authorization = _buildBasicAuthHeader(stream);
    final uri = stream.replace(
        userInfo: '', path: listing, queryParameters: parameters, fragment: '');
    final items = await _listAttachments(uri, authorization);
    final names = items.map((e) => e.name.toLowerCase()).toSet();
    return [
      for (final item in items)
        if (subtitleExtensions.contains(item.extension) &&
            isVobSubPairCompleteInNames(item.name, names))
          SharedRemoteSubtitleCandidate(
            shareId: shareId,
            fileName: item.name,
            subtitleUri: uri.replace(
                path: file,
                queryParameters: {...parameters, 'name': item.name}),
            authorizationHeader: authorization,
            isLikelyMatch: item.matches,
            name: item.name,
            extension: item.extension,
            fileSize: item.size,
            lastModified: item.modified,
          ),
    ];
  }

  Future<List<RemoteAudioCandidate>> _listSharedRemoteAudioCandidates(
    _SharedRemoteStreamInfo info,
  ) async {
    final authorization = _buildBasicAuthHeader(info.streamUri);
    final uri = info.streamUri
        .replace(userInfo: '', path: info.audioPath, query: '', fragment: '');
    final items = await _listAttachments(uri, authorization);
    return [
      for (final item in items)
        if (audioExtensions.contains(item.extension))
          RemoteAudioCandidate(
            shareId: info.shareId,
            fileName: item.name,
            audioUri: uri.replace(
                path: info.audioFilePath, queryParameters: {'name': item.name}),
            authorizationHeader: authorization,
            isLikelyMatch: item.matches,
            name: item.name,
            extension: item.extension,
            fileSize: item.size,
            lastModified: item.modified,
          ),
    ];
  }

  Future<List<RemoteFontCandidate>> _listSharedRemoteFontCandidates(
    _SharedRemoteStreamInfo info,
  ) async {
    final authorization = _buildBasicAuthHeader(info.streamUri);
    final uri = info.streamUri
        .replace(userInfo: '', path: info.fontsPath, query: '', fragment: '');
    final items = await _listAttachments(uri, authorization);
    return [
      for (final item in items)
        if (fontExtensions.contains(item.extension))
          RemoteFontCandidate(
            shareId: info.shareId,
            fileName: item.name,
            fontUri: uri.replace(
                path: info.fontPath, queryParameters: {'name': item.name}),
            authorizationHeader: authorization,
            isLikelyMatch: item.matches,
            name: item.name,
            extension: item.extension,
            fileSize: item.size,
            lastModified: item.modified,
          ),
    ];
  }

  Future<List<RemoteSubtitleCandidate>> _listWebDavCandidates(
      String videoUrl) async {
    await WebDAVService.instance.initialize();

    WebDAVResolvedFile? resolved =
        WebDAVService.instance.resolveMediaPath(videoUrl);
    resolved ??= _tryResolveWebDavFromUrl(videoUrl);
    if (resolved == null) return const [];

    final directory = _posixDirname(resolved.relativePath);

    final entries = await WebDAVService.instance
        .listDirectoryAll(resolved.connection, directory);

    final webdavNames = entries
        .where((entry) => !entry.isDirectory)
        .map((entry) => entry.name.toLowerCase())
        .toSet();

    final candidates = <RemoteSubtitleCandidate>[];
    for (final entry in entries) {
      if (entry.isDirectory) continue;
      final ext = p.extension(entry.name).toLowerCase();
      if (!subtitleExtensions.contains(ext)) continue;
      if (!isVobSubPairCompleteInNames(entry.name, webdavNames)) continue;
      candidates.add(
        WebDavRemoteSubtitleCandidate(
          connection: resolved.connection,
          remotePath: entry.path,
          name: entry.name,
          extension: ext,
        ),
      );
    }

    candidates.sort((a, b) => a.name.compareTo(b.name));
    return candidates;
  }

  Future<List<RemoteSubtitleCandidate>> _listSmbCandidatesFromUri(
      Uri smbUri) async {
    await SMBService.instance.initialize();

    final stablePath = MediaSourceUtils.parseSmbPath(smbUri.toString());
    final connection = stablePath == null
        ? _resolveSmbConnectionFromUri(smbUri)
        : SMBService.instance
            .getConnectionByIdOrName(stablePath.connectionName);
    if (connection == null) return const [];

    final effectiveConnection = SMBService.instance.effectiveConnection(
      connection,
    );
    final smbPath =
        stablePath?.relativePath ?? _normalizeSmbPathFromUri(smbUri);
    if (smbPath.isEmpty || smbPath == '/') return const [];

    final directory = _posixDirname(smbPath);
    final entries =
        await SMBService.instance.listDirectoryAll(connection, directory);

    final smbNames = entries
        .where((entry) => !entry.isDirectory)
        .map((entry) => entry.name.toLowerCase())
        .toSet();

    final candidates = <RemoteSubtitleCandidate>[];
    for (final entry in entries) {
      if (entry.isDirectory) continue;
      final ext = p.extension(entry.name).toLowerCase();
      if (!subtitleExtensions.contains(ext)) continue;
      if (!isVobSubPairCompleteInNames(entry.name, smbNames)) continue;
      candidates.add(
        SmbRemoteSubtitleCandidate(
          connection: effectiveConnection,
          smbPath: entry.path,
          name: entry.name,
          extension: ext,
        ),
      );
    }

    candidates.sort((a, b) => a.name.compareTo(b.name));
    return candidates;
  }

  WebDAVResolvedFile? _tryResolveWebDavFromUrl(String videoUrl) {
    final uri = Uri.tryParse(videoUrl);
    if (uri == null) return null;
    if (uri.scheme != 'http' && uri.scheme != 'https') return null;

    final lowerPath = uri.path.toLowerCase();
    final hasDavHint = uri.userInfo.isNotEmpty ||
        lowerPath.contains('/webdav') ||
        lowerPath.contains('/dav');
    if (!hasDavHint) return null;

    WebDAVConnection? matched;
    for (final conn in WebDAVService.instance.connections) {
      // 内网与公网地址都参与匹配。
      for (final base in [conn.url, conn.wanUrl]) {
        if (base.trim().isEmpty) continue;
        final baseUri = Uri.tryParse(base.trim());
        if (baseUri == null || baseUri.scheme.isEmpty || baseUri.host.isEmpty) {
          continue;
        }
        if (baseUri.scheme != uri.scheme) continue;
        if (baseUri.host != uri.host) continue;
        if (_effectivePort(baseUri) != _effectivePort(uri)) continue;
        matched = conn;
        break;
      }
      if (matched != null) break;
    }

    String username = '';
    String password = '';
    if (uri.userInfo.isNotEmpty) {
      final parts = uri.userInfo.split(':');
      username = Uri.decodeComponent(parts.first);
      if (parts.length > 1) {
        password = Uri.decodeComponent(parts.sublist(1).join(':'));
      }
    }

    final rootUrl = uri
        .replace(userInfo: '', path: '/', query: '', fragment: '')
        .toString();
    final connection = matched != null
        ? matched.copyWith(url: rootUrl)
        : WebDAVConnection(
            name: 'auto',
            url: rootUrl,
            username: username,
            password: password,
            isConnected: true,
          );

    final relativePath = _normalizeWebDavPath(uri.path, isDirectory: false);
    return WebDAVResolvedFile(
      connection: connection,
      relativePath: relativePath,
    );
  }

  String _normalizeWebDavPath(String path, {required bool isDirectory}) {
    var normalized = path.trim();
    if (normalized.isEmpty) {
      normalized = '/';
    }
    if (!normalized.startsWith('/')) {
      normalized = '/$normalized';
    }
    normalized = normalized.replaceAll(RegExp(r'/+'), '/');
    if (normalized.length == 1) {
      return normalized;
    }
    if (isDirectory) {
      return normalized.endsWith('/') ? normalized : '$normalized/';
    }
    return normalized.endsWith('/')
        ? normalized.substring(0, normalized.length - 1)
        : normalized;
  }

  int _effectivePort(Uri uri) {
    if (uri.hasPort) return uri.port;
    if (uri.scheme == 'https') return 443;
    if (uri.scheme == 'http') return 80;
    return 0;
  }

  String? _buildBasicAuthHeader(Uri uri) {
    if (uri.userInfo.isEmpty) {
      return null;
    }
    final parts = uri.userInfo.split(':');
    final username = Uri.decodeComponent(parts.first);
    final password =
        parts.length > 1 ? Uri.decodeComponent(parts.sublist(1).join(':')) : '';
    if (username.trim().isEmpty && password.trim().isEmpty) {
      return null;
    }
    final credentials = '$username:$password';
    return 'Basic ${base64Encode(utf8.encode(credentials))}';
  }

  String _normalizeWebDavUri(Uri uri) {
    final scheme = uri.scheme.toLowerCase();
    if (scheme == 'webdavs' || scheme == 'davs') {
      return uri.replace(scheme: 'https').toString();
    }
    if (scheme == 'webdav' || scheme == 'dav') {
      final resolvedScheme = uri.hasPort && uri.port == 443 ? 'https' : 'http';
      return uri.replace(scheme: resolvedScheme).toString();
    }
    return uri.toString();
  }

  String _resolveManagedStreamPath(String videoPath) {
    final uri = Uri.tryParse(videoPath);
    if (uri == null) return videoPath;
    final lowerPath = uri.path.toLowerCase();
    if (lowerPath.contains('/api/media/local/manage/stream') ||
        lowerPath.contains('/api/media/local/share/stream') ||
        lowerPath.startsWith('/smb/stream')) {
      final pathParam = uri.queryParameters['path'];
      if (pathParam != null && pathParam.trim().isNotEmpty) {
        return pathParam.trim();
      }
    }
    return videoPath;
  }

  SMBConnection? _resolveSmbConnectionFromUri(Uri smbUri) {
    final host = smbUri.host.trim();
    if (host.isEmpty) return null;
    final port = smbUri.hasPort ? smbUri.port : 445;

    String username = '';
    String password = '';
    if (smbUri.userInfo.isNotEmpty) {
      final parts = smbUri.userInfo.split(':');
      username = Uri.decodeComponent(parts.first);
      if (parts.length > 1) {
        password = Uri.decodeComponent(parts.sublist(1).join(':'));
      }
    }

    SMBConnection? matched;
    for (final conn in SMBService.instance.connections) {
      final matchesLan =
          conn.host.trim().toLowerCase() == host.toLowerCase() &&
              conn.port == port;
      final matchesWan =
          conn.wanHost.trim().toLowerCase() == host.toLowerCase() &&
              conn.wanPort == port;
      if (!matchesLan && !matchesWan) continue;
      if (username.isNotEmpty && conn.username != username) continue;
      matched = conn;
      break;
    }

    if (matched != null) {
      if (username.isNotEmpty &&
          (matched.username != username || matched.password != password)) {
        return matched.copyWith(username: username, password: password);
      }
      return matched;
    }

    final displayHost = port == 445 ? host : '$host:$port';
    return SMBConnection(
      name: 'auto@$displayHost',
      host: host,
      port: port,
      username: username,
      password: password,
      domain: '',
      isConnected: true,
    );
  }

  String _normalizeSmbPathFromUri(Uri smbUri) {
    var path = smbUri.path.trim();
    if (path.isEmpty) return '/';
    if (!path.startsWith('/')) {
      path = '/$path';
    }
    return path.replaceAll(RegExp(r'/+'), '/');
  }

  Future<List<RemoteSubtitleCandidate>> _listSmbCandidates(
      String videoUrl) async {
    final parsed = _parseSmbProxyStreamUrl(videoUrl);
    if (parsed == null) return const [];

    await SMBService.instance.initialize();
    final connection = SMBService.instance.getConnection(parsed.connName);
    if (connection == null) return const [];

    final effectiveConnection = SMBService.instance.effectiveConnection(
      connection,
    );
    final directory = _posixDirname(parsed.smbPath);
    final entries =
        await SMBService.instance.listDirectoryAll(connection, directory);

    final smbNames = entries
        .where((entry) => !entry.isDirectory)
        .map((entry) => entry.name.toLowerCase())
        .toSet();

    final candidates = <RemoteSubtitleCandidate>[];
    for (final entry in entries) {
      if (entry.isDirectory) continue;
      final ext = p.extension(entry.name).toLowerCase();
      if (!subtitleExtensions.contains(ext)) continue;
      if (!isVobSubPairCompleteInNames(entry.name, smbNames)) continue;
      candidates.add(
        SmbRemoteSubtitleCandidate(
          connection: effectiveConnection,
          smbPath: entry.path,
          name: entry.name,
          extension: ext,
        ),
      );
    }

    candidates.sort((a, b) => a.name.compareTo(b.name));
    return candidates;
  }

  Future<void> _downloadWebDavSubtitle(
      WebDavRemoteSubtitleCandidate candidate, File destination) async {
    await candidate.connection.resolvePassword();
    final rawUrl = WebDAVService.instance
        .getFileUrl(candidate.connection, candidate.remotePath);

    final auth = WebDavChallengeAuth(
      username: candidate.connection.username,
      password: candidate.connection.password,
    );

    // 认证头不能放进 BaseOptions：Dio 会把默认头合并到每一跳，跨源重定向
    // 时就会把凭证带给目标主机。认证与重定向都由 webDavAuthenticatedGet 处理。
    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(milliseconds: 15000),
        receiveTimeout: const Duration(milliseconds: 45000),
        sendTimeout: const Duration(milliseconds: 15000),
      ),
    );

    try {
      final resp = await webDavAuthenticatedGet(
        dio,
        Uri.parse(rawUrl),
        auth,
        headers: const {
          HttpHeaders.userAgentHeader: 'NipaPlay',
          HttpHeaders.acceptHeader: '*/*',
          HttpHeaders.acceptEncodingHeader: 'identity',
        },
      );

      final status = resp.statusCode ?? 0;
      if (status != 200 && status != 206) {
        final message = status == 401 || status == 403
            ? 'WebDAV 服务器拒绝了提供的用户名或密码 (HTTP $status)'
            : 'WebDAV 下载失败 (HTTP $status)';
        throw HttpException(message);
      }
      final bytes = resp.data;
      final expected = SharedAttachmentCache.completeResponseLength(
        status, resp.headers,
      );
      if (bytes == null || bytes.isEmpty ||
          (expected != null && expected != bytes.length)) {
        throw const HttpException('WebDAV 字幕文件不完整');
      }
      await destination.writeAsBytes(bytes, flush: true);
    } finally {
      dio.close(force: true);
    }
  }

  Future<void> _downloadSmbSubtitle(
      SmbRemoteSubtitleCandidate candidate, File destination) async {
    if (Smb2NativeService.instance.isSupported) {
      final stat = await Smb2NativeService.instance.stat(
        candidate.connection,
        candidate.smbPath,
      );
      if (stat.isDirectory) {
        throw Exception('SMB 路径是目录，无法作为字幕加载');
      }
      final stream = Smb2NativeService.instance.openReadStream(
        candidate.connection,
        candidate.smbPath,
        start: 0,
        endExclusive: stat.size,
      );
      await _writeStreamToFile(stream, destination);
      return;
    }

    SmbConnect? client;
    try {
      await candidate.connection.resolvePassword();
      client = await SmbConnect.connectAuth(
        host: candidate.connection.host,
        username: candidate.connection.username,
        password: candidate.connection.password,
        domain: candidate.connection.domain,
        debugPrint: false,
      );

      final smbFile = await client.file(candidate.smbPath);
      if (!smbFile.isExists) {
        throw Exception('SMB 字幕文件不存在');
      }
      if (smbFile.isDirectory()) {
        throw Exception('SMB 路径是目录，无法作为字幕加载');
      }

      final totalLength = smbFile.size;
      final stream = await client.openRead(smbFile, 0, totalLength);
      await _writeStreamToFile(stream, destination);
    } finally {
      await client?.close();
    }
  }

  Future<void> _downloadDandanplaySubtitle(
      DandanplayRemoteSubtitleCandidate candidate, File destination) async {
    final remote = DandanplayRemoteService.instance;
    final scope = candidate.sourceScope ?? remote.subtitleCacheScope;
    if (scope != remote.subtitleCacheScope) throw StateError('远程媒体来源已变更');
    final data = await remote.downloadSubtitleFileBytes(
      candidate.entryId,
      candidate.fileName,
    );
    if (scope != remote.subtitleCacheScope) throw StateError('远程媒体来源已变更');
    if (data.isEmpty) {
      throw Exception('弹弹play 返回空字幕内容');
    }
    await destination.writeAsBytes(data, flush: true);
  }

  Future<void> _downloadSharedRemoteSubtitle(
          SharedRemoteSubtitleCandidate candidate, File destination) =>
      SharedAttachmentCache.downloadToFile(
        destination,
        candidate.subtitleUri.replace(userInfo: '', fragment: ''),
        authorization: candidate.authorizationHeader,
        timeout: const Duration(seconds: 45),
      );

  Future<void> _writeStreamToFile(
    Stream<List<int>> stream,
    File destination,
  ) async {
    final sink = destination.openWrite();
    try {
      await sink.addStream(stream);
    } finally {
      await sink.close();
    }
  }

  String _posixDirname(String filePath) {
    final normalized = filePath.trim().isEmpty ? '/' : filePath.trim();
    final dir = p.posix.dirname(normalized);
    if (dir == '.' || dir.isEmpty) return '/';
    return dir.endsWith('/') ? dir : '$dir/';
  }

  _SmbProxyStreamUrl? _parseSmbProxyStreamUrl(String filePath) {
    final uri = Uri.tryParse(filePath);
    if (uri == null) return null;
    if (uri.path != '/smb/stream') return null;

    final connName = uri.queryParameters['conn']?.trim();
    final smbPath = uri.queryParameters['path']?.trim();
    if (connName == null ||
        connName.isEmpty ||
        smbPath == null ||
        smbPath.isEmpty) {
      return null;
    }
    return _SmbProxyStreamUrl(connName: connName, smbPath: smbPath);
  }
}

class _SmbProxyStreamUrl {
  final String connName;
  final String smbPath;

  const _SmbProxyStreamUrl({
    required this.connName,
    required this.smbPath,
  });
}

class _ManagedLibraryStreamInfo {
  final Uri streamUri;
  final String videoPath;

  const _ManagedLibraryStreamInfo({
    required this.streamUri,
    required this.videoPath,
  });
}

class _SharedRemoteStreamInfo {
  final Uri streamUri;
  final String shareId;
  final String subtitlesPath;
  final String subtitlePath;
  final String audioPath;
  final String audioFilePath;
  final String fontsPath;
  final String fontPath;

  const _SharedRemoteStreamInfo({
    required this.streamUri,
    required this.shareId,
    required this.subtitlesPath,
    required this.subtitlePath,
    required this.audioPath,
    required this.audioFilePath,
    required this.fontsPath,
    required this.fontPath,
  });
}
