import 'package:nipaplay/utils/audio_track_labels.dart';
import 'package:flutter/material.dart';
import 'package:nipaplay/utils/video_player_state.dart';
import 'package:provider/provider.dart';
import 'package:nipaplay/providers/jellyfin_transcode_provider.dart';
import 'package:nipaplay/providers/emby_transcode_provider.dart';
import 'package:nipaplay/services/jellyfin_service.dart';
import 'package:nipaplay/models/emby_media_selection.dart';
import 'package:nipaplay/services/emby_player_menu_selection.dart';
import 'base_settings_menu.dart';
import 'player_menu_theme.dart';
import 'blur_snackbar.dart';

class AudioTracksMenu extends StatelessWidget {
  final VoidCallback onClose;
  final ValueChanged<bool>? onHoverChanged;

  const AudioTracksMenu({
    super.key,
    required this.onClose,
    this.onHoverChanged,
  });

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

  Future<void> _switchServerAudioTrack({
    required BuildContext context,
    required VideoPlayerState videoState,
    required _ServerAudioTrack track,
  }) async {
    final path = videoState.currentVideoPath;
    if (path == null) return;
    if (path.startsWith('jellyfin://')) {
      final itemId = path.replaceFirst('jellyfin://', '');
      final jellyfinProvider =
          Provider.of<JellyfinTranscodeProvider>(context, listen: false);
      await jellyfinProvider.initialize();
      await runMediaServerMenuSelection(
        MediaServerMenuSurface.nipaplayAudio,
        false,
        () async {
          videoState.setJellyfinServerAudioSelection(itemId, track.index);
          await videoState.reloadCurrentJellyfinStream(
            quality: jellyfinProvider.currentVideoQuality,
            serverSubtitleIndex:
                videoState.getJellyfinServerSubtitleSelection(itemId),
            burnInSubtitle: videoState.getJellyfinServerSubtitleBurnIn(itemId),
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
      final embyProvider =
          Provider.of<EmbyTranscodeProvider>(context, listen: false);
      await embyProvider.initialize();
      final source = videoState.embyMediaSourceDescriptor();
      final preference = source == null
          ? null
          : preferenceForEmbyServerAudio(source, track.index);
      if (source == null || preference == null) return;
      await runMediaServerMenuSelection(
        MediaServerMenuSurface.nipaplayAudio,
        true,
        () async {
          await videoState.reloadCurrentEmbyStream(
            quality: embyProvider.currentVideoQuality,
            serverSubtitleIndex:
                videoState.getEmbyServerSubtitleSelection(itemId),
            burnInSubtitle: videoState.getEmbyServerSubtitleBurnIn(itemId),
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
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<VideoPlayerState>(
      builder: (context, videoState, child) {
        final menuColors = PlayerMenuTheme.colorsOf(context);
        final path = videoState.currentVideoPath ?? '';
        final isJellyfin = path.startsWith('jellyfin://');
        final isEmby = path.startsWith('emby://');
        final isServerStream = isJellyfin || isEmby;
        final useServerTracks =
            (isJellyfin && JellyfinService.instance.isTranscodeEnabled) ||
                (isEmby &&
                    videoState.currentPlaybackSession?.isTranscoding == true);
        final serverTracks = useServerTracks
            ? _getServerAudioTracks(videoState)
            : <_ServerAudioTrack>[];
        final audioTracks = videoState.player.mediaInfo.audio;
        if (isServerStream && useServerTracks && serverTracks.isNotEmpty) {
          int? selectedIndex;
          if (isJellyfin) {
            final itemId = path.replaceFirst('jellyfin://', '');
            selectedIndex = videoState.getJellyfinServerAudioSelection(itemId);
            selectedIndex ??= serverTracks
                .firstWhere((t) => t.isDefault,
                    orElse: () => serverTracks.first)
                .index;
          } else if (isEmby) {
            final embyPath = path.replaceFirst('emby://', '');
            final parts = embyPath.split('/');
            final itemId = parts.isNotEmpty ? parts.last : embyPath;
            selectedIndex = videoState.getEmbyServerAudioSelection(itemId);
            selectedIndex ??= serverTracks
                .firstWhere((t) => t.isDefault,
                    orElse: () => serverTracks.first)
                .index;
          }
          return BaseSettingsMenu(
            title: '音频轨道',
            onClose: onClose,
            onHoverChanged: onHoverChanged,
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: serverTracks.map((track) {
                final isActive = track.index == selectedIndex;
                final language = audioLanguageLabel(
                  track.language,
                  title: track.title,
                );
                String title = track.title?.isNotEmpty == true
                    ? track.title!
                    : '轨道 ${track.index + 1}';
                if (track.codec != null && track.codec!.isNotEmpty) {
                  title += ' (${track.codec})';
                }
                return Material(
                  color: Colors.transparent,
                  child: InkWell(
                    onTap: () async {
                      if (isActive) return;
                      try {
                        await _switchServerAudioTrack(
                          context: context,
                          videoState: videoState,
                          track: track,
                        );
                      } catch (error) {
                        if (context.mounted) {
                          BlurSnackBar.show(context, '切换音轨失败: $error');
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
                                  title,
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
                                  '语言: $language',
                                  locale: const Locale("zh", "Hans"),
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
              }).toList(),
            ),
          );
        }
        return BaseSettingsMenu(
          title: '音频轨道',
          onClose: onClose,
          onHoverChanged: onHoverChanged,
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (audioTracks == null || audioTracks.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(20),
                  child: Text(
                    '未检测到可切换的音频轨道',
                    style: TextStyle(color: menuColors.secondaryForeground),
                  ),
                )
              else
                ...audioTracks.asMap().entries.map((entry) {
                  final index = entry.key;
                  final track = entry.value; // track is PlayerAudioStreamInfo
                  final isActive =
                      videoState.player.activeAudioTracks.contains(index);

                  final title = audioTrackLabel(index, track);
                  final language = audioLanguageLabel(
                    track.language,
                    title: track.title,
                  );

                  return Material(
                    color: Colors.transparent,
                    child: InkWell(
                      onTap: () async {
                        if (isActive) {
                          // 不允许取消选择音频轨道
                          return;
                        } else {
                          final source = isEmby
                              ? videoState.embyMediaSourceDescriptor()
                              : null;
                          final preference = isEmby
                              ? preferenceForEmbyNativeAudio(track)
                              : null;
                          var selected = false;
                          try {
                            await runMediaServerMenuSelection(
                              MediaServerMenuSurface.nipaplayAudio,
                              isEmby,
                              () async {
                                selected = await videoState
                                    .selectEmbeddedAudioTrack(index);
                              },
                              () async {
                                if (!selected ||
                                    source == null ||
                                    preference == null) {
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
                              BlurSnackBar.show(
                                context,
                                '切换音轨失败: $error',
                              );
                            }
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
                                    title,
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
                                    '语言: $language',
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
          ),
        );
      },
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
