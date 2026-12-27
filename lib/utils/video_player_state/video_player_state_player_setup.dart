part of video_player_state;

@visibleForTesting
String preferredPlaybackErrorDetail({
  String? specificError,
  String? mediaLoadError,
  required Object fallback,
}) {
  for (final candidate in <String?>[specificError, mediaLoadError]) {
    final detail = candidate?.trim();
    if (detail != null && detail.isNotEmpty) {
      return detail;
    }
  }
  return fallback.toString();
}

enum _SetupStage {
  reset,
  prepare,
  texture,
  metadata,
  subtitles,
  resume,
  seek,
  history,
  danmaku,
  ready,
}

extension VideoPlayerStatePlayerSetup on VideoPlayerState {
  Future<void> initializePlayer(
    String videoPath, {
    WatchHistoryItem? historyItem,
    String? historyFilePath,
    String? actualPlayUrl,
    PlaybackSession? playbackSession,
    EmbyResolvedTrackBundle? embyTrackSelection,
    PlaybackDetailContext? playbackDetailContext,
    MediaLibraryScope? mediaLibraryScope,
    String? mediaKey,
    bool resetManualDanmakuOffset = true,
    DanmakuPlaybackSnapshot? danmakuSnapshot,
    bool restartCompleted = true,
    bool preserveEmbyAccountKey = false,
    bool manualMatchHandled = false,
    bool episodeFileSelectionHandled = false,
    bool allowAutomaticRetry = true,
    bool startPaused = false,
    Duration? resumeAt,
  }) async {
    final previousReset = _playerResetFuture;
    if (previousReset != null) {
      debugPrint('[PlayerSetup] waiting for previous playback reset');
      await previousReset;
      debugPrint('[PlayerSetup] previous playback reset completed');
    }
    if (_isDisposed) return;
    if (globals.nextPlaybackRedirect case final redirect?) {
      final item = PlayableItem(videoPath: videoPath, historyItem: historyItem,
          actualPlayUrl: actualPlayUrl, playbackSession: playbackSession,
          detailContext: playbackDetailContext, mediaKey: mediaKey);
      if (await redirect(item, 'classic.initializePlayer')) return;
    }
    final resolutionGeneration = ++_sourceResolutionGeneration;
    _lastPlaybackRequest = PlayableItem(videoPath: videoPath,
        historyItem: historyItem, actualPlayUrl: actualPlayUrl,
        playbackSession: playbackSession, detailContext: playbackDetailContext,
        mediaKey: mediaKey);
    final previousPlaybackGeneration = _playbackGeneration;
    final resolutionContext = _context;
    bool resolutionCancelled() =>
        _isDisposed ||
        resolutionGeneration != _sourceResolutionGeneration ||
        previousPlaybackGeneration != _playbackGeneration;
    final selectionContext = resolutionContext?.mounted == true
        ? resolutionContext
        : globals.navigatorKey.currentContext;
    if (!episodeFileSelectionHandled && selectionContext?.mounted == true) {
      final selected = await EpisodeFileSelectionService.select(
        selectionContext!,
        PlayableItem(
          videoPath: videoPath,
          historyItem: historyItem,
          actualPlayUrl: actualPlayUrl,
          playbackSession: playbackSession,
          mediaLibraryScope: mediaLibraryScope,
          detailContext: playbackDetailContext,
          mediaKey: mediaKey,
        ),
        isCancelled: resolutionCancelled,
      );
      if (selected == null || resolutionCancelled()) return;
      if (!MediaIdentityResolver.samePath(videoPath, selected.videoPath)) {
        // A session/track bundle belongs to the originally requested file.
        embyTrackSelection = null;
        historyFilePath = null;
        preserveEmbyAccountKey = false;
      }
      videoPath = selected.videoPath;
      historyItem = selected.historyItem;
      actualPlayUrl = selected.actualPlayUrl;
      playbackSession = selected.playbackSession;
      playbackDetailContext = selected.detailContext;
      mediaLibraryScope = selected.mediaLibraryScope;
      mediaKey = selected.mediaKey;
    }
    final recovered = MediaSourceUtils.restoreWebDavProxyPath(videoPath);
    if (recovered != null) {
      await WebDAVService.instance.initialize();
      if (resolutionCancelled()) return;
      videoPath = MediaSourceUtils.migrateWebDavPath(recovered) ?? recovered;
      mediaKey = MediaIdentityResolver.forPath(videoPath);
      historyItem = historyItem?.copyWith(filePath: videoPath, mediaKey: mediaKey);
      if (historyFilePath != null) {
        historyFilePath = MediaSourceUtils.restoreWebDavProxyPath(historyFilePath) ??
            historyFilePath;
      }
      actualPlayUrl = null;
    }
    if (actualPlayUrl == null &&
        resolutionContext != null &&
        resolutionContext.mounted &&
        (videoPath.startsWith('https://') || videoPath.startsWith('http://'))) {
      try {
        final resolved = await PluginPlaybackService.prepare(
          resolutionContext,
          videoPath,
          interactive: false,
          historyItem: historyItem,
          isCancelled: resolutionCancelled,
        );
        if (resolutionCancelled()) return;
        if (resolved != null) {
          videoPath = resolved.videoPath;
          actualPlayUrl = resolved.actualPlayUrl;
          historyItem = resolved.historyItem;
          manualMatchHandled = true;
        }
      } on PluginResolutionCancelled {
        return;
      }
    }
    _playbackErrorDialogRequested = false;
    final isRequestedEmbyStream = videoPath.startsWith('emby://');
    final requestedEmbyAccountKey = isRequestedEmbyStream
        ? (preserveEmbyAccountKey
            ? _currentEmbyAccountKey
            : embyAccountKey(
                EmbyService.instance.currentProfile,
                EmbyService.instance.userId,
              ))
        : null;
    // 每次切换新视频时，重置自动连播倒计时状态，防止高强度测试下卡死
    try {
      AutoNextEpisodeService.instance.cancelAutoNext();
    } catch (e) {
      debugPrint('[自动连播] 重置AutoNextEpisodeService状态失败: $e');
    }
    final bool shouldResetManualDanmakuOffset =
        resetManualDanmakuOffset && !_rememberDanmakuOffset;
    if (shouldResetManualDanmakuOffset) {
      setManualDanmakuOffset(0.0);
    }
    // if (_status == PlayerStatus.loading ||
    //     _status == PlayerStatus.recognizing) {
    //   _setStatus(PlayerStatus.idle,
    //       message: "取消了之前的加载任务", clearPreviousMessages: true);
    // }
    // notice: 后面会进入loading状态，此函数用意也是初始化，在函数开头将状态修改到idle不妥

    PlaybackDetailContext resolvedDetailContext;
    if (playbackDetailContext != null) {
      resolvedDetailContext = playbackDetailContext;
    } else {
      final sourceItem = PlayableItem(
        mediaLibraryScope: mediaLibraryScope,
        videoPath: videoPath,
        title: historyItem?.animeName,
        subtitle: historyItem?.episodeTitle,
        animeId: historyItem?.animeId,
        episodeId: historyItem?.episodeId,
        historyItem: historyItem,
        actualPlayUrl: actualPlayUrl,
        playbackSession: playbackSession,
        mediaKey: mediaKey,
      );
      final currentContext = _context;
      resolvedDetailContext = currentContext == null || !currentContext.mounted
          ? PlaybackSourceService.fallback(sourceItem)
          : await PlaybackSourceService.resolve(currentContext, sourceItem);
    }

    if (resolutionCancelled()) return;
    _clearPreviousVideoState(); // 清理旧状态
    _currentEmbyTrackSelection = embyTrackSelection;
    final initializationGeneration = _playbackGeneration;
    final surfaceGeneration = _playerSurfaceGeneration;
    final swapRequest = _playerKernelSwapRequested;
    bool superseded() =>
        _isDisposed ||
        initializationGeneration != _playbackGeneration ||
        resolutionGeneration != _sourceResolutionGeneration ||
        surfaceGeneration != _playerSurfaceGeneration ||
        swapRequest != _playerKernelSwapRequested;

    _playbackDetailContext = resolvedDetailContext.withMediaLibraryScope(
      mediaLibraryScope ?? resolvedDetailContext.mediaLibraryScope,
    );
    _statusMessages.clear(); // <--- 新增行：确保消息列表在开始时是空的
    _isStartupMessageFlowActive = true;
    _initialHistoryItem = historyItem;
    _currentMediaKey = mediaKey ?? MediaIdentityResolver.forPath(videoPath);

    // 从 historyItem 中获取弹幕 ID
    if (historyItem != null) {
      _episodeId = historyItem.episodeId;
      _animeId = historyItem.animeId ?? resolvedDetailContext.animeId;
      debugPrint(
        'VideoPlayerState: 从 historyItem 获取弹幕 ID - episodeId: $_episodeId, animeId: $_animeId',
      );
    } else {
      _episodeId = null;
      _animeId = resolvedDetailContext.animeId;
      debugPrint('VideoPlayerState: 没有 historyItem，重置弹幕 ID');
    }

    // 检查是否为网络URL (HTTP或HTTPS) 或新格式远程路径
    bool isNetworkUrl =
        videoPath.startsWith('http://') || videoPath.startsWith('https://');
    bool isNewRemotePath = MediaSourceUtils.isNewWebDavPath(videoPath) ||
        MediaSourceUtils.isNewSmbPath(videoPath);
    final bool isAndroidContentUri = !kIsWeb &&
        Platform.isAndroid &&
        MediaSourceUtils.isContentUri(videoPath);

    // 检查是否是流媒体（jellyfin://协议、emby://协议）
    bool isJellyfinStream = videoPath.startsWith('jellyfin://');
    bool isEmbyStream = videoPath.startsWith('emby://');
    PlaybackSession? resolvedSession = playbackSession;
    String? resolvedActualPlayUrl = actualPlayUrl;

    // 对于本地文件才检查存在性，网络URL和流媒体默认认为"存在"
    bool fileExists = isNetworkUrl ||
        isNewRemotePath ||
        isJellyfinStream ||
        isEmbyStream ||
        isAndroidContentUri ||
        kIsWeb;

    // 为网络URL添加特定日志
    if (isNetworkUrl) {
      debugPrint('检测到流媒体URL: $videoPath');
      _addStatusMessage('正在准备流媒体播放...');
    } else if (isNewRemotePath) {
      debugPrint('检测到远程媒体库路径: $videoPath');
      _addStatusMessage('正在准备远程媒体播放...');
    } else if (isJellyfinStream) {
      final infoUrl = playbackSession?.streamUrl ?? actualPlayUrl;
      debugPrint(
        '检测到Jellyfin流媒体: videoPath=$videoPath, actualPlayUrl=$infoUrl',
      );
      _addStatusMessage('正在准备Jellyfin流媒体播放...');
    } else if (isEmbyStream) {
      final infoUrl = playbackSession?.streamUrl ?? actualPlayUrl;
      debugPrint('检测到Emby流媒体: videoPath=$videoPath, actualPlayUrl=$infoUrl');
      _addStatusMessage('正在准备Emby流媒体播放...');
    }

    if (!kIsWeb &&
        !isNetworkUrl &&
        !isNewRemotePath &&
        !isJellyfinStream &&
        !isEmbyStream) {
      // 使用FilePickerService处理文件路径问题
      if (isAndroidContentUri) {
        // Erika resolves SAF sources through Android's ContentResolver and
        // transfers an owned file descriptor to Rust. Treating this as a
        // normal File path would reject it before the player can open it.
        fileExists = true;
      } else if (globals.isHarmonyOS) {
        final validPath = await FilePickerService().getValidFilePath(videoPath);
        fileExists = validPath != null;
        if (validPath != null) videoPath = validPath;
      } else if (Platform.isIOS) {
        final filePickerService = FilePickerService();

        // 首先检查文件是否存在
        fileExists = filePickerService.checkFileExists(videoPath);

        // 如果文件不存在，尝试获取有效的文件路径
        if (!fileExists) {
          final validPath = await filePickerService.getValidFilePath(videoPath);
          if (validPath != null) {
            debugPrint('找到有效路径: $validPath (原路径: $videoPath)');
            videoPath = validPath;
            fileExists = true;
          } else {
            // 检查是否是iOS临时文件路径
            if (videoPath.contains('/tmp/') ||
                videoPath.contains('-Inbox/') ||
                videoPath.contains('/Inbox/')) {
              debugPrint('检测到iOS临时文件路径: $videoPath');
              // 尝试从原始路径获取文件名，然后检查是否在持久化目录中
              final fileName = p.basename(videoPath);
              final docDir = await StorageService.getAppStorageDirectory();
              final persistentPath = '${docDir.path}/Videos/$fileName';

              if (File(persistentPath).existsSync()) {
                debugPrint('找到持久化存储中的文件: $persistentPath');
                videoPath = persistentPath;
                fileExists = true;
              }
            }
          }
        }
      } else {
        // 非iOS平台直接检查文件是否存在
        final File videoFile = File(videoPath);
        fileExists = videoFile.existsSync();
      }
    } else if (kIsWeb) {
      // Web平台，我们相信传入的blob URL是有效的
      debugPrint('Web平台，跳过文件存在性检查');
    } else {
      debugPrint('检测到网络URL或流媒体: $videoPath');
    }

    if (kIsWeb &&
        !isNetworkUrl &&
        !isNewRemotePath &&
        !isJellyfinStream &&
        !isEmbyStream) {
      final filePickerService = FilePickerService();
      if (resolvedActualPlayUrl == null || resolvedActualPlayUrl.isEmpty) {
        if (videoPath.startsWith('blob:')) {
          resolvedActualPlayUrl = videoPath;
        } else {
          final webUrl = filePickerService.getWebObjectUrl(videoPath);
          if (webUrl != null && webUrl.isNotEmpty) {
            resolvedActualPlayUrl = webUrl;
          }
        }
      }
      if (resolvedActualPlayUrl != null &&
          resolvedActualPlayUrl.isNotEmpty &&
          resolvedActualPlayUrl.startsWith('blob:') &&
          !videoPath.startsWith('blob:')) {
        final existingUrl = filePickerService.getWebObjectUrl(videoPath);
        if (existingUrl == null || existingUrl.isEmpty) {
          final mimeType = filePickerService.getWebMimeType(videoPath) ??
              filePickerService.resolveWebMimeType(fileName: videoPath);
          filePickerService.registerWebObjectUrl(
            videoPath,
            resolvedActualPlayUrl,
            mimeType: mimeType,
          );
        }
      }

      final webMimeType = filePickerService.getWebMimeType(videoPath) ??
          filePickerService.resolveWebMimeType(fileName: videoPath);
      if (webMimeType != null &&
          webMimeType.isNotEmpty &&
          webMimeType.startsWith('video/')) {
        final canPlay = web_html.VideoElement().canPlayType(webMimeType);
        if (canPlay.isEmpty) {
          const message = '浏览器不支持该视频格式/编码，请转换为 H.264/AAC 的 MP4 或更换支持的浏览器';
          _setStatus(PlayerStatus.error, message: message);
          _error = message;
          _tagError('web_format');
          return;
        }
      }
    }

    if (!fileExists) {
      debugPrint('VideoPlayerState: 文件不存在或无法访问: $videoPath');
      _setStatus(
        PlayerStatus.error,
        message: '找不到文件或无法访问: ${p.basename(videoPath)}',
      );
      _error = '文件不存在或无法访问';
      _tagError('file_check');
      return;
    }

    if (isJellyfinStream || isEmbyStream) {
      if (resolvedSession == null) {
        try {
          resolvedSession = await _createPlaybackSessionForStream(
            videoPath,
            historyItem: historyItem,
            restartCompleted: restartCompleted,
          );
        } catch (e) {
          debugPrint('VideoPlayerState: 创建播放会话失败: $e');
        }
      }
      if (resolvedSession != null) {
        resolvedActualPlayUrl = resolvedSession!.streamUrl;
        if (isJellyfinStream) {
          JellyfinPlaybackSyncService().updatePlaybackSession(resolvedSession!);
        } else if (isEmbyStream) {
          EmbyPlaybackSyncService().updatePlaybackSession(resolvedSession!);
        }
      }
      if (resolvedActualPlayUrl == null || resolvedActualPlayUrl.isEmpty) {
        _setStatus(PlayerStatus.error, message: '无法获取播放会话');
        _error = '无法获取播放会话';
        _tagError('stream_session');
        _requestPlaybackErrorDialog();
        return;
      }
    }

    // 新格式远程路径 (webdav:// / smb://) 需要解析为实际的 HTTP URL。
    // WebDAV 即使调用方传入了直链也要重新解析：需要认证的连接会换成本地
    // 认证代理地址（MDK 无法在 401 挑战时完成 Digest 协商）。
    final bool needsRemoteResolution = isNewRemotePath &&
        ((resolvedActualPlayUrl == null || resolvedActualPlayUrl.isEmpty) ||
            MediaSourceUtils.isNewWebDavPath(videoPath));
    if (needsRemoteResolution) {
      try {
        if (MediaSourceUtils.isNewWebDavPath(videoPath)) {
          final proxyUrl =
              await MediaSourceUtils.resolveWebDavPathToUrlInitialized(
                  videoPath);
          // 解析失败（连接不存在等）时保留传入直链，维持旧行为。
          resolvedActualPlayUrl =
              (proxyUrl != null && proxyUrl.isNotEmpty)
                  ? proxyUrl
                  : resolvedActualPlayUrl;
        } else if (MediaSourceUtils.isNewSmbPath(videoPath) &&
            (resolvedActualPlayUrl == null ||
                resolvedActualPlayUrl.isEmpty)) {
          resolvedActualPlayUrl =
              await MediaSourceUtils.resolveSmbPathToUrlInitialized(videoPath);
        }
        if (resolvedActualPlayUrl == null || resolvedActualPlayUrl.isEmpty) {
          _setStatus(PlayerStatus.error, message: '无法解析远程媒体路径，请检查连接配置');
          _error = '无法解析远程媒体路径';
          _tagError('remote_path');
          _requestPlaybackErrorDialog();
          return;
        }
        debugPrint(
          'VideoPlayerState: 远程路径解析成功: $videoPath -> '
          '${_redactMediaUrlForLog(resolvedActualPlayUrl)}',
        );
      } catch (e) {
        final safeError = MediaSourceUtils.safeRemotePathError(e);
        debugPrint('VideoPlayerState: 解析远程媒体路径失败: $safeError');
        _setStatus(
          PlayerStatus.error,
          message: '解析远程媒体路径失败，请检查连接配置（$safeError）',
        );
        _error = '解析远程媒体路径失败';
        _tagError('remote_path');
        _requestPlaybackErrorDialog();
        return;
      }
    }

    // 网络可达性由播放器判断，确保与实际播放共用 UA、代理和重定向策略。
    if (videoPath.startsWith('http://') || videoPath.startsWith('https://')) {
      debugPrint('VideoPlayerState: 准备流媒体URL: $videoPath');
    } else if ((isJellyfinStream || isEmbyStream) &&
        resolvedActualPlayUrl != null) {
      debugPrint('VideoPlayerState: 准备流媒体URL: $resolvedActualPlayUrl');
    }

    if (superseded()) return;
    // 更新字幕管理器的视频路径
    _subtitleManager.setCurrentVideoPath(videoPath);

    _currentVideoPath = videoPath;
    _currentActualPlayUrl = resolvedActualPlayUrl; // 存储实际播放URL
    _currentPlaybackSession = resolvedSession;
    _currentEmbyAccountKey = requestedEmbyAccountKey;
    print('historyItem: $historyItem');
    // 仅当 historyItem 已被识别（有 animeId）时，其 animeName 才是可信的番剧名。
    // WebDAV/SMB 的 _loadWebDavEpisodes/_loadSmbEpisodes 创建的占位记录中
    // animeName 是文件名，animeId 为空。此时应使用 resolvedDetailContext 的 title。
    _animeTitle = (historyItem != null && historyItem.animeId != null
            ? historyItem.animeName
            : null) ??
        resolvedDetailContext.title;
    _episodeTitle = (historyItem != null && historyItem.animeId != null
            ? historyItem.episodeTitle
            : null) ??
        resolvedDetailContext.subtitle;
    _episodeId = historyItem?.episodeId; // 保存从历史记录传入的 episodeId
    _animeId = historyItem?.animeId ?? resolvedDetailContext.animeId;

    String message = '正在初始化播放器: ${p.basename(videoPath)}';
    if (_animeTitle != null) {
      message = '正在初始化播放器: $_animeTitle $_episodeTitle';
    }
    _setStatus(PlayerStatus.loading, message: message);
    final fastPlaybackStartup =
        _context?.read<SettingsProvider>().fastPlaybackStartup ?? false;
    final forceDfmDanmakuBeforePlayback = !kIsWeb &&
        Platform.isWindows &&
        DanmakuKernelFactory.activePluginRenderer == null &&
        DanmakuKernelFactory.getKernelType() == DanmakuRenderEngine.dfmPlus;

    // 检测本地 fonts 文件夹
    if (!kIsWeb &&
        !isNetworkUrl &&
        !isNewRemotePath &&
        !isJellyfinStream &&
        !isEmbyStream &&
        !isAndroidContentUri) {
      final localFontsFolder = await _detectLocalFontsFolder(videoPath);
      debugPrint('[VideoPlayerState] 自动检测本地fonts结果: $localFontsFolder');
      if (localFontsFolder != null) {
        // 检测到本地 fonts 文件夹，直接设置路径并立即应用
        _subtitleFontDir = localFontsFolder;
        debugPrint('发现Fonts目录，已自动配置字幕字体');
        debugPrint('[VideoPlayerState] 已设置本地fonts: $_subtitleFontDir');
        // 立即设置mpv字体目录，确保自动配置生效
        player.setProperty('sub-fonts-dir', localFontsFolder);
        if (defaultTargetPlatform == TargetPlatform.iOS) {
          player.setProperty('sub-file-paths', localFontsFolder);
        }
      }
    }
    var stage = _SetupStage.reset;
    try {
      debugPrint(
        'VideoPlayerState: initializePlayer CALLED for path: $videoPath',
      );
      //debugPrint('VideoPlayerState: globals.isPhone = ${globals.isPhone}');

      //debugPrint('1. 开始初始化播放器...');
      // 加载保存的token
      await DandanplayService.loadToken();
      if (superseded()) return;

      // _setStatus(PlayerStatus.loading, message: '正在初始化播放器...');
      // notice: 往上10行已经有进入loading状态了，这里再更改信息不妥

      _error = null;

      final bool isMediaKitKernel = player.getPlayerKernelName() == 'Media Kit';
      await player.releaseForMediaChange();
      if (superseded()) return;
      final bool shouldPrewarmPlatformVideoSurface =
          player.prefersPlatformVideoSurface;
      _currentVideoPath = shouldPrewarmPlatformVideoSurface ? videoPath : null;
      _danmakuOverlayKey = 'idle'; // 临时重置弹幕覆盖层key
      _currentVideoHash = null; // 重置哈希值
      _currentThumbnailPath = null; // 重置缩略图路径
      _position = Duration.zero;
      _duration = Duration.zero;
      _progress = 0.0;
      _bufferedPositionMs = 0;
      _error = null;
      if (shouldPrewarmPlatformVideoSurface) {
        _setStatus(PlayerStatus.loading, message: '正在初始化播放器...');
        await Future<void>.delayed(const Duration(milliseconds: 150));
        if (superseded()) return;
      }

      //debugPrint('3. 设置媒体源...');
      // 设置媒体源 - 如果提供了播放会话URL则使用它，否则使用videoPath
      String playUrl = resolvedActualPlayUrl ?? videoPath;

      // 应用自定义 User-Agent（须在打开媒体前设置；空字符串 = 用内核默认 UA）。
      // 优先用一次性 UA（串流菜单设置，仅本次有效，用后即清），否则用持久 UA。
      if (superseded()) return;
      PlayerFactory.applyUserAgentForNextOpen(player.setUserAgent);

      player.media = playUrl;
      final configureErikaPlayer = identical(player, _erikaPlayerToConfigure);
      if (configureErikaPlayer) {
        applyPlayerVolume();
        player.setPlaybackRate(_playbackRate);
        _syncErikaDanmakuConfig();
      }
      await applyErikaUpscalerModeToCurrentPlayer();
      if (superseded()) return;

      //debugPrint('4. 准备播放器...');
      // 准备播放器
      stage = _SetupStage.prepare;
      await player.prepare();
      if (superseded()) return;
      debugPrint('[PlayerSetup] prepare 完成 kernel=${player.getPlayerKernelName()} '
          'state=${player.state}');
      // 内核 setMedia+prepare 后通常自动进入播放（mdk/media_kit 默认）。
      debugPrint('[PlayerSetup] 媒体已 prepare，内核自动进入播放');
      final bool isMediaServer = videoPath.startsWith('jellyfin://') ||
          videoPath.startsWith('emby://');
      final bool isNetworkMedia = isMediaServer ||
          videoPath.startsWith('webdav://') ||
          videoPath.startsWith('smb://') ||
          playUrl.startsWith('http://') ||
          playUrl.startsWith('https://');

      if (isMediaKitKernel && player.supportsMediaLoadReadiness) {
        final readyStopwatch = Stopwatch()..start();
        var mediaLoadAttempts = 1;
        bool mediaReady = await player.waitUntilMediaReady(
          timeout:
              Duration(seconds: isMediaServer ? 30 : (isNetworkMedia ? 6 : 5)),
        );
        if (superseded()) return;

        if (!mediaReady && isNetworkMedia) {
          for (var attempt = 2;
              !mediaReady && attempt <= networkMediaLoadMaxAttempts;
              attempt++) {
            final retried = await player.retryCurrentMediaLoad();
            if (superseded()) return;
            if (!retried) {
              // Metadata may have arrived between the deadline and retry
              // decision. Do not turn that recovery into an error.
              mediaReady = player.isMediaReady;
              break;
            }
            mediaLoadAttempts = attempt;
            mediaReady = await player.waitUntilMediaReady(
              timeout: const Duration(seconds: 10),
            );
            if (superseded()) return;
          }
        }

        readyStopwatch.stop();
        if (!mediaReady) {
          final detail = preferredPlaybackErrorDetail(
            specificError: player.mediaInfo.specificErrorMessage,
            mediaLoadError: player.mediaLoadError,
            fallback: isNetworkMedia ? '网络媒体在重试后仍未返回有效数据' : '媒体未返回有效轨道或时长',
          );
          final attemptSummary =
              isNetworkMedia ? '远程媒体已尝试 $mediaLoadAttempts 次仍无法载入：' : '';
          throw TimeoutException('$attemptSummary$detail');
        }
        debugPrint(
          'VideoPlayerState: MediaKit媒体就绪，等待${readyStopwatch.elapsedMilliseconds}ms',
        );
      } else {
        // Some adapters return a permanent format error without throwing.
        // A stopped decoder with no error still needs the first-frame gate.
        if (player.state == PlaybackState.stopped) {
          final detail = player.mediaInfo.specificErrorMessage?.trim();
          if (detail != null && detail.isNotEmpty) throw FormatException(detail);
        }
        await waitForPlaybackReady(
          player,
          cancelled: superseded,
        );
        // 被新的播放任务取代时就绪门静默返回，这里必须中止，不能继续对
        // 已换成新媒体的播放器做 updateTexture / 设置 ready。
        if (superseded()) return;
      }
      debugPrint('[PlayerSetup] 媒体就绪检查完成 state=${player.state} '
          '进入纹理阶段');

      _audioTrackManager.setCurrentVideoPath(videoPath);
      unawaited(_audioTrackManager.autoDetectAndLoadExternalAudio(
        videoPath,
        cancelled: superseded,
      ));

      //debugPrint('5. 获取视频纹理...');
      // 获取视频纹理
      stage = _SetupStage.texture;
      await player.updateTexture();
      if (superseded()) return;
      //debugPrint('获取到纹理ID: $textureId');

      _startUiUpdateTimer();
      if (superseded()) return;

      stage = _SetupStage.metadata;
      final info = player.mediaInfo;
      MediaInfoHelper.analyzeMediaInfo(info);

      // 设置视频宽高比
      final videoTrack = info.video?.firstOrNull;
      if (videoTrack != null) {
        if (videoTrack.codec.width > 0 && videoTrack.codec.height > 0) {
          _aspectRatio = videoTrack.codec.width / videoTrack.codec.height;
          debugPrint(
            'VideoPlayerState: 从mediaInfo设置视频宽高比: $_aspectRatio (${videoTrack.codec.width}x${videoTrack.codec.height})',
          );
        } else {
          // Late metadata or a snapshot may arrive after another episode opens.
          unawaited(Future<void>.delayed(const Duration(seconds: 1), () async {
            if (superseded()) return;
            try {
              final info = player.mediaInfo.video?.firstOrNull?.codec;
              if (info != null && info.width > 0 && info.height > 0) {
                _aspectRatio = info.width / info.height;
              } else {
                final frame = await player.snapshot();
                if (superseded() ||
                    frame == null ||
                    frame.width <= 0 ||
                    frame.height <= 0) {
                  return;
                }
                _aspectRatio = frame.width / frame.height;
              }
              _notifyListeners();
            } catch (error) {
              if (!superseded()) {
                debugPrint('从播放器获取视频尺寸失败: ${error.runtimeType}');
              }
            }
          }));
        }

        // 更新当前解码器信息
        // 获取解码器信息（异步方式）
        final activeDecoder = await getActiveDecoder();
        if (superseded()) return;
        SystemResourceMonitor().setActiveDecoder(activeDecoder);
        debugPrint('当前视频解码器: $activeDecoder');

        // 如果检测到使用软解，但硬件解码开关已打开，尝试强制启用硬件解码
        if (activeDecoder.contains("软解")) {
          if (_useHardwareDecoder) {
            debugPrint('检测到使用软解但硬件解码已启用，尝试强制启用硬件解码...');
            // 延迟执行以避免干扰视频初始化
            Future.delayed(const Duration(seconds: 2), () async {
              if (!superseded()) await forceEnableHardwareDecoder();
            });
          }
        }
      }

      stage = _SetupStage.subtitles;
      // 优先选择中文相关的字幕轨道，根据程序语言设置决定优先级
      final subtitles = player.mediaInfo.subtitle;
      if (subtitles != null && subtitles.isNotEmpty) {
        bool isTraditionalChinese = false;
        try {
          final prefs = await SharedPreferences.getInstance();
          final languageMode =
              prefs.getString(SettingsKeys.appLanguageMode) ?? 'auto';
          isTraditionalChinese =
              AppLocaleUtils.prefersTraditionalChinese(languageMode);
        } catch (e) {
          debugPrint('VideoPlayerState: 获取语言设置失败: $e');
        }

        // 根据语言设置决定搜索顺序
        if (superseded()) return;
        final preferred = preferredEmbeddedSubtitleIndex(
          subtitles,
          traditional: isTraditionalChinese,
        );
        if (preferred != null) {
          player.activeSubtitleTracks = [preferred];
          _subtitleManager.updateSubtitleTrackInfo('embedded_subtitle', {
            'index': preferred,
            'title': subtitles[preferred].toString(),
            'isActive': true,
          });
        }

        _subtitleManager.updateAllSubtitleTracksInfo();

        // 通知字幕轨道变化
        _subtitleManager.onSubtitleTrackChanged();
      }

      //debugPrint('7. 更新视频状态...');
      // 更新状态
      if (superseded()) return;
      _currentVideoPath = videoPath;
      _danmakuOverlayKey = 'video_${videoPath.hashCode}'; // 为每个视频生成唯一的稳定key

      // 异步计算视频哈希值，不阻塞主要初始化流程
      _precomputeVideoHash(videoPath);

      final previousSubtitleDelay = subtitleDelaySeconds;
      _duration = Duration(milliseconds: player.mediaInfo.duration);
      // The path and duration now belong to this video. Start even if it has
      // no danmaku, without using the duration of the previously opened file.
      unawaited(fetchAniSkipSegments());
      // Whole-block overlay mode: sync the kernel render switch for the
      // new video and drop the previous video's residue text (polling
      // refills it).
      _embeddedSubtitleOverlayText = '';
      applyEmbeddedSubtitleOverlayKernelState();
      if (configureErikaPlayer ||
          (previousSubtitleDelay - subtitleDelaySeconds).abs() >= 0.0001) {
        _erikaPlayerToConfigure = null;
        unawaited(applySubtitleStylePreference(
          preloadErikaStyle: configureErikaPlayer,
        ));
      }
      unawaited(_setupTimelinePreviewForVideo(videoPath));

      // 对于Jellyfin流媒体，先进行同步，再获取播放位置
      bool isJellyfinStream = videoPath.startsWith('jellyfin://');
      bool isEmbyStream = videoPath.startsWith('emby://');
      if (isJellyfinStream || isEmbyStream) {
        await _initializeWatchHistory(videoPath);
        if (superseded()) return;
      }

      stage = _SetupStage.resume;
      // 获取上次播放位置
      final lastPosition = resumeAt?.inMilliseconds ??
          await _getVideoPosition(
            videoPath,
            restartCompleted: restartCompleted,
          );
      debugPrint(
        'VideoPlayerState: lastPosition for $videoPath = $lastPosition (raw value from _getVideoPosition)',
      );

      if (superseded()) return;
      stage = _SetupStage.seek;
      // 如果有上次的播放位置，恢复播放位置
      if (lastPosition > 0) {
        //debugPrint('8. 恢复上次播放位置...');
        // [VIDEO-OPEN-PTM-DIAG] 根因2诊断：追踪视频打开时 playbackTimeMs 的时序
        // 假设：player.seek() 不更新 _playbackTimeMs/_smoothAnchorMs/_seekTargetMs，
        // 导致 Ticker 首帧锚定时 playbackTimeMs=0  弹幕从头播放
        if (!kReleaseMode) {
          debugPrint('[VIDEO-OPEN-PTM-DIAG] BEFORE player.seek: '
              'playbackTimeMs=${_playbackTimeMs.value.toStringAsFixed(1)} '
              'lastPosition=$lastPosition '
              '_smoothAnchorMs=${_smoothAnchorMs.toStringAsFixed(1)} '
              '_seekTargetMs=$_seekTargetMs '
              '_lastRawPlayerMs=$_lastRawPlayerMs '
              ' player.seek() does NOT update ptm/anchor fields');
        }
        // 先设置播放位置
        // Erika's native seek crosses an asynchronous platform bridge and
        // performs a frame-output barrier. Wait for that transition to finish
        // before startup can issue play; otherwise a slow resume seek can race
        // the first play command and leave the surface without a current frame
        // until the user seeks again.
        await player.seekAndWait(position: lastPosition);
        if (superseded()) return;
        //  Bug-8-2 修复：player.seek() 只调用底层 API，不更新锚点字段，
        // 导致 Ticker 首帧锚定到 playbackTimeMs=0  弹幕从头播放 + 回弹。
        // 手动更新所有锚点字段，与 seekTo() 保持一致。
        _playbackTimeMs.value = lastPosition.toDouble();
        _smoothAnchorMs = lastPosition.toDouble();
        _smoothAnchorElapsedUs = _lastElapsedUs;
        _seekTargetMs = lastPosition.toDouble();
        _anchorSetBySeek = true;
        _lastRawPlayerMs = -1; // 保持 -1，让 Ticker 进入 seek 保护分支
        // 更新状态
        _position = Duration(milliseconds: lastPosition);
        // duration 为 0 时避免除零产生 Infinity/NaN 落库
        // （iOS duration 延迟就绪场景，与 navigation.dart 中的一致性保护）
        _progress = _duration.inMilliseconds > 0
            ? lastPosition / _duration.inMilliseconds
            : 0.0;
        // [VIDEO-OPEN-PTM-DIAG] 追踪 player.seek 后 playbackTimeMs 是否被更新
        if (!kReleaseMode) {
          debugPrint('[VIDEO-OPEN-PTM-DIAG] AFTER player.seek+anchor-update: '
              'playbackTimeMs=${_playbackTimeMs.value.toStringAsFixed(1)} '
              '_position=${_position.inMilliseconds} '
              'player.position=${player.position} '
              '_smoothAnchorMs=${_smoothAnchorMs.toStringAsFixed(1)} '
              '_seekTargetMs=$_seekTargetMs '
              '_lastRawPlayerMs=$_lastRawPlayerMs '
              ' anchor fields NOW updated correctly');
        }
      } else {
        _position = Duration.zero;
        _progress = 0.0;
        _bufferedPositionMs = 0;
        // Erika has already opened at the beginning of the stream. Seeking to
        // zero here needlessly tears down and recreates its hardware decoder
        // (notably HarmonyOS AVCodec Surface output) before first playback.
        if (player.getPlayerKernelName() != 'Erika') {
          player.seek(position: 0);
        }
      }

      // debugPrint('9. 检查播放器实际状态...');
      // 检查播放器实际状态
      // if (player.state == PlaybackState.playing) {
      //   _setStatus(PlayerStatus.playing, message: '正在播放');
      // } else {
      //   // 如果播放器没有真正开始播放，设置为暂停状态
      //   player.state = PlaybackState.paused;
      //   _setStatus(PlayerStatus.paused, message: '已暂停');
      // }
      // notice: 前面还在初始化状态，后面会进入ready状态，在此时修改状态到play/pause不妥

      if (superseded()) return;
      stage = _SetupStage.history;
      // 对于非流媒体，在获取播放位置后初始化观看记录
      if (!isJellyfinStream && !isEmbyStream) {
        await _initializeWatchHistory(videoPath);
        if (superseded()) return;
      }

      // Streaming servers provide external subtitle tracks independently of
      // the media stream. Activate them only after resume-position seeking has
      // settled so external subtitle readers start at the same timeline.
      if (isJellyfinStream) {
        await _loadJellyfinExternalSubtitles(videoPath);
      }
      if (isEmbyStream) {
        final trackSelection = _currentEmbyTrackSelection;
        final isTranscoding = _currentPlaybackSession?.isTranscoding ?? false;
        if (trackSelection == null) {
          if (!isTranscoding) {
            await _loadEmbyExternalSubtitles(
              videoPath,
              const EmbyExternalSubtitleAction.followDefault(),
            );
          }
        } else {
          await applyEmbyTracksForVideoPath(
            videoPath: videoPath,
            isTranscoding: isTranscoding,
            applyEmby: () async {
              bool isCurrentPlayback() =>
                  !_isDisposed &&
                  initializationGeneration == _playbackGeneration &&
                  _currentVideoPath == videoPath;
              if (!isCurrentPlayback()) return;
              await applyEmbyResolvedTracksAfterOpen(
                mediaInfo: player.mediaInfo,
                bundle: trackSelection,
                setActiveAudio: (indexes) {
                  if (isCurrentPlayback()) {
                    player.activeAudioTracks = indexes;
                  }
                },
                setActiveSubtitle: (indexes) {
                  if (isCurrentPlayback()) {
                    player.activeSubtitleTracks = indexes;
                  }
                },
                clearExternal: () async {
                  if (isCurrentPlayback()) {
                    final activeEmbeddedTracks =
                        List<int>.of(player.activeSubtitleTracks);
                    await _subtitleManager.activateEmbyExternalSubtitle(
                      '',
                      isManualSetting: false,
                    );
                    if (activeEmbeddedTracks.isNotEmpty &&
                        isCurrentPlayback()) {
                      player.activeSubtitleTracks = activeEmbeddedTracks;
                    }
                    applyEmbeddedSubtitleOverlayKernelState();
                  }
                },
                loadExternal: (action) async {
                  if (isCurrentPlayback()) {
                    await _loadEmbyExternalSubtitles(videoPath, action);
                  }
                },
              );
              if (isCurrentPlayback()) {
                _subtitleManager.updateAllSubtitleTracksInfo();
                _subtitleManager.onSubtitleTrackChanged();
              }
            },
          );
        }
      }

      if (superseded()) return;
      stage = _SetupStage.danmaku;
      //debugPrint('10. 开始识别视频和加载弹幕...');
      Future<void> loadInitialDanmaku() async {
        final danmakuLoadGeneration = _playbackGeneration;
        bool canContinue() =>
            !_isDisposed &&
            _currentVideoPath == videoPath &&
            _playbackGeneration == danmakuLoadGeneration;

        if (!canContinue()) return;
        final revision = _remoteDanmakuRevision;
        final settings = await _resolveDanmakuAutoLoadSettings();
        if (!canContinue() || revision != _remoteDanmakuRevision) return;
        // The history IDs and titles were already restored when opening this
        // video. Apply the same source policy for files, Emby and Jellyfin.
        final episode = _episodeId;
        final anime = _animeId;
        final plan = planDanmakuAutoLoad(
          settings,
          hasEpisode: episode != null && episode > 0 && anime != null && anime > 0,
          matchHandled: manualMatchHandled,
        );

        switch (plan.remote) {
          case DanmakuRemoteLoad.none:
            if (settings.skipMatching) {
              _clearDanmakuAutoLoadState();
              _addStatusMessage('已跳过弹幕匹配');
            }
            break;
          case DanmakuRemoteLoad.episode:
            _addStatusMessage('正在加载已匹配的弹幕...');
            if (!canContinue() || revision != _remoteDanmakuRevision) return;
            await loadDanmaku(episode.toString(), anime.toString());
            break;
          case DanmakuRemoteLoad.recognize:
            await _recognizeVideo(
              videoPath,
              probePath: resolvedActualPlayUrl,
            );
            break;
        }

        if (!canContinue()) return;
        if (plan.local) {
          final loaded =
              await _autoDetectAndLoadLocalDanmakuFromVideoDirectory(videoPath);
          if (!canContinue()) return;
          if (!loaded && settings.strategy == DanmakuAutoLoadStrategy.local) {
            _addStatusMessage('未找到同名本地弹幕');
          }
        }
        if (!canContinue()) return;
        // 应用时间轴告知弹幕轨道：避免开关默认开启但轨道未生成导致“无效”
        _applyTimelineDanmakuTrackForCurrentVideo();
        if (canContinue()) _danmakuReadyGeneration = danmakuLoadGeneration;
      }

      final restoredDanmaku = _restoreDanmakuForKernelSwap(danmakuSnapshot);
      if (restoredDanmaku) {
        await _prebuildGPUDanmakuCharsetIfNeeded();
      } else if (!fastPlaybackStartup || forceDfmDanmakuBeforePlayback) {
        await loadInitialDanmaku();
      }
      if (superseded()) return;

      final shouldGateDfmStartup = forceDfmDanmakuBeforePlayback &&
          !isNativeDanmakuActive &&
          _danmakuVisible &&
          _danmakuList.isNotEmpty &&
          !_isDisposed &&
          initializationGeneration == _playbackGeneration;
      if (shouldGateDfmStartup) {
        // Some player backends may auto-resume after opening/seeking. Keep the
        // media clock paused while the loading layer mounts the real DFM+
        // instance, fills its glyph atlas, and publishes its first frame.
        if (player.state == PlaybackState.playing) {
          unawaited(player.pauseDirectly());
        }
        if (superseded()) return;
        final gateToken = _beginDfmStartupGate();
        _setStatus(PlayerStatus.loading, message: '正在预热弹幕字形...');
        final prewarmReady = await _waitForDfmStartupGate(gateToken);
        if (superseded()) return;
        if (prewarmReady) {
          // Keep the final completion marker visible for at least one frame
          // before the loading layer gives way to playback.
          await Future<void>.delayed(const Duration(milliseconds: 180));
        }
      }

      if (superseded()) return;
      if (forceDfmDanmakuBeforePlayback) {
        _finishDfmStartupMessage(successful: _danmakuList.isNotEmpty);
      }

      // 设置进入最终加载阶段，以优化动画性能
      _isInFinalLoadingPhase = true;
      _notifyListeners();

      //debugPrint('11. 设置准备就绪状态...');
      // 设置状态为准备就绪
      stage = _SetupStage.ready;
      final initialRate = effectivePlaybackRate;
      if (initialRate != 1.0 || player.playbackRate != initialRate) {
        player.setPlaybackRate(initialRate);
      }
      final readyIntent = _playbackIntentGeneration;
      _setStatus(PlayerStatus.ready, message: '准备就绪');

      // 新视频加载后应用超分辨率/CRT 等设置（避免播放中切换导致卡顿）
      await applyAnime4KProfileToCurrentPlayer();
      if (superseded()) return;
      await applyErikaUpscalerModeToCurrentPlayer();

      if (_isDisposed || initializationGeneration != _playbackGeneration) {
        return;
      }

      // 使用屏幕方向管理器设置播放时的屏幕方向
      if (globals.isMobilePlatform) {
        debugPrint(
          '[PlayerSetup] setting playback orientation tabletLike=${globals.isTablet}',
        );
        await ScreenOrientationManager.instance.setVideoPlayingOrientation();
        if (_isDisposed || initializationGeneration != _playbackGeneration) {
          return;
        }
        await _restoreSystemUiOverlayStyleIfNeeded();

        if (globals.isPhone) {
          _isFullscreen = true;
          _notifyListeners();
        }

        // 平板设备默认隐藏菜单栏（全屏状态）
        if (globals.isTablet) {
          _isAppBarHidden = true;
          debugPrint(
            'VideoPlayerState: Tablet detected, hiding app bar by default.',
          );

          // 同时隐藏系统UI
          try {
            await ScreenOrientationManager.instance.setSystemUiMode(
              SystemUiMode.immersiveSticky,
            );
          } catch (e) {
            debugPrint('隐藏系统UI时出错: $e');
          }
          await _restoreSystemUiOverlayStyleIfNeeded();
        }
      }

      if (superseded()) return;
      //debugPrint('12. 设置最终播放状态 (在可能的横屏切换之后)...');
      final automaticStart = readyIntent == _playbackIntentGeneration;
      if (automaticStart && startPaused) {
        // A paused kernel swap must not start audio or advance the timeline
        // while loading sidecars, then try to pause several frames later.
        if (player.state == PlaybackState.playing) {
          await player.pauseDirectly();
          if (superseded()) return;
        }
        if (readyIntent == _playbackIntentGeneration) {
          _pausedPlaybackTimeMs = _playbackTimeMs.value;
          _uiUpdateTicker?.stop();
          _setStatus(PlayerStatus.paused, message: '已暂停');
        }
      } else if (automaticStart) {
        if (lastPosition > 0 && player.state == PlaybackState.playing) {
          _setStatus(PlayerStatus.playing, message: '正在播放 (恢复)');
          _startScreenshotTimer();
        } else {
          play();
        }
      }

      final startupIntent = _playbackIntentGeneration;
      if (!restoredDanmaku && fastPlaybackStartup && !forceDfmDanmakuBeforePlayback) {
        _startBackgroundDanmakuLoading(videoPath, loadInitialDanmaku);
      }

      if (!isFullscreen && autoFullscreenEnabled) {
        await toggleFullscreen();
        if (superseded()) return;
      }

      // 尝试自动检测和加载字幕
      final shouldAutoDetectSubtitle = !isEmbyStream ||
          _currentEmbyTrackSelection == null ||
          _currentEmbyTrackSelection!.subtitle.mode ==
              EmbyResolvedTrackMode.followDefault;
      if (!isAndroidContentUri && shouldAutoDetectSubtitle) {
        await _subtitleManager.autoDetectAndLoadSubtitle(
          videoPath,
          waitForCandidates: false,
        );
        if (superseded()) return;
      }

      // Wait only for an outstanding native acknowledgement. A controller
      // with no pending command must not hold up a playlist or kernel swap.
      final command = _currentPlaybackCommand;
      if (command != null) {
        await command.settled.future.timeout(
          const Duration(milliseconds: 300),
          onTimeout: () {},
        );
      }
      bool awaitingStart() =>
          !superseded() &&
          automaticStart &&
          !startPaused &&
          startupIntent == _playbackIntentGeneration &&
          _currentPlaybackCommand == null &&
          _status == PlayerStatus.playing &&
          player.state != PlaybackState.playing;
      if (awaitingStart()) {
        // MDK's state event can trail the play call. Reconcile only if
        // there is still a mismatch after the original grace period.
        unawaited(Future<void>.delayed(const Duration(milliseconds: 300), () {
          if (awaitingStart() && !player.buffering.value) {
            // Serialize a real pause behind any delayed native play event.
            // Updating only the UI leaves a late start playing invisibly.
            pause();
          }
        }));
      }
    } catch (e, stack) {
      if (superseded()) return;
      // FormatException can include the entire input, including remote URLs.
      final detail = e is FormatException ? e.message : e.toString();
      final safeDetail = detail.contains('://') ? '[URL omitted]' : detail;
      debugPrint(
        '[PlayerSetup] failed stage=${stage.name} kernel=${player.getPlayerKernelName()} '
        'attempt=${allowAutomaticRetry ? 1 : 2} error=${e.runtimeType}: '
        '$safeDetail\n$stack',
      );
      if (kIsWeb) {
        final errorText = e.toString();
        final bool isUnsupportedFormat = e is PlatformException &&
                (e.code == 'MEDIA_ERR_SRC_NOT_SUPPORTED' ||
                    e.message?.contains('MEDIA_ERR_SRC_NOT_SUPPORTED') ==
                        true ||
                    e.message?.contains('Format error') == true) ||
            errorText.contains('MEDIA_ERR_SRC_NOT_SUPPORTED') ||
            errorText.contains('Format error');
        if (isUnsupportedFormat) {
          const message = '浏览器不支持该视频格式/编码，请转换为 H.264/AAC 的 MP4 或更换支持的浏览器';
          _error = message;
          _tagError('web_format');
          _setStatus(PlayerStatus.error, message: message);
          return;
        }
      }
      if (stage == _SetupStage.prepare) {
        final detail = preferredPlaybackErrorDetail(
          specificError: player.mediaInfo.specificErrorMessage,
          mediaLoadError: player.mediaLoadError,
          fallback: e,
        );
        final message = '播放器打开媒体失败: $detail';
        _error = message;
        _tagError(e is TimeoutException ? 'media_ready_timeout' : 'media_open');
        _setStatus(PlayerStatus.error, message: message);
        _notifySeriousPlaybackErrorAfterFrame(
          expectedPlaybackGeneration: initializationGeneration,
        );
        return;
      }
      _error = '初始化视频播放器时出错: $e';
      _tagError('initialize');
      // Keep the path for an explicit kernel swap. Never restart a video
      // because an optional step failed after playback already began.
      final retry = allowAutomaticRetry && stage != _SetupStage.ready;
      _currentVideoPath = videoPath;
      _setStatus(
        PlayerStatus.error,
        message: retry ? '播放器初始化失败，正在重试' : '播放器初始化失败',
      );
      if (superseded() || _status != PlayerStatus.error) return;
      try {
        if (globals.isMobilePlatform) {
          await ScreenOrientationManager.instance.resetOrientation();
          if (superseded() || _status != PlayerStatus.error) return;
        }
        if (player.state != PlaybackState.stopped) {
          player.state = PlaybackState.stopped;
        }
      } catch (cleanupError, cleanupStack) {
        debugPrint(
          '[PlayerSetup] cleanup failed: ${cleanupError.runtimeType}\n$cleanupStack',
        );
      }
      if (superseded() || _status != PlayerStatus.error) return;
      if (!retry) {
        _requestPlaybackErrorDialog();
        return;
      }
      await Future<void>.delayed(const Duration(seconds: 1));
      if (superseded() ||
          _status != PlayerStatus.error ||
          _currentVideoPath != videoPath) {
        return;
      }
      await initializePlayer(
        videoPath,
        historyItem: historyItem,
        historyFilePath: historyFilePath,
        actualPlayUrl: actualPlayUrl,
        playbackSession: playbackSession,
        embyTrackSelection: embyTrackSelection,
        playbackDetailContext: resolvedDetailContext,
        mediaLibraryScope: mediaLibraryScope,
        restartCompleted: restartCompleted,
        mediaKey: mediaKey,
        resetManualDanmakuOffset: false,
        preserveEmbyAccountKey: preserveEmbyAccountKey,
        manualMatchHandled: manualMatchHandled,
        danmakuSnapshot: danmakuSnapshot,
        episodeFileSelectionHandled: true,
        allowAutomaticRetry: false,
        startPaused: startPaused,
        resumeAt: resumeAt,
      );
    }
  }

  void _notifySeriousPlaybackErrorAfterFrame({
    int? expectedPlaybackGeneration,
  }) {
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (_isDisposed ||
          (expectedPlaybackGeneration != null &&
              expectedPlaybackGeneration != _playbackGeneration)) {
        return;
      }
      await handleBackButton();
      if (_isDisposed ||
          (expectedPlaybackGeneration != null &&
              expectedPlaybackGeneration != _playbackGeneration)) {
        return;
      }
      _requestPlaybackErrorDialog();
    });
  }

  void _startBackgroundDanmakuLoading(
    String videoPath,
    Future<void> Function() task,
  ) {
    final generation = _playbackGeneration;
    final revision = _remoteDanmakuRevision;

    bool current() =>
        !_isDisposed &&
        generation == _playbackGeneration &&
        _currentVideoPath == videoPath;

    bool cancelled() =>
        !current() ||
        revision != _remoteDanmakuRevision ||
        _status == PlayerStatus.idle ||
        _status == PlayerStatus.disposed ||
        _status == PlayerStatus.error;

    Future<void> load() async {
      if (cancelled()) return;
      _isBackgroundDanmakuLoading = true;
      try {
        _addStatusMessage('正在后台加载弹幕');
        if (!cancelled()) await task();
      } catch (error, stackTrace) {
        debugPrint('后台识别和弹幕加载失败: $error');
        debugPrintStack(stackTrace: stackTrace);
      } finally {
        if (current()) {
          _isBackgroundDanmakuLoading = false;
          _notifyListeners();
        }
      }
    }

    // The first playable frame may intentionally be paused. A slow open
    // should still load its tracks without a polling timer or fixed cutoff.
    void whenReady() {
      if (cancelled()) {
        removeListener(whenReady);
        return;
      }
      if (_status != PlayerStatus.playing && _status != PlayerStatus.paused) {
        return;
      }
      removeListener(whenReady);
      // Let the status notification finish before reporting loading progress.
      unawaited(Future<void>.microtask(load));
    }

    addListener(whenReady);
    whenReady();
  }

  // 外部字幕自动加载回调处理
  void _onExternalSubtitleAutoLoaded(String path, String fileName) {
    // 这里可以处理回调，例如显示提示或更新UI
    debugPrint('VideoPlayerState: 外部字幕自动加载: $fileName');
    // Auto-load activates the subtitle inside SubtitleManager without going
    // through VideoPlayerState.setExternalSubtitle. If a kernel-rendered
    // external ASS became active, whole-block mode must step aside; if an
    // external was cleared, the mode resumes. Re-sync sub-visibility.
    applyEmbeddedSubtitleOverlayKernelState();
    _notifyListeners();
  }

  // 预先计算视频哈希值
  Future<void> _precomputeVideoHash(String path) async {
    final generation = _playbackGeneration;
    final hash = await _calculateFileHash(path);
    if (!_isDisposed &&
        generation == _playbackGeneration &&
        path == _currentVideoPath) {
      _currentVideoHash = hash;
    }
  }

  Future<PlaybackSession?> _createPlaybackSessionForStream(
    String videoPath, {
    WatchHistoryItem? historyItem,
    bool restartCompleted = true,
  }) async {
    final startPosition = restartCompleted
        ? (historyItem?.resumePosition ?? 0)
        : (historyItem?.lastPosition ?? 0);
    if (videoPath.startsWith('jellyfin://')) {
      final itemId = videoPath.replaceFirst('jellyfin://', '');
      return await JellyfinService.instance.createPlaybackSession(
        itemId: itemId,
        startPositionMs: startPosition > 0 ? startPosition : null,
      );
    }
    if (videoPath.startsWith('emby://')) {
      final embyPath = videoPath.replaceFirst('emby://', '');
      final parts = embyPath.split('/');
      final itemId = parts.isNotEmpty ? parts.last : embyPath;
      return await EmbyService.instance.createPlaybackSession(
        itemId: itemId,
        startPositionMs: startPosition > 0 ? startPosition : null,
      );
    }
    return null;
  }

  // 初始化观看记录
  Future<void> _initializeWatchHistory(String path) async {
    try {
      final sharedEpisodeId = SharedRemoteHistoryHelper.extractSharedEpisodeId(
        path,
      );
      final sharedEpisodeHistories =
          await SharedRemoteHistoryHelper.loadHistoriesBySharedEpisodeId(
        sharedEpisodeId,
      );

      WatchHistoryItem? existingHistory =
          await WatchHistoryManager.getHistoryItem(path);

      if (existingHistory == null && sharedEpisodeHistories.isNotEmpty) {
        try {
          existingHistory = sharedEpisodeHistories.firstWhere(
            (item) => item.filePath == path,
          );
        } catch (_) {
          existingHistory = sharedEpisodeHistories.first;
        }
        debugPrint(
          '_initializeWatchHistory: 通过共享媒体EpisodeId匹配到已有记录: ${existingHistory.filePath}',
        );
      }

      final duplicatesToRemove = <String>{};
      for (final history in sharedEpisodeHistories) {
        if (history.filePath != path) {
          duplicatesToRemove.add(history.filePath);
        }
      }

      for (final duplicatePath in duplicatesToRemove) {
        debugPrint('_initializeWatchHistory: 移除重复的共享媒体历史记录: $duplicatePath');
        await _removeHistoryEntry(duplicatePath);
      }

      if (existingHistory != null) {
        String finalAnimeName = existingHistory.animeName;
        String? finalEpisodeTitle = existingHistory.episodeTitle;

        final bool isJellyfinStream = path.startsWith('jellyfin://');
        final bool isEmbyStream = path.startsWith('emby://');
        final bool isSharedRemoteStream =
            SharedRemoteHistoryHelper.isSharedRemoteStreamPath(path);

        if (isJellyfinStream || isEmbyStream || isSharedRemoteStream) {
          final animeNameCandidate =
              SharedRemoteHistoryHelper.firstNonEmptyString([
            SharedRemoteHistoryHelper.normalizeHistoryName(_animeTitle),
            SharedRemoteHistoryHelper.normalizeHistoryName(
              _initialHistoryItem?.animeName,
            ),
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
            '_initializeWatchHistory: 使用友好名称: $finalAnimeName - $finalEpisodeTitle',
          );
        }

        debugPrint(
          '已有观看记录存在，只更新播放进度: 动画=$finalAnimeName, 集数=$finalEpisodeTitle',
        );

        // 将历史记录中的弹幕ID赋值给实例变量，避免重复识别
        _episodeId ??=
            existingHistory.episodeId ?? _initialHistoryItem?.episodeId;
        _animeId ??= existingHistory.animeId ?? _initialHistoryItem?.animeId;

        var updatedHistory = existingHistory.copyWith(
          filePath: path,
          animeName: finalAnimeName,
          episodeTitle: finalEpisodeTitle,
          episodeId: _episodeId,
          animeId: _animeId,
          lastWatchTime: DateTime.now(),
          thumbnailPath: existingHistory.thumbnailPath ??
              _initialHistoryItem?.thumbnailPath,
        );

        if (isJellyfinStream) {
          try {
            final itemId = path.replaceFirst('jellyfin://', '');
            final syncService = JellyfinPlaybackSyncService();
            final syncedHistory = await syncService.syncOnPlayStart(
              itemId,
              existingHistory,
            );
            if (syncedHistory != null) {
              updatedHistory = updatedHistory.copyWith(
                watchProgress: syncedHistory.watchProgress,
                lastPosition: syncedHistory.lastPosition,
                duration: syncedHistory.duration,
                lastWatchTime: identical(syncedHistory, existingHistory)
                    ? updatedHistory.lastWatchTime
                    : syncedHistory.lastWatchTime,
              );
              await WatchHistoryManager.addOrUpdateHistory(updatedHistory);
              await _saveVideoPosition(path, syncedHistory.lastPosition);
              debugPrint(
                'Jellyfin同步成功，更新SharedPreferences位置: ${syncedHistory.lastPosition}ms',
              );
              await syncService.reportPlaybackStart(
                itemId,
                updatedHistory,
                playbackSession: _currentPlaybackSession,
              );
            } else {
              await WatchHistoryManager.addOrUpdateHistory(updatedHistory);
              await syncService.reportPlaybackStart(
                itemId,
                updatedHistory,
                playbackSession: _currentPlaybackSession,
              );
            }
          } catch (e) {
            debugPrint('Jellyfin同步失败，使用本地记录: $e');
            await WatchHistoryManager.addOrUpdateHistory(updatedHistory);
          }
        } else if (isEmbyStream) {
          try {
            final itemId = path.replaceFirst('emby://', '');
            final syncService = EmbyPlaybackSyncService();
            final syncedHistory = await syncService.syncOnPlayStart(
              itemId,
              existingHistory,
            );
            if (syncedHistory != null) {
              updatedHistory = updatedHistory.copyWith(
                watchProgress: syncedHistory.watchProgress,
                lastPosition: syncedHistory.lastPosition,
                duration: syncedHistory.duration,
                lastWatchTime: identical(syncedHistory, existingHistory)
                    ? updatedHistory.lastWatchTime
                    : syncedHistory.lastWatchTime,
              );
              await WatchHistoryManager.addOrUpdateHistory(updatedHistory);
              await _saveVideoPosition(path, syncedHistory.lastPosition);
              debugPrint(
                'Emby同步成功，更新SharedPreferences位置: ${syncedHistory.lastPosition}ms',
              );
              await syncService.reportPlaybackStart(
                itemId,
                updatedHistory,
                playbackSession: _currentPlaybackSession,
              );
            } else {
              await WatchHistoryManager.addOrUpdateHistory(updatedHistory);
              await syncService.reportPlaybackStart(
                itemId,
                updatedHistory,
                playbackSession: _currentPlaybackSession,
              );
            }
          } catch (e) {
            debugPrint('Emby同步失败，使用本地记录: $e');
            await WatchHistoryManager.addOrUpdateHistory(updatedHistory);
          }
        } else {
          await WatchHistoryManager.addOrUpdateHistory(updatedHistory);
        }

        final watchHistoryProvider = _resolveWatchHistoryProvider();
        if (watchHistoryProvider != null) {
          await watchHistoryProvider.addOrUpdateHistory(updatedHistory);
        }
        return;
      }

      final fileName = path.split('/').last;
      final sanitizedFileName = fileName
          .replaceAll(
            RegExp(r'\.(mp4|mkv|avi|mov|flv|wmv)$', caseSensitive: false),
            '',
          )
          .replaceAll(RegExp(r'[_\.-]'), ' ')
          .trim();

      final initialAnimeName = SharedRemoteHistoryHelper.firstNonEmptyString([
            SharedRemoteHistoryHelper.normalizeHistoryName(_animeTitle),
            SharedRemoteHistoryHelper.normalizeHistoryName(
              _initialHistoryItem?.animeName,
            ),
            sanitizedFileName.isEmpty
                ? null
                : SharedRemoteHistoryHelper.normalizeHistoryName(
                    sanitizedFileName,
                  ),
          ]) ??
          '未知动画';

      final initialEpisodeTitle = SharedRemoteHistoryHelper.firstNonEmptyString(
        [_initialHistoryItem?.episodeTitle, _episodeTitle],
      );

      final initialEpisodeId = _episodeId ?? _initialHistoryItem?.episodeId;
      final initialAnimeId = _animeId ?? _initialHistoryItem?.animeId;
      final initialLastPosition = _position.inMilliseconds > 0
          ? _position.inMilliseconds
          : (_initialHistoryItem?.lastPosition ?? 0);
      final initialDuration = _duration.inMilliseconds > 0
          ? _duration.inMilliseconds
          : (_initialHistoryItem?.duration ?? 0);
      final initialProgress = _progress > 0
          ? _progress
          : (_initialHistoryItem?.watchProgress ?? 0.0);

      final item = WatchHistoryItem(
        filePath: path,
        animeName: initialAnimeName,
        episodeTitle: initialEpisodeTitle,
        episodeId: initialEpisodeId,
        animeId: initialAnimeId,
        lastPosition: initialLastPosition,
        duration: initialDuration,
        watchProgress: initialProgress,
        lastWatchTime: DateTime.now(),
        thumbnailPath: _initialHistoryItem?.thumbnailPath,
        isFromScan: _initialHistoryItem?.isFromScan ?? false,
      );

      final bool isJellyfinStream = path.startsWith('jellyfin://');
      final bool isEmbyStream = path.startsWith('emby://');

      if (isJellyfinStream) {
        try {
          final itemId = path.replaceFirst('jellyfin://', '');
          final syncService = JellyfinPlaybackSyncService();
          final syncedHistory = await syncService.syncOnPlayStart(itemId, item);
          if (syncedHistory != null) {
            await WatchHistoryManager.addOrUpdateHistory(syncedHistory);
            await _saveVideoPosition(path, syncedHistory.lastPosition);
            debugPrint(
              'Jellyfin同步成功（新记录），更新SharedPreferences位置: ${syncedHistory.lastPosition}ms',
            );
            await syncService.reportPlaybackStart(
              itemId,
              syncedHistory,
              playbackSession: _currentPlaybackSession,
            );
          } else {
            await WatchHistoryManager.addOrUpdateHistory(item);
            await syncService.reportPlaybackStart(
              itemId,
              item,
              playbackSession: _currentPlaybackSession,
            );
          }
        } catch (e) {
          debugPrint('Jellyfin同步失败（新记录），使用本地记录: $e');
          await WatchHistoryManager.addOrUpdateHistory(item);
        }
      } else if (isEmbyStream) {
        try {
          final itemId = path.replaceFirst('emby://', '');
          final syncService = EmbyPlaybackSyncService();
          final syncedHistory = await syncService.syncOnPlayStart(itemId, item);
          if (syncedHistory != null) {
            await WatchHistoryManager.addOrUpdateHistory(syncedHistory);
            await _saveVideoPosition(path, syncedHistory.lastPosition);
            debugPrint(
              'Emby同步成功（新记录），更新SharedPreferences位置: ${syncedHistory.lastPosition}ms',
            );
            await syncService.reportPlaybackStart(
              itemId,
              syncedHistory,
              playbackSession: _currentPlaybackSession,
            );
          } else {
            await WatchHistoryManager.addOrUpdateHistory(item);
            await syncService.reportPlaybackStart(
              itemId,
              item,
              playbackSession: _currentPlaybackSession,
            );
          }
        } catch (e) {
          debugPrint('Emby同步失败（新记录），使用本地记录: $e');
          await WatchHistoryManager.addOrUpdateHistory(item);
        }
      } else {
        await WatchHistoryManager.addOrUpdateHistory(item);
      }

      _resolveWatchHistoryProvider()?.refresh();
    } catch (e) {
      //debugPrint('初始化观看记录时出错: $e\n$s');
    }
  }
}
