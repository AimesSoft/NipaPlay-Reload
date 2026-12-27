import 'package:flutter/material.dart';
import 'package:nipaplay/services/subtitle_service.dart';
import 'package:nipaplay/utils/video_player_state.dart';
import 'package:nipaplay/utils/player_event_log.dart';
import 'package:provider/provider.dart';
import 'base_settings_menu.dart';
import 'player_menu_theme.dart';
import 'package:path/path.dart' as p;
import 'package:nipaplay/themes/nipaplay/widgets/blur_snackbar.dart';
import 'package:nipaplay/themes/nipaplay/widgets/blur_dialog.dart';
import 'package:nipaplay/themes/nipaplay/widgets/hover_scale_text_button.dart';
import 'blur_button.dart';
import 'package:nipaplay/services/remote_subtitle_service.dart';
import 'package:nipaplay/utils/subtitle_language_utils.dart';
import 'package:flutter/foundation.dart';
import 'package:nipaplay/models/emby_media_selection.dart';
import 'package:nipaplay/services/emby_player_menu_selection.dart';

class SubtitleTracksMenu extends StatefulWidget {
  final VoidCallback onClose;
  final ValueChanged<bool>? onHoverChanged;

  const SubtitleTracksMenu({
    super.key,
    required this.onClose,
    this.onHoverChanged,
  });

  @override
  State<SubtitleTracksMenu> createState() => _SubtitleTracksMenuState();
}

class _SubtitleTracksMenuState extends State<SubtitleTracksMenu> {
  // 存储外部字幕信息的列表
  List<Map<String, dynamic>> _externalSubtitles = [];
  bool _isLoading = false;
  bool _isPickingRemote = false;
  late final VideoPlayerState _videoPlayerState;
  int _menuRead = 0;

  @override
  void initState() {
    super.initState();
    _videoPlayerState = context.read<VideoPlayerState>();
    _videoPlayerState.subtitleManager.externalTracksChanged
        .addListener(_loadExternalSubtitles);
    _loadExternalSubtitles();
  }

  @override
  void dispose() {
    _videoPlayerState.subtitleManager.externalTracksChanged
        .removeListener(_loadExternalSubtitles);
    super.dispose();
  }

  Future<void> _loadExternalSubtitles() async {
    if (kIsWeb || !mounted) return;
    final revision = ++_menuRead;
    final videoState = _videoPlayerState;
    final video = videoState.currentVideoPath;
    if (video == null) {
      setState(() => _externalSubtitles = []);
      return;
    }
    try {
      final stored = await SubtitleService().loadExternalSubtitles(video);
      if (!mounted || revision != _menuRead || videoState.currentVideoPath != video) {
        return;
      }
      final entries = [for (final item in stored) Map<String, dynamic>.of(item)];
      // A newly activated track can be visible before its preferences have
      // finished saving. Never write an incomplete menu back over the store.
      final current = videoState.getActiveExternalSubtitlePath();
      final active = {
        ...videoState.activeExternalSubtitlePaths,
        if (current != null && current.isNotEmpty) current,
      };
      for (final path in active) {
        if (entries.any((s) => s['path'] == path)) continue;
        entries.add({
          'path': path,
          'name': videoState.subtitleManager.displayNameForPath(path),
          'type': p.extension(path).replaceAll('.', ''),
          'addTime': DateTime.now().millisecondsSinceEpoch,
          'isActive': true,
        });
      }
      setState(() => _externalSubtitles = entries);
    } catch (e) {
      debugPrint('加载外部字幕失败: $e');
    }
  }

  Future<void> _loadExternalSubtitle(BuildContext context) async {
    if (_isLoading || _isPickingRemote || kIsWeb) return;
    final videoState = _videoPlayerState;
    final video = videoState.currentVideoPath;
    if (video == null || video.isEmpty) {
      BlurSnackBar.show(context, '没有正在播放的视频文件');
      return;
    }
    final generation = videoState.playbackGeneration;
    setState(() => _isLoading = true);
    try {
      final entry = await SubtitleService().pickAndLoadSubtitleFile();
      if (entry == null || generation != videoState.playbackGeneration) return;
      final loaded = await videoState.mountPickedSubtitle(video, entry);
      if (loaded && mounted && context.mounted) {
        BlurSnackBar.show(context, '已加载字幕文件: ${entry['name']}');
      }
    } catch (e) {
      if (mounted && context.mounted) {
        BlurSnackBar.show(context, '加载字幕文件失败: $e');
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Future<void> _loadRemoteSubtitle(BuildContext context) async {
    if (_isLoading || _isPickingRemote) return;
    if (kIsWeb) {
      BlurSnackBar.show(context, 'Web平台不支持加载远程字幕');
      return;
    }

    final videoState = Provider.of<VideoPlayerState>(context, listen: false);
    final videoPath = videoState.currentVideoPath;
    if (videoPath == null || videoPath.isEmpty) {
      BlurSnackBar.show(context, '没有正在播放的视频文件');
      return;
    }

    final generation = videoState.playbackGeneration;
    bool isCurrent() => !videoState.isDisposed &&
        generation == videoState.playbackGeneration &&
        videoState.currentVideoPath == videoPath;
    _isPickingRemote = true;
    try {
      if (mounted) setState(() => _isLoading = true);

      final candidates = await RemoteSubtitleService.instance
          .listCandidatesForVideo(videoPath);
      if (mounted) setState(() => _isLoading = false);

      if (!isCurrent()) return;
      if (candidates.isEmpty) {
        if (context.mounted) {
          BlurSnackBar.show(context, '当前远程目录未找到字幕文件');
        }
        return;
      }

      if (!context.mounted) return;
      // 多选远程字幕（支持一次挂载多个 SRT）
      final checked = <RemoteSubtitleCandidate>{};
      final selected = await BlurDialog.show<List<RemoteSubtitleCandidate>>(
        context: context,
        title: '选择远程字幕（可多选）',
        contentWidget: StatefulBuilder(
          builder: (dialogContext, setDialogState) {
            return ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.of(dialogContext).size.height * 0.6,
                maxWidth: 520,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: ListView.separated(
                      shrinkWrap: true,
                      itemCount: candidates.length,
                      separatorBuilder: (_, __) => const Divider(height: 1),
                      itemBuilder: (context, index) {
                        final candidate = candidates[index];
                        return CheckboxListTile(
                          value: checked.contains(candidate),
                          title: Text(candidate.name),
                          subtitle: Text(candidate.sourceLabel),
                          controlAffinity: ListTileControlAffinity.leading,
                          onChanged: (bool? value) {
                            setDialogState(() {
                              if (value == true) {
                                checked.add(candidate);
                              } else {
                                checked.remove(candidate);
                              }
                            });
                          },
                        );
                      },
                    ),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      HoverScaleTextButton(
                        child: const Text('取消'),
                        onPressed: () => Navigator.of(dialogContext).pop(null),
                      ),
                      const SizedBox(width: 8),
                      HoverScaleTextButton(
                        child: const Text('挂载选中'),
                        onPressed: () {
                          final list = checked.toList();
                          Navigator.of(dialogContext)
                              .pop(list.isEmpty ? null : list);
                        },
                      ),
                    ],
                  ),
                ],
              ),
            );
          },
        ),
      );

      if (selected == null || selected.isEmpty) {
        debugPrint('[SubtitleMenu] selected empty');
        logPlayerEvent(
          'Subtitle',
          '远程字幕挂载取消：未选择任何字幕（selected=${selected?.length ?? 'null'}）',
          level: 'WARN',
        );
        return;
      }

      logPlayerEvent(
        'Subtitle',
        '远程字幕挂载开始: 已选 ${selected.length} 个 '
            '(${selected.map((c) => c.name).join(', ')})',
      );

      // 注意：iPad 大屏模式下选择弹窗是全屏页面路由，弹窗关闭时菜单面板
      // 可能已被卸载。挂载流程必须继续执行到底（只操作 videoState 与持久化），
      // 所有 UI 操作（setState/SnackBar）按 mounted 逐点保护。
      if (mounted) setState(() => _isLoading = true);
      var loadedCount = 0;
      final seen = <String>{};
      for (final candidate in selected) {
        if (!isCurrent()) return;
        final cachedPath = await RemoteSubtitleService.instance
            .ensureSubtitleCached(candidate, allCandidates: candidates);
        if (!isCurrent()) return;
        if (!seen.add(cachedPath)) continue;
        final loaded = await videoState.mountPickedSubtitle(
          videoPath,
          candidate.menuEntry(cachedPath),
          stack: true,
        );
        if (loaded) loadedCount++;
      }
      if (!isCurrent()) return;
      logPlayerEvent(
        'Subtitle',
        '远程字幕挂载完成: $loadedCount 个，已应用叠层/内核轨',
      );
      if (mounted && context.mounted) {
        BlurSnackBar.show(context, '已加载 $loadedCount 个字幕');
      }
    } catch (e) {
      if (mounted) setState(() => _isLoading = false);
      logPlayerEvent('Subtitle', '远程字幕挂载失败: $e', level: 'ERROR');
      if (context.mounted) {
        BlurSnackBar.show(context, '加载远程字幕失败: $e');
      }
    } finally {
      _isPickingRemote = false;
      if (mounted) setState(() => _isLoading = false);
    }
  }

  // 切换到内嵌字幕
  Future<bool> _switchToEmbeddedSubtitle(
    BuildContext context,
    int trackIndex, {
    bool persistEmbyPreference = true,
    bool clearExternal = false,
  }) async {
    try {
      if (!mounted) return false; // Add mounted check
      final videoState = Provider.of<VideoPlayerState>(context, listen: false);
      final path = videoState.currentVideoPath ?? '';
      final isEmby = path.startsWith('emby://');
      final source = isEmby ? videoState.embyMediaSourceDescriptor() : null;
      final tracks = videoState.player.mediaInfo.subtitle;
      if (trackIndex >= 0 && (tracks == null || trackIndex >= tracks.length)) {
        return false;
      }
      final preference = trackIndex < 0
          ? const EmbyTrackPreference.disabled()
          : preferenceForEmbyNativeSubtitle(tracks![trackIndex]);

      var didApply = false;
      await runMediaServerMenuSelection(
        MediaServerMenuSurface.nipaplaySubtitle,
        isEmby,
        () async {
          if (clearExternal) {
            await videoState.disableAllSubtitles();
          } else {
            await videoState.selectEmbeddedSubtitleTrack(trackIndex);
          }
          if (mounted) setState(() {});
          didApply = true;

          // 通知字幕轨道变化 (This might be redundant if player events drive everything)
        },
        () async {
          if (!persistEmbyPreference || source == null) return false;
          return videoState.persistCurrentEmbyManualPatch(
            EmbyManualSelectionPatch(subtitle: preference),
            currentSource: source,
          );
        },
      );
      return didApply;

      // videoState.onSubtitleTrackChanged(); // Commenting out for now
    } catch (e) {
      // print('切换到内嵌字幕失败: $e');
      debugPrint(
          '_SubtitleTracksMenu: Error switching to embedded subtitle: $e');
      return false;
    }
  }

  // 删除外部字幕
  Future<void> _removeExternalSubtitle(BuildContext context, int index) async {
    if (index < 0 || index >= _externalSubtitles.length) return;

    final subtitle = _externalSubtitles[index];
    await _videoPlayerState.removeSubtitleMenuEntry(subtitle['path'] as String);
    if (!mounted) return;
    await _loadExternalSubtitles();
    if (mounted && context.mounted) {
      BlurSnackBar.show(context, '已移除字幕: ${subtitle['name']}');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<VideoPlayerState>(
      builder: (context, videoState, child) {
        final menuColors = PlayerMenuTheme.colorsOf(context);
        // Access SubtitleManager through VideoPlayerState
        final subtitleManager = videoState.subtitleManager;

        // `videoState.player.mediaInfo.subtitle` contains the raw PlayerSubtitleStreamInfo list from the adapter.
        // We iterate this list to get the number of tracks and their original indices.
        final embeddedSubtitleTracksFromPlayer =
            videoState.player.mediaInfo.subtitle;
        final hasEmbeddedSubtitles = embeddedSubtitleTracksFromPlayer != null &&
            embeddedSubtitleTracksFromPlayer.isNotEmpty;
        // For debugging: Print all known tracks in SubtitleManager
        // subtitleManager.subtitleTrackInfo.forEach((key, value) {
        //   debugPrint('_SubtitleTracksMenu: SubtitleManager track cache for key "$key": title="${value['title']}", lang="${value['language']}"');
        // });

        return BaseSettingsMenu(
          title: '字幕轨道',
          onClose: widget.onClose,
          onHoverChanged: widget.onHoverChanged,
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // 添加加载本地字幕文件的按钮
              if (!kIsWeb) ...[
                _isLoading
                    ? Center(
                        child: SizedBox(
                          width: 24,
                          height: 24,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            valueColor: AlwaysStoppedAnimation<Color>(
                                menuColors.accent),
                          ),
                        ),
                      )
                    : Column(
                        children: [
                          BlurButton(
                            icon: Icons.add_circle_outline,
                            text: "加载本地字幕文件",
                            onTap: () => _loadExternalSubtitle(context),
                            padding: const EdgeInsets.symmetric(
                                vertical: 12, horizontal: 16),
                            margin: const EdgeInsets.symmetric(horizontal: 0),
                            expandHorizontally: true,
                            borderRadius: BorderRadius.zero,
                          ),
                          if (videoState.currentVideoPath != null &&
                              RemoteSubtitleService.instance
                                  .isPotentialRemoteVideoPath(
                                      videoState.currentVideoPath!)) ...[
                            const SizedBox(height: 8),
                            BlurButton(
                              icon: Icons.cloud_download_outlined,
                              text: "从远程媒体库加载字幕",
                              onTap: () => _loadRemoteSubtitle(context),
                              padding: const EdgeInsets.symmetric(
                                  vertical: 12, horizontal: 16),
                              margin: const EdgeInsets.symmetric(horizontal: 0),
                              expandHorizontally: true,
                              borderRadius: BorderRadius.zero,
                            ),
                            const SizedBox(height: 8),
                            BlurButton(
                              icon: Icons.cleaning_services_outlined,
                              text: "清除字幕缓存",
                              onTap: () async {
                                await RemoteSubtitleService.instance
                                    .clearSubtitleCache();
                                // 清完重新走自动检测：当前视频字幕立即重新
                                // 下载并挂载（不需要重开视频）。
                                final vp = videoState.currentVideoPath;
                                if (vp != null && vp.isNotEmpty) {
                                  await videoState.redetectAndLoadSubtitle(vp);
                                }
                                if (context.mounted) {
                                  BlurSnackBar.show(context, '已清除字幕缓存并重新加载');
                                }
                              },
                              padding: const EdgeInsets.symmetric(
                                  vertical: 12, horizontal: 16),
                              margin: const EdgeInsets.symmetric(horizontal: 0),
                              expandHorizontally: true,
                              borderRadius: BorderRadius.zero,
                            ),
                          ],
                        ],
                      ),
                const SizedBox(height: 16),
              ],

              if (videoState.hasActiveSubtitles)
                BlurButton(
                  icon: Icons.subtitles_off_outlined,
                  text: '关闭所有字幕',
                  onTap: () => _switchToEmbeddedSubtitle(context, -1,
                      clearExternal: true),
                  expandHorizontally: true,
                  borderRadius: BorderRadius.zero,
                ),

              // 外部字幕列表
              if (_externalSubtitles.isNotEmpty) ...[
                Align(
                  alignment: Alignment.centerLeft,
                  child: Padding(
                    padding: const EdgeInsets.only(left: 16, bottom: 8),
                    child: Text(
                      '外部字幕',
                      locale: Locale("zh-Hans", "zh"),
                      style: TextStyle(
                        color: menuColors.foreground,
                        fontSize: 14,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ),
                ..._externalSubtitles.asMap().entries.map((entry) {
                  final index = entry.key;
                  final subtitle = entry.value;
                  final isActive = videoState.activeExternalSubtitlePaths
                      .contains(subtitle['path']);
                  final fileName = subtitle['name'] as String;
                  final fileType = subtitle['type'] as String;

                  return Material(
                    color: Colors.transparent,
                    child: InkWell(
                      onTap: () async {
                        if (isActive) {
                          // 已激活点击 = 移出叠加（保留在列表，随时可再点激活）
                          final filePath = subtitle['path'] as String;
                          await videoState.removeExternalSubtitle(filePath);
                          if (!mounted) return;
                          setState(() {
                            subtitle['isActive'] = false;
                          });
                          if (context.mounted) {
                            BlurSnackBar.show(context, '已取消该字幕');
                          }
                        } else {
                          final filePath = subtitle['path'] as String;
                          // 多选开关：加入叠加，不影响已激活的其他字幕
                          await videoState.addExternalSubtitleToStack(filePath,
                              displayName: fileName);
                          if (!mounted) return;
                          setState(() {
                            subtitle['isActive'] = true;
                          });
                          if (context.mounted) {
                            BlurSnackBar.show(
                              context,
                              '已叠加字幕: $fileName',
                            );
                          }
                        }
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 12,
                        ),
                        decoration: BoxDecoration(
                          color: isActive
                              ? menuColors.selectedBackground
                              : Colors.transparent,
                          border: Border(
                            bottom: BorderSide(
                              color: menuColors.divider,
                              width: 0.5,
                            ),
                          ),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              isActive
                                  ? Icons.check_circle
                                  : Icons.radio_button_unchecked,
                              color: isActive
                                  ? menuColors.selectedForeground
                                  : menuColors.foreground,
                              size: 20,
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    fileName,
                                    style: TextStyle(
                                      color: isActive
                                          ? menuColors.selectedForeground
                                          : menuColors.foreground,
                                      fontSize: 14,
                                      fontWeight: isActive
                                          ? FontWeight.w600
                                          : FontWeight.normal,
                                    ),
                                  ),
                                  Text(
                                    '类型: ${fileType.toUpperCase()}',
                                    locale: Locale("zh-Hans", "zh"),
                                    style: TextStyle(
                                      color: menuColors.secondaryForeground,
                                      fontSize: 12,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            IconButton(
                              icon: Icon(
                                Icons.delete_outline,
                                color: menuColors.secondaryForeground,
                                size: 18,
                              ),
                              onPressed: () =>
                                  _removeExternalSubtitle(context, index),
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(),
                              //tooltip: '移除',
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                }),
                const SizedBox(height: 16),
              ],

              // 内嵌字幕列表
              if (hasEmbeddedSubtitles) ...[
                Align(
                  alignment: Alignment.centerLeft,
                  child: Padding(
                    padding: const EdgeInsets.only(left: 16, bottom: 8),
                    child: Text(
                      '内嵌字幕',
                      locale: Locale("zh-Hans", "zh"),
                      style: TextStyle(
                        color: menuColors.foreground,
                        fontSize: 14,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ),
                // Use embeddedSubtitleTracksFromPlayer for iteration count and original index
                ...embeddedSubtitleTracksFromPlayer
                    .asMap()
                    .entries
                    .map((entry) {
                  final index = entry
                      .key; // This is the original index from player.mediaInfo.subtitle
                  final track = entry.value;

                  final isActive = !videoState.hasActiveNativeExternalSubtitle &&
                      videoState.player.activeSubtitleTracks.contains(index);

                  // --- Get Title and Language from SubtitleManager ---
                  // The key in subtitleManager.subtitleTrackInfo should match how SubtitleManager stores it.
                  // SubtitleManager.updateEmbeddedSubtitleTrack uses 'embedded_subtitle_$trackIndex'
                  final String managerTrackKey = 'embedded_subtitle_$index';
                  final Map<String, dynamic>? trackDataFromManager =
                      subtitleManager.subtitleTrackInfo[managerTrackKey];

                  String title = track.title?.trim().isNotEmpty == true
                      ? track.title!.trim()
                      : '轨道 ${index + 1}';
                  String language = getSubtitleLanguageName(
                    track.language ?? title,
                  );

                  if (trackDataFromManager != null) {
                    title = trackDataFromManager['title'] as String? ?? title;
                    language =
                        trackDataFromManager['language'] as String? ?? language;
                    // debugPrint('_SubtitleTracksMenu: For embedded track index $index (key: $managerTrackKey): Using title="$title", language="$language" FROM SubtitleManager.');
                  } else {
                    // This case means SubtitleManager doesn't have info for this track index yet, or an issue with keys.
                    // This can happen if SubtitleManager hasn't processed updates from the adapter yet.
                    // The UI should reactively update when SubtitleManager notifies its listeners.
                    // debugPrint('_SubtitleTracksMenu: For embedded track index $index (key: $managerTrackKey): No data in SubtitleManager. Using fallbacks: title="$title", language="$language".');
                  }
                  // --- End Get Title and Language ---

                  return Material(
                    color: Colors.transparent,
                    child: InkWell(
                      onTap: () async {
                        if (isActive) {
                          final switched =
                              await _switchToEmbeddedSubtitle(context, -1);
                          if (switched && context.mounted) {
                            BlurSnackBar.show(context, '已关闭内嵌字幕');
                          }
                        } else {
                          final switched =
                              await _switchToEmbeddedSubtitle(context, index);
                          if (switched && context.mounted) {
                            BlurSnackBar.show(
                              context,
                              '已切换到字幕: $title',
                            );
                          }
                        }
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 12,
                        ),
                        decoration: BoxDecoration(
                          color: isActive
                              ? menuColors.selectedBackground
                              : Colors.transparent,
                          border: Border(
                            bottom: BorderSide(
                              color: menuColors.divider,
                              width: 0.5,
                            ),
                          ),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              isActive
                                  ? Icons.check_circle
                                  : Icons.radio_button_unchecked,
                              color: isActive
                                  ? menuColors.selectedForeground
                                  : menuColors.foreground,
                              size: 20,
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    title, // Display title from SubtitleManager (or fallback)
                                    style: TextStyle(
                                      color: isActive
                                          ? menuColors.selectedForeground
                                          : menuColors.foreground,
                                      fontSize: 14,
                                      fontWeight: isActive
                                          ? FontWeight.w600
                                          : FontWeight.normal,
                                    ),
                                  ),
                                  Text(
                                    '语言: $language', // Display language from SubtitleManager (or fallback)
                                    locale: Locale("zh-Hans", "zh"),
                                    style: TextStyle(
                                      color: menuColors.secondaryForeground,
                                      fontSize: 12,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                }),
              ],

              // 没有字幕的情况
              if (!hasEmbeddedSubtitles && _externalSubtitles.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(16.0),
                  child: Text(
                    '当前视频没有可用的字幕轨道。\n您可以通过"加载本地字幕文件"按钮添加外部字幕。',
                    locale: Locale("zh-Hans", "zh"),
                    style: TextStyle(
                      color: menuColors.secondaryForeground,
                      fontSize: 14,
                    ),
                    textAlign: TextAlign.center,
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}
