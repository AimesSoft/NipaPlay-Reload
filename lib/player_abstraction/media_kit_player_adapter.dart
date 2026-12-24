import 'dart:async';
import 'dart:convert';
import 'dart:math' show pow;
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';
import 'package:flutter/scheduler.dart'; // 导入TickerProvider
import 'package:nipaplay/utils/subtitle_font_loader.dart';
import 'package:nipaplay/utils/subtitle_file_utils.dart';
import 'package:nipaplay/utils/platform_utils.dart';
import 'package:nipaplay/utils/player_kernel_manager.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import './abstract_player.dart';
import './player_enums.dart';
import './player_data_models.dart';
import './subtitle_track_selection.dart';
import '../utils/subtitle_language_utils.dart';

/// Read only the mpv dimensions needed to size the video surface. The full
/// diagnostics include tracks, HDR and dozens of unrelated native properties.
Future<PlayerVideoDimensions?> readMediaKitVideoDimensions(
  Future<String?> Function(String) read, {
  int? fallbackWidth,
  int? fallbackHeight,
}) async {
  Future<int?> first(List<String> keys, [int? fallback]) async {
    for (final key in keys) {
      final value = num.tryParse(await read(key) ?? '');
      if (value != null && value.isFinite && value >= 1) return value.round();
    }
    return fallback != null && fallback > 0 ? fallback : null;
  }

  final width = await first(const ['video-params/w'], fallbackWidth);
  final height = await first(const ['video-params/h'], fallbackHeight);
  if (width == null || height == null) return null;
  return (
    width: width,
    height: height,
    displayWidth:
        await first(const ['dwidth', 'video-out-params/w', 'video-params/dw']),
    displayHeight:
        await first(const ['dheight', 'video-out-params/h', 'video-params/dh']),
  );
}

@visibleForTesting
void applyMediaKitUserAgentProperty(
  void Function(String key, String value) setter,
  String userAgent,
) {
  setter('user-agent', userAgent);
}

@visibleForTesting
void applyMediaKitNetworkOptions(
  void Function(String key, String value) setter, {
  required String userAgent,
  String httpProxy = '',
}) {
  if (userAgent.isNotEmpty) setter('user-agent', userAgent);
  if (httpProxy.isNotEmpty) setter('http-proxy', httpProxy);
}

@visibleForTesting
bool isRetryableMediaKitLoadError(String message) {
  final error = message.toLowerCase();
  if (error.contains('401') ||
      error.contains('403') ||
      error.contains('unauthorized') ||
      error.contains('forbidden') ||
      error.contains('404') ||
      error.contains('not found') ||
      error.contains('unsupported') ||
      error.contains('codec') ||
      error.contains('format')) {
    return false;
  }
  return error.contains('network') ||
      error.contains('connection') ||
      error.contains('timeout') ||
      error.contains('timed out') ||
      error.contains('eof') ||
      error.contains('no data') ||
      error.contains('failed to open') ||
      error.contains('cannot open');
}

/// MediaKit播放器适配器
class MediaKitPlayerAdapter
    implements AbstractPlayer, MediaLoadAwarePlayer, AsyncDisposablePlayer,
        AsyncSeekPlayer,
        ExternalAudioPlayer,
        AsyncStopPlayer,
        BufferingAwarePlayer,
        PlatformVideoSurfaceTarget,
        TickerProvider {
  static bool _disableMpvLogs = false;
  static int? _cachedMacosMajor;
  static bool _macOSNativeVideoPreference = false;
  final String? _androidAudioOutput;
  final String _httpProxy;

  /// Next's session driver owns the tracks, the clock and the lifetime: the
  /// adapter picks no track of its own.
  final bool _sessionOwned;
  static const int _defaultBufferSize = 32 * 1024 * 1024;
  static const String _hdrValidationFlag = 'NIPAPLAY_MACOS_HDR_VALIDATE';
  static const String _windowsHdrValidationFlag =
      'NIPAPLAY_WINDOWS_HDR_VALIDATE';
  static const MethodChannel _macOSNativeVideoChannel =
      MethodChannel('nipaplay/macos_native_video');
  static const MethodChannel _windowsNativeVideoChannel =
      MethodChannel('nipaplay/windows_native_video');

  static MethodChannel get _platformNativeVideoChannel => Platform.isWindows
      ? _windowsNativeVideoChannel
      : _macOSNativeVideoChannel;

  static void setMpvLogLevelNone() {
    _disableMpvLogs = true;
  }

  static bool shouldUseDefaultQuietMpvLogs() {
    return !_shouldEnableMpvDiagnostics();
  }

  static void setMacOSNativeVideoPreference(bool enabled) {
    _macOSNativeVideoPreference = enabled;
  }

  static bool _envFlagEnabled(String name) {
    final value = Platform.environment[name];
    if (value == null) {
      return false;
    }
    switch (value.trim().toLowerCase()) {
      case '1':
      case 'true':
      case 'yes':
      case 'on':
        return true;
      default:
        return false;
    }
  }

  static String? _envString(String name) {
    final value = Platform.environment[name]?.trim();
    if (value == null || value.isEmpty) {
      return null;
    }
    return value;
  }

  static bool _shouldEnableMpvDiagnostics() {
    return _envFlagEnabled('NIPAPLAY_ENABLE_MPV_LOGS') ||
        _envFlagEnabled(_hdrValidationFlag) ||
        _envFlagEnabled(_windowsHdrValidationFlag) ||
        _envString('NIPAPLAY_MPV_LOG_FILE') != null ||
        _envString('NIPAPLAY_MPV_MSG_LEVEL') != null ||
        _envString('NIPAPLAY_MPV_LOG_LEVEL') != null;
  }

  static bool _shouldUsePlatformHdrOutputPath() {
    if (Platform.isMacOS) {
      return !_envFlagEnabled('NIPAPLAY_DISABLE_MACOS_HDR') &&
          (_envFlagEnabled(_hdrValidationFlag) ||
              _shouldUsePlatformNativeVideoSurface());
    }
    if (Platform.isWindows) {
      return !_envFlagEnabled('NIPAPLAY_DISABLE_WINDOWS_HDR') &&
          (_envFlagEnabled(_windowsHdrValidationFlag) ||
              _shouldUsePlatformNativeVideoSurface());
    }
    return false;
  }

  static MPVLogLevel _resolveMpvLogLevel() {
    switch (_envString('NIPAPLAY_MPV_LOG_LEVEL')?.toLowerCase()) {
      case 'trace':
        return MPVLogLevel.trace;
      case 'debug':
        return MPVLogLevel.debug;
      case 'v':
      case 'verbose':
        return MPVLogLevel.v;
      case 'info':
        return MPVLogLevel.info;
      case 'warn':
      case 'warning':
        return MPVLogLevel.warn;
      case 'error':
        return MPVLogLevel.error;
      default:
        return _shouldEnableMpvDiagnostics()
            ? MPVLogLevel.debug
            : MPVLogLevel.debug;
    }
  }

  static String? _resolveHardwareDecodingOverride({
    bool allowAutomaticMacOSHdrOverride = true,
  }) {
    final env = _envString('NIPAPLAY_MPV_HWDEC');
    if (env != null) {
      return env;
    }
    if (allowAutomaticMacOSHdrOverride && _shouldUsePlatformHdrOutputPath()) {
      if (Platform.isWindows) {
        return 'd3d11va,dxva2,auto';
      }
      return 'videotoolbox,auto';
    }
    return null;
  }

  static int? _resolveMacosMajorVersion() {
    if (_cachedMacosMajor != null) {
      return _cachedMacosMajor;
    }
    if (!Platform.isMacOS) {
      return null;
    }
    final version = Platform.operatingSystemVersion;
    final versionMatch = RegExp(r'Version\s+(\d+)').firstMatch(version) ??
        RegExp(r'macOS\s+(\d+)').firstMatch(version);
    if (versionMatch != null) {
      _cachedMacosMajor = int.tryParse(versionMatch.group(1)!);
      return _cachedMacosMajor;
    }
    final firstNumber = RegExp(r'(\d+)').firstMatch(version);
    if (firstNumber == null) {
      return null;
    }
    final major = int.tryParse(firstNumber.group(1)!);
    if (major == null) {
      return null;
    }
    if (major >= 20 && major <= 30) {
      // Darwin 20 -> macOS 11, Darwin 23 -> macOS 14
      _cachedMacosMajor = major - 9;
      return _cachedMacosMajor;
    }
    _cachedMacosMajor = major;
    return _cachedMacosMajor;
  }

  static bool _shouldDisableHardwareAcceleration() {
    if (!Platform.isMacOS) {
      return false;
    }
    final env = Platform.environment['NIPAPLAY_DISABLE_HWACCEL'];
    if (env != null) {
      final normalized = env.toLowerCase();
      if (normalized == '1' || normalized == 'true' || normalized == 'yes') {
        return true;
      }
    }
    final major = _resolveMacosMajorVersion();
    if (major != null && major < 14) {
      return true;
    }
    return false;
  }

  static bool _shouldUsePlatformNativeVideoSurface() {
    if (!Platform.isMacOS && !Platform.isWindows) {
      return false;
    }
    if (Platform.isMacOS &&
        _envFlagEnabled('NIPAPLAY_DISABLE_MACOS_NATIVE_VIDEO')) {
      return false;
    }
    if (Platform.isWindows &&
        (_envFlagEnabled('NIPAPLAY_DISABLE_WINDOWS_NATIVE_VIDEO') ||
            _envFlagEnabled('NIPAPLAY_DISABLE_WINDOWS_HDR'))) {
      return false;
    }
    if (Platform.isMacOS &&
        _envFlagEnabled('NIPAPLAY_ENABLE_MACOS_NATIVE_VIDEO')) {
      return true;
    }
    if (Platform.isWindows &&
        _envFlagEnabled('NIPAPLAY_ENABLE_WINDOWS_NATIVE_VIDEO')) {
      return true;
    }
    if (_envFlagEnabled(_hdrValidationFlag) ||
        _envFlagEnabled(_windowsHdrValidationFlag)) {
      return true;
    }
    return _macOSNativeVideoPreference;
  }

  final Player _player;
  double _requestedVolume = 1.0;
  VideoController? _controller;
  final ValueNotifier<int?> _textureIdNotifier = ValueNotifier<int?>(null);
  final GlobalKey _repaintBoundaryKey = GlobalKey();
  bool _textureIdListenerAttached = false;

  String _currentMedia = '';
  PlayerMediaInfo _mediaInfo = PlayerMediaInfo(duration: 0);
  PlayerPlaybackState _state = PlayerPlaybackState.stopped;
  Future<void>? _pendingStop;
  bool _stopRequested = false;
  final ValueNotifier<bool> _buffering = ValueNotifier<bool>(false);
  final _eventSubscriptions = <StreamSubscription<Object?>>[];
  Timer? _dimensionFallback;
  Timer? _aspectSetup;

  @override
  ValueListenable<bool> get buffering => _buffering;
  Stream<Duration> get durationChanges => _player.stream.duration;
  final _activeSubtitleTracks = ValueNotifier<List<int>>(const []);
  Listenable get subtitleTrackChanges => _activeSubtitleTracks;
  bool _subtitleSelectionRequested = false;
  String? _activeAudioId;
  String? _pendingAudioId;
  int _audioSelection = 0;
  final _audioTrackVersion = ValueNotifier<int>(0);
  @override
  Listenable get audioTrackChanges => _audioTrackVersion;

  String? _lastKnownActiveSubtitleId;
  bool _isDisposed = false;
  final Set<String> _callsAfterTeardown = {};
  // MKV 章节列表是否已成功获取过（用于 _refreshChapters 去重，避免 duration
  // stream 每次触发都重复 getProperty chapter-list）。切集时在 _openMainMedia
  // 重置为 false。
  bool _chaptersFetched = false;
  int? _chapterReadGeneration;
  // 章节列表获取重试计数（P3 修复：网络流媒体 duration 可能先于 chapter-list
  // 就绪，首次探测 chapter-list/count 返回空表示未就绪时延迟重试，避免
  // _chaptersFetched 被无条件置 true 导致章节永久为空无重试机会）。
  // 切集时在 _openMainMedia 重置为 0。
  int _chapterRetryCount = 0;
  static const int _maxChapterRetries = 3;
  Timer? _chapterRetryTimer;

  // Jellyfin流媒体重试
  int _jellyfinRetryCount = 0;
  static const int _maxJellyfinRetries = 3;
  Timer? _jellyfinRetryTimer;
  String? _lastJellyfinMediaPath;

  // 时间插值器相关字段
  Ticker? _ticker;
  Duration _interpolatedPosition = Duration.zero;
  Duration _lastActualPosition = Duration.zero;

  /// 高精度时钟戳（微秒），用于播放位置插值的 delta 计算。
  /// 使用 microsecond 精度替代原来的 millisecond 精度，
  /// 消除 Windows 平台上时钟粒度过粗（~15.6ms）导致的位置跳变。
  int _lastPositionTimestampUs = 0;

  final Map<PlayerMediaType, List<String>> _decoders = {
    PlayerMediaType.video: [],
    PlayerMediaType.audio: [],
    PlayerMediaType.subtitle: [],
    PlayerMediaType.unknown: [],
  };
  final Map<String, String> _properties = {};

  // 外部音频文件路径（如MKA），在播放器就绪后通过audio-add命令加载
  String? _pendingExternalAudioFile;
  // 标记_pendingExternalAudioFile是否由当前视频的setMedia(audio)刚设置
  bool _pendingExternalAudioIsFresh = false;
  int _externalAudioRequest = 0;
  // 媒体加载代数计数器，用于作废旧的外挂音频延迟加载操作
  int _mediaLoadGeneration = 0;
  Completer<bool> _mediaReadyCompleter = Completer<bool>();
  Completer<void>? _pendingTimeline;
  ({int from, bool forward, Completer<int?> done})? _pendingFrame;
  ({int target, Completer<void> done})? _pausedSeek;
  Completer<void>? _waitingForPicture;
  bool _mediaReady = false;
  bool _hasReceivedRealPosition = false;
  bool _mediaLoadFailed = false;
  bool _mediaLoadErrorRetryable = false;
  int _mediaLoadRetryCount = 0;
  String? _mediaLoadError;
  Media? _lastPreparedMainMedia;

  // 添加播放速度状态变量
  double _playbackRate = 1.0;

  // 标记是否需要在 AO 就绪后重新同步音量。
  // 在 Windows 上，WASAPI AO 可能在首次播放开始时才完全就绪，
  // 导致此前下发的音量未生效。此标志在 setMedia 时置 true，
  // 在首次 playing 事件触发后执行音量同步并置 false。
  bool _volumeResyncNeeded = false;
  final bool _mpvDiagnosticsEnabled;
  final bool _enableHardwareAcceleration;
  final bool _prefersPlatformVideoSurface;
  static const int _windowHostedPlatformSurfaceId = -1;
  int? _attachedPlatformViewId;
  int? _attachedPlatformViewHandle;
  int? _attachedPlatformWindowHandle;
  Future<void>? _platformVideoSurfaceDetachFuture;
  int _platformVideoSurfaceBindingGeneration = 0;
  Media? _pendingPlatformMedia;
  bool _platformVideoSurfaceAvailable = true;

  MediaKitPlayerAdapter({
    bool sessionOwned = false,
    int? bufferSize,
    String? androidAudioOutput,
    String? httpProxy,
  })  : _sessionOwned = sessionOwned,
        _mpvDiagnosticsEnabled = _shouldEnableMpvDiagnostics(),
        _enableHardwareAcceleration = !_shouldDisableHardwareAcceleration(),
        _prefersPlatformVideoSurface = _shouldUsePlatformNativeVideoSurface(),
        _androidAudioOutput = androidAudioOutput,
        _httpProxy = (httpProxy ?? '').trim(),
        _player = Player(
          configuration: PlayerConfiguration(
            libass: true,
            libassAndroidFont: defaultTargetPlatform == TargetPlatform.android
                ? 'assets/subfont.ttf'
                : null,
            libassAndroidFontName:
                defaultTargetPlatform == TargetPlatform.android
                    ? 'Droid Sans Fallback'
                    : null,
            bufferSize: bufferSize ?? _defaultBufferSize,
            logLevel:
                _disableMpvLogs ? MPVLogLevel.error : _resolveMpvLogLevel(),
          ),
        ) {
    _applyMpvLogLevelOverride();
    _applyPlatformHdrOutputOptions();
    _applyMpvDiagnosticOptions();
    _applyAndroidAudioOutput();
    applyMediaKitNetworkOptions(
      _setMpvPropertyOption,
      userAgent: '',
      httpProxy: _httpProxy,
    );
    _bootstrapPlatformVideoSurface();
    if (!_prefersPlatformVideoSurface) {
      _controller = VideoController(
        _player,
        configuration: VideoControllerConfiguration(
          enableHardwareAcceleration: _enableHardwareAcceleration,
        ),
      );
    }
    _initializeHardwareDecoding();
    _initializeCodecs();
    unawaited(_setupSubtitleFonts());
    _controller?.waitUntilFirstFrameRendered.then((_) {
      _updateTextureIdFromController();
    });
    _addEventListeners();
    if (!sessionOwned) {
      _setupDefaultTrackSelectionBehavior();
      _initializeTicker();
    }
    if (_prefersPlatformVideoSurface) {
      _logPlatformVideoSurface(
        'enabled platform=${Platform.operatingSystem} '
        'hardwareAcceleration=$_enableHardwareAcceleration '
        'mpvDiagnostics=$_mpvDiagnosticsEnabled',
      );
    }
  }

  /// Native event streams for Next's session driver; the position is taken
  /// from them there, not interpolated here.
  Player get sessionPlayer => _player;

  Duration? _sessionStart;

  /// Opens [path] as Classic does, at [start]. The media opens paused, and
  /// once mpv has its length [waitUntilMediaReady] answers. With a native
  /// video surface the open waits for that surface to attach, as Classic's.
  void openForSession(String path, Duration start) {
    if (_isDisposed) throw StateError('The mpv instance is disposed.');
    _sessionStart = start > Duration.zero ? start : null;
    setMedia(path, PlayerMediaType.video);
  }

  Future<void> seekForSession(Duration target) {
    _beginSeek(target.inMilliseconds);
    return _player.seek(target);
  }

  /// Turns tracks on and returns once mpv has taken the request. [audio] and
  /// [subtitles] index [mediaInfo]'s lists; an empty [subtitles] turns the
  /// subtitle off.
  Future<void> selectTracksForSession(
      {int? audio, List<int>? subtitles}) async {
    if (_isDisposed) return;
    if (audio != null) {
      final infos = _mediaInfo.audio ?? const <PlayerAudioStreamInfo>[];
      if (audio >= 0 && audio < infos.length) {
        final id = infos[audio].metadata['id'];
        final track =
            _player.state.tracks.audio.where((t) => t.id == id).firstOrNull;
        if (track != null) {
          await _player.setAudioTrack(track);
          _activeAudioId = track.id;
        }
      }
    }
    if (subtitles != null) {
      final infos = _mediaInfo.subtitle ?? const <PlayerSubtitleStreamInfo>[];
      final index = subtitles.firstOrNull;
      if (index == null) {
        await _player.setSubtitleTrack(SubtitleTrack.no());
        if (!_isDisposed && activeSubtitleTracks.isNotEmpty) {
          _activeSubtitleTracks.value = const [];
        }
      } else if (index >= 0 && index < infos.length) {
        final id = infos[index].metadata['id'];
        final track =
            _player.state.tracks.subtitle.where((t) => t.id == id).firstOrNull;
        if (track != null) {
          await _player.setSubtitleTrack(track);
          if (!_isDisposed && !listEquals(activeSubtitleTracks, [index])) {
            _activeSubtitleTracks.value = List.unmodifiable([index]);
          }
        }
      }
    }
  }

  /// Mounts the subtitle file at [path] and turns it on; returns once mpv
  /// lists it, or after two seconds.
  Future<void> mountSubtitleForSession(String path) async {
    if (_isDisposed) return;
    int external(Tracks tracks) =>
        tracks.subtitle.where((t) => t.isExternal).length;
    final before = external(_player.state.tracks);
    final listed = _player.stream.tracks
        .firstWhere((tracks) => external(tracks) > before)
        .timeout(const Duration(seconds: 2), onTimeout: () => _player.state.tracks);
    await _player.setSubtitleTrack(
        SubtitleTrack.uri(normalizeExternalSubtitleTrackUri(path)));
    await listed;
  }

  /// An adapter over [player] that only listens to its streams: no video
  /// output, options or ticker.
  @visibleForTesting
  MediaKitPlayerAdapter.withPlayer(Player player)
      : _sessionOwned = false,
        _mpvDiagnosticsEnabled = false,
        _enableHardwareAcceleration = true,
        _prefersPlatformVideoSurface = false,
        _androidAudioOutput = null,
        _httpProxy = '',
        _player = player {
    _addEventListeners();
  }

  void _applyMpvLogLevelOverride() {
    if (!_disableMpvLogs) {
      return;
    }
    try {
      unawaited(
        (_player.platform as dynamic).setProperty('msg-level', 'all=no'),
      );
    } catch (e) {
      debugPrint('MediaKit: 设置MPV日志级别为none失败: $e');
    }
  }

  void _applyAndroidAudioOutput() {
    final audioOutput = _androidAudioOutput;
    if (audioOutput == null ||
        defaultTargetPlatform != TargetPlatform.android) {
      return;
    }
    _setMpvPropertyOption('ao', audioOutput);
    debugPrint('MediaKit: Android 音频后端设置为 $audioOutput');
  }

  void _applyMpvDiagnosticOptions() {
    if (!_mpvDiagnosticsEnabled) {
      return;
    }

    final defaultMsgLevel = (_envFlagEnabled(_hdrValidationFlag) ||
            _envFlagEnabled(_windowsHdrValidationFlag))
        ? 'all=warn,cplayer=debug,vd=debug,vf=v,vo=debug,vo/gpu-next=v,gpu=v,mac=v,cocoacb=v,ffmpeg=warn,ffmpeg/demuxer=warn,lavf=warn,demux=warn,file=warn,playlist=warn'
        : 'all=debug';

    final options = <String, String>{
      if (_envString('NIPAPLAY_MPV_LOG_FILE') case final logFile?)
        'log-file': logFile,
      'msg-level': _envString('NIPAPLAY_MPV_MSG_LEVEL') ?? defaultMsgLevel,
      if (Platform.isMacOS &&
          !_prefersPlatformVideoSurface &&
          _envFlagEnabled(_hdrValidationFlag)) ...{
        'gpu-api': _envString('NIPAPLAY_MPV_GPU_API') ?? 'vulkan',
        'gpu-context': _envString('NIPAPLAY_MPV_GPU_CONTEXT') ?? 'macvk',
        'target-colorspace-hint':
            _envString('NIPAPLAY_MPV_TARGET_COLORSPACE_HINT') ?? 'yes',
        'target-colorspace-hint-mode':
            _envString('NIPAPLAY_MPV_TARGET_COLORSPACE_HINT_MODE') ?? 'source',
        'hdr-compute-peak':
            _envString('NIPAPLAY_MPV_HDR_COMPUTE_PEAK') ?? 'auto',
      },
    };

    for (final entry in options.entries) {
      _setMpvPropertyOption(entry.key, entry.value, log: true);
    }
  }

  void _applyPlatformHdrOutputOptions() {
    if (!_shouldUsePlatformHdrOutputPath()) {
      return;
    }

    final Map<String, String> options;
    if (Platform.isWindows) {
      options = _prefersPlatformVideoSurface
          ? <String, String>{
              'hdr-compute-peak':
                  _envString('NIPAPLAY_MPV_HDR_COMPUTE_PEAK') ?? 'auto',
            }
          : <String, String>{
              'vo': _envString('NIPAPLAY_MPV_VO') ?? 'gpu-next',
              'gpu-api': _envString('NIPAPLAY_MPV_GPU_API') ?? 'd3d11',
              'gpu-context': _envString('NIPAPLAY_MPV_GPU_CONTEXT') ?? 'd3d11',
              'd3d11-output-mode':
                  _envString('NIPAPLAY_MPV_D3D11_OUTPUT_MODE') ?? 'window',
              'd3d11-output-format':
                  _envString('NIPAPLAY_MPV_D3D11_OUTPUT_FORMAT') ?? 'auto',
              'd3d11-output-csp':
                  _envString('NIPAPLAY_MPV_D3D11_OUTPUT_CSP') ?? 'auto',
              'target-colorspace-hint':
                  _envString('NIPAPLAY_MPV_TARGET_COLORSPACE_HINT') ?? 'auto',
              'target-colorspace-hint-mode':
                  _envString('NIPAPLAY_MPV_TARGET_COLORSPACE_HINT_MODE') ??
                      'target',
              'hdr-compute-peak':
                  _envString('NIPAPLAY_MPV_HDR_COMPUTE_PEAK') ?? 'auto',
            };
    } else {
      options = _prefersPlatformVideoSurface
          ? <String, String>{
              'hdr-compute-peak':
                  _envString('NIPAPLAY_MPV_HDR_COMPUTE_PEAK') ?? 'auto',
            }
          : <String, String>{
              'gpu-api': _envString('NIPAPLAY_MPV_GPU_API') ?? 'vulkan',
              'gpu-context': _envString('NIPAPLAY_MPV_GPU_CONTEXT') ?? 'macvk',
              'target-colorspace-hint':
                  _envString('NIPAPLAY_MPV_TARGET_COLORSPACE_HINT') ?? 'yes',
              'target-colorspace-hint-mode':
                  _envString('NIPAPLAY_MPV_TARGET_COLORSPACE_HINT_MODE') ??
                      'source',
              'hdr-compute-peak':
                  _envString('NIPAPLAY_MPV_HDR_COMPUTE_PEAK') ?? 'auto',
            };
    }

    for (final entry in options.entries) {
      _setMpvPropertyOption(entry.key, entry.value,
          log: _mpvDiagnosticsEnabled);
    }
  }

  void _bootstrapPlatformVideoSurface() {
    if (!_prefersPlatformVideoSurface) {
      return;
    }

    _setMpvPropertyOption('vo', 'libmpv', log: _mpvDiagnosticsEnabled);
    _setMpvPropertyOption('wid', '0', log: _mpvDiagnosticsEnabled);
    _setMpvPropertyOption('force-window', 'no', log: _mpvDiagnosticsEnabled);
    _setMpvPropertyOption('gpu-hwdec-interop', 'auto',
        log: _mpvDiagnosticsEnabled);
  }

  bool get _usesPlatformVideoSurface =>
      _prefersPlatformVideoSurface && _platformVideoSurfaceAvailable;

  void _setMpvPropertyOption(
    String name,
    String value, {
    bool log = false,
  }) {
    _properties[name] = value;
    try {
      final dynamic platform = _player.platform;
      platform?.setProperty?.call(name, value);
      if (log) {
        debugPrint('MediaKit HDR诊断: mpv $name=$value');
      }
    } catch (e) {
      if (log) {
        debugPrint('MediaKit HDR诊断: 设置 mpv $name 失败: $e');
      }
    }
  }

  Future<void> _setMpvRuntimeProperty(
    dynamic platform,
    String name,
    String value,
  ) async {
    _properties[name] = value;
    await platform.setProperty?.call(name, value);
  }

  Future<void> _applyWindowsTextureFallbackOptions() async {
    if (!Platform.isWindows) {
      return;
    }

    final options = <String, String>{
      'vo': _envString('NIPAPLAY_MPV_VO') ?? 'gpu-next',
      'gpu-api': _envString('NIPAPLAY_MPV_GPU_API') ?? 'd3d11',
      'gpu-context': _envString('NIPAPLAY_MPV_GPU_CONTEXT') ?? 'd3d11',
      'force-window': 'no',
      'wid': '-1',
      'd3d11-output-mode':
          _envString('NIPAPLAY_MPV_D3D11_OUTPUT_MODE') ?? 'window',
      'd3d11-output-format':
          _envString('NIPAPLAY_MPV_D3D11_OUTPUT_FORMAT') ?? 'auto',
      'd3d11-output-csp': _envString('NIPAPLAY_MPV_D3D11_OUTPUT_CSP') ?? 'auto',
      'target-colorspace-hint':
          _envString('NIPAPLAY_MPV_TARGET_COLORSPACE_HINT') ?? 'auto',
      'target-colorspace-hint-mode':
          _envString('NIPAPLAY_MPV_TARGET_COLORSPACE_HINT_MODE') ?? 'target',
      'hdr-compute-peak': _envString('NIPAPLAY_MPV_HDR_COMPUTE_PEAK') ?? 'auto',
    };

    final dynamic platform = _player.platform;
    for (final entry in options.entries) {
      if (platform != null) {
        await _setMpvRuntimeProperty(platform, entry.key, entry.value);
      } else {
        _properties[entry.key] = entry.value;
      }
    }
    _properties.remove('vid');
  }

  Future<void> _activateTextureVideoFallback(String reason) async {
    if (!_prefersPlatformVideoSurface ||
        !_platformVideoSurfaceAvailable ||
        _isDisposed) {
      return;
    }

    _platformVideoSurfaceAvailable = false;
    _attachedPlatformViewId = null;
    _attachedPlatformViewHandle = null;
    _attachedPlatformWindowHandle = null;
    _platformVideoSurfaceBindingGeneration += 1;
    final pendingMedia = _pendingPlatformMedia;
    _pendingPlatformMedia = null;

    _logPlatformVideoSurface(
      'outputMode=flutter-texture fallback to Flutter texture video surface: '
      '$reason',
    );
    await _applyWindowsTextureFallbackOptions();

    if (_controller == null) {
      _controller = VideoController(
        _player,
        configuration: VideoControllerConfiguration(
          enableHardwareAcceleration: _enableHardwareAcceleration,
        ),
      );
      _controller?.waitUntilFirstFrameRendered.then((_) {
        _updateTextureIdFromController();
      });
    }
    await updateTexture();

    if (pendingMedia != null && !_isDisposed) {
      _openMainMedia(_mediaWithCurrentOptions(pendingMedia));
    }
  }

  bool _isWindowsNativeVideoFallbackError(PlatformException error) {
    if (!Platform.isWindows) {
      return false;
    }
    switch (error.code) {
      case 'NATIVE_SURFACE_UNAVAILABLE':
      case 'WINDOW_CREATE_FAILED':
      case 'RENDERER_CREATE_FAILED':
        return true;
    }
    return false;
  }

  Future<Map<String, dynamic>?> _requestWindowsNativeVideoHandlesWithRetry({
    required int viewId,
    required int requestGeneration,
  }) async {
    const retryDelays = <Duration>[
      Duration.zero,
      Duration(milliseconds: 16),
      Duration(milliseconds: 50),
      Duration(milliseconds: 100),
      Duration(milliseconds: 200),
      Duration(milliseconds: 400),
      Duration(milliseconds: 800),
    ];

    PlatformException? lastSurfaceError;
    for (var attempt = 0; attempt < retryDelays.length; attempt += 1) {
      final delay = retryDelays[attempt];
      if (delay.inMicroseconds > 0) {
        await Future<void>.delayed(delay);
      }
      if (_isDisposed ||
          requestGeneration != _platformVideoSurfaceBindingGeneration ||
          !_usesPlatformVideoSurface) {
        _logPlatformVideoSurface(
          'windows native getViewHandles cancelled attempt=${attempt + 1} '
          'disposed=$_isDisposed requestGeneration=$requestGeneration '
          'currentGeneration=$_platformVideoSurfaceBindingGeneration '
          'available=$_platformVideoSurfaceAvailable',
        );
        return null;
      }

      try {
        final handles =
            await _platformNativeVideoChannel.invokeMapMethod<String, dynamic>(
          'getViewHandles',
          <String, dynamic>{'viewId': viewId},
        );
        _logPlatformVideoSurface(
          'outputMode=windows-native getViewHandles ready '
          'attempt=${attempt + 1}/${retryDelays.length} result=$handles',
        );
        return handles;
      } on PlatformException catch (e) {
        if (e.code != 'NATIVE_SURFACE_UNAVAILABLE') {
          if (_isWindowsNativeVideoFallbackError(e)) {
            if (requestGeneration == _platformVideoSurfaceBindingGeneration &&
                _usesPlatformVideoSurface &&
                !_isDisposed) {
              await _activateTextureVideoFallback(e.message ?? e.code);
            }
            return null;
          }
          rethrow;
        }
        lastSurfaceError = e;
        _logPlatformVideoSurface(
          'windows native getViewHandles pending '
          'attempt=${attempt + 1}/${retryDelays.length}: '
          '${e.message ?? e.code}',
        );
        unawaited(
          _dumpPlatformNativeVideoDiagnostics(
            'getViewHandles-pending-${attempt + 1}',
          ),
        );
      }
    }

    if (requestGeneration == _platformVideoSurfaceBindingGeneration &&
        _usesPlatformVideoSurface &&
        !_isDisposed) {
      await _activateTextureVideoFallback(
        lastSurfaceError?.message ??
            lastSurfaceError?.code ??
            'Windows native video surface did not become ready',
      );
    }
    return null;
  }

  Map<String, dynamic> _buildMediaOptions() {
    final options = <String, dynamic>{};
    _properties.forEach((key, value) {
      options[key] = value;
    });

    if (_usesPlatformVideoSurface && Platform.isWindows) {
      options['vo'] = 'libmpv';
      options['wid'] = '0';
      options['force-window'] = 'no';
      options['gpu-hwdec-interop'] = 'auto';
      options['vid'] = 'auto';
      options.remove('gpu-api');
      options.remove('gpu-context');
      options.remove('d3d11-output-mode');
      options.remove('d3d11-output-format');
      options.remove('d3d11-output-csp');
      options.remove('target-colorspace-hint');
      options.remove('target-colorspace-hint-mode');
    }

    return options;
  }

  Media _mediaWithCurrentOptions(Media media) {
    final options = _buildMediaOptions();
    return Media(
      media.uri,
      extras: options,
      httpHeaders: media.httpHeaders,
      start: media.start,
      end: media.end,
    );
  }

  void _logPlatformVideoSurface(String message) {
    if (!_prefersPlatformVideoSurface) {
      return;
    }
    if (Platform.isWindows ||
        _mpvDiagnosticsEnabled ||
        _envFlagEnabled('NIPAPLAY_MACOS_HDR_EXIT_TRACE') ||
        _envFlagEnabled('NIPAPLAY_WINDOWS_HDR_EXIT_TRACE')) {
      debugPrint('[NativeVideoSurface][Adapter] $message');
    }
  }

  Future<void> _dumpPlatformNativeVideoDiagnostics(String phase) async {
    if (!_prefersPlatformVideoSurface ||
        _isDisposed ||
        (!Platform.isWindows && !Platform.isMacOS)) {
      return;
    }
    if (!Platform.isWindows &&
        !_mpvDiagnosticsEnabled &&
        !_envFlagEnabled('NIPAPLAY_MACOS_HDR_EXIT_TRACE')) {
      return;
    }

    final viewId = _attachedPlatformViewId ?? _windowHostedPlatformSurfaceId;
    try {
      final diagnostics =
          await _platformNativeVideoChannel.invokeMapMethod<String, dynamic>(
        'getViewDiagnostics',
        <String, dynamic>{'viewId': viewId},
      );
      _logPlatformVideoSurface('diagnostics[$phase] $diagnostics');
    } catch (e) {
      _logPlatformVideoSurface('diagnostics[$phase] failed: $e');
    }
  }

  Future<void> _dumpPlatformMpvVideoDiagnostics(String phase) async {
    if (!_prefersPlatformVideoSurface || _isDisposed) {
      return;
    }
    if (!Platform.isWindows &&
        !_mpvDiagnosticsEnabled &&
        !_envFlagEnabled('NIPAPLAY_MACOS_HDR_EXIT_TRACE')) {
      return;
    }

    final dynamic platform = _player.platform;
    if (platform == null) {
      return;
    }

    Future<dynamic> readProperty(String name) async {
      try {
        final value = platform.getProperty?.call(name);
        return value is Future ? await value : value;
      } catch (_) {
        return null;
      }
    }

    final properties = <String, dynamic>{};
    for (final name in <String>[
      'vid',
      'current-vo',
      'vo-configured',
      'vo',
      'wid',
      'force-window',
      'gpu-api',
      'gpu-context',
      'd3d11-output-mode',
      'd3d11-output-format',
      'video-codec',
      'hwdec-current',
      'dwidth',
      'dheight',
      'video-params/w',
      'video-params/h',
      'video-out-params/w',
      'video-out-params/h',
    ]) {
      properties[name] = await readProperty(name);
    }
    properties.removeWhere((_, value) => value == null);
    _logPlatformVideoSurface('mpv diagnostics[$phase] $properties');
  }

  static int? _intFromNativeValue(dynamic value) {
    if (value is int) {
      return value;
    }
    if (value is double) {
      return value.toInt();
    }
    if (value is String) {
      return int.tryParse(value);
    }
    return null;
  }

  void _initializeHardwareDecoding() {
    try {
      final hwdecOverride = _resolveHardwareDecodingOverride(
        allowAutomaticMacOSHdrOverride: _enableHardwareAcceleration,
      );
      if (hwdecOverride != null) {
        (_player.platform as dynamic)?.setProperty('hwdec', hwdecOverride);
        _properties['hwdec'] = hwdecOverride;
        debugPrint('MediaKit HDR诊断: mpv hwdec=$hwdecOverride');
        return;
      }
      if (!_enableHardwareAcceleration) {
        (_player.platform as dynamic)?.setProperty('hwdec', 'no');
        _properties['hwdec'] = 'no';
        debugPrint('MediaKit: macOS < 14 或被禁用，硬件加速已关闭');
        return;
      }
      if (defaultTargetPlatform == TargetPlatform.android) {
        (_player.platform as dynamic)?.setProperty('hwdec', 'mediacodec-copy');
      } else {
        // 对于其他平台，'auto-copy' 仍然是一个好的通用选择
        (_player.platform as dynamic)?.setProperty('hwdec', 'auto-copy');
      }
    } catch (e) {
      debugPrint('MediaKit: 设置硬件解码模式失败: $e');
    }
  }

  void _initializeCodecs() {
    try {
      final videoDecoders = ['auto'];
      setDecoders(PlayerMediaType.video, videoDecoders);
    } catch (e) {
      debugPrint('设置解码器失败: $e');
    }
  }

  Future<void> _setupSubtitleFonts() async {
    try {
      final dynamic platform = _player.platform;
      if (platform == null) {
        debugPrint('MediaKit: 无法设置字体回退和字幕选项，platform实例为null');
        return;
      }

      platform.setProperty?.call("embeddedfonts", "yes");
      platform.setProperty?.call("sub-ass-force-style", "");
      platform.setProperty?.call("sub-ass-override", "no");

      if (defaultTargetPlatform == TargetPlatform.android) {
        platform.setProperty?.call("sub-font", "Droid Sans Fallback");
        // PlayerConfiguration 已配置 libassAndroidFont，对应的目录无需在此覆盖。
      } else if (defaultTargetPlatform == TargetPlatform.iOS) {
        platform.setProperty?.call("sub-font", "Droid Sans Fallback");
        final fontInfo = await ensureSubtitleFontFromAsset(
          assetPath: 'assets/subfont.ttf',
          fileName: 'subfont.ttf',
        );
        if (fontInfo != null) {
          final fontsDir = fontInfo['directory'];
          platform.setProperty?.call("sub-fonts-dir", fontsDir);
          platform.setProperty?.call("sub-file-paths", fontsDir);
          debugPrint('MediaKit: iOS 字幕字体目录: $fontsDir');
        } else {
          debugPrint('MediaKit: iOS 字幕字体准备失败，使用系统字体回退');
        }
      } else {
        platform.setProperty?.call("sub-font", "subfont");
        platform.setProperty?.call("sub-fonts-dir", "assets");
      }

      platform.setProperty?.call(
        "sub-fallback-fonts",
        "Droid Sans Fallback,Source Han Sans SC,subfont,思源黑体,微软雅黑,Microsoft YaHei,Noto Sans CJK SC,华文黑体,STHeiti",
      );
      platform.setProperty?.call("sub-codepage", "auto");
      platform.setProperty?.call("sub-auto", "fuzzy");
      platform.setProperty?.call("sub-ass-vsfilter-aspect-compat", "yes");
      platform.setProperty?.call("sub-ass-vsfilter-blur-compat", "yes");
    } catch (e) {
      debugPrint('设置字体回退和字幕选项失败: $e');
    }
  }

  void _updateTextureIdFromController() {
    final controller = _controller;
    if (controller == null) {
      return;
    }
    try {
      final currentId = controller.id.value;
      if (_textureIdNotifier.value != currentId) {
        _textureIdNotifier.value = currentId;
        debugPrint('MediaKit: 纹理ID已更新: $currentId');
      } else {
        debugPrint('MediaKit: 成功获取纹理ID从VideoController: $currentId');
      }

      if (!_textureIdListenerAttached) {
        _textureIdListenerAttached = true;
        controller.id.addListener(_handleTextureIdChange);
      }
    } catch (e) {
      debugPrint('获取纹理ID失败: $e');
    }
  }

  void _handleTextureIdChange() {
    if (_isDisposed) return;
    final newId = _controller?.id.value;
    if (newId != null && _textureIdNotifier.value != newId) {
      _textureIdNotifier.value = newId;
      debugPrint('MediaKit: 纹理ID已更新: $newId');
    }
  }

  void _listenToPlayer<T>(
    Stream<T> events,
    void Function(T) handle, {
    void Function(Object)? onError,
    bool includeStopped = false,
  }) {
    _eventSubscriptions.add(events.listen((event) {
      if (!_isDisposed && (includeStopped || !_stopRequested)) handle(event);
    }, onError: onError));
  }

  void _addEventListeners() {
    _buffering.value = _player.state.buffering;
    _listenToPlayer(_player.stream.buffering, (buffering) {
      // Do not extrapolate through a native clock stop, or include the wait
      // in the first position sample after recovery.
      _lastActualPosition = _player.state.position;
      _interpolatedPosition = _lastActualPosition;
      _lastPositionTimestampUs = DateTime.now().microsecondsSinceEpoch;
      _buffering.value = buffering;
    });
    _listenToPlayer(_player.stream.playing, (playing) {
      _state = playing
          ? PlayerPlaybackState.playing
          : (_player.state.position.inMilliseconds > 0
              ? PlayerPlaybackState.paused
              : PlayerPlaybackState.stopped);
      if (playing) {
        _scheduleDimensionFallback();
        _lastActualPosition = _player.state.position;
        _lastPositionTimestampUs = DateTime.now().microsecondsSinceEpoch;
        if (_ticker != null && !_ticker!.isActive) {
          _ticker!.start();
        }
        // 首次播放开始时重新同步音量。
        // Windows WASAPI AO 可能在 play() 调用时才完全就绪，
        // 导致此前 open() 后的音量设置未生效。在 playing 事件
        // 触发时 AO 已确定就绪，此时重新写入音量可确保生效。
        if (_volumeResyncNeeded) {
          _volumeResyncNeeded = false;
          final mpvValue = pow(_requestedVolume, 1.0 / 3.0) * 100.0;
          unawaited(_player.setVolume(mpvValue));
        }
      } else {
        _ticker?.stop();
        _interpolatedPosition = _player.state.position;
        _lastActualPosition = _player.state.position;
      }
    });

    _listenToPlayer(_player.stream.tracks, _updateMediaInfo);

    _listenToPlayer(_player.stream.videoParams, (params) {
      //debugPrint('[MediaKit] 视频参数变化: dw=${params.dw}, dh=${params.dh}');
      // 当视频尺寸可用时，重新更新媒体信息
      if (params.dw != null &&
          params.dh != null &&
          params.dw! > 0 &&
          params.dh! > 0) {
        _updateMediaInfoWithVideoDimensions(params.dw!, params.dh!);
        _markCurrentMediaReady('video-params');
      }
    });

    // [FIX-L1] 订阅 mpv 真实 position 流，将 _lastActualPosition 锚定到 mpv 真实位置。
    // 每当 mpv 推送 time-pos 时刷新锚点 + 重置墙钟时间戳，使后续 _onTick 插值
    // 始终从最新的 mpv 真实位置出发，消除纯墙钟插值的累积漂移。
    // 单调保护：仅当 mpv position 前进（或恢复后首帧）才更新锚点，避免 mpv 偶发
    // 回退把插值位置往回拉（回退由下游平滑时钟的 drift 修正处理）。
    _listenToPlayer(_player.stream.position, (position) {
      // [FIX-L1] 移除 !_player.state.playing 检查：暂停恢复后首帧 position 推送
      // 可能在 playing state 翻转前到达，原检查会跳过该帧导致 _lastActualPosition
      // 锚点未重建。暂停时 mpv 不推送 time-pos（无变化），seek 触发的 position
      // 更新锚点是合理的（恢复时用）。仅保留 _isDisposed 丢弃。
      if (_isDisposed) return;
      _hasReceivedRealPosition = true;
      final newMs = position.inMilliseconds;
      if (newMs > 0) _signalTimeline();
      final seek = _pausedSeek;
      if (seek != null &&
          !seek.done.isCompleted &&
          (newMs - seek.target).abs() <= 125) {
        seek.done.complete();
      }
      final step = _pendingFrame;
      if (step != null &&
          !step.done.isCompleted &&
          (step.forward ? newMs > step.from : newMs < step.from)) {
        step.done.complete(newMs);
      }
      final actualMs = _lastActualPosition.inMilliseconds;
      // 仅前进场景更新锚点；回退/相等则保留锚点（下游 drift 修正处理）。
      // 恢复首帧：newMs 可能略小于 actualMs（mpv 回退几十 ms），此时保留旧锚点
      // 让插值从暂停位置继续（play() 已用 _pausedPlaybackTimeMs 重建平滑时钟锚点）。
      if (newMs > actualMs) {
        _lastActualPosition = position;
        _lastPositionTimestampUs = DateTime.now().microsecondsSinceEpoch;
        // 同步插值位置到真实锚点，避免插值超前 mpv
        if (_interpolatedPosition.inMilliseconds < newMs) {
          _interpolatedPosition = position;
        }
      }
    });

    _listenToPlayer(
      _player.stream.track,
      (event) {
        final id = event.audio.id;
        if (_pendingAudioId == null && _audioIndex(id) >= 0) {
          _confirmAudioTrack(id);
        }
        unawaited(_handleActiveSubtitleTrackDataChange(event.subtitle));
      },
      onError: (error) {},
    );

    _listenToPlayer(_player.stream.error, (error) {
      debugPrint('MediaKit错误: $error');
      _recordCurrentMediaLoadError(error);
      _handleStreamingError(error);
    });

    _listenToPlayer(_player.stream.duration, (duration) {
      // mpv sends a zero duration while clearing a playlist. Its chapter
      // count is also zero at this point, even when the new file has chapters.
      if (_currentMedia.isEmpty || duration.inMilliseconds <= 0) return;
      if (_mediaInfo.duration != duration.inMilliseconds) {
        _mediaInfo = _mediaInfo.copyWith(duration: duration.inMilliseconds);
      }
      _signalTimeline();
      _markCurrentMediaReady('duration');
      unawaited(_refreshChapters());
    });

    _listenToPlayer(_player.stream.log, (log) {
      if (_mpvDiagnosticsEnabled) {
        debugPrint('MediaKit MPV日志: [${log.level}/${log.prefix}] ${log.text}');
      }
      PlayerNativeLogTap.observer?.call('media_kit', identityHashCode(this),
          log.level, log.prefix, log.text);
    }, includeStopped: true);
  }

  void _scheduleDimensionFallback() {
    final codec = _mediaInfo.video?.firstOrNull?.codec;
    if (codec != null && codec.width > 0 && codec.height > 0) return;
    _dimensionFallback?.cancel();
    _dimensionFallback = Timer(const Duration(milliseconds: 500), () {
      if (_isDisposed) return;
      final state = _player.state;
      final width = state.width;
      final height = state.height;
      if (width != null && width > 0 && height != null && height > 0) {
        _updateMediaInfoWithVideoDimensions(width, height);
      }
    });
  }

  void _resetMediaLoadState({required bool preserveRetryCount}) {
    _cancelTimelineWait();
    _dimensionFallback?.cancel();
    _aspectSetup?.cancel();
    if (!_mediaReadyCompleter.isCompleted) {
      _mediaReadyCompleter.complete(false);
    }
    _mediaReadyCompleter = Completer<bool>();
    _mediaReady = false;
    _subtitleSelectionRequested = false;
    _hasReceivedRealPosition = false;
    _mediaLoadFailed = false;
    _mediaLoadErrorRetryable = false;
    _mediaLoadError = null;
    if (!preserveRetryCount) {
      _mediaLoadRetryCount = 0;
    }
    _interpolatedPosition = Duration.zero;
    _lastActualPosition = Duration.zero;
    _lastPositionTimestampUs = 0;
    _buffering.value = false;
  }

  void _markCurrentMediaReady(String evidence) {
    if (_isDisposed || _currentMedia.isEmpty || _mediaReady) {
      return;
    }
    _mediaReady = true;
    // open(play: false) emits playing=false before the first frame. Once
    // the media is ready it is paused, including at position zero.
    if (_state == PlayerPlaybackState.stopped && !_player.state.playing) {
      _state = PlayerPlaybackState.paused;
    }
    _mediaLoadFailed = false;
    _mediaLoadErrorRetryable = false;
    _mediaLoadError = null;
    if (!_mediaReadyCompleter.isCompleted) {
      _mediaReadyCompleter.complete(true);
    }
    debugPrint(
      'MediaKit: 媒体已就绪 generation=$_mediaLoadGeneration evidence=$evidence',
    );
  }

  void _recordCurrentMediaLoadError(Object error) {
    if (_isDisposed || _currentMedia.isEmpty || _mediaReady) {
      return;
    }
    final message = error.toString();
    _mediaLoadFailed = true;
    _mediaLoadError = message;
    _mediaLoadErrorRetryable = isRetryableMediaKitLoadError(message);
    // A retryable transport error may be followed by usable metadata while
    // mpv reconnects internally. Keep the fast-path future open until the
    // caller's short deadline instead of aborting a source that recovered.
    if (!_mediaLoadErrorRetryable && !_mediaReadyCompleter.isCompleted) {
      _mediaReadyCompleter.complete(false);
    }
  }

  void _printAllTracksInfo(Tracks tracks) {
    StringBuffer sb = StringBuffer();
    sb.writeln('============ MediaKit所有轨道信息 ============');
    final realVideoTracks = _filterRealTracks<VideoTrack>(tracks.video);
    final realAudioTracks = _filterRealTracks<AudioTrack>(tracks.audio);
    final realSubtitleTracks = _filterRealTracks<SubtitleTrack>(
      tracks.subtitle,
    );
    sb.writeln(
      '视频轨道数: ${tracks.video.length}, 音频轨道数: ${tracks.audio.length}, 字幕轨道数: ${tracks.subtitle.length}',
    );
    sb.writeln(
      '真实视频轨道数: ${realVideoTracks.length}, 真实音频轨道数: ${realAudioTracks.length}, 真实字幕轨道数: ${realSubtitleTracks.length}',
    );
    for (int i = 0; i < tracks.video.length; i++) {
      final track = tracks.video[i];
      final width = track.w;
      final height = track.h;
      sb.writeln(
        'V[$i] ID:${track.id} 标题:${track.title ?? 'N/A'} 语言:${track.language ?? 'N/A'} 编码:${track.codec ?? 'N/A'} width:$width height:$height',
      );
    }
    for (int i = 0; i < tracks.audio.length; i++) {
      final track = tracks.audio[i];
      sb.writeln(
        'A[$i] ID:${track.id} 标题:${track.title ?? 'N/A'} 语言:${track.language ?? 'N/A'} 编码:${track.codec ?? 'N/A'}',
      );
    }
    for (int i = 0; i < tracks.subtitle.length; i++) {
      final track = tracks.subtitle[i];
      sb.writeln(
        'S[$i] ID:${track.id} 标题:${track.title ?? 'N/A'} 语言:${track.language ?? 'N/A'}',
      );
    }
    sb.writeln(
      '原始API: V=${_player.state.tracks.video.length} A=${_player.state.tracks.audio.length} S=${_player.state.tracks.subtitle.length}',
    );
    sb.writeln('============================================');
    debugPrint(sb.toString());
  }

  List<T> _filterRealTracks<T>(List<T> tracks) {
    return tracks.where((track) {
      final String id = (track as dynamic).id as String;
      if (id == 'auto' || id == 'no') {
        return false;
      }
      final intId = int.tryParse(id);
      return intId != null && intId >= 0;
    }).toList();
  }

  List<PlayerAudioStreamInfo>? _audioStreams(List<AudioTrack> realAudioTracks) {
    if (realAudioTracks.isEmpty) return null;
    final audioStreams = <PlayerAudioStreamInfo>[];
    for (int i = 0; i < realAudioTracks.length; i++) {
      final track = realAudioTracks[i];
      // 从AudioTrack提取丰富的元数据
      final trackTitle = track.title;
      final trackLanguage = track.language;
      final isExternal = track.isExternal;
      final trackCodec = track.codec;
      final trackChannels = track.channelscount;
      final trackChannelsStr = track.channels;
      final trackSampleRate = track.samplerate;
      final trackBitRate = track.bitrate;

      // 规范化声道名称：mpv可能返回"unknown2"等非友好名称，需转换为stereo/5.1等
      final friendlyChannels =
          _normalizeChannelName(trackChannelsStr, trackChannels);

      // 构建可辨识的标题：优先使用容器元数据，否则用轨道索引+编解码器信息
      String title;
      if (trackTitle != null && trackTitle.isNotEmpty) {
        title = trackTitle;
      } else if (trackLanguage != null && trackLanguage.isNotEmpty) {
        title = trackLanguage;
      } else {
        // 无元数据时，使用轨道索引+编解码器构造可辨识名称
        final codecPart = trackCodec ?? 'unknown';
        title =
            'Audio ${i + 1} ($codecPart${friendlyChannels.isNotEmpty ? ', $friendlyChannels' : ''})';
      }

      final language = trackLanguage ?? '';
      audioStreams.add(
        PlayerAudioStreamInfo(
          codec: PlayerAudioCodecParams(
            name: trackCodec ?? title,
            channels: trackChannels,
            sampleRate: trackSampleRate,
            bitRate: trackBitRate,
          ),
          title: title,
          language: language,
          metadata: {
            'id': track.id.toString(),
            'title': title,
            'language': language,
            'index': i.toString(),
            'codec': trackCodec ?? '',
            'channels': friendlyChannels,
            'samplerate': trackSampleRate?.toString() ?? '',
            'bitrate': trackBitRate?.toString() ?? '',
            'isExternal': isExternal.toString(),
          },
          rawRepresentation: 'Audio: $title (ID: ${track.id})',
          isExternal: isExternal,
        ),
      );
    }
    return audioStreams;
  }

  void _updateMediaInfo(Tracks tracks) {
    if (_mpvDiagnosticsEnabled) _printAllTracksInfo(tracks);
    final realVideoTracks = _filterRealTracks<VideoTrack>(tracks.video);
    final realAudioTracks = _filterRealTracks<AudioTrack>(tracks.audio);
    final realIncomingSubtitleTracks = _filterRealTracks<SubtitleTrack>(
      tracks.subtitle,
    );

    if (realVideoTracks.isNotEmpty || realAudioTracks.isNotEmpty) {
      _markCurrentMediaReady('tracks');
    }

    // 针对Jellyfin流媒体的特殊处理
    if (_currentMedia.contains('jellyfin://') ||
        _currentMedia.contains('emby://')) {
      _handleJellyfinStreamingTracks(
        tracks,
        realVideoTracks,
        realAudioTracks,
        realIncomingSubtitleTracks,
      );
      return;
    }
    final embeddedSubtitleTracks =
        realIncomingSubtitleTracks.where((track) => !track.isExternal).toList();

    List<PlayerVideoStreamInfo>? videoStreams;
    if (realVideoTracks.isNotEmpty) {
      videoStreams = realVideoTracks.map((track) {
        var width = track.w;
        var height = track.h;
        // 如果轨道信息中没有宽高，从_player.state获取
        if ((width == null || width == 0 || height == null || height == 0) &&
            (_player.state.width != null && _player.state.width! > 0)) {
          width = _player.state.width;
          height = _player.state.height;
          //debugPrint('[MediaKit] 从_player.state获取视频尺寸: ${width}x$height');
        }

        return PlayerVideoStreamInfo(
          codec: PlayerVideoCodecParams(
            width: width ?? 0,
            height: height ?? 0,
            name: track.title ?? track.language ?? 'Unknown Video',
            frameRate: track.fps,
            bitRate: track.bitrate,
          ),
          codecName: track.codec ?? 'Unknown',
        );
      }).toList();
    }

    final audioStreams = _audioStreams(realAudioTracks);

    List<PlayerSubtitleStreamInfo>? resolvedSubtitleStreams;
    if (embeddedSubtitleTracks.isNotEmpty) {
      resolvedSubtitleStreams = [];
      for (int i = 0; i < embeddedSubtitleTracks.length; i++) {
        final track =
            embeddedSubtitleTracks[i]; // This is media_kit's SubtitleTrack
        final trackIdStr = track.id;

        // Normalize here BEFORE creating PlayerSubtitleStreamInfo
        final normInfo = _normalizeSubtitleTrackInfoHelper(
          track.title,
          track.language,
          i,
        );

        resolvedSubtitleStreams.add(
          PlayerSubtitleStreamInfo(
            title: normInfo.title, // Use normalized title
            language: normInfo.language, // Use normalized language
            metadata: {
              'id': trackIdStr,
              'title': normInfo.title, // Store normalized title in metadata too
              'language': normInfo.language, // Store normalized language
              'original_mk_title':
                  track.title ?? '', // Keep original for reference
              'original_mk_language':
                  track.language ?? '', // Keep original for reference
              'index': i.toString(),
            },
            rawRepresentation:
                'Subtitle: ${normInfo.title} (ID: $trackIdStr) Language: ${normInfo.language}',
          ),
        );
      }
    } else if (_mediaInfo.subtitle != null && _mediaInfo.subtitle!.isNotEmpty) {
      // Preserve the existing list if incoming tracks are temporarily empty.
      resolvedSubtitleStreams = _mediaInfo.subtitle;
    } else {
      resolvedSubtitleStreams = null;
    }

    final currentDuration = _mediaInfo.duration > 0
        ? _mediaInfo.duration
        : _player.state.duration.inMilliseconds;

    final previousAudio = _mediaInfo.audio;
    _mediaInfo = PlayerMediaInfo(
      duration: currentDuration,
      video: videoStreams,
      audio: audioStreams,
      subtitle: resolvedSubtitleStreams, // Use the resolved list
      chapters: _mediaInfo.chapters, // 保留已解析的章节列表（由 _refreshChapters 维护）
    );

    _ensureDefaultTracksSelected();
    _publishAudioChanges(previousAudio);

    // If _mediaInfo was just updated (potentially preserving subtitle list),
    // it's crucial to re-sync the active subtitle track based on the *current* player state.
    // _handleActiveSubtitleTrackDataChange is better for reacting to live changes,
    // but after _mediaInfo is rebuilt, a direct sync is good.
    final currentActualPlayerSubtitleId = _player.state.track.subtitle.id;
    //debugPrint('MediaKitAdapter: _updateMediaInfo - Triggering sync with current actual player subtitle ID: $currentActualPlayerSubtitleId');
    _performSubtitleSyncLogic(currentActualPlayerSubtitleId);
  }

  /// 当视频尺寸可用时更新媒体信息
  void _updateMediaInfoWithVideoDimensions(int width, int height) {
    //debugPrint('[MediaKit] _updateMediaInfoWithVideoDimensions: width=$width, height=$height');

    // 更新现有的视频流信息
    if (_mediaInfo.video != null && _mediaInfo.video!.isNotEmpty) {
      final updatedVideoStreams = _mediaInfo.video!.map((stream) {
        // 如果当前宽高为0，则使用新的宽高
        if (stream.codec.width == 0 || stream.codec.height == 0) {
          //debugPrint('[MediaKit] 更新视频流尺寸: ${stream.codec.width}x${stream.codec.height} -> ${width}x$height');
          return PlayerVideoStreamInfo(
            codec: PlayerVideoCodecParams(
              width: width,
              height: height,
              name: stream.codec.name,
              frameRate: stream.codec.frameRate,
              bitRate: stream.codec.bitRate,
            ),
            codecName: stream.codecName,
          );
        }
        return stream;
      }).toList();

      _mediaInfo = _mediaInfo.copyWith(video: updatedVideoStreams);
      //debugPrint('[MediaKit] 媒体信息已更新，视频流尺寸: ${updatedVideoStreams.first.codec.width}x${updatedVideoStreams.first.codec.height}');
    }
  }

  /// 处理Jellyfin流媒体的轨道信息
  void _handleJellyfinStreamingTracks(
    Tracks tracks,
    List<VideoTrack> realVideoTracks,
    List<AudioTrack> realAudioTracks,
    List<SubtitleTrack> realSubtitleTracks,
  ) {
    //debugPrint('MediaKitAdapter: 处理Jellyfin流媒体轨道信息');

    // 对于Jellyfin流媒体，即使轨道信息不完整，也要尝试创建基本的媒体信息
    List<PlayerVideoStreamInfo>? videoStreams;
    List<PlayerAudioStreamInfo>? audioStreams;
    List<PlayerSubtitleStreamInfo>? subtitleStreams;

    // 如果真实轨道为空，尝试从原始轨道中提取信息
    if (realVideoTracks.isEmpty && tracks.video.isNotEmpty) {
      //debugPrint('MediaKitAdapter: Jellyfin流媒体视频轨道信息不完整，尝试从原始轨道提取');
      videoStreams = [
        PlayerVideoStreamInfo(
          codec: PlayerVideoCodecParams(
            width: 1920, // 默认值
            height: 1080, // 默认值
            name: 'Jellyfin Video Stream',
          ),
          codecName: 'unknown',
        ),
      ];
    } else if (realVideoTracks.isNotEmpty) {
      videoStreams = realVideoTracks
          .map(
            (track) => PlayerVideoStreamInfo(
              codec: PlayerVideoCodecParams(
                width: track.w ?? 0,
                height: track.h ?? 0,
                name: track.title ?? track.language ?? 'Jellyfin Video',
                frameRate: track.fps,
                bitRate: track.bitrate,
              ),
              codecName: track.codec ?? 'Unknown',
            ),
          )
          .toList();
    }

    if (realAudioTracks.isEmpty && tracks.audio.isNotEmpty) {
      //debugPrint('MediaKitAdapter: Jellyfin流媒体音频轨道信息不完整，尝试从原始轨道提取');
      audioStreams = [
        PlayerAudioStreamInfo(
          codec: PlayerAudioCodecParams(
            name: 'Jellyfin Audio Stream',
            channels: 2, // 默认立体声
            sampleRate: 48000, // 默认采样率
            bitRate: null,
          ),
          title: 'Jellyfin Audio',
          language: 'unknown',
          metadata: {
            'id': 'auto',
            'title': 'Jellyfin Audio',
            'language': 'unknown',
            'index': '0',
          },
          rawRepresentation: 'Audio: Jellyfin Audio Stream',
        ),
      ];
    } else {
      audioStreams = _audioStreams(realAudioTracks);
    }

    // 对于Jellyfin流媒体，通常没有内嵌字幕，所以subtitleStreams保持为null

    final currentDuration = _mediaInfo.duration > 0
        ? _mediaInfo.duration
        : _player.state.duration.inMilliseconds;

    final previousAudio = _mediaInfo.audio;
    _mediaInfo = PlayerMediaInfo(
      duration: currentDuration,
      video: videoStreams,
      audio: audioStreams,
      subtitle: subtitleStreams,
      chapters: _mediaInfo.chapters,
    );

    //debugPrint('MediaKitAdapter: Jellyfin流媒体媒体信息更新完成 - 视频轨道: ${videoStreams?.length ?? 0}, 音频轨道: ${audioStreams?.length ?? 0}');

    _ensureDefaultTracksSelected();
    _publishAudioChanges(previousAudio);
  }

  // Made async to handle potential future from getProperty
  Future<void> _handleActiveSubtitleTrackDataChange(
    SubtitleTrack subtitleData,
  ) async {
    String? idToProcess = subtitleData.id;
    final originalEventId =
        subtitleData.id; // Keep original event id for logging
    //debugPrint('MediaKitAdapter: _handleActiveSubtitleTrackDataChange - Received event with subtitle ID: "$originalEventId"');

    if (idToProcess == 'auto') {
      try {
        final dynamic platform = _player.platform;
        // Check if platform and getProperty method exist to avoid runtime errors
        if (platform != null && platform.getProperty != null) {
          // Correctly call getProperty with the string literal 'sid'
          var rawSidProperty = platform.getProperty('sid');

          dynamic resolvedSidValue;
          if (rawSidProperty is Future) {
            //debugPrint('MediaKitAdapter: _handleActiveSubtitleTrackDataChange - platform.getProperty(\'sid\') returned a Future. Awaiting...');
            resolvedSidValue = await rawSidProperty;
          } else {
            //debugPrint('MediaKitAdapter: _handleActiveSubtitleTrackDataChange - platform.getProperty(\'sid\') returned a direct value.');
            resolvedSidValue = rawSidProperty;
          }

          String? actualMpvSidString;
          if (resolvedSidValue != null) {
            actualMpvSidString = resolvedSidValue
                .toString(); // Convert to string, as SID can be int or string 'no'/'auto'
          }

          //debugPrint('MediaKitAdapter: _handleActiveSubtitleTrackDataChange - Event ID is "auto". Queried platform for actual "sid", got: "$actualMpvSidString" (raw value from getProperty: $resolvedSidValue)');

          if (actualMpvSidString != null &&
              actualMpvSidString.isNotEmpty &&
              actualMpvSidString != 'auto' &&
              actualMpvSidString != 'no') {
            // We got a valid, specific track ID from mpv
            idToProcess = actualMpvSidString;
            //debugPrint('MediaKitAdapter: _handleActiveSubtitleTrackDataChange - Using mpv-queried SID: "$idToProcess" instead of event ID "auto"');
          } else {
            // Query didn't yield a specific track, or it was still 'auto'/'no'/null. Stick with the event's ID.
            //debugPrint('MediaKitAdapter: _handleActiveSubtitleTrackDataChange - Queried SID is "$actualMpvSidString". Sticking with event ID "$originalEventId".');
          }
        } else {
          //debugPrint('MediaKitAdapter: _handleActiveSubtitleTrackDataChange - Player platform or getProperty method is null. Cannot query actual "sid". Processing event ID "$originalEventId" as is.');
        }
      } catch (e, s) {
        //debugPrint('MediaKitAdapter: _handleActiveSubtitleTrackDataChange - Error querying "sid" from platform: $e\nStack trace:\n$s. Processing event ID "$originalEventId" as is.');
      }
    }

    if (_lastKnownActiveSubtitleId != idToProcess) {
      _lastKnownActiveSubtitleId =
          idToProcess; // Update last known with the ID we decided to process
      _performSubtitleSyncLogic(idToProcess);
    } else {
      //debugPrint('MediaKitAdapter: _handleActiveSubtitleTrackDataChange - Process ID ("$idToProcess") is the same as last known ("$_lastKnownActiveSubtitleId"). No sync triggered.');
    }
  }

  void _performSubtitleSyncLogic(String? activeMpvSid) {
    if (_isDisposed) return;
    //debugPrint('MediaKitAdapter: _performSubtitleSyncLogic CALLED. Using MPV SID: "${activeMpvSid ?? "null"}"');
    try {
      // It's crucial to call _ensureDefaultTracksSelected *before* we potentially clear _activeSubtitleTracks
      // if activeMpvSid is null/no/auto, especially if _activeSubtitleTracks is currently empty.
      // This gives our logic a chance to pick a default if MPV hasn't picked one yet.
      // However, _ensureDefaultTracksSelected itself might call _player.setSubtitleTrack, which would trigger
      // _handleActiveSubtitleTrackDataChange and then _performSubtitleSyncLogic again. To avoid re-entrancy or loops,
      // _ensureDefaultTracksSelected should ideally only set a track if no track is effectively selected by MPV.
      // The check `if (_player.state.track.subtitle.id == 'auto' || _player.state.track.subtitle.id == 'no')`
      // inside _ensureDefaultTracksSelected helps with this.

      final List<PlayerSubtitleStreamInfo>? realSubtitleTracksInMediaInfo =
          _mediaInfo.subtitle;
      //debugPrint('MediaKitAdapter: _performSubtitleSyncLogic - Current _mediaInfo.subtitle track count: ${realSubtitleTracksInMediaInfo?.length ?? 0}');

      List<int> newActiveTrackIndices = [];

      if (activeMpvSid != null &&
          activeMpvSid != 'no' &&
          activeMpvSid != 'auto' &&
          activeMpvSid.isNotEmpty) {
        if (realSubtitleTracksInMediaInfo != null &&
            realSubtitleTracksInMediaInfo.isNotEmpty) {
          int foundRealIndex = -1;
          for (int i = 0; i < realSubtitleTracksInMediaInfo.length; i++) {
            final mediaInfoTrackMpvId =
                realSubtitleTracksInMediaInfo[i].metadata['id'];
            //debugPrint('MediaKitAdapter: _performSubtitleSyncLogic - Comparing MPV SID "$activeMpvSid" with mediaInfo track MPV ID "$mediaInfoTrackMpvId" at _mediaInfo.subtitle index $i');
            if (mediaInfoTrackMpvId == activeMpvSid) {
              foundRealIndex = i;
              //debugPrint('MediaKitAdapter: _performSubtitleSyncLogic - Match found! Index in _mediaInfo.subtitle: $foundRealIndex');
              break;
            }
          }
          if (foundRealIndex != -1) {
            newActiveTrackIndices = [foundRealIndex];
          } else {
            //debugPrint('MediaKitAdapter: _performSubtitleSyncLogic - No match found for MPV SID "$activeMpvSid" in _mediaInfo.subtitle.');
          }
        } else {
          //debugPrint('MediaKitAdapter: _performSubtitleSyncLogic - No real subtitle tracks in _mediaInfo to match MPV SID "$activeMpvSid".');
        }
      } else {
        //debugPrint('MediaKitAdapter: _performSubtitleSyncLogic - MPV SID is "${activeMpvSid ?? "null"}" (null, no, auto, or empty). Clearing active tracks.');
      }

      if (!listEquals(activeSubtitleTracks, newActiveTrackIndices)) {
        _activeSubtitleTracks.value = List.unmodifiable(newActiveTrackIndices);
      }
    } catch (_) {
      if (activeSubtitleTracks.isNotEmpty) _activeSubtitleTracks.value = const [];
    }
  }

  // Helper inside MediaKitPlayerAdapter to check for Chinese subtitle
  void _ensureDefaultTracksSelected() {
    // A session's tracks are the plan's, never a default of Classic's.
    if (_sessionOwned) return;
    if (_mediaInfo.audio?.isNotEmpty == true &&
        _audioIndex(_activeAudioId) < 0 &&
        _audioIndex(_pendingAudioId) < 0) {
      activeAudioTracks = const [0];
    }

    // mpv emits more track lists when video dimensions or sidecars change.
    // A user choosing "no" must not be mistaken for a new media default.
    final current = _player.state.track.subtitle.id;
    final subtitles = _mediaInfo.subtitle;
    if (_subtitleSelectionRequested ||
        (current != 'auto' && current != 'no') ||
        subtitles == null ||
        subtitles.isEmpty ||
        activeSubtitleTracks.isNotEmpty) {
      return;
    }
    final index = preferredEmbeddedSubtitleIndex(
      subtitles,
      traditional: false,
      fallbackToFirst: false,
    );
    if (index != null) activeSubtitleTracks = [index];
  }

  // mpv 使用三次方音量缩放：gain = (volume/100)^3。
  // 这意味着 mpv volume=45 时实际增益只有 0.45^3 ≈ 9%，
  // 而 MDK 等内核的 volume=0.45 直接对应 45% 增益。
  // 为使各内核音量感知一致，setter 中对用户值取立方根再传给 mpv
  // （逆向补偿），getter 中对 mpv 值取三次方还原用户值。
  //
  // 映射关系：
  //   用户值 0.45  mpv volume = 0.45^(1/3)*100 ≈ 76.6  gain = 0.45
  //   用户值 1.0   mpv volume = 100  gain = 1.0
  @override
  double get volume {
    final mpvLinear = _player.state.volume / 100.0;
    return pow(mpvLinear, 3.0).toDouble().clamp(0.0, 2.0);
  }

  @override
  set volume(double value) {
    _requestedVolume = value.clamp(0.0, 2.0).toDouble();
    // 对用户值取立方根，补偿 mpv 的三次方缩放
    final mpvValue = pow(_requestedVolume, 1.0 / 3.0) * 100.0;
    _player.setVolume(mpvValue);
  }

  // 添加播放速度属性实现
  @override
  double get playbackRate => _playbackRate;

  @override
  set playbackRate(double value) {
    // 速率调整前重置插值基准，避免时间轴瞬移
    final currentPosition = _interpolatedPosition;
    _lastActualPosition = currentPosition;
    _interpolatedPosition = currentPosition;
    _lastPositionTimestampUs = DateTime.now().microsecondsSinceEpoch;

    _playbackRate = value;
    try {
      _player.setRate(value);
      debugPrint('MediaKit: 设置播放速度: ${value}x');
    } catch (e) {
      debugPrint('MediaKit: 设置播放速度失败: $e');
    }
  }

  @override
  PlayerPlaybackState get state => _state;

  @override
  set state(PlayerPlaybackState value) {
    if (_isDisposed) return;
    switch (value) {
      case PlayerPlaybackState.stopped:
        _requestStop(clearMedia: false);
        break;
      case PlayerPlaybackState.paused:
        _ticker?.stop();
        _player.pause();
        break;
      case PlayerPlaybackState.playing:
        _cancelFrameStep();
        _stopRequested = false;
        if (_ticker != null && !_ticker!.isActive) {
          _ticker!.start();
        }
        _player.play();
        break;
    }
    _state = value;
  }

  void _requestStop({required bool clearMedia}) {
    unawaited(stopAndWait(clearMedia: clearMedia).catchError((Object error) {
      if (!_isDisposed) debugPrint('MediaKit: 停止失败: $error');
    }));
  }

  @override
  Future<void> stopAndWait({bool clearMedia = false}) {
    if (_isDisposed) return Future<void>.value();
    // A final playing=false from pause can precede mpv's stop notification.
    // Do not let events from the old playlist revive a stopped player.
    _stopRequested = true;
    _audioSelection++;
    _pendingAudioId = null;
    ++_externalAudioRequest;
    _cancelTimelineWait();
    _ticker?.stop();
    _state = PlayerPlaybackState.stopped;
    _lastActualPosition = Duration.zero;
    _interpolatedPosition = Duration.zero;
    _buffering.value = false;
    if (clearMedia) {
      _resetMainMedia('');
      _pendingExternalAudioFile = null;
      _pendingExternalAudioIsFresh = false;
      _sessionStart = null;
    }
    return _pendingStop ??= _player.stop().whenComplete(() {
      _pendingStop = null;
    });
  }

  @override
  ValueListenable<int?> get textureId => _textureIdNotifier;

  @override
  String get media => _currentMedia;

  @override
  set media(String value) {
    setMedia(value, PlayerMediaType.video);
  }

  @override
  PlayerMediaInfo get mediaInfo => _mediaInfo;

  @override
  List<int> get activeSubtitleTracks => _activeSubtitleTracks.value;

  @override
  set activeSubtitleTracks(List<int> value) {
    if (_isDisposed) return;
    if (value.isEmpty) {
      _subtitleSelectionRequested = true;
      unawaited(_selectSubtitle(SubtitleTrack.no()));
      return;
    }

    final subtitles = _mediaInfo.subtitle;
    final index = value.first;
    if (subtitles == null || index < 0 || index >= subtitles.length) return;
    final id = subtitles[index].metadata['id'];
    for (final track in _player.state.tracks.subtitle) {
      if (track.id != id) continue;
      _subtitleSelectionRequested = true;
      unawaited(_selectSubtitle(track));
      return;
    }
  }

  Future<void> _selectSubtitle(SubtitleTrack track) async {
    try {
      await _player.setSubtitleTrack(track);
    } catch (error) {
      if (!_isDisposed) debugPrint('MediaKit 字幕选择失败: ${error.runtimeType}');
    }
  }

  int _audioIndex(String? id) {
    if (id == null) return -1;
    return _mediaInfo.audio
            ?.indexWhere((track) => track.metadata['id'] == id) ??
        -1;
  }

  void _publishAudioChanges(List<PlayerAudioStreamInfo>? previous) {
    final tracks = _mediaInfo.audio;
    if (previous?.length == tracks?.length) {
      if (tracks == null || previous == null) return;
      var changed = false;
      for (var i = 0; i < tracks.length; i++) {
        if (!mapEquals(previous[i].metadata, tracks[i].metadata)) {
          changed = true;
          break;
        }
      }
      if (!changed) return;
    }
    _audioTrackVersion.value++;
  }

  void _confirmAudioTrack(String id) {
    if (id == _activeAudioId) return;
    _activeAudioId = id;
    _audioTrackVersion.value++;
  }

  @override
  List<int> get activeAudioTracks {
    final index = _audioIndex(_activeAudioId);
    return index < 0 ? const [] : [index];
  }

  @override
  set activeAudioTracks(List<int> value) {
    unawaited(
        selectAudioTrack(value.firstOrNull ?? 0).catchError((Object error) {
      debugPrint('MediaKit: 切换音轨失败 (${error.runtimeType})');
      return false;
    }));
  }

  /// The list may reorder while mpv opens an external file. Match the
  /// accepted ID against the latest list instead of saving a row number.
  Future<bool> selectAudioTrack(int index) async {
    final tracks = _mediaInfo.audio;
    if (_isDisposed ||
        _stopRequested ||
        tracks == null ||
        index < 0 ||
        index >= tracks.length) {
      return false;
    }
    final id = tracks[index].metadata['id'];
    final track =
        _player.state.tracks.audio.where((t) => t.id == id).firstOrNull;
    if (track == null) return false;
    final request = ++_audioSelection;
    final generation = _mediaLoadGeneration;
    _pendingAudioId = track.id;
    bool current() =>
        !_isDisposed &&
        !_stopRequested &&
        generation == _mediaLoadGeneration &&
        request == _audioSelection;
    try {
      await _player.setAudioTrack(track);
      if (!current() || _audioIndex(track.id) < 0) return false;
      _confirmAudioTrack(track.id);
      return true;
    } catch (_) {
      if (!current()) return false;
      rethrow;
    } finally {
      if (request == _audioSelection) _pendingAudioId = null;
    }
  }

  @override
  int get position => _interpolatedPosition.inMilliseconds;

  @override
  bool get isMediaReady => _mediaReady;

  @override
  bool get hasReceivedRealPosition => _hasReceivedRealPosition;

  @override
  bool get hasMediaLoadFailed => _mediaLoadFailed;

  @override
  String? get mediaLoadError => _mediaLoadError;

  /// Whether the current load error is one this adapter retries.
  bool get mediaLoadErrorRetryable => _mediaLoadErrorRetryable;

  @override
  Future<bool> waitUntilMediaReady({required Duration timeout}) async {
    if (_mediaReady) return true;
    if (_mediaLoadFailed && !_mediaLoadErrorRetryable) return false;
    final completer = _mediaReadyCompleter;
    return completer.future.timeout(timeout, onTimeout: () => false);
  }

  bool get _currentMainMediaIsNetwork {
    final value = _lastPreparedMainMedia?.uri.toString().toLowerCase() ?? '';
    return value.startsWith('http://') || value.startsWith('https://');
  }

  @override
  Future<bool> retryCurrentMediaLoad() async {
    final media = _lastPreparedMainMedia;
    if (_isDisposed ||
        media == null ||
        _mediaReady ||
        !_currentMainMediaIsNetwork ||
        _mediaLoadRetryCount >= networkMediaLoadMaxAttempts - 1 ||
        (_mediaLoadFailed && !_mediaLoadErrorRetryable)) {
      return false;
    }

    _mediaLoadRetryCount++;
    final originalGeneration = _mediaLoadGeneration;
    try {
      await _player.stop();
      if (_isDisposed || originalGeneration != _mediaLoadGeneration) {
        return false;
      }
      _mediaLoadGeneration++;
      final generation = _mediaLoadGeneration;
      _resetMediaLoadState(preserveRetryCount: true);
      debugPrint(
        'MediaKit: 网络媒体载入未就绪，执行第 '
        '${_mediaLoadRetryCount + 1}/$networkMediaLoadMaxAttempts 次载入 '
        'generation=$generation',
      );
      _openMainMedia(media);
      return true;
    } catch (error) {
      _recordCurrentMediaLoadError(error);
      return false;
    }
  }

  @override
  int get bufferedPosition {
    final bufferMs = _player.state.buffer.inMilliseconds;
    if (bufferMs <= 0) {
      return 0;
    }
    final durationMs = _player.state.duration.inMilliseconds;
    if (durationMs <= 0) {
      return bufferMs;
    }
    return bufferMs.clamp(0, durationMs).toInt();
  }

  @override
  void setBufferRange({int minMs = -1, int maxMs = -1, bool drop = false}) {
    // MediaKit 使用 bufferSize（字节）配置，不支持 MDK 的时间缓冲接口。
  }

  @override
  bool get supportsExternalSubtitles => true;

  /// 检查是否是Jellyfin流媒体且正在初始化
  bool get _isJellyfinInitializing {
    if (!_currentMedia.contains('jellyfin://') &&
        !_currentMedia.contains('emby://')) {
      return false;
    }

    final hasNoDuration = _mediaInfo.duration <= 0;
    final hasNoPosition = _player.state.position.inMilliseconds <= 0;
    final hasNoError = _mediaInfo.specificErrorMessage == null ||
        _mediaInfo.specificErrorMessage!.isEmpty;

    return hasNoDuration && hasNoPosition && hasNoError;
  }

  @override
  Future<int?> updateTexture() async {
    if (_usesPlatformVideoSurface) {
      return null;
    }
    if (_textureIdNotifier.value == null) {
      _updateTextureIdFromController();
    }
    return _textureIdNotifier.value;
  }

  /// Once teardown begins this adapter stays torn down: a member reached
  /// then changes nothing, and the first call of each is traced with its
  /// caller.
  bool _released(String member) {
    if (!_isDisposed) return false;
    if (_callsAfterTeardown.add(member)) {
      final caller = StackTrace.current.toString().split('\n').skip(1).take(14);
      PlayerKernelManager.traceHotSwapStage(
          'media_kit $member called after teardown began\n${caller.join('\n')}');
    }
    return true;
  }

  @override
  void setMedia(String path, PlayerMediaType type) {
    // Media set on a player being torn down would reopen it on the mpv
    // being destroyed and restart the reads and delayed callbacks of a load.
    if (_released('setMedia')) return;
    //debugPrint('[MediaKit] setMedia: path=$path, type=$type');
    if (type == PlayerMediaType.subtitle) {
      //debugPrint('MediaKitAdapter: setMedia called for SUBTITLE. Path: "$path"');
      if (path.isEmpty) {
        //debugPrint('MediaKitAdapter: setMedia (for subtitle) - Path is empty. Calling player.setSubtitleTrack(SubtitleTrack.no()). Main media and info remain UNCHANGED.');
        if (!_isDisposed) _player.setSubtitleTrack(SubtitleTrack.no());
      } else {
        final subtitleUri = normalizeExternalSubtitleTrackUri(path);
        // Assuming path is a valid file URI or path that media_kit can handle for subtitles
        //debugPrint('MediaKitAdapter: setMedia (for subtitle) - Path is "$path". Calling player.setSubtitleTrack(SubtitleTrack.uri(path)). Main media and info remain UNCHANGED.');
        if (!_isDisposed) {
          _player.setSubtitleTrack(SubtitleTrack.uri(subtitleUri));
        }
      }
      // Player events will handle updating _activeSubtitleTracks via _performSubtitleSyncLogic.
      return;
    }

    if (type == PlayerMediaType.audio) {
      // Legacy callers may stage the path immediately before opening a video.
      ++_externalAudioRequest;
      if (path.isEmpty) {
        _pendingExternalAudioFile = null;
        _pendingExternalAudioIsFresh = false;
      } else {
        _pendingExternalAudioFile = path;
        _pendingExternalAudioIsFresh = true;
        debugPrint('MediaKitAdapter: 已记录外部音频文件，将在主媒体加载后加载: $path');
      }
      return;
    }

    // An empty path releases the current media. Passing it to Media()
    // would start a second open while the old player is shutting down.
    if (path.isEmpty) {
      _requestStop(clearMedia: true);
      return;
    }
    _resetMainMedia(path);
    // 清除不属于当前视频的残留外部音频路径，防止旧视频的MKA被加载到新视频上
    if (!_pendingExternalAudioIsFresh) {
      _pendingExternalAudioFile = null;
    }
    _pendingExternalAudioIsFresh = false;

    final mediaOptions = _buildMediaOptions();

    final preparedMedia = _prepareNetworkMediaIfNeeded(path);

    final media = Media(
      preparedMedia.url,
      extras: mediaOptions,
      httpHeaders: preparedMedia.httpHeaders,
      start: _sessionStart,
    );
    _sessionStart = null;

    //debugPrint('MediaKitAdapter: 打开媒体 (MAIN VIDEO/AUDIO): $path');
    if (!_isDisposed) {
      if (_usesPlatformVideoSurface && _attachedPlatformViewId == null) {
        _pendingPlatformMedia = media;
        _logPlatformVideoSurface(
          'defer media open until native surface attaches media=$path',
        );
        if (_mpvDiagnosticsEnabled) {
          debugPrint(
            'MediaKit HDR诊断: defer media open until platform native video surface attaches',
          );
        }
      } else {
        _pendingPlatformMedia = null;
        _openMainMedia(media);
      }
    }

    // Keep the original aspect ratio. A new medium or teardown cancels
    // this fallback; an old load must never change the new player's options.
    _aspectSetup = Timer(const Duration(milliseconds: 500), () async {
      if (_isDisposed) return;
      try {
        final dynamic platform = _player.platform;
        await platform?.setProperty('video-aspect', '-1');
      } catch (error) {
        if (_mpvDiagnosticsEnabled) debugPrint('MediaKit: video-aspect: $error');
      }
    });
  }

  void _resetMainMedia(String path) {
    _mediaLoadGeneration++;
    _stopRequested = path.isEmpty;
    _currentMedia = path;
    _pendingPlatformMedia = null;
    _lastPreparedMainMedia = null;
    _jellyfinRetryTimer?.cancel();
    _chapterRetryTimer?.cancel();
    _activeSubtitleTracks.value = const [];
    _audioSelection++;
    _activeAudioId = null;
    _pendingAudioId = null;
    _lastKnownActiveSubtitleId = null;
    final previousAudio = _mediaInfo.audio;
    _mediaInfo = PlayerMediaInfo(duration: 0);
    _publishAudioChanges(previousAudio);
    _volumeResyncNeeded = true;
    _resetMediaLoadState(preserveRetryCount: false);
  }

  void _openMainMedia(Media media) {
    if (_isDisposed) {
      return;
    }
    final openGeneration = _mediaLoadGeneration;
    _lastPreparedMainMedia = media;
    final outputMode = _usesPlatformVideoSurface
        ? (Platform.isWindows ? 'windows-native' : 'macos-native')
        : 'flutter-texture';
    _logPlatformVideoSurface(
      'outputMode=$outputMode open main media url=${media.uri} '
      'attachedViewId=$_attachedPlatformViewId '
      'attachedHandle=$_attachedPlatformViewHandle extras=${media.extras}',
    );

    // 切集时重置章节获取标志 + 重试计数 + 取消待重试 timer + 清空旧章节列表，
    // 新集 duration 就绪后重新获取（P3 修复：重试状态也需随切集重置）。
    _chaptersFetched = false;
    _chapterRetryCount = 0;
    _chapterRetryTimer?.cancel();
    _chapterRetryTimer = null;
    _mediaInfo = _mediaInfo.copyWith(chapters: const []);

    unawaited(() async {
      try {
        final dynamic platform = _player.platform;
        if (_usesPlatformVideoSurface && platform != null) {
          await _setMpvRuntimeProperty(platform, 'vid', 'auto');
          await _setMpvRuntimeProperty(platform, 'vo', 'libmpv');
          await _setMpvRuntimeProperty(platform, 'wid', '0');
          await _setMpvRuntimeProperty(platform, 'force-window', 'no');
          unawaited(_dumpPlatformMpvVideoDiagnostics('before-open'));
        }
        if (_isDisposed || openGeneration != _mediaLoadGeneration) return;
        await _player.open(media, play: false);
        if (_isDisposed || openGeneration != _mediaLoadGeneration) {
          return;
        }
        if (Platform.isWindows) {
          // Windows 的 WASAPI 输出会在媒体打开时才完成初始化。首次播放前
          // 下发的音量可能因此没有应用到新建的音频输出；内核热切换之所以
          // 能恢复正常，是因为切换流程会在媒体就绪后再次写入音量。
          final mpvValue = pow(_requestedVolume, 1.0 / 3.0) * 100.0;
          try {
            await _player.setVolume(mpvValue);
          } catch (_) {
            // 音量同步失败不应把已经成功打开的媒体标记成载入失败。
          }
          if (_isDisposed || openGeneration != _mediaLoadGeneration) {
            return;
          }
        }
        if (_usesPlatformVideoSurface && platform != null) {
          await _setMpvRuntimeProperty(platform, 'vid', 'auto');
          await _setMpvRuntimeProperty(platform, 'vo', 'libmpv');
          await _setMpvRuntimeProperty(platform, 'wid', '0');
          await _setMpvRuntimeProperty(platform, 'force-window', 'no');
          unawaited(_dumpPlatformMpvVideoDiagnostics('after-open'));
          Future.delayed(
            const Duration(milliseconds: 1500),
            () => unawaited(
                _dumpPlatformMpvVideoDiagnostics('after-open+1500ms')),
          );
        }
      } catch (error) {
        debugPrint('MediaKit: 打开媒体失败: $error');
        if (openGeneration == _mediaLoadGeneration) {
          _recordCurrentMediaLoadError(error);
        }
      }
    }());
    _scheduleMacOSHdrDiagnostics();

    final staged = _pendingExternalAudioFile;
    if (staged != null) unawaited(attachExternalAudio(staged));
  }

  /// Add a track to the already opened video without changing the user's
  /// current selection. A later open, stop or explicit clear cancels the wait.
  @override
  Future<bool> attachExternalAudio(String path,
      {bool Function()? isCurrent}) async {
    final generation = _mediaLoadGeneration;
    final request = ++_externalAudioRequest;
    bool current() =>
        !_isDisposed &&
        !_stopRequested &&
        _currentMedia.isNotEmpty &&
        generation == _mediaLoadGeneration &&
        request == _externalAudioRequest &&
        (isCurrent?.call() ?? true);
    if (!current() || path.isEmpty) return false;
    if (!_mediaReady && !await _mediaReadyCompleter.future) return false;
    for (var attempt = 0; attempt < 2 && current(); attempt++) {
      try {
        final dynamic platform = _player.platform;
        if (platform == null) return false;
        await platform.command(['audio-add', path, 'auto']);
        if (!current()) return false;
        if (_pendingExternalAudioFile == path) _pendingExternalAudioFile = null;
        return true;
      } catch (error) {
        if (!current()) return false;
        if (attempt == 0) {
          // Only retry a command the native player actually rejected.
          await Future<void>.delayed(const Duration(milliseconds: 300));
        } else {
          debugPrint('MediaKit: 外挂音轨加载失败 (${error.runtimeType})');
        }
      }
    }
    return false;
  }

  void _scheduleMacOSHdrDiagnostics() {
    if (!_mpvDiagnosticsEnabled ||
        (!Platform.isMacOS && !Platform.isWindows) ||
        (!_envFlagEnabled(_hdrValidationFlag) &&
            !_envFlagEnabled(_windowsHdrValidationFlag))) {
      return;
    }

    unawaited(_dumpMacOSHdrDiagnostics('media-opened'));
    Future.delayed(
      const Duration(milliseconds: 1500),
      () => unawaited(_dumpMacOSHdrDiagnostics('media-opened+1500ms')),
    );
    Future.delayed(
      const Duration(milliseconds: 4000),
      () => unawaited(_dumpMacOSHdrDiagnostics('media-opened+4000ms')),
    );
  }

  _PreparedNetworkMedia _prepareNetworkMediaIfNeeded(String originalPath) {
    try {
      final Uri uri = Uri.parse(originalPath);
      if (!_isHttpScheme(uri.scheme)) {
        return _PreparedNetworkMedia(url: originalPath);
      }

      final authHeader = _buildBasicAuthHeader(uri);
      if (authHeader == null) {
        return _PreparedNetworkMedia(url: originalPath);
      }

      final sanitizedUri = _stripUserInfo(uri);
      return _PreparedNetworkMedia(
        url: sanitizedUri.toString(),
        httpHeaders: {'Authorization': authHeader},
      );
    } catch (_) {
      return _PreparedNetworkMedia(url: originalPath);
    }
  }

  bool _isHttpScheme(String? scheme) {
    if (scheme == null) {
      return false;
    }
    final lower = scheme.toLowerCase();
    return lower == 'http' || lower == 'https';
  }

  String? _buildBasicAuthHeader(Uri uri) {
    if (uri.userInfo.isEmpty) {
      return null;
    }

    final separatorIndex = uri.userInfo.indexOf(':');
    String username;
    String password;
    if (separatorIndex >= 0) {
      username = uri.userInfo.substring(0, separatorIndex);
      password = uri.userInfo.substring(separatorIndex + 1);
    } else {
      username = uri.userInfo;
      password = '';
    }

    username = Uri.decodeComponent(username);
    password = Uri.decodeComponent(password);

    final credentials = base64Encode(utf8.encode('$username:$password'));
    return 'Basic $credentials';
  }

  Uri _stripUserInfo(Uri uri) {
    return Uri(
      scheme: uri.scheme,
      host: uri.host,
      port: uri.hasPort ? uri.port : null,
      path: uri.path,
      query: uri.hasQuery ? uri.query : null,
      fragment: uri.fragment.isEmpty ? null : uri.fragment,
    );
  }

  @override
  Future<void> prepare() async {
    if (!_usesPlatformVideoSurface) {
      await updateTexture();
    }
    if (!_isDisposed && _mpvDiagnosticsEnabled) {
      _printAllTracksInfo(_player.state.tracks);
    }
  }

  @override
  void seek({required int position}) {
    unawaited(seekAndWait(position: position).catchError((Object error) {
      if (!_isDisposed) debugPrint('MediaKit: 跳转失败: $error');
    }));
  }

  void _signalTimeline() {
    final pending = _pendingTimeline;
    if (pending != null && !pending.isCompleted) pending.complete();
  }

  void _cancelFrameStep() {
    final seek = _pausedSeek;
    _pausedSeek = null;
    if (seek != null && !seek.done.isCompleted) seek.done.complete();
    final picture = _waitingForPicture;
    if (picture != null && !picture.isCompleted) picture.complete();
    final step = _pendingFrame;
    _pendingFrame = null;
    if (step != null && !step.done.isCompleted) step.done.complete(null);
  }

  void _cancelTimelineWait() {
    _cancelFrameStep();
    _signalTimeline();
    _pendingTimeline = null;
  }

  void _beginSeek(int position) {
    _cancelTimelineWait();
    if (!_player.state.playing) {
      _pausedSeek = (target: position, done: Completer<void>());
    }
  }

  @override
  Future<void> seekAndWait({required int position}) async {
    if (_isDisposed || _stopRequested) return;
    _beginSeek(position);
    // mpv can publish tracks, then acknowledge a seek *before* it can
    // apply it. Only a nonzero resume needs to wait. Live streams can
    // lack a duration altogether, so keep the wait bounded.
    if (position > 0 &&
        _currentMedia.isNotEmpty &&
        _mediaInfo.duration <= 0 &&
        _player.state.position <= Duration.zero) {
      final pending = _pendingTimeline = Completer<void>();
      await pending.future.timeout(
        const Duration(milliseconds: 500),
        onTimeout: () {},
      );
      if (!identical(_pendingTimeline, pending)) return;
      _pendingTimeline = null;
    }
    final seekPosition = Duration(milliseconds: position);
    _interpolatedPosition = seekPosition;
    _lastActualPosition = seekPosition;
    _lastPositionTimestampUs = DateTime.now().microsecondsSinceEpoch;
    await _player.seek(seekPosition);
  }

  Future<void>? _disposeAsyncFuture;

  @override
  void dispose() {
    unawaited(disposeAsync().catchError((Object error, StackTrace stack) {
      debugPrint('MediaKit: asynchronous disposal failed: $error');
    }));
  }

  @override
  Future<void> disposeAsync() => _disposeAsyncFuture ??= _disposeAsyncInternal();

  Future<void> _disposeAsyncInternal() async {
    _isDisposed = true;
    _cancelTimelineWait();
    if (!_mediaReadyCompleter.isCompleted) _mediaReadyCompleter.complete(false);
    _ticker?.dispose();
    _dimensionFallback?.cancel();
    _aspectSetup?.cancel();
    await Future.wait(_eventSubscriptions.map((subscription) => subscription.cancel()));
    _eventSubscriptions.clear();
    _buffering.dispose();
    _activeSubtitleTracks.dispose();
    _audioTrackVersion.dispose();
    _jellyfinRetryTimer?.cancel();
    _chapterRetryTimer?.cancel();
    if (_textureIdListenerAttached && _controller != null) {
      _controller!.id.removeListener(_handleTextureIdChange);
    }
    if (_prefersPlatformVideoSurface) await detachPlatformVideoSurface();
    PlayerKernelManager.traceHotSwapStage('media_kit teardown: native dispose');
    await _player.dispose();
    _textureIdNotifier.dispose();
    PlayerKernelManager.traceHotSwapStage('media_kit teardown: complete');
  }

  GlobalKey get repaintBoundaryKey => _repaintBoundaryKey;

  @override
  Future<PlayerFrame?> snapshot({int width = 0, int height = 0}) async {
    try {
      final videoWidth = _player.state.width ?? 1920;
      final videoHeight = _player.state.height ?? 1080;
      //debugPrint('[MediaKit] snapshot: _player.state.width=$videoWidth, _player.state.height=$videoHeight');
      final actualWidth = width > 0 ? width : videoWidth;
      final actualHeight = height > 0 ? height : videoHeight;

      Uint8List? bytes = await _player.screenshot(
        format: 'image/png',
        includeLibassSubtitles: true,
      );

      if (bytes == null) {
        debugPrint('MediaKit: PNG截图失败，尝试JPEG格式');
        bytes = await _player.screenshot(
          format: 'image/jpeg',
          includeLibassSubtitles: true,
        );
      }

      if (bytes == null) {
        debugPrint('MediaKit: 所有格式截图失败，尝试原始BGRA格式');
        bytes = await _player.screenshot(
          format: null,
          includeLibassSubtitles: true,
        );
      }

      if (bytes != null) {
        // debugPrint('MediaKit: 成功获取截图，大小: ${bytes.length} 字节，尺寸: ${actualWidth}x$actualHeight');
        return PlayerFrame(
          bytes: bytes,
          width: actualWidth,
          height: actualHeight,
        );
      } else {
        debugPrint('MediaKit: 所有截图方法都失败');
      }
    } catch (e) {
      debugPrint('MediaKit: 截图过程出错: $e');
    }
    return null;
  }

  @override
  void setDecoders(PlayerMediaType type, List<String> names) {
    _decoders[type] = names;
  }

  @override
  List<String> getDecoders(PlayerMediaType type) {
    return _decoders[type] ?? [];
  }

  @override
  String? getProperty(String name) {
    return _properties[name];
  }

  Future<void> removeNativeSubtitleSidecar(String id) async {
    if (_isDisposed ||
        !_player.state.tracks.subtitle
            .any((track) => track.id == id && track.isExternal)) {
      return;
    }
    // Target the auto-loaded sidecar by ID. A pending embedded selection
    // may already be queued in mpv and must keep its own sid.
    await (_player.platform as dynamic).command(['sub-remove', id]);
  }

  /// 直读 mpv 实时属性（绕过本地缓存）。media_kit 的 platform.getProperty
  /// 是异步通道，供 sub-text 等需要逐帧新鲜值的调用方使用。
  Future<String?> getLiveProperty(String name) async {
    try {
      final dynamic platform = _player.platform;
      if (platform == null) return null;
      final value = platform.getProperty?.call(name);
      final resolved = value is Future ? await value : value;
      return resolved?.toString();
    } catch (_) {
      return null;
    }
  }

  @override
  void setUserAgent(String ua) {
    try {
      // mpv 的 user-agent 属性，对所有 HTTP 请求生效。须在打开媒体前设置。
      applyMediaKitUserAgentProperty(
        (key, value) => unawaited(
          (_player.platform as dynamic).setProperty(key, value),
        ),
        ua,
      );
      _properties['user-agent'] = ua;
      debugPrint('MediaKit: 已设置 user-agent: ${ua.isEmpty ? "(默认)" : ua}');
    } catch (e) {
      debugPrint('MediaKit: 设置 user-agent 失败: $e');
    }
  }

  @override
  void setProperty(String name, String value) {
    var resolvedValue = value;
    final diagnosticHwdecOverride = _mpvDiagnosticsEnabled && name == 'hwdec'
        ? _resolveHardwareDecodingOverride()
        : null;
    if (diagnosticHwdecOverride != null && value != diagnosticHwdecOverride) {
      resolvedValue = diagnosticHwdecOverride;
      debugPrint(
        'MediaKit HDR诊断: 忽略外部 hwdec=$value，保持 $diagnosticHwdecOverride',
      );
    } else if (!_enableHardwareAcceleration &&
        name == 'hwdec' &&
        value != 'no') {
      resolvedValue = 'no';
      debugPrint('MediaKit: 硬件加速已禁用，强制设置 hwdec=no');
    }
    _properties[name] = resolvedValue;
    try {
      final dynamic platform = _player.platform;
      platform?.setProperty?.call(name, resolvedValue);
    } catch (e) {
      debugPrint('MediaKit: 设置属性$name 失败: $e');
    }
  }

  /// 通过 mpv 子属性逐项读取 chapter-list，组装为 [PlayerChapter] 列表。
  ///
  /// mpv `chapter-list` 是 NODE array，media_kit 的 `getProperty` 走
  /// `mpv_get_property_string`（MPV_FORMAT_STRING），对 list 属性触发
  /// `M_PROPERTY_PRINT` 返回 OSD 人可读文本（"HH:MM:SS  ChapterName\n..."），
  /// 无法 jsonDecode。改为通过 `chapter-list/count` + `chapter-list/N/time` +
  /// `chapter-list/N/title` 子属性读取（m_property.c:604 m_property_read_list
  /// 支持 count 子键与 N 子索引，command.c:1086 mp_property_list_chapters
  /// 转发到 get_chapter_entry 返回 node map）。
  Future<List<PlayerChapter>> _fetchChaptersViaSubProperties(
    int count,
    int generation,
  ) async {
    final result = <PlayerChapter>[];
    for (int i = 0; i < count; i++) {
      if (_isDisposed || generation != _mediaLoadGeneration) return const [];
      final timeRaw =
          await _getMpvPropertyForDiagnostics('chapter-list/$i/time');
      if (_isDisposed || generation != _mediaLoadGeneration) return const [];
      final titleRaw =
          await _getMpvPropertyForDiagnostics('chapter-list/$i/title');
      if (_isDisposed || generation != _mediaLoadGeneration) return const [];
      // time 为秒（double），mpv get_property_string 返回 "1.234" 形式
      double timeSec = 0.0;
      if (timeRaw != null && timeRaw.isNotEmpty) {
        timeSec = double.tryParse(timeRaw.trim()) ?? 0.0;
      }
      final title = (titleRaw ?? '').trim();
      result.add(PlayerChapter(
        index: i,
        startMs: (timeSec * 1000).round(),
        title: title,
      ));
    }
    // 按 startMs 升序排序（mpv 已排序，防御性确保）
    result.sort((a, b) => a.startMs.compareTo(b.startMs));
    // 重建 index（排序后）
    final sorted = List.generate(
        result.length,
        (i) => PlayerChapter(
            index: i, startMs: result[i].startMs, title: result[i].title));
    debugPrint(
        '[CHAPTER-DIAG] _fetchChaptersViaSubProperties: 解析成功 ${sorted.length} 个章节，'
        '首章=${sorted.isEmpty ? "无" : "${sorted.first.startMs}ms \"${sorted.first.title}\""}, '
        '末章=${sorted.isEmpty ? "无" : "${sorted.last.startMs}ms \"${sorted.last.title}\""}');
    return sorted;
  }

  /// 从 mpv 获取 `chapter-list` 并更新 [_mediaInfo.chapters]。
  /// 在 duration 就绪后调用。无章节文件会得到空列表。
  /// 使用子属性逐项读取（chapter-list/count + chapter-list/N/time|title），
  /// 避免 getProperty 对 NODE array 返回 OSD 文本无法解析的问题。
  /// `_chaptersFetched` 去重：同一媒体只获取一次，切集时 _openMainMedia 重置。
  ///
  /// P3 修复：先探测 `chapter-list/count` 区分"未就绪"与"确实无章节"。
  /// 网络流媒体场景下 duration（mpv 估计值）可能先于 chapter-list 就绪，
  /// 此时 count 返回 null/空表示 chapter-list 尚未加载  延迟重试（最多
  /// [_maxChapterRetries] 次，间隔递增 300/600/900ms），避免 _chaptersFetched
  /// 被无条件置 true 导致后续 duration stream 去重跳过、章节永久为空。
  /// count 返回有效数字 <=0 表示确实无章节  置 _chaptersFetched=true 终止。
  Future<void> _refreshChapters() async {
    final generation = _mediaLoadGeneration;
    bool current() => !_isDisposed && generation == _mediaLoadGeneration;
    if (!current() || _chaptersFetched || _chapterReadGeneration == generation) {
      return;
    }
    _chapterReadGeneration = generation;
    try {
      final raw = await _getMpvPropertyForDiagnostics('chapter-list/count');
      if (!current()) return;
      final count = int.tryParse(raw?.trim() ?? '');
      if (count == null) {
        _scheduleChapterRetry();
        return;
      }
      if (count > 0) {
        final chapters = await _fetchChaptersViaSubProperties(count, generation);
        if (!current()) return;
        _mediaInfo = _mediaInfo.copyWith(chapters: chapters);
      }
      _chaptersFetched = true;
      _chapterRetryCount = 0;
    } catch (e) {
      if (!current()) return;
      debugPrint('[CHAPTER-DIAG] _refreshChapters: 获取 chapter-list 失败: $e');
      _scheduleChapterRetry();
    } finally {
      if (_chapterReadGeneration == generation) _chapterReadGeneration = null;
    }
  }

  /// 调度章节列表重试（P3 修复）。递增间隔 300/600/900ms，最多
  /// [_maxChapterRetries] 次。超过上限则放弃并标记 _chaptersFetched=true
  /// 避免无限重试（此时确属无章节或 chapter-list 不可用）。
  void _scheduleChapterRetry() {
    if (_isDisposed) return;
    if (_chapterRetryCount >= _maxChapterRetries) {
      _chaptersFetched = true;
      _chapterRetryCount = 0;
      debugPrint(
          '[CHAPTER-DIAG] _scheduleChapterRetry: 已达最大重试次数 $_maxChapterRetries，放弃重试');
      return;
    }
    _chapterRetryCount++;
    final delayMs = _chapterRetryCount * 300;
    debugPrint('[CHAPTER-DIAG] _scheduleChapterRetry: chapter-list 未就绪，'
        '${delayMs}ms 后第 $_chapterRetryCount/$_maxChapterRetries 次重试');
    _chapterRetryTimer?.cancel();
    _chapterRetryTimer = Timer(Duration(milliseconds: delayMs), () {
      _chapterRetryTimer = null;
      if (!_isDisposed && !_chaptersFetched) {
        _refreshChapters();
      }
    });
  }

  @override
  Future<void> setChapter(int index) async {
    // 使用 mpv 原生 `chapter` 属性跳转，走 MPSEEK_CHAPTER（keyframe 对齐）。
    // 参考 REFERENCE/mpv/player/command.c:996 (queue_seek MPSEEK_CHAPTER)。
    //
    // PR review 注意点5 说明：media_kit 无正式 chapter seek API（context7 确认仅有
    // seek(Duration) + setProperty），故必须通过 NativePlayer.setProperty("chapter", idx)
    // 走 mpv set_property_string。此处用 dynamic dispatch 访问 _player.platform.setProperty
    // 是因为 platform 是 NativePlayer 内部实现对象（media_kit API 未公开稳定类型）。
    // 若 media_kit 升级导致 platform 结构变化，try-catch 兜底安静失败（章节跳转降级为
    // 仅 seekTo 精确 seek，不影响播放）。升级 media_kit 时需回归验证此处。
    if (_isDisposed || index < 0) return;
    try {
      final dynamic platform = _player.platform;
      if (platform == null) {
        debugPrint(
            '[CHAPTER-DIAG] setChapter($index): platform 为 null，跳过 mpv chapter seek');
        return;
      }
      await platform.setProperty('chapter', index.toString());
    } catch (e) {
      debugPrint(
          '[CHAPTER-DIAG] setChapter($index) 失败（mpv chapter seek 降级，仅精确 seek 生效）: $e');
    }
  }

  /// mpv's current values for [names], read now; a property mpv does not
  /// have at this moment is null. Classic never calls this.
  Future<Map<String, String?>> readMpvProperties(List<String> names) async {
    final values = await Future.wait(names.map(_getMpvPropertyForDiagnostics));
    return {
      for (var i = 0; i < names.length; i++)
        names[i]: values[i] == null || values[i]!.isEmpty ? null : values[i],
    };
  }

  /// mpv's own answer for each of [names], read now: the value as mpv gives
  /// it (an empty string stays empty), or mpv's error when it gives none.
  /// Classic never calls this.
  Future<Map<String, ({String? value, String? error})>>
      readMpvPropertiesChecked(List<String> names) async {
    Future<({String? value, String? error})> read(String name) async {
      try {
        final dynamic platform = _player.platform;
        final dynamic reply = await platform
            .getPropertyChecked(name)
            .timeout(const Duration(seconds: 3));
        return (value: reply.value as String?, error: reply.error as String?);
      } on TimeoutException {
        return (value: null, error: 'no reply from mpv within 3 s');
      } catch (error) {
        return (value: null, error: '$error');
      }
    }

    final values = await Future.wait(names.map(read));
    return {for (var i = 0; i < names.length; i++) names[i]: values[i]};
  }

  /// Sets [name] on mpv now, for what plays, without making it an option of
  /// the files opened later (those keep [_properties]). Returns mpv's error,
  /// or null when mpv took the value. Classic never calls this.
  Future<String?> writeMpvProperty(String name, String value) async {
    if (_isDisposed) return 'player disposed';
    try {
      final dynamic platform = _player.platform;
      final dynamic error = await platform
          .setPropertyChecked(name, value)
          .timeout(const Duration(seconds: 3));
      return error as String?;
    } on TimeoutException {
      return 'no reply from mpv within 3 s';
    } catch (error) {
      return '$error';
    }
  }

  /// Runs the mpv command [args] as given and returns mpv's own answer: the
  /// command's result data, or mpv's error. A command still running after
  /// [timeout] keeps running; the answer then says so. Classic never calls
  /// this.
  Future<({Object? result, String? error})> runMpvCommand(List<String> args,
      {Duration timeout = const Duration(seconds: 10)}) async {
    if (_isDisposed) return (result: null, error: 'player disposed');
    try {
      final dynamic platform = _player.platform;
      final dynamic reply =
          await platform.commandChecked(args).timeout(timeout);
      return (result: reply.result as Object?, error: reply.error as String?);
    } on TimeoutException {
      return (
        result: null,
        error: 'no reply from mpv within ${timeout.inMilliseconds} ms'
      );
    } catch (error) {
      return (result: null, error: '$error');
    }
  }

  /// Has mpv write its full log to [path], or stop writing when [path] is
  /// empty. Kept out of the media options: it is not a per-file setting.
  /// Classic never calls this.
  Future<void> setNativeLogFile(String path) async {
    final dynamic platform = _player.platform;
    await platform.setProperty('log-file', path);
  }

  Future<String?> _getMpvPropertyForDiagnostics(String name) async {
    try {
      final dynamic platform = _player.platform;
      if (platform == null || platform.getProperty == null) {
        return null;
      }
      dynamic value = platform.getProperty(name);
      if (value is Future) {
        value = await value;
      }
      if (value == null) {
        return null;
      }
      return value.toString();
    } catch (_) {
      return null;
    }
  }

  Future<void> _dumpMacOSHdrDiagnostics(String phase) async {
    if (!_mpvDiagnosticsEnabled ||
        (!Platform.isMacOS && !Platform.isWindows) ||
        (!_envFlagEnabled(_hdrValidationFlag) &&
            !_envFlagEnabled(_windowsHdrValidationFlag)) ||
        _isDisposed) {
      return;
    }

    const properties = <String>[
      'vo-configured',
      'current-vo',
      'gpu-api',
      'gpu-context',
      'hwdec',
      'hwdec-current',
      'video-codec',
      'video-format',
      'video-params',
      'video-out-params',
      'target-colorspace-hint',
      'target-colorspace-hint-mode',
      'target-prim',
      'target-trc',
      'target-peak',
      'tone-mapping',
      'hdr-compute-peak',
    ];

    final buffer = StringBuffer('MediaKit HDR诊断[$phase]');
    for (final property in properties) {
      final value = await _getMpvPropertyForDiagnostics(property);
      if (value != null && value.isNotEmpty) {
        buffer.write('\n  $property=$value');
      }
    }
    debugPrint(buffer.toString());
  }

  @override
  Future<void> playDirectly() async {
    if (_isDisposed) return;
    _cancelFrameStep();
    _stopRequested = false;
    await _player.play();
  }

  @override
  Future<void> pauseDirectly() async {
    if (_isDisposed || _stopRequested) return;
    await _player.pause();
  }

  Future<PlayerVideoDimensions?> videoSurfaceDimensions() async {
    if (_isDisposed) return null;
    final generation = _mediaLoadGeneration;
    bool current() => !_isDisposed && generation == _mediaLoadGeneration;
    final codec = _mediaInfo.video?.firstOrNull?.codec;
    final state = _player.state;
    final result = await readMediaKitVideoDimensions(
      (key) => current() ? _getMpvPropertyForDiagnostics(key) : Future.value(),
      fallbackWidth: state.width ?? codec?.width,
      fallbackHeight: state.height ?? codec?.height,
    );
    return current() ? result : null;
  }

  @override
  Future<void> setVideoSurfaceSize({int? width, int? height}) async {
    try {
      await _controller?.setSize(width: width, height: height);
    } catch (e) {
      debugPrint('MediaKit: 调整视频纹理尺寸失败: $e');
    }
  }

  @override
  Future<int?> stepForward() => _stepFrame(forward: true);

  @override
  Future<int?> stepBackward() => _stepFrame(forward: false);

  // time-pos first reports the requested time while mpv is still decoding.
  // A frame-step then would only unpause until the seek's own first frame.
  // Observe seeking only on this overlap, never poll during normal playback.
  Future<int?> _positionAfterSeek(
    dynamic platform,
    ({int target, Completer<void> done}) seek,
  ) async {
    bool current() => !_isDisposed && _pausedSeek?.done == seek.done;
    await seek.done.future.timeout(
      const Duration(milliseconds: 600),
      onTimeout: () {},
    );
    if (!current()) return null;
    final seeking = await _getMpvPropertyForDiagnostics('seeking');
    if (!current()) return null;
    if (seeking != 'yes') return _player.state.position.inMilliseconds;

    final ready = _waitingForPicture = Completer<void>();
    var watching = false;
    try {
      await platform.observeProperty('seeking', (String value) async {
        if (value == 'no' && !ready.isCompleted) ready.complete();
      });
      watching = true;
      if (!current()) return null;
      await ready.future.timeout(const Duration(seconds: 2));
      if (!current()) return null;
      // Native property notifications and the position stream can arrive
      // in either order. Read the confirmed PTS before enqueuing the step.
      final raw = await _getMpvPropertyForDiagnostics('time-pos');
      final seconds = double.tryParse(raw ?? '');
      if (seconds == null || !seconds.isFinite || seconds < 0) return null;
      return (seconds * 1000).floor();
    } finally {
      if (identical(_waitingForPicture, ready)) _waitingForPicture = null;
      if (watching && !_isDisposed) await platform.unobserveProperty('seeking');
    }
  }

  Future<int?> _stepFrame({required bool forward}) async {
    if (_isDisposed || _stopRequested) return null;
    final dynamic platform = _player.platform;
    if (kIsWeb || platform == null) return null;
    final seek = _pausedSeek;
    final from = seek == null
        ? _player.state.position.inMilliseconds
        : await _positionAfterSeek(platform, seek);
    if (from == null || _pausedSeek?.done != seek?.done) return null;
    if (!forward && from <= 0) return null;
    _cancelFrameStep();
    final done = Completer<int?>();
    _pendingFrame = (from: from, forward: forward, done: done);
    try {
      // mpv acknowledges commands before presenting the picture. Another
      // frame-back-step at that point would supersede this one.
      final Future<void> issued =
          platform.command(<String>[forward ? 'frame-step' : 'frame-back-step']);
      await issued.timeout(const Duration(seconds: 2));
      final at = await done.future.timeout(
        const Duration(seconds: 1),
        onTimeout: () => null,
      );
      if (at == null || at < 0 || _pendingFrame?.done != done) return null;
      // The normal interpolation clock deliberately ignores backward samples.
      _interpolatedPosition = _lastActualPosition = Duration(milliseconds: at);
      _lastPositionTimestampUs = DateTime.now().microsecondsSinceEpoch;
      return at;
    } finally {
      if (_pendingFrame?.done == done) _pendingFrame = null;
    }
  }

  @override
  bool get prefersPlatformVideoSurface => _usesPlatformVideoSurface;

  bool get usesWindowOverlayVideoSurface =>
      _prefersPlatformVideoSurface &&
      defaultTargetPlatform == TargetPlatform.macOS &&
      !_envFlagEnabled('NIPAPLAY_MACOS_HDR_USE_APPKIT_VIEW') &&
      !_envFlagEnabled('NIPAPLAY_DISABLE_MACOS_WINDOW_OVERLAY');

  @override
  Future<void> attachPlatformVideoSurface({
    required int viewHandle,
    int? windowHandle,
    int? platformViewId,
  }) async {
    if (!_usesPlatformVideoSurface || _isDisposed) {
      return;
    }

    final pendingDetach = _platformVideoSurfaceDetachFuture;
    if (pendingDetach != null) {
      await pendingDetach;
      if (_isDisposed) {
        return;
      }
    }

    final resolvedPlatformViewId =
        (platformViewId != null && platformViewId >= 0)
            ? platformViewId
            : _windowHostedPlatformSurfaceId;
    var resolvedViewHandle = viewHandle;
    _logPlatformVideoSurface(
      'attach requested platformViewId=$platformViewId '
      'resolvedViewId=$resolvedPlatformViewId viewHandle=$viewHandle '
      'windowHandle=$windowHandle attachedViewId=$_attachedPlatformViewId '
      'attachedHandle=$_attachedPlatformViewHandle',
    );
    if (Platform.isWindows && resolvedViewHandle <= 0) {
      final handles = await _requestWindowsNativeVideoHandlesWithRetry(
        viewId: resolvedPlatformViewId,
        requestGeneration: _platformVideoSurfaceBindingGeneration,
      );
      if (handles == null) {
        return;
      }
      resolvedViewHandle =
          _intFromNativeValue(handles?['viewHandle']) ?? resolvedViewHandle;
      windowHandle ??= _intFromNativeValue(handles?['windowHandle']);
      _logPlatformVideoSurface(
        'outputMode=windows-native getViewHandles result=$handles '
        'resolvedViewHandle=$resolvedViewHandle '
        'resolvedWindowHandle=$windowHandle',
      );
    }

    final isSameBinding = _attachedPlatformViewId == resolvedPlatformViewId &&
        _attachedPlatformViewHandle == resolvedViewHandle &&
        _attachedPlatformWindowHandle == windowHandle;
    if (isSameBinding) {
      _logPlatformVideoSurface(
        'attach skipped: same binding viewId=$resolvedPlatformViewId '
        'viewHandle=$resolvedViewHandle windowHandle=$windowHandle',
      );
      unawaited(_dumpPlatformNativeVideoDiagnostics('attach-same-binding'));
      return;
    }

    _attachedPlatformViewId = resolvedPlatformViewId;
    _attachedPlatformViewHandle = resolvedViewHandle;
    _attachedPlatformWindowHandle = windowHandle;
    final bindingGeneration = ++_platformVideoSurfaceBindingGeneration;

    try {
      final dynamic platform = _player.platform;
      if (platform == null) {
        return;
      }
      final dynamic handleFuture = platform.handle;
      final int playerHandle = handleFuture is Future
          ? await handleFuture as int
          : (handleFuture is int ? handleFuture : 0);
      if (playerHandle <= 0) {
        throw StateError('No valid libmpv player handle available.');
      }
      _logPlatformVideoSurface(
        'attach bindingGeneration=$bindingGeneration '
        'playerHandle=$playerHandle viewId=$resolvedPlatformViewId '
        'viewHandle=$resolvedViewHandle windowHandle=$windowHandle',
      );

      if (Platform.isWindows) {
        if (resolvedViewHandle <= 0) {
          throw StateError('No valid Windows native video HWND available.');
        }
        await _setMpvRuntimeProperty(platform, 'vid', 'auto');
        await _setMpvRuntimeProperty(platform, 'vo', 'libmpv');
        await _setMpvRuntimeProperty(platform, 'wid', '0');
        await _setMpvRuntimeProperty(platform, 'force-window', 'no');
        _logPlatformVideoSurface(
          'mpv Windows render API properties applied '
          'vo=libmpv wid=0 force-window=no hostHwnd=$resolvedViewHandle',
        );
      } else {
        await _setMpvRuntimeProperty(platform, 'vid', 'auto');
        await _setMpvRuntimeProperty(platform, 'vo', 'libmpv');
        await _setMpvRuntimeProperty(platform, 'wid', '0');
        await _setMpvRuntimeProperty(platform, 'force-window', 'no');
      }
      await _setMpvRuntimeProperty(platform, 'gpu-hwdec-interop', 'auto');
      await _setMpvRuntimeProperty(platform, 'sub-use-margins', 'no');
      await _setMpvRuntimeProperty(platform, 'sub-scale-with-window', 'yes');
      await _platformNativeVideoChannel.invokeMethod<void>(
        'attachPlayer',
        <String, dynamic>{
          'viewId': resolvedPlatformViewId,
          'playerHandle': playerHandle,
        },
      );
      _logPlatformVideoSurface(
        'outputMode=windows-native native attachPlayer completed '
        'viewId=$resolvedPlatformViewId '
        'playerHandle=$playerHandle',
      );
      unawaited(_dumpPlatformNativeVideoDiagnostics('after-attachPlayer'));
      unawaited(_dumpPlatformMpvVideoDiagnostics('after-attachPlayer'));
      if (_isDisposed ||
          bindingGeneration != _platformVideoSurfaceBindingGeneration) {
        _logPlatformVideoSurface(
          'attach aborted after native attach: disposed=$_isDisposed '
          'bindingGeneration=$bindingGeneration '
          'currentGeneration=$_platformVideoSurfaceBindingGeneration',
        );
        return;
      }
      final pendingMedia = _pendingPlatformMedia;
      if (pendingMedia != null) {
        _pendingPlatformMedia = null;
        final mediaWithWindowOptions = _mediaWithCurrentOptions(pendingMedia);
        _logPlatformVideoSurface(
          'opening pending media after surface attach '
          'extras=${mediaWithWindowOptions.extras}',
        );
        _openMainMedia(mediaWithWindowOptions);
      }

      if (_mpvDiagnosticsEnabled) {
        debugPrint(
          'MediaKit HDR诊断: attach platform native video surface '
          'viewId=$resolvedPlatformViewId playerHandle=$playerHandle '
          'viewHandle=$resolvedViewHandle '
          'renderer=libmpv-opengl',
        );
      }
      if (Platform.isMacOS &&
          _envFlagEnabled('NIPAPLAY_MACOS_HDR_EXIT_TRACE')) {
        debugPrint(
          '[HDRExit][Adapter] attachPlatformVideoSurface '
          'viewId=$resolvedPlatformViewId handle=$playerHandle',
        );
      }

      final currentPosition = _player.state.position;
      if (currentPosition > Duration.zero) {
        await _player.seek(currentPosition);
      }
      unawaited(_dumpPlatformNativeVideoDiagnostics('attach-complete'));
      unawaited(_dumpMacOSHdrDiagnostics('surface-attached'));
      Future.delayed(
        const Duration(milliseconds: 1500),
        () => unawaited(_dumpMacOSHdrDiagnostics('surface-attached+1500ms')),
      );
    } on PlatformException catch (e) {
      if (_isWindowsNativeVideoFallbackError(e)) {
        if (bindingGeneration == _platformVideoSurfaceBindingGeneration) {
          await _activateTextureVideoFallback(e.message ?? e.code);
        }
        return;
      }
      if (bindingGeneration == _platformVideoSurfaceBindingGeneration) {
        _attachedPlatformViewId = null;
        _attachedPlatformViewHandle = null;
        _attachedPlatformWindowHandle = null;
        _platformVideoSurfaceBindingGeneration += 1;
      }
      debugPrint('MediaKit: 绑定平台原生视频面失败: $e');
      rethrow;
    } catch (e) {
      if (bindingGeneration == _platformVideoSurfaceBindingGeneration) {
        _attachedPlatformViewId = null;
        _attachedPlatformViewHandle = null;
        _attachedPlatformWindowHandle = null;
        _platformVideoSurfaceBindingGeneration += 1;
      }
      debugPrint('MediaKit: 绑定平台原生视频面失败: $e');
      rethrow;
    }
  }

  @override
  Future<void> detachPlatformVideoSurface({int? platformViewId}) async {
    if (!_prefersPlatformVideoSurface) {
      return;
    }

    if (platformViewId != null &&
        _attachedPlatformViewId != null &&
        platformViewId != _attachedPlatformViewId) {
      _logPlatformVideoSurface(
        'detach ignored: requested=$platformViewId '
        'attached=$_attachedPlatformViewId',
      );
      return;
    }

    final viewId = _attachedPlatformViewId;
    _logPlatformVideoSurface(
      'detach requested requested=$platformViewId attachedViewId=$viewId '
      'attachedHandle=$_attachedPlatformViewHandle',
    );
    _attachedPlatformViewId = null;
    _attachedPlatformViewHandle = null;
    _attachedPlatformWindowHandle = null;
    _platformVideoSurfaceBindingGeneration += 1;
    if (Platform.isMacOS && _envFlagEnabled('NIPAPLAY_MACOS_HDR_EXIT_TRACE')) {
      debugPrint(
          '[HDRExit][Adapter] detachPlatformVideoSurface viewId=$viewId requested=$platformViewId');
    }

    if (viewId == null && _platformVideoSurfaceDetachFuture != null) {
      await _platformVideoSurfaceDetachFuture;
      return;
    }

    final detachFuture = () async {
      try {
        final dynamic platform = _player.platform;
        if (viewId != null) {
          await _platformNativeVideoChannel.invokeMethod<void>(
            'detachPlayer',
            <String, dynamic>{'viewId': viewId},
          );
          _logPlatformVideoSurface(
              'native detachPlayer completed viewId=$viewId');
        }
        if (platform != null) {
          await platform.setProperty?.call('vo', 'libmpv');
          await platform.setProperty?.call('wid', '0');
          await platform.setProperty?.call('force-window', 'no');
          _logPlatformVideoSurface('mpv output reset to libmpv render path');
        }
      } catch (e) {
        debugPrint('MediaKit: 解绑平台原生视频面失败: $e');
        if (_isDisposed) rethrow;
      }
    }();

    _platformVideoSurfaceDetachFuture = detachFuture;
    try {
      await detachFuture;
    } finally {
      if (identical(_platformVideoSurfaceDetachFuture, detachFuture)) {
        _platformVideoSurfaceDetachFuture = null;
      }
    }
  }

  void _setupDefaultTrackSelectionBehavior() {
    try {
      final dynamic platform = _player.platform;
      if (platform != null) {
        platform.setProperty?.call("vid", "auto");
        platform.setProperty?.call("aid", "auto");
        platform.setProperty?.call("sid", "auto");

        List<String> preferredSlangs = [
          // Prioritize specific forms of Chinese
          'chi-Hans', 'chi-CN', 'chi-SG', 'zho-Hans', 'zho-CN',
          'zho-SG', // Simplified Chinese variants
          'sc', 'simplified', '简体', // Keywords for Simplified
          'chi-Hant', 'chi-TW', 'chi-HK', 'zho-Hant', 'zho-TW',
          'zho-HK', // Traditional Chinese variants
          'tc', 'traditional', '繁体', // Keywords for Traditional
          // General Chinese
          'chi', 'zho', 'chinese', '中文',
          // Other languages as fallback
          'eng', 'en', 'english',
          'jpn', 'ja', 'japanese',
        ];
        final slangString = preferredSlangs.join(',');
        platform.setProperty?.call("slang", slangString);
      }
    } catch (e) {
      //debugPrint('MediaKitAdapter: 设置默认轨道选择策略失败: $e');
    }
  }

  /// 处理流媒体特定错误
  void _handleStreamingError(dynamic error) {
    if (_currentMedia.contains('jellyfin://') ||
        _currentMedia.contains('emby://')) {
      //debugPrint('MediaKitAdapter: 检测到流媒体错误，尝试特殊处理: $error');

      // 检查是否是网络连接问题
      if (error.toString().contains('network') ||
          error.toString().contains('connection') ||
          error.toString().contains('timeout')) {
        //debugPrint('MediaKitAdapter: 流媒体网络连接错误，建议检查网络连接和服务器状态');
        _mediaInfo = _mediaInfo.copyWith(
          specificErrorMessage: '流媒体连接失败，请检查网络连接和服务器状态',
        );
        _attemptJellyfinRetry('网络连接错误');
      }
      // 检查是否是认证问题
      else if (error.toString().contains('auth') ||
          error.toString().contains('unauthorized') ||
          error.toString().contains('401') ||
          error.toString().contains('403')) {
        //debugPrint('MediaKitAdapter: 流媒体认证错误，请检查API密钥和权限');
        _mediaInfo = _mediaInfo.copyWith(
          specificErrorMessage: '流媒体认证失败，请检查API密钥和访问权限',
        );
        // 认证错误不重试，因为重试也不会成功
      }
      // 检查是否是格式不支持
      else if (error.toString().contains('format') ||
          error.toString().contains('codec') ||
          error.toString().contains('unsupported')) {
        //debugPrint('MediaKitAdapter: 流媒体格式不支持，可能需要转码');
        _mediaInfo = _mediaInfo.copyWith(
          specificErrorMessage: '当前播放内核不支持此流媒体格式，请尝试在服务器端启用转码',
        );
        // 格式不支持不重试
      }
      // 其他流媒体错误
      else {
        //debugPrint('MediaKitAdapter: 未知流媒体错误');
        _mediaInfo = _mediaInfo.copyWith(
          specificErrorMessage: '流媒体播放失败，请检查服务器配置和网络连接',
        );
        _attemptJellyfinRetry('未知错误');
      }
    }
  }

  /// 尝试Jellyfin流媒体重试
  void _attemptJellyfinRetry(String errorType) {
    if (_jellyfinRetryCount >= _maxJellyfinRetries) {
      //debugPrint('MediaKitAdapter: Jellyfin流媒体重试次数已达上限 ($_maxJellyfinRetries)，停止重试');
      return;
    }

    if (_lastJellyfinMediaPath != _currentMedia) {
      // 新的媒体路径，重置重试计数
      _jellyfinRetryCount = 0;
      _lastJellyfinMediaPath = _currentMedia;
    }

    _jellyfinRetryCount++;
    final retryDelay = Duration(
      seconds: _jellyfinRetryCount * 2,
    ); // 递增延迟：2秒、4秒、6秒

    //debugPrint('MediaKitAdapter: 准备重试Jellyfin流媒体播放 (第$_jellyfinRetryCount次，延迟${retryDelay.inSeconds}秒)');

    _jellyfinRetryTimer?.cancel();
    _jellyfinRetryTimer = Timer(retryDelay, () {
      if (!_isDisposed && _currentMedia == _lastJellyfinMediaPath) {
        //debugPrint('MediaKitAdapter: 开始重试Jellyfin流媒体播放');
        _retryJellyfinPlayback();
      }
    });
  }

  /// 重试Jellyfin播放
  void _retryJellyfinPlayback() {
    if (_currentMedia.isEmpty) return;

    try {
      //debugPrint('MediaKitAdapter: 重试播放Jellyfin流媒体: $_currentMedia');

      // 停止当前播放
      _player.stop();

      // 等待一小段时间
      Future.delayed(const Duration(milliseconds: 500), () {
        if (!_isDisposed) {
          // 重新打开媒体
          final mediaOptions = _buildMediaOptions();
          _player.open(Media(_currentMedia, extras: mediaOptions), play: false);
          //debugPrint('MediaKitAdapter: Jellyfin流媒体重试完成');
        }
      });
    } catch (e) {
      //debugPrint('MediaKitAdapter: Jellyfin流媒体重试失败: $e');
    }
  }

  // 添加setPlaybackRate方法实现
  @override
  void setPlaybackRate(double rate) {
    playbackRate = rate; // 这将调用setter
  }

  // 实现 TickerProvider 的 createTicker 方法
  @override
  Ticker createTicker(TickerCallback onTick) {
    return Ticker(onTick);
  }

  void _initializeTicker() {
    _ticker = createTicker(_onTick);
  }

  void _onTick(Duration elapsed) {
    // `playing=true` only means mpv accepted the play command. Network media
    // may still have no demuxed metadata at this point, so do not manufacture
    // a position from wall time until readiness and a real time-pos event have
    // both been observed.
    if (_player.state.playing && !_buffering.value &&
        _mediaReady && _hasReceivedRealPosition) {
      // 使用微秒精度的 DateTime.now() 替代原来的毫秒精度。
      // Windows 平台上毫秒级时钟默认粒度约 15.6ms，导致插值 delta
      // 在连续帧之间跳变，造成弹幕可见的"抽帧"。微秒精度（~1µs）
      // 远小于帧间隔（~16667µs @60fps），消除了量化噪声。
      final nowUs = DateTime.now().microsecondsSinceEpoch;
      if (_lastPositionTimestampUs == 0) {
        _lastPositionTimestampUs = nowUs;
      }
      final rawDeltaUs = nowUs - _lastPositionTimestampUs;
      final prevInterpMs = _interpolatedPosition.inMilliseconds;
      // [FIX-L1] 阻塞后追赶限幅：主线程阻塞恢复后 rawDeltaUs 会很大（>100ms），
      // 原实现一次性墙钟追赶  _interpolatedPosition 暴跳  下游 big-fwd snap  回弹。
      // 修复：deltaUs 超过 50ms（约3帧@60fps）时 clamp 到 50ms，并把锚点重设到
      // 当前 _interpolatedPosition，使后续帧从限幅后的位置继续推进，避免暴跳传递。
      // 与 L2 的 Ticker.elapsed（阻塞不累积）行为对齐，消除层间时钟源不一致。
      final deltaUs = rawDeltaUs > 50000 ? 50000 : rawDeltaUs;
      if (rawDeltaUs > 50000) {
        // 阻塞恢复：重锚到当前插值位置，防止旧锚点 + 大 delta 产生暴跳
        _lastActualPosition = _interpolatedPosition;
        _lastPositionTimestampUs = nowUs;
      }
      _interpolatedPosition = _lastActualPosition +
          Duration(microseconds: (deltaUs * _player.state.rate).toInt());

      if (_player.state.duration > Duration.zero &&
          _interpolatedPosition > _player.state.duration) {
        _interpolatedPosition = _player.state.duration;
      }
      // [CHAIN-A0] L1 media_kit 适配器插值层诊断
      // 捕获 _interpolatedPosition 的跳变（墙钟 deltaUs 暴涨 = 主线程阻塞恢复追赶）。
      // 与 L2 [CHAIN-A] / L3 [CHAIN-B] 共享墙钟时间戳，验证三层时钟源不一致假设：
      //   L1 用 DateTime.now()（绝对墙钟，阻塞后一次性追赶）
      //   L2 用 Ticker.elapsed（vsync 累积，阻塞不累积）
      //   主线程阻塞恢复后 L1 暴跳  L2 看到 playerMs 暴跳  big-fwd snap  回弹
      // 关键指标：
      //   deltaUs > 100000(100ms) = 主线程阻塞，L1 一次性追赶  L2 将看到暴跳
      //   interpJump > 50ms = _interpolatedPosition 单帧跳变（回弹的直接上游）
      //   actualMs = _lastActualPosition（mpv 真实 position 锚点，正常播放不更新）
      if (!kReleaseMode) {
        final interpMs = _interpolatedPosition.inMilliseconds;
        final interpJump = (interpMs - prevInterpMs).abs();
        if (deltaUs > 100000 || interpJump > 50) {
          final now = DateTime.now().millisecondsSinceEpoch;
          debugPrint('[CHAIN-A0] t=$now '
              'interpMs=$interpMs prevInterpMs=$prevInterpMs '
              'interpJump=${interpJump.toStringAsFixed(1)}ms '
              'deltaUs=$deltaUs '
              'actualMs=${_lastActualPosition.inMilliseconds} '
              'mpvStatePosMs=${_player.state.position.inMilliseconds} '
              'rate=${_player.state.rate} '
              ' ${deltaUs > 100000 ? "BLOCKED-RECOVER: 主线程阻塞后L1墙钟追赶" : ""} '
              '${interpJump > 50 ? "L1-JUMP: 适配器插值暴跳" : ""}');
        }
      }
    }
  }

  static const _diagnosticProperties = [
    'container-fps',
    'estimated-vf-fps',
    'video-bitrate',
    'audio-bitrate',
    'demuxer-bitrate',
    'container-bitrate',
    'bitrate',
    'hwdec',
    'hwdec-current',
    'hwdec-active',
    'current-vo',
    'vo-configured',
    'gpu-api',
    'gpu-context',
    'video-format',
    'video-params/colormatrix',
    'video-params/colorprimaries',
    'video-params/transfer',
    'video-params/w',
    'video-params/h',
    'video-params/dw',
    'video-params/dh',
    'video-codec',
    'audio-codec',
    'audio-codec-name',
    'audio-samplerate',
    'audio-channels',
    'audio-params/channel-count',
    'audio-channel-layout',
    'audio-params/channel-layout',
    'audio-params/format',
    'dwidth',
    'dheight',
    'video-out-params/w',
    'video-out-params/h',
    'video-out-params/colorprimaries',
    'video-out-params/transfer',
    'video-out-params/pixelformat',
    'target-colorspace-hint',
    'target-colorspace-hint-mode',
    'target-prim',
    'target-trc',
    'target-peak',
    'tone-mapping',
    'hdr-compute-peak',
    'vid',
    'aid',
    'sid',
  ];

  // A synchronous UI read must never enqueue native work.
  Map<String, dynamic> getDetailedMediaInfo() {
    if (_isDisposed) return const {};
    return _mediaSnapshot({
      for (final name in _diagnosticProperties)
        if (_properties[name] case final String value) name: value,
    });
  }

  ({int generation, String? audio, int? subtitle}) get _snapshotKey => (
        generation: _mediaLoadGeneration,
        audio: _activeAudioId,
        subtitle: activeSubtitleTracks.firstOrNull,
      );

  ({int generation, String? audio, int? subtitle})? _pendingSnapshotKey;
  Future<Map<String, dynamic>>? _pendingSnapshot;

  Future<Map<String, dynamic>> getDetailedMediaInfoAsync() {
    if (_isDisposed || _stopRequested) return Future.value(const {});
    final key = _snapshotKey;
    final pending = _pendingSnapshot;
    if (pending != null && _pendingSnapshotKey == key) return pending;
    _pendingSnapshotKey = key;
    bool current() =>
        !_isDisposed &&
        !_stopRequested &&
        key == _pendingSnapshotKey &&
        key == _snapshotKey;
    late final Future<Map<String, dynamic>> read;
    read = _readMediaSnapshot(current).whenComplete(() {
      if (identical(read, _pendingSnapshot)) _pendingSnapshot = null;
    });
    _pendingSnapshot = read;
    return read;
  }

  Future<Map<String, dynamic>> _readMediaSnapshot(
      bool Function() current) async {
    // Keep mpv's command queue available for seeks and stop. Finish any
    // in-flight group but never ask a new source for the previous one's data.
    const batch = 6;
    final properties = <String, String>{};
    for (var i = 0; i < _diagnosticProperties.length; i += batch) {
      final keys = _diagnosticProperties.skip(i).take(batch);
      final values = await Future.wait(keys.map(_getMpvPropertyForDiagnostics));
      if (!current()) return const {};
      for (final (offset, name) in keys.indexed) {
        final value = values[offset];
        if (value != null) properties[name] = value;
      }
    }
    return _mediaSnapshot(properties);
  }

  Map<String, dynamic> _mediaSnapshot(Map<String, String> properties) {
    final result = <String, dynamic>{
      'kernel': 'MediaKit',
      'mpvProperties': properties,
      'videoParams': <String, dynamic>{},
      'audioParams': <String, dynamic>{},
      'tracks': <String, dynamic>{},
    };
    // 视频参数
    try {
      result['videoParams'] = <String, dynamic>{
        'width': _player.state.width,
        'height': _player.state.height,
      };
    } catch (_) {}

    // 音频参数
    try {
      result['audioParams'] = <String, dynamic>{
        'channels': _player.state.audioParams.channels,
        'sampleRate': _player.state.audioParams.sampleRate,
        'format': _player.state.audioParams.format,
      };
    } catch (_) {}

    // 轨道信息
    try {
      final tracks = _player.state.tracks;
      result['tracks'] = {
        'video': tracks.video
            .map(
              (t) => {
                'id': t.id,
                'title': t.title,
                'language': t.language,
                'codec': t.codec,
              },
            )
            .toList(),
        'audio': tracks.audio
            .map(
              (t) => {
                'id': t.id,
                'title': t.title,
                'language': t.language,
                'codec': t.codec,
              },
            )
            .toList(),
        'subtitle': tracks.subtitle
            .map((t) => {'id': t.id, 'title': t.title, 'language': t.language})
            .toList(),
      };
    } catch (_) {}

    return result;
  }
}

String _normalizeChannelName(String? channelsStr, int? channelsCount) {
  if (channelsStr != null && channelsStr.isNotEmpty) {
    final lower = channelsStr.toLowerCase();
    // 已知的友好名称，直接返回
    const knownNames = {
      'stereo',
      'mono',
      '5.1',
      '7.1',
      '3.0',
      '2.1',
      '4.0',
      'quad'
    };
    if (knownNames.contains(lower)) return channelsStr;

    // 处理mpv的"unknownN"格式：提取数字，根据声道数映射友好名称
    if (lower.startsWith('unknown')) {
      final numStr = lower.substring(7); // 去掉"unknown"前缀
      final num = int.tryParse(numStr);
      if (num != null) return _channelCountToFriendlyName(num);
      // 无法解析数字，继续使用channelsCount
    } else {
      // 非unknown格式（如"fl-fr"等声道布局字符串），直接返回原值
      return channelsStr;
    }
  }
  // 如果只有声道数量，根据数量映射
  if (channelsCount != null && channelsCount > 0) {
    return _channelCountToFriendlyName(channelsCount);
  }
  return '';
}

/// 根据声道数量映射为友好名称
String _channelCountToFriendlyName(int count) {
  switch (count) {
    case 1:
      return 'mono';
    case 2:
      return 'stereo';
    case 3:
      return '3.0';
    case 4:
      return '4.0';
    case 5:
      return '4.1';
    case 6:
      return '5.1';
    case 7:
      return '6.1';
    case 8:
      return '7.1';
    default:
      return '${count}ch';
  }
}

// Method to produce normalized title and language for PlayerSubtitleStreamInfo
({String title, String language}) _normalizeSubtitleTrackInfoHelper(
  String? rawTitle,
  String? rawLang,
  int trackIndexForFallback,
) {
  final title = rawTitle?.trim() ?? '';
  final code = rawLang?.trim() ?? '';
  final tag = recognizedSubtitleLanguage(code);
  final fromTitle = recognizedSubtitleLanguage(title);
  final language = (tag == null || tag == '中文')
      ? (fromTitle == '简体中文' || fromTitle == '繁体中文'
          ? fromTitle!
          : tag ?? fromTitle)
      : tag;

  // Preserve descriptive titles such as "Commentary" or "Signs & Songs".
  // Leave unknown codes intact so the menu and diagnostics can display them.
  final label = language ?? (code.isNotEmpty ? code : '未知');
  if (title.isEmpty || title.toLowerCase() == 'n/a') {
    return (
      title: label == '未知' ? '轨道 ${trackIndexForFallback + 1}' : label,
      language: label,
    );
  }
  return (
    title: language == null || fromTitle != null ? title : '$language ($title)',
    language: label,
  );
}

class _PreparedNetworkMedia {
  final String url;
  final Map<String, String>? httpHeaders;

  const _PreparedNetworkMedia({required this.url, this.httpHeaders});
}
