part of video_player_state;

extension VideoPlayerStateSubtitles on VideoPlayerState {
  Future<bool> selectEmbeddedAudioTrack(int index) async {
    final target = player;
    final generation = _playbackGeneration;
    final selected = await target.selectAudioTrack(index);
    if (!selected || _isDisposed || generation != _playbackGeneration ||
        !identical(player, target)) {
      return false;
    }
    _notifyListeners();
    return true;
  }

  void _attachPluginDanmakuFilter() {
    _detachPluginDanmakuFilter();

    final context = _context;
    if (context == null || !context.mounted) {
      return;
    }

    PluginService? pluginService;
    try {
      pluginService = context.read<PluginService>();
    } catch (_) {
      pluginService = null;
    }
    if (pluginService == null) {
      return;
    }

    _pluginService = pluginService;
    _pluginServiceListener = () {
      _syncPluginDanmakuBlockWords();
    };
    pluginService.addListener(_pluginServiceListener!);
    _syncPluginDanmakuBlockWords();

    // 注册播放器状态引用，供插件桥接调用
    PluginService.setPlayerState(this);
  }

  void _detachPluginDanmakuFilter() {
    final listener = _pluginServiceListener;
    final service = _pluginService;
    if (listener != null && service != null) {
      service.removeListener(listener);
    }
    _pluginServiceListener = null;
    _pluginService = null;
    _pluginDanmakuBlockWords = [];
    _rebuildDanmakuRules();

    // 清除播放器状态引用
    PluginService.clearPlayerState();
  }

  void _syncPluginDanmakuBlockWords() {
    final service = _pluginService;
    if (service == null) return;

    final words = service.activeDanmakuBlockWords;
    if (listEquals(words, _pluginDanmakuBlockWords)) {
      return;
    }
    _pluginDanmakuBlockWords = List.of(words);
    _rebuildDanmakuRules();
    _updateMergedDanmakuList();
  }

  // 更新指定的字幕轨道信息
  void _updateSubtitleTracksInfo(int trackIndex) {
    if (player.mediaInfo.subtitle == null ||
        trackIndex >= player.mediaInfo.subtitle!.length) {
      return;
    }

    final track = player.mediaInfo.subtitle![trackIndex];
    // 尝试从track中提取title和language
    String title = '轨道 $trackIndex';
    String language = '未知';

    final fullString = track.toString();
    if (fullString.contains('metadata: {')) {
      final metadataStart =
          fullString.indexOf('metadata: {') + 'metadata: {'.length;
      final metadataEnd = fullString.indexOf('}', metadataStart);

      if (metadataEnd > metadataStart) {
        final metadataStr = fullString.substring(metadataStart, metadataEnd);

        // 提取title
        final titleMatch = RegExp(r'title: ([^,}]+)').firstMatch(metadataStr);
        if (titleMatch != null) {
          title = titleMatch.group(1)?.trim() ?? title;
        }

        // 提取language
        final languageMatch =
            RegExp(r'language: ([^,}]+)').firstMatch(metadataStr);
        if (languageMatch != null) {
          language = languageMatch.group(1)?.trim() ?? language;
          // 获取映射后的语言名称
          language = getSubtitleLanguageName(language);
        }
      }
    }

    // 更新VideoPlayerState的字幕轨道信息
    _subtitleManager.updateSubtitleTrackInfo('embedded_subtitle_$trackIndex', {
      'index': trackIndex,
      'title': title,
      'language': language,
      'isActive': player.activeSubtitleTracks.contains(trackIndex)
    });

    // 清除外部字幕信息的激活状态
    if (_subtitleManager.currentExternalSubtitlePath == null &&
        player.activeSubtitleTracks.contains(trackIndex) &&
        _subtitleManager.subtitleTrackInfo.containsKey('external_subtitle')) {
      _subtitleManager
          .updateSubtitleTrackInfo('external_subtitle', {'isActive': false});
    }
  }

  // 更新所有字幕轨道信息
  void _updateAllSubtitleTracksInfo() {
    if (player.mediaInfo.subtitle == null) {
      return;
    }

    // 清除之前的内嵌字幕轨道信息
    for (final key in List.from(_subtitleManager.subtitleTrackInfo.keys)) {
      if (key.startsWith('embedded_subtitle_')) {
        _subtitleManager.subtitleTrackInfo.remove(key);
      }
    }

    // 更新所有内嵌字幕轨道信息
    for (var i = 0; i < player.mediaInfo.subtitle!.length; i++) {
      _updateSubtitleTracksInfo(i);
    }

    // 在更新完成后检查当前激活的字幕轨道并确保相应的信息被更新
    if (player.activeSubtitleTracks.isNotEmpty &&
        _subtitleManager.currentExternalSubtitlePath == null) {
      final activeIndex = player.activeSubtitleTracks.first;
      if (activeIndex >= 0 && activeIndex < player.mediaInfo.subtitle!.length) {
        // 激活的是内嵌字幕轨道
        _subtitleManager.updateSubtitleTrackInfo('embedded_subtitle', {
          'index': activeIndex,
          'title': player.mediaInfo.subtitle![activeIndex].toString(),
          'isActive': true,
        });

        // 通知字幕轨道变化
        _subtitleManager.onSubtitleTrackChanged();
      }
    }

    _notifyListeners();
  }

  // 设置当前外部字幕路径
  void setCurrentExternalSubtitlePath(String path) {
    _subtitleManager.setCurrentExternalSubtitlePath(path);
    //debugPrint('设置当前外部字幕路径: $path');
  }

  // 设置外部字幕并更新路径
  void setExternalSubtitle(String path, {bool isManualSetting = false}) {
    _subtitleManager.setExternalSubtitle(path,
        isManualSetting: isManualSetting);
    // Activation changes which kernel track owns the sid; the whole-block
    // mode must step aside for a kernel-rendered external ASS (and resume
    // for embedded tracks), so re-sync sub-visibility.
    applyEmbeddedSubtitleOverlayKernelState();
    _notifyListeners();
    if (isManualSetting && nextSubtitleSelection != null && currentVideoPath != null) {
      unawaited(nextSubtitleSelection!(currentVideoPath!, null, path));
    }
  }

  Future<void> selectEmbeddedSubtitleTrack(int trackIndex) async {
    final generation = _playbackGeneration;
    await _subtitleManager.selectEmbeddedSubtitleTrack(trackIndex);
    if (_isDisposed || generation != _playbackGeneration) return;
    _notifyListeners();
    if (nextSubtitleSelection != null && currentVideoPath != null) {
      unawaited(nextSubtitleSelection!(currentVideoPath!, trackIndex, null));
    }
  }

  Future<void> disableAllSubtitles() async {
    final generation = _playbackGeneration;
    await _subtitleManager.disableAllSubtitles();
    if (_isDisposed || generation != _playbackGeneration) return;
    _notifyListeners();
    if (nextSubtitleSelection != null && currentVideoPath != null) {
      unawaited(nextSubtitleSelection!(currentVideoPath!, -1, null));
    }
  }

  // 强制设置外部字幕（手动操作）
  void forceSetExternalSubtitle(String path) {
    _subtitleManager.forceSetExternalSubtitle(path);
    applyEmbeddedSubtitleOverlayKernelState();
    _notifyListeners();
    if (nextSubtitleSelection != null && currentVideoPath != null) {
      unawaited(nextSubtitleSelection!(currentVideoPath!, null, path));
    }
  }

  /// Pickers can close their parent menu on tablets. Keep the write tied to
  /// this playback while letting the menu itself be disposed.
  Future<bool> mountPickedSubtitle(
    String video,
    Map<String, dynamic> entry, {
    bool stack = false,
  }) async {
    if (_isDisposed || currentVideoPath != video) return false;
    final generation = _playbackGeneration;
    final path = entry['path'] as String;
    final name = entry['name'] as String?;
    final saved = await SubtitleService().mergeExternalSubtitles(
      video,
      [entry],
      registerOnly: true,
    );
    if (_isDisposed ||
        _playbackGeneration != generation ||
        currentVideoPath != video) {
      return false;
    }
    if (!saved) throw StateError('无法保存字幕记录');
    if (stack) {
      await addExternalSubtitleToStack(path, displayName: name);
    } else {
      if (name != null) _subtitleManager.registerPathDisplayName(path, name);
      forceSetExternalSubtitle(path);
    }
    return !_isDisposed &&
        _playbackGeneration == generation &&
        currentVideoPath == video &&
        activeExternalSubtitlePaths.contains(path);
  }

  Future<void> removeSubtitleMenuEntry(String path) async {
    final video = currentVideoPath;
    if (video == null || _isDisposed) return;
    if (activeExternalSubtitlePaths.contains(path)) {
      await removeExternalSubtitle(path);
    }
    await SubtitleService().removeExternalSubtitleByPath(video, path);
  }

  // 桥接方法：预加载字幕文件
  Future<void> preloadSubtitleFile(String path) async {
    await _subtitleManager.preloadSubtitleFile(path);
  }

  // 桥接方法：叠加挂载外部字幕到堆栈（多挂，可带显示名）
  Future<void> addExternalSubtitleToStack(String path,
      {String? displayName}) async {
    final generation = _playbackGeneration;
    await _subtitleManager.addExternalSubtitleToStack(path,
        displayName: displayName);
    if (_isDisposed ||
        generation != _playbackGeneration ||
        !activeExternalSubtitlePaths.contains(path)) {
      return;
    }
    _notifyListeners();
    if (nextSubtitleSelection != null && currentVideoPath != null) {
      await nextSubtitleSelection!(currentVideoPath!, null, path);
    }
  }

  Future<void> registerNextSubtitleCandidate(String path, String title) =>
      _subtitleManager.registerExternalSubtitleCandidate(path, displayName: title);

  Future<void> addNextSubtitle(String path, String title) async {
    await _subtitleManager.addExternalSubtitleToStack(path, displayName: title);
    _notifyListeners();
  }

  // 桥接方法：取消挂载外部字幕（从叠层/内核移除）
  Future<void> removeExternalSubtitle(String path) async {
    final generation = _playbackGeneration;
    await _subtitleManager.removeExternalSubtitleFromStack(path);
    if (_isDisposed || generation != _playbackGeneration) return;
    _notifyListeners();
    if (nextSubtitleSelection != null && currentVideoPath != null) {
      await nextSubtitleSelection!(currentVideoPath!,
          player.activeSubtitleTracks.firstOrNull ?? -1, getActiveExternalSubtitlePath());
    }
  }

  // 桥接方法：获取当前活跃的外部字幕文件路径
  String? getActiveExternalSubtitlePath() {
    return _subtitleManager.getActiveExternalSubtitlePath();
  }

  // 桥接方法：获取当前显示的字幕文本
  String getCurrentSubtitleText() {
    return _subtitleManager.getCurrentSubtitleText();
  }

  // ---- 多字幕分块渲染桥接：每条外挂字幕独立的时轴延迟/位置/边距 ----

  /// 全部活跃的外挂字幕路径（有序，多挂时逐条叠加渲染）
  List<String> get activeExternalSubtitlePaths =>
      _subtitleManager.getAllActiveExternalSubtitlePaths();

  /// 查询单条字幕在指定时间点的文本
  String pathSubtitleTextAt(String path, int positionMs) =>
      _subtitleManager.pathSubtitleTextAt(path, positionMs);

  /// 叠层里这条外挂字幕的总偏移（毫秒）：SRT/VTT 含共用的 SRT 偏移
  int overlaySubtitleDelayMs(String path) =>
      _subtitleManager.overlayDelayMs(path);

  /// 叠层此刻给出的这条外挂字幕的那一行（已按偏移）
  String overlaySubtitleTextAt(String path, int playbackMs) =>
      _subtitleManager.overlayTextAt(path, playbackMs);

  /// 某条字幕的显示名（无登记时回退文件名）
  String externalSubtitleDisplayName(String path) =>
      _subtitleManager.displayNameForPath(path);

  /// 某条字幕的时轴延迟（秒；正值延后，负值提前）
  double pathSubtitleDelaySeconds(String path) =>
      _subtitleManager.pathDelaySeconds(path);

  void setPathSubtitleDelaySeconds(String path, double seconds) {
    _subtitleManager.setPathDelaySeconds(path, seconds);
    _notifyListeners();
  }

  /// 某条字幕的垂直位置（0=屏幕顶 100=屏幕底）
  double pathSubtitlePosition(String path) =>
      _subtitleManager.pathPosition(path);

  /// 该外挂字幕是否走 App 叠层渲染（false = 内核轨，libmpv ASS）
  bool externalSubtitleRenderedInApp(String path) =>
      _subtitleManager.externalSubtitleRenderedInApp(path);

  void setPathSubtitlePosition(String path, double position) {
    _subtitleManager.setPathPosition(path, position);
    _notifyListeners();
  }

  /// 某条字幕的水平边距（逻辑像素）
  double pathSubtitleMarginX(String path) =>
      _subtitleManager.pathMarginX(path);

  void setPathSubtitleMarginX(String path, double marginX) {
    _subtitleManager.setPathMarginX(path, marginX);
    _notifyListeners();
  }

  // 桥接方法：判断当前外挂字幕是否使用应用内叠层渲染
  bool shouldRenderCurrentExternalSubtitleInApp() {
    return _subtitleManager.shouldRenderCurrentExternalSubtitleInApp();
  }

  // 桥接方法：获取指定时间点的外挂字幕文本
  String getCurrentExternalSubtitleTextAt(int positionMs) {
    return _subtitleManager.getCurrentExternalSubtitleTextAt(positionMs);
  }

  // 桥接方法：当字幕轨道改变时调用
  void onSubtitleTrackChanged() {
    _subtitleManager.onSubtitleTrackChanged();
  }

  // ---- Whole-block embedded subtitle mode (bilingual, non-overlapping) ----

  /// Whether whole-block mode is enabled. With it on, the kernel only
  /// decodes (sub-visibility=no) while the app renders the whole block from
  /// sub-text polling: the position slider moves the entire block so the
  /// authored bilingual line gap never collapses, and the horizontal margin
  /// applies in screen pixels regardless of the script's PlayRes.
  ///
  /// Exception: while a kernel-rendered external ASS/SSA is active the mode
  /// steps aside (see [isKernelRenderedExternalAssActive]) so libass keeps
  /// rendering that track with its script styles.
  bool get embeddedSubtitleOverlayMode => _embeddedSubtitleOverlayMode;

  /// Whether the currently active external subtitle is a kernel-track
  /// ASS/SSA. Whole-block mode only serves embedded tracks — an external
  /// ASS is rendered by libass with script-dominant styling; flattening it
  /// through sub-visibility=no + a sub-text text block would strip \pos
  /// positioning and colors.
  bool get isKernelRenderedExternalAssActive =>
      _subtitleManager.isKernelRenderedExternalAssActive();

  bool get hasActiveNativeExternalSubtitle =>
      _subtitleManager.hasActiveNativeExternalSubtitle;

  bool get hasActiveSubtitles =>
      player.activeSubtitleTracks.isNotEmpty ||
      activeExternalSubtitlePaths.isNotEmpty ||
      hasActiveNativeExternalSubtitle;

  // Media Kit excludes native sidecars from activeSubtitleTracks. An app
  // stack can share the screen with a confirmed embedded track, while an
  // auto-selected native copy of the sidecar must stay hidden.
  bool get _hasAppOnlyExternalStack =>
      shouldRenderCurrentExternalSubtitleInApp() &&
      !hasActiveNativeExternalSubtitle;

  bool get shouldRenderEmbeddedSubtitleOverlay =>
      _embeddedSubtitleOverlayMode &&
      !isKernelRenderedExternalAssActive &&
      !_hasAppOnlyExternalStack;

  Future<void> setEmbeddedSubtitleOverlayMode(bool enabled) async {
    if (_embeddedSubtitleOverlayMode == enabled) return;
    _embeddedSubtitleOverlayMode = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_embeddedSubtitleOverlayModeKey, enabled);
    applyEmbeddedSubtitleOverlayKernelState();
    _notifyListeners();
  }

  /// Whole-block text for the current position (kernel sub-text polling;
  /// empty = no subtitle right now).
  String get embeddedSubtitleOverlayText => _embeddedSubtitleOverlayText;

  /// The text actually rendered: bilingual line order auto-correction.
  /// The kernel orders sub-text lines by event order, which may put the
  /// Japanese line first. Lines containing kana are treated as the original
  /// (bottom), pure-Han lines as the translation (top); when there is no
  /// kana evidence the kernel order is kept.
  String get embeddedSubtitleOverlayDisplayText {
    final text = _embeddedSubtitleOverlayText;
    if (!text.contains('\n')) return text;
    final lines = text.split('\n');
    bool hasKana(String s) {
      for (final r in s.runes) {
        if ((r >= 0x3041 && r <= 0x309F) || // Hiragana
            (r >= 0x30A0 && r <= 0x30FF) || // Katakana
            (r >= 0x31F0 && r <= 0x31FF) || // Katakana phonetic extensions
            (r >= 0xFF66 && r <= 0xFF9D)) {
          // Halfwidth katakana
          return true;
        }
      }
      return false;
    }

    final kanaCount = lines.where(hasKana).length;
    if (kanaCount == 0 || kanaCount == lines.length) return text;
    final japanese = lines.where(hasKana).toList();
    final chinese = lines.where((l) => !hasKana(l)).toList();
    return [...chinese, ...japanese].join('\n');
  }

  /// Sync the kernel render switch with the current mode. Idempotent; call
  /// after mode toggles, video open, kernel hot-swap, and external-subtitle
  /// activation changes. Media Kit hides its renderer for the embedded
  /// whole-block mode or an app-only external stack. Native external ASS
  /// stacks keep libass rendering, including when an SRT is stacked over it.
  void applyEmbeddedSubtitleOverlayKernelState() {
    if (kIsWeb || _isDisposed) return;
    try {
      final renderEmbedded = shouldRenderEmbeddedSubtitleOverlay;
      final hideSidecar =
          _hasAppOnlyExternalStack && player.activeSubtitleTracks.isEmpty;
      if (player.getPlayerKernelName() == 'Media Kit' &&
          (renderEmbedded || hideSidecar)) {
        player.setProperty('sub-visibility', 'no');
      } else {
        player.setProperty('sub-visibility', 'yes');
      }
      if (!renderEmbedded && _embeddedSubtitleOverlayText.isNotEmpty) {
        _embeddedSubtitleOverlayText = '';
        _notifyListeners();
      }
    } catch (e) {
      debugPrint('VideoPlayerState: sync whole-block kernel state failed: $e');
    }
  }

  /// Throttled poll entry from the position ticker (~8Hz, notifies only on
  /// text change).
  void pollEmbeddedSubtitleOverlayText() {
    if (!_embeddedSubtitleOverlayMode || kIsWeb || _isDisposed) return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (nowMs - _lastEmbeddedSubTextPollMs < 120) return;
    _lastEmbeddedSubTextPollMs = nowMs;
    unawaited(_pollEmbeddedSubtitleOverlayText());
  }

  /// Reduced-frequency poll while paused (800ms): keeps the text fresh when
  /// the user drags style sliders on a paused frame — otherwise the stale
  /// line can be pushed off-frame by a kernel style recompute and the user
  /// perceives "subtitle vanished until the next seek".
  void pollEmbeddedSubtitleOverlayTextPaused() {
    if (!_embeddedSubtitleOverlayMode || kIsWeb || _isDisposed) return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (nowMs - _lastEmbeddedSubTextPollMs < 800) return;
    _lastEmbeddedSubTextPollMs = nowMs;
    unawaited(_pollEmbeddedSubtitleOverlayText());
  }

  Future<void> _pollEmbeddedSubtitleOverlayText() async {
    try {
      // External subtitles already have a renderer. Clear any embedded
      // text collected before the switch instead of duplicating their cues.
      if (!shouldRenderEmbeddedSubtitleOverlay) {
        if (_embeddedSubtitleOverlayText.isNotEmpty) {
          _embeddedSubtitleOverlayText = '';
          _notifyListeners();
        }
        return;
      }
      final text = await player.getLiveProperty('sub-text') ?? '';
      // A subtitle selection can change while the native read is in flight.
      if (_isDisposed || !shouldRenderEmbeddedSubtitleOverlay) return;
      final trimmed = text.trim();
      if (trimmed == _embeddedSubtitleOverlayText) return;
      _embeddedSubtitleOverlayText = trimmed;
      _notifyListeners();
    } catch (_) {}
  }

  /// Test-only: inject the whole-block text directly (bypasses the real
  /// clock throttle so widget tests on FakeAsync can drive it with pump).
  @visibleForTesting
  void debugSetEmbeddedSubtitleOverlayText(String text) {
    _embeddedSubtitleOverlayText = text;
    _notifyListeners();
  }

  // 桥接方法：获取缓存的字幕内容
  List<dynamic>? getCachedSubtitle(String path) {
    return _subtitleManager.getCachedSubtitle(path);
  }

  // 桥接方法：获取弹幕/字幕轨道信息
  Map<String, Map<String, dynamic>> get danmakuTrackInfo =>
      _subtitleManager.subtitleTrackInfo;

  // 桥接方法：更新弹幕/字幕轨道信息
  void updateDanmakuTrackInfo(String key, Map<String, dynamic> info) {
    _subtitleManager.updateSubtitleTrackInfo(key, info);
  }

  // 桥接方法：清除弹幕/字幕轨道信息
  void clearDanmakuTrackInfo() {
    _subtitleManager.clearSubtitleTrackInfo();
  }

  /// 重新触发自动检测并加载字幕（清除字幕缓存后调用）
  Future<void> redetectAndLoadSubtitle(String videoPath) =>
      _subtitleManager.autoDetectAndLoadSubtitle(videoPath);

  // 自动检测并加载同名字幕文件
  Future<void> _autoDetectAndLoadSubtitle(String videoPath) async {
    // 此方法不再需要，我们使用subtitleManager的方法代替
    await _subtitleManager.autoDetectAndLoadSubtitle(videoPath);
  }

  // 加载顶部弹幕屏蔽设置
  Future<void> _loadBlockTopDanmaku() async {
    final prefs = await SharedPreferences.getInstance();
    _blockTopDanmaku = prefs.getBool(SettingsKeys.blockTopDanmaku) ?? false;
    _notifyListeners();
  }

  // 设置顶部弹幕屏蔽
  Future<void> setBlockTopDanmaku(bool block) async {
    if (_blockTopDanmaku != block) {
      _blockTopDanmaku = block;
      final prefs = await SharedPreferences.getInstance();
      await SettingsAccess.persist(SettingsKeys.blockTopDanmaku, () => prefs.setBool(SettingsKeys.blockTopDanmaku, block));
      _updateMergedDanmakuList();
    }
  }

  // 加载底部弹幕屏蔽设置
  Future<void> _loadBlockBottomDanmaku() async {
    final prefs = await SharedPreferences.getInstance();
    _blockBottomDanmaku = prefs.getBool(SettingsKeys.blockBottomDanmaku) ?? false;
    _notifyListeners();
  }

  // 设置底部弹幕屏蔽
  Future<void> setBlockBottomDanmaku(bool block) async {
    if (_blockBottomDanmaku != block) {
      _blockBottomDanmaku = block;
      final prefs = await SharedPreferences.getInstance();
      await SettingsAccess.persist(SettingsKeys.blockBottomDanmaku, () => prefs.setBool(SettingsKeys.blockBottomDanmaku, block));
      _updateMergedDanmakuList();
    }
  }

  // 加载滚动弹幕屏蔽设置
  Future<void> _loadBlockScrollDanmaku() async {
    final prefs = await SharedPreferences.getInstance();
    _blockScrollDanmaku = prefs.getBool(SettingsKeys.blockScrollDanmaku) ?? false;
    _notifyListeners();
  }

  // 设置滚动弹幕屏蔽
  Future<void> setBlockScrollDanmaku(bool block) async {
    if (_blockScrollDanmaku != block) {
      _blockScrollDanmaku = block;
      final prefs = await SharedPreferences.getInstance();
      await SettingsAccess.persist(SettingsKeys.blockScrollDanmaku, () => prefs.setBool(SettingsKeys.blockScrollDanmaku, block));
      _updateMergedDanmakuList();
    }
  }

  // 加载弹幕屏蔽词列表
  Future<void> _loadDanmakuBlockWords() async {
    final prefs = await SharedPreferences.getInstance();
    final blockWordsJson = prefs.getString(SettingsKeys.danmakuBlockWords);
    if (blockWordsJson != null && blockWordsJson.isNotEmpty) {
      try {
        final List<dynamic> decodedList = json.decode(blockWordsJson);
        _danmakuBlockWords = decodedList.map((e) => e.toString()).toList();
      } catch (e) {
        debugPrint('加载弹幕屏蔽词失败: $e');
        _danmakuBlockWords = [];
      }
    } else {
      _danmakuBlockWords = [];
    }
    _rebuildDanmakuRules();
    _notifyListeners();
  }

  String _normalizeSpoilerMatchText(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return '';
    return trimmed.replaceAll(RegExp(r'\s+'), ' ');
  }

  Future<void> _loadSpoilerPreventionEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    _spoilerPreventionEnabled =
        prefs.getBool(SettingsKeys.spoilerPreventionEnabled) ?? false;
    _notifyListeners();
  }

  Future<void> setSpoilerPreventionEnabled(bool enabled) async {
    if (_spoilerPreventionEnabled == enabled) {
      return;
    }
    if (enabled && !spoilerAiConfigReady) {
      debugPrint('[防剧透] 未配置AI接口，无法启用防剧透模式');
      return;
    }
    _spoilerPreventionEnabled = enabled;

    final prefs = await SharedPreferences.getInstance();
    await SettingsAccess.persist(SettingsKeys.spoilerPreventionEnabled, () => prefs.setBool(SettingsKeys.spoilerPreventionEnabled, enabled));

    _isSpoilerDanmakuAnalyzing = false;
    _spoilerDanmakuAnalysisHash = null;
    _spoilerDanmakuRunningAnalysisHash = null;
    _spoilerDanmakuTexts = <String>{};
    _spoilerDanmakuAnalysisDebounceTimer?.cancel();
    _spoilerDanmakuAnalysisDebounceTimer = null;
    _spoilerDanmakuPendingAnalysisHash = null;
    _spoilerDanmakuPendingRequestConfig = null;
    _spoilerDanmakuPendingTexts = null;
    _spoilerDanmakuPendingTargetVideoPath = null;

    _updateMergedDanmakuList();
  }

  SpoilerAiApiFormat _parseSpoilerAiApiFormat(String? raw) {
    switch ((raw ?? '').trim().toLowerCase()) {
      case 'gemini':
        return SpoilerAiApiFormat.gemini;
      case 'openai':
      default:
        return SpoilerAiApiFormat.openai;
    }
  }

  String _spoilerAiApiFormatToPrefs(SpoilerAiApiFormat format) {
    switch (format) {
      case SpoilerAiApiFormat.gemini:
        return 'gemini';
      case SpoilerAiApiFormat.openai:
        return 'openai';
    }
  }

  void _resetSpoilerDanmakuAnalysisForConfigChange() {
    _isSpoilerDanmakuAnalyzing = false;
    _spoilerDanmakuAnalysisHash = null;
    _spoilerDanmakuRunningAnalysisHash = null;
    _spoilerDanmakuTexts = <String>{};
    _spoilerDanmakuAnalysisDebounceTimer?.cancel();
    _spoilerDanmakuAnalysisDebounceTimer = null;
    _spoilerDanmakuPendingAnalysisHash = null;
    _spoilerDanmakuPendingRequestConfig = null;
    _spoilerDanmakuPendingTexts = null;
    _spoilerDanmakuPendingTargetVideoPath = null;
  }

  Future<void> _loadSpoilerAiSettings() async {
    final prefs = await SharedPreferences.getInstance();
    final storedUseCustomKey = prefs.getBool(SettingsKeys.spoilerAiUseCustomKey);
    if (storedUseCustomKey != true) {
      _spoilerAiUseCustomKey = true;
      await prefs.setBool(SettingsKeys.spoilerAiUseCustomKey, true);
    } else {
      _spoilerAiUseCustomKey = true;
    }
    _spoilerAiApiFormat =
        _parseSpoilerAiApiFormat(prefs.getString(SettingsKeys.spoilerAiApiFormat));
    _spoilerAiApiUrl = prefs.getString(SettingsKeys.spoilerAiApiUrl) ?? '';
    _spoilerAiApiKey = (await CredentialStore.instance.read(prefs, SettingsKeys.spoilerAiApiKey)) ?? '';
    _spoilerAiModel = prefs.getString(SettingsKeys.spoilerAiModel) ?? 'gpt-5';
    final temp = prefs.getDouble(SettingsKeys.spoilerAiTemperature) ?? 0.5;
    _spoilerAiTemperature = temp.clamp(0.0, 2.0).toDouble();
    _spoilerAiDebugPrintResponse =
        prefs.getBool(SettingsKeys.spoilerAiDebugPrintResponse) ?? false;
    if (_spoilerPreventionEnabled && !spoilerAiConfigReady) {
      _spoilerPreventionEnabled = false;
      await SettingsAccess.persist(SettingsKeys.spoilerPreventionEnabled, () => prefs.setBool(SettingsKeys.spoilerPreventionEnabled, false), migration: true);
    }
    _notifyListeners();
  }

  Future<void> updateSpoilerAiSettings({
    bool? useCustomKey,
    SpoilerAiApiFormat? apiFormat,
    String? apiUrl,
    String? apiKey,
    String? model,
    double? temperature,
    bool? debugPrintResponse,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    bool shouldRestartAnalysis = false;
    bool changed = false;

    if (useCustomKey != null && _spoilerAiUseCustomKey != true) {
      _spoilerAiUseCustomKey = true;
      await prefs.setBool(SettingsKeys.spoilerAiUseCustomKey, true);
      changed = true;
      shouldRestartAnalysis = true;
    }

    if (apiFormat != null && _spoilerAiApiFormat != apiFormat) {
      _spoilerAiApiFormat = apiFormat;
      await SettingsAccess.persist(SettingsKeys.spoilerAiApiFormat, () => prefs.setString(
        SettingsKeys.spoilerAiApiFormat,
        _spoilerAiApiFormatToPrefs(apiFormat),
      ));
      changed = true;
      shouldRestartAnalysis = true;
    }

    if (apiUrl != null && _spoilerAiApiUrl != apiUrl) {
      _spoilerAiApiUrl = apiUrl;
      await SettingsAccess.persist(SettingsKeys.spoilerAiApiUrl, () => prefs.setString(SettingsKeys.spoilerAiApiUrl, apiUrl));
      changed = true;
      shouldRestartAnalysis = true;
    }

    if (apiKey != null && _spoilerAiApiKey != apiKey) {
      _spoilerAiApiKey = apiKey;
      await CredentialStore.instance.write(prefs, SettingsKeys.spoilerAiApiKey, apiKey);
      changed = true;
      shouldRestartAnalysis = true;
    }

    if (model != null && _spoilerAiModel != model) {
      _spoilerAiModel = model;
      await SettingsAccess.persist(SettingsKeys.spoilerAiModel, () => prefs.setString(SettingsKeys.spoilerAiModel, model));
      changed = true;
      shouldRestartAnalysis = true;
    }

    if (temperature != null) {
      final resolved = temperature.clamp(0.0, 2.0).toDouble();
      if ((_spoilerAiTemperature - resolved).abs() > 0.0001) {
        _spoilerAiTemperature = resolved;
        await SettingsAccess.persist(SettingsKeys.spoilerAiTemperature, () => prefs.setDouble(SettingsKeys.spoilerAiTemperature, resolved));
        changed = true;
        shouldRestartAnalysis = true;
      }
    }

    if (debugPrintResponse != null &&
        _spoilerAiDebugPrintResponse != debugPrintResponse) {
      _spoilerAiDebugPrintResponse = debugPrintResponse;
      await SettingsAccess.persist(SettingsKeys.spoilerAiDebugPrintResponse, () => prefs.setBool(SettingsKeys.spoilerAiDebugPrintResponse, debugPrintResponse));
      changed = true;
    }

    if (!changed) {
      return;
    }

    if (shouldRestartAnalysis) {
      _resetSpoilerDanmakuAnalysisForConfigChange();
      if (_spoilerPreventionEnabled) {
        _updateMergedDanmakuList();
        return;
      }
    }

    _notifyListeners();
  }

  Future<void> setSpoilerAiUseCustomKey(bool enabled) async {
    await updateSpoilerAiSettings(useCustomKey: true);
  }

  Future<void> setSpoilerAiApiFormat(SpoilerAiApiFormat format) async {
    await updateSpoilerAiSettings(apiFormat: format);
  }

  Future<void> setSpoilerAiApiUrl(String url) async {
    await updateSpoilerAiSettings(apiUrl: url);
  }

  Future<void> setSpoilerAiApiKey(String apiKey) async {
    await updateSpoilerAiSettings(apiKey: apiKey);
  }

  Future<void> setSpoilerAiModel(String model) async {
    await updateSpoilerAiSettings(model: model);
  }

  Future<void> setSpoilerAiTemperature(double temperature) async {
    await updateSpoilerAiSettings(temperature: temperature);
  }

  Future<void> setSpoilerAiDebugPrintResponse(bool enabled) async {
    await updateSpoilerAiSettings(debugPrintResponse: enabled);
  }

  // 添加弹幕屏蔽词
  Future<void> setDanmakuBlockWords(List<String> words) async {
    _danmakuBlockWords = words.where((word) => word.isNotEmpty).toSet().toList();
    await _saveDanmakuBlockWords();
    _updateMergedDanmakuList();
  }

  Future<void> addDanmakuBlockWord(String word) async {
    if (word.isNotEmpty && !_danmakuBlockWords.contains(word)) {
      _danmakuBlockWords.add(word);
      await _saveDanmakuBlockWords();
      _updateMergedDanmakuList();
    }
  }

  // 移除弹幕屏蔽词
  Future<void> removeDanmakuBlockWord(String word) async {
    if (_danmakuBlockWords.contains(word)) {
      _danmakuBlockWords.remove(word);
      await _saveDanmakuBlockWords();
      _updateMergedDanmakuList();
    }
  }

  // 保存弹幕屏蔽词列表
  Future<void> _saveDanmakuBlockWords() async {
    _rebuildDanmakuRules();
    final prefs = await SharedPreferences.getInstance();
    final blockWordsJson = json.encode(_danmakuBlockWords);
    await SettingsAccess.persist(SettingsKeys.danmakuBlockWords, () => prefs.setString(SettingsKeys.danmakuBlockWords, blockWordsJson));
  }

  void _rebuildDanmakuRules() {
    _danmakuRules = DanmakuBlockRules([
      ..._danmakuBlockWords,
      ..._pluginDanmakuBlockWords,
    ]);
  }

  bool shouldBlockDanmaku(Map<String, dynamic> danmaku) {
    if (_blockTopDanmaku || _blockBottomDanmaku || _blockScrollDanmaku) {
      final raw = danmaku['type'] ?? danmaku['y'];
      final code = raw is num ? raw.toInt() : int.tryParse(raw.toString());
      final type = code != null
          ? DanmakuMode.fromCode(code).typeName
          : DanmakuMode.fromTypeName(raw?.toString()).typeName;
      if (_blockTopDanmaku && type == 'top') return true;
      if (_blockBottomDanmaku && type == 'bottom') return true;
      if (_blockScrollDanmaku && type == 'scroll') return true;
    }

    final hasSpoilers = _spoilerPreventionEnabled && _spoilerDanmakuTexts.isNotEmpty;
    if (!hasSpoilers && _danmakuRules.isEmpty) return false;
    final content = (danmaku['content'] ?? danmaku['c'])?.toString() ?? '';
    if (hasSpoilers && _spoilerDanmakuTexts.contains(_normalizeSpoilerMatchText(content))) {
      return true;
    }
    return _danmakuRules.matches(content);
  }
}
