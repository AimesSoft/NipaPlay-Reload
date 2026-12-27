import 'package:nipaplay/themes/cupertino/cupertino_imports.dart';
import 'package:nipaplay/models/emby_media_selection.dart';
import 'package:nipaplay/services/emby_player_menu_selection.dart';
import 'package:nipaplay/themes/cupertino/cupertino_adaptive_platform_ui.dart'
    show AdaptiveButton, AdaptiveButtonStyle;
import 'package:flutter/foundation.dart';

import 'package:nipaplay/themes/cupertino/widgets/cupertino_bottom_sheet.dart';
import 'package:nipaplay/themes/cupertino/widgets/player_menu/adaptive_player_menu_primitives.dart';
import 'package:nipaplay/themes/nipaplay/widgets/blur_snackbar.dart';
import 'package:nipaplay/themes/nipaplay/widgets/large_screen_mode_scope.dart';
import 'package:nipaplay/utils/video_player_state.dart';
import 'package:nipaplay/services/remote_subtitle_service.dart';
import 'package:nipaplay/services/subtitle_service.dart';
import 'package:nipaplay/utils/player_event_log.dart';

class CupertinoSubtitleTracksPane extends StatefulWidget {
  const CupertinoSubtitleTracksPane({
    super.key,
    required this.videoState,
  });

  final VideoPlayerState videoState;

  @override
  State<CupertinoSubtitleTracksPane> createState() =>
      _CupertinoSubtitleTracksPaneState();
}

class _CupertinoSubtitleTracksPaneState
    extends State<CupertinoSubtitleTracksPane> {
  final SubtitleService _subtitleService = SubtitleService();
  List<Map<String, dynamic>> _externalSubtitles = [];
  bool _isLoading = false;
  bool _isPickingRemote = false;

  int _menuRead = 0;

  @override
  void initState() {
    super.initState();
    widget.videoState.subtitleManager.externalTracksChanged
        .addListener(_loadExternalSubtitles);
    _loadExternalSubtitles();
  }

  @override
  void didUpdateWidget(CupertinoSubtitleTracksPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.videoState == widget.videoState) return;
    oldWidget.videoState.subtitleManager.externalTracksChanged
        .removeListener(_loadExternalSubtitles);
    widget.videoState.subtitleManager.externalTracksChanged
        .addListener(_loadExternalSubtitles);
    _loadExternalSubtitles();
  }

  @override
  void dispose() {
    widget.videoState.subtitleManager.externalTracksChanged
        .removeListener(_loadExternalSubtitles);
    super.dispose();
  }

  Future<void> _loadExternalSubtitles() async {
    if (kIsWeb) return;
    final revision = ++_menuRead;
    final path = widget.videoState.currentVideoPath;
    final subtitles = path == null
        ? <Map<String, dynamic>>[]
        : await _subtitleService.loadExternalSubtitles(path);
    if (revision != _menuRead || !mounted || widget.videoState.currentVideoPath != path) {
      return;
    }
    setState(() => _externalSubtitles = subtitles);
  }

  Future<void> _loadExternalSubtitleFile() async {
    if (_isLoading || _isPickingRemote) return;
    if (kIsWeb) {
      _showMessage('当前平台暂不支持加载本地字幕');
      return;
    }
    final videoState = widget.videoState;
    final path = videoState.currentVideoPath;
    if (path == null) {
      _showMessage('请先开始播放视频再加载字幕');
      return;
    }

    final generation = videoState.playbackGeneration;
    setState(() => _isLoading = true);
    try {
      final entry = await _subtitleService.pickAndLoadSubtitleFile();
      if (entry == null || generation != videoState.playbackGeneration) return;
      if (await videoState.mountPickedSubtitle(path, entry)) {
        _showMessage('已加载字幕文件：${entry['name']}');
      }
    } catch (error) {
      if (mounted) {
        _showMessage('加载字幕失败：$error');
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Future<void> _loadRemoteSubtitleFile() async {
    if (_isLoading || _isPickingRemote) return;
    if (kIsWeb) {
      _showMessage('当前平台暂不支持加载远程字幕');
      return;
    }

    final videoState = widget.videoState;
    final videoPath = videoState.currentVideoPath;
    final generation = videoState.playbackGeneration;
    bool isCurrent() => !videoState.isDisposed &&
        generation == videoState.playbackGeneration &&
        videoState.currentVideoPath == videoPath;
    if (videoPath == null) {
      _showMessage('请先开始播放视频再加载字幕');
      return;
    }

    _isPickingRemote = true;
    try {
      if (mounted) setState(() => _isLoading = true);
      final candidates = await RemoteSubtitleService.instance
          .listCandidatesForVideo(videoPath);
      if (mounted) setState(() => _isLoading = false);

      if (!isCurrent()) return;
      if (candidates.isEmpty) {
        _showMessage('当前远程目录未找到字幕文件');
        return;
      }

      if (!mounted) return;
      final selected = await CupertinoBottomSheet.show<RemoteSubtitleCandidate>(
        context: context,
        title: '选择远程字幕',
        child: ListView(
          children: [
            AdaptivePlayerMenuSection(
              children: candidates
                  .map(
                    (candidate) => AdaptivePlayerMenuTile(
                      title: Text(candidate.name),
                      subtitle: Text(candidate.sourceLabel),
                      onTap: () => Navigator.of(context).pop(candidate),
                    ),
                  )
                  .toList(),
            ),
          ],
        ),
      );

      if (selected == null) {
        logPlayerEvent('Subtitle', '远程字幕挂载取消：未选择任何字幕', level: 'WARN');
        return;
      }

      logPlayerEvent(
        'Subtitle',
        '远程字幕挂载开始: ${selected.name}（${selected.sourceLabel}）',
      );

      // 注意：选择弹窗关闭时面板可能已被卸载（大屏模式路由层级），
      // 挂载流程必须继续执行到底，UI 操作按 mounted 逐点保护。
      if (mounted) setState(() => _isLoading = true);
      if (!isCurrent()) return;
      final cachedPath = await RemoteSubtitleService.instance
          .ensureSubtitleCached(selected, allCandidates: candidates);

      if (!isCurrent()) return;
      final loaded = await videoState.mountPickedSubtitle(
        videoPath,
        selected.menuEntry(cachedPath),
      );
      if (!loaded) return;

      logPlayerEvent(
        'Subtitle',
        '远程字幕挂载完成: ${selected.name} -> $cachedPath',
      );
      if (mounted) _showMessage('已加载远程字幕：${selected.name}');
    } catch (error) {
      logPlayerEvent('Subtitle', '远程字幕挂载失败: $error', level: 'ERROR');
      if (mounted) _showMessage('加载远程字幕失败：$error');
    } finally {
      _isPickingRemote = false;
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Future<bool> _switchToEmbeddedSubtitle(
    int trackIndex, {
    bool clearExternal = false,
  }) async {
    final videoState = widget.videoState;
    final currentPath = videoState.currentVideoPath ?? '';
    final isEmby = currentPath.startsWith('emby://');
    final source = isEmby ? videoState.embyMediaSourceDescriptor() : null;
    final tracks = videoState.player.mediaInfo.subtitle;
    if (trackIndex >= 0 && (tracks == null || trackIndex >= tracks.length)) {
      return false;
    }
    final preference = trackIndex < 0
        ? const EmbyTrackPreference.disabled()
        : preferenceForEmbyNativeSubtitle(tracks![trackIndex]);
    var didApply = false;

    try {
      await runMediaServerMenuSelection(
        MediaServerMenuSurface.cupertinoSubtitle,
        isEmby,
        () async {
          if (clearExternal) {
            await videoState.disableAllSubtitles();
          } else {
            await videoState.selectEmbeddedSubtitleTrack(trackIndex);
          }
          if (mounted) setState(() {});
          didApply = true;
        },
        () async {
          if (source == null) return false;
          return videoState.persistCurrentEmbyManualPatch(
            EmbyManualSelectionPatch(subtitle: preference),
            currentSource: source,
          );
        },
      );
      return didApply;
    } catch (error) {
      _showMessage('切换字幕失败：$error');
      return false;
    }
  }

  Future<void> _removeExternalSubtitle(int index) async {
    final path = widget.videoState.currentVideoPath;
    if (path == null) return;
    if (index < 0 || index >= _externalSubtitles.length) return;

    final subtitle = _externalSubtitles[index];
    await widget.videoState.removeSubtitleMenuEntry(subtitle['path'] as String);
    if (mounted) await _loadExternalSubtitles();
    _showMessage('已移除字幕：${subtitle['name']}');
  }

  void _showMessage(String message) {
    if (!mounted) return;
    BlurSnackBar.show(context, message);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge(
            [widget.videoState, widget.videoState.subtitleManager]),
        builder: (context, _) => _buildTracks(context),
      );

  Widget _buildTracks(BuildContext context) {
    final isLargeScreen = NipaplayLargeScreenModeScope.isActiveOf(context);
    final embeddedTracks = widget.videoState.player.mediaInfo.subtitle;
    final canLoadRemote = !kIsWeb &&
        widget.videoState.currentVideoPath != null &&
        RemoteSubtitleService.instance
            .isPotentialRemoteVideoPath(widget.videoState.currentVideoPath!);

    final children = <Widget>[
      AdaptivePlayerMenuSection(
        header: const Text('字幕控制'),
        children: [
          AdaptivePlayerMenuTile(
            padding: const EdgeInsets.symmetric(vertical: 10),
            leading: const Icon(CupertinoIcons.multiply_circle),
            title: const Text('关闭字幕'),
            subtitle: const Text('停用所有字幕轨道'),
            trailing: !widget.videoState.hasActiveSubtitles
                ? Icon(
                    CupertinoIcons.check_mark_circled_solid,
                    color: CupertinoTheme.of(context).primaryColor,
                  )
                : null,
            onTap: () => _switchToEmbeddedSubtitle(-1, clearExternal: true),
          ),
        ],
      ),
    ];

    if (!kIsWeb && !isLargeScreen) {
      children.add(
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
          child: AdaptiveButton.child(
            style: AdaptiveButtonStyle.prominentGlass,
            onPressed: _isLoading ? null : _loadExternalSubtitleFile,
            child: _isLoading
                ? const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      AdaptivePlayerMenuProgressIndicator(size: 20),
                      SizedBox(width: 8),
                      Text('加载中…'),
                    ],
                  )
                : const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(CupertinoIcons.add_circled),
                      SizedBox(width: 6),
                      Text('加载本地字幕文件'),
                    ],
                  ),
          ),
        ),
      );
    }

    if (canLoadRemote) {
      children.add(
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
          child: AdaptiveButton.child(
            style: AdaptiveButtonStyle.prominentGlass,
            onPressed: _isLoading ? null : _loadRemoteSubtitleFile,
            child: const Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(CupertinoIcons.cloud_download),
                SizedBox(width: 6),
                Text('从远程媒体库加载字幕'),
              ],
            ),
          ),
        ),
      );
    }

    if (_externalSubtitles.isNotEmpty) {
      children.add(
        AdaptivePlayerMenuSection(
          header: const Text('外部字幕'),
          children: _externalSubtitles.asMap().entries.map((entry) {
            final index = entry.key;
            final data = entry.value;
            final bool isActive = widget.videoState.activeExternalSubtitlePaths
                .contains(data['path']);
            final String name = data['name']?.toString() ?? '字幕 $index';
            final String type = data['type']?.toString().toUpperCase() ?? '';

            return AdaptivePlayerMenuTile(
              leading: Icon(
                isActive
                    ? CupertinoIcons.check_mark_circled_solid
                    : CupertinoIcons.circle,
                color: isActive
                    ? CupertinoTheme.of(context).primaryColor
                    : CupertinoColors.inactiveGray,
              ),
              title: Text(name),
              subtitle: Text('类型：$type'),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  AdaptiveButton.icon(
                    icon: CupertinoIcons.delete,
                    style: AdaptiveButtonStyle.glass,
                    onPressed: () => _removeExternalSubtitle(index),
                  ),
                ],
              ),
              onTap: () async {
                if (isActive) {
                  // 已激活点击 = 移出叠加（保留在列表，可再点激活）
                  await widget.videoState
                      .removeExternalSubtitle(data['path'] as String);
                  if (mounted) setState(() {});
                  _showMessage('已取消该字幕');
                  return;
                }
                // 多选开关：加入叠加，不影响已激活的其他字幕
                await widget.videoState.addExternalSubtitleToStack(
                    data['path'] as String,
                    displayName: data['name'] as String?);
                if (mounted) setState(() {});
                _showMessage('已叠加字幕');
              },
            );
          }).toList(),
        ),
      );
    }

    if (embeddedTracks != null && embeddedTracks.isNotEmpty) {
      children.add(
        AdaptivePlayerMenuSection(
          header: const Text('内嵌字幕'),
          children: embeddedTracks.asMap().entries.map((entry) {
            final index = entry.key;
            final track = entry.value;
            final bool isActive =
                !widget.videoState.hasActiveNativeExternalSubtitle &&
                widget.videoState.player.activeSubtitleTracks.contains(index);
            final String language = _subtitleService
                .getLanguageName(track.language ?? track.toString());
            final String title = track.title?.trim().isNotEmpty == true
                ? track.title!
                : '轨道 ${index + 1}';

            return AdaptivePlayerMenuTile(
              leading: Icon(
                isActive
                    ? CupertinoIcons.check_mark_circled_solid
                    : CupertinoIcons.circle,
                color: isActive
                    ? CupertinoTheme.of(context).primaryColor
                    : CupertinoColors.inactiveGray,
              ),
              title: Text(title),
              subtitle: Text('语言：$language'),
              onTap: () => _switchToEmbeddedSubtitle(isActive ? -1 : index),
            );
          }).toList(),
        ),
      );
    }

    final bool noSubtitles =
        _externalSubtitles.isEmpty && (embeddedTracks?.isEmpty ?? true);

    return CupertinoBottomSheetContentLayout(
      sliversBuilder: (context, topSpacing) {
        return [
          SliverPadding(
            padding: EdgeInsets.only(top: topSpacing, bottom: 24),
            sliver: SliverList(
              delegate: SliverChildListDelegate(children),
            ),
          ),
          if (noSubtitles)
            SliverFillRemaining(
              hasScrollBody: false,
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      CupertinoIcons.textformat,
                      size: 44,
                      color:
                          CupertinoColors.secondaryLabel.resolveFrom(context),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '没有可用的字幕轨道',
                      style: CupertinoTheme.of(context)
                          .textTheme
                          .textStyle
                          .copyWith(
                            fontSize: 16,
                            color: CupertinoColors.secondaryLabel
                                .resolveFrom(context),
                          ),
                    ),
                    if (!kIsWeb)
                      Text(
                        '点击上方按钮可加载外部字幕文件',
                        style: CupertinoTheme.of(context)
                            .textTheme
                            .textStyle
                            .copyWith(
                              fontSize: 13,
                              color: CupertinoColors.tertiaryLabel
                                  .resolveFrom(context),
                            ),
                      ),
                  ],
                ),
              ),
            ),
        ];
      },
    );
  }
}
