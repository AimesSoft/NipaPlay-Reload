import 'dart:convert';
import 'dart:io' as io;
import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as path;

import 'package:nipaplay/services/dandanplay_cache.dart';
import 'package:nipaplay/services/dandanplay_comment_loader.dart';
import 'package:nipaplay/utils/storage_service.dart';

Future<Map<String, dynamic>> _readDanmakuFile(String filePath) async {
  final data = jsonDecode(await io.File(filePath).readAsString());
  return DandanplayCommentBatch.restore(data as Map<String, dynamic>);
}

Future<Map<String, dynamic>> _readLegacyDanmakuMetadata(String filePath) async {
  final data = await _readDanmakuFile(filePath);
  return {
    'timestamp': data['timestamp'],
    'animeId': data['animeId'],
    'count': data['count'],
  };
}

class DanmakuCacheManager {
  static const String _cacheKeyPrefix = 'danmaku_cache_';
  static const int _oldAnimeThreshold = 18343;
  static const Duration _oldAnimeCacheDuration = Duration(days: 7);
  static const Duration _newAnimeCacheDuration = Duration(hours: 2);
  // 过了新鲜期的缓存不立即删除：联网失败（例如离线）时仍可回退使用，
  // 超过这个期限才清理（#1024）。
  static const Duration _staleRetention = Duration(days: 30);
  static final Map<String, Map<String, dynamic>> _memoryCache = {};
  static io.Directory? _cachedDanmakuDir;
  static bool _migrationAttempted = false;

  static Future<void> _diskOperation = Future.value();
  static int _storageRevision = StorageService.storageRevision;

  static void _checkStorage() {
    final current = StorageService.storageRevision;
    if (_storageRevision == current) return;
    _storageRevision = current;
    _memoryCache.clear();
    _cachedDanmakuDir = null;
    _directoryInitialization = null;
    _migrationAttempted = false;
  }

  static Future<T> _serialized<T>(Future<T> Function() operation) {
    final result = _diskOperation.then((_) {
      _checkStorage();
      return operation();
    });
    _diskOperation =
        result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return result;
  }

  static Future<bool> isCacheValid(String episodeId) async =>
      await cachedCount(episodeId) != null;

  /// A zero count means the service returned an empty pool. A null count
  /// means there is no current cache for this provider and conversion mode.
  static Future<int?> cachedCount(String episodeId) => _serialized(() async {
        final scope = await DandanplayCommentScope.current();
        final data = await _freshMetadata(scope.key(episodeId));
        return data?['count'] as int?;
      });

  /// 读取缓存的弹幕。默认只返回仍在新鲜期内的缓存；[allowExpired] 为 true
  /// 时也返回已过新鲜期但尚未清理的缓存，供联网失败时回退。
  static Future<List<dynamic>?> getDanmakuFromCache(
    String episodeId, {
    bool allowExpired = false,
    DandanplayCommentScope? scope,
  }) =>
      _serialized(() async {
        final selection = scope ?? await DandanplayCommentScope.current();
        return _getDanmakuFromCache(selection.key(episodeId),
            allowExpired: allowExpired);
      });

  static Future<void> saveDanmakuToCache(
    String episodeId,
    int animeId,
    List<dynamic> comments,
  ) =>
      _serialized(() async {
        if (kIsWeb) return;
        try {
          final scope = await DandanplayCommentScope.current();
          final batch =
              await DandanplayCommentBatch.fromRows(comments, animeId);
          await _savePrepared(scope.key(episodeId), batch);
        } catch (error) {
          debugPrint('准备弹幕缓存失败 (${error.runtimeType})');
        }
      });

  static Future<void> savePrepared(
    String episodeId,
    DandanplayCommentBatch batch,
    DandanplayCommentScope scope,
  ) =>
      _serialized(() => _savePrepared(scope.key(episodeId), batch));

  static Future<void>? _cleanup;
  static Future<void> clearExpiredCache() async {
    final cleanup = _cleanup ??= _clearExpiredCache();
    try {
      await cleanup;
    } finally {
      if (identical(_cleanup, cleanup)) _cleanup = null;
    }
  }

  static Future<void> clearAllCache() => _serialized(_clearAllCache);
  static Future<T> maintainRecoverableCache<T>(
          Future<T> Function() operation) =>
      _serialized(() async {
        final result = await operation();
        _memoryCache.clear();
        return result;
      });

  static Duration _cacheAge(Map<String, dynamic> data) =>
      DateTime.now().difference(
          DateTime.fromMillisecondsSinceEpoch(data['timestamp'] as int));

  static bool _isFresh(Map<String, dynamic> data) {
    final cacheDuration = (data['animeId'] as int) < _oldAnimeThreshold
        ? _oldAnimeCacheDuration
        : _newAnimeCacheDuration;
    final age = _cacheAge(data);
    return !age.isNegative && age < cacheDuration;
  }

  static bool _isRetained(Map<String, dynamic> data) {
    final age = _cacheAge(data);
    return !age.isNegative && age < _staleRetention;
  }

  static Future<void> _writeMetadata(
      io.File file, Map<String, dynamic> data) async {
    final stat = await file.stat();
    await io.File('${file.path}.meta').writeAsString(json.encode({
      'timestamp': data['timestamp'],
      'animeId': data['animeId'],
      'count': data['count'],
      'size': stat.size,
      'modified': stat.modified.microsecondsSinceEpoch,
    }));
  }

  static Future<Map<String, dynamic>?> _readSidecar(
      io.File file, io.FileStat stat) async {
    final meta = io.File('${file.path}.meta');
    try {
      final data =
          json.decode(await meta.readAsString()) as Map<String, dynamic>;
      if (data['size'] == stat.size &&
          data['modified'] == stat.modified.microsecondsSinceEpoch &&
          data['timestamp'] is int &&
          data['animeId'] is int) return data;
    } catch (_) {
      /* Old or interrupted writes are migrated from their payload. */
    }
    return null;
  }

  static Future<Map<String, dynamic>> _metadata(io.File file) async {
    final meta = await _readSidecar(file, await file.stat());
    if (meta != null && meta['count'] is int) return meta;
    final data = await compute(_readLegacyDanmakuMetadata, file.path);
    try {
      await _writeMetadata(file, data);
    } catch (_) {}
    return data;
  }

  static Future<io.Directory>? _directoryInitialization;
  static Future<io.Directory> _getDanmakuCacheDirectory() async {
    _checkStorage();
    final cached = _cachedDanmakuDir;
    if (cached != null && await cached.exists()) return cached;
    final pending = _directoryInitialization ??= _initializeDirectory();
    try {
      return await pending;
    } finally {
      if (identical(_directoryInitialization, pending)) {
        _directoryInitialization = null;
      }
    }
  }

  static Future<io.Directory> _initializeDirectory() async {
    final revision = StorageService.storageRevision;
    final cacheRoot = await StorageService.getCacheDirectory();
    final danmakuDir = io.Directory('${cacheRoot.path}/danmaku');
    if (!await danmakuDir.exists()) {
      await danmakuDir.create(recursive: true);
    }
    if (revision == StorageService.storageRevision) {
      await _migrateLegacyCacheIfNeeded(danmakuDir);
      if (revision == StorageService.storageRevision) {
        _cachedDanmakuDir = danmakuDir;
      }
    }
    return danmakuDir;
  }

  static Future<String> _getCacheFilePath(String episodeId) async {
    final directory = await _getDanmakuCacheDirectory();
    return '${directory.path}/$_cacheKeyPrefix$episodeId.json';
  }

  static Future<void> _migrateLegacyCacheIfNeeded(io.Directory newDir) async {
    if (_migrationAttempted) return;
    _migrationAttempted = true;
    try {
      final legacyDir = await StorageService.getAppStorageDirectory();
      if (legacyDir.path == newDir.path) {
        return;
      }

      final legacyEntities = await legacyDir.list().toList();
      final legacyFiles = legacyEntities.whereType<io.File>().where((file) {
        final fileName = path.basename(file.path);
        return fileName.startsWith(_cacheKeyPrefix) &&
            fileName.endsWith('.json');
      }).toList();

      if (legacyFiles.isEmpty) {
        return;
      }

      for (final file in legacyFiles) {
        final fileName = path.basename(file.path);
        final targetFile = io.File(path.join(newDir.path, fileName));
        if (await targetFile.exists()) {
          continue;
        }
        try {
          await file.rename(targetFile.path);
        } catch (_) {
          try {
            await file.copy(targetFile.path);
            await file.delete();
          } catch (e) {
            //////debugPrint('迁移弹幕缓存文件失败: $e');
          }
        }
      }
    } catch (e) {
      //////debugPrint('迁移旧弹幕缓存失败: $e');
    }
  }

  // Keep recently replayed episodes in memory. Oversized episodes are
  // available on disk without pushing every smaller episode out of the cache.
  static const _maxEpisodes = 8;
  static const _maxComments = 40000;

  static void _remember(String key, Map<String, dynamic> data) {
    _memoryCache.remove(key);
    final count = data['count'] as int;
    if (count > _maxComments) return;
    _memoryCache[key] = data;
    var rows = _memoryCache.values.fold<int>(
      0,
      (sum, entry) => sum + (entry['count'] as int),
    );
    while (_memoryCache.length > _maxEpisodes || rows > _maxComments) {
      final oldest = _memoryCache.remove(_memoryCache.keys.first)!;
      rows -= oldest['count'] as int;
    }
  }

  static Future<Map<String, dynamic>?> _freshMetadata(String key) async {
    if (kIsWeb) return null;
    try {
      final cached = _memoryCache[key];
      if (cached != null) return _isFresh(cached) ? cached : null;
      final file = io.File(await _getCacheFilePath(key));
      if (!await file.exists()) return null;
      final data = await _metadata(file);
      return _isFresh(data) ? data : null;
    } catch (_) {
      return null;
    }
  }

  static Future<void> _savePrepared(
    String key,
    DandanplayCommentBatch batch,
  ) async {
    if (kIsWeb || batch.bytes == null) return;
    _remember(key, batch.data);
    io.File? staging;
    try {
      final file = io.File(await _getCacheFilePath(key));
      // A failed write must not truncate a known-good offline copy.
      staging = io.File('${file.path}.tmp');
      await staging.writeAsBytes(batch.bytes!);
      await staging.rename(file.path);
      staging = null;
      await _writeMetadata(file, batch.data);
    } catch (error) {
      debugPrint('保存弹幕缓存失败 (${error.runtimeType})');
    } finally {
      if (staging != null) {
        try {
          await staging.delete();
        } on io.FileSystemException {
          // A failed open may not have created the staging file.
        }
      }
    }
  }

  static Future<List<dynamic>?> _getDanmakuFromCache(
    String key, {
    required bool allowExpired,
  }) async {
    if (kIsWeb) return null;
    bool usable(Map<String, dynamic> data) =>
        allowExpired ? _isRetained(data) : _isFresh(data);
    try {
      final cached = _memoryCache.remove(key);
      if (cached != null) {
        if (_isRetained(cached)) _memoryCache[key] = cached;
        return usable(cached) ? List<dynamic>.of(cached['comments']) : null;
      }

      final file = io.File(await _getCacheFilePath(key));
      final stat = await file.stat();
      if (stat.type != io.FileSystemEntityType.file) return null;
      final meta = await _readSidecar(file, stat);
      if (meta != null && !usable(meta)) return null;
      final data = stat.size > 64 * 1024
          ? await compute(_readDanmakuFile, file.path,
              debugLabel: 'read-danmaku-cache')
          : await _readDanmakuFile(file.path);
      if (!usable(data)) return null;
      if (meta?['count'] == null) {
        try {
          await _writeMetadata(file, data);
        } on io.FileSystemException {
          // A read-only cache is still useful for playback.
        }
      }
      _remember(key, data);
      return List<dynamic>.of(data['comments']);
    } catch (_) {
      return null;
    }
  }

  static Future<void> _clearExpiredCache() async {
    if (kIsWeb) return;
    try {
      // 清理内存缓存（文件仍保留，供联网失败时回退）
      _memoryCache.removeWhere((episodeId, cacheData) => !_isFresh(cacheData));

      // 清理文件缓存
      final directory = await _getDanmakuCacheDirectory();
      final files = await directory
          .list()
          .where((entity) =>
              path.basename(entity.path).startsWith(_cacheKeyPrefix) &&
              entity.path.endsWith('.json'))
          .toList();

      for (var file in files) {
        if (_storageRevision != StorageService.storageRevision ||
            _cachedDanmakuDir?.path != directory.path) break;
        if (file is io.File) {
          await _serialized(() async {
            if (!await file.exists()) return;
            try {
              final jsonData = await _metadata(file);
              // 只删除超过保留期的文件；过了新鲜期的仍留作离线回退。
              if (!_isRetained(jsonData)) {
                await file.delete();
                final meta = io.File('${file.path}.meta');
                if (await meta.exists()) await meta.delete();
              }
            } catch (e) {
              // 如果文件损坏，直接删除
              if (await file.exists()) await file.delete();
              final meta = io.File('${file.path}.meta');
              if (await meta.exists()) await meta.delete();
            }
          });
          // Yield between files so playback reads/writes can enter the queue.
          await Future<void>.delayed(Duration.zero);
        }
      }
    } catch (e) {
      //////debugPrint('清理过期缓存失败: $e');
    }
  }

  static Future<void> _clearAllCache() async {
    if (kIsWeb) return;
    try {
      _memoryCache.clear();
      final directory = await _getDanmakuCacheDirectory();
      if (!await directory.exists()) {
        return;
      }

      await for (final entity in directory.list()) {
        if (entity is io.File) {
          final fileName = path.basename(entity.path);
          if (fileName.startsWith(_cacheKeyPrefix) &&
              (fileName.endsWith('.json') ||
                  fileName.endsWith('.json.meta') ||
                  fileName.endsWith('.json.tmp'))) {
            try {
              await entity.delete();
            } catch (_) {
              // ignore deletion errors to avoid breaking the cleanup flow
            }
          }
        }
      }
    } catch (e) {
      //////debugPrint('清理弹幕缓存失败: $e');
    }
  }
}
