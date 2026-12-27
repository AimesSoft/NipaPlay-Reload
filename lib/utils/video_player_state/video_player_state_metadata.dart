part of video_player_state;

extension VideoPlayerStateMetadata on VideoPlayerState {
  Future<void> _removeHistoryEntry(String filePath) async {
    try {
      final watchHistoryProvider = _resolveWatchHistoryProvider();
      if (watchHistoryProvider != null) {
        await watchHistoryProvider.removeHistory(filePath);
      } else {
        await WatchHistoryManager.removeHistory(filePath);
      }
    } catch (e) {
      debugPrint('删除历史记录时出错 ($filePath): $e');
    }
  }

  Future<void> _recognizeVideo(
    String videoPath, {
    String? probePath,
  }) async {
    if (videoPath.isEmpty || _isDisposed || _currentVideoPath != videoPath) {
      return;
    }
    final recognition = ++_remoteDanmakuRevision;
    final targetGeneration = _playbackGeneration;
    bool canContinue() =>
        !_isDisposed &&
        _currentVideoPath == videoPath &&
        _remoteDanmakuRevision == recognition &&
        _playbackGeneration == targetGeneration;

    // 每次识别新视频时重置自动弹幕偏移
    _setAutoDanmakuOffset(0.0);

    try {
      if (!canContinue()) return;
      // 对于自定义媒体（animeId为负数），禁用自动匹配弹幕和手动匹配弹幕
      if (_animeId != null && _animeId! < 0) {
        _danmakuList = [];
        _danmakuListVersion++;
        _missingRemoteDanmaku = null;
        _danmakuTracks.clear();
        _danmakuTrackEnabled.clear();
        _setStatus(PlayerStatus.recognizing, message: '自定义媒体，跳过弹幕匹配');
        return;
      }

      final canMatch = await DanmakuMatchingService.instance.canAccess();
      if (!canContinue()) return;
      debugPrint(
        '[弹幕自动匹配] 远程服务访问检查: canAccess=$canMatch, '
        'loggedIn=${DandanplayService.isLoggedIn}',
      );
      if (!canMatch) {
        debugPrint('[弹幕自动匹配] 官方服务缺少有效登录凭据，请求未发出');
        _addStatusMessage('未登录弹弹play，已跳过在线弹幕匹配');
        unawaited(_promptDandanplayLogin());
        return;
      }

      _setStatus(PlayerStatus.recognizing, message: '正在识别视频...');

      // 使用超时处理网络请求
      try {
        final recognitionTimeout = danmakuVideoInfoTimeout(
          videoPath,
          probePath: probePath,
        );
        debugPrint(
          '[弹幕自动匹配] 正在读取文件元数据并查询匹配信息: '
          'timeout=${recognitionTimeout.inSeconds}s',
        );
        final videoInfo = await DanmakuMatchingService.instance
            .getVideoInfo(
              videoPath,
              probePath: probePath,
              includeComments: false,
            )
            .timeout(recognitionTimeout, onTimeout: () {
          //debugPrint('获取视频信息超时');
          throw TimeoutException(
            '视频识别超时 (${recognitionTimeout.inSeconds}s)',
          );
        });
        if (!canContinue()) return;
        debugPrint(
          '[弹幕自动匹配] 查询完成: isMatched=${videoInfo['isMatched']}, '
          'matches=${videoInfo['matches'] is List ? (videoInfo['matches'] as List).length : 'invalid'}',
        );

        if (videoInfo['isMatched'] == true) {
          //debugPrint('视频匹配成功，开始加载弹幕...');
          _setStatus(PlayerStatus.recognizing, message: '视频识别成功，正在加载弹幕...');

          // 更新观看记录的动画和集数信息
          await _updateWatchHistoryWithVideoInfo(videoPath, videoInfo);
          if (!canContinue()) return;

          if (videoInfo['matches'] != null && videoInfo['matches'].isNotEmpty) {
            final match = videoInfo['matches'][0];
            if (match['episodeId'] != null && match['animeId'] != null) {
              final shiftValue = match['shift'];
              double autoOffset = 0.0;
              if (shiftValue is num) {
                autoOffset = shiftValue.toDouble();
              } else if (shiftValue is String) {
                autoOffset = double.tryParse(shiftValue) ?? 0.0;
              }
              if (!canContinue()) return;
              await loadDanmaku(
                match['episodeId'].toString(),
                match['animeId'].toString(),
                autoOffset: autoOffset,
              );
            }
          } else {
            final handled = await _tryManualMatchDanmaku(
              videoPath,
              initialFileName: videoInfo['fileName']?.toString(),
            );
            if (!canContinue()) return;
            if (handled) {
              return;
            }

            _setStatus(PlayerStatus.recognizing, message: '未匹配到视频信息，跳过弹幕');
          }
        } else {
          debugPrint('[弹幕自动匹配] 哈希和文件名兜底均未找到匹配，跳过网络弹幕');
        }
      } on DandanplayLoginRequired {
        if (!canContinue()) return;
        debugPrint('[弹幕自动匹配] 请求前鉴权失败，请求未发出');
        _addStatusMessage('未登录弹弹play，已跳过在线弹幕匹配');
        unawaited(_promptDandanplayLogin());
      } catch (e) {
        if (!canContinue()) return;
        debugPrint('[弹幕自动匹配] 视频识别或网络请求失败 (${e.runtimeType})');
        _setStatus(PlayerStatus.recognizing, message: '无法连接服务器，跳过加载弹幕');
      }
    } catch (e) {
      if (!canContinue()) return;
      //debugPrint('识别视频或加载弹幕时发生严重错误: $e\n$s');
      rethrow;
    }
  }

  /// Do not block video initialization or stack matching/download prompts.
  Future<void> _promptDandanplayLogin() async {
    final generation = _playbackGeneration;
    final videoPath = _currentVideoPath;
    bool canShow() =>
        !_isDisposed &&
        videoPath != null &&
        _currentVideoPath == videoPath &&
        _playbackGeneration == generation &&
        _dandanplayLoginPromptGeneration != generation;
    if (!canShow()) return;

    // Playback may be changing the widget tree when matching is skipped.
    await WidgetsBinding.instance.endOfFrame;
    if (!canShow()) return;
    if (await DanmakuMatchingService.instance.canAccess()) return;
    if (!canShow()) return;
    final context = _context?.mounted == true
        ? _context
        : globals.navigatorKey.currentState?.overlay?.context;
    if (context == null || !context.mounted) return;
    _dandanplayLoginPromptGeneration = generation;
    try {
      await DandanplayLoginNotice.showIfNeeded(context);
    } catch (e) {
      // A presentation failure must never prevent video playback.
      debugPrint('[弹幕访问] 无法显示登录提示: $e');
    }
  }

  String? _manualMatchKeyword(String path, String? fileName) {
    final name = fileName?.trim() ?? '';
    if (name.isNotEmpty) return p.basenameWithoutExtension(name);
    if (path.startsWith('jellyfin://') || path.startsWith('emby://')) {
      final title = _animeTitle?.trim() ?? '';
      return title.isEmpty ? null : title;
    }
    return p.basenameWithoutExtension(path);
  }

  /// Keep the selection tied to the playback that opened the dialog, even
  /// when a menu is dismissed or the same path is reopened while it is up.
  Future<bool> matchDanmakuManually(
    Future<Map<String, dynamic>?> Function(String? keyword) select, {
    String? initialFileName,
    void Function(String message)? feedback,
  }) async {
    final path = _currentVideoPath;
    if (_isDisposed || path == null || path.isEmpty) return false;
    final generation = _playbackGeneration;
    final dialog = ++_manualDanmakuDialog;
    bool current() =>
        !_isDisposed &&
        _currentVideoPath == path &&
        _playbackGeneration == generation;

    final result = await select(_manualMatchKeyword(path, initialFileName));
    if (result == null || !current() || dialog != _manualDanmakuDialog) {
      return false;
    }
    final episode = int.tryParse(result['episodeId']?.toString() ?? '');
    final anime = int.tryParse(result['animeId']?.toString() ?? '');
    if (episode == null || episode <= 0 || anime == null || anime <= 0) {
      feedback?.call('未选择有效的弹幕记录');
      return false;
    }

    // Supersede any automatic recognition or previous selection before the
    // first history await. Commit the IDs and both titles as a single update.
    final revision = ++_remoteDanmakuRevision;
    final title = result['animeTitle']?.toString().trim() ?? '';
    final episodeTitle = result['episodeTitle']?.toString().trim() ?? '';
    if (title.isNotEmpty) _animeTitle = title;
    if (episodeTitle.isNotEmpty) _episodeTitle = episodeTitle;
    _selectDanmakuEpisode(episode, anime);
    if (!current() || revision != _remoteDanmakuRevision) return false;
    await _updateWatchHistoryWithVideoInfo(path, {
      'animeTitle': _animeTitle,
      'episodeTitle': _episodeTitle,
      'matches': [
        {'animeId': anime, 'episodeId': episode},
      ],
    });
    if (!current() || revision != _remoteDanmakuRevision) return false;
    feedback?.call('已开始加载弹幕');
    if (!current() || revision != _remoteDanmakuRevision) return false;
    final loading = loadDanmaku(episode.toString(), anime.toString());
    final request = _remoteDanmakuRevision;
    await loading;
    if (!current() || _episodeId != episode || _animeId != anime) return false;
    if (request == _remoteDanmakuRevision &&
        _danmakuTracks['dandanplay']?['platformVideoId'] != episode.toString()) {
      feedback?.call('已更新匹配，弹幕加载失败，请重试');
    }
    // This return value tells the automatic matcher the choice was handled.
    return true;
  }

  Future<bool> _tryManualMatchDanmaku(
    String videoPath, {
    String? initialFileName,
  }) async {
    final context = _context;
    if (context == null || !context.mounted || _currentVideoPath != videoPath) {
      return false;
    }
    try {
      return await matchDanmakuManually(
        (keyword) => ManualDanmakuMatcher.instance.showManualMatchDialog(
          context,
          initialVideoTitle: keyword,
        ),
        initialFileName: initialFileName,
      );
    } catch (error) {
      debugPrint('自动弹出手动匹配弹幕对话框失败: ${error.runtimeType}');
      return false;
    }
  }

  // 根据视频识别信息更新观看记录
  Future<void> _updateWatchHistoryWithVideoInfo(
      String path, Map<String, dynamic> videoInfo) async {
    if (_isDisposed || _currentVideoPath != path) return;
    final recognition = _remoteDanmakuRevision;
    final targetGeneration = _playbackGeneration;
    bool canContinue() =>
        !_isDisposed &&
        _currentVideoPath == path &&
        _remoteDanmakuRevision == recognition &&
        _playbackGeneration == targetGeneration;

    try {
      // Reads are supersedable, but an already submitted write cannot be
      // withdrawn. Read its committed result before saving a newer choice.
      final previous = _matchHistoryWrites[path];
      if (previous != null) {
        await previous;
        if (!canContinue()) return;
      }
      // 获取现有记录
      WatchHistoryItem? existingHistory;

      final watchHistoryProvider = _resolveWatchHistoryProvider();
      if (watchHistoryProvider != null) {
        existingHistory = await watchHistoryProvider.getHistoryItem(path);
      } else {
        existingHistory =
            await WatchHistoryDatabase.instance.getHistoryByFilePath(path);
      }
      if (!canContinue()) return;

      if (existingHistory == null) {
        debugPrint('[VideoPlayerState] 未找到现有观看记录，将创建基础记录后写入识别结果');
        existingHistory = WatchHistoryItem(
          filePath: path,
          animeName: p.basenameWithoutExtension(path),
          episodeTitle: null,
          watchProgress: 0,
          lastPosition: 0,
          duration: _duration.inMilliseconds,
          lastWatchTime: DateTime.now(),
          isFromScan: false,
        );
      }

      // 获取识别到的动画信息
      String? apiAnimeName; // 从 videoInfo 或其 matches 中获取
      String? episodeTitle;
      int? animeId, episodeId;

      // 从videoInfo直接读取animeTitle和episodeTitle
      apiAnimeName = videoInfo['animeTitle'] as String?;
      episodeTitle = videoInfo['episodeTitle'] as String?;

      // 从匹配信息中获取animeId和episodeId
      if (videoInfo['matches'] != null &&
          videoInfo['matches'] is List &&
          videoInfo['matches'].isNotEmpty) {
        final match = videoInfo['matches'][0];
        // 如果直接字段为空，且匹配中有值，则使用匹配中的值
        if ((apiAnimeName == null || apiAnimeName.isEmpty) &&
            match['animeTitle'] != null) {
          apiAnimeName = match['animeTitle'] as String?;
        }

        episodeId = match['episodeId'] as int?;
        animeId = match['animeId'] as int?;
      }

      // 解析最终的 animeName，确保非空
      String resolvedAnimeName;
      if (apiAnimeName != null && apiAnimeName.isNotEmpty) {
        resolvedAnimeName = apiAnimeName;
      } else {
        // 如果 API 未提供有效名称，则使用现有记录中的名称
        resolvedAnimeName = existingHistory.animeName;
      }

      // 如果仍然没有动画名称，从文件名提取
      if (resolvedAnimeName.isEmpty) {
        final fileName = path.split('/').last;
        String extractedName = fileName.replaceAll(
            RegExp(r'\.(mp4|mkv|avi|mov|flv|wmv)$', caseSensitive: false), '');
        extractedName = extractedName.replaceAll(RegExp(r'[_\.-]'), ' ').trim();

        resolvedAnimeName = extractedName.trim().isNotEmpty
            ? extractedName
            : "未知动画"; // 确保不会是空字符串
      }

      debugPrint(
          '识别到动画：$resolvedAnimeName，集数：${episodeTitle ?? '未知集数'}，animeId: $animeId, episodeId: $episodeId');

      // 更新当前动画标题和集数标题
      if (!canContinue()) return;
      _animeTitle = resolvedAnimeName;
      _episodeTitle = episodeTitle;

      // 如果仍在加载/识别状态，并且成功识别出动画标题，则更新状态消息
      debugPrint('更新观看记录: $_animeTitle');
      String message = '正在加载: $_animeTitle';
      if (_episodeTitle != null && _episodeTitle!.isNotEmpty) {
        message += ' - $_episodeTitle';
      }
      // A title change must not replay status side effects such as waking
      // the screen or restarting playback timers.
      _addStatusMessage(message);

      final updatedHistory = existingHistory.copyWith(
        animeName: resolvedAnimeName,
        episodeTitle: episodeTitle?.isNotEmpty == true ? episodeTitle : null,
        episodeId: episodeId,
        animeId: animeId,
      );

      debugPrint(
          '准备保存更新后的观看记录，动画名: ${updatedHistory.animeName}, 集数: ${updatedHistory.episodeTitle}');

      // 保存更新后的记录
      if (!canContinue()) return;
      final done = Completer<void>();
      _matchHistoryWrites[path] = done.future;
      try {
        if (watchHistoryProvider != null) {
          await watchHistoryProvider.addOrUpdateHistory(updatedHistory);
        } else {
          await WatchHistoryDatabase.instance
              .insertOrUpdateWatchHistory(updatedHistory);
        }
      } finally {
        _matchHistoryWrites.remove(path);
        done.complete();
      }
    } catch (e) {
      debugPrint('更新观看记录时出错: $e');
      // 错误不应阻止视频播放
    }
  }

  // 计算文件前16MB数据的MD5哈希值
  Future<String> _calculateFileHash(String filePath) async {
    if (kIsWeb) {
      // 在Web平台上，我们没有直接的文件访问权限，所以返回一个基于路径的哈希值
      return md5.convert(utf8.encode(filePath)).toString();
    }
    if (filePath.startsWith('http://') ||
        filePath.startsWith('https://') ||
        MediaSourceUtils.isContentUri(filePath) ||
        filePath.startsWith('jellyfin://') ||
        filePath.startsWith('emby://')) {
      return md5.convert(utf8.encode(filePath)).toString();
    }
    try {
      return await computeFileHeadMd5(filePath);
    } catch (e) {
      //debugPrint('计算文件哈希值失败: $e');
      // 返回一个基于文件名的备用哈希值
      return md5.convert(utf8.encode(filePath)).toString();
    }
  }

  // 添加缩略图更新监听器
  void addThumbnailUpdateListener(VoidCallback listener) {
    if (!_thumbnailUpdateListeners.contains(listener)) {
      _thumbnailUpdateListeners.add(listener);
    }
  }

  // 移除缩略图更新监听器
  void removeThumbnailUpdateListener(VoidCallback listener) {
    _thumbnailUpdateListeners.remove(listener);
  }

  // 通知所有缩略图更新监听器
  void _notifyThumbnailUpdateListeners() {
    for (final listener in _thumbnailUpdateListeners) {
      try {
        listener();
      } catch (e) {
        //debugPrint('缩略图更新监听器执行错误: $e');
      }
    }
  }

  // 立即更新观看记录中的缩略图
  Future<void> _updateWatchHistoryWithNewThumbnail(String thumbnailPath) async {
    final path = _currentVideoPath;
    if (path == null) return;
    final generation = _playbackGeneration;
    bool current() => !_isDisposed &&
        generation == _playbackGeneration &&
        _currentVideoPath == path;

    try {
      // 获取当前播放记录
      WatchHistoryItem? existingHistory;

      final watchHistoryProvider = _resolveWatchHistoryProvider();
      if (watchHistoryProvider != null) {
        existingHistory =
            await watchHistoryProvider.getHistoryItem(path);
      } else {
        existingHistory = await WatchHistoryDatabase.instance
            .getHistoryByFilePath(path);
      }

      if (!current()) return;
      if (existingHistory != null) {
        final updatedHistory = existingHistory.copyWith(
          episodeId: _episodeId,
          animeId: _animeId,
          watchProgress: _progress, // 更新当前进度
          lastPosition: _position.inMilliseconds, // 更新当前位置
          duration: _duration.inMilliseconds,
          lastWatchTime: DateTime.now(),
          thumbnailPath: thumbnailPath,
        );

        // 保存更新后的记录
        if (watchHistoryProvider != null) {
          await watchHistoryProvider.addOrUpdateHistory(updatedHistory);
        } else {
          await WatchHistoryDatabase.instance
              .insertOrUpdateWatchHistory(updatedHistory);
        }

        debugPrint('观看记录缩略图已更新: $thumbnailPath');

        if (!current()) return;
        // 通知缩略图已更新，需要刷新UI
        _notifyThumbnailUpdateListeners();

        // 尝试刷新已显示的缩略图
        _triggerImageCacheRefresh(thumbnailPath);

        if (SharedRemoteHistoryHelper.isSharedRemoteStreamPath(path)) {
          unawaited(
            SharedRemotePlaybackSyncService.instance.syncThumbnail(
              videoUrl: path,
              thumbnailPath: thumbnailPath,
              clientUpdatedAt: DateTime.now(),
            ),
          );
        }
      }
    } catch (e) {
      // 添加 stackTrace
      //debugPrint('更新观看记录缩略图时出错: $e\n$s'); // 打印堆栈信息
    }
  }
}
