import 'package:nipaplay/utils/playback_source_info.dart';
import 'dart:async';
import 'package:nipaplay/player_abstraction/player_abstraction.dart';
import 'package:nipaplay/next/harness_redaction.dart';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:nipaplay/utils/video_player_state.dart';
import 'base_settings_menu.dart';
import 'player_menu_theme.dart';
import 'settings_hint_text.dart';
import 'package:nipaplay/services/jellyfin_service.dart';
import 'package:nipaplay/services/emby_service.dart';
import 'package:nipaplay/themes/nipaplay/widgets/blur_snackbar.dart';

class PlaybackInfoMenu extends StatefulWidget {
  final VoidCallback onClose;
  final ValueChanged<bool>? onHoverChanged;

  const PlaybackInfoMenu({
    super.key,
    required this.onClose,
    this.onHoverChanged,
  });

  @override
  State<PlaybackInfoMenu> createState() => _PlaybackInfoMenuState();
}

typedef _PlaybackSource = ({
  Player player,
  int generation,
  String? path,
  String? url,
});

class _PlaybackInfoMenuState extends State<PlaybackInfoMenu> {
  Map<String, dynamic>? _asyncDetailedInfo;
  Map<String, dynamic>? _serverMeta;
  _PlaybackSource? _source;
  int? _audioIndex;
  int _request = 0;

  _PlaybackSource _sourceFor(VideoPlayerState state) => (
        player: state.player,
        generation: state.playbackGeneration,
        path: state.currentVideoPath,
        url: state.currentActualPlayUrl,
      );

  bool get _isErikaKernel => _source?.player.getPlayerKernelName() == 'Erika';

  void _observeSource(VideoPlayerState state, int? audioIndex) {
    final source = _sourceFor(state);
    final changed = source != _source;
    if (!changed && audioIndex == _audioIndex) return;
    _source = source;
    _audioIndex = audioIndex;
    _asyncDetailedInfo = null;
    if (changed) _serverMeta = null;
    final request = ++_request;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted || _source != source || _sourceFor(state) != source) return;
      if (changed) unawaited(_readServerMetadata(state, source));
      if (request != _request || state.playerCoreName == 'MDK') return;
      try {
        final details = await source.player.getDetailedMediaInfoAsync();
        if (!mounted || request != _request || _sourceFor(state) != source) {
          return;
        }
        setState(() => _asyncDetailedInfo = details);
      } catch (_) {
        // Basic track data still works when a property isn't available.
      }
    });
  }

  Future<void> _readServerMetadata(
    VideoPlayerState state,
    _PlaybackSource source,
  ) async {
    final path = source.path ?? '';
    final emby = path.startsWith('emby://');
    if (!emby && !path.startsWith('jellyfin://')) return;
    final id = state.currentPlaybackSession?.itemId ??
        path.split('://').last.split('?').first.split('/').last;
    if (id.isEmpty) return;
    try {
      final meta = await (emby
          ? EmbyService.instance.getServerMediaTechnicalInfo(id)
          : JellyfinService.instance.getServerMediaTechnicalInfo(id));
      if (!mounted ||
          _source != source ||
          _sourceFor(state) != source ||
          meta.isEmpty) {
        return;
      }
      setState(() => _serverMeta = meta);
    } catch (_) {
      // The playback session may no longer have a connected server.
    }
  }

  Map<String, dynamic> _detailedInfoFor(VideoPlayerState state) {
    if (state.playerCoreName == 'MDK') return const {};
    final snapshot = _asyncDetailedInfo;
    if (snapshot == null) return state.player.getDetailedMediaInfo();
    if (!_isErikaKernel) return snapshot;
    // Erika continues updating decoder and presenter data during playback.
    return {...snapshot, ...state.player.getDetailedMediaInfo()};
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<VideoPlayerState>(
      builder: (context, videoState, child) {
        final media = videoState.player.mediaInfo;
        final audioIndex = videoState.player.activeAudioTracks.firstOrNull;
        _observeSource(videoState, audioIndex);
        final details = _detailedInfoFor(videoState);
        final erikaUpscalerInfo = _getErikaUpscalerInfo(details);
        final erikaRuntimeInfo = _getErikaRuntimeInfo(details);
        return BaseSettingsMenu(
          title: '播放信息',
          onClose: widget.onClose,
          onHoverChanged: widget.onHoverChanged,
          content: Container(
            padding: const EdgeInsets.all(16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const SettingsHintText('当前播放状态和媒体信息'),
                const SizedBox(height: 12),
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton.icon(
                    onPressed: () => _copyPlaybackDiagnostics(videoState),
                    icon: const Icon(Icons.content_copy, size: 16),
                    label: const Text('复制诊断'),
                  ),
                ),
                const SizedBox(height: 16),
                _buildInfoCard('播放状态', _getPlaybackStatusInfo(videoState)),
                const SizedBox(height: 12),
                _buildInfoCard(
                    '视频信息', _getVideoInfo(videoState, media, details)),
                if (erikaUpscalerInfo.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  _buildInfoCard('Erika 超分', erikaUpscalerInfo),
                ],
                if (erikaRuntimeInfo.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  _buildInfoCard('Erika 运行', erikaRuntimeInfo),
                ],
                const SizedBox(height: 12),
                _buildInfoCard(
                    '音频信息', _getAudioInfo(media, details, audioIndex)),
                const SizedBox(height: 12),
                _buildInfoCard('弹幕信息', _getDanmakuInfo(videoState)),
                const SizedBox(height: 12),
                _buildInfoCard('网络信息', _getNetworkInfo(videoState)),
                if (_serverMeta != null && _serverMeta!.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  _buildInfoCard('来源元数据', _getServerMetaInfo()),
                ],
                if (_isMediaServer(videoState)) ...[
                  const SizedBox(height: 12),
                  _buildInfoCard('转码信息', _getTranscodeInfo(videoState)),
                ],
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _copyPlaybackDiagnostics(VideoPlayerState videoState) async {
    final source = _sourceFor(videoState);
    final request = _request;
    try {
      final detailedInfo = await source.player.getDetailedMediaInfoAsync();
      if (!mounted || request != _request || source != _sourceFor(videoState)) {
        return;
      }
      final mediaInfo = source.player.mediaInfo;
      final payload = <String, dynamic>{
        'exportedAt': DateTime.now().toIso8601String(),
        'kernel': videoState.playerCoreName,
        'activeAudioTracks': source.player.activeAudioTracks,
        'status': videoState.status.name,
        'path': playbackSourceLabel(source.path, fileNameOnly: true),
        'actualUrl': playbackSourceLabel(source.url, fileNameOnly: true),
        if (videoState.currentPlaybackSession != null)
          'transcoding': videoState.currentPlaybackSession!.isTranscoding,
        'positionMs': videoState.position.inMilliseconds,
        'durationMs': videoState.duration.inMilliseconds,
        'playbackRate': videoState.playbackRate,
        'mediaInfo': <String, dynamic>{
          'durationMs': mediaInfo.duration,
          'video': [
            for (final video in mediaInfo.video ?? const [])
              <String, dynamic>{
                'codec': video.codecName,
                'width': video.codec.width,
                'height': video.codec.height,
                'frameRate': video.codec.frameRate,
                'bitRate': video.codec.bitRate,
                'raw': video.codec.name,
              },
          ],
          'audio': [
            for (final audio in mediaInfo.audio ?? const [])
              <String, dynamic>{
                'title': audio.title,
                'isExternal': audio.isExternal,
                'language': audio.language,
                'codec': audio.codec.name,
                'sampleRate': audio.codec.sampleRate,
                'channels': audio.codec.channels,
                'bitRate': audio.codec.bitRate,
                'metadata': audio.metadata,
              },
          ],
          'subtitle': [
            for (final subtitle in mediaInfo.subtitle ?? const [])
              <String, dynamic>{
                'title': subtitle.title,
                'language': subtitle.language,
                'metadata': subtitle.metadata,
              },
          ],
        },
        'detailedInfo': detailedInfo,
        if (_serverMeta != null) 'serverMeta': _serverMeta,
      };
      const encoder = JsonEncoder.withIndent('  ');
      await Clipboard.setData(
          ClipboardData(text: encoder.convert(redactHarnessJson(payload))));
      if (mounted) {
        BlurSnackBar.show(context, '播放诊断已复制');
      }
    } catch (error) {
      if (mounted) {
        BlurSnackBar.show(context, '复制诊断失败: $error');
      }
    }
  }

  List<InfoItem> _getServerMetaInfo() {
    final m = _serverMeta ?? const {};
    final container = _normalizeText(m['container']) ?? '未知';
    final v =
        (m['video'] is Map) ? Map<String, dynamic>.from(m['video']) : const {};
    final a =
        (m['audio'] is Map) ? Map<String, dynamic>.from(m['audio']) : const {};

    String vCodec = _normalizeText(v['codec']) ?? '未知';
    final vProfile = _normalizeText(v['profile']);
    final vLevel = _normalizeText(v['level']);
    final vBitDepth = v['bitDepth'];
    final vResW = v['width'];
    final vResH = v['height'];
    final vFps = v['frameRate'];
    final vBitrate = v['bitRate'];
    final vRange = _normalizeText(v['dynamicRange']);
    final colorPrimaries = _normalizeText(v['colorPrimaries']);
    final colorTransfer = _normalizeText(v['colorTransfer']);
    final colorSpace = _normalizeText(v['colorSpace']);

    // 拼装视频行
    final List<InfoItem> items = [
      InfoItem('容器', container),
      InfoItem(
          '视频',
          _joinNonEmpty([
            vCodec,
            if (vProfile != null) 'Profile $vProfile',
            if (vLevel != null) 'Level $vLevel',
            if (vBitDepth is int) '${vBitDepth}bit',
          ], sep: ' · ')),
      InfoItem(
          '分辨率',
          (vResW is int && vResH is int && vResW > 0 && vResH > 0)
              ? '${vResW}x${vResH}'
              : '未知'),
      InfoItem('帧率',
          (vFps is num && vFps > 0) ? '${vFps.toStringAsFixed(2)} fps' : '未知'),
      InfoItem(
          '码率',
          (vBitrate is int && vBitrate > 0)
              ? '${(vBitrate / 1000).toStringAsFixed(0)} kbps'
              : '未知'),
    ];

    final colorLine =
        _joinNonEmpty([colorPrimaries, colorTransfer, colorSpace], sep: ' / ');
    if (colorLine.isNotEmpty) {
      items.add(InfoItem('色彩', colorLine));
    }
    if (vRange != null) {
      items.add(InfoItem('动态范围', vRange));
    }

    // 音频
    String aCodec = _normalizeText(a['codec']) ?? '未知';
    final aChannels = a['channels'];
    final aLayout = _normalizeText(a['channelLayout']);
    final aSample = a['sampleRate'];
    final aBitrate = a['bitRate'];
    items.addAll([
      InfoItem(
          '音频',
          _joinNonEmpty([
            aCodec,
            if (aLayout != null) aLayout,
            if (aChannels is int && aChannels > 0) _formatChannels(aChannels),
          ], sep: ' · ')),
      InfoItem('采样率', (aSample is int && aSample > 0) ? '$aSample Hz' : '未知'),
      InfoItem(
          '音频码率',
          (aBitrate is int && aBitrate > 0)
              ? '${(aBitrate / 1000).toStringAsFixed(0)} kbps'
              : '未知'),
    ]);

    return items;
  }

  Widget _buildInfoCard(String title, List<InfoItem> items) {
    final menuColors = PlayerMenuTheme.colorsOf(context);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: menuColors.controlBackground,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: menuColors.controlBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: TextStyle(
              color: menuColors.foreground,
              fontSize: 14,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 8),
          ...items
              .map((item) => Padding(
                    padding: const EdgeInsets.symmetric(vertical: 2),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SizedBox(
                          width: 80,
                          child: Text(
                            '${item.label}:',
                            locale: Locale("zh-Hans", "zh"),
                            style: TextStyle(
                              color: menuColors.secondaryForeground,
                              fontSize: 12,
                            ),
                          ),
                        ),
                        Expanded(
                          child: Text(
                            item.value,
                            locale: Locale("zh-Hans", "zh"),
                            style: TextStyle(
                              color: item.isHighlighted
                                  ? menuColors.selectedForeground
                                  : menuColors.foreground,
                              fontSize: 12,
                              fontWeight: item.isHighlighted
                                  ? FontWeight.w500
                                  : FontWeight.normal,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ))
              .toList(),
        ],
      ),
    );
  }

  List<InfoItem> _getPlaybackStatusInfo(VideoPlayerState videoState) {
    final status = videoState.status;
    final position = videoState.position;
    final duration = videoState.duration;
    final progress = videoState.progress;

    return [
      InfoItem('状态', _getStatusText(status), _isStatusActive(status)),
      InfoItem(
          '进度', '${_formatDuration(position)} / ${_formatDuration(duration)}'),
      InfoItem('百分比', '${(progress * 100).toStringAsFixed(1)}%'),
      InfoItem('播放速度', '${videoState.playbackRate}x'),
    ];
  }

  List<InfoItem> _getVideoInfo(
    VideoPlayerState videoState,
    PlayerMediaInfo mediaInfo,
    Map<String, dynamic> detailedInfo,
  ) {
    final videoStreams = mediaInfo.video;

    if (videoStreams == null || videoStreams.isEmpty) {
      return [
        InfoItem('编解码器', '未知'),
        InfoItem('分辨率', '未知'),
        InfoItem('帧率', '未知'),
        InfoItem('码率', '未知'),
      ];
    }

    final videoStream = videoStreams.first;
    final codec = videoStream.codec;

    // 根据播放器内核类型处理信息
    if (_isErikaKernel) {
      final codecParamsString = codec.name ?? '';
      final codecInfo = _parseVideoCodecParams(codecParamsString);
      final codecName =
          videoStream.codecName ?? codecInfo['codec'] ?? 'unknown';
      final resolution = codec.width > 0 && codec.height > 0
          ? '${codec.width}x${codec.height}'
          : '未知';
      final details = _joinNonEmpty(
        [
          codecInfo['profile'],
          codecInfo['level'] != null ? 'Level ${codecInfo['level']}' : null,
          codecInfo['format'],
        ],
        sep: ' · ',
      );
      final container = detailedInfo['container'] is Map
          ? Map<String, dynamic>.from(detailedInfo['container'] as Map)
          : const <String, dynamic>{};
      final containerFormat = _normalizeText(container['format']);
      final containerBitRate = _toNum(container['bitRate'])?.toInt() ?? 0;
      final dynamicRange = _erikaDynamicRange(
          detailedInfo['videoParams'], detailedInfo['dolbyVisionProfile']);
      return [
        if (containerFormat != null) InfoItem('容器', containerFormat),
        InfoItem('编解码器', codecName),
        InfoItem('分辨率', resolution),
        InfoItem('帧率', codecInfo['fps'] ?? '未知'),
        InfoItem('码率', codecInfo['bitRate'] ?? '未知'),
        if (containerBitRate > 0)
          InfoItem('整体码率',
              '${(containerBitRate / 1000000).toStringAsFixed(1)} Mbps'),
        if (dynamicRange != null) InfoItem('动态范围', dynamicRange),
        InfoItem(
            '解码', videoState.player.getProperty('decoder.video') ?? 'Erika'),
        if (details.isNotEmpty) InfoItem('参数', details),
      ];
    } else if (videoState.playerCoreName == 'MDK') {
      final fps = codec.frameRate;
      final bitRate = codec.bitRate;
      return [
        InfoItem('编解码器', videoStream.codecName ?? codec.name ?? '未知'),
        InfoItem(
            '分辨率',
            codec.width > 0 && codec.height > 0
                ? '${codec.width}x${codec.height}'
                : '未知'),
        InfoItem(
            '帧率',
            fps != null && fps.isFinite && fps > 0
                ? '${fps.toStringAsFixed(2)} fps'
                : '未知'),
        InfoItem('码率', _formatBitRate(bitRate)),
      ];
    } else {
      // Media Kit播放器：通过抽象层接口获取更详细信息
      final fps = codec.frameRate;
      String frameRate = fps != null && fps.isFinite && fps > 0
          ? '${fps.toStringAsFixed(2)} fps'
          : '未知';
      String bitRate = _formatBitRate(codec.bitRate);
      String colorSpace = '未知';
      String decodeMethod = '未知';

      // 使用详细信息（若异步已填充，则优先）
      if (detailedInfo.isNotEmpty) {
        final mpvProps = detailedInfo['mpvProperties'] as Map?;
        if (mpvProps != null && mpvProps.isNotEmpty) {
          final containerFps = _toNum(mpvProps['container-fps']);
          final estimatedFps = _toNum(mpvProps['estimated-vf-fps']);
          if (containerFps != null && containerFps > 0) {
            frameRate = '${containerFps.toStringAsFixed(2)} fps';
          } else if (estimatedFps != null && estimatedFps > 0) {
            frameRate = '${estimatedFps.toStringAsFixed(2)} fps';
          }

          // The audio and container rates are not video stream rates.
          final videoBitrate = _toNum(mpvProps['video-bitrate']);
          if (videoBitrate != null && videoBitrate > 0) {
            bitRate = '${(videoBitrate / 1000).toStringAsFixed(0)} kbps';
          }

          // 色彩空间：清理空值，避免尾部斜杠
          final cm = _normalizeText(mpvProps['video-params/colormatrix']);
          final cp = _normalizeText(mpvProps['video-params/colorprimaries']);
          final parts = _joinNonEmpty([cm, cp], sep: ' / ');
          if (parts.isNotEmpty) colorSpace = parts;

          final hwdec = _normalizeText(mpvProps['hwdec-current']);
          if (hwdec != null) {
            decodeMethod = hwdec.toLowerCase() == 'no' ? '软件' : '硬件 ($hwdec)';
          }
        }
      }

      final codecName = videoStream.codecName ?? 'unknown';
      final resolution = codec.width > 0 && codec.height > 0
          ? '${codec.width}x${codec.height}'
          : '未知';

      return [
        InfoItem('编解码器', codecName),
        InfoItem('分辨率', resolution),
        InfoItem('帧率', frameRate),
        InfoItem('码率', bitRate),
        InfoItem('解码', decodeMethod),
        if (colorSpace != '未知') InfoItem('色彩空间', colorSpace),
      ];
    }
  }

  List<InfoItem> _getErikaUpscalerInfo(Map<String, dynamic> detailedInfo) {
    final rawUpscaler = detailedInfo['upscaler'];
    if (rawUpscaler is! Map) {
      return const <InfoItem>[];
    }

    final requestedMode = _normalizeText(rawUpscaler['requestedMode']) ?? 'off';
    final activeBackend =
        _normalizeText(rawUpscaler['activeBackend']) ?? 'unknown';
    final fallbackCount = _toNum(rawUpscaler['fallbackCount'])?.toInt() ?? 0;
    final upscaledFrames = _toNum(rawUpscaler['upscaledFrames'])?.toInt() ?? 0;
    final encodeMicros = _toNum(rawUpscaler['lastEncodeMicros'])?.toInt() ?? 0;
    final gpuMicros = _toNum(rawUpscaler['lastGpuMicros'])?.toInt() ?? 0;
    final activeFastPath = activeBackend == 'simdgroupMatrix';

    return [
      InfoItem('请求模式', _formatErikaUpscalerMode(requestedMode)),
      InfoItem(
        '实际后端',
        _formatErikaUpscalerBackend(activeBackend),
        activeFastPath,
      ),
      InfoItem('回退次数', '$fallbackCount', fallbackCount == 0),
      InfoItem('已处理帧', '$upscaledFrames'),
      InfoItem(
        '最近耗时',
        'encode ${_formatMicrosAsMs(encodeMicros)} / gpu ${_formatMicrosAsMs(gpuMicros)}',
      ),
    ];
  }

  List<InfoItem> _getErikaRuntimeInfo(Map<String, dynamic> detailedInfo) {
    if (!_isErikaKernel) {
      return const <InfoItem>[];
    }
    final rawStats = detailedInfo['presenterStats'];
    final stats = rawStats is Map ? rawStats : const <dynamic, dynamic>{};
    final rawOutput = detailedInfo['outputStatus'];
    final output = rawOutput is Map ? rawOutput : const <dynamic, dynamic>{};
    final rawDecoder = detailedInfo['decoder'];
    final decoder = rawDecoder is Map ? rawDecoder : const <dynamic, dynamic>{};
    final rawAudio = detailedInfo['audioOutput'];
    final audio = rawAudio is Map ? rawAudio : const <dynamic, dynamic>{};
    final lastError = _normalizeText(detailedInfo['lastError']);
    if (stats.isEmpty &&
        output.isEmpty &&
        decoder.isEmpty &&
        audio.isEmpty &&
        lastError == null) {
      return const <InfoItem>[];
    }
    final rendered = _toNum(stats['renderedVideoFrames'])?.toInt() ?? 0;
    final decoded = _toNum(stats['decodedVideoFrames'])?.toInt() ?? 0;
    final hardware = _toNum(stats['hardwareVideoFrames'])?.toInt() ?? 0;
    final software = _toNum(stats['softwareVideoFrames'])?.toInt() ?? 0;
    final zeroCopy = _toNum(stats['zeroCopyVideoFrames'])?.toInt() ?? 0;
    final cpuFallback = _toNum(stats['cpuVideoFrameFallbacks'])?.toInt() ?? 0;
    final audioUnderflow =
        _toNum(stats['audioClockUnderflowFrames'])?.toInt() ?? 0;
    final audioQueued = _toNum(stats['audioClockQueuedFrames'])?.toInt() ?? 0;
    final renderMicros = _toNum(stats['lastRenderMicros'])?.toInt() ?? 0;
    final hdrActive = stats['hdr10OutputActive'] == true;
    final activeEncoding =
        _normalizeText(output['activeEncoding']) ?? 'unknown';
    final surfaceFormat = _normalizeText(output['surfaceFormat']) ?? 'unknown';
    final outputFallback = _normalizeText(output['fallbackReason']) ?? 'none';
    final outputFallbackCount = _toNum(output['fallbackCount'])?.toInt() ?? 0;
    final activeHeadroom = _toNum(output['activeHeadroom'])?.toDouble() ?? 1.0;
    final decoderBackend =
        _normalizeText(decoder['activeBackend']) ?? 'unknown';
    final decoderFallbackCount = _toNum(decoder['fallbackCount'])?.toInt() ?? 0;
    final decoderReason = _normalizeText(decoder['reason']);
    final audioState = _normalizeText(audio['recoveryState']) ?? 'unknown';
    final audioFailures = _toNum(audio['recoveryFailures'])?.toInt() ?? 0;

    return [
      if (stats.isNotEmpty) ...[
        InfoItem('视频帧', 'decoded $decoded / rendered $rendered'),
        InfoItem('硬解帧', '$hardware', hardware > 0),
        InfoItem('软解帧', '$software'),
        InfoItem('零拷贝', '$zeroCopy', zeroCopy > 0),
        InfoItem('CPU回退', '$cpuFallback', cpuFallback == 0),
        InfoItem(
          '音频队列',
          'queued $audioQueued / underflow $audioUnderflow',
          audioUnderflow == 0,
        ),
        InfoItem('最近渲染', _formatMicrosAsMs(renderMicros)),
        InfoItem('HDR10输出', hdrActive ? '开启' : '关闭', hdrActive),
      ],
      if (output.isNotEmpty) ...[
        InfoItem('输出编码', activeEncoding),
        InfoItem('Surface格式', surfaceFormat),
        InfoItem('输出余量', activeHeadroom.toStringAsFixed(2)),
        InfoItem(
          '输出回退',
          '$outputFallback ($outputFallbackCount)',
          outputFallback == 'none' && outputFallbackCount == 0,
        ),
      ],
      if (decoder.isNotEmpty) ...[
        InfoItem('解码后端', decoderBackend),
        InfoItem(
          '解码回退',
          decoderReason == null
              ? '$decoderFallbackCount'
              : '$decoderFallbackCount · $decoderReason',
          decoderFallbackCount == 0,
        ),
      ],
      if (audio.isNotEmpty)
        InfoItem(
          '音频恢复',
          '$audioState / failures $audioFailures',
          audioFailures == 0,
        ),
      if (lastError != null) InfoItem('最近错误', lastError),
    ];
  }

  String _formatErikaUpscalerMode(String mode) =>
      PlayerUpscalerMode.values
          .where((value) => value.name == mode || value.nativeName == mode)
          .firstOrNull
          ?.label ??
      mode;

  String _formatErikaUpscalerBackend(String backend) =>
      PlayerUpscalerBackendStatus.values
          .where((value) => value.name == backend)
          .firstOrNull
          ?.label ??
      backend;

  String _formatMicrosAsMs(int micros) {
    if (micros <= 0) {
      return '0 ms';
    }
    return '${(micros / 1000.0).toStringAsFixed(2)} ms';
  }

  // A Dolby Vision profile the container signals; else Erika's transfer
  // function: 1 sRGB, 2 BT.1886, 3 PQ, 4 HLG.
  String? _erikaDynamicRange(Object? videoParams, Object? dolbyVisionProfile) {
    final profile = _toNum(dolbyVisionProfile)?.toInt() ?? 0;
    if (profile > 0) return 'Dolby Vision（Profile $profile）';
    if (videoParams is! Map) return null;
    return switch (_toNum(videoParams['transfer'])?.toInt()) {
      1 || 2 => 'SDR',
      3 => 'HDR (PQ)',
      4 => 'HDR (HLG)',
      _ => null,
    };
  }

  String _formatBitRate(num? bits) => bits != null && bits.isFinite && bits > 0
      ? '${(bits / 1000).toStringAsFixed(0)} kbps'
      : '未知';

  List<InfoItem> _getAudioInfo(
    PlayerMediaInfo mediaInfo,
    Map<String, dynamic> detailedInfo,
    int? index,
  ) {
    final streams = mediaInfo.audio ?? const [];
    final active = index != null && index >= 0 && index < streams.length
        ? streams[index]
        : streams.firstOrNull;
    final codec = active?.codec;
    final mpv = detailedInfo['mpvProperties'] as Map? ?? const {};
    final params = detailedInfo['audioParams'] as Map? ?? const {};
    final audioCodec = _normalizeText(mpv['audio-codec']) ??
        _normalizeText(mpv['audio-codec-name']) ??
        _normalizeText(codec?.name);
    int? positive(Object? value) {
      final number = _toNum(value);
      return number != null && number.isFinite && number > 0
          ? number.toInt()
          : null;
    }

    final sampleRate = positive(mpv['audio-samplerate']) ??
        positive(params['sampleRate']) ??
        positive(codec?.sampleRate);
    final channels = positive(_pickChannels(mpv)) ??
        positive(params['channels']) ??
        positive(codec?.channels);
    final bitRate = positive(mpv['audio-bitrate']) ?? codec?.bitRate;
    final sampleFormat = active?.metadata['sampleFormat'];
    return [
      InfoItem(
          '编解码器', audioCodec == null ? '未知' : _sanitizeCodecName(audioCodec)),
      InfoItem('采样率', sampleRate == null ? '未知' : '$sampleRate Hz'),
      InfoItem('声道', channels == null ? '未知' : _formatChannels(channels)),
      if (sampleFormat != null) InfoItem('采样格式', sampleFormat),
      InfoItem('码率', _formatBitRate(bitRate)),
    ];
  }

  List<InfoItem> _getDanmakuInfo(VideoPlayerState videoState) {
    final tracks = videoState.danmakuTracks;
    final enabledMap = videoState.danmakuTrackEnabled;
    final mergedCount = videoState.danmakuList.length;

    final enabledCount =
        tracks.keys.where((trackId) => enabledMap[trackId] == true).length;

    Map<String, dynamic>? dandanTrack;
    for (final entry in tracks.entries) {
      final source = entry.value['source']?.toString();
      if (entry.key == 'dandanplay' || source == 'dandanplay') {
        dandanTrack = entry.value;
        break;
      }
    }

    final animeTitle = (videoState.animeTitle ?? '').trim();
    final episodeTitle = (videoState.episodeTitle ?? '').trim();
    final matchedTitle = _joinNonEmpty(
      [
        animeTitle.isNotEmpty ? animeTitle : null,
        episodeTitle.isNotEmpty ? episodeTitle : null,
      ],
      sep: ' - ',
    );

    final trackAnimeId = dandanTrack?['animeId']?.toString();
    final trackEpisodeId = dandanTrack?['episodeId']?.toString();

    final animeId = trackAnimeId ??
        (videoState.animeId != null ? videoState.animeId.toString() : null);
    final episodeId = trackEpisodeId ??
        (videoState.episodeId != null ? videoState.episodeId.toString() : null);

    final matchLines = <String>[
      matchedTitle.isNotEmpty ? matchedTitle : '未知',
      if (animeId != null || episodeId != null)
        'animeId=${animeId ?? '-'}, episodeId=${episodeId ?? '-'}',
      if (dandanTrack?['count'] != null) '弹弹play条数: ${dandanTrack!['count']}',
    ];

    return [
      InfoItem(
        '状态',
        tracks.isEmpty ? '未加载' : '已加载 ($enabledCount/${tracks.length}轨道启用)',
        tracks.isNotEmpty,
      ),
      InfoItem('合并条数', '$mergedCount'),
      InfoItem(
        '匹配',
        matchLines.join('\n'),
        (animeId != null && episodeId != null),
      ),
    ];
  }

  List<InfoItem> _getNetworkInfo(VideoPlayerState videoState) {
    final path = videoState.currentVideoPath;
    final info = playbackSourceInfo(path);
    if (info.protocol == null) {
      return [
        InfoItem('类型', info.type),
        InfoItem('文件名', playbackSourceLabel(path, fileNameOnly: true) ?? '未知'),
      ];
    }

    return [
      InfoItem('类型', info.type),
      InfoItem('协议', info.protocol!),
      if (videoState.player.supportsBufferingTelemetry)
        InfoItem('缓冲状态', videoState.isBuffering ? '缓冲中' : '未在缓冲'),
      if (videoState.bufferedPosition > videoState.position.inMilliseconds)
        InfoItem(
            '已缓冲至',
            _formatDuration(
                Duration(milliseconds: videoState.bufferedPosition))),
    ];
  }

  List<InfoItem> _getTranscodeInfo(VideoPlayerState videoState) {
    final session = videoState.currentPlaybackSession;
    final container = session?.transcodingContainer;
    return [
      InfoItem('状态', playbackTranscodeLabel(session),
          session?.isTranscoding == true),
      if (session?.isTranscoding == true &&
          container != null &&
          container.isNotEmpty)
        InfoItem('转码容器', container),
    ];
  }

  bool _isMediaServer(VideoPlayerState videoState) {
    final path = videoState.currentVideoPath;
    return path?.startsWith('jellyfin://') == true ||
        path?.startsWith('emby://') == true;
  }

  String _getStatusText(PlayerStatus status) {
    switch (status) {
      case PlayerStatus.idle:
        return '空闲';
      case PlayerStatus.loading:
        return '加载中';
      case PlayerStatus.recognizing:
        return '识别中';
      case PlayerStatus.ready:
        return '就绪';
      case PlayerStatus.playing:
        return '播放中';
      case PlayerStatus.paused:
        return '已暂停';
      case PlayerStatus.disposed:
        return '已释放';
      case PlayerStatus.error:
        return '错误';
    }
  }

  bool _isStatusActive(PlayerStatus status) {
    return status == PlayerStatus.playing;
  }

  String _formatDuration(Duration duration) {
    final hours = duration.inHours;
    final minutes = duration.inMinutes.remainder(60);
    final seconds = duration.inSeconds.remainder(60);

    if (hours > 0) {
      return '${hours.toString().padLeft(2, '0')}:${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
    } else {
      return '${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
    }
  }

  String _formatChannels(int channels) {
    switch (channels) {
      case 1:
        return '单声道 (1.0)';
      case 2:
        return '立体声 (2.0)';
      case 6:
        return '5.1环绕声';
      case 8:
        return '7.1环绕声';
      default:
        return '$channels 声道';
    }
  }

  // 解析视频编解码器参数字符串
  Map<String, String> _parseVideoCodecParams(String codecString) {
    final Map<String, String> result = {};

    // 解析 VideoCodecParameters(codec: h264, tag: 828601953, profile: 100, level: 50, bitRate: 2701394, 1920x1080, 23.976024627685547fps, format: yuv420p, bFrames:2)
    final RegExp regExp = RegExp(r'(\w+):\s*([^,)]+)');
    final matches = regExp.allMatches(codecString);

    for (final match in matches) {
      final key = match.group(1);
      final value = match.group(2);
      if (key != null && value != null) {
        result[key] = value.trim();
      }
    }

    // 特殊处理分辨率
    final resolutionMatch = RegExp(r'(\d+)x(\d+)').firstMatch(codecString);
    if (resolutionMatch != null) {
      result['resolution'] =
          '${resolutionMatch.group(1)}x${resolutionMatch.group(2)}';
    }

    // 特殊处理帧率
    final fpsMatch = RegExp(r'([\d.]+)fps').firstMatch(codecString);
    if (fpsMatch != null) {
      final fps = double.tryParse(fpsMatch.group(1) ?? '') ?? 0;
      result['fps'] = '${fps.toStringAsFixed(1)} fps';
    }

    // 特殊处理码率
    if (result['bitRate'] != null) {
      final bitRate = int.tryParse(result['bitRate']!) ?? 0;
      if (bitRate > 0) {
        result['bitRate'] = '${(bitRate / 1000000).toStringAsFixed(1)} Mbps';
      }
    }

    return result;
  }
}

class InfoItem {
  final String label;
  final String value;
  final bool isHighlighted;

  InfoItem(this.label, this.value, [this.isHighlighted = false]);
}

// 将 mpv 可能返回的字符串数值安全解析为 num
num? _toNum(dynamic v) {
  if (v == null) return null;
  if (v is num) return v;
  if (v is String) {
    return num.tryParse(v);
  }
  return null;
}

// 规范化文本（去除 null/空串、'(null)' 等）
String? _normalizeText(dynamic v) {
  if (v == null) return null;
  final s = v.toString().trim();
  if (s.isEmpty) return null;
  if (s.toLowerCase() == 'null' || s.toLowerCase() == '(null)') return null;
  return s;
}

// 拼接非空片段
String _joinNonEmpty(List<String?> parts, {String sep = ' '}) {
  final filtered = parts.where((e) => e != null && e.isNotEmpty).cast<String>();
  return filtered.join(sep);
}

// 清理编解码器名称中的 "(null)"
String _sanitizeCodecName(String codec) {
  return codec
      .replaceAll('(null)', '')
      .replaceAll('()', '')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
}

// 从 mpv 属性推断声道：优先数值，其次字符串（stereo/mono/5.1 等）
int? _pickChannels(Map mpvProps) {
  final n = _toNum(mpvProps['audio-channels']);
  if (n != null && n > 0) return n.toInt();
  final s = _normalizeText(mpvProps['audio-params/channel-layout']) ??
      _normalizeText(mpvProps['audio-channel-layout']) ??
      _normalizeText(mpvProps['audio-params/format']);
  if (s != null) {
    final lower = s.toLowerCase();
    if (lower.contains('mono') || lower == '1.0') return 1;
    if (lower.contains('stereo') || lower == '2.0') return 2;
    if (lower.contains('5.1') || lower.contains('5_1')) return 6;
    if (lower.contains('7.1') || lower.contains('7_1')) return 8;
    final m = RegExp(r'^(\d+)\.(\d+)$').firstMatch(lower);
    if (m != null) {
      final base = int.tryParse(m.group(1) ?? '0') ?? 0;
      final lfe = int.tryParse(m.group(2) ?? '0') ?? 0;
      final total = base + lfe;
      if (total > 0) return total;
    }
  }
  return null;
}
