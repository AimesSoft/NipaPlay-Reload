part of video_player_state;

/// Timeline preview uses an extra background player to capture frames. Keep it
/// on MDK only: enabling the MDK preference must not start another libmpv
/// instance after the playback kernel is switched to MediaKit.
///
/// Not on Windows: there the second fvp player has no render target (fvp
/// renders only players mounted in the widget tree), its snapshot never
/// returns, and turning the preview on left the whole window not responding
/// (#967). A preview that works there needs another way to grab frames.
bool supportsTimelinePreviewForKernel(PlayerKernelType kernel) {
  if (!kIsWeb && defaultTargetPlatform == TargetPlatform.windows) return false;
  return kernel == PlayerKernelType.mdk;
}

extension VideoPlayerStateTimelinePreview on VideoPlayerState {
  bool get timelinePreviewEnabled => _timelinePreviewEnabled;

  Future<void> _loadTimelinePreviewSetting() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final stored = prefs.getBool(_timelinePreviewEnabledKey);
      final resolved = stored ?? false;
      if (_timelinePreviewEnabled != resolved) {
        _timelinePreviewEnabled = resolved;
        _notifyListeners();
      } else {
        _timelinePreviewEnabled = resolved;
      }
    } catch (e) {
      debugPrint('加载时间轴缩略图开关失败: $e');
      _timelinePreviewEnabled = false;
    }
  }

  Future<void> setTimelinePreviewEnabled(bool enabled) async {
    if (_isDisposed || _timelinePreviewEnabled == enabled) return;
    _timelinePreviewEnabled = enabled;
    final path = _currentVideoPath;
    if (!enabled) _resetTimelinePreviewState();
    final setup =
        enabled && path != null ? _setupTimelinePreviewForVideo(path) : null;
    _notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_timelinePreviewEnabled == enabled) {
        await SettingsAccess.persist(_timelinePreviewEnabledKey,
            () => prefs.setBool(_timelinePreviewEnabledKey, enabled));
      }
    } catch (e) {
      debugPrint('保存时间轴缩略图开关失败: $e');
    }
    await setup;
  }

  void _resetTimelinePreviewState() {
    _timelinePreviewSessionId++;
    _timelinePreviewSession?.dispose();
    _timelinePreviewSession = null;
  }

  Future<void> _setupTimelinePreviewForVideo(String path) async {
    _resetTimelinePreviewState();
    if (_isDisposed || !_timelinePreviewEnabled || kIsWeb) return;
    final kernel = PlayerFactory.getKernelType();
    if (!supportsTimelinePreviewForKernel(kernel) ||
        !_isTimelinePreviewSourceSupported(path)) {
      _notifyListeners();
      return;
    }

    final generation = _timelinePreviewSessionId;
    final source = _currentActualPlayUrl ?? path;
    if (source.isEmpty) return;
    final key = _currentVideoHash ?? md5.convert(utf8.encode(path)).toString();
    try {
      final appDir = await StorageService.getAppStorageDirectory();
      if (_isDisposed ||
          generation != _timelinePreviewSessionId ||
          _currentVideoPath != path ||
          !_timelinePreviewEnabled) {
        return;
      }

      final session = _timelinePreviewSession = TimelinePreviewSession(
        source: source,
        directory: Directory(p.join(appDir.path, 'timeline_thumbnails', key)),
        createPlayer: () => PlayerFactory().createPlayer(kernelType: kernel),
      );
      _notifyListeners();
      // Decoding a remote preview can open a second HTTP stream. Only open
      // one when a viewer requests a frame, never scan a network file eagerly.
      if (_looksLikeLocalFile(source)) unawaited(session.prefetch(_duration));
    } catch (error) {
      debugPrint('初始化时间轴预览失败 (${error.runtimeType})');
    }
  }

  bool _isTimelinePreviewSourceSupported(String path) {
    if (path.isEmpty || kIsWeb) return false;
    final lower = path.toLowerCase();

    if (lower.startsWith('jellyfin://') || lower.startsWith('emby://')) {
      return false;
    }

    if (lower.startsWith('sharedremote://')) {
      return true;
    }

    if (SharedRemoteHistoryHelper.isSharedRemoteStreamPath(path)) {
      return true;
    }

    if (MediaSourceUtils.isSmbPath(path)) {
      return true;
    }

    if (MediaSourceUtils.isNewWebDavPath(path)) {
      // The timeline uses the same resolved stream as playback. A stable
      // locator alone is not an input the native preview player can open.
      final source = Uri.tryParse(_currentActualPlayUrl ?? '');
      return source != null &&
          (source.scheme == 'http' || source.scheme == 'https') &&
          source.host.isNotEmpty;
    }

    if (_looksLikeLocalFile(path)) {
      return true;
    }

    if (lower.startsWith('http://') || lower.startsWith('https://')) {
      try {
        final resolved = WebDAVService.instance.resolveFileUrl(path);
        if (resolved != null) {
          return true;
        }
      } catch (_) {}
    }

    return false;
  }

  bool _looksLikeLocalFile(String path) {
    if (path.startsWith('file://')) return true;
    final uri = Uri.tryParse(path);
    if (uri == null) return true;
    if (uri.scheme.isEmpty) return true;
    if (Platform.isWindows && uri.scheme.length == 1) {
      // Windows 盘符
      return true;
    }
    return false;
  }

  Future<void> _clearTimelinePreviewFiles() async {
    final session = _timelinePreviewSession;
    _resetTimelinePreviewState();
    await session?.clear();
  }
}
