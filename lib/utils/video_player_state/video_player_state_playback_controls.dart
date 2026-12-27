part of video_player_state;

class _PlaybackCommand {
  _PlaybackCommand(this.player, this.generation, this.playing);

  final Player player;
  final int generation;
  final bool playing;
  final settled = Completer<void>();
}

// A new seek or transport choice retires the entire queue, even if the
// original native operation is still waiting for a video frame.
class _FrameSteps {
  _FrameSteps(this.player, this.generation, this.intent, this.seek);

  final Player player;
  final int generation;
  final int intent;
  final int seek;
  final forward = Queue<bool>();
}

extension VideoPlayerStatePlaybackControls on VideoPlayerState {
  Future<void> _restoreSystemUiOverlayStyleIfNeeded() async {
    if (kIsWeb || !(Platform.isIOS || Platform.isAndroid)) return;

    final context = _context;
    final brightness = (context != null && context.mounted)
        ? Theme.of(context).brightness
        : WidgetsBinding.instance.platformDispatcher.platformBrightness;
    final isDark = brightness == Brightness.dark;

    SystemChrome.setSystemUIOverlayStyle(
      SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
        // iOS 使用 statusBarBrightness 控制图标颜色，值与期望颜色相反
        statusBarBrightness: isDark ? Brightness.dark : Brightness.light,
      ),
    );
  }

  void _logMacOSHdrResetTrace(String message) {
    if (!kIsWeb &&
        Platform.isMacOS &&
        Platform.environment['NIPAPLAY_MACOS_HDR_EXIT_TRACE'] == '1') {
      debugPrint('[HDRExit][Reset] $message');
    }
  }

  // 切换菜单栏显示/隐藏状态（仅用于平板设备）
  void toggleAppBarVisibility() async {
    if (isTablet) {
      _isAppBarHidden = !_isAppBarHidden;

      // 当切换到全屏状态时，同时隐藏系统状态栏
      if (_isAppBarHidden) {
        // 进入全屏状态，隐藏系统UI
        try {
          await ScreenOrientationManager.instance.setSystemUiMode(
            SystemUiMode.immersiveSticky,
          );
        } catch (e) {
          debugPrint('隐藏系统UI时出错: $e');
        }
      } else {
        // 退出全屏状态，显示系统UI
        try {
          await ScreenOrientationManager.instance
              .setSystemUiMode(SystemUiMode.edgeToEdge);
        } catch (e) {
          debugPrint('显示系统UI时出错: $e');
        }
      }
      await _restoreSystemUiOverlayStyleIfNeeded();

      _notifyListeners();
    }
  }

  Future<void> resetPlayer({bool switchingKernel = false}) {
    // OHOS reuses the same surface and must finish native stop/clear first.
    // Elsewhere a new open may retire the old player while its thumbnail
    // is still being saved. The generation checks below guard that exit.
    if (!globals.isHarmonyOS) {
      return _resetPlayer(switchingKernel: switchingKernel);
    }
    return _playerResetFuture ??= _resetPlayer(switchingKernel: switchingKernel)
        .whenComplete(() => _playerResetFuture = null);
  }

  Future<void> _resetPlayer({required bool switchingKernel}) async {
    final exitGeneration = ++_playbackGeneration;
    _audioTrackManager.setCurrentVideoPath(null);
    _sourceResolutionGeneration++;
    try {
      debugPrint('[PlayerReset] begin kernel=${player.getPlayerKernelName()}');
      _pendingPlayerExit = (
        generation: exitGeneration,
        switchingKernel: switchingKernel,
      );
      _logMacOSHdrResetTrace(
        'resetPlayer start path=$_currentVideoPath status=$_status hasVideo=$hasVideo playerState=${player.state}',
      );

      // 立即重置屏幕方向，不受后续等待阻塞，避免用户被卡在横屏状态
      if (globals.isMobilePlatform) {
        final orientation = ScreenOrientationManager.instance;
        // The phone back action already restored portrait. Repeating that
        // transition on OHOS adds another system-UI timeout before exit.
        final portraitAlreadyRestored = globals.isHarmonyOS &&
            globals.isPhone &&
            !orientation.isLandscape &&
            !orientation.isTransitioning;
        if (!portraitAlreadyRestored) {
          await orientation.resetOrientation();
        }
        _isFullscreen = false;
        await _restoreSystemUiOverlayStyleIfNeeded();
      }

      // 等待退出截图完成后再保存观看记录和停止播放器
      // 截图依赖 player.snapshot()，播放器停止后截图会失败
      // 须先等截图完成，_currentThumbnailPath 才是最新值，_updateWatchHistory 才能写入正确缩略图
      if (_isCapturingFrame) {
        // The OHOS native surface can stop drawing while the phone rotates.
        // Its thumbnail is best effort and must not hold up leaving playback.
        final screenshotWait = globals.isHarmonyOS &&
                player.getPlayerKernelName() == 'MDK'
            ? const Duration(milliseconds: 300)
            : const Duration(seconds: 4);
        _logMacOSHdrResetTrace('waiting for exit screenshot to complete');
        try {
          await Future.any([
            _waitForScreenshotComplete(),
            Future.delayed(screenshotWait),
          ]);
          _logMacOSHdrResetTrace(
            'exit screenshot wait done, isCapturing=$_isCapturingFrame',
          );
        } catch (e) {
          debugPrint('等待截图完成异常: $e');
        } finally {
          // 超时后强制重置截图状态，避免影响后续操作
          if (_isCapturingFrame && exitGeneration == _playbackGeneration) {
            _isCapturingFrame = false;
            _screenshotCompleter = null;
            _logMacOSHdrResetTrace(
                'force reset screenshot state after timeout');
          }
        }
      }

      if (_isDisposed || exitGeneration != _playbackGeneration) return;

      // 在停止播放前保存最后的观看记录
      // 截图已完成，_currentThumbnailPath 是最新值，不会被旧缩略图覆盖
      if (_currentVideoPath != null) {
        await _updateWatchHistory(forceRemoteSync: true);
        unawaited(
          AutoSyncService.instance.syncOnPlaybackEnd().catchError((error) {
            debugPrint('退出播放时增量同步失败: $error');
          }),
        );
      }

      if (_isDisposed || exitGeneration != _playbackGeneration) return;

      // Jellyfin同步：如果是Jellyfin流媒体，停止同步
      if (_currentVideoPath != null &&
          _currentVideoPath!.startsWith('jellyfin://')) {
        try {
          final itemId = _currentVideoPath!.replaceFirst('jellyfin://', '');
          final syncService = JellyfinPlaybackSyncService();
          final historyItem = await WatchHistoryManager.getHistoryItem(
            _currentVideoPath!,
          );
          if (historyItem != null) {
            await syncService.reportPlaybackStopped(
              itemId,
              historyItem,
              isCompleted: false,
            );
          }
        } catch (e) {
          debugPrint('Jellyfin播放停止同步失败: $e');
        }
      }

      if (_isDisposed || exitGeneration != _playbackGeneration) return;

      // Emby同步：如果是Emby流媒体，停止同步
      if (_currentVideoPath != null &&
          _currentVideoPath!.startsWith('emby://')) {
        try {
          final itemId = _currentVideoPath!.replaceFirst('emby://', '');
          final syncService = EmbyPlaybackSyncService();
          final historyItem = await WatchHistoryManager.getHistoryItem(
            _currentVideoPath!,
          );
          if (historyItem != null) {
            await syncService.reportPlaybackStopped(
              itemId,
              historyItem,
              isCompleted: false,
            );
          }
        } catch (e) {
          debugPrint('Emby播放停止同步失败: $e');
        }
      }

      if (_isDisposed || exitGeneration != _playbackGeneration) return;

      // 重置解码器信息
      SystemResourceMonitor().setActiveDecoder("未知");

      // 先停止UI更新Ticker，防止错误检测在重置过程中运行
      if (_uiUpdateTicker != null) {
        _uiUpdateTicker!.stop();
        _uiUpdateTicker!.dispose();
        _uiUpdateTicker = null;
      }

      // 清除字幕设置（同时更新SubtitleManager状态）
      if (!globals.isHarmonyOS) {
        _subtitleManager.clearExternalSubtitle();
      }

      // Hide the outgoing picture while native decoding stops off-thread.
      // A new open waits for _playerResetFuture before changing the player.
      if (globals.isHarmonyOS) {
        _status = PlayerStatus.idle;
        _notifyListeners();
        // Clearing media can also wait for native surface buffers, so both
        // stop and clear must finish off-thread before a new open is allowed.
        await player.stopAndWait(clearMedia: true);
        // Reset already notifies UI; avoid reapplying subtitle properties.
        _subtitleManager.clearExternalSubtitle(notifyListenersToo: false);
      } else {
        _releasePlayerAfterExit(switchingKernel: switchingKernel);
      }

      // 释放纹理，确保资源被正确释放
      if (!globals.isHarmonyOS && player.textureId.value != null) {
        // Keep the null check for reading
        _disposeTextureResources();
        // player.textureId.value = null; // COMMENTED OUT
      }

      // 重置状态
      await _clearTimelinePreviewFiles();
      if (_isDisposed || exitGeneration != _playbackGeneration) return;
      _currentVideoPath = null;
      _currentMediaKey = null;
      _macOSWindowHostedVideoRect = null;
      _danmakuOverlayKey = 'idle'; // 重置弹幕覆盖层key
      _position = Duration.zero;
      _duration = Duration.zero;
      _progress = 0.0;
      _bufferedPositionMs = 0;
      _error = null;
      _animeTitle = null; // 清除动画标题
      _episodeTitle = null; // 清除集数标题
      _danmakuList = []; // 清除弹幕列表
      _danmakuListVersion++;
      _missingRemoteDanmaku = null;
      _danmakuTracks.clear();
      _danmakuTrackEnabled.clear();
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
      _subtitleManager.clearSubtitleTrackInfo();
      _isAppBarHidden = false; // 重置平板设备菜单栏隐藏状态

      // 重置系统UI显示状态
      if (globals.isTabletLikeMobile) {
        try {
          await ScreenOrientationManager.instance
              .setSystemUiMode(SystemUiMode.edgeToEdge);
        } catch (e) {
          debugPrint('重置系统UI时出错: $e');
        }
        await _restoreSystemUiOverlayStyleIfNeeded();
      }

      if (_isDisposed || exitGeneration != _playbackGeneration) return;
      _setStatus(PlayerStatus.idle);
      _logMacOSHdrResetTrace(
        'status set idle path=$_currentVideoPath status=$_status playerState=${player.state}',
      );

      // 关闭唤醒锁
      try {
        _setWakelockSafely(false);
      } catch (e) {
        //debugPrint("Error disabling wakelock: $e");
      }

      _notifyListeners();
      debugPrint('[PlayerReset] completed');
      _logMacOSHdrResetTrace(
        'resetPlayer notifyListeners path=$_currentVideoPath status=$_status hasVideo=$hasVideo playerState=${player.state}',
      );
    } catch (e) {
      debugPrint('[PlayerReset] failed: $e');
      _logMacOSHdrResetTrace('resetPlayer error error=$e');
      //debugPrint('重置播放器时出错: $e');
      rethrow;
    } finally {
      if (_pendingPlayerExit?.generation == exitGeneration) {
        _pendingPlayerExit = null;
      }
      _logMacOSHdrResetTrace(
        'resetPlayer finally path=$_currentVideoPath status=$_status hasVideo=$hasVideo playerState=${player.state}',
      );
    }
  }

  void _releasePlayerAfterExit({required bool switchingKernel}) {
    final next = player.resetAfterMediaExit(switchingKernel: switchingKernel);
    if (!identical(next, player)) {
      player = next;
      // A surface that is still waiting for the old native attach must not
      // hold the new player behind that in-flight operation.
      _playerSurfaceGeneration++;
      _subtitleManager.updatePlayer(next);
      _audioTrackManager.updatePlayer(next);
      _decoderManager.updatePlayer(next);
      _erikaPlayerToConfigure = next;
    } else if (_mutedForExit && !_useSystemVolume) {
      applyPlayerVolume();
    }
    _mutedForExit = false;
  }

  // 帮助释放纹理资源
  void _disposeTextureResources() {
    try {
      // 清空可能的缓冲内容
      if (player.state != PlaybackState.stopped) {
        player.state = PlaybackState.stopped;
      }

      // Reset must finish clearing the old media before a new open or kernel
      // swap takes over. A delayed second clear can erase the next video.
      player.media = '';
    } catch (e) {
      //debugPrint('释放纹理资源时出错: $e');
    }
  }

  void _setStatus(
    PlayerStatus newStatus, {
    String? message,
    bool clearPreviousMessages = false,
    bool resetState = false,
  }) {
    final wasPlaying = _status == PlayerStatus.playing;
    if (newStatus == PlayerStatus.idle || resetState) {
      _resetVideoState();
    }
    // 在状态即将从loading或recognizing变为ready或playing时，设置最终加载阶段标志
    if ((_status == PlayerStatus.loading ||
            _status == PlayerStatus.recognizing) &&
        (newStatus == PlayerStatus.ready ||
            newStatus == PlayerStatus.playing)) {
      _isInFinalLoadingPhase = true;

      // 延迟通知UI刷新，给足够时间处理状态变更
      Future.microtask(() {
        _notifyListeners();
      });
    }

    if (newStatus == PlayerStatus.loading) {
      _isStartupMessageFlowActive = true;
    }
    if (clearPreviousMessages) {
      _statusMessages.clear();
    }
    if (message != null && message.isNotEmpty) {
      if (_isStartupMessageFlowActive) {
        _recordStartupStatusMessage(message);
      } else {
        _statusMessages.add(message);
      }
    }

    final preservePlaybackStatus = _isBackgroundDanmakuLoading &&
        (_status == PlayerStatus.playing || _status == PlayerStatus.paused) &&
        (newStatus == PlayerStatus.recognizing ||
            newStatus == PlayerStatus.ready ||
            newStatus == PlayerStatus.playing);
    final preserveStartupLoadingStatus = _isStartupMessageFlowActive &&
        (_status == PlayerStatus.loading ||
            _status == PlayerStatus.recognizing) &&
        newStatus == PlayerStatus.playing;
    if (preservePlaybackStatus || preserveStartupLoadingStatus) {
      _notifyListeners();
      return;
    }

    _status = newStatus;
    if (newStatus == PlayerStatus.paused) {
      _isInFinalLoadingPhase = false;
    }
    if (_durationChanges != null &&
        (newStatus == PlayerStatus.ready || newStatus == PlayerStatus.paused)) {
      // Catch any duration event between the first metadata read and ready.
      _updatePlaybackDuration(player.mediaInfo.duration);
    }
    if (newStatus == PlayerStatus.ready ||
        newStatus == PlayerStatus.error ||
        newStatus == PlayerStatus.idle ||
        newStatus == PlayerStatus.disposed) {
      _isStartupMessageFlowActive = false;
    }

    // Wakelock logic
    if (_status == PlayerStatus.playing) {
      // 视频一开始播放就后台预热播放列表。片尾的“是否有下一话”检查
      // 会直接命中缓存，不再等待 WebDAV/SMB/媒体服务器枚举目录。
      if (!wasPlaying) {
        unawaited(preloadPlaybackPlaylist());
      }
      try {
        _setWakelockSafely(true);
        ////debugPrint("Wakelock enabled: Playback started/resumed.");
      } catch (e) {
        ////debugPrint("Error enabling wakelock: $e");
      }

      if (_needsAnime4KSurfaceScaleRefresh) {
        _needsAnime4KSurfaceScaleRefresh = false;
        _scheduleAnime4KSurfaceScaleRefresh();
      }

      // 在播放开始后一小段时间重置最终加载阶段标志
      final generation = _playbackGeneration;
      Future.delayed(const Duration(milliseconds: 200), () {
        if (_isDisposed || generation != _playbackGeneration) return;
        _isInFinalLoadingPhase = false;
        _notifyListeners();
      });
    } else {
      // Disable for any other status (paused, error, idle, disposed, ready, loading, recognizing)
      try {
        _setWakelockSafely(false);
        ////debugPrint("Wakelock disabled. Status: $_status");
      } catch (e) {
        ////debugPrint("Error disabling wakelock: $e");
      }
    }

    _notifyListeners();
  }

  void _requestPlaybackErrorDialog() {
    if (_playbackErrorDialogRequested || _isDisposed) return;
    _playbackErrorDialogRequested = true;
    final request = _sourceResolutionGeneration;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_isDisposed ||
          request != _sourceResolutionGeneration ||
          _status != PlayerStatus.error) {
        return;
      }
      final callback = onSeriousPlaybackErrorAndShouldPop;
      if (callback != null) {
        callback();
        return;
      }

      // Fallback for playback surfaces that have not installed the normal UI
      // callback. Remote load failures must never remain silent.
      final dialogContext = _context;
      if (dialogContext == null || !dialogContext.mounted) return;
      unawaited(
        BlurDialog.show<void>(
          context: dialogContext,
          title: '播放错误',
          content: MediaSourceUtils.playbackErrorForDisplay(
            _error ?? '远程视频载入失败，请检查网络或存储设备。',
            _currentVideoPath,
          ),
          actions: [
            TextButton(
              onPressed: () {
                Navigator.of(dialogContext).pop();
                resetPlayer();
              },
              child: const Text('确定'),
            ),
          ],
        ),
      );
    });
  }

  void togglePlayPause() {
    if (playbackRequested) {
      pause();
    } else {
      play();
    }
  }

  // 取消自动播放下一话
  void cancelAutoNextEpisode() {
    AutoNextEpisodeService.instance.cancelAutoNext();
  }

  Future<void> _handlePlaybackEndAction() async {
    if (_currentVideoPath == null) {
      return;
    }
    BodySignals.changed('playback.ended', _currentVideoPath!,
        {'path': _currentVideoPath, 'endAction': _playbackEndAction.name});

    switch (_playbackEndAction) {
      case PlaybackEndAction.autoNext:
        if (_context != null && _context!.mounted) {
          await AutoNextEpisodeService.instance.startAutoNextEpisode(
            _context!,
            _currentVideoPath!,
          );
        }
        break;
      case PlaybackEndAction.loop:
        AutoNextEpisodeService.instance.cancelAutoNext();
        await _restartPlaybackFromBeginning();
        break;
      case PlaybackEndAction.pause:
        AutoNextEpisodeService.instance.cancelAutoNext();
        break;
      case PlaybackEndAction.exitPlayer:
        AutoNextEpisodeService.instance.cancelAutoNext();
        if (_context != null && _context!.mounted) {
          final currentContext = _context!;
          Future.microtask(() {
            if (_context != null &&
                _context!.mounted &&
                identical(currentContext, _context)) {
              Navigator.of(currentContext).maybePop();
            }
          });
        }
        break;
    }
  }

  Future<void> _restartPlaybackFromBeginning() async {
    if (!hasVideo) {
      return;
    }
    try {
      _isSeeking = true;
      _position = Duration.zero;
      _progress = 0.0;
      _bufferedPositionMs = 0;
      _playbackTimeMs.value = 0;
      _lastRawPlayerMs = -1; // 重置平滑时钟，下次 Ticker 重新对齐
      //  P2-LOOP-RESTART 修复：补齐 seekTo() 中正确设置的三个锚点字段
      // 根因：缺少 _smoothAnchorMs/_smoothAnchorElapsedUs/_seekTargetMs 设置
      //  Ticker callback 下一帧从旧 player.position 重新锚定
      //  playbackTimeMs 被覆盖回末尾  弹幕/视频跳回  鬼畜
      // 参照：seekTo() (line 670-674) 正确设置了这三个字段
      _smoothAnchorMs = 0.0;
      _smoothAnchorElapsedUs = _lastElapsedUs;
      _seekTargetMs = 0.0; // 启用 seek 保护，而非清除
      _anchorSetBySeek = true; // 标记锚点由 seek/loop 设置
      _seekRevision++;
      // [LOOP-RESTART-DIAG] 诊断：记录重置后的锚点状态
      if (!kReleaseMode) {
        debugPrint('[LOOP-RESTART-DIAG] AFTER RESET: '
            'smoothAnchorMs=${_smoothAnchorMs.toStringAsFixed(1)} '
            'smoothAnchorElapsedUs=$_smoothAnchorElapsedUs '
            'lastElapsedUs=$_lastElapsedUs '
            'seekTargetMs=$_seekTargetMs '
            'lastRawPlayerMs=$_lastRawPlayerMs');
      }
      _notifyListeners();
      player.seek(position: 0);
      if (_status != PlayerStatus.playing) {
        play();
      }
    } catch (e) {
      debugPrint('[循环播放] 重新开始失败: ' + e.toString());
    } finally {
      _isSeeking = false;
    }
  }

  bool _ownsPlaybackCommand(Player target, int generation) =>
      !_isDisposed &&
      identical(player, target) &&
      _playbackGeneration == generation;

  _PlaybackCommand? get _currentPlaybackCommand {
    final pending = _pendingPlaybackCommand;
    if (pending == null ||
        !_ownsPlaybackCommand(pending.player, pending.generation)) {
      return null;
    }
    return pending;
  }

  /// The user's latest choice can precede the corresponding native event.
  bool get playbackRequested =>
      _currentPlaybackCommand?.playing ?? _status == PlayerStatus.playing;

  void _requestPlayback({required bool playing}) {
    final previous = _currentPlaybackCommand;
    final command = _PlaybackCommand(player, _playbackGeneration, playing);
    _pendingPlaybackCommand = command;
    unawaited(_runPlaybackCommand(command, previous));
  }

  Future<void> _runPlaybackCommand(
    _PlaybackCommand command,
    _PlaybackCommand? previous,
  ) async {
    final target = command.player;
    bool current() => hasVideo && identical(_currentPlaybackCommand, command);
    try {
      // In particular, Erika ignores pause before play has completed. Wait
      // for the previous native call, and skip any superseded queued ones.
      if (previous != null) await previous.settled.future;
      if (!current()) return;
      try {
        if (command.playing) {
          await target.playDirectly();
        } else {
          await target.pauseDirectly();
        }
      } catch (error) {
        if (!current()) return;
        debugPrint('[VideoPlayerState] 播放控制失败: $error');
        // An idle Erika player can require reopening the media after resume.
        if (command.playing &&
            target.getPlayerKernelName().toLowerCase().contains('erika') &&
            (_currentVideoPath?.isNotEmpty ?? false)) {
          try {
            await target.retryCurrentMediaLoad();
            if (!current()) return;
            await Future<void>.delayed(const Duration(milliseconds: 300));
            if (!current()) return;
            await target.playDirectly();
          } catch (reopenError) {
            debugPrint('[VideoPlayerState] 重载 media 失败: $reopenError');
          }
        }
        if (!current()) return;
        target.state =
            command.playing ? PlaybackState.playing : PlaybackState.paused;
      }
      if (!current()) return;
      if (command.playing) {
        _setStatus(PlayerStatus.playing, message: '开始播放');
        if (current()) _submitWatchHistoryToDandanplay();
      } else {
        _setStatus(PlayerStatus.paused, message: '已暂停');
      }
    } finally {
      if (identical(_pendingPlaybackCommand, command)) {
        _pendingPlaybackCommand = null;
      }
      command.settled.complete();
    }
  }

  void pause() {
    if (_isDisposed) return;
    _playbackIntentGeneration++;
    if (playbackRequested ||
        (_status == PlayerStatus.ready && _currentPlaybackCommand == null)) {
      final bool isWindowsMediaKit = !kIsWeb &&
          Platform.isWindows &&
          player.getPlayerKernelName() == 'Media Kit';
      if (isWindowsMediaKit) {
        try {
          // Hint mpv to pause immediately on Windows to reduce control latency.
          player.setProperty('pause', 'yes');
        } catch (_) {}
        _setStatus(PlayerStatus.paused, message: '已暂停');
      }

      final target = player;
      final generation = _playbackGeneration;
      _requestPlayback(playing: false);

      // Jellyfin同步：如果是Jellyfin流媒体，报告暂停状态
      if (_currentVideoPath != null &&
          _currentVideoPath!.startsWith('jellyfin://')) {
        try {
          final syncService = JellyfinPlaybackSyncService();
          syncService.reportPlaybackPaused(_position.inMilliseconds);
        } catch (e) {
          debugPrint('Jellyfin暂停状态报告失败: $e');
        }
      }

      // Emby同步：如果是Emby流媒体，报告暂停状态
      if (_currentVideoPath != null &&
          _currentVideoPath!.startsWith('emby://')) {
        try {
          final syncService = EmbyPlaybackSyncService();
          syncService.reportPlaybackPaused(_position.inMilliseconds);
        } catch (e) {
          debugPrint('Emby暂停状态报告失败: $e');
        }
      }

      _saveCurrentPositionToHistory();
      final bool deferInteractiveThumbnailCapture =
          _usesWindowsPlatformVideoSurface;
      if (deferInteractiveThumbnailCapture) {
        // 在暂停时触发截图（Windows+MediaKit 延迟，避免与 mpv 暂停竞争）
        if (_currentThumbnailPath == null || _currentThumbnailPath!.isEmpty) {
          Future.delayed(const Duration(seconds: 3), () {
            if (_ownsPlaybackCommand(target, generation) &&
                _status == PlayerStatus.paused &&
                !playbackRequested &&
                !_isCapturingFrame &&
                (_currentThumbnailPath == null ||
                    _currentThumbnailPath!.isEmpty)) {
              _captureConditionalScreenshot("暂停时");
            }
          });
        }
      } else if (isWindowsMediaKit) {
        // Windows+MediaKit 暂停后不做 snapshot：暂停态对 mpv 渲染管线取帧
        // 会在本地大文件（MFT 硬解）上冻死 platform 线程（UI 全卡）。
        // 缩略图由首播截图提供；恢复播放后由现有条件截图补新帧。
      } else {
        _captureConditionalScreenshot("暂停时");
      }
      // 保存暂停时的 playbackTimeMs，用于恢复时平滑衔接
      _pausedPlaybackTimeMs = _playbackTimeMs.value;
      // 停止UI更新Ticker，避免继续产帧
      _uiUpdateTicker?.stop();
      // _setWakelockSafely(false); // Already handled by _setStatus
    }
  }

  void play() {
    if (_isDisposed) return;
    _playbackIntentGeneration++;
    if (!hasVideo || playbackRequested) return;
    // <<< ADDED DEBUG LOG >>>
    debugPrint(
      '[VideoPlayerState] play() called. hasVideo: $hasVideo, _status: $_status, '
      'currentMedia: ${_redactMediaUrlForLog(player.media)}',
    );
    final bool isWindowsMediaKit = !kIsWeb &&
        Platform.isWindows &&
        player.getPlayerKernelName() == 'Media Kit';
    if (isWindowsMediaKit) {
      try {
        // Ensure mpv is unpaused immediately on Windows.
        player.setProperty('pause', 'no');
      } catch (_) {}
    }
    _ensurePlayerVolumeMatchesPlatformPolicy();
    // 兜底恢复：若 handleBackButton 静音后未经 resetPlayer 进入新一轮播放（如错误弹窗流程）
    if (_mutedForExit) {
      if (!_useSystemVolume) {
        applyPlayerVolume();
      }
      _mutedForExit = false;
    }
    if (hasVideo) {
      _lastPlaybackStartMs = DateTime.now().millisecondsSinceEpoch;
      if (isWindowsMediaKit) {
        _setStatus(PlayerStatus.playing, message: '开始播放');
      }
      final target = player;
      final generation = _playbackGeneration;
      _requestPlayback(playing: true);

      // 在首次播放时进行截图
      if (!_hasInitialScreenshot) {
        _hasInitialScreenshot = true;
        if (!_usesWindowsPlatformVideoSurface) {
          // 延迟一秒再截图，确保视频已经开始显示
          Future.delayed(const Duration(seconds: 1), () {
            if (!_ownsPlaybackCommand(target, generation)) return;
            _captureConditionalScreenshot("首次播放时");
          });
        }
      }
      // 视频开始播放后更新解码器信息
      Future.delayed(const Duration(seconds: 1), () {
        if (!_ownsPlaybackCommand(target, generation)) return;
        _updateCurrentActiveDecoder();
      });
      // _resetHideControlsTimer(); // Temporarily commented out as the method name is uncertain.
      // Please provide the correct method if you want to show controls on play.

      // 确保UI更新Ticker在播放时启动
      if (_uiUpdateTicker == null) {
        _startUiUpdateTimer();
      }
      if (!(_uiUpdateTicker?.isActive ?? false)) {
        //  P2 修复：恢复播放时重设锚点，避免 Ticker elapsed 重置导致 elapsedDeltaUs 负值
        // Flutter Ticker stop()+start() 后 elapsed 从 0 重新开始，
        // 但 _smoothAnchorElapsedUs 保留暂停前的值（如 5,000,000μs），
        // 导致恢复首帧 elapsedDeltaUs = 16,667 - 5,000,000 = 负数  smoothMs 大幅落后
        //
        //  P3 修复：使用暂停时保存的 playbackTimeMs 作为锚点，
        // 而不是让首帧走"重锚到 player.position"路径。
        // mpv 恢复后 player.position 可能回退（比暂停前小几十ms），
        // 直接锚定到 playerMs 会导致弹幕跳变到错误时间点。
        // 使用暂停时的精确值确保弹幕从暂停位置无缝继续。
        if (_pausedPlaybackTimeMs != null) {
          // ════════════════════════════════════════════════════════════════════
          //  切集污染判定（2026-06-21）：丢弃可疑的 _pausedPlaybackTimeMs
          // ════════════════════════════════════════════════════════════════════
          // 正常暂停恢复：_pausedPlaybackTimeMs 是本集暂停位置，用作锚点无缝继续
          // 切集污染：_pausedPlaybackTimeMs 是旧集末尾（_clearPreviousVideoState 漏清理时），
          //   误用会导致 playbackTimeMs 卡在旧集末尾  弹幕查不到  后续突跌回弹
          //   判定：_pausedPlaybackTimeMs > 新集 duration+1s（旧集末尾超过新集时长）
          //         或 _pausedPlaybackTimeMs>1s 且 _position<100ms（旧集末尾值 + 新集开头位置）
          final isSuspectEpisodeSwitch = _pausedPlaybackTimeMs! >
                  _duration.inMilliseconds.toDouble() + 1000.0 ||
              (_pausedPlaybackTimeMs! > 1000.0 &&
                  _position.inMilliseconds < 100);
          if (!kReleaseMode) {
            debugPrint('[EP-SWITCH-DIAG] play() RESUME-FROM-PAUSE: '
                'pausedPlaybackTimeMs=${_pausedPlaybackTimeMs!.toStringAsFixed(1)}ms '
                'newDuration=${_duration.inMilliseconds}ms '
                'newPosition=${_position.inMilliseconds}ms '
                ' SUSPECT_EPISODE_SWITCH=$isSuspectEpisodeSwitch '
                '${isSuspectEpisodeSwitch ? "丢弃旧集末尾污染值，走正常首帧锚定" : "正常暂停恢复，用作锚点"}');
          }
          if (isSuspectEpisodeSwitch) {
            // 丢弃污染值，走正常首帧锚定（ticker 首帧锚定到 player.position=0）
            _smoothAnchorMs = 0.0;
            _smoothAnchorElapsedUs = 0;
            _lastRawPlayerMs = -1;
            _pausedPlaybackTimeMs = null;
          } else {
            _smoothAnchorMs = _pausedPlaybackTimeMs!;
            _smoothAnchorElapsedUs = 0; // Ticker 重启后 elapsed 从 0 开始
            _lastRawPlayerMs = -1; // 保持 -1，让漂移修正自然校准
            _pausedPlaybackTimeMs = null;
          }
        } else {
          _lastRawPlayerMs = -1;
        }
        _lastElapsedUs = 0; // Ticker elapsed 重置后基线也要重置
        _uiUpdateTicker!.start();
      }
    }
  }

  Future<void> stop() async {
    if (_status != PlayerStatus.idle && _status != PlayerStatus.disposed) {
      final target = player;
      final previews = _timelinePreviewSession;
      _playbackGeneration++;
      _sourceResolutionGeneration++;
      _audioTrackManager.setCurrentVideoPath(null);
      _pendingPlaybackCommand = null;
      _setStatus(PlayerStatus.idle, message: '播放已停止');

      // 停止UI更新定时器和Ticker
      _uiUpdateTimer?.cancel();
      if (_uiUpdateTicker != null) {
        _uiUpdateTicker!.stop();
      }

      final clearing = previews?.clear();
      try {
        if (target.supportsAsyncStop) {
          await target.releaseForMediaChange();
        } else {
          target.state = PlaybackState.stopped;
        }
      } finally {
        await clearing;
      }
    }
  }

  void _clearPreviousVideoState() {
    _seekStepFrameRateEstimate = null;
    _resetTimelinePreviewState();
    final exit = _pendingPlayerExit;
    if (exit != null) {
      // A new source was accepted while the old exit was saving its screenshot
      // or history. Finish retiring its player before assigning the new media.
      _releasePlayerAfterExit(switchingKernel: exit.switchingKernel);
      _pendingPlayerExit = null;
      _isCapturingFrame = false;
      _screenshotCompleter = null;
    }
    _cancelDfmStartupGate();
    _isStartupMessageFlowActive = false;
    _playbackGeneration++;
    _audioTrackManager.setCurrentVideoPath(null);
    _pendingPlaybackCommand = null;
    _hasInitialScreenshot = false;
    _isSeeking = false;
    _seekRevision++;
    _isBackgroundDanmakuLoading = false;
    // ════════════════════════════════════════════════════════════════════
    //  切集时清理平滑时钟锚点 + _pausedPlaybackTimeMs（2026-06-21）
    // ════════════════════════════════════════════════════════════════════
    // 原缺陷：_clearPreviousVideoState 不重置平滑时钟字段，旧集末尾位置残留。
    // 切集时序：playNextEpisodetogglePlayPausepause 保存 _pausedPlaybackTimeMs=旧集末尾
    //  initializePlayer_clearPreviousVideoState（此处）不清理
    //  新集 play() 暂停恢复路径误把 _pausedPlaybackTimeMs(旧集末尾) 当新集锚点
    //  playbackTimeMs 卡在旧集末尾（clamp 到新集 duration） 弹幕查不到  后续突跌回弹
    //
    // 切集首个清理点同步重置所有平滑时钟字段 + _pausedPlaybackTimeMs
    // 让新集 play() 走正常首帧锚定（锚定到 player.position=0），而非误用旧集末尾。
    _playbackTimeMs.value = 0.0;
    _smoothAnchorMs = 0.0;
    _smoothAnchorElapsedUs = _lastElapsedUs; // 用当前 elapsed，非 0（0 是暂停恢复专用）
    _seekTargetMs = null; // 切集非 seek 场景，无需 seek 保护
    _lastRawPlayerMs = -1; // 重置，让下次 ticker 走首帧锚定
    _anchorSetBySeek = false;
    _pausedPlaybackTimeMs = null; // 清理旧集暂停保存值，避免新集 play() 误用
    _mdkNearEndLastPositionMs = -1;
    _mdkNearEndStalledSinceMs = 0;
    if (!kReleaseMode) {
      debugPrint('[EP-SWITCH-DIAG] _clearPreviousVideoState ANCHOR RESET: '
          'ptm=0.0 smoothAnchorMs=0.0 smoothAnchorElapsedUs=$_smoothAnchorElapsedUs '
          'seekTargetMs=null lastRawPlayerMs=-1 pausedPlaybackTimeMs=null '
          ' 切集锚点已清理，新集将走正常首帧锚定');
    }
    _subtitleManager.clearExternalSubtitle(notifyListenersToo: false);
    _currentVideoPath = null;
    _currentMediaKey = null;
    _currentActualPlayUrl = null; // 清除实际播放URL
    _currentPlaybackSession = null;
    _currentEmbyAccountKey = null;
    _lastPlaybackStartMs = 0;
    _danmakuOverlayKey = 'idle'; // 重置弹幕覆盖层key
    _currentVideoHash = null;
    _currentThumbnailPath = null;
    _animeTitle = null;
    _episodeTitle = null;
    _episodeId = null; // 清除弹幕ID
    _animeId = null; // 清除弹幕ID
    _initialHistoryItem = null;
    _playbackDetailContext = null;
    _playbackPlaylistCache.invalidate();
    _danmakuList.clear();
    _danmakuListVersion++;
    clearSkipSegments();
    _missingRemoteDanmaku = null;
    _danmakuTracks.clear();
    _danmakuTrackEnabled.clear();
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
    _subtitleManager.clearSubtitleTrackInfo();
    danmakuController
        ?.dispose(); // Assuming danmakuController has a dispose method
    danmakuController = null;
    _setAutoDanmakuOffset(0.0);
    _duration = Duration.zero;
    _position = Duration.zero;
    _progress = 0.0;
    _bufferedPositionMs = 0;
    _needsAnime4KSurfaceScaleRefresh = false;
    _anime4kSurfaceScaleRequestId++;
    _error = null;
    _isAppBarHidden = false; // 重置平板设备菜单栏隐藏状态
    // Do NOT call WakelockPlus.disable() here directly, _setStatus will handle it
  }

  Future<void> _saveCurrentPositionToHistory() async {
    if (_currentVideoPath != null) {
      await _saveVideoPosition(_currentVideoPath!, _position.inMilliseconds);
    }
    await PlaybackPositionStore.instance.flush();
  }

  /// Called only after the user has accepted exiting, before process shutdown.
  Future<void> savePlaybackPositionForExit() async {
    _uiUpdateTicker?.stop();
    _uiUpdateTimer?.cancel();
    await _saveCurrentPositionToHistory();
  }

  void _resetVideoState() {
    _audioTrackManager.setCurrentVideoPath(null);
    _resetTimelinePreviewState();
    _isSeeking = false;
    _seekRevision++;
    if (!kReleaseMode) {
      debugPrint('[LOOP-RESTART-DIAG] _resetVideoState() CALLED: '
          '_status=$_status _seekTargetMs=$_seekTargetMs '
          '_currentVideoPath=$_currentVideoPath');
    }
    _subtitleManager.clearExternalSubtitle(notifyListenersToo: false);
    _position = Duration.zero;
    _progress = 0.0;
    _duration = Duration.zero;
    _bufferedPositionMs = 0;
    _playbackTimeMs.value = 0;
    _lastRawPlayerMs = -1; // 重置平滑时钟
    //  P2-LOOP-RESTART 一致性修复：补齐锚点字段（与 seekTo() 保持一致）
    _smoothAnchorMs = 0.0;
    _smoothAnchorElapsedUs = 0;
    _seekTargetMs =
        null; // [SEEK-TRACE] source=RESET-VIDEO-STATE — idle/stop 场景无需 seek 保护
    _anchorSetBySeek = false; // idle/stop 场景锚点非 seek 设置
    _lastPlaybackStartMs = 0;
    if (!_isErrorStopping) {
      // <<< MODIFIED HERE
      _error = null;
    }
    _currentVideoPath = null;
    _currentMediaKey = null;
    _currentActualPlayUrl = null;
    _currentPlaybackSession = null;
    _currentEmbyAccountKey = null;
    _danmakuOverlayKey = 'idle'; // 重置弹幕覆盖层key
    _currentVideoHash = null;
    _currentThumbnailPath = null;
    _needsAnime4KSurfaceScaleRefresh = false;
    _anime4kSurfaceScaleRequestId++;
    _animeTitle = null;
    _episodeTitle = null;
    _episodeId = null; // 清除弹幕ID
    _animeId = null; // 清除弹幕ID
    _initialHistoryItem = null;
    _playbackDetailContext = null;
    _playbackPlaylistCache.invalidate();
    _danmakuList.clear();
    _danmakuListVersion++;
    clearSkipSegments();
    _missingRemoteDanmaku = null;
    _danmakuTracks.clear();
    _danmakuTrackEnabled.clear();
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
    _subtitleManager.clearSubtitleTrackInfo();
    danmakuController
        ?.dispose(); // Assuming danmakuController has a dispose method
    danmakuController = null;
    _setAutoDanmakuOffset(0.0);
    _videoDuration = Duration.zero;
    _seekStepFrameRateEstimate = null;
  }

  void seekBackwardByStep() {
    seekTo(position - seekStepDuration);
  }

  void seekForwardByStep() {
    seekTo(position + seekStepDuration);
  }

  void seekTo(Duration position) {
    // 仅在自动连播倒计时期间，用户seek才取消自动连播
    try {
      if (AutoNextEpisodeService.instance.isCountingDown) {
        AutoNextEpisodeService.instance.cancelAutoNext();
        debugPrint('[自动连播] 用户seek时取消自动连播倒计时');
      }
    } catch (e) {
      debugPrint('[自动连播] seekTo时取消自动播放失败: $e');
    }
    if (!hasVideo) return;
    BodySignals.changed('playback.seek_requested', _currentVideoPath ?? 'player',
        {'path': _currentVideoPath, 'targetMs': position.inMilliseconds,
          'observation': 'requested; backend settlement is separate'});

    try {
      _isSeeking = true;
      // 确保位置在有效范围内（0 到视频总时长）
      final clampedPosition = Duration(
        milliseconds: position.inMilliseconds.clamp(
          0,
          _duration.inMilliseconds,
        ),
      );

      final revision = ++_seekRevision;
      _anchorSeek(clampedPosition);

      // 更新播放器位置
      player.seek(position: clampedPosition.inMilliseconds);

      // 只让最后一次跳转结束位置保护。延迟回调不应改变播放状态。
      Future<void>.delayed(const Duration(milliseconds: 100), () {
        if (!_isDisposed && revision == _seekRevision) _isSeeking = false;
      });
    } catch (e) {
      //debugPrint('跳转时出错 (已静默处理): $e');
      _error = '跳转时出错: $e';
      _tagError('seek');
      _setStatus(PlayerStatus.idle);
      _isSeeking = false;
    }
  }

  // Seek targets and completed frame steps drive the same subtitle, danmaku
  // and progress clocks. A completed step must not issue another native seek.
  void _anchorSeek(Duration at) {
    _position = at;
    final ms = at.inMilliseconds.toDouble();
    _playbackTimeMs.value = ms;
    if (isPaused) _pausedPlaybackTimeMs = ms;
    _smoothAnchorMs = ms;
    _smoothAnchorElapsedUs = _lastElapsedUs;
    _seekTargetMs = ms;
    _anchorSetBySeek = true;
    if (_duration.inMilliseconds > 0) {
      _progress = ms / _duration.inMilliseconds;
    }
    _notifyListeners();
  }

  void resetAutoHideTimer() {
    if (_controlsVisibilityLocked) {
      return;
    }
    _autoHideTimer?.cancel();
    if (hasVideo && _showControls && !_isControlsHovered) {
      _autoHideTimer = Timer(const Duration(seconds: 5), () {
        if (!_isControlsHovered) {
          setShowControls(false);
        }
      });
    }
  }

  /// Uses a single, television-friendly timeout for large-screen controls.
  ///
  /// The desktop player also owns legacy 1.5 second mouse timers. Those are
  /// deliberately cancelled here so remote navigation always gets five full
  /// seconds after the latest interaction.
  void resetLargeScreenControlsAutoHideTimer() {
    _hideControlsTimer?.cancel();
    _hideMouseTimer?.cancel();
    resetAutoHideTimer();
  }

  /// Idempotently reveals the controls for a remote MENU/Escape event.
  ///
  /// flutter-tvos can surface one remote press both as a key event and as a
  /// navigation popRoute. Making reveal idempotent prevents the two delivery
  /// paths from toggling the controls on and immediately back off.
  void revealLargeScreenControls() {
    _hideControlsTimer?.cancel();
    _hideMouseTimer?.cancel();
    _autoHideTimer?.cancel();

    final visibilityChanged = !_showControls;
    _showControls = true;
    resetLargeScreenControlsAutoHideTimer();
    if (visibilityChanged) {
      _notifyListeners();
    }
  }

  void setControlsHovered(bool value) {
    if (_controlsVisibilityLocked && !value) {
      return;
    }
    _isControlsHovered = value || _controlsVisibilityLocked;
    if (value) {
      _hideControlsTimer?.cancel();
      _hideMouseTimer?.cancel();
      _autoHideTimer?.cancel();
      setShowControls(true);
    } else {
      if (_instantHidePlayerUiEnabled && !globals.isMobilePlatform) {
        _hideControlsTimer?.cancel();
        _hideMouseTimer?.cancel();
        _autoHideTimer?.cancel();
        setShowControls(false);
        return;
      }
      resetHideControlsTimer();
      resetAutoHideTimer();
    }
  }

  void resetHideMouseTimer() {
    if (_controlsVisibilityLocked) {
      return;
    }
    _hideMouseTimer?.cancel();
    if (hasVideo && !_isControlsHovered && !globals.isMobilePlatform) {
      _hideMouseTimer = Timer(const Duration(milliseconds: 1500), () {
        setShowControls(false);
      });
    }
  }

  void resetHideControlsTimer() {
    if (_controlsVisibilityLocked) {
      return;
    }
    _hideControlsTimer?.cancel();
    setShowControls(true);
    if (hasVideo && !_isControlsHovered && !globals.isMobilePlatform) {
      _hideControlsTimer = Timer(const Duration(milliseconds: 1500), () {
        setShowControls(false);
      });
    }
  }

  void handleMouseMove(Offset position) {
    if (_controlsVisibilityLocked) {
      return;
    }
    if (!_isControlsHovered && !globals.isMobilePlatform) {
      resetHideControlsTimer();
      resetHideMouseTimer();
    }
  }

  void toggleControls() {
    setShowControls(!_showControls);
    if (_showControls && hasVideo && !_isControlsHovered) {
      resetHideControlsTimer();
      resetAutoHideTimer();
    }
  }

  void setShowControls(bool value) {
    if (_controlsVisibilityLocked && !value) {
      return;
    }
    _showControls = value;
    if (value) {
      resetAutoHideTimer();
    } else {
      _autoHideTimer?.cancel();
    }
    _notifyListeners();
  }

  void setShowRightMenu(bool value) {
    _showRightMenu = value;
    _notifyListeners();
  }

  bool get hotkeysSuppressed => _controlsVisibilityLocked;

  void setControlsVisibilityLocked(bool value) {
    if (_controlsVisibilityLocked == value) {
      return;
    }
    _controlsVisibilityLocked = value;
    if (value) {
      _hideControlsTimer?.cancel();
      _hideMouseTimer?.cancel();
      _autoHideTimer?.cancel();
      _isControlsHovered = true;
      setShowControls(true);
    } else {
      _isControlsHovered = false;
      resetHideControlsTimer();
      resetAutoHideTimer();
    }
  }

  void toggleRightMenu() {
    setShowRightMenu(!_showRightMenu);
  }

  // 右边缘悬浮菜单管理方法
  void setRightEdgeHovered(bool hovered) {
    if (_isRightEdgeHovered == hovered) return;

    _isRightEdgeHovered = hovered;
    _rightEdgeHoverTimer?.cancel();

    if (hovered) {
      // 鼠标进入右边缘，显示悬浮菜单
      _showHoverSettingsMenu();
    } else {
      // 鼠标离开右边缘，延迟隐藏菜单
      _rightEdgeHoverTimer = Timer(const Duration(milliseconds: 300), () {
        _hideHoverSettingsMenu();
      });
    }

    _notifyListeners();
  }

  void _showHoverSettingsMenu() {
    if (_hoverSettingsMenuOverlay != null || _context == null) return;

    // 导入设置菜单组件，这里需要延迟导入避免循环依赖
    Future.microtask(() {
      if (_context != null && _context!.mounted) {
        _hoverSettingsMenuOverlay = OverlayEntry(
          builder: (context) {
            return _buildHoverSettingsMenu(context);
          },
        );

        Overlay.of(_context!).insert(_hoverSettingsMenuOverlay!);
      }
    });
  }

  void _hideHoverSettingsMenu() {
    _hoverSettingsMenuOverlay?.remove();
    _hoverSettingsMenuOverlay = null;
    _isRightEdgeHovered = false;
    _notifyListeners();
  }

  Widget _buildHoverSettingsMenu(BuildContext context) {
    // 这里会在后面的组件中实现
    return const SizedBox.shrink();
  }

  // 已移除 _startPositionUpdateTimer，功能已合并到 _startUiUpdateTimer

  bool shouldShowAppBar() {
    if (globals.isMobilePlatform) {
      if (isTablet) {
        // 平板设备：根据 _isAppBarHidden 状态决定是否显示菜单栏
        return !hasVideo || !_isAppBarHidden;
      } else {
        // 手机设备：按原有逻辑
        return !hasVideo || !_isFullscreen;
      }
    }
    return !_isFullscreen && !(globals.nextShellHostsPlayer && hasVideo);
  }

  // 手机上在横屏全屏和竖屏窗口布局之间切换；桌面端切换系统全屏。
  Future<void> toggleFullscreen() async {
    if (kIsWeb) return;
    if (_isFullscreenTransitioning) return;

    if (globals.isPhone) {
      _isFullscreenTransitioning = true;
      try {
        if (_isFullscreen) {
          await ScreenOrientationManager.instance.setPhonePlaybackPortrait();
          _isFullscreen = false;
        } else {
          await ScreenOrientationManager.instance.setPhonePlaybackLandscape();
          _isFullscreen = true;
        }
        _notifyListeners();
      } finally {
        _isFullscreenTransitioning = false;
      }
      return;
    }

    if (!Platform.isWindows && !Platform.isMacOS && !Platform.isLinux) return;

    _isFullscreenTransitioning = true;
    try {
      if (!_isFullscreen) {
        await windowManager.setFullScreen(true);
        _isFullscreen = true;
      } else {
        await windowManager.setFullScreen(false);
        _isFullscreen = false;
        // 确保返回到主页面
        if (_context != null) {
          Navigator.of(_context!).popUntil((route) => route.isFirst);
        }
      }

      _notifyListeners();
    } finally {
      _isFullscreenTransitioning = false;
    }
  }

  // 设置上下文
  void setContext(BuildContext context) {
    _context = context;
    _attachPluginDanmakuFilter();
    PluginService.setBuildContext(context);
    _subtitleManager.onUserNotification = (message) {
      final currentContext = _context;
      if (currentContext == null || !currentContext.mounted) {
        debugPrint('SubtitleManager提示被忽略（无可用上下文）: $message');
        return;
      }
      BlurSnackBar.show(currentContext, message);
    };
  }

  // 更新状态消息的方法
  void _updateStatusMessages(List<String> messages) {
    _statusMessages = messages;
    _notifyListeners();
  }

  // 添加单个状态消息的方法
  void _addStatusMessage(String message) {
    if (_isStartupMessageFlowActive) {
      _recordStartupStatusMessage(message);
    } else {
      _statusMessages.add(message);
    }
    _notifyListeners();
  }

  bool _isDfmStartupMessageMode() =>
      !kIsWeb &&
      DanmakuKernelFactory.activePluginRenderer == null &&
      DanmakuKernelFactory.getKernelType() == DanmakuRenderEngine.dfmPlus;

  bool _isDanmakuStartupMessage(String message) {
    return message.contains('弹幕') ||
        message.contains('识别视频') ||
        message.contains('视频识别');
  }

  bool _isFailedStartupMessage(String message) {
    return message.contains('失败') ||
        message.contains('无法') ||
        message.contains('无效') ||
        message.contains('未匹配') ||
        message.contains('未找到') ||
        message.contains('未登录') ||
        message.contains('跳过');
  }

  bool _isCompletedStartupMessage(String message) {
    return message.contains('完成') ||
        message.contains('成功') ||
        message.startsWith('已自动加载');
  }

  String _asStartupProgress(String message) {
    final base = message.trim().replaceFirst(RegExp(r'[.…]+$'), '');
    return '$base...';
  }

  bool _isPendingStartupMessage(String message) {
    return message.endsWith('...') &&
        !message.endsWith('...[完成]') &&
        !message.endsWith('...[失败]');
  }

  void _finishLatestStartupMessage({required bool successful}) {
    if (_statusMessages.isEmpty) return;
    final index = _statusMessages.length - 1;
    final current = _statusMessages[index];
    if (!_isPendingStartupMessage(current)) return;
    _statusMessages[index] = '$current${successful ? '[完成]' : '[失败]'}';
  }

  void _startStartupMessage(String message) {
    final progress = _asStartupProgress(message);
    if (_statusMessages.isNotEmpty && _statusMessages.last == progress) return;
    if (_statusMessages.isNotEmpty &&
        _isPendingStartupMessage(_statusMessages.last) &&
        progress.startsWith('正在初始化播放器') &&
        _statusMessages.last.startsWith('正在初始化播放器')) {
      return;
    }
    _finishLatestStartupMessage(successful: true);
    _statusMessages.add(progress);
  }

  String _failedStageFor(String message) {
    if (message.contains('识别') || message.contains('匹配')) {
      return '正在识别视频...';
    }
    if (message.contains('弹幕')) return '正在加载弹幕...';
    return _asStartupProgress(message);
  }

  void _recordStartupStatusMessage(String message) {
    final trimmed = message.trim();
    if (trimmed.isEmpty) return;

    final isDanmaku = _isDanmakuStartupMessage(trimmed);
    if (_isDfmStartupMessageMode() && isDanmaku) {
      const stage = '全舰弹幕装填...';
      var stageIndex = _statusMessages.lastIndexWhere(
        (entry) => entry.startsWith(stage),
      );
      if (stageIndex < 0) {
        _startStartupMessage(stage);
        stageIndex = _statusMessages.length - 1;
      } else if (!_isFailedStartupMessage(trimmed) &&
          _statusMessages[stageIndex].endsWith('[失败]')) {
        // A later fallback source can recover a failed online attempt. Reuse
        // the same condensed DFM line while that fallback is still working.
        _statusMessages[stageIndex] = stage;
      }
      if (_isFailedStartupMessage(trimmed)) {
        if (_statusMessages[stageIndex] == stage) {
          _statusMessages[stageIndex] = '$stage[失败]';
        }
      }
      return;
    }

    if (trimmed.startsWith('视频识别成功，正在加载弹幕')) {
      _finishLatestStartupMessage(successful: true);
      _startStartupMessage('正在加载弹幕...');
      return;
    }
    if (_isFailedStartupMessage(trimmed)) {
      final failedStage = _failedStageFor(trimmed);
      final activeIsStartupPreparation = _statusMessages.isNotEmpty &&
          _isPendingStartupMessage(_statusMessages.last) &&
          (_statusMessages.last.contains('初始化播放器') ||
              _statusMessages.last.contains('准备') ||
              _statusMessages.last.contains('媒体播放'));
      if (_statusMessages.isEmpty ||
          !_isPendingStartupMessage(_statusMessages.last) ||
          activeIsStartupPreparation) {
        _startStartupMessage(failedStage);
      }
      _finishLatestStartupMessage(successful: false);
      return;
    }
    if (_isCompletedStartupMessage(trimmed) || trimmed == '准备就绪') {
      _finishLatestStartupMessage(successful: true);
      return;
    }
    _startStartupMessage(trimmed);
  }

  // 清除所有状态消息的方法
  void _clearStatusMessages() {
    _statusMessages.clear();
    _notifyListeners();
  }

  // SRT 字幕拖动激活标志：拖动期间屏蔽音量/亮度/进度手势，避免误触
  // （字段声明在 VideoPlayerState 主类，见 video_player_state.dart）
  bool get subtitleDragActive => _subtitleDragActive;

  void setSubtitleDragActive(bool active) {
    if (_subtitleDragActive == active) return;
    _subtitleDragActive = active;
    _notifyListeners();
  }

  // Volume Drag Methods
  void startVolumeDrag() {
    if (!globals.isMobilePlatform) return;
    if (_subtitleDragActive) return; // 字幕拖动中不响应音量手势
    _initialDragVolume = _currentVolume;
    _showVolumeIndicator(); // We'll define this next
    debugPrint("Volume drag started. Initial drag volume: $_initialDragVolume");
  }

  Future<void> updateVolumeOnDrag(
    double verticalDragDelta,
    BuildContext context,
  ) async {
    if (!globals.isMobilePlatform) return;

    final screenHeight = MediaQuery.of(context).size.height;
    // 拖动约 60% 屏幕高度对应 0~100% 音量变化，便于慢速微调。
    final sensitivityFactor = screenHeight * 0.6;

    final double change = -verticalDragDelta / sensitivityFactor;
    double newVolume = _initialDragVolume + change;
    newVolume = newVolume.clamp(0.0, 1.0);

    // 先更新前端状态，避免系统音量设置慢导致手势“粘滞/阻尼”。
    _currentVolume = newVolume;
    _initialDragVolume = newVolume;
    _showVolumeIndicator();
    _scheduleVolumePersistence();
    _notifyListeners();

    try {
      if (_useSystemVolume) {
        _ensurePlayerVolumeMatchesPlatformPolicy();
        _queueSystemVolumeUpdate(newVolume);
      } else {
        // Web 等不支持系统音量时：使用播放器内部音量
        applyPlayerVolume();
      }
    } catch (e) {
      //debugPrint("Failed to set system volume via player: $e");
    }
  }

  void endVolumeDrag() {
    if (!globals.isMobilePlatform) return;
    debugPrint("Volume drag ended. Current volume: $_currentVolume");
    _scheduleVolumePersistence(immediate: true);
  }

  static const int _textureIdCounter = 0;
  static const double _volumeStep = 0.05; // 5% volume change per key press

  void increaseVolume({double? step}) {
    try {
      final double baseStep = step ?? _volumeStep;
      // 使用整数百分比运算避免浮点精度问题（100%95%90% 而非 100%94.9%89.9%）
      final int currentPercent = (_currentVolume * 100).round();
      final int stepPercent = (baseStep * 100).round();
      final int newPercent = (currentPercent + stepPercent).clamp(0, 100);
      final double newVolume = newPercent / 100.0;

      _currentVolume = newVolume;
      _initialDragVolume = newVolume;
      _showVolumeIndicator();
      _scheduleVolumePersistence(immediate: true);
      _notifyListeners();

      if (_useSystemVolume) {
        _ensurePlayerVolumeMatchesPlatformPolicy();
        _queueSystemVolumeUpdate(newVolume);
      } else {
        applyPlayerVolume();
      }

      if (globals.isDesktop) {
        // 桌面端允许尽快同步系统音量，保持与既有行为一致。
        unawaited(_setSystemVolume(newVolume));
      }

      //debugPrint("Volume increased to: $_currentVolume via keyboard");
    } catch (e) {
      //debugPrint("Failed to increase volume via keyboard: $e");
    }
  }

  void decreaseVolume({double? step}) {
    try {
      final double baseStep = step ?? _volumeStep;
      // 使用整数百分比运算避免浮点精度问题（100%95%90% 而非 100%94.9%89.9%）
      final int currentPercent = (_currentVolume * 100).round();
      final int stepPercent = (baseStep * 100).round();
      final int newPercent = (currentPercent - stepPercent).clamp(0, 100);
      final double newVolume = newPercent / 100.0;

      _currentVolume = newVolume;
      _initialDragVolume = newVolume;
      _showVolumeIndicator();
      _scheduleVolumePersistence(immediate: true);
      _notifyListeners();

      if (_useSystemVolume) {
        _ensurePlayerVolumeMatchesPlatformPolicy();
        _queueSystemVolumeUpdate(newVolume);
      } else {
        applyPlayerVolume();
      }

      if (globals.isDesktop) {
        // 桌面端允许尽快同步系统音量，保持与既有行为一致。
        unawaited(_setSystemVolume(newVolume));
      }

      //debugPrint("Volume decreased to: $_currentVolume via keyboard");
    } catch (e) {
      //debugPrint("Failed to decrease volume via keyboard: $e");
    }
  }

  // Seek Drag Methods
  void startSeekDrag(BuildContext context) {
    if (!globals.isMobilePlatform) return; // Add platform check
    if (!hasVideo) return;
    _isSeekingViaDrag = true;
    _dragSeekStartPosition = _position;
    _accumulatedDragDx = 0.0;
    _dragSeekTargetPosition = _position;
    _showSeekIndicator(); // <<< CALL ADDED
    //debugPrint("Seek drag started. Start position: $_dragSeekStartPosition");
    _notifyListeners();
  }

  void updateSeekDrag(double deltaDx, BuildContext context) {
    if (!globals.isMobilePlatform) return; // Add platform check
    if (!hasVideo || !_isSeekingViaDrag) return;

    _accumulatedDragDx += deltaDx;
    final screenWidth = MediaQuery.of(context).size.width;

    // Sensitivity: 滑动整个屏幕宽度对应总时长的N分之一，例如1/3或者一个固定时长如60秒
    // 修改灵敏度：1像素约等于6秒，这样轻滑动大约10-15像素就是10秒左右
    const double pixelsPerSecond = 6.0; // 增大数值以减少灵敏度(原来是1.0)
    double seekOffsetSeconds = _accumulatedDragDx / pixelsPerSecond;

    Duration newPositionDuration =
        _dragSeekStartPosition + Duration(seconds: seekOffsetSeconds.round());

    // Clamp newPosition between Duration.zero and video duration
    int newPositionMillis = newPositionDuration.inMilliseconds;
    if (_duration > Duration.zero) {
      newPositionMillis = newPositionMillis.clamp(0, _duration.inMilliseconds);
    }
    _dragSeekTargetPosition = Duration(milliseconds: newPositionMillis);

    // TODO: Update seek indicator UI with _dragSeekTargetPosition
    // For now, just print.
    // //debugPrint("Seek drag update. Target: $_dragSeekTargetPosition, DeltaDx: $deltaDx, AccumulatedDx: $_accumulatedDragDx");
    _notifyListeners(); // To update UI displaying _dragSeekTargetPosition
  }

  void endSeekDrag() {
    if (!globals.isMobilePlatform) return; // Add platform check
    if (!hasVideo || !_isSeekingViaDrag) return;

    seekTo(_dragSeekTargetPosition);
    _isSeekingViaDrag = false;
    _accumulatedDragDx = 0.0;
    _hideSeekIndicator(); // <<< CALL ADDED
    //debugPrint("Seek drag ended. Seeking to: $_dragSeekTargetPosition");
    _notifyListeners();
  }

  // Seek Indicator Overlay Methods
  void _showSeekIndicator() {
    if (!globals.isMobilePlatform || _context == null) return;

    _isSeekIndicatorVisible = true;

    if (_seekOverlayEntry == null) {
      _seekOverlayEntry = OverlayEntry(
        builder: (context) {
          return ChangeNotifierProvider<VideoPlayerState>.value(
            value: this,
            child: const SeekIndicator(),
          );
        },
      );
      Overlay.of(_context!).insert(_seekOverlayEntry!);
    }
    _notifyListeners(); // To trigger opacity animation in SeekIndicator

    // Optional: Timer to auto-hide if drag ends abruptly or no more updates
    _seekIndicatorTimer?.cancel();
    // _seekIndicatorTimer = Timer(const Duration(seconds: 2), () {
    //   _hideSeekIndicator();
    // });
  }

  void _hideSeekIndicator() {
    if (!globals.isMobilePlatform) return;
    _seekIndicatorTimer?.cancel();

    if (_isSeekIndicatorVisible) {
      _isSeekIndicatorVisible = false;
      _notifyListeners(); // Trigger fade-out animation

      // Wait for fade-out animation to complete before removing
      Future.delayed(const Duration(milliseconds: 200), () {
        // Match SeekIndicator fade duration
        if (_seekOverlayEntry != null) {
          _seekOverlayEntry!.remove();
          _seekOverlayEntry = null;
        }
      });
    } else {
      // Ensure entry is removed if it somehow exists while not visible
      if (_seekOverlayEntry != null) {
        _seekOverlayEntry!.remove();
        _seekOverlayEntry = null;
      }
    }
  }

  // ── 逐帧跳转 ──

  void stepForward() => _enqueueFrameStep(forward: true);

  void stepBackward() => _enqueueFrameStep(forward: false);

  bool _ownsFrameSteps(_FrameSteps steps) =>
      _ownsPlaybackCommand(steps.player, steps.generation) &&
      steps.intent == _playbackIntentGeneration &&
      steps.seek == _seekRevision &&
      hasVideo &&
      !playbackRequested;

  void _enqueueFrameStep({required bool forward}) {
    if (_isDisposed || !hasVideo) return;
    final pending = _frameSteps;
    if (pending != null && _ownsFrameSteps(pending)) {
      pending.forward.add(forward);
      return;
    }
    if (playbackRequested || _status == PlayerStatus.ready) pause();
    final steps = _FrameSteps(
        player, _playbackGeneration, _playbackIntentGeneration, _seekRevision);
    steps.forward.add(forward);
    _frameSteps = steps;
    unawaited(_runFrameSteps(steps));
  }

  Future<void> _runFrameSteps(_FrameSteps steps) async {
    try {
      final pause = _currentPlaybackCommand;
      if (pause != null) await pause.settled.future;
      while (_ownsFrameSteps(steps) && isPaused && steps.forward.isNotEmpty) {
        final forward = steps.forward.removeFirst();
        try {
          final at = forward
              ? await steps.player.stepForward()
              : await steps.player.stepBackward();
          if (!_ownsFrameSteps(steps) || !isPaused) return;
          if (at == null || at < 0) continue;
          final end = _duration.inMilliseconds;
          _anchorSeek(Duration(milliseconds: end > 0 && at > end ? end : at));
        } catch (error) {
          debugPrint('[VideoPlayerState] 逐帧跳转失败: ${error.runtimeType}');
        }
      }
    } finally {
      if (identical(_frameSteps, steps)) _frameSteps = null;
    }
  }

  // ── 窗口适配视频分辨率 ──

  /// 将桌面窗口大小调整为视频原始分辨率（窗口 >= 视频大小，视频不拉伸）
  Future<void> resizeWindowToVideoSize() async {
    if (!globals.isDesktop || !hasVideo) return;
    try {
      final info = player.mediaInfo;
      final videoStreams = info.video;
      if (videoStreams == null || videoStreams.isEmpty) return;
      final videoWidth = videoStreams.first.codec.width;
      final videoHeight = videoStreams.first.codec.height;
      if (videoWidth <= 0 || videoHeight <= 0) return;

      final windowManager = WindowManager.instance;

      // 如果窗口处于全屏或最大化状态，先退出才能设置大小
      if (await windowManager.isFullScreen()) {
        await windowManager.setFullScreen(false);
      }
      if (await windowManager.isMaximized()) {
        await windowManager.unmaximize();
        await Future.delayed(const Duration(milliseconds: 100));
      }

      // 解除之前的宽高比锁定，以便自由设置窗口大小
      await windowManager.setAspectRatio(0);

      final devicePixelRatio = WidgetsBinding
          .instance.platformDispatcher.views.first.devicePixelRatio;

      // 动态测量窗口偏移量：窗口尺寸(WINDOW RECT) - 内容区(CLIENT AREA)
      // 偏移量包含透明调整边框、标题栏、窗口chrome等，无需硬编码
      final currentWindowSize = await windowManager.getSize();
      final currentViewSize =
          WidgetsBinding.instance.platformDispatcher.views.first.physicalSize;
      final offsetW =
          currentWindowSize.width - currentViewSize.width / devicePixelRatio;
      final offsetH =
          currentWindowSize.height - currentViewSize.height / devicePixelRatio;

      // 测量内容区中非视频UI元素（如AppBar/TabBar）的高度
      // 需要遍历所有祖先Scaffold，因为_context在VideoPlayerWidget内，
      // 最近的是PlayVideoPage的Scaffold(无appBar)，外层才是CustomScaffold的Scaffold(有appBar)
      double inContentUIHeight = 0;
      final context = _context;
      if (context != null && context.mounted) {
        context.visitAncestorElements((element) {
          if (element is StatefulElement && element.state is ScaffoldState) {
            final scaffoldState = element.state as ScaffoldState;
            final appBarHeight = scaffoldState.appBarMaxHeight ?? 0;
            if (appBarHeight > 0) {
              inContentUIHeight += appBarHeight;
            }
          }
          return true; // 继续遍历所有祖先
        });
      }

      // 目标窗口尺寸 = 视频逻辑尺寸 + 窗口边框偏移 + 内容区UI高度
      double logicalWidth = videoWidth / devicePixelRatio + offsetW;
      double logicalHeight =
          videoHeight / devicePixelRatio + offsetH + inContentUIHeight;

      // 最小尺寸保护
      logicalWidth = logicalWidth.clamp(320.0, 7680.0);
      logicalHeight = logicalHeight.clamp(240.0, 4320.0);

      await windowManager.setSize(Size(logicalWidth, logicalHeight));
    } catch (e) {
      debugPrint('调整窗口大小失败: $e');
    }
  }
}
