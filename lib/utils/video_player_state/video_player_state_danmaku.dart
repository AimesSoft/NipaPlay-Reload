part of video_player_state;

class _SpoilerAiRequestConfig {
  final SpoilerAiApiFormat apiFormat;
  final String apiUrl;
  final String apiKey;
  final String model;
  final double temperature;

  const _SpoilerAiRequestConfig({
    required this.apiFormat,
    required this.apiUrl,
    required this.apiKey,
    required this.model,
    required this.temperature,
  });
}

/// A short-lived handoff for a kernel change on the same media. Only the
/// track metadata is copied. The source rows are read-only during merging.
final class DanmakuPlaybackSnapshot {
  DanmakuPlaybackSnapshot._(VideoPlayerState state)
      : _path = state._currentVideoPath,
        _mediaKey = state._currentMediaKey,
        _episode = state._episodeId,
        _retryRemote = state._missingRemoteDanmaku?.generation ==
                state._playbackGeneration
            ? state._missingRemoteDanmaku
            : null,
        _anime = state._animeId,
        _tracks = {
          for (final track in state._danmakuTracks.entries)
            track.key: {...track.value},
        },
        _enabled = {...state._danmakuTrackEnabled},
        _automaticOffset = state._autoDanmakuOffset,
        _spoilerHash = state._spoilerDanmakuAnalysisHash,
        _spoilers = {...state._spoilerDanmakuTexts},
        _segments = {...state._skipSegments};

  final String? _path, _mediaKey, _spoilerHash;
  final int? _episode, _anime;
  final ({int generation, double? offset})? _retryRemote;
  final Map<String, Map<String, dynamic>> _tracks;
  final Map<String, bool> _enabled;
  final double _automaticOffset;
  final Set<String> _spoilers;
  final Map<SkipSegmentKind, SkipSegment> _segments;
}

extension VideoPlayerStateDanmaku on VideoPlayerState {
  DanmakuPlaybackSnapshot? captureDanmakuForKernelSwap() {
    if (_isDisposed ||
        _currentVideoPath == null ||
        _isBackgroundDanmakuLoading) {
      return null;
    }
    // An intentionally empty pool (all tracks removed) is meaningful. An
    // incomplete initial load, however, should still run on the next kernel.
    if (_danmakuTracks.isEmpty &&
        _danmakuReadyGeneration != _playbackGeneration) {
      return null;
    }
    final remote = _danmakuTracks['dandanplay']?['platformVideoId'];
    if (remote != null && _episodeId != null && '$remote' != '$_episodeId') {
      return null;
    }
    return DanmakuPlaybackSnapshot._(this);
  }

  bool _restoreDanmakuForKernelSwap(DanmakuPlaybackSnapshot? snapshot) {
    if (snapshot == null ||
        snapshot._path != _currentVideoPath ||
        snapshot._mediaKey != _currentMediaKey ||
        snapshot._episode != _episodeId ||
        snapshot._anime != _animeId) {
      return false;
    }
    _autoDanmakuOffset = snapshot._automaticOffset;
    _danmakuTracks.addAll(snapshot._tracks);
    _danmakuTrackEnabled.addAll(snapshot._enabled);
    _spoilerDanmakuAnalysisHash = snapshot._spoilerHash;
    _spoilerDanmakuTexts = snapshot._spoilers;
    if (_introSkipEnabled) _skipSegments.addAll(snapshot._segments);
    _danmakuReadyGeneration = _playbackGeneration;
    _syncNativeDanmakuGlobalOffset();
    _updateMergedDanmakuList();
    if (snapshot._retryRemote != null && snapshot._episode != null &&
        snapshot._anime != null && _episodeId == snapshot._episode &&
        _animeId == snapshot._anime && _currentVideoPath == snapshot._path) {
      unawaited(loadDanmaku('${snapshot._episode}', '${snapshot._anime}',
          autoOffset: snapshot._retryRemote.offset));
    }
    return true;
  }

  // Only OHOS + MDK bounds the exit screenshot (it can stall after rotation).
  // Other platforms still take the last-frame thumbnail while resetting.
  bool get _skipsThumbnailCaptureWhileResetting =>
      _isResetting &&
      globals.isHarmonyOS &&
      player.getPlayerKernelName() == 'MDK';

  double get effectiveNativeDanmakuFontSize =>
      actualDanmakuFontSize * _danmakuPresentationScale;

  void setDanmakuPresentationScale(double scale) {
    final normalized = scale.isFinite && scale > 0 ? scale : 1.0;
    if ((_danmakuPresentationScale - normalized).abs() < 0.0001) return;
    _danmakuPresentationScale = normalized;
    _syncErikaDanmakuFontSize();
  }

  // Whether the active player kernel renders danmaku natively (Erika).
  // When true, NipaPlay feeds its merged/filtered danmaku list to the kernel
  // and keeps its own Flutter danmaku overlay empty to avoid drawing twice.
  bool get _erikaNativeDanmaku {
    try {
      return player.supportsNativeDanmaku;
    } catch (_) {
      // `player` is `late`; before it is initialized treat as unsupported.
      return false;
    }
  }

  // True when the active player kernel renders danmaku natively (Erika).
  // Public so the kernel hot-swap path can keep the Flutter overlay disabled.
  bool get isNativeDanmakuActive => _erikaNativeDanmaku;

  /// Reconciles danmaku after the persisted plugin renderer changes. A player
  /// kernel with native danmaku always keeps ownership; plugin selection only
  /// becomes effective on playback kernels without native danmaku.
  void handleDanmakuRendererChanged() {
    try {
      if (!player.supportsNativeDanmaku) {
        _notifyListeners();
        return;
      }
      _syncErikaDanmakuConfig();
      unawaited(player.loadNativeDanmaku(_danmakuList));
      danmakuController?.clearDanmaku();
    } catch (_) {}
    _notifyListeners();
  }

  // Push the current danmaku display settings down to the native kernel.
  // NipaPlay only does spoiler/block pre-filtering before feeding the list;
  // Erika's DFM+ owns merge, density, stacking and track layout, so the
  // matching settings are forwarded here.
  void _syncErikaDanmakuConfig() {
    if (!_erikaNativeDanmaku) return;
    final fontFamily = danmakuFontFamily.isNotEmpty ? danmakuFontFamily : null;
    final fontPath =
        danmakuFontFilePath.isNotEmpty ? danmakuFontFilePath : null;
    // Keep visibility out of the coalesced style patch. A queued, older
    // visibility value could otherwise overwrite a newer direct toggle.
    unawaited(player.setNativeDanmakuEnabled(_danmakuVisible));
    unawaited(player.setNativeDanmakuConfig(
      opacity: _danmakuOpacity,
      // actualDanmakuFontSize resolves the "0 = default" sentinel to the same
      // logical font size used by NipaPlay's DFM+ path. The presentation scale
      // additionally follows compact portrait playback without changing prefs.
      fontSize: effectiveNativeDanmakuFontSize,
      displayArea: _danmakuDisplayArea,
      mergeDuplicates: _mergeDanmaku,
      allowStacking: _danmakuStacking,
      // danmakuScrollDurationSeconds already folds in the speed multiplier,
      // so the scroll-speed factor is left at the engine default.
      scrollDurationSeconds: danmakuScrollDurationSeconds,
      trackGapRatio: _danmakuDfmPlusTrackGap,
      outlineWidth: _next2DanmakuOutlineWidth,
      shadowStyle: _danmakuShadowStyle.index,
      customFontFamily: fontFamily,
      customFontFilePath: fontPath,
    ));
    _syncNativeDanmakuGlobalOffset();
  }

  // Slider changes should not resend unrelated layout fields. Besides reducing
  // native work, this prevents a first opacity update from accidentally
  // becoming a full layout revision when the adapter has no applied snapshot.
  void _syncErikaDanmakuOpacity() {
    if (!_erikaNativeDanmaku) return;
    unawaited(player.setNativeDanmakuConfig(opacity: _danmakuOpacity));
  }

  void _syncErikaDanmakuFontSize() {
    if (!_erikaNativeDanmaku) return;
    unawaited(
      player.setNativeDanmakuConfig(fontSize: effectiveNativeDanmakuFontSize),
    );
  }

  Future<DanmakuAutoLoadSettings> _resolveDanmakuAutoLoadSettings() async {
    final prefs = await SharedPreferences.getInstance();
    return resolveDanmakuAutoLoadSettings(
      persistedStrategy: prefs.getString(SettingsKeys.danmakuAutoLoadStrategy),
      persistedSkipMatching: prefs.getBool(SettingsKeys.skipDanmakuMatching),
      legacyAutoMatchOnPlay: prefs.getBool(SettingsKeys.autoMatchDanmakuOnPlay),
    );
  }

  void _clearDanmakuAutoLoadState() {
    _remoteDanmakuRevision++;
    _danmakuList = [];
    _danmakuListVersion++;
    _missingRemoteDanmaku = null;
    _danmakuTracks.clear();
    _danmakuTrackEnabled.clear();
    danmakuController?.clearDanmaku();
    _updateMergedDanmakuList();
  }

  Future<bool> _autoDetectAndLoadLocalDanmakuFromVideoDirectory(
      String videoPath) async {
    if (_isDisposed || kIsWeb) return false;
    if (nextLocalDanmakuLoader != null) return nextLocalDanmakuLoader!(videoPath);

    if (videoPath.startsWith('http://') ||
        videoPath.startsWith('https://') ||
        MediaSourceUtils.isContentUri(videoPath) ||
        videoPath.startsWith('jellyfin://') ||
        videoPath.startsWith('emby://') ||
        SharedRemoteHistoryHelper.isSharedRemoteStreamPath(videoPath)) {
      return false;
    }

    final targetVideoPath = _currentVideoPath;
    final targetGeneration = _playbackGeneration;
    bool canContinue() =>
        !_isDisposed &&
        _currentVideoPath == targetVideoPath &&
        _playbackGeneration == targetGeneration;

    try {
      final candidates = await localDanmakuCandidates(videoPath);
      if (!canContinue()) return false;
      for (final filePath in candidates) {
        if (!canContinue()) return false;
        final alreadyLoaded = _danmakuTracks.values.any((track) =>
            track['source'] == 'local' && track['filePath'] == filePath);
        if (alreadyLoaded) continue;

        try {
          final installed = await importLocalDanmakuFile(
            XFile(filePath),
            automatic: true,
          );
          if (!canContinue()) return false;
          if (installed != null) return true;
        } catch (e) {
          debugPrint('自动识别本地弹幕：加载失败，跳过 $filePath: $e');
          continue;
        }
      }
    } catch (e) {
      // 自动加载不应影响正常播放
      debugPrint('自动识别本地弹幕出错: $e');
    }
    return false;
  }

  String _dedupeLocalTrackName(String baseName) {
    final reservedIds = {'dandanplay', 'timeline'};
    String candidate = baseName.trim().isEmpty ? '本地弹幕' : baseName.trim();
    if (reservedIds.contains(candidate)) {
      candidate = '本地_$candidate';
    }

    if (!_danmakuTracks.containsKey(candidate)) return candidate;

    var index = 2;
    while (_danmakuTracks.containsKey('$candidate ($index)')) {
      index++;
    }
    return '$candidate ($index)';
  }

  // A match is valid even when the comment provider is offline. Remove
  // only the old remote track, keeping local tracks and same-episode retries.
  void _selectDanmakuEpisode(int episode, int anime, {double? autoOffset}) {
    final changed = _episodeId != episode || _animeId != anime;
    _episodeId = episode;
    _animeId = anime;
    final track = _danmakuTracks['dandanplay'];
    final needsTrack = track?['platformVideoId'] != episode.toString();
    _missingRemoteDanmaku = needsTrack
        ? (generation: _playbackGeneration, offset: autoOffset)
        : null;
    if (track != null && needsTrack) {
      _danmakuTracks.remove('dandanplay');
      _danmakuTrackEnabled.remove('dandanplay');
      _updateMergedDanmakuList();
    }
    if (changed) {
      clearSkipSegments();
      _setAutoDanmakuOffset(0);
    }
  }

  Future<void> loadDanmaku(
    String episodeId,
    String animeIdStr, {
    double? autoOffset,
  }) async {
    if (_isDisposed) return;
    final episode = int.tryParse(episodeId);
    final anime = int.tryParse(animeIdStr);
    if (episode == null || episode <= 0 || anime == null || anime < 0) return;
    final path = _currentVideoPath;
    final generation = _playbackGeneration;
    final request = ++_remoteDanmakuRevision;
    bool canContinue() =>
        !_isDisposed &&
        _currentVideoPath == path &&
        _playbackGeneration == generation &&
        _remoteDanmakuRevision == request;

    try {
      _selectDanmakuEpisode(episode, anime, autoOffset: autoOffset);
      if (!canContinue()) return;
      unawaited(fetchAniSkipSegments());
      // Loading a track is independent of transport state. In particular a
      // manual match on a paused video must not mark it as playing.
      _addStatusMessage('正在加载弹幕...');
      if (kIsWeb) await DanmakuMatchingService.instance.ensureAccess();
      if (!canContinue()) return;
      final data = await DandanplayService.getDanmaku(episodeId, anime).timeout(
        const Duration(seconds: 32),
        onTimeout: () => throw TimeoutException('加载弹幕超时'),
      );
      if (!canContinue()) return;
      final rows = data['comments'];
      if (rows is! List) {
        _addStatusMessage('弹幕数据无效，跳过加载');
        return;
      }
      final parsed = await prepareDandanplayTrack(rows);
      if (!canContinue()) return;

      final previous = _danmakuTracks['dandanplay'];
      final sameEpisode = previous?['platformVideoId'] == episodeId;
      final enabled = !sameEpisode || (_danmakuTrackEnabled['dandanplay'] ?? true);
      if (autoOffset != null || !sameEpisode) {
        _setAutoDanmakuOffset(autoOffset?.isFinite == true ? autoOffset! : 0);
      }
      if (!canContinue()) return;

      registerDanmakuSourceTrack(
        _danmakuTracks,
        _danmakuTrackEnabled,
        'dandanplay',
        {
          if (sameEpisode) ...?previous,
          'name': '弹弹play',
          'cacheKey': null,
          'cacheRevision': null,
          'usesMediaTimeline': false,
          'source': 'dandanplay',
          'origin': 'auto_remote',
          'platform': 'dandanplay',
          'platformVideoId': episodeId,
          'episodeId': episodeId,
          'animeId': animeIdStr,
          'danmakuList': parsed,
          'count': parsed.length,
        },
        enabled,
      );
      _missingRemoteDanmaku = null;
      _notifyPluginDanmakuLoaded(parsed);
      if (!canContinue()) return;
      final modified = _pluginService?.pendingDanmakuData;
      if (modified != null) {
        _danmakuTracks['dandanplay']!['danmakuList'] = modified;
        _danmakuTracks['dandanplay']!['count'] = modified.length;
        _pluginService?.updateDanmakuData(null);
      }

      // Only the final filtered, time-ordered pool goes to the renderer.
      if (!canContinue()) return;
      _updateMergedDanmakuList();
      if (!canContinue()) return;
      unawaited(detectIntroSkipFromDanmaku(_danmakuList));
      await _prebuildGPUDanmakuCharsetIfNeeded();
      if (!canContinue()) return;
      final label = data['fromCache'] == true ? '从缓存加载弹幕完成' : '弹幕加载完成';
      _addStatusMessage('$label (${parsed.length}条)');
    } on DandanplayLoginRequired {
      if (canContinue()) {
        _addStatusMessage('未登录弹弹play，已跳过在线弹幕下载');
        unawaited(_promptDandanplayLogin());
      }
    } catch (error) {
      if (!canContinue()) return;
      debugPrint('弹幕加载失败 (${error.runtimeType})');
      _addStatusMessage('弹幕加载失败');
    }
  }

  /// Read the selected file and install it only on the playback that opened it.
  /// Automatic sidecars use their basename, manual imports take a free slot.
  Future<({String name, int count})?> importLocalDanmakuFile(XFile file,
          {bool automatic = false}) =>
      _importLocalDanmaku(
        () => readLocalDanmakuFile(file),
        automatic: automatic,
        sourceFilePath: file.path,
        origin: automatic ? 'local_file' : 'manual_import',
        setStatusMessage: !automatic,
      );

  Future<void> loadDanmakuFromLocal(Map<String, dynamic> jsonData,
      {String? trackName,
      String? sourceFilePath,
      String origin = 'manual_import',
      bool setStatusMessage = true}) async {
    await _importLocalDanmaku(
      () => compute(prepareLocalDanmakuData, jsonData,
          debugLabel: 'local-danmaku-data'),
      trackName: trackName,
      sourceFilePath: sourceFilePath,
      origin: origin,
      setStatusMessage: setStatusMessage,
    );
  }

  Future<({String name, int count})?> _importLocalDanmaku(
    Future<Map<String, dynamic>> Function() read, {
    bool automatic = false,
    String? trackName,
    String? sourceFilePath,
    required String origin,
    required bool setStatusMessage,
  }) async {
    if (_isDisposed) return null;
    final path = _currentVideoPath;
    final generation = _playbackGeneration;
    bool current() =>
        !_isDisposed &&
        path == _currentVideoPath &&
        generation == _playbackGeneration;

    try {
      final data = await read();
      if (!current()) return null;
      final rows = data['comments'] as List<Map<String, dynamic>>;
      final filePath = sourceFilePath ?? data['filePath'] as String?;
      if (automatic && filePath != null) {
        if (_danmakuTracks.values
            .any((track) => track['filePath'] == filePath)) {
          return null;
        }
        trackName = _dedupeLocalTrackName(p.basenameWithoutExtension(filePath));
      }
      if (trackName == null) {
        var index = 1;
        while (_danmakuTracks.containsKey('本地弹幕$index')) {
          index++;
        }
        trackName = '本地弹幕$index';
      }
      final track = <String, dynamic>{
        'name': trackName,
        'source': 'local',
        'origin': origin,
        'platform': data['platform'],
        'platformVideoId': data['platformVideoId'],
        if (filePath != null) 'filePath': filePath,
        'danmakuList': rows,
        'count': rows.length,
        'loadTime': DateTime.now(),
      };
      registerDanmakuSourceTrack(
          _danmakuTracks, _danmakuTrackEnabled, trackName, track, true);
      _notifyPluginDanmakuLoaded(rows);
      if (!current() || !identical(_danmakuTracks[trackName], track))
        return null;
      final modified = _pluginService?.pendingDanmakuData;
      if (modified != null && modified.isNotEmpty) {
        track['danmakuList'] = modified;
        track['count'] = modified.length;
        _pluginService?.updateDanmakuData(null);
      }
      if (!current()) return null;
      _updateMergedDanmakuList();
      if (!current()) return null;
      final count = track['count'] as int;
      _addStatusMessage(
          setStatusMessage ? '本地弹幕轨道添加完成 ($count条)' : '已自动加载本地弹幕 ($count条)');
      return (name: trackName, count: count);
    } catch (error) {
      if (!current()) return null;
      _addStatusMessage(setStatusMessage ? '本地弹幕加载失败' : '本地弹幕自动加载失败');
      rethrow;
    }
  }

  /// Attaches persistent controls to an existing Classic or local track.
  bool bindExistingDanmakuTrack(String id,
      {required String expectedPath,
      required int expectedGeneration,
      required Map<String, dynamic> metadata,
      required bool enabled,
      required double offsetSeconds,
      Future<void> Function(String operation, Object? value)? requestChange}) {
    if (_isDisposed || _currentVideoPath != expectedPath ||
        _playbackGeneration != expectedGeneration || !_danmakuTracks.containsKey(id)) {
      return false;
    }
    _danmakuTracks[id]!.addAll({
      ...metadata, 'timeOffset': offsetSeconds,
      if (requestChange != null) 'requestChange': requestChange,
    });
    _danmakuTrackEnabled[id] = enabled;
    _updateMergedDanmakuList();
    _notifyListeners();
    return true;
  }

  /// A playback generation prevents an old acquisition from loading into a new video.
  bool installSourceDanmakuTrack({required String trackId,
    required String expectedPath, required int expectedGeneration,
    required Map<String,dynamic> metadata,
    required List<Map<String,dynamic>> entries, required bool enabled,
    required double offsetSeconds,
    Future<void> Function(String operation, Object? value)? requestChange}) {
    if (_isDisposed || _currentVideoPath != expectedPath ||
      _playbackGeneration != expectedGeneration) {
      return false;
    }
    registerDanmakuSourceTrack(_danmakuTracks, _danmakuTrackEnabled, trackId, {
      ...metadata, 'danmakuList': entries, 'count': entries.length,
      'loadTime': DateTime.now(), 'timeOffset': offsetSeconds,
      'usesMediaTimeline': true,
      if (requestChange != null) 'requestChange': requestChange,
    }, enabled);
    _notifyPluginDanmakuLoaded(entries);
    _updateMergedDanmakuList();
    _notifyListeners();
    return true;
  }

  // 更新合并后的弹幕列表
  void _updateMergedDanmakuList({
    bool preserveOverlay = false,
    Map<String, dynamic>? locallySentDanmaku,
    bool locallySentTrackEnabled = true,
  }) {
    final mergedList = mergeDanmakuTracks(
      _danmakuTracks,
      _danmakuTrackEnabled,
      _autoDanmakuOffset,
    );
    _totalDanmakuCount = mergedList.length;
    _maybeStartSpoilerDanmakuAnalysis(mergedList);

    final needsFiltering = _blockTopDanmaku ||
        _blockBottomDanmaku ||
        _blockScrollDanmaku ||
        !_danmakuRules.isEmpty ||
        (_spoilerPreventionEnabled && _spoilerDanmakuTexts.isNotEmpty);
    final filteredList = !needsFiltering && !_danmakuRandomColorEnabled
        ? mergedList
        : <Map<String, dynamic>>[
            for (final row in mergedList)
              if (!needsFiltering || !shouldBlockDanmaku(row))
                _prepareDanmakuForDisplay(row),
          ];

    _danmakuList = filteredList;
    _danmakuListVersion++;

    if (locallySentDanmaku != null) {
      _locallySentDanmaku = Map<String, dynamic>.unmodifiable(
        _prepareDanmakuForDisplay(locallySentDanmaku),
      );
      _locallySentDanmakuDisplayable =
          locallySentTrackEnabled && !shouldBlockDanmaku(locallySentDanmaku);
      _locallySentDanmakuListVersion = _danmakuListVersion;
      _locallySentDanmakuRevision++;
    }

    if (_erikaNativeDanmaku) {
      // Erika composites danmaku into the video frame natively. Feed it the
      // already merged/filtered list and keep the Flutter overlay empty so
      // danmaku isn't drawn twice.
      _syncErikaDanmakuConfig();
      unawaited(player.loadNativeDanmaku(filteredList));
      danmakuController?.clearDanmaku();
    } else {
      danmakuController?.clearDanmaku();
      danmakuController?.loadDanmaku(filteredList);
    }

    // A single locally-sent danmaku is a content hot reload. Preserve the
    // overlay state so its native surface, current scene, and emoji atlas stay
    // alive while the layout revision is prepared. Track/source replacement
    // keeps the legacy forced-rebuild behavior.
    if (!preserveOverlay) {
      _danmakuOverlayKey = 'danmaku_${DateTime.now().millisecondsSinceEpoch}';
    }

    debugPrint('弹幕轨道合并及过滤完成，显示${_danmakuList.length}条，总计${mergedList.length}条');
    _notifyListeners(); // 确保通知UI更新
  }

  List<Map<String, dynamic>> collectDanmakuForExport({
    bool includeDisabledTracks = false,
    bool includeTimeline = false,
  }) {
    final List<Map<String, dynamic>> exportList = [];

    for (final entry in _danmakuTracks.entries) {
      final trackId = entry.key;
      if (!includeTimeline && trackId == 'timeline') continue;
      if (!includeDisabledTracks && _danmakuTrackEnabled[trackId] != true) {
        continue;
      }

      final trackDanmaku = entry.value['danmakuList'];
      final offset = DanmakuTrackTiming.offsetOf(entry.value);
      if (trackDanmaku is List<Map<String, dynamic>>) {
        exportList.addAll(trackDanmaku.map(
          (comment) => DanmakuTrackTiming.shift(comment, offset),
        ));
      } else if (trackDanmaku is List) {
        for (final item in trackDanmaku) {
          if (item is Map<String, dynamic>) {
            exportList.add(DanmakuTrackTiming.shift(item, offset));
          } else if (item is Map) {
            exportList.add(DanmakuTrackTiming.shift(
              Map<String, dynamic>.from(item), offset,
            ));
          }
        }
      }
    }

    sortDanmakuTimeline(exportList);

    return exportList;
  }

  /// 为外部播放器弹幕外挂准备过滤后的弹幕列表。
  ///
  /// 与 [loadDanmaku] 不同：**不写** [_danmakuTracks]/[_danmakuList]，不影响
  /// 内置播放器当前状态。流程复用 缓存→网络→解析→插件过滤→屏蔽过滤→随机色，
  /// 返回与内置显示口径一致的过滤后列表。
  ///
  /// 调用方需保证此时内置播放器未在并发加载弹幕（插件过滤用共享 pending 缓冲）。
  /// 若 [_context]/[_pluginService] 不可用，插件过滤会优雅跳过（屏蔽过滤仍生效）。
  Future<List<Map<String, dynamic>>> buildFilteredDanmakuForExport({
    required String episodeId,
    required String animeId,
  }) async {
    debugPrint('[ExtDanmaku] buildFilteredDanmakuForExport 开始: '
        'episodeId=$episodeId, animeId=$animeId');
    if (episodeId.isEmpty) {
      debugPrint('[ExtDanmaku] episodeId 为空，返回空列表');
      return const [];
    }

    List<Map<String, dynamic>> parsed;
    try {
      final data = await DandanplayService.getDanmaku(
        episodeId,
        int.tryParse(animeId) ?? 0,
      ).timeout(const Duration(seconds: 32));
      final raw = data['comments'];
      if (raw is! List || raw.isEmpty || _isDisposed) return const [];
      parsed = await prepareDandanplayTrack(raw);
    } catch (error) {
      debugPrint('[ExtDanmaku] 加载弹幕失败 (${error.runtimeType})');
      return const [];
    }
    if (parsed.isEmpty || _isDisposed) return const [];

    // 插件过滤（复用 loadDanmaku 同款管线）
    final beforePlugin = parsed.length;
    _notifyPluginDanmakuLoaded(parsed);
    final pluginModified = _pluginService?.pendingDanmakuData;
    if (pluginModified != null) {
      parsed = pluginModified;
      _pluginService?.updateDanmakuData(null);
      debugPrint('[ExtDanmaku] 插件过滤: $beforePlugin  ${parsed.length} 条');
    } else {
      debugPrint(
          '[ExtDanmaku] 插件未修改 (pluginService=${_pluginService != null})');
    }
    parsed = parsed.map((item) {
      final source = item['source']?.toString().trim();
      if (source != null && source.isNotEmpty) return item;
      return <String, dynamic>{
        ...item,
        'source': 'dandanplay',
      };
    }).toList();

    // 4. 屏蔽过滤 + 随机色（复用 _updateMergedDanmakuList 同款谓词）
    final beforeBlock = parsed.length;
    final filtered = parsed
        .where((d) => !shouldBlockDanmaku(d))
        .map(_prepareDanmakuForDisplay)
        .toList();
    debugPrint('[ExtDanmaku] 屏蔽过滤: $beforeBlock  ${filtered.length} 条');

    // 5. 按时间排序
    sortDanmakuTimeline(filtered);

    debugPrint('[ExtDanmaku] 完成，返回 ${filtered.length} 条');
    return filtered;
  }

  String buildDanmakuJsonExport(List<Map<String, dynamic>> danmakuList) {
    final payload = <String, dynamic>{
      'count': danmakuList.length,
      'comments': danmakuList,
    };
    return json.encode(payload);
  }

  String buildDanmakuXmlExport(List<Map<String, dynamic>> danmakuList) {
    final buffer = StringBuffer();
    buffer.writeln('<?xml version="1.0" encoding="UTF-8"?>');
    buffer.writeln('<i>');

    for (final item in danmakuList) {
      final content = _resolveDanmakuContent(item);
      if (content.isEmpty) continue;

      final timeValue = _resolveDanmakuTimeValue(item['time'] ?? item['t']);
      final timeText = _formatDanmakuTime(timeValue);
      final typeCode = _resolveDanmakuTypeCode(item);
      final fontSize = _resolveDanmakuFontSize(item);
      final colorCode = parseDanmakuColorToInt(item['color'] ?? item['r']);
      final timestamp = _resolveDanmakuTimestamp(item);
      final escaped = encodeDanmakuXmlText(content);

      buffer.writeln(
        '<d p="$timeText,$typeCode,$fontSize,$colorCode,$timestamp,0,0,0">$escaped</d>',
      );
    }

    buffer.writeln('</i>');
    return buffer.toString();
  }

  double _resolveDanmakuTimeValue(dynamic value) {
    if (value is num) return value.toDouble();
    if (value is String) return double.tryParse(value) ?? 0.0;
    return 0.0;
  }

  String _resolveDanmakuContent(Map<String, dynamic> item) {
    final content = item['content'] ?? item['c'];
    if (content == null) return '';
    return content.toString();
  }

  Map<String, dynamic> _prepareDanmakuForDisplay(Map<String, dynamic> item) {
    if (!_danmakuRandomColorEnabled) {
      return item;
    }

    final randomizedColor = _resolveRandomizedDanmakuColor(item);
    final currentColor = (item['color'] ?? item['r'])?.toString();
    if (currentColor == randomizedColor) {
      return item;
    }

    return <String, dynamic>{
      ...item,
      'color': randomizedColor,
      'r': randomizedColor,
    };
  }

  String _resolveRandomizedDanmakuColor(Map<String, dynamic> item) {
    final palette = DanmakuColorPresets.randomColorfulDanmakuColors;
    if (palette.isEmpty) {
      return 'rgb(255,255,255)';
    }

    final timeValue = _formatDanmakuTime(
      _resolveDanmakuTimeValue(item['time'] ?? item['t']),
    );
    final content = _resolveDanmakuContent(item);
    final type = (item['type'] ?? item['y'] ?? '').toString();
    final id = (item['id'] ?? item['cid'] ?? item['p'] ?? '').toString();
    final signature = '$timeValue|$type|$id|$content';
    final hash = _stableDanmakuHash(signature);
    final color = palette[hash % palette.length];
    return DanmakuColorPresets.toRgbString(color);
  }

  int _stableDanmakuHash(String input) {
    var hash = 2166136261;
    for (final code in input.codeUnits) {
      hash ^= code;
      hash = (hash * 16777619) & 0x7fffffff;
    }
    return hash & 0x7fffffff;
  }

  int _resolveDanmakuTypeCode(Map<String, dynamic> item) {
    final originalType = item['originalType'];
    if (originalType is num) {
      final code = originalType.toInt();
      if (code > 0) return code;
    }

    final typeValue = item['type'] ?? item['y'];
    if (typeValue is num) {
      final code = typeValue.toInt();
      if (code > 0) return code;
    }

    final typeText = typeValue?.toString().toLowerCase();
    switch (typeText) {
      case 'top':
        return DanmakuMode.top.code;
      case 'bottom':
        return DanmakuMode.bottom.code;
      case 'scroll':
        return DanmakuMode.scroll.code;
      case 'right':
        return DanmakuMode.scroll.code;
      default:
        return DanmakuMode.scroll.code;
    }
  }

  int _resolveDanmakuFontSize(Map<String, dynamic> item) {
    final sizeValue = item['fontSize'] ?? item['size'] ?? item['fontsize'];
    if (sizeValue is num) return sizeValue.round();
    if (sizeValue is String) {
      final parsed = double.tryParse(sizeValue);
      if (parsed != null) return parsed.round();
    }
    return 25;
  }

  int _resolveDanmakuTimestamp(Map<String, dynamic> item) {
    final value = item['timestamp'] ?? item['d'];
    if (value is num) return value.round();
    if (value is String) return int.tryParse(value) ?? 0;
    return 0;
  }

  String _formatDanmakuTime(double value) {
    if (value.isNaN || value.isInfinite) return '0';
    final safeValue = value < 0 ? 0.0 : value;
    final text = safeValue.toStringAsFixed(3);
    return text.replaceFirst(RegExp(r'\.?0+$'), '');
  }

  void _maybeStartSpoilerDanmakuAnalysis(
      List<Map<String, dynamic>> mergedList) {
    if (!_spoilerPreventionEnabled) {
      return;
    }

    final requestConfig = _resolveSpoilerAiRequestConfig();
    if (requestConfig == null) {
      return;
    }

    if (mergedList.isEmpty) {
      _isSpoilerDanmakuAnalyzing = false;
      _spoilerDanmakuAnalysisHash = null;
      _spoilerDanmakuRunningAnalysisHash = null;
      _spoilerDanmakuTexts = <String>{};
      _clearPendingSpoilerDanmakuAnalysis();
      return;
    }

    final danmakuTexts = _collectSpoilerAnalysisDanmakuTexts(mergedList);
    if (danmakuTexts.isEmpty) {
      _isSpoilerDanmakuAnalyzing = false;
      _spoilerDanmakuAnalysisHash = null;
      _spoilerDanmakuRunningAnalysisHash = null;
      _spoilerDanmakuTexts = <String>{};
      _clearPendingSpoilerDanmakuAnalysis();
      return;
    }

    final analysisHash =
        _computeSpoilerDanmakuAnalysisHash(danmakuTexts, requestConfig);
    if (_spoilerDanmakuAnalysisHash == analysisHash) {
      return;
    }

    _spoilerDanmakuAnalysisHash = analysisHash;
    _spoilerDanmakuPendingAnalysisHash = analysisHash;
    _spoilerDanmakuPendingRequestConfig = requestConfig;
    _spoilerDanmakuPendingTexts = danmakuTexts;
    _spoilerDanmakuPendingTargetVideoPath = _currentVideoPath;

    if (_isSpoilerDanmakuAnalyzing) {
      return;
    }

    _scheduleSpoilerDanmakuAnalysisDebounced();
  }

  void _scheduleSpoilerDanmakuAnalysisDebounced() {
    _spoilerDanmakuAnalysisDebounceTimer?.cancel();
    _spoilerDanmakuAnalysisDebounceTimer =
        Timer(const Duration(milliseconds: 650), () {
      if (_isDisposed) return;
      _tryStartPendingSpoilerDanmakuAnalysis();
    });
  }

  void _clearPendingSpoilerDanmakuAnalysis() {
    _spoilerDanmakuAnalysisDebounceTimer?.cancel();
    _spoilerDanmakuAnalysisDebounceTimer = null;
    _spoilerDanmakuPendingAnalysisHash = null;
    _spoilerDanmakuPendingRequestConfig = null;
    _spoilerDanmakuPendingTexts = null;
    _spoilerDanmakuPendingTargetVideoPath = null;
  }

  void _tryStartPendingSpoilerDanmakuAnalysis() {
    if (_isDisposed) return;
    if (!_spoilerPreventionEnabled) {
      _clearPendingSpoilerDanmakuAnalysis();
      return;
    }
    if (_isSpoilerDanmakuAnalyzing) return;

    final analysisHash = _spoilerDanmakuPendingAnalysisHash;
    final requestConfig = _spoilerDanmakuPendingRequestConfig;
    final danmakuTexts = _spoilerDanmakuPendingTexts;
    final targetVideoPath = _spoilerDanmakuPendingTargetVideoPath;

    if (analysisHash == null ||
        requestConfig == null ||
        danmakuTexts == null ||
        danmakuTexts.isEmpty) {
      return;
    }

    if (_currentVideoPath != targetVideoPath) {
      _clearPendingSpoilerDanmakuAnalysis();
      return;
    }

    _spoilerDanmakuAnalysisDebounceTimer?.cancel();
    _spoilerDanmakuAnalysisDebounceTimer = null;
    _spoilerDanmakuPendingAnalysisHash = null;
    _spoilerDanmakuPendingRequestConfig = null;
    _spoilerDanmakuPendingTexts = null;
    _spoilerDanmakuPendingTargetVideoPath = null;

    _isSpoilerDanmakuAnalyzing = true;
    _spoilerDanmakuRunningAnalysisHash = analysisHash;

    unawaited(_runSpoilerDanmakuAnalysis(
      analysisHash: analysisHash,
      targetVideoPath: targetVideoPath,
      requestConfig: requestConfig,
      danmakuTexts: danmakuTexts,
    ));
  }

  List<String> _collectSpoilerAnalysisDanmakuTexts(
      List<Map<String, dynamic>> mergedList) {
    const int maxUniqueTexts = 1200;
    final results = <String>[];
    final seen = <String>{};

    for (final danmaku in mergedList) {
      final content = danmaku['content']?.toString() ?? '';
      final normalized = _normalizeSpoilerMatchText(content);
      if (normalized.isEmpty) continue;

      if (!seen.add(normalized)) continue;
      results.add(normalized);
      if (results.length >= maxUniqueTexts) {
        break;
      }
    }

    return results;
  }

  _SpoilerAiRequestConfig? _resolveSpoilerAiRequestConfig() {
    final resolvedModel = _spoilerAiModel.trim();
    final resolvedTemperature =
        _spoilerAiTemperature.clamp(0.0, 2.0).toDouble();
    final apiUrl = _spoilerAiApiUrl.trim();
    final apiKey = _spoilerAiApiKey.trim();
    if (apiUrl.isEmpty || apiKey.isEmpty || resolvedModel.isEmpty) {
      return null;
    }

    return _SpoilerAiRequestConfig(
      apiFormat: _spoilerAiApiFormat,
      apiUrl: apiUrl,
      apiKey: apiKey,
      model: resolvedModel,
      temperature: resolvedTemperature,
    );
  }

  String _computeSpoilerDanmakuAnalysisHash(
    List<String> danmakuTexts,
    _SpoilerAiRequestConfig requestConfig,
  ) {
    final buffer = StringBuffer();
    buffer.write(_currentVideoPath ?? '');
    buffer.write('|');
    buffer.write(_animeId?.toString() ?? '');
    buffer.write('|');
    buffer.write(_episodeId?.toString() ?? '');
    buffer.write('|');
    buffer.write('custom');
    buffer.write('|');
    buffer.write(requestConfig.apiFormat.name);
    buffer.write('|');
    buffer.write(requestConfig.apiUrl);
    buffer.write('|');
    buffer.write(requestConfig.model);
    buffer.write('|');
    buffer.write(requestConfig.temperature.toStringAsFixed(3));
    buffer.write('\n');
    for (final text in danmakuTexts) {
      buffer.write(text);
      buffer.write('\u0000');
    }
    return sha1.convert(utf8.encode(buffer.toString())).toString();
  }

  Future<void> _runSpoilerDanmakuAnalysis({
    required String analysisHash,
    required String? targetVideoPath,
    required _SpoilerAiRequestConfig requestConfig,
    required List<String> danmakuTexts,
  }) async {
    try {
      debugPrint('[防剧透] 开始AI分析弹幕，样本=${danmakuTexts.length}');
      final spoilerTexts =
          await DanmakuSpoilerFilterService.detectSpoilerDanmakuTexts(
        danmakuTexts: danmakuTexts,
        apiFormat: requestConfig.apiFormat,
        apiUrl: requestConfig.apiUrl,
        apiKey: requestConfig.apiKey,
        model: requestConfig.model,
        temperature: requestConfig.temperature,
        debugPrintResponse: _spoilerAiDebugPrintResponse,
      );

      if (_isDisposed) return;
      if (!_spoilerPreventionEnabled) return;
      if (_spoilerDanmakuRunningAnalysisHash != analysisHash) return;
      if (_currentVideoPath != targetVideoPath) return;

      final normalizedSet = <String>{};
      for (final text in spoilerTexts) {
        final normalized = _normalizeSpoilerMatchText(text);
        if (normalized.isNotEmpty) {
          normalizedSet.add(normalized);
        }
      }
      _spoilerDanmakuTexts = normalizedSet;
      debugPrint(
          '[防剧透] AI分析完成，返回=${spoilerTexts.length} 命中=${normalizedSet.length}');
      if (_spoilerAiDebugPrintResponse && normalizedSet.isNotEmpty) {
        final previewList = normalizedSet.take(200).toList();
        debugPrint(
          '[防剧透] 命中文本预览(${previewList.length}/${normalizedSet.length}): ${previewList.join('||')}',
        );
      }
    } catch (e, st) {
      debugPrint('[防剧透] AI分析失败: $e');
      debugPrintStack(stackTrace: st);
      // 失败时保留现有命中集合，避免反复清空导致过滤闪烁/失效
      if (_isDisposed) return;
      if (!_spoilerPreventionEnabled) return;
      if (_spoilerDanmakuRunningAnalysisHash != analysisHash) return;
      if (_currentVideoPath != targetVideoPath) return;
    } finally {
      if (_isDisposed) return;

      final isCurrentRun = _spoilerDanmakuRunningAnalysisHash == analysisHash;
      if (isCurrentRun) {
        _spoilerDanmakuRunningAnalysisHash = null;
        _isSpoilerDanmakuAnalyzing = false;
      }

      if (isCurrentRun &&
          _spoilerPreventionEnabled &&
          _currentVideoPath == targetVideoPath) {
        _updateMergedDanmakuList();
        unawaited(_prebuildGPUDanmakuCharsetIfNeeded());
      }

      if (isCurrentRun) {
        _tryStartPendingSpoilerDanmakuAnalysis();
      }
    }
  }

  // GPU弹幕字符集预构建（如果需要）
  Future<void> _prebuildGPUDanmakuCharsetIfNeeded() async {
    try {
      // 检查当前是否使用GPU弹幕内核
      final currentKernel = await PlayerKernelManager.getCurrentDanmakuKernel();
      if (currentKernel != 'GPU渲染') {
        return; // 不是GPU内核，跳过
      }

      if (_danmakuList.isEmpty) {
        return; // 没有弹幕数据，跳过
      }

      debugPrint('VideoPlayerState: 检测到GPU弹幕内核，开始预构建字符集');
      _addStatusMessage('正在优化GPU弹幕字符集...');

      // 使用过滤后的弹幕列表来预构建字符集，避免屏蔽词字符被包含
      final filteredDanmakuList = getFilteredDanmakuList();

      // 调用GPU弹幕覆盖层的预构建方法
      await GPUDanmakuOverlay.prebuildDanmakuCharset(filteredDanmakuList);

      debugPrint('VideoPlayerState: GPU弹幕字符集预构建完成');
    } catch (e) {
      debugPrint('VideoPlayerState: GPU弹幕字符集预构建失败: $e');
      // 不抛出异常，避免影响正常播放
    }
  }

  // 切换轨道启用状态
  double danmakuTrackOffset(String trackId) =>
      DanmakuTrackTiming.offsetOf(_danmakuTracks[trackId] ?? const {});

  void setDanmakuTrackOffset(String trackId, double offset) {
    if (_isDisposed || !offset.isFinite || trackId == 'timeline') return;
    final track = _danmakuTracks[trackId];
    if (track == null || danmakuTrackOffset(trackId) == offset) return;
    if (_requestSourceTrackChange(trackId, 'offset', offset)) return;
    track['timeOffset'] = offset;
    _updateMergedDanmakuList();
  }

  void toggleDanmakuTrack(String trackId, bool enabled) {
    if (_requestSourceTrackChange(trackId, 'enabled', enabled)) return;
    if (_danmakuTracks.containsKey(trackId)) {
      _danmakuTrackEnabled[trackId] = enabled;
      _updateMergedDanmakuList();
      _notifyListeners();
      debugPrint('弹幕轨道 $trackId ${enabled ? "启用" : "禁用"}');
    }
  }

  // 删除弹幕轨道
  void removeDanmakuTrack(String trackId) {
    if (_requestSourceTrackChange(trackId, 'detach', null)) return;
    if (trackId == 'dandanplay') {
      debugPrint('不能删除弹弹play轨道');
      return;
    }

    if (_danmakuTracks.containsKey(trackId)) {
      _danmakuTracks.remove(trackId);
      _danmakuTrackEnabled.remove(trackId);
      _updateMergedDanmakuList();
      _notifyListeners();
      debugPrint('删除弹幕轨道: $trackId');
    }
  }

  bool _requestSourceTrackChange(String trackId, String operation, Object? value) {
    final callback = _danmakuTracks[trackId]?['requestChange'] as Future<void> Function(String, Object?)?;
    if (callback == null) return false;
    unawaited(callback(operation,value).catchError((Object error,StackTrace stack) {
      FlutterError.reportError(FlutterErrorDetails(exception:error,stack:stack,library:'Source danmaku track control'));
    }));
    return true;
  }

  void removeSourceDanmakuTrack(String trackId) {
    final track = _danmakuTracks[trackId];
    if (track == null) return;
    if (trackId == 'dandanplay' || track['origin'] == 'auto_remote' || track['source'] == 'local') {
      for (final key in ['bindingId', 'bindingRevision', 'cacheKey', 'cacheRevision', 'requestChange']) {
        track.remove(key);
      }
      _notifyListeners();
      return;
    }
    if (track['usesMediaTimeline'] != true) return;
    _danmakuTracks.remove(trackId);
    _danmakuTrackEnabled.remove(trackId);
    _updateMergedDanmakuList();
    _notifyListeners();
  }

  // 在设置视频时长时更新状态
  void setVideoDuration(Duration duration) {
    _videoDuration = duration;
    _notifyListeners();
  }

  // 更新观看记录
  Future<void> _updateWatchHistory({bool forceRemoteSync = false}) async {
    final path = _currentVideoPath;
    if (path == null) return;
    final generation = _playbackGeneration;
    bool current() => !_isDisposed &&
        generation == _playbackGeneration &&
        path == _currentVideoPath;

    // 防止在播放器重置过程中更新历史记录
    if (_isResetting && !forceRemoteSync) {
      return;
    }

    if (_status == PlayerStatus.idle || _status == PlayerStatus.error) {
      return;
    }

    final bool isSharedRemoteStream =
        SharedRemoteHistoryHelper.isSharedRemoteStreamPath(path);

    try {
      // 使用 Provider 获取播放记录
      WatchHistoryItem? existingHistory;
      final WatchHistoryItem historyForRemoteSync;

      final watchHistoryProvider = _resolveWatchHistoryProvider();
      if (watchHistoryProvider != null) {
        existingHistory =
            await watchHistoryProvider.getHistoryItem(path);
      } else {
        // 不使用 Provider 更新状态，避免不必要的 UI 刷新
        existingHistory = await WatchHistoryDatabase.instance
            .getHistoryByFilePath(path);
      }

      if (!current()) return;
      if (existingHistory != null) {
        // On OHOS + MDK, resetPlayer already waits for a bounded exit
        // screenshot. Saving its final position must not start another
        // unbounded render request.
        // 使用当前缩略图路径，如果没有则尝试捕获一个
        String? thumbnailPath = _currentThumbnailPath;
        if (thumbnailPath == null || thumbnailPath.isEmpty) {
          thumbnailPath = existingHistory.thumbnailPath;
          if ((thumbnailPath == null || thumbnailPath.isEmpty) &&
              !_skipsThumbnailCaptureWhileResetting &&
              player.state == PlaybackState.playing &&
              !_usesWindowsPlatformVideoSurface) {
            // 仅在播放时尝试捕获
            // 仅在没有缩略图时才尝试捕获
            try {
              thumbnailPath = await _captureVideoFrameWithoutPausing();
              if (!current()) return;
              if (thumbnailPath != null) {
                _currentThumbnailPath = thumbnailPath;
              }
            } catch (e) {
              //debugPrint('自动捕获缩略图失败: $e');
            }
          }
        }

        // 更新现有记录
        // 对于Jellyfin流媒体，优先使用当前实例变量中的友好名称（如果有的话）
        String finalAnimeName = existingHistory.animeName;
        String? finalEpisodeTitle = existingHistory.episodeTitle;

        // 检查是否是流媒体并且当前有更好的名称
        final bool isJellyfinStream =
            path.startsWith('jellyfin://');
        final bool isEmbyStream = path.startsWith('emby://');
        if (isJellyfinStream || isEmbyStream || isSharedRemoteStream) {
          final animeNameCandidate =
              SharedRemoteHistoryHelper.firstNonEmptyString([
            SharedRemoteHistoryHelper.normalizeHistoryName(_animeTitle),
            SharedRemoteHistoryHelper.normalizeHistoryName(
                _initialHistoryItem?.animeName),
            SharedRemoteHistoryHelper.normalizeHistoryName(finalAnimeName),
          ]);
          if (animeNameCandidate != null) {
            finalAnimeName = animeNameCandidate;
          }

          final episodeTitleCandidate =
              SharedRemoteHistoryHelper.firstNonEmptyString([
            _episodeTitle,
            _initialHistoryItem?.episodeTitle,
            finalEpisodeTitle,
          ]);
          if (episodeTitleCandidate != null) {
            finalEpisodeTitle = episodeTitleCandidate;
          }
          debugPrint(
              'VideoPlayerState: 使用流媒体/共享媒体友好名称更新记录: $finalAnimeName - $finalEpisodeTitle');
        }

        final updatedHistory = existingHistory.copyWith(
          animeName: finalAnimeName,
          episodeTitle: finalEpisodeTitle,
          episodeId: _episodeId ??
              existingHistory.episodeId ??
              _initialHistoryItem?.episodeId, // 优先使用存储的 episodeId
          animeId: _animeId ??
              existingHistory.animeId ??
              _initialHistoryItem?.animeId, // 优先使用存储的 animeId
          watchProgress: _progress,
          lastPosition: _position.inMilliseconds,
          duration: _duration.inMilliseconds,
          lastWatchTime: DateTime.now(),
          thumbnailPath: thumbnailPath ?? _initialHistoryItem?.thumbnailPath,
        );

        // Jellyfin同步：如果是Jellyfin流媒体，同步播放进度（每秒同步一次）
        if (isJellyfinStream) {
          try {
            // 每秒同步一次，提供更及时的进度更新
            if (_position.inMilliseconds % 1000 < 100) {
              final syncService = JellyfinPlaybackSyncService();
              await syncService.syncCurrentProgress(_position.inMilliseconds);
            }
          } catch (e) {
            debugPrint('Jellyfin播放进度同步失败: $e');
          }
        }

        // Emby同步：如果是Emby流媒体，同步播放进度（每秒同步一次）
        if (isEmbyStream && current()) {
          try {
            // 每秒同步一次，提供更及时的进度更新
            if (_position.inMilliseconds % 1000 < 100) {
              final syncService = EmbyPlaybackSyncService();
              await syncService.syncCurrentProgress(_position.inMilliseconds);
            }
          } catch (e) {
            debugPrint('Emby播放进度同步失败: $e');
          }
        }

        // 通过 Provider 更新记录
        if (watchHistoryProvider != null) {
          await watchHistoryProvider.addOrUpdateHistory(updatedHistory);
        } else {
          // 直接使用数据库更新
          await WatchHistoryDatabase.instance
              .insertOrUpdateWatchHistory(updatedHistory);
        }
        historyForRemoteSync = updatedHistory;
      } else {
        // 如果记录不存在，创建新记录
        final fileName = path.split('/').last;

        // 尝试从文件名中提取初始动画名称
        String initialAnimeName = fileName.replaceAll(
            RegExp(r'\.(mp4|mkv|avi|mov|flv|wmv)$', caseSensitive: false), '');
        initialAnimeName =
            initialAnimeName.replaceAll(RegExp(r'[_\.-]'), ' ').trim();

        if (initialAnimeName.isEmpty) {
          initialAnimeName = "未知动画"; // 确保非空
        }

        // 尝试获取缩略图
        String? thumbnailPath = _currentThumbnailPath;
        if (thumbnailPath == null &&
            !_skipsThumbnailCaptureWhileResetting &&
            player.state == PlaybackState.playing &&
            !_usesWindowsPlatformVideoSurface) {
          // 仅在播放时尝试捕获
          try {
            thumbnailPath = await _captureVideoFrameWithoutPausing();
            if (!current()) return;
            if (thumbnailPath != null) {
              _currentThumbnailPath = thumbnailPath;
            }
          } catch (e) {
            //debugPrint('首次创建记录时捕获缩略图失败: $e');
          }
        }

        final newHistory = WatchHistoryItem(
          filePath: path,
          animeName: initialAnimeName,
          episodeId: _episodeId, // 使用从 historyItem 传入的 episodeId
          animeId: _animeId, // 使用从 historyItem 传入的 animeId
          watchProgress: _progress,
          lastPosition: _position.inMilliseconds,
          duration: _duration.inMilliseconds,
          lastWatchTime: DateTime.now(),
          thumbnailPath: thumbnailPath,
          isFromScan: false,
        );

        // 通过 Provider 添加记录
        if (watchHistoryProvider != null) {
          await watchHistoryProvider.addOrUpdateHistory(newHistory);
        } else {
          // 直接使用数据库添加
          await WatchHistoryDatabase.instance
              .insertOrUpdateWatchHistory(newHistory);
        }
        historyForRemoteSync = newHistory;
      }

      if (isSharedRemoteStream && current()) {
        try {
          await SharedRemotePlaybackSyncService.instance.syncProgress(
            videoUrl: path,
            positionMs: _position.inMilliseconds,
            durationMs: _duration.inMilliseconds,
            progress: _progress,
            force: forceRemoteSync,
          );
        } catch (e) {
          debugPrint('共享媒体播放进度同步失败: $e');
        }
      }

      // Provider-backed writes already notify the incremental sync service.
      if (globals.isDesktop && watchHistoryProvider == null) {
        unawaited(AutoSyncService.instance.scheduleSyncAfterLocalChange());
      }
      if (current()) {
        await _syncWebRemoteHistoryIfNeeded(
          historyForRemoteSync,
          force: forceRemoteSync,
        );
      }
    } catch (e) {
      debugPrint('更新观看记录时出错: $e');
    }
  }

  Future<void> _syncWebRemoteHistoryIfNeeded(
    WatchHistoryItem historyItem, {
    required bool force,
  }) async {
    if (!kIsWeb) return;

    final originalPath = _initialHistoryItem?.filePath ?? historyItem.filePath;
    if (originalPath.isEmpty) return;
    if (SharedRemoteHistoryHelper.isSharedRemoteStreamPath(originalPath)) {
      return;
    }
    if (originalPath.startsWith('jellyfin://') ||
        originalPath.startsWith('emby://')) {
      return;
    }
    if (originalPath.startsWith('blob:') || originalPath.startsWith('data:')) {
      return;
    }

    final resolvedPath = _resolveRemoteHistoryPath(originalPath);
    if (resolvedPath == null || resolvedPath.isEmpty) {
      return;
    }

    await WebRemoteHistorySyncService.instance.syncProgress(
      item: historyItem,
      filePathOverride: resolvedPath,
      positionMs: _position.inMilliseconds,
      durationMs: _duration.inMilliseconds,
      progress: _progress,
      force: force,
      clientUpdatedAt: DateTime.now(),
    );
  }

  String? _resolveRemoteHistoryPath(String originalPath) {
    final uri = Uri.tryParse(originalPath);
    if (uri == null) {
      return originalPath;
    }
    final pathLower = uri.path.toLowerCase();
    if (pathLower.contains('/api/media/local/manage/stream')) {
      final pathParam = uri.queryParameters['path'];
      if (pathParam != null && pathParam.trim().isNotEmpty) {
        return pathParam.trim();
      }
    }
    return originalPath;
  }

  // 添加一条新弹幕到当前列表
  void addDanmaku(Map<String, dynamic> danmaku) {
    if (danmaku.containsKey('time') && danmaku.containsKey('content')) {
      _danmakuList.add(_prepareDanmakuForDisplay(danmaku));
      // 按时间重新排序
      sortDanmakuTimeline(_danmakuList);
      _danmakuListVersion++;
      _notifyListeners();
    }
  }

  // 将一条新弹幕添加到指定的轨道，如果轨道不存在则创建
  void addDanmakuToNewTrack(Map<String, dynamic> danmaku,
      {String trackName = '我的弹幕'}) {
    if (danmaku.containsKey('time') && danmaku.containsKey('content')) {
      final trackId = 'local_$trackName';

      // 检查轨道是否存在
      if (!_danmakuTracks.containsKey(trackId)) {
        // 如果轨道不存在，创建新轨道
        _danmakuTracks[trackId] = {
          'name': trackName,
          'source': 'local',
          'danmakuList': <Map<String, dynamic>>[],
          'count': 0,
          'loadTime': DateTime.now(),
        };
        _danmakuTrackEnabled[trackId] = true; // 默认启用新轨道
      }

      // 添加弹幕到轨道
      final trackDanmaku =
          _danmakuTracks[trackId]!['danmakuList'] as List<Map<String, dynamic>>;
      // This entry point is used only after a local send succeeds. Normalize
      // the marker here as a final guard for callers whose server response
      // omits `isMe` (for example the remote-controller fallback payload).
      final localDanmaku = <String, dynamic>{...danmaku, 'isMe': true};
      trackDanmaku.add(localDanmaku);
      _danmakuTracks[trackId]!['count'] = trackDanmaku.length;

      // 重新计算合并后的弹幕列表
      _updateMergedDanmakuList(
        preserveOverlay: true,
        locallySentDanmaku: DanmakuTrackTiming.shift(
          localDanmaku, danmakuTrackOffset(trackId),
        ),
        locallySentTrackEnabled: _danmakuTrackEnabled[trackId] == true,
      );

    }
  }

  // 确保视频信息中包含格式化后的动画标题和集数标题
  static void _ensureVideoInfoTitles(Map<String, dynamic> videoInfo) {
    if (videoInfo['matches'] != null && videoInfo['matches'].isNotEmpty) {
      final match = videoInfo['matches'][0];
      // ... existing code ...
    }
  }

  bool isCurrentDanmakuEpisode(int episode, int generation) =>
      !_isDisposed &&
      !_isResetting &&
      hasVideo &&
      _playbackGeneration == generation &&
      _episodeId == episode;

  Future<void> showSendDanmakuDialog() async {
    final manager = DanmakuDialogManager();
    if (manager.handleSendDanmakuHotkey()) return;
    final context = _context;
    final generation = _playbackGeneration;
    if (context == null ||
        !context.mounted ||
        _isDisposed ||
        _isResetting ||
        _openingDanmakuDialogGeneration == generation) {
      return;
    }
    final episode = episodeId;
    if (episode == null || episode <= 0 || !hasVideo) {
      BlurSnackBar.show(context, '无法获取剧集信息，无法发送弹幕');
      return;
    }

    final target = player;
    bool current() =>
        identical(player, target) &&
        isCurrentDanmakuEpisode(episode, generation);

    // A shortcut may be pressed while play or pause is still in flight.
    // Serialize with that command and respect any newer user intent.
    _openingDanmakuDialogGeneration = generation;
    final resume = playbackRequested;
    int? intent;
    try {
      if (resume) {
        pause();
        intent = _playbackIntentGeneration;
      }
      final pending = _currentPlaybackCommand;
      if (pending != null) await pending.settled.future;
      if (!current() || !context.mounted || playbackRequested) return;
      await manager.showSendDanmakuDialog(
        context: context,
        episodeId: episode,
        currentTime: position.inMilliseconds / 1000,
        isCurrentEpisode: current,
        onDanmakuSent: (danmaku) {
          if (current()) addDanmakuToNewTrack(danmaku);
        },
        disableBackgroundDismiss: globals.isTabletLikeMobile && _isAppBarHidden,
      );
    } finally {
      if (_openingDanmakuDialogGeneration == generation) {
        _openingDanmakuDialogGeneration = null;
      }
      if (current() && isPaused && intent == _playbackIntentGeneration) {
        play();
        await _currentPlaybackCommand?.settled.future;
      }
    }
  }

  void _applyTimelineDanmakuTrackForCurrentVideo() {
    if (!_isTimelineDanmakuEnabled || _duration <= Duration.zero) {
      final removed = _danmakuTracks.remove('timeline');
      _danmakuTrackEnabled.remove('timeline');
      if (removed != null) _updateMergedDanmakuList();
      return;
    }

    final timelineDanmaku =
        TimelineDanmakuService.generateTimelineDanmaku(_duration);
    _danmakuTracks['timeline'] = {
      'name': timelineDanmaku['name'],
      'source': timelineDanmaku['source'],
      'danmakuList': timelineDanmaku['comments'],
      'count': timelineDanmaku['count'],
    };
    _danmakuTrackEnabled['timeline'] = true;
    _updateMergedDanmakuList();
  }

  // 切换时间轴告知弹幕轨道
  Future<void> toggleTimelineDanmaku(bool enabled) async {
    _isTimelineDanmakuEnabled = enabled;

    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(SettingsKeys.timelineDanmakuEnabled, enabled);
    } catch (e) {
      debugPrint('保存时间轴告知开关失败: $e');
    }

    _applyTimelineDanmakuTrackForCurrentVideo();
    _notifyListeners();
  }

  // 通知插件弹幕已加载，使用解析后的弹幕数据
  void _notifyPluginDanmakuLoaded(List<Map<String, dynamic>> parsedDanmaku) {
    if (_pluginService != null) {
      _pluginService!.eventBus.emitDanmakuLoaded({'danmaku': parsedDanmaku});
    } else {
      debugPrint('[DanmakuFilter] _pluginService 为 null，尝试重新获取...');
      if (_context != null && _context!.mounted) {
        try {
          final pluginService = _context!.read<PluginService>();
          _pluginService = pluginService;
          debugPrint('[DanmakuFilter] 重新获取 PluginService 成功');
          _pluginService!.eventBus
              .emitDanmakuLoaded({'danmaku': parsedDanmaku});
        } catch (e) {
          debugPrint('[DanmakuFilter] 重新获取 PluginService 失败: $e');
        }
      } else {
        debugPrint('[DanmakuFilter] _context 无效，无法重新获取 PluginService');
      }
    }
  }
}
