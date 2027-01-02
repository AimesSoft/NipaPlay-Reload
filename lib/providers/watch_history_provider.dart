import 'dart:async';
import 'package:flutter/material.dart';
import 'package:nipaplay/models/watch_history_model.dart';
import 'package:nipaplay/models/watch_history_database.dart';
import 'dart:io';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:nipaplay/services/file_picker_service.dart';
import 'package:nipaplay/services/scan_service.dart';
import 'package:nipaplay/utils/ios_container_path_fixer.dart';
import 'package:nipaplay/services/web_remote_access_service.dart';
import 'package:nipaplay/services/auto_sync_service.dart';
import 'package:nipaplay/services/jellyfin_service.dart';
import 'package:nipaplay/services/emby_service.dart';
import 'package:nipaplay/services/jellyfin_playback_sync_service.dart';
import 'package:nipaplay/services/emby_playback_sync_service.dart';
import 'package:nipaplay/services/media_server_watch_history_sync.dart';
import 'package:nipaplay/utils/globals.dart' as globals;

class WatchHistoryProvider extends ChangeNotifier with WidgetsBindingObserver {
  WatchHistoryProvider() {
    if (!kIsWeb) {
      WidgetsBinding.instance.addObserver(this);
      JellyfinService.instance
          .addConnectionStateListener(_onRemoteConnectionChanged);
      EmbyService.instance
          .addConnectionStateListener(_onRemoteConnectionChanged);
    }
  }

  bool _remoteSyncRunning = false;
  Completer<void>? _remoteSyncCompletion;
  bool _remoteSyncQueued = false;

  void _onRemoteConnectionChanged(bool connected) {
    if (connected && _isLoaded && !_disposed) unawaited(_syncRemoteHistory());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _isLoaded && !_disposed) {
      unawaited(_syncRemoteHistory());
    }
  }

  Future<void> _syncRemoteHistory() async {
    if (kIsWeb || _disposed || _history.isEmpty) return;
    if (_remoteSyncRunning || _isLoading) {
      _remoteSyncQueued = true;
      return;
    }
    _remoteSyncRunning = true;
    final completion = _remoteSyncCompletion = Completer<void>();
    final snapshot = _history.map((item) => item.copyWith()).toList();
    final originals = {for (final item in snapshot) item.filePath: item};
    final jellyfin = JellyfinPlaybackSyncService();
    final emby = EmbyPlaybackSyncService();
    final jellyfinSession = jellyfin.historySession;
    final embySession = emby.historySession;
    Future<List<WatchHistoryItem>> fetch(
      Future<List<WatchHistoryItem>> Function(List<WatchHistoryItem>) refresh,
      Object? Function() session,
    ) async {
      final captured = session();
      try {
        final changes = await refresh(snapshot);
        return captured == session() ? changes : [];
      } catch (error) {
        debugPrint('刷新远程观看记录失败: $error');
        return [];
      }
    }

    try {
      final results = await Future.wait([
        fetch(jellyfin.refreshHistory, () => jellyfin.historySession),
        fetch(emby.refreshHistory, () => emby.historySession),
      ]);
      var changed = false;
      for (final updated in results.expand((items) => items)) {
        if (_disposed) return;
        if (updated.filePath.startsWith('jellyfin://') &&
            jellyfin.historySession != jellyfinSession) {
          continue;
        }
        if (updated.filePath.startsWith('emby://') &&
            emby.historySession != embySession) {
          continue;
        }
        if (jellyfin.isCurrentHistoryItem(updated.filePath) ||
            emby.isCurrentHistoryItem(updated.filePath)) {
          continue;
        }
        final original = originals[updated.filePath]!;
        if (!await _database.updateRemoteProgressIfUnchanged(
            original, updated)) {
          continue;
        }
        final index =
            _history.indexWhere((item) => item.filePath == updated.filePath);
        if (index >= 0 && sameWatchHistoryProgress(_history[index], original)) {
          // Preserve metadata that may have been matched while the request ran.
          _history[index] = _history[index].copyWith(
            watchProgress: updated.watchProgress,
            lastPosition: updated.lastPosition,
            duration: updated.duration,
            lastWatchTime: updated.lastWatchTime,
          );
          changed = true;
        }
      }
      if (changed && !_disposed) {
        _history.sort((a, b) => b.lastWatchTime.compareTo(a.lastWatchTime));
        notifyListeners();
      }
    } catch (error) {
      debugPrint('保存远程观看记录失败: $error');
    } finally {
      _remoteSyncRunning = false;
      completion.complete();
      if (identical(_remoteSyncCompletion, completion)) {
        _remoteSyncCompletion = null;
      }
      if (_remoteSyncQueued && !_disposed) {
        _remoteSyncQueued = false;
        unawaited(_syncRemoteHistory());
      }
    }
  }

  List<WatchHistoryItem> _history = [];
  final _libraryCandidates =
      StreamController<Iterable<WatchHistoryItem>>.broadcast(sync: true);
  /// Paths that genuinely entered the library after the startup baseline.
  /// Progress-only updates, removals and the initial history load stay silent.
  Stream<Iterable<WatchHistoryItem>> get libraryCandidates =>
      _libraryCandidates.stream;
  final Set<String> _knownLibraryPaths = {};
  bool _isLoading = false;
  bool _isLoaded = false;
  bool _disposed = false;
  // 加载进行中又收到刷新请求时置位，当前加载结束后补加载一次
  bool _reloadQueued = false;
  final FilePickerService _filePickerService = FilePickerService();
  final WatchHistoryDatabase _database = WatchHistoryDatabase.instance;
  static const double _completionProgressThreshold = 0.90;
  static const int _completionTailToleranceMs = 15000;

  // 缓存已知无效的文件路径，避免重复检查
  final Set<String> _knownInvalidPaths = {};

  // ScanService实例，用于监听扫描完成事件
  ScanService? _scanService;

  List<WatchHistoryItem> get history => _history;
  List<WatchHistoryItem> get continueWatchingItems {
    final filtered = _history.where(_shouldDisplayInContinueWatching);
    return _deduplicateContinueWatching(filtered);
  }

  bool get isLoading => _isLoading && _history.isEmpty;
  bool get isLoaded => _isLoaded;

  /// A preview, full read and path validation can all publish during startup.
  /// Give the initial library build one snapshot, bounded for slow drives.
  Future<void> initialHistoryReady() async {
    if (_isLoaded && !_isLoading) return;
    final ready = Completer<void>();
    void check() {
      if (!_isLoading && !ready.isCompleted) ready.complete();
    }
    addListener(check);
    try {
      await ready.future.timeout(const Duration(seconds: 1), onTimeout: () {});
    } finally {
      removeListener(check);
    }
  }

  // 设置ScanService监听器
  void setScanService(ScanService scanService) {
    //debugPrint('WatchHistoryProvider: setScanService 被调用');

    // 移除旧的监听器
    if (_scanService != null) {
      //debugPrint('WatchHistoryProvider: 移除旧的ScanService监听器');
      _scanService!.removeListener(_onScanServiceStateChanged);
    }

    // 设置新的监听器
    _scanService = scanService;
    _scanService!.addListener(_onScanServiceStateChanged);
    //debugPrint('WatchHistoryProvider: 已添加ScanService监听器');
  }

  // 扫描状态变化监听器
  void _onScanServiceStateChanged() {
    if (_scanService == null) return;

    //debugPrint('WatchHistoryProvider: ScanService状态变化 - scanJustCompleted: ${_scanService!.scanJustCompleted}');

    if (_scanService!.scanJustCompleted) {
      //debugPrint('WatchHistoryProvider: 检测到扫描完成，自动刷新历史记录');
      unawaited(_handleScanCompleted());
    }
  }

  // 扫描完成后刷新历史记录：必须等刷新真正结束后再确认事件，
  // 否则刷新与其他加载撞车时事件会被静默丢弃（媒体库要重启才更新）。
  Future<void> _handleScanCompleted() async {
    // 延迟刷新，确保扫描结果已保存到数据库
    await Future<void>.delayed(const Duration(milliseconds: 100));
    try {
      await refreshAfterScan();
    } finally {
      // 确认扫描完成事件已处理
      _scanService?.acknowledgeScanCompleted();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_libraryCandidates.close());
    if (!kIsWeb) {
      WidgetsBinding.instance.removeObserver(this);
      JellyfinService.instance
          .removeConnectionStateListener(_onRemoteConnectionChanged);
      EmbyService.instance
          .removeConnectionStateListener(_onRemoteConnectionChanged);
    }
    // 移除监听器
    if (_scanService != null) {
      _scanService!.removeListener(_onScanServiceStateChanged);
    }
    super.dispose();
  }

  Future<void> loadHistory() async {
    if (_isLoading) {
      // 已有一次加载在进行（例如扫描完成刷新与其他刷新同时发生）：
      // 排队再补加载一次，避免刷新请求被静默丢弃导致媒体库不更新。
      _reloadQueued = true;
      return;
    }
    _isLoading = true;
    notifyListeners();

    try {
      // A refresh that started before this load must finish before its DB
      // snapshot is read. While loading, further remote requests are queued.
      // This prevents an older path-validation result replacing newer progress.
      await _remoteSyncCompletion?.future;
      if (kIsWeb) {
        // 尝试从远程 API 获取历史记录
        final remoteHistory = await WebRemoteAccessService.fetchHistory();
        if (remoteHistory.isNotEmpty) {
          _history = remoteHistory.map((data) {
            String? thumbnail = data['thumbnailPath'];
            // 如果缩略图是本地路径（不含协议头），则转换为远程代理 URL
            if (thumbnail != null &&
                thumbnail.isNotEmpty &&
                !thumbnail.startsWith('http://') &&
                !thumbnail.startsWith('https://')) {
              final original = thumbnail;
              thumbnail = WebRemoteAccessService.imageProxyUrl(thumbnail);
              debugPrint(
                  '[WatchHistory] Converted local thumbnail: $original -> $thumbnail');
            }

            return WatchHistoryItem(
              filePath: data['filePath'],
              animeName: data['animeName'],
              episodeTitle: data['episodeTitle'],
              episodeId: data['episodeId'],
              animeId: data['animeId'],
              watchProgress: (data['watchProgress'] as num).toDouble(),
              lastPosition: (data['lastPosition'] as num).toInt(),
              duration: (data['duration'] as num).toInt(),
              lastWatchTime: DateTime.parse(data['lastWatchTime']),
              thumbnailPath: thumbnail,
              isFromScan: data['isFromScan'] ?? false,
              videoHash: data['videoHash'],
            );
          }).toList();

          // 排序
          _history.sort((a, b) => b.lastWatchTime.compareTo(a.lastWatchTime));

          _publishHistorySnapshot(_history, emitAdditions: _isLoaded);
          _isLoaded = true;
          _isLoading = false;
          notifyListeners();
          return;
        }
      }

      // 迁移JSON数据到SQLite (如果需要)
      await _database.migrateFromJson();

      // Give the home page a bounded first snapshot before loading the full library.
      if (!_isLoaded && _history.isEmpty) {
        final recent = await _database.getRecentWatchHistory(limit: 40);
        if (_disposed) return;
        _history = recent;
        notifyListeners();
        await Future<void>.delayed(Duration.zero);
      }
      // 从数据库获取历史记录
      final rawHistory = await _database.getAllWatchHistory();

      if (_disposed) return;
      // Publish a usable snapshot before background path checks complete.
      _history = rawHistory;
      _publishHistorySnapshot(rawHistory, emitAdditions: _isLoaded);
      _isLoaded = true;
      notifyListeners();
      _history = await _validateFilePaths(rawHistory);
      _isLoaded = true;
      unawaited(_syncRemoteHistory());
    } catch (e) {
      debugPrint('加载观看历史出错: $e');
      _history = [];
      _isLoaded = false;
    }

    _isLoading = false;
    if (_disposed) return;
    notifyListeners();
    if (_remoteSyncQueued) {
      _remoteSyncQueued = false;
      unawaited(_syncRemoteHistory());
    }

    // 加载期间又有刷新请求到达：补加载一次，保证媒体库拿到最新数据
    if (_reloadQueued) {
      _reloadQueued = false;
      unawaited(loadHistory());
    }
  }

  void _publishHistorySnapshot(Iterable<WatchHistoryItem> items,
      {required bool emitAdditions}) {
    final currentPaths = <String>{};
    final additions = <WatchHistoryItem>[];
    for (final item in items) {
      currentPaths.add(item.filePath);
      if (emitAdditions && !_knownLibraryPaths.contains(item.filePath)) {
        additions.add(item);
      }
    }
    _knownLibraryPaths
      ..clear()
      ..addAll(currentPaths);
    if (additions.isNotEmpty) _libraryCandidates.add(additions);
  }

  // 验证文件路径并修复iOS路径问题
  Future<List<WatchHistoryItem>> _validateFilePaths(
      List<WatchHistoryItem> items) async {
    if (kIsWeb) return items;
    final result = <WatchHistoryItem>[];
    const batchSize = 4;
    for (var offset = 0; offset < items.length; offset += batchSize) {
      if (_disposed) return result;
      final batch =
          items.sublist(offset, (offset + batchSize).clamp(0, items.length));
      final validated = await Future.wait(
          batch.map((item) => _validateFilePathBatch([item])));
      for (final entries in validated) {
        result.addAll(entries);
      }
      await Future<void>.delayed(Duration.zero);
    }
    return result;
  }

  Future<List<WatchHistoryItem>> _validateFilePathBatch(
      List<WatchHistoryItem> items) async {
    if (kIsWeb) {
      return items;
    }
    List<WatchHistoryItem> validItems = [];

    // 每处理若干条就让出一次事件循环。
    //
    // 这里对每条历史都做一次文件存在性检查（走异步 I/O，但仍是串行的）。
    // 历史上千条时，即使单次很快，连续 await 也会长时间占用主 isolate，
    // 让启动阶段的首帧与交互被推迟。定期让出可保持界面可响应。
    const int yieldInterval = 50;
    int processedSinceYield = 0;

    for (var item in items) {
      processedSinceYield++;
      if (processedSinceYield >= yieldInterval) {
        processedSinceYield = 0;
        await Future<void>.delayed(Duration.zero);
      }

      bool fileExists = false;
      String originalPath = item.filePath;

      // 检查是否为已知无效文件路径，如果是则跳过验证
      if (_knownInvalidPaths.contains(originalPath)) {
        // 但如果是自定义媒体信息，即使路径无效也保留
        if (item.animeId != null && item.animeId! < 0) {
          validItems.add(item);
        }
        continue; // 直接跳过已知无效的路径，不输出重复日志
      }

      // 跳过Jellyfin和Emby协议URL的文件存在性验证
      if (originalPath.startsWith('jellyfin://') ||
          originalPath.startsWith('emby://')) {
        validItems.add(item);
        continue;
      }

      // 跳过HTTP/HTTPS流媒体URL的文件存在性验证
      if (originalPath.startsWith('http://') ||
          originalPath.startsWith('https://')) {
        validItems.add(item);
        continue;
      }

      // 跳过WebDAV和SMB路径的文件存在性验证
      if (originalPath.startsWith('webdav://') ||
          originalPath.startsWith('smb://')) {
        validItems.add(item);
        continue;
      }

      // 跳过自定义媒体信息的文件存在性验证（animeId为负数）
      if (item.animeId != null && item.animeId! < 0) {
        validItems.add(item);
        continue;
      }

      // 1. 使用iOS路径修复工具验证并修复路径
      final validPath =
          await iOSContainerPathFixer.validateAndFixFilePath(originalPath);
      if (validPath != null) {
        fileExists = true;

        // 如果路径被修复了，更新记录
        if (validPath != originalPath) {
          // 同时修复缩略图路径
          String? fixedThumbnailPath = item.thumbnailPath;
          if (!kIsWeb && Platform.isIOS && item.thumbnailPath != null) {
            final fixedThumbnailPathResult = await iOSContainerPathFixer
                .validateAndFixFilePath(item.thumbnailPath!);
            if (fixedThumbnailPathResult != null) {
              fixedThumbnailPath = fixedThumbnailPathResult;
            }
          }

          final updatedItem = WatchHistoryItem(
            filePath: validPath,
            animeName: item.animeName,
            episodeTitle: item.episodeTitle,
            episodeId: item.episodeId,
            animeId: item.animeId,
            watchProgress: item.watchProgress,
            lastPosition: item.lastPosition,
            duration: item.duration,
            lastWatchTime: item.lastWatchTime,
            thumbnailPath: fixedThumbnailPath,
            isFromScan: item.isFromScan,
          );

          await _database.insertOrUpdateWatchHistory(updatedItem);
          await _database.deleteHistory(originalPath);

          debugPrint('iOS路径修复成功: ${item.animeName}');
          validItems.add(updatedItem);
          continue;
        }
      }

      // 2. iOS平台的FilePickerService回退处理
      if (!fileExists && !kIsWeb && Platform.isIOS) {
        fileExists = _filePickerService.checkFileExists(originalPath);

        if (!fileExists) {
          final validPath =
              await _filePickerService.getValidFilePath(originalPath);
          if (validPath != null) {
            item.filePath = validPath;
            final updatedItem = WatchHistoryItem(
              filePath: validPath,
              animeName: item.animeName,
              episodeTitle: item.episodeTitle,
              episodeId: item.episodeId,
              animeId: item.animeId,
              watchProgress: item.watchProgress,
              lastPosition: item.lastPosition,
              duration: item.duration,
              lastWatchTime: item.lastWatchTime,
              thumbnailPath: item.thumbnailPath,
              isFromScan: item.isFromScan,
            );

            await _database.insertOrUpdateWatchHistory(updatedItem);
            await _database.deleteHistory(originalPath);
            fileExists = true;
          }
        }
      }

      // 只添加有效的文件
      if (fileExists) {
        validItems.add(item);
      } else {
        // 将无效路径添加到缓存集合
        _knownInvalidPaths.add(originalPath);
        debugPrint('跳过无效文件: ${item.filePath}');
      }
    }

    // Missing files may be on an offline drive or awaiting authorization.
    // Validation hides them in this snapshot; only explicit deletion removes DB rows.

    return validItems;
  }

  // 清除无效文件路径缓存
  void clearInvalidPathCache() {
    _knownInvalidPaths.clear();
  }

  List<WatchHistoryItem> _deduplicateContinueWatching(
    Iterable<WatchHistoryItem> items,
  ) {
    final Map<String, WatchHistoryItem> latestBySeries = {};

    for (final item in items) {
      final key = _buildContinueWatchingKey(item);
      final existing = latestBySeries[key];
      if (existing == null ||
          item.lastWatchTime.isAfter(existing.lastWatchTime)) {
        latestBySeries[key] = item;
      }
    }

    final result = latestBySeries.values.toList(growable: false);
    result.sort((a, b) => b.lastWatchTime.compareTo(a.lastWatchTime));
    return result;
  }

  String _buildContinueWatchingKey(WatchHistoryItem item) {
    final animeId = item.animeId;
    if (animeId != null && animeId > 0) {
      return 'anime:$animeId';
    }

    final normalizedAnimeName = _normalizeContinueWatchingName(item.animeName);
    if (normalizedAnimeName.isNotEmpty) {
      return 'name:$normalizedAnimeName';
    }

    final episodeId = item.episodeId;
    if (episodeId != null && episodeId > 0) {
      return 'episode:$episodeId';
    }

    return 'file:${item.filePath.toLowerCase()}';
  }

  String _normalizeContinueWatchingName(String name) {
    final normalized = name.trim().toLowerCase();
    if (normalized.isEmpty) {
      return '';
    }
    return normalized.replaceAll(RegExp(r'\s+'), ' ');
  }

  // 刷新历史记录
  Future<void> refresh() async {
    await loadHistory();
  }

  // 扫描完成后的刷新：文件可能被移出后又移回，
  // 之前被判为“无效”而缓存的路径需要重新检查，否则回归的视频仍会被隐藏。
  Future<void> refreshAfterScan() async {
    clearInvalidPathCache();
    await refresh();
  }

  // 添加或更新历史记录
  Future<void> addOrUpdateHistory(WatchHistoryItem item) async {
    // 添加到数据库
    await _database.insertOrUpdateWatchHistory(item);

    // 更新内存中的列表
    final index =
        _history.indexWhere((element) => element.filePath == item.filePath);
    if (index != -1) {
      _history[index] = item;
      _knownLibraryPaths.add(item.filePath);
    } else {
      _history.add(item);
      if (_knownLibraryPaths.add(item.filePath)) {
        _libraryCandidates.add([item]);
      }
    }

    // 重新排序
    _history.sort((a, b) => b.lastWatchTime.compareTo(a.lastWatchTime));

    notifyListeners();
    _scheduleIncrementalSyncAfterChange();
  }

  // 根据文件路径获取历史记录
  Future<WatchHistoryItem?> getHistoryItem(String filePath) async {
    return await _database.getHistoryByFilePath(filePath);
  }

  // 删除单个历史记录
  Future<void> removeHistory(String filePath) async {
    await _database.deleteHistory(filePath);
    await _forgetRemoteHistoryWhere((path) => path == filePath);
    _history.removeWhere((item) => item.filePath == filePath);
    _knownLibraryPaths.remove(filePath);
    notifyListeners();
    _scheduleIncrementalSyncAfterChange();
  }

  // 删除指定前缀的历史记录
  Future<void> removeHistoryByPathPrefix(String pathPrefix) async {
    final count = await _database.deleteHistoryByPathPrefix(pathPrefix);
    if (count > 0) {
      await _forgetRemoteHistoryWhere((path) => path.startsWith(pathPrefix));
      _history.removeWhere((item) => item.filePath.startsWith(pathPrefix));
      _knownLibraryPaths.removeWhere((path) => path.startsWith(pathPrefix));
      notifyListeners();
      _scheduleIncrementalSyncAfterChange();
    }
  }

  // 清空所有历史记录
  Future<void> clearAllHistory() async {
    await _database.clearAllHistory();
    await _forgetRemoteHistoryWhere((_) => true);
    _history.clear();
    _knownLibraryPaths.clear();
    notifyListeners();
    _scheduleIncrementalSyncAfterChange();
  }

  Future<void> _forgetRemoteHistoryWhere(bool Function(String) matches) async {
    if (kIsWeb) return;
    await Future.wait([
      JellyfinPlaybackSyncService().forgetHistoryWhere(matches),
      EmbyPlaybackSyncService().forgetHistoryWhere(matches),
    ]);
  }

  void _scheduleIncrementalSyncAfterChange() {
    if (!globals.isDesktop) return;
    unawaited(AutoSyncService.instance.scheduleSyncAfterLocalChange());
  }

  bool _shouldDisplayInContinueWatching(WatchHistoryItem item) {
    if (item.duration <= 0) {
      return false;
    }
    if (item.lastPosition <= 0) {
      return false;
    }
    return !_isCompleted(item);
  }

  bool _isCompleted(WatchHistoryItem item) {
    if (item.duration <= 0) {
      return false;
    }

    final double progress = item.watchProgress.clamp(0.0, 1.0);
    if (progress >= _completionProgressThreshold) {
      return true;
    }

    if (item.lastPosition >= item.duration - _completionTailToleranceMs) {
      return true;
    }

    return false;
  }
}
