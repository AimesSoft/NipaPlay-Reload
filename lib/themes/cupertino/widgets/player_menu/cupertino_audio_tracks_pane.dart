import 'package:nipaplay/utils/audio_track_labels.dart';
import 'package:nipaplay/themes/cupertino/cupertino_imports.dart';
import 'package:provider/provider.dart';

import 'package:nipaplay/player_abstraction/player_data_models.dart';
import 'package:nipaplay/models/emby_media_selection.dart';
import 'package:nipaplay/providers/jellyfin_transcode_provider.dart';
import 'package:nipaplay/providers/emby_transcode_provider.dart';
import 'package:nipaplay/services/jellyfin_service.dart';
import 'package:nipaplay/services/emby_player_menu_selection.dart';
import 'package:nipaplay/themes/cupertino/widgets/cupertino_bottom_sheet.dart';
import 'package:nipaplay/themes/cupertino/widgets/player_menu/adaptive_player_menu_primitives.dart';
import 'package:nipaplay/utils/video_player_state.dart';
import 'package:nipaplay/themes/nipaplay/widgets/blur_snackbar.dart';

class CupertinoAudioTracksPane extends StatelessWidget {
  const CupertinoAudioTracksPane({
    super.key,
    required this.videoState,
  });

  final VideoPlayerState videoState;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: videoState,
      builder: (context, _) => _buildTracks(context),
    );
  }

  Widget _buildTracks(BuildContext context) {
    final path = videoState.currentVideoPath ?? '';
    final isJellyfin = path.startsWith('jellyfin://');
    final isEmby = path.startsWith('emby://');
    final isServerStream = isJellyfin || isEmby;
    final useServerTracks = (isJellyfin &&
            JellyfinService.instance.isTranscodeEnabled) ||
        (isEmby && videoState.currentPlaybackSession?.isTranscoding == true);
    final serverTracks = useServerTracks
        ? _getServerAudioTracks(videoState)
        : <_ServerAudioTrack>[];
    final List<PlayerAudioStreamInfo>? audioTracks =
        videoState.player.mediaInfo.audio;

    if (serverTracks.isEmpty && (audioTracks == null || audioTracks.isEmpty)) {
      return _buildEmptyPlaceholder(context);
    }

    if (isServerStream && useServerTracks && serverTracks.isNotEmpty) {
      int? selectedIndex;
      if (isJellyfin) {
        final itemId = path.replaceFirst('jellyfin://', '');
        selectedIndex = videoState.getJellyfinServerAudioSelection(itemId);
        selectedIndex ??= serverTracks
            .firstWhere((t) => t.isDefault, orElse: () => serverTracks.first)
            .index;
      } else if (isEmby) {
        final embyPath = path.replaceFirst('emby://', '');
        final parts = embyPath.split('/');
        final itemId = parts.isNotEmpty ? parts.last : embyPath;
        selectedIndex = videoState.getEmbyServerAudioSelection(itemId);
        selectedIndex ??= serverTracks
            .firstWhere((t) => t.isDefault, orElse: () => serverTracks.first)
            .index;
      }
      return CupertinoBottomSheetContentLayout(
        sliversBuilder: (context, topSpacing) => [
          SliverPadding(
            padding: EdgeInsets.fromLTRB(20, topSpacing, 20, 12),
            sliver: SliverToBoxAdapter(
              child: Text(
                '选择希望使用的音轨语言或关闭其他音轨',
                style: CupertinoTheme.of(context).textTheme.textStyle.copyWith(
                      fontSize: 13,
                      color:
                          CupertinoColors.secondaryLabel.resolveFrom(context),
                    ),
              ),
            ),
          ),
          SliverPadding(
            padding: const EdgeInsets.only(bottom: 24),
            sliver: SliverList(
              delegate: SliverChildListDelegate.fixed([
                AdaptivePlayerMenuSection(
                  header: const Text('可用音轨'),
                  children: [
                    for (final track in serverTracks)
                      _buildServerTrackTile(
                        context,
                        track,
                        selectedIndex == track.index,
                      ),
                  ],
                ),
              ]),
            ),
          ),
        ],
      );
    }

    return CupertinoBottomSheetContentLayout(
      sliversBuilder: (context, topSpacing) => [
        SliverPadding(
          padding: EdgeInsets.fromLTRB(20, topSpacing, 20, 12),
          sliver: SliverToBoxAdapter(
            child: Text(
              '选择希望使用的音轨语言或关闭其他音轨',
              style: CupertinoTheme.of(context).textTheme.textStyle.copyWith(
                    fontSize: 13,
                    color: CupertinoColors.secondaryLabel.resolveFrom(context),
                  ),
            ),
          ),
        ),
        SliverPadding(
          padding: const EdgeInsets.only(bottom: 24),
          sliver: SliverList(
            delegate: SliverChildListDelegate.fixed([
              AdaptivePlayerMenuSection(
                header: const Text('可用音轨'),
                children: [
                  for (final entry in audioTracks!.asMap().entries)
                    _buildTrackTile(context, entry.key, entry.value),
                ],
              ),
            ]),
          ),
        ),
      ],
    );
  }

  Widget _buildTrackTile(
    BuildContext context,
    int index,
    PlayerAudioStreamInfo track,
  ) {
    final bool isActive = videoState.player.activeAudioTracks.contains(index);
    final Color activeColor =
        CupertinoTheme.of(context).primaryColor.withValues(alpha: 0.9);
    final String title = audioTrackLabel(index, track);
    final language = audioLanguageLabel(track.language, title: track.title);

    return AdaptivePlayerMenuTile(
      padding: const EdgeInsets.symmetric(vertical: 8),
      title: Text(
        title,
        style: CupertinoTheme.of(context).textTheme.textStyle.copyWith(
              fontWeight: isActive ? FontWeight.w600 : FontWeight.normal,
            ),
      ),
      subtitle: Text(
        '语言：$language',
        style: CupertinoTheme.of(context).textTheme.textStyle.copyWith(
              fontSize: 13,
              color: CupertinoColors.secondaryLabel.resolveFrom(context),
            ),
      ),
      trailing: isActive
          ? Icon(
              CupertinoIcons.check_mark_circled_solid,
              color: activeColor,
            )
          : null,
      onTap: () async {
        if (isActive) return;
        final path = videoState.currentVideoPath ?? '';
        final isEmby = path.startsWith('emby://');
        final source = isEmby ? videoState.embyMediaSourceDescriptor() : null;
        final preference = isEmby ? preferenceForEmbyNativeAudio(track) : null;
        var selected = false;
        try {
          await runMediaServerMenuSelection(
            MediaServerMenuSurface.cupertinoAudio,
            isEmby,
            () async {
              selected = await videoState.selectEmbeddedAudioTrack(index);
            },
            () async {
              if (!selected || source == null || preference == null) {
                return false;
              }
              return videoState.persistCurrentEmbyManualPatch(
                EmbyManualSelectionPatch(audio: preference),
                currentSource: source,
              );
            },
          );
        } catch (error) {
          if (context.mounted) {
            BlurSnackBar.show(context, '切换音轨失败: $error');
          }
        }
      },
    );
  }

  Widget _buildServerTrackTile(
    BuildContext context,
    _ServerAudioTrack track,
    bool isActive,
  ) {
    final Color activeColor =
        CupertinoTheme.of(context).primaryColor.withValues(alpha: 0.9);
    String title = track.title?.isNotEmpty == true
        ? track.title!
        : '轨道 ${track.index + 1}';
    if (track.codec != null && track.codec!.isNotEmpty) {
      title = '$title (${track.codec})';
    }
    final language = audioLanguageLabel(track.language, title: track.title);

    return AdaptivePlayerMenuTile(
      padding: const EdgeInsets.symmetric(vertical: 8),
      title: Text(
        title,
        style: CupertinoTheme.of(context).textTheme.textStyle.copyWith(
              fontWeight: isActive ? FontWeight.w600 : FontWeight.normal,
            ),
      ),
      subtitle: Text(
        '语言：$language',
        style: CupertinoTheme.of(context).textTheme.textStyle.copyWith(
              fontSize: 13,
              color: CupertinoColors.secondaryLabel.resolveFrom(context),
            ),
      ),
      trailing: isActive
          ? Icon(
              CupertinoIcons.check_mark_circled_solid,
              color: activeColor,
            )
          : null,
      onTap: () async {
        if (isActive) return;
        final path = videoState.currentVideoPath;
        if (path == null) return;
        try {
          if (path.startsWith('jellyfin://')) {
            final itemId = path.replaceFirst('jellyfin://', '');
            final jellyfinProvider = Provider.of<JellyfinTranscodeProvider>(
              context,
              listen: false,
            );
            await jellyfinProvider.initialize();
            await runMediaServerMenuSelection(
              MediaServerMenuSurface.cupertinoAudio,
              false,
              () async {
                videoState.setJellyfinServerAudioSelection(itemId, track.index);
                await videoState.reloadCurrentJellyfinStream(
                  quality: jellyfinProvider.currentVideoQuality,
                  serverSubtitleIndex:
                      videoState.getJellyfinServerSubtitleSelection(itemId),
                  burnInSubtitle:
                      videoState.getJellyfinServerSubtitleBurnIn(itemId),
                  audioStreamIndex: track.index,
                );
              },
              () async => false,
            );
            return;
          }
          if (path.startsWith('emby://')) {
            final embyPath = path.replaceFirst('emby://', '');
            final parts = embyPath.split('/');
            final itemId = parts.isNotEmpty ? parts.last : embyPath;
            final embyProvider = Provider.of<EmbyTranscodeProvider>(
              context,
              listen: false,
            );
            await embyProvider.initialize();
            final source = videoState.embyMediaSourceDescriptor();
            final preference = source == null
                ? null
                : preferenceForEmbyServerAudio(source, track.index);
            if (source == null || preference == null) return;
            await runMediaServerMenuSelection(
              MediaServerMenuSurface.cupertinoAudio,
              true,
              () async {
                await videoState.reloadCurrentEmbyStream(
                  quality: embyProvider.currentVideoQuality,
                  serverSubtitleIndex:
                      videoState.getEmbyServerSubtitleSelection(itemId),
                  burnInSubtitle:
                      videoState.getEmbyServerSubtitleBurnIn(itemId),
                  audioStreamIndex: track.index,
                );
                videoState.setEmbyServerAudioSelection(itemId, track.index);
              },
              () => videoState.persistCurrentEmbyManualPatch(
                EmbyManualSelectionPatch(audio: preference),
                currentSource: source,
              ),
            );
          }
        } catch (error) {
          if (context.mounted) {
            BlurSnackBar.show(context, '切换音轨失败: $error');
          }
        }
      },
    );
  }

  List<_ServerAudioTrack> _getServerAudioTracks(VideoPlayerState videoState) {
    final session = videoState.currentPlaybackSession;
    final source = session?.selectedSource ??
        (session?.mediaSources.isNotEmpty == true
            ? session!.mediaSources.first
            : null);
    final streams = source?.mediaStreams ?? const [];
    final tracks = <_ServerAudioTrack>[];
    for (final stream in streams) {
      if (stream['Type']?.toString() != 'Audio') continue;
      final index = stream['Index'];
      final parsedIndex =
          index is int ? index : int.tryParse(index?.toString() ?? '');
      if (parsedIndex == null) continue;
      tracks.add(
        _ServerAudioTrack(
          index: parsedIndex,
          title: stream['Title']?.toString(),
          language: stream['Language']?.toString(),
          codec: stream['Codec']?.toString(),
          isDefault: stream['IsDefault'] == true,
        ),
      );
    }
    return tracks;
  }

  Widget _buildEmptyPlaceholder(BuildContext context) {
    return CupertinoBottomSheetContentLayout(
      sliversBuilder: (context, topSpacing) => [
        SliverFillRemaining(
          hasScrollBody: false,
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  CupertinoIcons.speaker_slash,
                  size: 42,
                  color: CupertinoColors.tertiaryLabel.resolveFrom(context),
                ),
                const SizedBox(height: 12),
                Text(
                  '未检测到可切换的音频轨道',
                  style:
                      CupertinoTheme.of(context).textTheme.textStyle.copyWith(
                            fontSize: 16,
                            color: CupertinoColors.secondaryLabel.resolveFrom(
                              context,
                            ),
                          ),
                ),
                const SizedBox(height: 6),
                Text(
                  '请确认当前视频包含多个音轨',
                  style:
                      CupertinoTheme.of(context).textTheme.textStyle.copyWith(
                            fontSize: 13,
                            color: CupertinoColors.tertiaryLabel.resolveFrom(
                              context,
                            ),
                          ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _ServerAudioTrack {
  final int index;
  final String? title;
  final String? language;
  final String? codec;
  final bool isDefault;

  const _ServerAudioTrack({
    required this.index,
    this.title,
    this.language,
    this.codec,
    this.isDefault = false,
  });
}
