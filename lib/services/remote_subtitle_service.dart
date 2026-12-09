import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:smb_connect/smb_connect.dart';

import 'package:nipaplay/constants/media_extensions.dart';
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

  @override
  final String name;

  @override
  final String extension;

  @override
  final int? fileSize;

  const DandanplayRemoteSubtitleCandidate({
    required this.entryId,
    required this.fileName,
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

  const RemoteAudioCandidate({
    required this.shareId,
    required this.fileName,
    required this.audioUri,
    required this.authorizationHeader,
    required this.isLikelyMatch,
    required this.name,
    required this.extension,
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

  const RemoteFontCandidate({
    required this.shareId,
    required this.fileName,
    required this.fontUri,
    required this.authorizationHeader,
    required this.isLikelyMatch,
    required this.name,
    required this.extension,
  });
}

class RemoteSubtitleService {
  RemoteSubtitleService._();

  static final RemoteSubtitleService instance = RemoteSubtitleService._();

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
      '远程字幕候选列表: ${candidates.length} 个（${videoPath}）',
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

  String _sourceKey(RemoteSubtitleCandidate candidate) => switch (candidate) {
        WebDavRemoteSubtitleCandidate() =>
          'webdav:${candidate.connection.id}:${candidate.remotePath}',
        SmbRemoteSubtitleCandidate() =>
          'smb:${candidate.connection.id}:${candidate.smbPath}',
        DandanplayRemoteSubtitleCandidate() =>
          'dandanplay:${candidate.entryId}:${candidate.fileName}',
        SharedRemoteSubtitleCandidate() =>
          'shared:${candidate.subtitleUri.replace(userInfo: '', fragment: '')}',
      };

  String _sourceDirectory(RemoteSubtitleCandidate candidate) =>
      switch (candidate) {
        WebDavRemoteSubtitleCandidate() =>
          'webdav:${candidate.connection.id}:${p.dirname(candidate.remotePath)}',
        SmbRemoteSubtitleCandidate() =>
          'smb:${candidate.connection.id}:${p.dirname(candidate.smbPath)}',
        DandanplayRemoteSubtitleCandidate() =>
          'dandanplay:${candidate.entryId}',
        SharedRemoteSubtitleCandidate() =>
          'shared:${candidate.shareId}:${candidate.subtitleUri.origin}:${p.dirname(candidate.subtitleUri.path)}',
      };

  RemoteSubtitleCandidate? _findPair(RemoteSubtitleCandidate candidate,
      List<RemoteSubtitleCandidate> candidates, String extension) {
    final name = p.setExtension(candidate.name, extension).toLowerCase();
    for (final other in candidates) {
      if (other.name.toLowerCase() == name &&
          _sourceDirectory(candidate) == _sourceDirectory(other)) return other;
    }
    return null;
  }

  final Map<String, Future<String>> _pairDownloads = {};

  final Map<String, Future<String>> _subtitleDownloads = {};

  Future<String> ensureSubtitleCached(
    RemoteSubtitleCandidate candidate, {
    bool forceRefresh = false,
    List<RemoteSubtitleCandidate> allCandidates = const [],
  }) async {
    final key = _sourceKey(candidate);
    final pending = _subtitleDownloads[key];
    if (pending != null) {
      if (!forceRefresh) return pending;
      try {
        await pending;
      } catch (_) {}
      return ensureSubtitleCached(candidate,
          forceRefresh: true, allCandidates: allCandidates);
    }
    final operation = _resolveSubtitleCache(candidate,
        forceRefresh: forceRefresh, allCandidates: allCandidates);
    _subtitleDownloads[key] = operation;
    try {
      return await operation;
    } finally {
      if (identical(_subtitleDownloads[key], operation))
        _subtitleDownloads.remove(key);
    }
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
    final key = _sourceKey(idx);
    // Both entry points (.sub and .idx) share the same publication transaction.
    final pending = _pairDownloads[key];
    if (pending != null) {
      if (!forceRefresh) return pending;
      try {
        await pending;
      } catch (_) {}
      return _ensurePairCached(idx, sub,
          forceRefresh: true, cachedSub: cachedSub);
    }
    final operation = _downloadPair(idx, sub,
        forceRefresh: forceRefresh, cachedSub: cachedSub);
    _pairDownloads[key] = operation;
    try {
      return await operation;
    } finally {
      if (identical(_pairDownloads[key], operation)) _pairDownloads.remove(key);
    }
  }

  Future<String> _downloadPair(
      RemoteSubtitleCandidate idx, RemoteSubtitleCandidate sub,
      {required bool forceRefresh, File? cachedSub}) async {
    final storage = await StorageService.getAppStorageDirectory();
    final hash = sha1.convert(utf8.encode(_sourceKey(idx))).toString();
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
      final indexSize = await index.length(),
          bitmapSize = await bitmap.length();
      if (indexSize == 0 || bitmapSize == 0 || !isVobSubBinaryFile(bitmap.path))
        return null;
      if (checkSize &&
          (idx.fileSize != null && idx.fileSize != indexSize ||
              sub.fileSize != null && sub.fileSize != bitmapSize)) return null;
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
    final cacheKey = switch (candidate) {
      WebDavRemoteSubtitleCandidate() =>
        'webdav:${candidate.connection.id}:${candidate.remotePath}',
      SmbRemoteSubtitleCandidate() =>
        'smb:${candidate.connection.id}:${candidate.smbPath}',
      DandanplayRemoteSubtitleCandidate() =>
        'dandanplay:${candidate.entryId}:${candidate.fileName}',
      SharedRemoteSubtitleCandidate() =>
        'shared:${candidate.subtitleUri.replace(userInfo: '', fragment: '').toString()}',
    };

    final hash = sha1.convert(utf8.encode(cacheKey)).toString();
    // Source identity belongs in the path; equal filenames from different
    // directories must never overwrite a saved video's subtitle mapping.
    final target = File(p.join(
      cacheDir.path,
      _readableCacheFileName(candidate.name, hash, extension),
    ));

    if (!forceRefresh && await target.exists()) {
      final size = await target.length();
      if (size > 0) {
        // 服务端声明了大小且与缓存不一致 -> 远程字幕可能已变化，尝试刷新
        final declared = candidate.fileSize;
        if (declared == null || declared == size) {
          logPlayerEvent(
            'Subtitle',
            '远程字幕命中缓存: ${candidate.name}（${candidate.sourceLabel}）',
          );
          await registerRemoteSubtitleDisplayName(target.path, candidate.name);
          return target.path;
        }
        debugPrint(
          'RemoteSubtitleService: 远程字幕大小变化($size -> $declared)，尝试刷新缓存',
        );
      }
    }

    final tmp = File('${target.path}.downloading');
    if (await tmp.exists()) {
      await tmp.delete();
    }

    try {
      logPlayerEvent(
        'Subtitle',
        '开始下载远程字幕: ${candidate.name}（${candidate.sourceLabel}）',
      );
      await _downloadToFile(candidate, tmp);
      // 先下载成功再替换旧缓存；下载失败时旧缓存保持可用（下方回退）。
      if (await target.exists()) {
        await target.delete();
      }
      await tmp.rename(target.path);
      await registerRemoteSubtitleDisplayName(target.path, candidate.name);
      logPlayerEvent(
        'Subtitle',
        '远程字幕下载完成: ${candidate.name} -> ${target.path}',
      );
      return target.path;
    } catch (e) {
      if (await tmp.exists()) {
        await tmp.delete();
      }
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
    if (base.length > 80) base = base.substring(0, 80);
    final shortHash = hash.length >= 8 ? hash.substring(0, 8) : hash;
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

  /// 缓存目录最大总大小（100 MB），超过时自动清理最旧的文件
  static const int _maxCacheSizeBytes = 100 * 1024 * 1024;

  /// 清理缓存目录：当总大小超过 [_maxCacheSizeBytes] 时，按最后修改时间删除最旧的文件
  Future<void> _cleanupCacheIfNeeded(Directory cacheDir) async {
    try {
      if (!await cacheDir.exists()) return;
      final files = <File>[];
      int totalSize = 0;
      await for (final entity in cacheDir.list()) {
        if (entity is File) {
          try {
            totalSize += await entity.length();
            files.add(entity);
          } catch (_) {}
        }
      }
      if (totalSize <= _maxCacheSizeBytes) return;

      // 按最后修改时间排序（异步获取时间），最旧的在前
      final sorted = await _sortFilesByModifiedTime(files);

      // 删除最旧的文件直到总大小低于阈值
      for (final file in sorted) {
        if (totalSize <= _maxCacheSizeBytes * 80 ~/ 100) break; // 清理到 80%
        try {
          final size = await file.length();
          await file.delete();
          totalSize -= size;
        } catch (_) {}
      }
    } catch (_) {
      // 清理失败不影响主流程
    }
  }

  /// 按最后修改时间排序文件列表（最旧在前）
  Future<List<File>> _sortFilesByModifiedTime(List<File> files) async {
    final withTime = <MapEntry<File, DateTime>>[];
    for (final f in files) {
      try {
        withTime.add(MapEntry(f, await f.lastModified()));
      } catch (_) {
        withTime.add(MapEntry(f, DateTime.fromMillisecondsSinceEpoch(0)));
      }
    }
    withTime.sort((a, b) => a.value.compareTo(b.value));
    return withTime.map((e) => e.key).toList();
  }

  /// 下载远程外挂音轨到本地缓存，返回缓存文件路径
  Future<String> ensureAudioCached(RemoteAudioCandidate candidate,
      {bool forceRefresh = false}) async {
    if (kIsWeb) {
      throw UnsupportedError('Web 平台不支持缓存远程音轨');
    }

    final baseDir = await StorageService.getAppStorageDirectory();
    final cacheDir = Directory(p.join(baseDir.path, 'remote_audio'));
    if (!await cacheDir.exists()) {
      await cacheDir.create(recursive: true);
    }

    // 异步清理缓存（不阻塞当前下载）
    _cleanupCacheIfNeeded(cacheDir);

    final extension =
        candidate.extension.isNotEmpty ? candidate.extension : '.mka';
    final cacheKey =
        'shared:${candidate.audioUri.replace(userInfo: '', fragment: '').toString()}';
    final hash = sha1.convert(utf8.encode(cacheKey)).toString();
    final target = File(p.join(cacheDir.path, '$hash$extension'));

    if (!forceRefresh && await target.exists()) {
      final size = await target.length();
      if (size > 0) {
        return target.path;
      }
    }

    final tmp = File('${target.path}.downloading');
    if (await tmp.exists()) {
      await tmp.delete();
    }

    try {
      await _downloadSharedRemoteAudio(candidate, tmp);
      if (await target.exists()) {
        await target.delete();
      }
      await tmp.rename(target.path);
      return target.path;
    } catch (e) {
      if (await tmp.exists()) {
        await tmp.delete();
      }
      rethrow;
    }
  }

  /// 下载远程字体到本地 subtitle_fonts 缓存目录，返回缓存文件路径
  Future<String> ensureFontCached(RemoteFontCandidate candidate,
      {bool forceRefresh = false}) async {
    if (kIsWeb) {
      throw UnsupportedError('Web 平台不支持缓存远程字体');
    }

    final baseDir = await StorageService.getAppStorageDirectory();
    final cacheDir = Directory(p.join(baseDir.path, 'subtitle_fonts'));
    if (kDebugMode)
      debugPrint(
          '[FONT_DEBUG] ensureFontCached: baseDir=${baseDir.path}, subtitle_fonts=${cacheDir.path}, exists=${await cacheDir.exists()}');
    if (!await cacheDir.exists()) {
      await cacheDir.create(recursive: true);
      if (kDebugMode)
        debugPrint('[FONT_DEBUG] ensureFontCached: 创建了 subtitle_fonts 目录');
    }

    // 异步清理缓存（不阻塞当前下载）
    _cleanupCacheIfNeeded(cacheDir);

    final extension =
        candidate.extension.isNotEmpty ? candidate.extension : '.ttf';
    final cacheKey =
        'shared:${candidate.fontUri.replace(userInfo: '', fragment: '').toString()}';
    final hash = sha1.convert(utf8.encode(cacheKey)).toString();
    final target = File(p.join(cacheDir.path, '$hash$extension'));
    if (kDebugMode)
      debugPrint(
          '[FONT_DEBUG] ensureFontCached: candidate=${candidate.name}, hash=$hash, target=${target.path}');

    if (!forceRefresh && await target.exists()) {
      final size = await target.length();
      if (size > 0) {
        if (kDebugMode)
          debugPrint('[FONT_DEBUG] ensureFontCached: 字体已缓存, size=$size, 跳过下载');
        return target.path;
      }
    }

    final tmp = File('${target.path}.downloading');
    if (await tmp.exists()) {
      await tmp.delete();
    }

    try {
      await _downloadSharedRemoteFont(candidate, tmp);
      if (await target.exists()) {
        await target.delete();
      }
      await tmp.rename(target.path);
      if (kDebugMode)
        debugPrint(
            '[FONT_DEBUG] ensureFontCached: 下载完成, 最终路径=${target.path}, size=${await target.length()}');
      return target.path;
    } catch (e) {
      if (kDebugMode) debugPrint('[FONT_DEBUG] ensureFontCached: 下载失败: $e');
      if (await tmp.exists()) {
        await tmp.delete();
      }
      rethrow;
    }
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

    final subtitles =
        await DandanplayRemoteService.instance.getSubtitleList(entryId);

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

  Future<List<RemoteSubtitleCandidate>> _listManagedLibraryCandidates(
    _ManagedLibraryStreamInfo info,
  ) async {
    final authHeader = _buildBasicAuthHeader(info.streamUri);
    final requestUri = info.streamUri.replace(
      userInfo: '',
      path: '/api/media/local/manage/subtitles',
      queryParameters: {'path': info.videoPath},
      fragment: '',
    );

    final headers = <String, String>{
      'accept': 'application/json',
      'user-agent': 'NipaPlay',
    };
    if (authHeader != null) {
      headers['authorization'] = authHeader;
    }

    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(milliseconds: 10000),
        receiveTimeout: const Duration(milliseconds: 15000),
        sendTimeout: const Duration(milliseconds: 10000),
        followRedirects: true,
        responseType: ResponseType.plain,
        headers: headers,
      ),
    );

    Response<String> response;
    try {
      response = await dio.get<String>(requestUri.toString());
    } catch (_) {
      return const [];
    }

    final status = response.statusCode ?? 0;
    if (status != 200) {
      return const [];
    }

    final body = response.data;
    if (body == null || body.trim().isEmpty) {
      return const [];
    }

    Map<String, dynamic> payload;
    try {
      final decoded = json.decode(body);
      payload = decoded is Map<String, dynamic>
          ? decoded
          : (decoded is Map ? decoded.cast<String, dynamic>() : const {});
    } catch (_) {
      return const [];
    }
    if (payload.isEmpty) {
      return const [];
    }

    dynamic rawItems = payload['items'];
    if (rawItems is! List) {
      final data = payload['data'];
      if (data is Map<String, dynamic>) {
        rawItems = data['items'];
      } else if (data is Map) {
        rawItems = data['items'];
      }
    }
    if (rawItems is! List) {
      return const [];
    }

    final candidates = <RemoteSubtitleCandidate>[];
    final managedNames = rawItems
        .whereType<Map>()
        .map((item) => (item['name']?.toString() ?? '').trim().toLowerCase())
        .toSet();
    for (final item in rawItems) {
      if (item is! Map) continue;
      final map = item.cast<String, dynamic>();
      final name = (map['name']?.toString() ?? '').trim();
      if (name.isEmpty) continue;
      final ext = p.extension(name).toLowerCase();
      if (!subtitleExtensions.contains(ext)) continue;
      if (!isVobSubPairCompleteInNames(name, managedNames)) continue;

      final subtitleUri = info.streamUri.replace(
        path: '/api/media/local/manage/subtitle',
        queryParameters: {
          'path': info.videoPath,
          'name': name,
        },
        fragment: '',
      );

      candidates.add(
        SharedRemoteSubtitleCandidate(
          shareId: 'manage',
          fileName: name,
          subtitleUri: subtitleUri,
          authorizationHeader: authHeader,
          isLikelyMatch: map['isLikelyMatch'] == true,
          name: name,
          extension: ext,
          fileSize: _parseItemFileSize(map),
        ),
      );
    }

    candidates.sort((a, b) => a.name.compareTo(b.name));
    return candidates;
  }

  /// 从字幕 item map 中解析服务端声明的文件大小（jellyfin 等可能返回 size/bytes）。
  int? _parseItemFileSize(Map<String, dynamic> map) {
    final raw = map['size'] ?? map['fileSize'] ?? map['bytes'];
    if (raw is int) return raw;
    if (raw is String) return int.tryParse(raw.trim());
    return null;
  }

  Future<List<RemoteSubtitleCandidate>> _listSharedRemoteCandidates(
    _SharedRemoteStreamInfo info,
  ) async {
    final authHeader = _buildBasicAuthHeader(info.streamUri);
    final requestUri = info.streamUri.replace(
      userInfo: '',
      path: info.subtitlesPath,
      query: '',
      queryParameters: null,
      fragment: '',
    );

    final headers = <String, String>{
      'accept': 'application/json',
      'user-agent': 'NipaPlay',
    };
    if (authHeader != null) {
      headers['authorization'] = authHeader;
    }

    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(milliseconds: 10000),
        receiveTimeout: const Duration(milliseconds: 15000),
        sendTimeout: const Duration(milliseconds: 10000),
        followRedirects: true,
        responseType: ResponseType.plain,
        headers: headers,
      ),
    );

    Response<String> response;
    try {
      response = await dio.get<String>(requestUri.toString());
    } catch (_) {
      return const [];
    }

    final status = response.statusCode ?? 0;
    if (status != 200) {
      return const [];
    }

    final body = response.data;
    if (body == null || body.trim().isEmpty) {
      return const [];
    }

    Map<String, dynamic> payload;
    try {
      final decoded = json.decode(body);
      payload = decoded is Map<String, dynamic>
          ? decoded
          : (decoded is Map ? decoded.cast<String, dynamic>() : const {});
    } catch (_) {
      return const [];
    }
    if (payload.isEmpty) {
      return const [];
    }

    final rawItems = payload['items'];
    if (rawItems is! List) {
      return const [];
    }

    final candidates = <RemoteSubtitleCandidate>[];
    final sharedNames = rawItems
        .whereType<Map>()
        .map((item) => (item['name']?.toString() ?? '').trim().toLowerCase())
        .toSet();
    for (final item in rawItems) {
      if (item is! Map) continue;
      final map = item.cast<String, dynamic>();
      final name = (map['name']?.toString() ?? '').trim();
      if (name.isEmpty) continue;
      final ext = p.extension(name).toLowerCase();
      if (!subtitleExtensions.contains(ext)) continue;
      if (!isVobSubPairCompleteInNames(name, sharedNames)) continue;

      final subtitleUri = info.streamUri.replace(
        path: info.subtitlePath,
        queryParameters: {'name': name},
        fragment: '',
      );

      candidates.add(
        SharedRemoteSubtitleCandidate(
          shareId: info.shareId,
          fileName: name,
          subtitleUri: subtitleUri,
          authorizationHeader: authHeader,
          isLikelyMatch: map['isLikelyMatch'] == true,
          name: name,
          extension: ext,
          fileSize: _parseItemFileSize(map),
        ),
      );
    }

    candidates.sort((a, b) => a.name.compareTo(b.name));
    return candidates;
  }

  Future<List<RemoteAudioCandidate>> _listSharedRemoteAudioCandidates(
    _SharedRemoteStreamInfo info,
  ) async {
    final authHeader = _buildBasicAuthHeader(info.streamUri);
    final requestUri = info.streamUri.replace(
      userInfo: '',
      path: info.audioPath,
      query: '',
      queryParameters: null,
      fragment: '',
    );

    if (kDebugMode)
      debugPrint(
          '[MKA_DEBUG] _listSharedRemoteAudioCandidates: requestUri=$requestUri, audioPath=${info.audioPath}, audioFilePath=${info.audioFilePath}');

    final headers = <String, String>{
      'accept': 'application/json',
      'user-agent': 'NipaPlay',
    };
    if (authHeader != null) {
      headers['authorization'] = authHeader;
    }

    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(milliseconds: 10000),
        receiveTimeout: const Duration(milliseconds: 15000),
        sendTimeout: const Duration(milliseconds: 10000),
        followRedirects: true,
        responseType: ResponseType.plain,
        headers: headers,
      ),
    );

    Response<String> response;
    try {
      response = await dio.get<String>(requestUri.toString());
    } catch (e) {
      if (kDebugMode)
        debugPrint(
            '[MKA_DEBUG] _listSharedRemoteAudioCandidates: HTTP请求失败: $e');
      return const [];
    }

    final status = response.statusCode ?? 0;
    if (kDebugMode)
      debugPrint(
          '[MKA_DEBUG] _listSharedRemoteAudioCandidates: HTTP status=$status, body length=${response.data?.length ?? 0}');
    if (status != 200) {
      return const [];
    }

    final body = response.data;
    if (body == null || body.trim().isEmpty) {
      return const [];
    }

    Map<String, dynamic> payload;
    try {
      final decoded = json.decode(body);
      payload = decoded is Map<String, dynamic>
          ? decoded
          : (decoded is Map ? decoded.cast<String, dynamic>() : const {});
    } catch (e) {
      if (kDebugMode)
        debugPrint(
            '[MKA_DEBUG] _listSharedRemoteAudioCandidates: JSON解析失败: $e');
      return const [];
    }
    if (payload.isEmpty) {
      return const [];
    }

    final rawItems = payload['items'];
    if (rawItems is! List) {
      if (kDebugMode)
        debugPrint(
            '[MKA_DEBUG] _listSharedRemoteAudioCandidates: payload中无items, keys=${payload.keys.toList()}');
      return const [];
    }

    if (kDebugMode)
      debugPrint(
          '[MKA_DEBUG] _listSharedRemoteAudioCandidates: rawItems count=${rawItems.length}');

    final candidates = <RemoteAudioCandidate>[];
    for (final item in rawItems) {
      if (item is! Map) continue;
      final map = item.cast<String, dynamic>();
      final name = (map['name']?.toString() ?? '').trim();
      if (name.isEmpty) continue;
      final ext = p.extension(name).toLowerCase();
      if (!audioExtensions.contains(ext)) continue;

      final audioUri = info.streamUri.replace(
        path: info.audioFilePath,
        queryParameters: {'name': name},
        fragment: '',
      );

      candidates.add(
        RemoteAudioCandidate(
          shareId: info.shareId,
          fileName: name,
          audioUri: audioUri,
          authorizationHeader: authHeader,
          isLikelyMatch: map['isLikelyMatch'] == true,
          name: name,
          extension: ext,
        ),
      );
    }

    candidates.sort((a, b) => a.name.compareTo(b.name));
    return candidates;
  }

  Future<List<RemoteFontCandidate>> _listSharedRemoteFontCandidates(
    _SharedRemoteStreamInfo info,
  ) async {
    final authHeader = _buildBasicAuthHeader(info.streamUri);
    final requestUri = info.streamUri.replace(
      userInfo: '',
      path: info.fontsPath,
      query: '',
      queryParameters: null,
      fragment: '',
    );

    if (kDebugMode)
      debugPrint(
          '[FONT_DEBUG] _listSharedRemoteFontCandidates: requestUri=$requestUri, shareId=${info.shareId}, fontsPath=${info.fontsPath}, fontPath=${info.fontPath}');

    final headers = <String, String>{
      'accept': 'application/json',
      'user-agent': 'NipaPlay',
    };
    if (authHeader != null) {
      headers['authorization'] = authHeader;
    }

    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(milliseconds: 10000),
        receiveTimeout: const Duration(milliseconds: 15000),
        sendTimeout: const Duration(milliseconds: 10000),
        followRedirects: true,
        responseType: ResponseType.plain,
        headers: headers,
      ),
    );

    Response<String> response;
    try {
      response = await dio.get<String>(requestUri.toString());
    } catch (e) {
      if (kDebugMode)
        debugPrint(
            '[FONT_DEBUG] _listSharedRemoteFontCandidates: HTTP请求失败: $e');
      return const [];
    }

    final status = response.statusCode ?? 0;
    if (kDebugMode)
      debugPrint(
          '[FONT_DEBUG] _listSharedRemoteFontCandidates: HTTP status=$status, body length=${response.data?.length ?? 0}');
    if (status != 200) {
      return const [];
    }

    final body = response.data;
    if (body == null || body.trim().isEmpty) {
      return const [];
    }

    Map<String, dynamic> payload;
    try {
      final decoded = json.decode(body);
      payload = decoded is Map<String, dynamic>
          ? decoded
          : (decoded is Map ? decoded.cast<String, dynamic>() : const {});
    } catch (e) {
      if (kDebugMode)
        debugPrint(
            '[FONT_DEBUG] _listSharedRemoteFontCandidates: JSON解析失败: $e');
      return const [];
    }
    if (payload.isEmpty) {
      return const [];
    }

    final rawItems = payload['items'];
    if (rawItems is! List) {
      if (kDebugMode)
        debugPrint(
            '[FONT_DEBUG] _listSharedRemoteFontCandidates: payload中无items字段, keys=${payload.keys.toList()}');
      return const [];
    }

    if (kDebugMode)
      debugPrint(
          '[FONT_DEBUG] _listSharedRemoteFontCandidates: rawItems count=${rawItems.length}');

    final candidates = <RemoteFontCandidate>[];
    for (final item in rawItems) {
      if (item is! Map) continue;
      final map = item.cast<String, dynamic>();
      final name = (map['name']?.toString() ?? '').trim();
      if (name.isEmpty) continue;
      final ext = p.extension(name).toLowerCase();
      if (!fontExtensions.contains(ext)) continue;

      final fontUri = info.streamUri.replace(
        path: info.fontPath,
        queryParameters: {'name': name},
        fragment: '',
      );

      candidates.add(
        RemoteFontCandidate(
          shareId: info.shareId,
          fileName: name,
          fontUri: fontUri,
          authorizationHeader: authHeader,
          isLikelyMatch: map['isLikelyMatch'] == true,
          name: name,
          extension: ext,
        ),
      );
    }

    candidates.sort((a, b) => a.name.compareTo(b.name));
    if (kDebugMode)
      debugPrint(
          '[FONT_DEBUG] _listSharedRemoteFontCandidates: 最终候选数=${candidates.length}');
    return candidates;
  }

  Future<void> _downloadSharedRemoteAudio(
      RemoteAudioCandidate candidate, File destination) async {
    final headers = <String, String>{
      'user-agent': 'NipaPlay',
      'accept': '*/*',
    };
    if (candidate.authorizationHeader != null &&
        candidate.authorizationHeader!.isNotEmpty) {
      headers['authorization'] = candidate.authorizationHeader!;
    }

    final requestUri = candidate.audioUri.replace(userInfo: '');
    if (kDebugMode)
      debugPrint(
          '[MKA_DEBUG] _downloadSharedRemoteAudio: 开始流式下载, uri=$requestUri');

    // MKA/FLAC 文件通常很大（几十到几百MB），使用 ResponseType.stream 流式下载
    // 避免将整个文件缓冲到内存导致 OOM 或连接超时
    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(milliseconds: 15000),
        receiveTimeout: const Duration(milliseconds: 300000), // 5分钟超时
        sendTimeout: const Duration(milliseconds: 10000),
        followRedirects: true,
        responseType: ResponseType.stream,
        headers: headers,
      ),
    );

    final response = await dio.get<ResponseBody>(requestUri.toString());
    final status = response.statusCode ?? 0;
    if (status != 200 && status != 206) {
      throw Exception('共享媒体外挂音轨下载失败 (HTTP $status)');
    }

    final body = response.data;
    if (body == null) {
      throw Exception('共享媒体外挂音轨返回空流');
    }

    // 流式写入文件
    final sink = destination.openWrite();
    try {
      await for (final chunk in body.stream) {
        sink.add(chunk);
      }
      await sink.close();
    } catch (e) {
      try {
        await sink.close();
      } catch (_) {}
      rethrow;
    }

    final size = await destination.length();
    if (kDebugMode)
      debugPrint(
          '[MKA_DEBUG] _downloadSharedRemoteAudio: 下载完成, size=$size bytes');
    if (size == 0) {
      throw Exception('共享媒体外挂音轨下载结果为空文件');
    }
  }

  Future<void> _downloadSharedRemoteFont(
      RemoteFontCandidate candidate, File destination) async {
    final headers = <String, String>{
      'user-agent': 'NipaPlay',
      'accept': '*/*',
    };
    if (candidate.authorizationHeader != null &&
        candidate.authorizationHeader!.isNotEmpty) {
      headers['authorization'] = candidate.authorizationHeader!;
    }

    final requestUri = candidate.fontUri.replace(userInfo: '');
    if (kDebugMode)
      debugPrint(
          '[FONT_DEBUG] _downloadSharedRemoteFont: 请求字体 ${candidate.name}, uri=$requestUri');
    // CJK 字体可达 10–20MB+，使用流式下载避免 OOM，与音频下载保持一致
    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(milliseconds: 15000),
        receiveTimeout: const Duration(milliseconds: 120000), // 2分钟超时
        sendTimeout: const Duration(milliseconds: 10000),
        followRedirects: true,
        responseType: ResponseType.stream,
        headers: headers,
      ),
    );

    final response = await dio.get<ResponseBody>(requestUri.toString());
    final status = response.statusCode ?? 0;
    if (status != 200 && status != 206) {
      throw Exception('共享媒体字体下载失败 (HTTP $status)');
    }
    final body = response.data;
    if (body == null) {
      throw Exception('共享媒体字体返回空流');
    }

    // 流式写入文件
    final sink = destination.openWrite();
    try {
      await for (final chunk in body.stream) {
        sink.add(chunk);
      }
      await sink.close();
    } catch (e) {
      try {
        await sink.close();
      } catch (_) {}
      rethrow;
    }

    final size = await destination.length();
    if (kDebugMode)
      debugPrint(
          '[FONT_DEBUG] _downloadSharedRemoteFont: 下载完成, size=$size bytes');
    if (size == 0) {
      throw Exception('共享媒体字体下载结果为空文件');
    }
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

    final resp = await webDavAuthenticatedGet(
      dio,
      Uri.parse(rawUrl),
      auth,
      headers: const {'user-agent': 'NipaPlay', 'accept': '*/*'},
    );

    final status = resp.statusCode ?? 0;
    if (status != 200 && status != 206) {
      final message = status == 401 || status == 403
          ? 'WebDAV 服务器拒绝了提供的用户名或密码 (HTTP $status)'
          : 'WebDAV 下载失败 (HTTP $status)';
      throw Exception(message);
    }
    final data = resp.data;
    if (data == null || data.isEmpty) {
      throw Exception('WebDAV 返回空内容');
    }
    await destination.writeAsBytes(data, flush: true);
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
    final data =
        await DandanplayRemoteService.instance.downloadSubtitleFileBytes(
      candidate.entryId,
      candidate.fileName,
    );
    if (data.isEmpty) {
      throw Exception('弹弹play 返回空字幕内容');
    }
    await destination.writeAsBytes(data, flush: true);
  }

  Future<void> _downloadSharedRemoteSubtitle(
      SharedRemoteSubtitleCandidate candidate, File destination) async {
    final headers = <String, String>{
      'user-agent': 'NipaPlay',
      'accept': '*/*',
    };
    if (candidate.authorizationHeader != null &&
        candidate.authorizationHeader!.isNotEmpty) {
      headers['authorization'] = candidate.authorizationHeader!;
    }

    final requestUri = candidate.subtitleUri.replace(userInfo: '');
    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(milliseconds: 10000),
        receiveTimeout: const Duration(milliseconds: 45000),
        sendTimeout: const Duration(milliseconds: 10000),
        followRedirects: true,
        responseType: ResponseType.bytes,
        headers: headers,
      ),
    );

    final response = await dio.get<List<int>>(requestUri.toString());
    final status = response.statusCode ?? 0;
    if (status != 200 && status != 206) {
      throw Exception('共享媒体字幕下载失败 (HTTP $status)');
    }
    final data = response.data;
    if (data == null || data.isEmpty) {
      throw Exception('共享媒体字幕返回空内容');
    }
    await destination.writeAsBytes(data, flush: true);
  }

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
