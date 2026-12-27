import 'dart:convert';
import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:path/path.dart' as p;
import 'subtitle_parser.dart';
import 'subtitle_timeline_index.dart';
import 'storage_service.dart';
import '../../player_abstraction/player_abstraction.dart';
import 'package:nipaplay/services/remote_subtitle_service.dart';
import 'package:nipaplay/services/subtitle_service.dart';
import 'package:nipaplay/services/emby_track_application.dart' as emby_tracks;
import 'package:nipaplay/utils/media_source_utils.dart';
import 'package:nipaplay/constants/settings_keys.dart';
import 'package:nipaplay/l10n/app_locale_utils.dart';
import 'package:nipaplay/utils/local_subtitle_candidates.dart';
import 'package:nipaplay/utils/subtitle_file_utils.dart';
import 'package:nipaplay/utils/subtitle_language_utils.dart';

class _CachedSubtitle {
  _CachedSubtitle(this.stat, this.entries);

  final FileStat stat;
  final List<SubtitleEntry> entries;
  late final timeline = SubtitleTimelineIndex(entries);

  bool matches(FileStat other) =>
      stat.size == other.size && stat.modified == other.modified;
}

/// 字幕管理器类，负责处理与字幕相关的所有功能
class SubtitleManager extends ChangeNotifier {
  static const Duration _mdkSubtitleRetryInterval = Duration(
    milliseconds: 80,
  );
  static const int _mdkVisibilityRetryAttempts = 6;
  static const int _mdkTrackActivationRetryAttempts = 10;
  static const Duration _autoLoadPlayerReadyDelay = Duration(
    milliseconds: 500,
  );
  static const Duration _autoLoadStateSettleDelay = Duration(
    milliseconds: 300,
  );
  static const int _subtitlePreviewMaxChars = 80;
  static const bool _erikaSubtitleTraceEnabled =
      bool.fromEnvironment('NIPAPLAY_ERIKA_SUBTITLE_TRACE');

  Player _player;
  String? _currentVideoPath;
  String? _currentExternalSubtitlePath;
  final Map<String, Map<String, dynamic>> _subtitleTrackInfo = {};
  static const _maxCachedSubtitles = 8;
  final _subtitleCache = <String, _CachedSubtitle>{};
  final _subtitlePreloads = <String, Future<void>>{};
  bool _disposed = false;
  int _subtitleLoadToken = 0;
  Future<void> _pendingExternalSubtitleLoad = Future<void>.value();
  Future<void>? _pendingNativeSubtitleDetach;
  Future<void> _pendingSubtitleCandidates = Future<void>.value();
  Future<void> _pendingRemoteFonts = Future<void>.value();
  final _externalTracksRevision = ValueNotifier<int>(0);

  /// Menus subscribe without replacing the player's activation callback.
  Listenable get externalTracksChanged => _externalTracksRevision;

  @visibleForTesting
  Future<void> get pendingSubtitleCandidates => _pendingSubtitleCandidates;

  @visibleForTesting
  Future<void> get pendingRemoteFonts => _pendingRemoteFonts;

  // 视频-字幕路径映射的持久化存储键
  static const String _videoSubtitleMapKey = 'video_subtitle_map';

  // 外部字幕自动加载回调
  Function(String path, String fileName)? onExternalSubtitleAutoLoaded;
  Future<bool> Function(String path)? nextSubtitleLoader;
  void Function(String message)? onUserNotification;

  // 构造函数
  SubtitleManager({required Player player}) : _player = player;

  // 更新播放器实例
  void updatePlayer(Player newPlayer) {
    setPlayer(newPlayer);
    debugPrint('SubtitleManager: 播放器实例已更新');
  }

  @override
  void dispose() {
    _disposed = true;
    _subtitlePreloads.clear();
    _subtitleCache.clear();
    ++_subtitleLoadToken;
    _pendingNativeSubtitleDetach = null;
    _currentVideoPath = null;
    onExternalSubtitleAutoLoaded = null;
    onExternalSubtitleActivationChanged = null;
    nextSubtitleLoader = null;
    _externalTracksRevision.dispose();
    super.dispose();
  }

  // Getters
  Map<String, Map<String, dynamic>> get subtitleTrackInfo => _subtitleTrackInfo;
  String? get currentExternalSubtitlePath => _currentExternalSubtitlePath;

  // 设置播放器实例
  void setPlayer(Player player) {
    if (!identical(player, _player)) {
      ++_subtitleLoadToken;
      _pendingNativeSubtitleDetach = null;
    }
    _player = player;
  }

  // 设置当前视频路径
  void setCurrentVideoPath(String? path) {
    if (_disposed || _currentVideoPath == path) return;
    ++_subtitleLoadToken;
    _currentVideoPath = path;
    _externalTracksRevision.value++;
  }

  // 更新字幕轨道信息
  void updateSubtitleTrackInfo(String key, Map<String, dynamic> info) {
    _subtitleTrackInfo[key] = info;
    notifyListeners();
  }

  // 清除字幕轨道信息
  void clearSubtitleTrackInfo() {
    _subtitleTrackInfo.clear();
    notifyListeners();
  }

  /// 所有活跃的外部字幕路径（支持多挂 SRT 叠层渲染）
  final List<String> _activeExternalSubtitlePaths = [];

  /// 用户最后一次手动选中的内嵌字幕轨索引（媒体轨道列表里的下标）。
  /// 移除外挂内核轨字幕（ASS/SSA 占 sid）后用它回退内嵌轨，
  /// 否则 sid=no 之后滑块/样式全部打到空轨道（BUG-A）。
  int _lastSelectedEmbeddedTrackIndex = 0;

  /// 获取全部活跃的外部字幕路径（多挂时叠加渲染）
  List<String> getAllActiveExternalSubtitlePaths() =>
      List.unmodifiable(_activeExternalSubtitlePaths);

  // ---- 每条字幕独立的显示状态（时轴延迟/垂直位置/水平边距） ----

  /// 路径 → 用户可读的显示名（挂载/自动加载时登记；缓存文件名是哈希，
  /// 界面展示必须用登记的原名）
  final Map<String, String> _pathDisplayNames = <String, String>{};

  void registerPathDisplayName(String path, String name) {
    final trimmed = name.trim();
    if (path.isEmpty || trimmed.isEmpty) return;
    _pathDisplayNames[path] = trimmed;
  }

  String displayNameForPath(String path) =>
      _pathDisplayNames[path] ?? p.basename(path);

  // 多字幕混挂（ASS+SRT/SRT+SRT）时逐条渲染，各条可独立调轴与摆位。
  // 状态按字幕文件记忆（跨视频生效：同一字幕文件的时轴/摆位不变），
  // 持久化在独立键 subtitle_display_<sha1(path)>，随激活写入/移除清理。
  final Map<String, Map<String, double>> _pathDisplayState =
      <String, Map<String, double>>{};

  static String _pathDisplayStateKey(String path) =>
      'subtitle_display_${sha1.convert(utf8.encode(path)).toString()}';

  // 全局字幕位置/边距的当前值（由 VideoPlayerState 桥接层在滑块变化时
  // 更新）：新激活的字幕块以此为初始位置，保证滑块对叠层立即生效。
  double globalPositionSeed = 90.0;
  double globalMarginSeed = 0.0;

  /// 新字幕块的默认显示状态（当前全局种子位置；延迟从 0 开始）。
  /// staggerDepth>0 时按叠加深度上移 20（90/70/50），避免完全重叠。
  Map<String, double> _defaultDisplayState({int staggerDepth = 0}) =>
      <String, double>{
        'delay': 0.0,
        'position': (globalPositionSeed - 20 * staggerDepth).clamp(30.0, 100.0),
        'marginX': globalMarginSeed,
      };

  Map<String, double> _ensurePathDisplayState(String path) {
    return _pathDisplayState.putIfAbsent(path, _defaultDisplayState);
  }

  /// 全局滑块变化时同步所有已激活字幕块（滑块=全局控制；
  /// 单块拖动=逐条微调，直至下次全局调整）。
  void applyGlobalDisplayPosition(double position, double marginX) {
    if (_activeExternalSubtitlePaths.isEmpty) return;
    for (final path in _activeExternalSubtitlePaths) {
      final state = _ensurePathDisplayState(path);
      state['position'] = position;
      state['marginX'] = marginX;
      unawaited(_savePathDisplayState(path));
    }
    notifyListeners();
  }

  /// 异步恢复某条字幕的显示状态（激活后调用；磁盘值优先于默认值）
  Future<void> _loadPathDisplayState(String path) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!_activeExternalSubtitlePaths.contains(path)) return;
      final raw = prefs.getString(_pathDisplayStateKey(path));
      if (raw == null || raw.isEmpty) return;
      final decoded = json.decode(raw);
      if (decoded is! Map) return;
      final state = _ensurePathDisplayState(path);
      final delay = (decoded['delay'] as num?)?.toDouble();
      final position = (decoded['position'] as num?)?.toDouble();
      final marginX = (decoded['marginX'] as num?)?.toDouble();
      if (delay != null) state['delay'] = delay;
      if (position != null) state['position'] = position;
      if (marginX != null) state['marginX'] = marginX;
      notifyListeners();
    } catch (e) {
      debugPrint('SubtitleManager: 恢复字幕显示状态失败: $e');
    }
  }

  Future<void> _savePathDisplayState(String path) async {
    try {
      final state = _ensurePathDisplayState(path);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _pathDisplayStateKey(path),
        json.encode(state),
      );
    } catch (e) {
      debugPrint('SubtitleManager: 保存字幕显示状态失败: $e');
    }
  }

  /// 某条字幕的时轴延迟（秒；正值延后，负值提前）
  double pathDelaySeconds(String path) =>
      _ensurePathDisplayState(path)['delay'] ?? 0.0;

  void setPathDelaySeconds(String path, double seconds) {
    final state = _ensurePathDisplayState(path);
    if ((state['delay']! - seconds).abs() < 0.0001) return;
    state['delay'] = seconds;
    unawaited(_savePathDisplayState(path));
    notifyListeners();
  }

  /// 某条字幕的垂直位置（0=屏幕顶 100=屏幕底）
  double pathPosition(String path) =>
      _ensurePathDisplayState(path)['position'] ?? 90.0;

  void setPathPosition(String path, double position) {
    final state = _ensurePathDisplayState(path);
    state['position'] = position;
    unawaited(_savePathDisplayState(path));
    // 内核轨字幕（libmpv ASS/SSA）：位置同步 mpv sub-pos（libass 渲染）
    if (!_shouldRenderExternalSubtitleInApp(path)) {
      try {
        _player.setProperty(
            'sub-pos', position.round().clamp(0, 100).toString());
      } catch (e) {
        debugPrint('SubtitleManager: 内核字幕位置同步失败: $e');
      }
    }
    notifyListeners();
  }

  /// 某条字幕的水平边距（逻辑像素）
  double pathMarginX(String path) =>
      _ensurePathDisplayState(path)['marginX'] ?? 0.0;

  void setPathMarginX(String path, double marginX) {
    final state = _ensurePathDisplayState(path);
    state['marginX'] = marginX;
    unawaited(_savePathDisplayState(path));
    notifyListeners();
  }

  /// 查询单条字幕在指定时间点的文本（多字幕分块渲染使用）
  String pathSubtitleTextAt(String path, int positionMs) {
    if (!_shouldRenderExternalSubtitleInApp(path)) return '';
    return _textAtPath(path, positionMs);
  }

  /// 所有 SRT/VTT 外挂字幕共用的时轴偏移（秒；设置项 `srt_subtitle_delay`）。
  /// 由 VideoPlayerState 在读取/修改该设置时同步进来。
  double srtDelaySeconds = 0.0;

  /// 叠层里这条外挂字幕此刻的总偏移（毫秒；正值延后，负值提前）：
  /// SRT/VTT 先加共用的 SRT 偏移，再加这条字幕自己的偏移；ASS/SSA 只有自己的偏移。
  int overlayDelayMs(String path) {
    final extension = p.extension(path).toLowerCase();
    final shared =
        extension == '.srt' || extension == '.vtt' ? srtDelaySeconds : 0.0;
    return ((shared + pathDelaySeconds(path)) * 1000).round();
  }

  /// 叠层此刻给出的这条外挂字幕的那一行：播放位置减去总偏移后查表。
  String overlayTextAt(String path, int playbackMs) =>
      pathSubtitleTextAt(path, playbackMs - overlayDelayMs(path));

  // 获取当前活跃的外部字幕文件路径
  String? getActiveExternalSubtitlePath() {
    // 检查是否是外部字幕
    final externalInfo = _subtitleTrackInfo['external_subtitle'];
    if (externalInfo is Map<String, dynamic> &&
        externalInfo['isActive'] == true) {
      final path = externalInfo['path'];
      if (path is String && path.isNotEmpty) {
        return path;
      }
    }

    // 回退：使用当前记录的外部字幕路径
    if (_currentExternalSubtitlePath != null &&
        _currentExternalSubtitlePath!.isNotEmpty) {
      return _currentExternalSubtitlePath;
    }

    return null;
  }

  // 获取已缓存的字幕内容
  Future<List<SubtitleEntry>?> loadSubtitleEntries(String path) async {
    await preloadSubtitleFile(path);
    return getCachedSubtitle(path);
  }

  List<SubtitleEntry>? getCachedSubtitle(String path) {
    return _subtitleCache[path]?.entries;
  }

  // 保存视频与字幕路径的映射
  Future<void> saveVideoSubtitleMapping(String videoPath, String subtitlePath) =>
      _updateVideoSubtitleMapping(videoPath, subtitlePath);

  Future<void> _updateVideoSubtitleMapping(
    String videoPath,
    String? subtitlePath, {
    String? onlyIfSelected,
  }) async {
    try {
      final key = RemoteSubtitleService.instance.videoPreferenceKey(videoPath);
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_videoSubtitleMapKey) ?? '{}';
      final mappings = jsonDecode(raw) as Map<String, dynamic>;
      final previous = mappings[key];
      if (onlyIfSelected != null && previous != onlyIfSelected) return;
      if (previous == subtitlePath) return;
      if (subtitlePath == null) {
        mappings.remove(key);
      } else {
        mappings[key] = subtitlePath;
      }
      await prefs.setString(_videoSubtitleMapKey, jsonEncode(mappings));
    } catch (e) {
      debugPrint('SubtitleManager: 保存视频字幕映射失败: ${e.runtimeType}');
    }
  }

  // 获取视频对应的字幕路径
  Future<String?> getVideoSubtitlePath(String videoPath) async {
    try {
      final key = RemoteSubtitleService.instance.videoPreferenceKey(videoPath);
      final prefs = await SharedPreferences.getInstance();
      final mappingJson = prefs.getString(_videoSubtitleMapKey) ?? '{}';
      final mappings = jsonDecode(mappingJson) as Map<String, dynamic>;
      final subtitlePath = mappings[key] as String?;

      // 检查字幕文件是否仍然存在
      if (subtitlePath != null && subtitlePath.isNotEmpty) {
        final subtitleFile = File(subtitlePath);
        if (!await subtitleFile.exists()) {
          debugPrint('SubtitleManager: 记录的字幕文件不存在: $subtitlePath');
          return null;
        }
      }

      return subtitlePath;
    } catch (e) {
      debugPrint('SubtitleManager: 获取视频字幕映射失败: ${e.runtimeType}');
      return null;
    }
  }

  // 获取当前显示的字幕文本
  String getCurrentSubtitleText() {
    try {
      // 检查是否是外部字幕（外部字幕在 media_kit 内核下可能不会体现在 activeSubtitleTracks 中）
      String? externalSubtitlePath = getActiveExternalSubtitlePath();

      // 输出详细调试信息
      debugPrint(
        'SubtitleManager: getCurrentSubtitleText - 外部字幕路径: $externalSubtitlePath',
      );
      debugPrint(
        'SubtitleManager: getCurrentSubtitleText - 激活轨道: ${_player.activeSubtitleTracks}',
      );

      // 如果是外部字幕
      if (externalSubtitlePath != null && externalSubtitlePath.isNotEmpty) {
        final fileName = p.basename(externalSubtitlePath);
        return "正在使用外部字幕文件 - $fileName";
      }

      // 如果没有外部字幕且没有激活的字幕轨道
      if (_player.activeSubtitleTracks.isEmpty) {
        debugPrint('SubtitleManager: getCurrentSubtitleText - 没有激活的字幕轨道');
        return '';
      }

      // 如果是内嵌字幕
      final activeTrack = _player.activeSubtitleTracks.first;
      return "正在播放内嵌字幕轨道 $activeTrack";
    } catch (e) {
      debugPrint('SubtitleManager: 获取当前字幕内容失败: $e');
      return '';
    }
  }

  // 选轨、字幕叠层和字幕列表可能同时请求同一条字幕，共用一次读盘和解析。
  Future<void> preloadSubtitleFile(String path) {
    if (_disposed || path.isEmpty) return Future<void>.value();
    return _subtitlePreloads.putIfAbsent(
      path,
      () => _loadSubtitleFile(path).whenComplete(() {
        _subtitlePreloads.remove(path);
      }),
    );
  }

  Future<void> _loadSubtitleFile(String path) async {
    try {
      final extension = p.extension(path).toLowerCase();
      if (!const {'.ass', '.ssa', '.srt', '.vtt', '.sub'}.contains(extension)) {
        return;
      }
      final file = File(path);
      final stat = await file.stat();
      if (_disposed) return;
      final cached = _subtitleCache.remove(path);
      if (stat.type != FileSystemEntityType.file) return;
      if (cached != null && cached.matches(stat)) {
        _subtitleCache[path] = cached;
        return;
      }

      // VobSub 和 MicroDVD 都使用 .sub。位图只探测文件头，避免读取整个视频流。
      if (extension == '.sub') {
        final raf = await file.open();
        try {
          if (SubtitleParser.hasMpegPsPackHeader(await raf.read(4))) {
            _cacheSubtitle(path, _CachedSubtitle(stat, const []));
            return;
          }
        } finally {
          await raf.close();
        }
      }
      if (_disposed) return;
      final result = await SubtitleParser.parseSubtitleFile(
        path,
        allowUnknownFormat: true,
      );
      if (_disposed) return;
      _cacheSubtitle(path, _CachedSubtitle(stat, result.entries));
      notifyListeners();
    } catch (e) {
      debugPrint('预加载字幕文件失败: $e');
    }
  }

  void _cacheSubtitle(String path, _CachedSubtitle subtitle) {
    if (_disposed) return;
    _subtitleCache[path] = subtitle;
    // 连播时释放较早的字幕和时轴索引。多字幕叠层正在使用的轨道不能被逐出。
    if (_subtitleCache.length <= _maxCachedSubtitles) return;
    final active = getActiveExternalSubtitlePath();
    while (_subtitleCache.length > _maxCachedSubtitles) {
      final oldest = _subtitleCache.keys
          .where((key) =>
              key != path &&
              key != active &&
              !_activeExternalSubtitlePaths.contains(key))
          .firstOrNull;
      if (oldest == null) break;
      _subtitleCache.remove(oldest);
    }
  }

  /// 外挂字幕激活状态变化（挂载、移除、清除、切换）后回调。每个改变激活
  /// 状态的入口最后都会走 [onSubtitleTrackChanged]，在这里统一通知，
  /// VideoPlayerState 借此让内核 sub-visibility 跟随整块字幕模式。
  VoidCallback? onExternalSubtitleActivationChanged;

  // 当字幕轨道改变时调用
  void onSubtitleTrackChanged() {
    final subtitlePath = getActiveExternalSubtitlePath();
    if (subtitlePath != null) {
      preloadSubtitleFile(subtitlePath);
    }
    onExternalSubtitleActivationChanged?.call();
  }

  // 设置当前外部字幕路径
  void setCurrentExternalSubtitlePath(String? path) {
    _currentExternalSubtitlePath = path;
    debugPrint('SubtitleManager: 设置当前外部字幕路径: $path');
  }

  Future<void> _subtitlePersistence = Future<void>.value();

  Future<void> _persistExternalSubtitleSelection({
    required String videoPath,
    required String subtitlePath,
    required bool isActive,
    String? displayName,
    bool registerOnly = false,
  }) {
    final row = <String, dynamic>{
      'path': subtitlePath,
      if (displayName != null) 'name': displayName,
      'type': p.extension(subtitlePath).toLowerCase().replaceFirst('.', ''),
      'addTime': DateTime.now().millisecondsSinceEpoch,
      'isActive': isActive,
    };
    return _persistSubtitleRows(videoPath, [row], registerOnly: registerOnly);
  }

  Future<void> _persistSubtitleRows(
    String videoPath,
    List<Map<String, dynamic>> rows, {
    required bool registerOnly,
  }) {
    final active = registerOnly ? null : _activeExternalSubtitlePaths.toSet();
    final primary = _currentExternalSubtitlePath;
    return _subtitlePersistence = _subtitlePersistence.then((_) async {
      final available = [
        for (final row in rows)
          if (File(row['path'] as String).existsSync()) row,
      ];
      if (available.isEmpty) return;
      final saved = await SubtitleService().mergeExternalSubtitles(
        videoPath,
        available,
        activePaths: active,
        primaryPath: primary,
        registerOnly: registerOnly,
      );
      if (saved && !_disposed && _currentVideoPath == videoPath) {
        _externalTracksRevision.value++;
      }
    });
  }

  Future<String?> _lookupPersistedDisplayName({
    required String videoPath,
    required String subtitlePath,
  }) async {
    final registered =
        await RemoteSubtitleService.instance.lookupDisplayName(subtitlePath);
    if (registered != null) return registered;
    try {
      final saved =
          await SubtitleService().readExternalSubtitlePreferences(videoPath);
      return saved.subtitles
          .where((row) => row['path'] == subtitlePath)
          .firstOrNull?['name'] as String?;
    } catch (e) {
      debugPrint('SubtitleManager: 读取字幕显示名失败: $e');
      return null;
    }
  }

  bool get hasActiveNativeExternalSubtitle {
    final currentPath = _currentExternalSubtitlePath;
    return (currentPath != null &&
            !_shouldRenderExternalSubtitleInApp(currentPath)) ||
        _activeExternalSubtitlePaths
            .any((path) => !_shouldRenderExternalSubtitleInApp(path));
  }

  // 清空外部字幕状态，同时通知播放器关闭外挂轨道
  void _clearExternalSubtitleState({
    bool resetManualFlag = true,
    bool clearPlayer = true,
  }) {
    ++_subtitleLoadToken;
    // SRT/VTT only live in the app overlay. With no native external subtitle,
    // clearing this state must not unload media or disable embedded tracks.
    // resetPlayer clears again on idle and before reopening, while MDK may
    // still be stopping: changing its subtitle tracks then can strand the
    // decoder and make fvp's next prepare wait for Stopped forever.
    if (clearPlayer && hasActiveNativeExternalSubtitle) {
      try {
        if (_player.supportsExternalSubtitles) {
          _detachNativeExternalSubtitle();
        }
      } catch (e) {
        debugPrint('SubtitleManager: 清除播放器外部字幕失败: $e');
      }

      try {
        if (_player.activeSubtitleTracks.isNotEmpty) {
          _player.activeSubtitleTracks = [];
        }
      } catch (e) {
        debugPrint('SubtitleManager: 重置字幕轨道选择失败: $e');
      }
    }

    _currentExternalSubtitlePath = null;
    // 多挂 SRT/VTT 路径列表也要清——否则切到无外挂字幕的视频时
    // ExternalSubtitleOverlay 仍按旧路径渲染（"外挂轨道还在"）。
    _activeExternalSubtitlePaths.clear();
    _pathDisplayState.clear();

    final existing = _subtitleTrackInfo['external_subtitle'];
    if (existing is Map<String, dynamic>) {
      final updated = Map<String, dynamic>.from(existing);
      updated['isActive'] = false;
      updated['path'] = null;
      if (resetManualFlag) {
        updated['isManualSet'] = false;
      }
      _subtitleTrackInfo['external_subtitle'] = updated;
    }
  }

  /// 对外暴露的清理接口，供播放器切集或重置时调用
  void clearExternalSubtitle({bool notifyListenersToo = true}) {
    _clearExternalSubtitleState();
    if (notifyListenersToo) {
      onSubtitleTrackChanged();
      notifyListeners();
    }
    debugPrint('SubtitleManager: 外部字幕状态已重置');
  }

  // 设置外部字幕并更新路径
  void setExternalSubtitle(String path,
      {bool isManualSetting = false,
      String? displayName,
      bool preserveStack = false}) {
    if (path.isNotEmpty && !isVobSubPairComplete(path)) {
      onUserNotification?.call('VobSub 字幕需要同名 .sub 与 .idx 文件');
      return;
    }
    path = canonicalSubtitlePath(path);
    if (path.isNotEmpty && displayName != null) {
      registerPathDisplayName(path, displayName);
    }
    try {
      final loadToken = ++_subtitleLoadToken;
      final previousSubtitleTrackSignatures =
          _isMdkKernel() ? _snapshotCurrentSubtitleTrackSignatures() : null;
      // NEW: Check if player supports external subtitles.
      // SRT/VTT 走 App 内叠层渲染（与内核无关），不受此限制；仅占内核字幕轨的
      // ASS/SSA 等才需要内核支持外挂字幕。
      if (!_player.supportsExternalSubtitles &&
          path.isNotEmpty &&
          !_shouldRenderExternalSubtitleInApp(path)) {
        debugPrint('SubtitleManager: 当前播放器内核不支持加载外部字幕');
        onUserNotification?.call('当前播放器内核不支持加载外部字幕');
        return;
      }

      debugPrint('SubtitleManager: 设置外部字幕: $path, 手动设置: $isManualSetting');
      _erikaSubtitleTrace(
        'setExternalSubtitle token=$loadToken kernel=${_player.getPlayerKernelName()} '
        'path=${_describeSubtitlePath(path)} manual=$isManualSetting '
        'supportsExternal=${_player.supportsExternalSubtitles}',
      );

      // 如果字幕文件存在
      if (path.isNotEmpty && File(path).existsSync()) {
        final shouldRenderInApp = _shouldRenderExternalSubtitleInApp(path);
        if (shouldRenderInApp &&
            !preserveStack &&
            hasActiveNativeExternalSubtitle) {
          _clearExternalSubtitleState();
        }
        if (!shouldRenderInApp) _pendingNativeSubtitleDetach = null;
        _currentExternalSubtitlePath = path;
        if (shouldRenderInApp) {
          _activateAppRenderedExternalSubtitle(path);
        } else {
          _attachNativeSubtitle(path, loadToken, previousSubtitleTrackSignatures);
        }

        if (!preserveStack) _activeExternalSubtitlePaths.clear();
        if (!shouldRenderInApp) {
          _activeExternalSubtitlePaths.removeWhere((other) =>
              other != path && !_shouldRenderExternalSubtitleInApp(other));
        }
        if (!_activeExternalSubtitlePaths.contains(path)) {
          _activeExternalSubtitlePaths.add(path);
        }
        unawaited(_loadPathDisplayState(path));

        // 更新轨道信息（title 用登记的显示名；远程缓存文件名是哈希）
        updateSubtitleTrackInfo('external_subtitle', {
          'path': path,
          'title': displayNameForPath(path),
          'isActive': true,
          'isManualSet': isManualSetting, // 添加是否手动设置的标记
        });

        if (!shouldRenderInApp) unawaited(preloadSubtitleFile(path));

        // 如果是手动设置的或者是视频首次使用外部字幕，保存映射关系
        if (isManualSetting && _currentVideoPath != null) {
          saveVideoSubtitleMapping(_currentVideoPath!, path);
        }

        if (_currentVideoPath != null && _currentVideoPath!.isNotEmpty) {
          unawaited(
            _persistExternalSubtitleSelection(
              videoPath: _currentVideoPath!,
              subtitlePath: path,
              displayName: displayName ?? displayNameForPath(path),
              isActive: true,
            ),
          );
        }

        debugPrint('SubtitleManager: 外部字幕设置成功');
      } else if (path.isEmpty) {
        _clearExternalSubtitleState();
        debugPrint('SubtitleManager: 外部字幕已清除');
      } else {
        debugPrint('SubtitleManager: 字幕文件不存在: $path');
      }

      // 通知字幕轨道变化
      onSubtitleTrackChanged();
      notifyListeners();
    } catch (e) {
      debugPrint('设置外部字幕失败: $e');
    }
  }

  /// Unmount an active subtitle. Deleting an inactive menu candidate must
  /// leave the current native stream and any in-flight selection alone.
  Future<void> removeExternalSubtitleFromStack(String path) async {
    if (path.isEmpty) return;
    path = canonicalSubtitlePath(path);
    if (!_activeExternalSubtitlePaths.contains(path) &&
        _currentExternalSubtitlePath != path) return;

    if (!_shouldRenderExternalSubtitleInApp(path)) {
      final count = _player.mediaInfo.subtitle?.length ?? 0;
      await _replaceNativeSubtitle(
          count == 0 ? -1 : _lastSelectedEmbeddedTrackIndex.clamp(0, count - 1));
    } else {
      if (_isMediaKitKernel() &&
          !hasActiveNativeExternalSubtitle &&
          _activeExternalSubtitlePaths.every((active) => active == path)) {
        final token = _subtitleLoadToken;
        final sid = await _player.getLiveProperty('sid');
        if (token != _subtitleLoadToken) return;
        if (sid != null) await _player.removeNativeSubtitleSidecar(sid);
        if (token != _subtitleLoadToken) return;
      }
      _forgetExternalSubtitle(path);
      await _subtitlePersistence;
    }
  }

  void _detachNativeExternalSubtitle() {
    if (_isMediaKitKernel()) {
      _player.setMedia('', MediaType.subtitle);
      return;
    }
    if (_pendingNativeSubtitleDetach != null) return;
    // MDK has separate media for subtitles. Erika also removes the external
    // track IDs and selects "off" before its asynchronous detach completes.
    final detach = _player.setExternalSubtitleAsync('');
    _pendingNativeSubtitleDetach = detach;
    void complete() {
      if (identical(detach, _pendingNativeSubtitleDetach)) {
        _pendingNativeSubtitleDetach = null;
      }
    }
    unawaited(detach.then<void>((_) => complete(),
        onError: (Object error, StackTrace _) {
      complete();
      debugPrint('SubtitleManager: 清除播放器外部字幕失败: $error');
    }));
  }

  void _forgetExternalSubtitle(String path) {
    if (!_shouldRenderExternalSubtitleInApp(path)) ++_subtitleLoadToken;
    _activeExternalSubtitlePaths.remove(path);
    _pathDisplayState.remove(path);
    if (_currentExternalSubtitlePath == path) {
      _currentExternalSubtitlePath = _activeExternalSubtitlePaths.isEmpty
          ? null
          : _activeExternalSubtitlePaths.last;
    }
    final primary = _currentExternalSubtitlePath;
    updateSubtitleTrackInfo('external_subtitle', <String, dynamic>{
      'path': primary,
      'title': primary == null ? '' : displayNameForPath(primary),
      'isActive': primary != null,
      'isManualSet': true,
    });
    final videoPath = _currentVideoPath;
    if (videoPath != null) {
      _subtitlePersistence = _persistExternalSubtitleSelection(
        videoPath: videoPath,
        subtitlePath: path,
        isActive: false,
      ).then((_) => _updateVideoSubtitleMapping(
            videoPath,
            primary,
            onlyIfSelected: path,
          ));
    }
    onSubtitleTrackChanged();
    notifyListeners();
  }

  /// Add a choice to the menu without changing playback or the saved primary.
  Future<void> registerExternalSubtitleCandidate(String path,
      {String? displayName}) async {
    final videoPath = _currentVideoPath;
    if (videoPath == null || path.isEmpty || !isVobSubPairComplete(path))
      return;
    path = canonicalSubtitlePath(path);
    if (displayName != null) registerPathDisplayName(path, displayName);
    await _persistExternalSubtitleSelection(
      videoPath: videoPath,
      subtitlePath: path,
      isActive: false,
      displayName: displayName ?? displayNameForPath(path),
      registerOnly: true,
    );
  }

  /// Explicit user activation: app-rendered tracks stack; native tracks replace
  /// the previous native track while retaining all app-rendered tracks.
  Future<void> addExternalSubtitleToStack(String path,
      {String? displayName}) async {
    if (path.isEmpty || !isVobSubPairComplete(path)) return;
    path = canonicalSubtitlePath(path);
    final loadToken = _subtitleLoadToken;
    if (!await File(path).exists() || loadToken != _subtitleLoadToken) return;
    if (_activeExternalSubtitlePaths.contains(path)) return;
    _pathDisplayState.putIfAbsent(
        path,
        () => _defaultDisplayState(
            staggerDepth: _activeExternalSubtitlePaths.length));
    if (_shouldRenderExternalSubtitleInApp(path)) {
      if (displayName != null) registerPathDisplayName(path, displayName);
      _activeExternalSubtitlePaths.add(path);
      unawaited(_loadPathDisplayState(path));
      _activateAppRenderedExternalSubtitle(path);
      if (!_activeExternalSubtitlePaths
          .contains(_currentExternalSubtitlePath)) {
        _currentExternalSubtitlePath = path;
      }
      final primary = _currentExternalSubtitlePath!;
      updateSubtitleTrackInfo('external_subtitle', {
        'path': primary,
        'title': displayNameForPath(primary),
        'isActive': true,
        'isManualSet': true,
      });
      final video = _currentVideoPath;
      if (video != null) {
        await _persistExternalSubtitleSelection(
            videoPath: video,
            subtitlePath: path,
            isActive: true,
            displayName: displayName ?? displayNameForPath(path));
        if (loadToken != _subtitleLoadToken || _currentVideoPath != video) return;
        await saveVideoSubtitleMapping(video, primary);
      }
      if (loadToken != _subtitleLoadToken || _disposed) return;
      onSubtitleTrackChanged();
      notifyListeners();
    } else {
      setExternalSubtitle(path,
          isManualSetting: true, displayName: displayName, preserveStack: true);
      await _pendingExternalSubtitleLoad;
      await _subtitlePersistence;
    }
  }

  Future<void> activateEmbyExternalSubtitle(
    String path, {
    bool isManualSetting = false,
  }) async {
    // SRT/VTT（及 Windows ASS/SSA）走 App 内叠层渲染，与内核无关；
    // 统一复用主路径，避免 Erika 分支把 SRT 塞给原生内核导致播放异常
    if (_shouldRenderExternalSubtitleInApp(path)) {
      setExternalSubtitle(path, isManualSetting: isManualSetting);
      return;
    }
    if (_player.getPlayerKernelName() != 'Erika') {
      setExternalSubtitle(path, isManualSetting: isManualSetting);
      return;
    }

    final loadToken = ++_subtitleLoadToken;
    // SRT/VTT 走 App 内叠层渲染（与内核无关），不受内核外挂字幕能力限制
    if (!_player.supportsExternalSubtitles &&
        path.isNotEmpty &&
        !_shouldRenderExternalSubtitleInApp(path)) {
      throw StateError(
        'The current player does not support external subtitles.',
      );
    }
    if (path.isNotEmpty && !File(path).existsSync()) {
      throw FileSystemException('Subtitle file does not exist.', path);
    }

    await emby_tracks.activateEmbyExternalSubtitle(
      player: _player,
      subtitlePath: path,
    );
    if (loadToken != _subtitleLoadToken) return;

    if (path.isEmpty) {
      _clearExternalSubtitleState(clearPlayer: false);
    } else {
      _currentExternalSubtitlePath = path;
      updateSubtitleTrackInfo('external_subtitle', <String, dynamic>{
        'path': path,
        'title': displayNameForPath(path),
        'isActive': true,
        'isManualSet': isManualSetting,
      });
      unawaited(preloadSubtitleFile(path));
      if (isManualSetting && _currentVideoPath != null) {
        saveVideoSubtitleMapping(_currentVideoPath!, path);
      }
    }

    onSubtitleTrackChanged();
    notifyListeners();
  }

  bool _isMdkKernel() => _player.getPlayerKernelName() == 'MDK';
  bool _isMediaKitKernel() => _player.getPlayerKernelName() == 'Media Kit';
  bool _shouldFixExternalSubtitleEncoding() =>
      !kIsWeb && (_isMdkKernel() || _isMediaKitKernel());
  bool _shouldRenderExternalSubtitleInApp(String path) {
    if (kIsWeb) return false;

    final extension = p.extension(path).toLowerCase();
    // SRT/VTT 无特效，全平台 App 内叠层渲染（与内核无关）：
    // 不占内核字幕轨 -> 可与 mkv 内嵌轨共存、可热切换、可拖动
    if (extension == '.srt' || extension == '.vtt') return true;
    // ASS/SSA：libmpv(Media Kit)、MDK、Erika 内核走内核轨由 libass 渲染，
    // 保留特效样式（滚动/卡拉OK/渐变等，adapter 已设 sub-ass-override=no）。
    // 其他内核走 App 叠层纯文本保证可显示。
    if (extension == '.ass' || extension == '.ssa') {
      try {
        final kernel = _player.getPlayerKernelName();
        return kernel != 'Media Kit' && kernel != 'MDK' && kernel != 'Erika';
      } catch (_) {
        return true;
      }
    }
    return false;
  }

  void _activateAppRenderedExternalSubtitle(String path) {
    _pendingExternalSubtitleLoad = preloadSubtitleFile(path);
    debugPrint('SubtitleManager: 使用应用内叠层渲染外挂字幕: $path');
  }

  /// Select or disable an embedded track, preserving app-rendered overlays.
  Future<void> selectEmbeddedSubtitleTrack(int trackIndex) async {
    if (trackIndex < 0 &&
        hasActiveNativeExternalSubtitle &&
        _pendingNativeSubtitleDetach == null) return;
    await _replaceNativeSubtitle(trackIndex);
  }

  Future<void> disableAllSubtitles() =>
      _replaceNativeSubtitle(-1, clearExternal: true);

  Future<void> _replaceNativeSubtitle(int trackIndex,
      {bool clearExternal = false}) async {
    final player = _player;
    final current = _currentExternalSubtitlePath;
    final nativePaths = {
      ..._activeExternalSubtitlePaths,
      if (current != null) current,
    }.where((path) => !_shouldRenderExternalSubtitleInApp(path)).toList();
    // mpv switches sid directly. Other backends must release their external
    // subtitle before an embedded selection is effective.
    if (nativePaths.isNotEmpty && !_isMediaKitKernel()) {
      _detachNativeExternalSubtitle();
    }
    final detach = _pendingNativeSubtitleDetach;
    if (detach != null) {
      final token = ++_subtitleLoadToken;
      await detach;
      if (token != _subtitleLoadToken || !identical(player, _player)) return;
    }
    player.activeSubtitleTracks = trackIndex < 0 ? [] : [trackIndex];
    if (trackIndex >= 0) _lastSelectedEmbeddedTrackIndex = trackIndex;
    if (clearExternal) {
      _clearExternalSubtitleState(clearPlayer: false);
      final videoPath = _currentVideoPath;
      if (videoPath != null && videoPath.isNotEmpty) {
        _subtitlePersistence = _subtitlePersistence.then((_) async {
          final service = SubtitleService();
          await service.setExternalSubtitleActive(videoPath, -1, false);
          if (current != null) {
            await _updateVideoSubtitleMapping(
              videoPath,
              null,
              onlyIfSelected: current,
            );
          }
        });
      }
    } else {
      for (final path in nativePaths) {
        _forgetExternalSubtitle(path);
      }
    }
    onSubtitleTrackChanged();
    notifyListeners();
    await _subtitlePersistence;
  }

  /// 该外挂字幕是否走 App 叠层渲染（false = 内核轨，如 libmpv 的 ASS/SSA）
  bool externalSubtitleRenderedInApp(String path) =>
      _shouldRenderExternalSubtitleInApp(path);

  /// Whether the currently active external subtitle is a kernel-track
  /// ASS/SSA (rendered by libass with script styles under libmpv).
  ///
  /// The whole-block embedded subtitle mode must step aside for it: writing
  /// sub-visibility=no stops libass rendering and sub-text only exposes
  /// plain text, which strips the script's positioning and colors (colored
  /// \pos annotations collapse into white centered text).
  bool isKernelRenderedExternalAssActive() {
    bool isNativeAss(String path) {
      if (_shouldRenderExternalSubtitleInApp(path)) return false;
      final ext = p.extension(path).toLowerCase();
      return ext == '.ass' || ext == '.ssa';
    }

    // In an ASS + SRT stack the last/primary path may be the app overlay;
    // the ASS still owns the native track and must retain libass rendering.
    if (_activeExternalSubtitlePaths.any(isNativeAss)) return true;
    final path = getActiveExternalSubtitlePath();
    return path != null && path.isNotEmpty && isNativeAss(path);
  }

  bool shouldRenderCurrentExternalSubtitleInApp() {
    // 多字幕分块渲染：以激活路径集合为准——取消其中一条不能让
    // 其他仍在叠加的字幕块跟着消失（旧实现读单条当前路径）。
    if (_activeExternalSubtitlePaths.any(_shouldRenderExternalSubtitleInApp)) {
      return true;
    }
    // 旧单路径回退（集合为空时保持旧行为：无激活则隐藏）
    final path = getActiveExternalSubtitlePath();
    if (path == null || path.isEmpty) {
      return false;
    }

    return _shouldRenderExternalSubtitleInApp(path);
  }

  String getCurrentExternalSubtitleTextAt(int positionMs) {
    final single = getActiveExternalSubtitlePath();
    if (single == null || single.isEmpty) return '';
    final paths = _activeExternalSubtitlePaths.isNotEmpty
        ? _activeExternalSubtitlePaths
        : <String>[single];
    final merged = <String>[];
    for (final path in paths) {
      if (!_shouldRenderExternalSubtitleInApp(path)) continue;
      final text = _textAtPath(path, positionMs);
      if (text.isNotEmpty && !merged.contains(text)) merged.add(text);
    }
    return merged.join('\n');
  }

  String _textAtPath(String path, int positionMs) {
    if (!_shouldRenderExternalSubtitleInApp(path)) return '';

    final cached = _subtitleCache[path];
    if (cached == null) {
      unawaited(preloadSubtitleFile(path));
      return '';
    }

    return cached.timeline.textAt(positionMs);
  }

  List<String> _snapshotCurrentSubtitleTrackSignatures() {
    final tracks = _player.mediaInfo.subtitle;
    if (tracks == null || tracks.isEmpty) {
      return const [];
    }

    return tracks.map(_buildSubtitleTrackSignature).toList();
  }

  String _buildSubtitleTrackSignature(PlayerSubtitleStreamInfo track) {
    final raw = track.rawRepresentation.trim();
    if (raw.isNotEmpty) {
      return raw;
    }

    final title = track.title?.trim() ?? '';
    final language = track.language?.trim() ?? '';
    return '$title|$language';
  }

  void _attachNativeSubtitle(
    String path,
    int loadToken,
    List<String>? previousTrackSignatures,
  ) {
    // MDK / Media Kit cannot reliably consume UTF-16 subtitles directly.
    if (_shouldFixExternalSubtitleEncoding()) {
      _pendingExternalSubtitleLoad = _loadExternalSubtitleWithEncodingFix(
        path,
        loadToken,
        previousSubtitleTrackSignatures: previousTrackSignatures,
      );
    } else {
      _pendingExternalSubtitleLoad = Future<void>.value();
      _loadExternalSubtitleIntoPlayer(
        path,
        loadToken,
        previousSubtitleTrackSignatures: previousTrackSignatures,
      );
    }
  }

  void _loadExternalSubtitleIntoPlayer(
    String path,
    int loadToken, {
    List<String>? previousSubtitleTrackSignatures,
  }) {
    _erikaSubtitleTrace(
      'loadExternalSubtitleIntoPlayer token=$loadToken '
      'kernel=${_player.getPlayerKernelName()} path=${_describeSubtitlePath(path)}',
    );
    if (_isMdkKernel()) {
      try {
        _player.setProperty('subtitle', '1');
        _player.activeSubtitleTracks = [];
      } catch (e) {
        debugPrint('SubtitleManager: MDK 清理旧字幕轨失败: $e');
      }
    }

    _player.setMedia(path, MediaType.subtitle);
    // libmpv 内核轨：挂载后应用持久化的全局字幕位置（sub-pos），
    // 否则内核 ASS 用 mpv 默认位置，滑块设置的 0-100 不生效。
    if (_player.getPlayerKernelName() == 'Media Kit') {
      try {
        _player.setProperty(
            'sub-pos', globalPositionSeed.round().clamp(0, 100).toString());
      } catch (e) {
        debugPrint('SubtitleManager: 内核字幕初始位置应用失败: $e');
      }
    }
    _erikaSubtitleTrace(
      'loadExternalSubtitleIntoPlayer setMedia returned token=$loadToken '
      'active=${_player.activeSubtitleTracks} '
      'subtitle_count=${_player.mediaInfo.subtitle?.length ?? 0}',
    );

    if (_isMdkKernel()) {
      unawaited(
        _ensureMdkExternalSubtitleVisible(
          subtitlePath: path,
          loadToken: loadToken,
        ),
      );
      unawaited(
        _activateMdkExternalSubtitleTrack(
          subtitlePath: path,
          loadToken: loadToken,
          previousSubtitleTrackSignatures:
              previousSubtitleTrackSignatures ?? const [],
        ),
      );
    }
  }

  Future<void> _ensureMdkExternalSubtitleVisible({
    required String subtitlePath,
    required int loadToken,
  }) async {
    if (!_isMdkKernel()) return;

    for (var attempt = 0; attempt < _mdkVisibilityRetryAttempts; attempt++) {
      await Future.delayed(_mdkSubtitleRetryInterval);

      if (loadToken != _subtitleLoadToken) return;
      if (_currentExternalSubtitlePath != subtitlePath) return;

      try {
        _player.setProperty('subtitle', '1');
        _player.activeSubtitleTracks = [0];
        debugPrint(
          'SubtitleManager: MDK 已请求显示外挂字幕，attempt=$attempt active=${_player.activeSubtitleTracks}',
        );
      } catch (e) {
        debugPrint('SubtitleManager: MDK 请求显示外挂字幕失败: $e');
      }
    }
  }

  Future<void> _activateMdkExternalSubtitleTrack({
    required String subtitlePath,
    required int loadToken,
    required List<String> previousSubtitleTrackSignatures,
  }) async {
    if (!_isMdkKernel()) return;

    final subtitleName = p.basenameWithoutExtension(subtitlePath).toLowerCase();
    final previousTrackSet = previousSubtitleTrackSignatures.toSet();

    for (var attempt = 0;
        attempt < _mdkTrackActivationRetryAttempts;
        attempt++) {
      await Future.delayed(_mdkSubtitleRetryInterval);

      if (loadToken != _subtitleLoadToken) return;
      if (_currentExternalSubtitlePath != subtitlePath) return;

      final currentTracks = _player.mediaInfo.subtitle;
      if (currentTracks == null || currentTracks.isEmpty) {
        continue;
      }

      int? targetIndex;
      for (var i = 0; i < currentTracks.length; i++) {
        final signature = _buildSubtitleTrackSignature(currentTracks[i]);
        if (!previousTrackSet.contains(signature)) {
          targetIndex = i;
          break;
        }
      }

      if (targetIndex == null) {
        final matchedIndex = currentTracks.indexWhere((track) {
          final title = track.title?.toLowerCase() ?? '';
          final raw = track.rawRepresentation.toLowerCase();
          return title.contains(subtitleName) || raw.contains(subtitleName);
        });
        if (matchedIndex >= 0) {
          targetIndex = matchedIndex;
        }
      }

      if (targetIndex == null &&
          currentTracks.length > previousSubtitleTrackSignatures.length) {
        targetIndex = currentTracks.length - 1;
      }

      if (targetIndex == null && currentTracks.length == 1) {
        targetIndex = 0;
      }

      if (targetIndex == null) {
        continue;
      }

      try {
        _player.setProperty('subtitle', '1');
        _player.activeSubtitleTracks = [targetIndex];
        debugPrint(
          'SubtitleManager: MDK 外部字幕轨已激活，索引: $targetIndex, 字幕: $subtitlePath',
        );
        return;
      } catch (e) {
        debugPrint('SubtitleManager: MDK 激活外部字幕轨失败: $e');
      }
    }

    debugPrint('SubtitleManager: MDK 外部字幕轨激活超时: $subtitlePath');
  }

  Future<void> _loadExternalSubtitleWithEncodingFix(
    String sourcePath,
    int loadToken, {
    List<String>? previousSubtitleTrackSignatures,
  }) async {
    try {
      if (kIsWeb) return;

      final extension = p.extension(sourcePath).toLowerCase();
      if (extension == '.sup' || extension == '.idx') {
        if (loadToken != _subtitleLoadToken) return;
        if (_currentExternalSubtitlePath != sourcePath) return;
        _loadExternalSubtitleIntoPlayer(
          sourcePath,
          loadToken,
          previousSubtitleTrackSignatures: previousSubtitleTrackSignatures,
        );
        return;
      }

      final decoded = await SubtitleParser.decodeSubtitleFile(
        sourcePath,
        allowUnknownFormat: true,
      );
      if (decoded == null) {
        if (extension == '.sub') {
          final idxPath = p.setExtension(sourcePath, '.idx');
          final idxFile = File(idxPath);
          if (await idxFile.exists()) {
            if (loadToken != _subtitleLoadToken) return;
            if (_currentExternalSubtitlePath != sourcePath) return;
            _loadExternalSubtitleIntoPlayer(
              idxPath,
              loadToken,
              previousSubtitleTrackSignatures: previousSubtitleTrackSignatures,
            );
            debugPrint('SubtitleManager: 检测到VobSub，改用IDX加载字幕: $idxPath');
            return;
          }
        }
        // 解码失败且无 IDX 配对，回退直接加载原文件（避免完全无字幕）
        if (loadToken != _subtitleLoadToken) return;
        if (_currentExternalSubtitlePath != sourcePath) return;
        _loadExternalSubtitleIntoPlayer(
          sourcePath,
          loadToken,
          previousSubtitleTrackSignatures: previousSubtitleTrackSignatures,
        );
        return;
      }

      final encoding = decoded.encoding.toLowerCase();
      final preview = _extractSubtitlePreview(decoded.text);
      final format = SubtitleParser.detectFormat(decoded.text, sourcePath);
      debugPrint(
        'SubtitleManager: 检测到字幕编码: ${decoded.encoding}, 格式: $format, 预览: $preview',
      );
      if (encoding.startsWith('utf-8')) {
        if (loadToken != _subtitleLoadToken) return;
        if (_currentExternalSubtitlePath != sourcePath) return;
        _loadExternalSubtitleIntoPlayer(
          sourcePath,
          loadToken,
          previousSubtitleTrackSignatures: previousSubtitleTrackSignatures,
        );
        return;
      }

      final file = File(sourcePath);
      if (!await file.exists()) return;
      final stat = await file.stat();
      if (stat.size <= 0) return;

      final cacheDir = await _getSubtitleCacheDirectory();
      const cacheVersion = 'v2';
      final cacheKey =
          '$cacheVersion|$sourcePath|${stat.modified.millisecondsSinceEpoch}|${stat.size}|${decoded.encoding}';
      final hash = sha1.convert(utf8.encode(cacheKey)).toString();
      final targetExtension = _resolveSubtitleExtension(format, extension);
      final targetPath = p.join(cacheDir.path, '$hash$targetExtension');

      final targetFile = File(targetPath);
      if (!await targetFile.exists()) {
        await targetFile.writeAsString(decoded.text, encoding: utf8);
      }

      if (loadToken != _subtitleLoadToken) return;
      if (_currentExternalSubtitlePath != sourcePath) return;

      _loadExternalSubtitleIntoPlayer(
        targetPath,
        loadToken,
        previousSubtitleTrackSignatures: previousSubtitleTrackSignatures,
      );
      debugPrint('SubtitleManager: 已转换字幕编码并重新加载: $targetPath');
    } catch (e) {
      debugPrint('SubtitleManager: 转换字幕编码失败: $e');
    }
  }

  Future<Directory> _getSubtitleCacheDirectory() async {
    final baseDir = await StorageService.getAppStorageDirectory();
    final cacheDir = Directory(p.join(baseDir.path, 'subtitle_transcoded'));
    if (!await cacheDir.exists()) {
      await cacheDir.create(recursive: true);
    }
    return cacheDir;
  }

  String _resolveSubtitleExtension(
    SubtitleFormat format,
    String originalExtension,
  ) {
    if (format == SubtitleFormat.ass) return '.ass';
    if (format == SubtitleFormat.srt) return '.srt';
    if (format == SubtitleFormat.vtt) return '.vtt';
    if (format == SubtitleFormat.subViewer) return '.sub';
    if (format == SubtitleFormat.microdvd) return '.sub';
    if (originalExtension.isNotEmpty) return originalExtension;
    return '.sub';
  }

  String _extractSubtitlePreview(String text) {
    final lines = LineSplitter.split(text);
    String? firstNonEmpty;

    for (final line in lines) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      firstNonEmpty ??= trimmed;
      if (_containsCjk(trimmed)) {
        return _trimPreview(trimmed);
      }
    }

    if (firstNonEmpty == null) return '';
    return _trimPreview(firstNonEmpty);
  }

  bool _containsCjk(String text) {
    for (final rune in text.runes) {
      if ((rune >= 0x4E00 && rune <= 0x9FFF) ||
          (rune >= 0x3400 && rune <= 0x4DBF) ||
          (rune >= 0xF900 && rune <= 0xFAFF) ||
          (rune >= 0x3040 && rune <= 0x30FF) ||
          (rune >= 0xAC00 && rune <= 0xD7AF)) {
        return true;
      }
    }
    return false;
  }

  String _trimPreview(String text) {
    final cleaned = text.replaceAll('\n', ' ').trim();
    if (cleaned.length <= _subtitlePreviewMaxChars) return cleaned;
    return '${cleaned.substring(0, _subtitlePreviewMaxChars)}...';
  }

  // 强制设置外部字幕（手动操作）
  void forceSetExternalSubtitle(String path) {
    // 调用setExternalSubtitle，并标记为手动设置
    setExternalSubtitle(path, isManualSetting: true);
  }

  // 自动检测并加载同名字幕文件
  // Text overlays have a real completion signal. The native ASS and bitmap
  // paths still need to allow the decoder to attach and publish its tracks.
  Future<void> _awaitAutoLoad(String path) =>
      _shouldRenderExternalSubtitleInApp(path)
          ? _pendingExternalSubtitleLoad
          : Future<void>.delayed(_autoLoadStateSettleDelay);

  /// Playback only needs the selected track to be ready. Explicit refreshes
  /// may also wait for all matching alternatives to appear in the menu.
  Future<void> autoDetectAndLoadSubtitle(
    String videoPath, {
    bool waitForCandidates = true,
  }) async {
    if (kIsWeb) {
      debugPrint('SubtitleManager: Web平台跳过自动检测字幕文件');
      return;
    }
    if (MediaSourceUtils.isContentUri(videoPath)) {
      return;
    }
    var detectionToken = _subtitleLoadToken;
    bool isCurrent() =>
        _currentVideoPath == videoPath && detectionToken == _subtitleLoadToken;
    if (!isCurrent()) return;
    final nextLoader = nextSubtitleLoader;
    if (nextLoader != null && await nextLoader(videoPath)) return;
    if (!isCurrent()) return;

    final remote =
        RemoteSubtitleService.instance.isPotentialRemoteVideoPath(videoPath);
    late final SubtitleLanguagePreference language;
    Future<List<LocalSubtitleCandidate>> nearby() async {
      if (remote || !await File(videoPath).exists() || !isCurrent()) {
        return const [];
      }
      try {
        return await localSubtitleCandidates(videoPath);
      } on FileSystemException catch (e) {
        debugPrint('SubtitleManager: 目录搜索错误: $e');
        return const [];
      }
    }

    // A saved bitmap can need a replacement and menu entries from the
    // same listing. Defer the lookup until after loading a saved text track.
    Future<List<LocalSubtitleCandidate>>? pending;
    Future<List<LocalSubtitleCandidate>> local() => pending ??= nearby();

    try {
      debugPrint('SubtitleManager: 自动检测字幕文件...');
      final prefs = await SharedPreferences.getInstance();
      final mode = prefs.get(SettingsKeys.appLanguageMode);
      language = SubtitleLanguagePreference(
        traditional: AppLocaleUtils.prefersTraditionalChinese(
            mode is String ? mode : 'auto'),
      );

      // 首先检查是否有保存的字幕路径
      String? savedSubtitlePath = await getVideoSubtitlePath(videoPath);
      if (!isCurrent()) return;
      if (savedSubtitlePath != null && savedSubtitlePath.isNotEmpty) {
        // 恢复持久化时登记的显示名（缓存文件名是哈希，不能用 basename）
        var savedDisplayName = await _lookupPersistedDisplayName(
          videoPath: videoPath,
          subtitlePath: savedSubtitlePath,
        );

        // 用户要求：VobSub（.sub/.idx）不作为自动恢复的主字幕——位图字幕
        // 内存重、日文为主。保存的映射是 sub/idx 时改选候选中的文本字幕
        // 优先选择与界面简繁偏好一致的文字字幕，保留位图字幕供手动选择。
        final savedExt = p.extension(savedSubtitlePath).toLowerCase();
        if (isVobSubBinaryFile(savedSubtitlePath) || savedExt == '.idx') {
          debugPrint('SubtitleManager: 保存的字幕是 VobSub($savedExt)，改选文本字幕为主');
          final candidates = await local();
          if (!isCurrent()) return;
          final replacement = _preferredLocalText(candidates, language)?.path;
          if (replacement != null) {
            debugPrint('SubtitleManager: VobSub 主字幕替换为: $replacement');
            saveVideoSubtitleMapping(videoPath, replacement);
            savedSubtitlePath = replacement;
            savedDisplayName = p.basename(replacement);
          }
        }
        debugPrint('SubtitleManager: 找到保存的字幕映射: $savedSubtitlePath');

        // 检查字幕文件是否存在
        final subtitleFile = File(savedSubtitlePath);
        if (await subtitleFile.exists() &&
            isVobSubPairComplete(savedSubtitlePath)) {
          debugPrint('SubtitleManager: 加载上次使用的外部字幕: $savedSubtitlePath');

          // 等待一段时间确保播放器准备好
          if (!_shouldRenderExternalSubtitleInApp(savedSubtitlePath)) {
            await Future<void>.delayed(_autoLoadPlayerReadyDelay);
          }

          if (!isCurrent()) return;
          // 设置外部字幕（标记为手动设置，因为这是用户曾经手动选择过的）
          setExternalSubtitle(savedSubtitlePath,
              isManualSetting: true, displayName: savedDisplayName);
          detectionToken = _subtitleLoadToken;

          // Restore the menu choices without activating additional subtitles.
          if (remote) {
            final alternatives = _pendingSubtitleCandidates =
                _registerRemoteCandidates(videoPath, savedSubtitlePath);
            if (waitForCandidates) await alternatives;
          } else {
            final candidates = await local();
            if (!isCurrent()) return;
            await _registerLocalCandidates(candidates, savedSubtitlePath);
          }

          // 设置完成后强制刷新状态
          if (!isCurrent()) return;
          await _awaitAutoLoad(savedSubtitlePath);
          await _subtitlePersistence;

          if (!isCurrent()) return;
          // 触发自动加载字幕回调
          if (onExternalSubtitleAutoLoaded != null) {
            final fileName = p.basename(savedSubtitlePath);
            onExternalSubtitleAutoLoaded!(savedSubtitlePath, fileName);
          }

          if (remote && p.basename(p.dirname(savedSubtitlePath)) == 'remote_subtitles' &&
              isCurrent()) {
            _pendingRemoteFonts = _applyRemoteSubtitleFonts(
              videoPath, savedSubtitlePath, _pendingSubtitleCandidates,
            );
          }

          return;
        } else {
          debugPrint('SubtitleManager: 保存的字幕文件不存在，尝试寻找新的字幕文件');
        }
      }

      // 远程媒体库字幕（含弹弹play远程流）
      if (remote) {
        try {
          final candidates = await RemoteSubtitleService.instance
              .listCandidatesForVideo(videoPath);
          if (candidates.isNotEmpty) {
            final resolvedMatchPath = RemoteSubtitleService.instance
                .resolveVideoPathForMatching(videoPath);
            final matchPath =
                resolvedMatchPath.isNotEmpty ? resolvedMatchPath : videoPath;
            if (!isCurrent()) return;
            final matching = candidates
                .where((c) => _remoteCandidateMatchesVideo(matchPath, c))
                .toList();
            if (matching.isEmpty) return;
            final selected =
                _pickRemoteSubtitleCandidate(matching, matchPath, language);
            final cachedPath =
                await RemoteSubtitleService.instance.ensureSubtitleCached(
              selected,
              allCandidates: candidates,
            );
            if (!_shouldRenderExternalSubtitleInApp(cachedPath)) {
              await Future<void>.delayed(_autoLoadPlayerReadyDelay);
            }

            // 设置外部字幕（不标记为手动设置，因为是自动检测的）
            if (!isCurrent()) return;
            setExternalSubtitle(cachedPath,
                isManualSetting: false, displayName: selected.name);
            detectionToken = _subtitleLoadToken;
            await Future.wait([
              _subtitlePersistence,
              saveVideoSubtitleMapping(videoPath, cachedPath),
            ]);
            if (!isCurrent()) return;

            final alternatives = _pendingSubtitleCandidates =
                _registerRemoteCandidates(
              videoPath,
              cachedPath,
              known: candidates,
              selected: selected,
            );
            if (waitForCandidates) await alternatives;

            // 设置完成后强制刷新状态
            if (!isCurrent()) return;
            await _awaitAutoLoad(cachedPath);

            if (!isCurrent()) return;
            // 触发自动加载字幕回调
            if (onExternalSubtitleAutoLoaded != null) {
              onExternalSubtitleAutoLoaded!(cachedPath, selected.name);
            }

            if (isCurrent()) {
              _pendingRemoteFonts = _applyRemoteSubtitleFonts(
                videoPath, cachedPath, alternatives,
              );
            }

            return;
          } else {
            debugPrint('SubtitleManager: 远程目录未找到字幕文件');
          }
        } catch (e) {
          debugPrint('SubtitleManager: 远程字幕检测失败: $e');
        }

        final streamUri = Uri.tryParse(videoPath);
        final scheme = streamUri?.scheme.toLowerCase();
        if (scheme == 'http' ||
            scheme == 'https' ||
            MediaSourceUtils.isNewWebDavPath(videoPath) ||
            MediaSourceUtils.isNewSmbPath(videoPath)) {
          debugPrint('SubtitleManager: 远程流字幕检测结束，跳过本地文件系统检测');
          return;
        }
      }

      // 需求：即使存在内嵌字幕，也应优先尝试自动加载外挂字幕。

      if (!isCurrent()) return;
      final candidates = await local();
      if (!isCurrent() || candidates.isEmpty) return;
      await _autoLoadLocalSubtitleGroup(videoPath, candidates, language);
    } catch (e) {
      debugPrint('SubtitleManager: 自动检测字幕文件失败: $e');
    }
  }

  LocalSubtitleCandidate? _preferredLocalText(
    List<LocalSubtitleCandidate> candidates,
    SubtitleLanguagePreference preference,
  ) {
    LocalSubtitleCandidate? best;
    int? high;
    for (final item in candidates) {
      if (item.score < minReliableLocalSubtitleMatchScore) continue;
      final extension = p.extension(item.path).toLowerCase();
      if (extension == '.idx' || extension == '.sup') continue;
      final language = subtitleLanguage(p.basename(item.path));
      final score = item.score + preference.score(language);
      if (high == null || score > high) {
        best = item;
        high = score;
      }
    }
    return best;
  }

  /// 本地自动加载最佳一条，其余匹配候选保存在菜单中供手动选择。
  Future<void> _autoLoadLocalSubtitleGroup(
    String videoPath,
    List<LocalSubtitleCandidate> scored,
    SubtitleLanguagePreference language,
  ) async {
    final detectionToken = _subtitleLoadToken;
    bool isCurrent() =>
        _currentVideoPath == videoPath && detectionToken == _subtitleLoadToken;
    final best = _preferredLocalText(scored, language) ?? scored.first;
    if (best.score < minReliableLocalSubtitleMatchScore) {
      debugPrint('SubtitleManager: 没有找到足够可靠的本地字幕匹配结果');
      return;
    }

    // 等待一段时间确保播放器准备好
    if (!_shouldRenderExternalSubtitleInApp(best.path)) {
      await Future<void>.delayed(_autoLoadPlayerReadyDelay);
    }

    if (!isCurrent()) return;
    // 设置外部字幕（不标记为手动设置，因为是自动检测的）
    setExternalSubtitle(best.path, isManualSetting: false);
    final activeToken = _subtitleLoadToken;

    // setExternalSubtitle has already queued the active track selection.
    await Future.wait([
      _subtitlePersistence,
      saveVideoSubtitleMapping(videoPath, best.path),
    ]);

    if (_currentVideoPath != videoPath || activeToken != _subtitleLoadToken) {
      return;
    }
    await _registerLocalCandidates(scored, best.path);

    // 设置完成后强制刷新状态
    if (_currentVideoPath != videoPath || activeToken != _subtitleLoadToken) {
      return;
    }
    await _awaitAutoLoad(best.path);

    if (_currentVideoPath != videoPath || activeToken != _subtitleLoadToken)
      return;
    // 触发自动加载字幕回调
    if (onExternalSubtitleAutoLoaded != null) {
      final fileName = p.basename(best.path);
      onExternalSubtitleAutoLoaded!(best.path, fileName);
    }
  }

  Future<void> _registerLocalCandidates(
    List<LocalSubtitleCandidate> candidates,
    String active,
  ) async {
    final video = _currentVideoPath;
    if (_disposed || video == null) return;
    final rows = <Map<String, dynamic>>[];
    for (final candidate in candidates) {
      final path = candidate.path;
      if (path == active || _activeExternalSubtitlePaths.contains(path)) continue;
      // The directory index already validated and canonicalized VobSub pairs.
      final name = p.basename(path);
      registerPathDisplayName(path, name);
      rows.add({
        'path': path,
        'name': name,
        'type': p.extension(path).substring(1).toLowerCase(),
        'addTime': DateTime.now().millisecondsSinceEpoch,
        'isActive': false,
      });
    }
    if (rows.isNotEmpty) {
      await _persistSubtitleRows(video, rows, registerOnly: true);
    }
  }

  Future<void> _registerRemoteCandidates(
    String videoPath,
    String active, {
    List<RemoteSubtitleCandidate>? known,
    RemoteSubtitleCandidate? selected,
  }) async {
    final token = _subtitleLoadToken;
    bool isCurrent() =>
        _currentVideoPath == videoPath && token == _subtitleLoadToken;
    final service = RemoteSubtitleService.instance;
    try {
      final candidates = known ?? await service.listCandidatesForVideo(videoPath);
      final registered = {active, ..._activeExternalSubtitlePaths};
      for (final candidate in candidates) {
        if (!isCurrent()) return;
        if (identical(candidate, selected) ||
            !_remoteCandidateMatchesVideo(videoPath, candidate)) continue;
        try {
          final path = await service.ensureSubtitleCached(
            candidate,
            allCandidates: candidates,
          );
          if (!isCurrent()) return;
          if (!registered.add(path)) continue;
          await registerExternalSubtitleCandidate(path, displayName: candidate.name);
        } catch (e) {
          debugPrint('SubtitleManager: 恢复候选字幕 ${candidate.name} 失败: $e');
        }
      }
    } catch (e) {
      debugPrint('SubtitleManager: 恢复时收集字幕候选失败: $e');
    }
  }

  bool _remoteCandidateMatchesVideo(
      String videoPath, RemoteSubtitleCandidate candidate) {
    // These endpoints identify a video by ID, not by its filename. Use their
    // per-video metadata rather than matching the literal "stream"/hash name.
    if (candidate is DandanplayRemoteSubtitleCandidate) return true;
    final uri = Uri.tryParse(videoPath);
    if (candidate is SharedRemoteSubtitleCandidate &&
        uri != null &&
        RegExp(r'/api/media/local/share/episodes/[^/]+/stream$')
            .hasMatch(uri.path)) {
      return candidate.isLikelyMatch;
    }
    return _candidateMatchesVideo(videoPath, candidate.name);
  }

  bool _candidateMatchesVideo(String videoPath, String subtitleName) {
    final resolved =
        RemoteSubtitleService.instance.resolveVideoPathForMatching(videoPath);
    final path = resolved.isEmpty ? videoPath : resolved;
    final uri = Uri.tryParse(path);
    final name = uri != null && uri.hasScheme && uri.pathSegments.isNotEmpty
        ? uri.pathSegments.last
        : p.basename(path);
    return subtitleMatchesVideo(p.basenameWithoutExtension(name),
        p.basenameWithoutExtension(subtitleName));
  }

  RemoteSubtitleCandidate _pickRemoteSubtitleCandidate(
    List<RemoteSubtitleCandidate> candidates,
    String videoPath,
    SubtitleLanguagePreference preference,
  ) {
    String? baseName;
    try {
      final uri = Uri.tryParse(videoPath);
      if (uri != null && uri.pathSegments.isNotEmpty) {
        baseName = p.basenameWithoutExtension(uri.pathSegments.last);
      }
    } catch (_) {}

    int scoreCandidate(RemoteSubtitleCandidate candidate) {
      final ext = candidate.extension.toLowerCase();
      int score = switch (ext) {
        '.ass' => 40,
        '.ssa' => 35,
        '.srt' => 30,
        '.vtt' => 28,
        '.sub' => 25,
        '.sup' => 10,
        '.idx' => 20,
        _ => 0,
      };

      if (ext != '.sup' && ext != '.idx' && ext != '.sub') {
        score += preference.score(subtitleLanguage(candidate.name));
      }
      if (baseName != null && baseName.isNotEmpty) {
        final lowerName = candidate.name.toLowerCase();
        if (lowerName.contains(baseName.toLowerCase())) {
          score += 15;
        }
      }

      if (candidate is SharedRemoteSubtitleCandidate &&
          candidate.isLikelyMatch) {
        score += 25;
      }
      return score;
    }

    final sorted = List<RemoteSubtitleCandidate>.from(candidates)
      ..sort((a, b) {
        final scoreCompare = scoreCandidate(b).compareTo(scoreCandidate(a));
        if (scoreCompare != 0) return scoreCompare;
        return a.name.compareTo(b.name);
      });

    return sorted.first;
  }

  // 获取语言名称
  String getLanguageName(String language) {
    final mapped = getSubtitleLanguageName(language);
    debugPrint('SubtitleManager: getLanguageName "$language" -> "$mapped"');
    return mapped;
  }

  // 更新指定的字幕轨道信息
  void updateEmbeddedSubtitleTrack(int trackIndex) {
    if (_player.mediaInfo.subtitle == null ||
        trackIndex >= _player.mediaInfo.subtitle!.length) {
      return;
    }

    final playerSubInfo = _player.mediaInfo.subtitle![trackIndex];
    _lastSelectedEmbeddedTrackIndex = trackIndex;
    debugPrint(
      'SubtitleManager: updateEmbeddedSubtitleTrack - Called for trackIndex: $trackIndex',
    );
    debugPrint(
      '  - playerSubInfo.title (from Adapter): "${playerSubInfo.title}"',
    );
    debugPrint(
      '  - playerSubInfo.language (from Adapter): "${playerSubInfo.language}"',
    );
    debugPrint(
      '  - playerSubInfo.metadata (from Adapter): ${playerSubInfo.metadata}',
    );

    String originalTitleFromAdapter = playerSubInfo.title ?? '';
    String originalLanguageCodeFromAdapter = playerSubInfo.language ?? '';
    debugPrint(
      '  - Initial originalTitleFromAdapter: "$originalTitleFromAdapter"',
    );
    debugPrint(
      '  - Initial originalLanguageCodeFromAdapter: "$originalLanguageCodeFromAdapter"',
    );

    String displayTitle = originalTitleFromAdapter;
    String determinedLanguage = "未知";
    debugPrint(
      '  - Initial displayTitle: "$displayTitle", determinedLanguage: "$determinedLanguage"',
    );

    // 1. Try to determine language using the language code from adapter first
    if (originalLanguageCodeFromAdapter.isNotEmpty) {
      determinedLanguage = getLanguageName(originalLanguageCodeFromAdapter);
      debugPrint(
        '  - After step 1 (from lang code): determinedLanguage: "$determinedLanguage"',
      );
    }

    // 2. If language code didn't yield a good name (or was empty), try with the title from adapter
    if (determinedLanguage == "未知" ||
        determinedLanguage == originalLanguageCodeFromAdapter) {
      String langFromTitle = getLanguageName(originalTitleFromAdapter);
      debugPrint(
        '  - Step 2 (from title "$originalTitleFromAdapter"): langFromTitle: "$langFromTitle"',
      );
      if (langFromTitle != originalTitleFromAdapter) {
        determinedLanguage = langFromTitle;
      }
      debugPrint('  - After step 2: determinedLanguage: "$determinedLanguage"');
    }

    // 3. Determine final display title based on the determinedLanguage
    if (determinedLanguage != "未知" &&
        determinedLanguage != originalTitleFromAdapter &&
        determinedLanguage != originalLanguageCodeFromAdapter) {
      displayTitle = determinedLanguage;
      if (originalTitleFromAdapter.isNotEmpty &&
          originalTitleFromAdapter.toLowerCase() != 'n/a' &&
          originalTitleFromAdapter != displayTitle &&
          !displayTitle.contains(originalTitleFromAdapter) &&
          getLanguageName(originalTitleFromAdapter) != displayTitle) {
        displayTitle += " ($originalTitleFromAdapter)";
      }
    } else if (originalTitleFromAdapter.isNotEmpty &&
        originalTitleFromAdapter.toLowerCase() != 'n/a') {
      String langFromOrigTitle = getLanguageName(originalTitleFromAdapter);
      if (langFromOrigTitle != originalTitleFromAdapter) {
        displayTitle = langFromOrigTitle;
        determinedLanguage = langFromOrigTitle;
      } else {
        displayTitle = originalTitleFromAdapter;
        if (determinedLanguage == "未知") {
          determinedLanguage = originalTitleFromAdapter;
        }
      }
    } else {
      displayTitle = "轨道 ${trackIndex + 1}";
      if (determinedLanguage == "未知") determinedLanguage = displayTitle;
    }
    debugPrint(
      '  - After step 3 (display title construction): displayTitle: "$displayTitle", determinedLanguage: "$determinedLanguage"',
    );

    // Ensure determinedLanguage itself is a "final" friendly name
    String finalDeterminedLanguage = getLanguageName(determinedLanguage);
    if (finalDeterminedLanguage != determinedLanguage) {
      determinedLanguage = finalDeterminedLanguage;
    }
    debugPrint(
      '  - After final determinedLanguage refinement: determinedLanguage: "$determinedLanguage"',
    );

    // If displayTitle is generic but determinedLanguage is more specific, use determinedLanguage for displayTitle
    if ((displayTitle == "未知" ||
            displayTitle.startsWith("轨道 ") ||
            displayTitle.isEmpty) &&
        determinedLanguage != "未知" &&
        !determinedLanguage.startsWith("轨道 ") &&
        determinedLanguage.isNotEmpty) {
      displayTitle = determinedLanguage;
    }
    // If displayTitle ended up being empty (e.g. original title was empty and no language match), use a fallback for title
    if (displayTitle.isEmpty) {
      displayTitle = "轨道 ${trackIndex + 1}";
    }
    // If determinedLanguage ended up empty, and display title is not generic, use display title for language
    if (determinedLanguage.isEmpty &&
        displayTitle.isNotEmpty &&
        !displayTitle.startsWith("轨道 ")) {
      determinedLanguage = displayTitle;
    } else if (determinedLanguage.isEmpty) {
      // If still empty, use fallback for language
      determinedLanguage = "未知";
    }
    debugPrint(
      '  - After displayTitle/determinedLanguage final fallbacks: displayTitle: "$displayTitle", determinedLanguage: "$determinedLanguage"',
    );

    debugPrint(
      'SubtitleManager: updateEmbeddedSubtitleTrack - FINAL values before updateSubtitleTrackInfo for trackIndex $trackIndex:',
    );
    debugPrint('  - FINAL title for UI: "$displayTitle"');
    debugPrint('  - FINAL language for UI: "$determinedLanguage"');

    updateSubtitleTrackInfo('embedded_subtitle_$trackIndex', {
      'index': trackIndex,
      'title': displayTitle,
      'language': determinedLanguage,
      'isActive': _player.activeSubtitleTracks.contains(trackIndex),
      'original_media_kit_title':
          playerSubInfo.metadata['title'] ?? originalTitleFromAdapter,
      'original_media_kit_lang_code':
          playerSubInfo.metadata['language'] ?? originalLanguageCodeFromAdapter,
    });

    // 清除外部字幕信息的激活状态
    if (_currentExternalSubtitlePath == null &&
        _player.activeSubtitleTracks.contains(trackIndex) &&
        _subtitleTrackInfo.containsKey('external_subtitle')) {
      updateSubtitleTrackInfo('external_subtitle', {'isActive': false});
    }
  }

  // 更新所有字幕轨道信息
  void updateAllSubtitleTracksInfo() {
    if (_player.mediaInfo.subtitle == null) {
      return;
    }

    // 清除之前的内嵌字幕轨道信息
    for (final key in List.from(_subtitleTrackInfo.keys)) {
      if (key.startsWith('embedded_subtitle_')) {
        _subtitleTrackInfo.remove(key);
      }
    }

    // 更新所有内嵌字幕轨道信息
    for (var i = 0; i < _player.mediaInfo.subtitle!.length; i++) {
      updateEmbeddedSubtitleTrack(i);
    }

    // 在更新完成后检查当前激活的字幕轨道并确保相应的信息被更新
    if (_player.activeSubtitleTracks.isNotEmpty &&
        _currentExternalSubtitlePath == null) {
      final activeIndex = _player.activeSubtitleTracks.first;
      if (activeIndex >= 0 &&
          activeIndex < _player.mediaInfo.subtitle!.length) {
        // 激活的是内嵌字幕轨道
        updateSubtitleTrackInfo('embedded_subtitle', {
          'index': activeIndex,
          'title': _player.mediaInfo.subtitle![activeIndex].toString(),
          'isActive': true,
        });

        // 通知字幕轨道变化
        onSubtitleTrackChanged();
      }
    }

    notifyListeners();
  }

  Future<void> _applyRemoteSubtitleFonts(
    String videoPath,
    String subtitlePath,
    Future<void> alternatives,
  ) async {
    final extension = p.extension(subtitlePath).toLowerCase();
    if (kIsWeb ||
        (extension != '.ass' && extension != '.ssa') ||
        _shouldRenderExternalSubtitleInApp(subtitlePath)) return;
    final token = _subtitleLoadToken;
    bool isCurrent() =>
        !_disposed &&
        token == _subtitleLoadToken &&
        videoPath == _currentVideoPath &&
        _activeExternalSubtitlePaths.contains(subtitlePath);
    if (!isCurrent()) return;

    try {
      final result = await RemoteSubtitleService.instance.cacheFontsForVideo(
        videoPath,
        isCurrent: isCurrent,
      );
      if (result == null || !isCurrent()) return;
      // A new native load advances the token used to register other tracks.
      await alternatives;
      if (!isCurrent()) return;
      final currentDir = _player.getProperty('sub-fonts-dir');
      if (currentDir == result.directory && !result.changed) return;
      if (currentDir != result.directory) {
        _player.setProperty('sub-fonts-dir', result.directory);
      }
      if (!isCurrent()) return;
      // Refresh the native renderer only. Re-selecting would also persist the
      // selection, change its manual flag and notify the overlay a second time.
      _attachNativeSubtitle(
        subtitlePath,
        ++_subtitleLoadToken,
        _isMdkKernel() ? _snapshotCurrentSubtitleTrackSignatures() : null,
      );
      await _pendingExternalSubtitleLoad;
    } catch (error) {
      if (kDebugMode) {
        debugPrint('SubtitleManager: 远程字体不可用，沿用现有字幕 (${error.runtimeType})');
      }
    }
  }

  static void _erikaSubtitleTrace(String message) {
    if (_erikaSubtitleTraceEnabled) {
      debugPrint('[nipa-erika-subtitle-trace] manager $message');
    }
  }

  static String _describeSubtitlePath(String path) {
    final trimmed = path.trim();
    if (trimmed.isEmpty) {
      return '<empty>';
    }
    try {
      final file = File(trimmed);
      final stat = file.statSync();
      return '$trimmed exists=${stat.type != FileSystemEntityType.notFound} '
          'size=${stat.size} modified=${stat.modified.toIso8601String()}';
    } catch (error) {
      return '$trimmed stat_error=$error';
    }
  }
}
