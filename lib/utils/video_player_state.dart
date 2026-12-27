library video_player_state;

import 'package:nipaplay/models/media_library_scope.dart';

export 'video_aspect_geometry.dart' show VideoAspectMode;
export 'screenshot_encoding.dart' show ScreenshotFormat;

import 'package:nipaplay/services/playback_position_store.dart';
import 'package:nipaplay/next/settings/registry.dart';
import 'package:nipaplay/next/events/signals.dart';
import 'package:nipaplay/next/settings/application_settings.dart';
import 'package:nipaplay/services/plugin_playback_service.dart';
import 'package:nipaplay/plugins/url_resolver.dart';
import 'video_aspect_geometry.dart';
import 'video_frame_image.dart';
import 'timeline_preview_session.dart';
import 'font_library.dart';
import 'file_hash.dart' show computeFileHeadMd5;
import 'screenshot_encoding.dart';

import 'package:nipaplay/utils/local_danmaku_file.dart';
import 'package:nipaplay/utils/local_danmaku_match.dart';
import 'package:nipaplay/utils/danmaku_track_timing.dart';
import 'package:nipaplay/utils/danmaku_track_merge.dart';
import 'package:nipaplay/services/dandanplay_comment_loader.dart';
import 'package:nipaplay/utils/danmaku_track_registry.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:nipaplay/constants/danmaku/mode.dart';
import 'package:nipaplay/utils/danmaku/style.dart';
// import 'package:fvp/mdk.dart';  // Commented out
import '../player_abstraction/player_abstraction.dart'; // <-- NEW IMPORT
import '../player_abstraction/hwdec_type.dart';
import '../player_abstraction/subtitle_track_selection.dart';
import '../player_abstraction/player_factory.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:nipaplay/security/credential_store.dart';
import 'package:nipaplay/constants/danmaku_color_presets.dart';
import 'package:nipaplay/constants/settings_keys.dart';
import 'package:window_manager/window_manager.dart';
import 'package:flutter/services.dart';
import 'package:universal_html/html.dart' as web_html;
// Added import for subtitle parser
import 'dart:io';
import 'dart:async';
import 'dart:collection';
import 'dart:ui' as ui;
import 'package:nipaplay/utils/storage_service.dart';
import 'package:nipaplay/utils/player_event_log.dart';
import 'package:path/path.dart' as p;

import 'globals.dart' as globals;
import 'dart:convert';
import 'package:crypto/crypto.dart' show sha256;
import 'package:nipaplay/services/dandanplay_service.dart';
// 带前缀的完整导入：part 文件里的跳过片头逻辑要用 http.get 直接打
// Bangumi / AniList 的公开接口（无需令牌，走 WebRemoteAccessService 代理）。
import 'package:nipaplay/services/dandanplay_http_client.dart' as ddp_http;
import 'package:nipaplay/services/dandanplay_http_client.dart'
    show DandanplayLoginRequired;
import 'package:nipaplay/widgets/dandanplay_login_notice.dart';
import 'package:nipaplay/services/danmaku_matching_service.dart';
import 'package:nipaplay/services/bangumi_service.dart';
import 'package:nipaplay/services/manual_danmaku_matcher.dart';
import 'package:nipaplay/services/auto_sync_service.dart';
import 'package:nipaplay/services/jellyfin_service.dart';
import 'package:nipaplay/services/emby_service.dart';
import 'package:nipaplay/services/emby_media_source_selection.dart';
import 'package:nipaplay/services/emby_media_preference_store.dart';
import 'package:nipaplay/services/emby_media_selection_resolver.dart';
import 'package:nipaplay/services/emby_player_menu_selection.dart';
import 'package:nipaplay/services/emby_track_application.dart';
import 'package:nipaplay/services/subtitle_service.dart';
import 'package:nipaplay/services/webdav_service.dart';
import 'package:nipaplay/services/remote_proxy_diagnostics.dart';
import 'package:nipaplay/services/jellyfin_playback_sync_service.dart';
import 'package:nipaplay/services/emby_playback_sync_service.dart';
import 'package:nipaplay/services/shared_remote_playback_sync_service.dart';
import 'package:nipaplay/services/web_remote_history_sync_service.dart';
import 'package:nipaplay/services/timeline_danmaku_service.dart'; // 导入时间轴弹幕服务
import 'package:nipaplay/services/danmaku_spoiler_filter_service.dart';
import 'package:nipaplay/services/player_remote_control_bridge.dart';
import 'package:nipaplay/services/playback_service.dart';
import 'package:nipaplay/services/episode_file_selection_service.dart';
import 'media_info_helper.dart';
import 'package:nipaplay/models/watch_history_model.dart';
import 'package:nipaplay/utils/playback_resume_policy.dart';
import 'package:nipaplay/models/jellyfin_transcode_settings.dart';
import 'package:nipaplay/models/danmaku_auto_load_strategy.dart';
import 'package:nipaplay/models/media_server_playback.dart';
import 'package:nipaplay/models/emby_media_selection.dart';
import 'package:nipaplay/models/playable_item.dart';
import 'package:nipaplay/models/playback_detail_context.dart';
import 'package:nipaplay/utils/media_identity_resolver.dart';
import 'package:nipaplay/models/watch_history_database.dart'; // 导入观看记录数据库
import 'package:image/image.dart' as img;
import 'package:nipaplay/themes/nipaplay/widgets/blur_snackbar.dart';
import 'package:nipaplay/themes/nipaplay/widgets/blur_dialog.dart';
import 'package:nipaplay/services/intro_skip/skip_segment.dart';
import 'package:nipaplay/services/intro_skip/danmaku_intro_detector.dart';
import 'package:nipaplay/services/intro_skip/aniskip_service.dart';
import 'package:nipaplay/services/intro_skip/skip_id_resolver.dart';
import 'package:nipaplay/services/intro_skip/episode_number_extractor.dart';
import 'package:nipaplay/services/web_remote_access_service.dart';
import 'package:nipaplay/utils/network_settings.dart';
import 'package:nipaplay/plugins/plugin_service.dart';
import 'package:nipaplay/plugins/danmaku/titan_danmaku_settings.dart';

import 'package:path_provider/path_provider.dart' as path_provider;
import 'package:nipaplay/utils/ios_container_path_fixer.dart';
// Added for getTemporaryDirectory
import 'package:crypto/crypto.dart';
import 'package:nipaplay/services/security_bookmark_service.dart';
import 'package:nipaplay/services/photo_library_service.dart';
import 'package:provider/provider.dart';
import '../providers/watch_history_provider.dart';
import '../providers/settings_provider.dart';
import 'danmaku_block_rules.dart';
import 'package:file_selector/file_selector.dart' show XFile;
import 'danmaku_xml_utils.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:screen_brightness/screen_brightness.dart'; // Added screen_brightness
import 'package:nipaplay/themes/nipaplay/widgets/brightness_indicator.dart'; // Added import for BrightnessIndicator widget
import 'package:nipaplay/themes/nipaplay/widgets/volume_indicator.dart'; // Added import for VolumeIndicator widget
import 'package:nipaplay/themes/nipaplay/widgets/seek_indicator.dart'; // Added import for SeekIndicator widget
import 'package:volume_controller/volume_controller.dart';

import 'subtitle_manager.dart'; // 导入字幕管理器
import 'audio_track_manager.dart'; // 导入外部音频管理器
import 'subtitle_language_utils.dart';
import 'package:nipaplay/services/file_picker_service.dart'; // Added import for FilePickerService
import 'package:nipaplay/utils/system_resource_monitor.dart';
import 'package:nipaplay/providers/ui_theme_provider.dart';
import 'decoder_manager.dart'; // 导入解码器管理器
import 'package:nipaplay/services/episode_navigation_service.dart'; // 导入剧集导航服务
import 'package:nipaplay/services/playback_source_service.dart';
import 'package:nipaplay/services/auto_next_episode_service.dart';
import 'screen_orientation_manager.dart';
import 'anime4k_shader_manager.dart';
import 'crt_shader_manager.dart';
// 导入MediaKitPlayerAdapter
import '../danmaku_abstraction/danmaku_kernel_factory.dart'; // 弹幕内核工厂
import 'package:nipaplay/danmaku_gpu/lib/gpu_danmaku_overlay.dart'; // 导入GPU弹幕覆盖层
import 'package:flutter/scheduler.dart'; // 添加Ticker导入
import 'danmaku_dialog_manager.dart'; // 导入弹幕对话框管理器
import 'player_kernel_manager.dart'; // 导入播放器内核管理器
import 'shared_remote_history_helper.dart';
import 'package:nipaplay/utils/watch_history_auto_match_helper.dart';
import 'media_source_utils.dart';
import 'package:nipaplay/l10n/app_locale_utils.dart';

part 'video_player_state/video_player_state_metadata.dart';
part 'video_player_state/video_player_state_initialization.dart';
part 'video_player_state/video_player_state_player_setup.dart';
part 'video_player_state/video_player_state_playback_controls.dart';
part 'video_player_state/video_player_state_capture.dart';
part 'video_player_state/video_player_state_preferences.dart';
part 'video_player_state/video_player_state_danmaku.dart';
part 'video_player_state/video_player_state_subtitles.dart';
part 'video_player_state/video_player_state_timeline_preview.dart';
part 'video_player_state/video_player_state_streaming.dart';
part 'video_player_state/video_player_state_navigation.dart';
part 'video_player_state/video_player_state_lifecycle.dart';
part 'video_player_state/video_player_state_chapters.dart';
part 'video_player_state/video_player_state_intro_skip.dart';

String _redactMediaUrlForLog(Object? value) {
  final text = value?.toString() ?? 'null';
  final uri = Uri.tryParse(text);
  if (uri == null || uri.userInfo.isEmpty) return text;
  return uri.replace(userInfo: '').toString();
}

enum SubtitleStyleOverrideMode { auto, none, scale, force }

enum SubtitleAlignX { left, center, right }

enum SubtitleAlignY { top, center, bottom }

enum PlayerStatus {
  idle, // 空闲状态
  loading, // 加载中
  recognizing, // 识别中
  ready, // 准备就绪
  playing, // 播放中
  paused, // 暂停
  error, // 错误
  disposed, // 已释放
}

enum PlaybackEndAction { autoNext, loop, pause, exitPlayer }

extension PlaybackEndActionDisplay on PlaybackEndAction {
  static PlaybackEndAction fromPrefs(String? value) {
    switch (value) {
      case 'pause':
        return PlaybackEndAction.pause;
      case 'exitPlayer':
        return PlaybackEndAction.exitPlayer;
      case 'loop':
        return PlaybackEndAction.loop;
      case 'autoNext':
      default:
        return PlaybackEndAction.autoNext;
    }
  }

  String get prefsValue {
    switch (this) {
      case PlaybackEndAction.autoNext:
        return 'autoNext';
      case PlaybackEndAction.loop:
        return 'loop';
      case PlaybackEndAction.pause:
        return 'pause';
      case PlaybackEndAction.exitPlayer:
        return 'exitPlayer';
    }
  }

  String get label {
    switch (this) {
      case PlaybackEndAction.autoNext:
        return '自动播放下一话';
      case PlaybackEndAction.loop:
        return '循环播放';
      case PlaybackEndAction.pause:
        return '播放完停留在本集';
      case PlaybackEndAction.exitPlayer:
        return '播放结束返回上一页';
    }
  }

  String get description {
    switch (this) {
      case PlaybackEndAction.autoNext:
        return '播放结束后自动倒计时并播放下一话';
      case PlaybackEndAction.loop:
        return '播放结束后从头开始循环播放';
      case PlaybackEndAction.pause:
        return '播放结束后保持在当前页面，不再自动跳转';
      case PlaybackEndAction.exitPlayer:
        return '播放结束后自动返回到视频列表或上一页';
    }
  }
}

enum ScreenshotSaveTarget { ask, photos, file }

/// 截图保存质量档（JPEG 质量；体积与清晰度取舍）
enum ScreenshotQuality { standard, high, ultra, max }

extension ScreenshotQualityDisplay on ScreenshotQuality {
  static ScreenshotQuality fromPrefs(int? value) {
    if (value == null) return ScreenshotQuality.ultra;
    if (value < 0 || value >= ScreenshotQuality.values.length) {
      return ScreenshotQuality.ultra;
    }
    return ScreenshotQuality.values[value];
  }

  int get prefsValue => index;

  int get jpegQuality => switch (this) {
        ScreenshotQuality.standard => 70,
        ScreenshotQuality.high => 85,
        ScreenshotQuality.ultra => 92,
        ScreenshotQuality.max => 100,
      };

  String get label => switch (this) {
        ScreenshotQuality.standard => '标准（体积最小）',
        ScreenshotQuality.high => '高清（推荐）',
        ScreenshotQuality.ultra => '超清（默认）',
        ScreenshotQuality.max => '极致（接近无损）',
      };
}

extension ScreenshotSaveTargetDisplay on ScreenshotSaveTarget {
  static ScreenshotSaveTarget fromPrefs(int? value) {
    if (value == null) return ScreenshotSaveTarget.file;
    if (value < 0 || value >= ScreenshotSaveTarget.values.length) {
      return ScreenshotSaveTarget.ask;
    }
    return ScreenshotSaveTarget.values[value];
  }

  int get prefsValue => index;

  String get label {
    switch (this) {
      case ScreenshotSaveTarget.ask:
        return '每次询问';
      case ScreenshotSaveTarget.photos:
        return '相册';
      case ScreenshotSaveTarget.file:
        return '文件';
    }
  }
}

class VideoPlayerState extends ChangeNotifier implements WindowListener {
  Future<bool> Function(String path)? nextLocalDanmakuLoader;
  Future<bool> Function(String path)? get nextSubtitleLoader => _subtitleManager.nextSubtitleLoader;
  set nextSubtitleLoader(Future<bool> Function(String path)? loader) {
    _subtitleManager.nextSubtitleLoader = loader;
  }
  Future<void> Function(String path, int? index, String? external)? nextSubtitleSelection;
  late Player _player;
  ValueListenable<bool>? _playerBuffering;
  Listenable? _subtitleTrackChanges;
  Listenable? _audioTrackChanges;
  StreamSubscription<Duration>? _durationChanges;

  Player get player => _player;
  set player(Player value) {
    _playerBuffering?.removeListener(_onPlayerBufferingChanged);
    _subtitleTrackChanges?.removeListener(_onPlayerSubtitleTrackChanged);
    _audioTrackChanges?.removeListener(_notifyListeners);
    unawaited(_durationChanges?.cancel());
    if (!identical(value, _erikaPlayerToConfigure)) {
      _erikaPlayerToConfigure = null;
    }
    _seekStepFrameRateEstimate = null;
    _player = value;
    _playerBuffering = value.buffering;
    _playerBuffering!.addListener(_onPlayerBufferingChanged);
    _subtitleTrackChanges = value.subtitleTrackChanges;
    _subtitleTrackChanges?.addListener(_onPlayerSubtitleTrackChanged);
    _audioTrackChanges = value.audioTrackChanges;
    _audioTrackChanges?.addListener(_notifyListeners);
    _durationChanges = value.durationChanges?.listen((duration) {
      if (_isDisposed || !identical(value, player)) return;
      // During playback the ticker reads duration and position together.
      if ((_status == PlayerStatus.ready || _status == PlayerStatus.paused) &&
          _updatePlaybackDuration(duration.inMilliseconds)) {
        _notifyListeners();
      }
    });
  }

  bool _updatePlaybackDuration(int milliseconds) {
    if (milliseconds <= 0 || milliseconds == _duration.inMilliseconds) {
      return false;
    }
    final previousDelay = subtitleDelaySeconds;
    final firstDuration = _duration <= Duration.zero;
    _duration = Duration(milliseconds: milliseconds);
    if (firstDuration) _refreshProvisionalSegments();
    _progress = _position.inMilliseconds / milliseconds;
    if ((previousDelay - subtitleDelaySeconds).abs() >= 0.0001) {
      unawaited(applySubtitleStylePreference());
    }
    return true;
  }

  void _onPlayerSubtitleTrackChanged() {
    if (_isDisposed) return;
    applyEmbeddedSubtitleOverlayKernelState();
    _notifyListeners();
  }

  bool get isBuffering => player.isBuffering;
  bool get isTimelinePreviewAvailable =>
      _timelinePreviewEnabled && _timelinePreviewSession != null;
  int get timelinePreviewRevision => _timelinePreviewSessionId;

  int? getTimelinePreviewBucket(Duration time) {
    if (!isTimelinePreviewAvailable) return null;
    return TimelinePreviewSession.bucketFor(time, _duration);
  }

  Future<String?> getTimelinePreview(Duration time) async {
    final bucket = getTimelinePreviewBucket(time);
    if (bucket == null) return null;
    return _timelinePreviewSession?.at(bucket);
  }

  int _dfmClockRevision = 0;
  int get dfmClockRevision => _dfmClockRevision;

  void _onPlayerBufferingChanged() {
    if (_isDisposed) return;
    // Preserve a short buffer/resume pair even when Flutter coalesces rebuilds.
    _dfmClockRevision++;
    if (hasVideo && _status == PlayerStatus.playing) {
      // Keep the existing scene on entry. On recovery accept the native
      // position once, even when it is behind the old interpolated clock.
      final mediaMs = isBuffering
          ? _playbackTimeMs.value
          : (_seekTargetMs ?? player.position.toDouble());
      _smoothAnchorMs = mediaMs;
      _smoothAnchorElapsedUs = _lastElapsedUs;
      _lastRawPlayerMs = player.position;
      _rawSpikeStreak = 0;
      _playbackTimeMs.value = mediaMs;
      debugPrint('[DFM-BUFFER] kernel=${player.getPlayerKernelName()} '
          'buffering=$isBuffering mediaMs=${mediaMs.toStringAsFixed(1)} '
          'seekRevision=$_seekRevision');
    }
    _notifyListeners();
  }
  BuildContext? _context;
  bool _isDisposed = false;
  bool _isBackgroundDanmakuLoading = false;
  int _playbackGeneration = 0;
  /// Changes whenever a new playback session starts, including a reload of
  /// the same video path.
  int get playbackGeneration => _playbackGeneration;
  int _sourceResolutionGeneration = 0;
  int get playbackRequestGeneration => _sourceResolutionGeneration;
  PlayableItem? _lastPlaybackRequest;
  PlayableItem? get lastPlaybackRequest => _lastPlaybackRequest;
  int _playbackIntentGeneration = 0;
  _PlaybackCommand? _pendingPlaybackCommand;
  int? _openingDanmakuDialogGeneration;
  int _dfmStartupGateToken = 0;
  Completer<void>? _dfmStartupGateCompleter;
  bool _isDfmStartupGatePending = false;
  int? _dandanplayLoginPromptGeneration;

  void _notifyListeners() {
    if (_isDisposed) {
      return;
    }
    notifyListeners();
  }

  StreamSubscription? _playerKernelChangeSubscription; // 播放器内核切换事件订阅
  StreamSubscription? _danmakuKernelChangeSubscription; // 弹幕内核切换事件订阅
  int _playerKernelSwapRequested = 0;
  int _playerKernelSwapApplied = 0;
  Future<void>? _playerKernelSwapDrain;
  // 内核热切换的 UI surface 重建代数：每次切换开始前自增，渲染层
  // （Texture / PlatformView / macOS 原生视图）以此作为 ValueKey——代数变化
  // 时 Flutter 强制销毁重建整棵 surface 子树，等效于"关闭页面重开"。
  // 没有它时 Texture 会跨内核实例被复用，旧内核的纹理句柄/平台视图
  // 状态残留在新内核的渲染路径上，是播放中切换闪退的一类根因。
  int _playerSurfaceGeneration = 0;
  int get playerSurfaceGeneration => _playerSurfaceGeneration;

  /// 内核热切换开始时调用：surface 代数自增并广播，渲染层 ValueKey 变化
  /// → Flutter 销毁旧 surface 子树（Texture/PlatformView），新内核起播后
  /// 以全新 Widget 生命周期挂载。热切换导致的渲染层闪退由此类别清零。
  void beginKernelSurfaceSwap() {
    _playerSurfaceGeneration++;
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    notifyListeners();
  }

  PlayerStatus _status = PlayerStatus.idle;
  List<String> _statusMessages = []; // 修改为列表存储多个状态消息
  bool _isStartupMessageFlowActive = false;
  // SRT 字幕拖动激活标志：拖动期间屏蔽音量/亮度/进度手势，避免误触
  bool _subtitleDragActive = false;
  // 进后台前是否在播放（用于回前台自动续播）
  bool _wasPlayingBeforeBackground = false;
  // SRT 编辑框可见标志：框可见/字幕拖动中屏蔽长按倍速
  bool _subtitleEditBoxVisible = false;
  bool get subtitleEditBoxVisible => _subtitleEditBoxVisible;
  void setSubtitleEditBoxVisible(bool visible) {
    if (_subtitleEditBoxVisible == visible) return;
    _subtitleEditBoxVisible = visible;
    _notifyListeners();
  }
  bool _showControls = true;
  bool _showRightMenu = false; // 控制右侧菜单显示状态
  final String _desktopHoverSettingsMenuEnabledKey =
      'desktop_hover_settings_menu_enabled';
  bool _desktopHoverSettingsMenuEnabled = false; // 默认关闭（桌面端）
  final String _instantHidePlayerUiEnabledKey =
      'instant_hide_player_ui_enabled';
  bool _instantHidePlayerUiEnabled = false; // 默认关闭（桌面端）
  final String _playerTopSkipButtonVisibleKey =
      'player_top_skip_button_visible';
  final String _playerTopResizeButtonVisibleKey =
      'player_top_resize_button_visible';
  final String _playerTopFrameStepButtonsVisibleKey =
      'player_top_frame_step_buttons_visible';
  bool _playerTopSendDanmakuButtonVisible = true;
  bool _playerTopSkipButtonVisible = false;
  bool _playerTopResizeButtonVisible = false;
  bool _playerTopFrameStepButtonsVisible = false;
  bool _showPlayerMenuQuickControls = false;
  // MKV 章节标记开关：显示 MKV 自带章节在进度条上的分割线标记/当前章节高亮/点击跳转
  final String _chapterMarkersEnabledKey = 'chapter_markers_enabled';
  bool _chapterMarkersEnabled = true; // 默认开启
  bool _isFullscreen = false;
  Rect? _macOSWindowHostedVideoRect;
  double _progress = 0.0;
  Duration _duration = Duration.zero;
  Duration _position = Duration.zero;
  int _bufferedPositionMs = 0;
  // 跳过片头 / 片尾：按区间类型分槽存放的生效区间（由 VideoPlayerStateSkipSegments 维护）。
  //
  // 必须是「分槽」而不是单个字段：AniSkip 一次会同时给出 OP 和 ED 两段，
  // 用单字段会让后写入的覆盖先写入的，导致片头区间凭空消失。
  // 槽位内部再做 rank 合并（手动 > 媒体服务器 > AniSkip > 弹幕 > 启发式）。
  final Map<SkipSegmentKind, SkipSegment> _skipSegments = {};
  // 跳过片头功能总开关：控制是否分析弹幕并显示「跳过片头」按钮
  final String _introSkipEnabledKey = 'intro_skip_enabled';
  bool _introSkipEnabled = true; // 默认开启
  String? _error;
  (String, String)? _errorStageTag;
  final bool _isErrorStopping = false; // <<< ADDED THIS FIELD
  double _aspectRatio = 16 / 9; // 默认16:9，但会根据视频实际比例更新
  String? _currentVideoPath;
  String? _currentActualPlayUrl; // 存储实际播放URL，用于判断转码状态
  PlaybackSession? _currentPlaybackSession;
  EmbyResolvedTrackBundle? _currentEmbyTrackSelection;
  String? _currentEmbyAccountKey;
  int _lastPlaybackStartMs = 0; // 播放开始时间（用于流媒体缓冲期容错）
  static const int _streamingInvalidDataGraceMs = 8000; // 流媒体无效时长容错期
  final Map<String, int?> _jellyfinServerSubtitleSelections = {};
  final Map<String, bool> _jellyfinServerSubtitleBurnInSelections = {};
  final Map<String, int?> _embyServerSubtitleSelections = {};
  final Map<String, bool> _embyServerSubtitleBurnInSelections = {};
  final Map<String, int?> _jellyfinServerAudioSelections = {};
  final Map<String, int?> _embyServerAudioSelections = {};
  String _danmakuOverlayKey = 'idle'; // 弹幕覆盖层的稳定key
  Timer? _uiUpdateTimer; // UI更新定时器（包含位置保存和数据持久化功能）
  // 观看记录节流：记录上一次更新所处的10秒分桶，避免同一时间窗内重复写DB与通知Provider
  int _lastHistoryUpdateBucket = -1;
  // （保留占位，若未来要做更细粒度同步节流可再启用）
  //  新增：Ticker相关字段
  Ticker? _uiUpdateTicker;
  int _lastTickTime = 0;
  // 节流：UI刷新与位置保存
  int _lastUiNotifyMs = 0; // 上次UI刷新时间
  int _lastSaveTimeMs = 0; // 上次保存时间
  int _lastSavedPositionMs = -1; // 上次已持久化的位置
  final int _uiUpdateIntervalMs = 120; // UI刷新最小间隔（约8.3fps）
  final int _positionSaveIntervalMs = 3000; // 位置保存最小间隔
  final int _positionSaveDeltaThresholdMs = 2000; // 位置保存位移阈值
  // 高频时间轴：提供给弹幕的独立时间源（毫秒）
  // 使用 Ticker elapsed 插值实现微秒精度，消除 player.position 整数ms导致的频闪
  // Ticker.elapsed 与 vsync 精确同步，比 DateTime.now()（~1ms精度）更适合弹幕渲染
  final ValueNotifier<double> _playbackTimeMs = ValueNotifier<double>(0);
  double _smoothAnchorMs = 0.0; // 上次锚定的播放位置（ms）
  int _smoothAnchorElapsedUs = 0; // 锚定时的 Ticker elapsed（微秒）
  int _lastRawPlayerMs = -1; // 上次 player.position 原始值，用于检测变化
  // [MDK-SPIKE-GUARD] MDK 缓冲抖动时 position 会瞬时前跳数秒又回落，
  // 连续采样计数：<3 视为尖刺拒绝追锚，>=3 视为真实跳变接受。
  int _rawSpikeStreak = 0;
// [MDK-EOF-GUARD] 连续采样确认片尾，防 position 尖刺/无效 duration 误杀播放
int _exactEndStreak = 0;
  int _lastElapsedUs = 0; // 最近一次 Ticker elapsed（微秒），供 seek 时使用
  int _lastDiagFrameSkipTimeMs = 0; // [NEXT-DIAG] FRAME SKIP 日志节流：上次输出时间（ms）
  int _lastStallDiagPositionMs = -1; // [停滞诊断] 上次真实位置
  int _lastStallDiagAtMs = 0; // [停滞诊断] 位置变化时间
  int _lastStallDiagLoggedAtMs = 0; // [停滞诊断] 上次打点时间
  int _diagBaselineFrameUs = 0; // [NEXT-DIAG] 自适应帧间隔基线（取最小帧间隔）
  int _diagFrameSampleCount = 0; // [NEXT-DIAG] 基线采样帧数
  int _lastDiagRoundTimeMs = 0; // [DRIFT-ROUND-DIAG] 根因A诊断：round舍入误差日志节流
  int _lastDiagPtmBackwardMs = 0; // [PTM-BACKWARD-DIAG] playbackTimeMs回退日志节流
  int _lastDiagDriftSnapMs = 0; // [DRIFT-SNAP-DIAG] 大漂移对齐日志节流
  double? _seekTargetMs; // seek 目标位置，player.position 追上后清除
  bool _anchorSetBySeek =
      false; //  标记 _smoothAnchorMs 是否由 seek/loop 操作设置（区分首帧加载 vs seek 后旧 playerMs）
  double? _pausedPlaybackTimeMs; // 暂停时保存的 playbackTimeMs，用于恢复时平滑衔接
  Timer? _hideControlsTimer;
  Timer? _hideMouseTimer;
  Timer? _autoHideTimer;
  Timer? _screenshotTimer; // 添加截图定时器
  bool _isControlsHovered = false;
  bool _controlsVisibilityLocked = false;
  bool _isSeeking = false;
  int _seekRevision = 0;
  _FrameSteps? _frameSteps;
  int _mdkNearEndLastPositionMs = -1;
  int _mdkNearEndStalledSinceMs = 0;
  final FocusNode _focusNode = FocusNode();
  final GlobalKey screenshotBoundaryKey = GlobalKey(
    debugLabel: 'player_screenshot_boundary',
  );
  bool _isCapturingScreenshot = false;
  // 截图/GIF 导出时是否包含弹幕与字幕（由截图对话框临时切换）
  bool _screenshotCaptureIncludesDanmaku = true;
  bool _screenshotCaptureIncludesSubtitles = true;
  // 截图时裁剪视频画面外的黑边（letterbox/pillarbox），默认开启
  bool _screenshotCropLetterbox = true;
  // 视频画面尺寸模式（适应/填充/拉伸/16:9/4:3），默认适应
  VideoAspectMode _videoAspectMode = VideoAspectMode.contain;
  /// 视频画面尺寸模式（适应/填充/拉伸/16:9/4:3）。
  VideoAspectMode get videoAspectMode => _videoAspectMode;
  final String _videoAspectModeKey = 'video_aspect_mode';
  // 软解输出颜色格式（空=内核默认），mdk 走 video.decoder 属性
    String _softDecodePixelFormat = '';
    final String _softDecodePixelFormatKey = 'soft_decode_pixel_format';
    // 硬解模式（mpv hwdec 值，照搬 PiliPlus），默认自动
    HwDecType _hwdecMode = HwDecType.auto;
    final String _hwdecModeKey = 'hwdec_mode';
  final String _screenshotIncludeDanmakuKey = 'screenshot_include_danmaku';
  final String _screenshotIncludeSubtitlesKey = 'screenshot_include_subtitles';
  final String _screenshotCropLetterboxKey = 'screenshot_crop_letterbox';
  bool get screenshotCaptureIncludesDanmaku =>
      _screenshotCaptureIncludesDanmaku;
  bool get screenshotCaptureIncludesSubtitles =>
      _screenshotCaptureIncludesSubtitles;
  bool get screenshotCropLetterbox => _screenshotCropLetterbox;
  /// Window-hosted native video is composited outside Flutter's clip/scale tree.
  bool get supportsVideoAspectModes {
    if (player.usesWindowOverlayVideoSurface) return false;
    if (kIsWeb || !player.prefersPlatformVideoSurface) return true;
    if (defaultTargetPlatform == TargetPlatform.macOS) {
      return Platform.environment['NIPAPLAY_MACOS_HDR_USE_APPKIT_VIEW'] == '1' ||
          Platform.environment['NIPAPLAY_DISABLE_MACOS_WINDOW_OVERLAY'] == '1';
    }
    if (defaultTargetPlatform == TargetPlatform.windows) {
      return Platform.environment['NIPAPLAY_DISABLE_WINDOWS_WINDOW_OVERLAY'] ==
          '1';
    }
    return true;
  }

  // 截图帧合成期间（_isCapturingScreenshot=true）且设置不含弹幕/字幕时，
  // 弹幕层与字幕叠层临时隐藏——只影响截图帧，不影响正常观看。
  bool get shouldHideDanmakuForScreenshot =>
      _isCapturingScreenshot && !_screenshotCaptureIncludesDanmaku;
  bool get shouldHideSubtitlesForScreenshot =>
      _isCapturingScreenshot && !_screenshotCaptureIncludesSubtitles;

  // 添加重置标志，防止在重置过程中更新历史记录
  Future<void>? _playerResetFuture;
  ({int generation, bool switchingKernel})? _pendingPlayerExit;
  bool get _isResetting => _pendingPlayerExit != null;
  Player? _erikaPlayerToConfigure;
  final String _lastVideoKey = 'last_video_path';
  final String _lastPositionKey = 'last_video_position';
  final String _videoPositionsKey = 'video_positions';
  final String _playbackEndActionKey = 'playback_end_action';
  final String _autoNextCountdownSecondsKey = 'auto_next_countdown_seconds';
  final String _screenshotSaveDirectoryKey = 'screenshot_save_directory';
  final String _screenshotSaveTargetKey = 'screenshot_save_target';
  String? _screenshotSaveDirectory;
  ScreenshotSaveTarget _screenshotSaveTarget = ScreenshotSaveTarget.file;
  final String _screenshotQualityKey = 'screenshot_quality';
  ScreenshotQuality _screenshotQuality = ScreenshotQuality.ultra;
  final String _screenshotFormatKey = 'screenshot_format';
  ScreenshotFormat _screenshotFormat = ScreenshotFormat.jpeg;

  Duration? _lastSeekPosition; // 添加这个字段来记录最后一次seek的位置
  PlaybackEndAction _playbackEndAction = PlaybackEndAction.autoNext;
  int _autoNextCountdownSeconds =
      AutoNextEpisodeService.defaultCountdownSeconds;
  List<Map<String, dynamic>> _danmakuList = [];
  int _danmakuListVersion = 0;
  int _remoteDanmakuRevision = 0;
  int _danmakuReadyGeneration = -1;
  // Only a requested but not yet installed track needs retry on handoff.
  ({int generation, double? offset})? _missingRemoteDanmaku;
  int _manualDanmakuDialog = 0;
  final _matchHistoryWrites = <String, Future<void>>{};
  int _locallySentDanmakuRevision = 0;
  int _locallySentDanmakuListVersion = -1;
  Map<String, dynamic>? _locallySentDanmaku;
  bool _locallySentDanmakuDisplayable = false;

  // 多轨道弹幕系统
  final Map<String, Map<String, dynamic>> _danmakuTracks = {};
  final Map<String, bool> _danmakuTrackEnabled = {};
  final double _controlBarHeight = 20.0; // 固定高度
  final String _minimalProgressBarEnabledKey = 'minimal_progress_bar_enabled';
  bool _minimalProgressBarEnabled = false; // 默认关闭
  final String _minimalProgressBarColorKey = 'minimal_progress_bar_color';
  int _minimalProgressBarColor = 0xFFFF7274; // 默认颜色 #ff7274
  bool _showDanmakuDensityChart = false; // 默认关闭弹幕密度曲线图
  final String _precacheBufferSizeMbKey = 'player_precache_buffer_size_mb';
  int _precacheBufferSizeMb = PlayerFactory.defaultPrecacheBufferSizeMb;
  final String _precacheBufferDurationSecondsKey =
      'player_precache_buffer_duration_seconds';
  int _precacheBufferDurationSeconds = 4;
  final String _timelinePreviewEnabledKey = 'timeline_preview_enabled';
  final String _useHardwareDecoderKey = 'use_hardware_decoder';
  bool _useHardwareDecoder = true;

  WatchHistoryProvider? _resolveWatchHistoryProvider() {
    final context = _context;
    if (context != null && context.mounted) {
      try {
        return context.read<WatchHistoryProvider>();
      } catch (_) {}
    }
    final rootContext = globals.navigatorKey.currentState?.overlay?.context;
    if (rootContext != null) {
      try {
        return rootContext.read<WatchHistoryProvider>();
      } catch (_) {}
    }
    return null;
  }

  bool _timelinePreviewEnabled = false; // 默认关闭时间轴缩略图
  int _timelinePreviewSessionId = 0;
  TimelinePreviewSession? _timelinePreviewSession;
  double _danmakuOpacity = 1.0; // 默认透明度
  bool _danmakuVisible = true; // 默认显示弹幕
  bool _hasExplicitDanmakuVisibility = false;
  bool _mergeDanmaku = false; // 默认不合并弹幕
  bool _danmakuStacking = false; // 默认不启用弹幕堆叠
  bool _danmakuRandomColorEnabled = false; // 默认关闭随机染色

  final String _anime4kProfileKey = 'anime4k_profile';
  Anime4KProfile _anime4kProfile = Anime4KProfile.off;
  List<String> _anime4kShaderPaths = const <String>[];
  final Map<String, String> _anime4kRecommendedMpvOptions = const {
    'scale': 'ewa_lanczossharp',
    'cscale': 'ewa_lanczossoft',
    'dscale': 'mitchell',
    'sigmoid-upscaling': 'yes',
    'deband': 'yes',
    'scale-antiring': '0.7',
  };
  final Map<String, String> _anime4kDefaultMpvOptions = const {
    'scale': 'bilinear',
    'cscale': 'bilinear',
    'dscale': 'mitchell',
    'sigmoid-upscaling': 'no',
    'deband': 'no',
    'scale-antiring': '0.0',
  };
  final String _doubleResolutionPlaybackKey = 'double_resolution_playback';
  bool _doubleResolutionPlaybackEnabled = false;
  final String _erikaUpscalerModeKey = 'erika_upscaler_mode';
  PlayerUpscalerMode _erikaUpscalerMode = PlayerUpscalerMode.off;
  String _erikaUpscalerModelPath = '';
  final String _crtProfileKey = 'crt_profile';
  CrtProfile _crtProfile = CrtProfile.off;
  List<String> _crtShaderPaths = const <String>[];

  // 弹幕类型屏蔽
  bool _blockTopDanmaku = false; // 默认不屏蔽顶部弹幕
  bool _blockBottomDanmaku = false; // 默认不屏蔽底部弹幕
  bool _blockScrollDanmaku = false; // 默认不屏蔽滚动弹幕

  // 时间轴告知弹幕轨道状态
  bool _isTimelineDanmakuEnabled = true;

  // 弹幕屏蔽词
  List<String> _danmakuBlockWords = []; // 弹幕屏蔽词列表
  List<String> _pluginDanmakuBlockWords = [];
  DanmakuBlockRules _danmakuRules = DanmakuBlockRules(const []);
  VoidCallback? _pluginServiceListener;
  PluginService? _pluginService;
  int _totalDanmakuCount = 0; // 添加一个字段来存储总弹幕数

  // 防剧透模式
  bool _spoilerPreventionEnabled = false;
  bool _isSpoilerDanmakuAnalyzing = false;
  String? _spoilerDanmakuAnalysisHash;
  String? _spoilerDanmakuRunningAnalysisHash;
  Set<String> _spoilerDanmakuTexts = <String>{};
  Timer? _spoilerDanmakuAnalysisDebounceTimer;
  String? _spoilerDanmakuPendingAnalysisHash;
  _SpoilerAiRequestConfig? _spoilerDanmakuPendingRequestConfig;
  List<String>? _spoilerDanmakuPendingTexts;
  String? _spoilerDanmakuPendingTargetVideoPath;

  // 防剧透 AI 设置
  bool _spoilerAiUseCustomKey = true; // 兼容旧设置，固定为自定义接口
  SpoilerAiApiFormat _spoilerAiApiFormat = SpoilerAiApiFormat.openai;
  String _spoilerAiApiUrl = '';
  String _spoilerAiApiKey = '';
  String _spoilerAiModel = 'gpt-5';
  double _spoilerAiTemperature = 0.5;
  bool _spoilerAiDebugPrintResponse = false;

  // 弹幕字体大小设置
  double _danmakuFontSize = 0.0; // 默认为0表示使用系统默认值
  // 当前播放布局的临时字号比例，不写入用户设置。
  double _danmakuPresentationScale = 1.0;
  Timer? _danmakuFontSizePersistenceTimer;
  String _danmakuFontFilePath = '';
  String _danmakuFontFamily = '';
  DanmakuOutlineStyle _danmakuOutlineStyle = globals.isMobilePlatform
      ? DanmakuOutlineStyle.stroke
      : DanmakuOutlineStyle.uniform;
  DanmakuShadowStyle _danmakuShadowStyle = globals.isMobilePlatform
      ? DanmakuShadowStyle.none
      : DanmakuShadowStyle.strong;
  double _next2DanmakuOutlineWidth = globals.isTvOS
      ? defaultTvOSErikaDanmakuOutlineWidthLevel
      : defaultDanmakuOutlineWidthLevel;
  TitanDanmakuSettings _titanDanmakuSettings = const TitanDanmakuSettings();
  final Completer<void> _initialDanmakuSettingsReady = Completer<void>();
  Timer? _titanDanmakuSettingsPersistenceTimer;
  static const double minSubtitleScale = 0.5;
  static const double maxSubtitleScale = 2.5;
  static const double defaultSubtitleScale = 1.0;
  static const double subtitleDelayQuickAdjustRangeSeconds = 30.0;
  static const double subtitleDelayStep = 0.1;
  static const double defaultSubtitleDelaySeconds = 0.0;
  static const double defaultSubtitlePosition = 100.0;
  // 允许拖出屏幕（Align y 可 >1 文本在屏幕外下方，<0 在上方）
  // 0=顶部 100=底部（与面板文字描述一致；历史遗留的 -20/120 边界取自
  // 早期拖动卡边的 bug，分块拖动修复后不再需要越界余量）
  static const double minSubtitlePosition = 0.0;
  static const double maxSubtitlePosition = 100.0;
  static const double defaultSubtitleMarginX = 0.0;
  static const double defaultSubtitleMarginY = 0.0;
  static const double defaultSubtitleOpacity = 1.0;
  static const double defaultSubtitleBorderSize = 3.0;
  static const double defaultSubtitleShadowOffset = 0.0;
  static const int defaultSubtitleColorValue = 0xFFFFFFFF;
  static const int defaultSubtitleBorderColorValue = 0xFF000000;
  static const int defaultSubtitleShadowColorValue = 0xFF000000;
  static const SubtitleStyleOverrideMode defaultSubtitleOverrideMode =
      SubtitleStyleOverrideMode.auto;
  static const SubtitleAlignX defaultSubtitleAlignX = SubtitleAlignX.center;
  static const SubtitleAlignY defaultSubtitleAlignY = SubtitleAlignY.bottom;
  final String _subtitleScaleKey = 'subtitle_scale';
  final String _srtSubtitleScaleKey = 'srt_subtitle_scale';
  final String _subtitleDelayKey = 'subtitle_delay_seconds';
  final String _subtitlePositionKey = 'subtitle_position';
  final String _subtitleAlignXKey = 'subtitle_align_x';
  final String _subtitleAlignYKey = 'subtitle_align_y';
  final String _subtitleMarginXKey = 'subtitle_margin_x';
  final String _subtitleMarginYKey = 'subtitle_margin_y';
  final String _subtitleOpacityKey = 'subtitle_opacity';
  final String _subtitleBorderSizeKey = 'subtitle_border_size';
  final String _subtitleShadowOffsetKey = 'subtitle_shadow_offset';
  final String _subtitleBoldKey = 'subtitle_bold';
  final String _subtitleItalicKey = 'subtitle_italic';
  final String _subtitleColorKey = 'subtitle_color';
  final String _subtitleBorderColorKey = 'subtitle_border_color';
  final String _subtitleShadowColorKey = 'subtitle_shadow_color';
  final String _subtitleFontNameKey = 'subtitle_font_name';
  final String _subtitleFontDirKey = 'subtitle_font_dir';
  final String _subtitleOverrideModeKey = 'subtitle_override_mode';
    final String _srtSubtitleDelayKey = 'srt_subtitle_delay';
    double _subtitleScale = defaultSubtitleScale;
  // 已注册进 Flutter 引擎的字幕字体文件路径（FontLoader 重复加载同一族会抛错）
  static final Set<String> _registeredSubtitleRuntimeFontPaths = <String>{};
  static final Map<String, Future<String?>> _loadingSubtitleFonts = {};
  static bool _subtitleFontRegistrationWarned = false;
  double _srtSubtitleScale = defaultSubtitleScale;
  double _subtitleDelaySeconds = defaultSubtitleDelaySeconds;
  double _srtSubtitleDelaySeconds = defaultSubtitleDelaySeconds;
  double _subtitlePosition = defaultSubtitlePosition;
  SubtitleAlignX _subtitleAlignX = defaultSubtitleAlignX;
  SubtitleAlignY _subtitleAlignY = defaultSubtitleAlignY;
  double _subtitleMarginX = defaultSubtitleMarginX;
  double _subtitleMarginY = defaultSubtitleMarginY;
  double _subtitleOpacity = defaultSubtitleOpacity;
  double _subtitleBorderSize = defaultSubtitleBorderSize;
  double _subtitleShadowOffset = defaultSubtitleShadowOffset;
  bool _subtitleBold = false;
  bool _subtitleItalic = false;
  int _subtitleColorValue = defaultSubtitleColorValue;
    int _subtitleBorderColorValue = defaultSubtitleBorderColorValue;
    int _subtitleShadowColorValue = defaultSubtitleShadowColorValue;
    // 外挂叠层独立颜色（默认白）——长按外挂的调色板设这里，
    // 不影响字幕设置面板颜色（那只管内嵌轨 sub-color）
    int _externalSubtitleColorValue = 0xFFFFFFFF;
      final String _externalSubtitleColorKey = 'external_subtitle_color';
      // 外挂叠层独立字体（默认空=系统字体）——长按外挂选字体设这里，
      // 不影响播放器设置（subtitleFontName 只管内嵌 sub-font）
      String _externalSubtitleFontName = '';
      final String _externalSubtitleFontNameKey = 'external_subtitle_font_name';
  String _subtitleFontName = '';
  String _subtitleFontDir = '';
  SubtitleStyleOverrideMode _subtitleOverrideMode = defaultSubtitleOverrideMode;

  // 内嵌字幕整块移动模式（双语不重叠）：开启后内核只解码不渲染
  // （sub-visibility=no），App 按 sub-text 轮询取文本整块渲染——位置
  // 滑块移动整个字幕块（行距永不收拢）、水平边距按屏幕像素生效。
  bool _embeddedSubtitleOverlayMode = false;
  final String _embeddedSubtitleOverlayModeKey = 'embedded_subtitle_overlay_mode';
  String _embeddedSubtitleOverlayText = '';
  int _lastEmbeddedSubTextPollMs = 0;

  // 弹幕轨道显示区域设置
  double _danmakuDisplayArea =
      1.0; // 默认全屏显示（0.0=单行，1.0=全屏，0.67=2/3，0.33=1/3，0.25=1/4，0.125=1/8）

  // 弹幕速度设置
  final double _minDanmakuSpeedMultiplier = 0.5;
  final double _maxDanmakuSpeedMultiplier = 2.0;
  final double _baseDanmakuScrollDurationSeconds = 10.0;
  double _danmakuSpeedMultiplier = 1.0; // 默认标准速度

  // DFM+ 弹幕轨道间距比例设置
  double _danmakuDfmPlusTrackGap = 0.15;

  bool _rememberDanmakuOffset = false; // 是否在切换视频时保留手动弹幕偏移
  double _manualDanmakuOffset = 0.0; // 手动设置的弹幕偏移
  double _autoDanmakuOffset = 0.0; // 弹弹Play自动匹配的时间偏移

  // 添加播放速度相关状态
  static const double minPlaybackRate = 0.01;
  static const double maxPlaybackRate = 5.0;
  static const double defaultSeekStepFrameRate = 24.0;
  static const double fallbackSeekStepMaxSeconds = 600.0;
  static const double seekStepComparisonEpsilon = 0.0005;
  final String _playbackRateKey = 'playback_rate';
  double _playbackRate = 1.0; // 默认1倍速
  bool _isSpeedBoostActive = false; // 是否正在倍速播放（长按状态）
  double _normalPlaybackRate = 1.0; // 正常播放速度
  final String _speedBoostRateKey = 'speed_boost_rate';
  double _speedBoostRate = 2.0; // 长按倍速播放的倍率，默认2倍速

  // 快进快退时间设置
  final String _seekStepSecondsKey = 'seek_step_seconds';
  double _seekStepSeconds = 10.0; // 默认10秒
  double? _seekStepFrameRateEstimate;
  ({Player player, int generation, Future<void> read})? _seekStepFrameRateRead;

  // 跳过时间设置
  final String _skipSecondsKey = 'skip_seconds';
  int _skipSeconds = 90; // 默认90秒
  final String _pauseOnBackgroundKey = 'pause_on_background';
  bool _pauseOnBackground = globals.isMobilePlatform;

  dynamic danmakuController; // 添加弹幕控制器属性
  Duration _videoDuration = Duration.zero; // 添加视频时长状态
  bool _isFullscreenTransitioning = false;
  String? _currentThumbnailPath; // 添加当前缩略图路径
  String? _currentVideoHash; // 缓存当前视频的哈希值，避免重复计算
  bool _isCapturingFrame = false; // 是否正在截图，避免并发截图
  Completer<void>? _screenshotCompleter; // 截图完成信号，用于 resetPlayer 等待截图结束
  bool _mutedForExit = false; // 退出流程中是否静音了播放器
  final List<VoidCallback> _thumbnailUpdateListeners = []; // 缩略图更新监听器列表
  String? _animeTitle; // 添加动画标题属性
  String? _episodeTitle; // 添加集数标题属性
  bool _isEpisodeNavigating = false; // 防止重复切集
  bool _navigationDialogVisible = false; // 控制切集对话框

  // 从 historyItem 传入的弹幕 ID（用于保持弹幕关联）
  int? _episodeId; // 存储从 historyItem 传入的 episodeId
  int? _animeId; // 存储从 historyItem 传入的 animeId
  _SkipLookup? _skipLookup;
  int _introAnalysisRevision = 0;
  WatchHistoryItem? _initialHistoryItem; // 记录首次传入的历史记录，便于初始化时复用元数据
  PlaybackDetailContext? _playbackDetailContext;
  String? _currentMediaKey;
  final PlaybackPlaylistCache _playbackPlaylistCache = PlaybackPlaylistCache();

  // 字幕管理器
  late SubtitleManager _subtitleManager;

  // 外部音频管理器
  late AudioTrackManager _audioTrackManager;

  // Screen Brightness Control
  double _currentBrightness =
      0.5; // Default, will be updated by _loadInitialBrightness
  double _initialDragBrightness = 0.5; // To store brightness when drag starts
  bool _isBrightnessIndicatorVisible = false;
  Timer? _brightnessIndicatorTimer;
  OverlayEntry? _brightnessOverlayEntry; // <<< ADDED THIS LINE

  // Volume Control State
  static const Duration _volumeSaveDebounceDuration = Duration(
    milliseconds: 400,
  );
  final String _playerVolumeKey = 'player_volume';
  double _volumeBoost = 1.0;
  bool get supportsVolumeBoost =>
      !kIsWeb &&
      (player.getPlayerKernelName() == 'MDK' ||
          player.getPlayerKernelName() == 'Media Kit');
  double get volumeBoost => supportsVolumeBoost ? _volumeBoost : 1.0;

  Future<void> setVolumeBoost(double value) async {
    if (!supportsVolumeBoost || !value.isFinite) return;
    _volumeBoost = value.clamp(1.0, 2.0);
    applyPlayerVolume();
    _notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await SettingsAccess.persist('player_volume_boost', () => prefs.setDouble('player_volume_boost', _volumeBoost));
  }

  void applyPlayerVolume() {
    player.volume = (_useSystemVolume ? 1.0 : _currentVolume) * volumeBoost;
  }

  double _currentVolume = 0.5; // Default volume
  double _initialDragVolume = 0.5;
  bool _isVolumeIndicatorVisible = false;
  Timer? _volumeIndicatorTimer;
  OverlayEntry? _volumeOverlayEntry;
  Timer? _volumePersistenceTimer;
  VolumeController? _systemVolumeController;
  StreamSubscription<double>? _systemVolumeSubscription;
  bool _isSystemVolumeUpdating = false;
  double? _pendingSystemVolume;
  bool _isDrainingSystemVolumeQueue = false;

  // 播放自动全屏
  final String _autoFullscreenEnabledKey = 'auto_fullscreen_enable';
  bool _autoFullscreenEnabled = false;

  bool get _useSystemVolume => globals.isMobilePlatform && !kIsWeb;

  void _queueSystemVolumeUpdate(double volume) {
    if (!_useSystemVolume) return;
    if (_systemVolumeController == null) return;
    _pendingSystemVolume = volume.clamp(0.0, 1.0);
    if (_isDrainingSystemVolumeQueue) return;
    _isDrainingSystemVolumeQueue = true;
    unawaited(_drainSystemVolumeQueue());
  }

  Future<void> _drainSystemVolumeQueue() async {
    try {
      while (true) {
        final double? target = _pendingSystemVolume;
        if (target == null) return;
        _pendingSystemVolume = null;
        await _setSystemVolume(target);
      }
    } finally {
      _isDrainingSystemVolumeQueue = false;
      final double? remaining = _pendingSystemVolume;
      if (remaining != null) {
        _queueSystemVolumeUpdate(remaining);
      }
    }
  }

  void _ensurePlayerVolumeMatchesPlatformPolicy() {
    if (!_useSystemVolume) return;
    try {
      // 系统音量只控制设备音量；额外增益仅应用在播放内核中。
      if ((player.volume - volumeBoost).abs() > 0.0001) {
        applyPlayerVolume();
      }
    } catch (_) {}
  }

  // Horizontal Seek Drag State
  bool _isSeekingViaDrag = false;
  Duration _dragSeekStartPosition = Duration.zero;
  double _accumulatedDragDx = 0.0;
  Timer?
      _seekIndicatorTimer; // For showing a temporary seek UI (not implemented yet)
  OverlayEntry?
      _seekOverlayEntry; // For a temporary seek UI (not implemented yet)
  Duration _dragSeekTargetPosition =
      Duration.zero; // To show target position during drag
  bool _isSeekIndicatorVisible = false; // <<< ADDED THIS LINE

  // 右边缘悬浮菜单状态
  bool _isRightEdgeHovered = false;
  Timer? _rightEdgeHoverTimer;
  OverlayEntry? _hoverSettingsMenuOverlay;

  // 加载状态相关
  bool _isInFinalLoadingPhase = false; // 是否处于最终加载阶段，用于优化动画性能

  // 解码器管理器
  late DecoderManager _decoderManager;

  bool _hasInitialScreenshot = false; // 添加标记跟踪是否已进行第一次播放截图
  bool _needsAnime4KSurfaceScaleRefresh = false;
  int _anime4kSurfaceScaleRequestId = 0;

  // 平板设备菜单栏隐藏状态
  bool _isAppBarHidden = false;

  // 新增回调：当发生严重播放错误且应弹出时调用
  Function()? onSeriousPlaybackErrorAndShouldPop;
  bool _playbackErrorDialogRequested = false;

  // 获取菜单栏隐藏状态
  bool get isAppBarHidden => _isAppBarHidden;
  bool get useHardwareDecoder => _useHardwareDecoder;

  // 检查是否为平板设备（使用globals中的判定逻辑）
  bool get isTablet => globals.isTablet;

  bool get _usesWindowsPlatformVideoSurface =>
      !kIsWeb && Platform.isWindows && player.prefersPlatformVideoSurface;

  /// Windows 上的 Media Kit (libmpv) 内核：暂停态对其渲染管线取帧
  /// （snapshot）会冻死 platform 线程，暂停后的截图路径必须跳过。
  bool get _isWindowsMediaKitKernel =>
      !kIsWeb && Platform.isWindows && player.getPlayerKernelName() == 'Media Kit';

  VideoPlayerState() {
    ApplicationSettings.video = this;
    // 创建临时播放器实例，后续会被 _initialize 中的异步创建替换
    player = Player();
    _ensurePlayerVolumeMatchesPlatformPolicy();
    _subtitleManager = SubtitleManager(player: player);
    // 菜单挂载/移除外挂 ASS 等入口只经过 SubtitleManager，在这里统一同步
    // 整块字幕模式的内核开关。
    _subtitleManager.onExternalSubtitleActivationChanged =
        () => applyEmbeddedSubtitleOverlayKernelState();
    _audioTrackManager = AudioTrackManager(player: player);
    _decoderManager = DecoderManager(player: player);
    onExternalSubtitleAutoLoaded = _onExternalSubtitleAutoLoaded;
    PlayerRemoteControlBridge.instance.attach(this);
    unawaited(_initialize().whenComplete(() {
      // Do not leave the renderer waiting if initialization exits early.
      if (!_initialDanmakuSettingsReady.isCompleted) {
        _initialDanmakuSettingsReady.complete();
      }
    }));
  }

  @visibleForTesting
  VideoPlayerState.forSettings(
    Player suppliedPlayer, {
    PlayerStatus initialStatus = PlayerStatus.idle,
    Duration initialDuration = Duration.zero,
    String? initialVideoPath,
  }) {
    _currentVideoPath = initialVideoPath;
    _status = initialStatus;
    _duration = initialDuration;
    player = suppliedPlayer;
    _subtitleManager = SubtitleManager(player: player);
    _audioTrackManager = AudioTrackManager(player: player);
    _decoderManager = DecoderManager(player: player);
    ApplicationSettings.video = this;
    PlayerRemoteControlBridge.instance.attach(this);
  }

  void _scheduleVolumePersistence({bool immediate = false}) {
    _volumePersistenceTimer?.cancel();
    if (immediate) {
      _volumePersistenceTimer = null;
      unawaited(_savePlayerVolumePreference(_currentVolume));
      return;
    }
    _volumePersistenceTimer = Timer(_volumeSaveDebounceDuration, () {
      _volumePersistenceTimer = null;
      unawaited(_savePlayerVolumePreference(_currentVolume));
    });
  }

  void _scheduleDanmakuFontSizePersistence({bool immediate = false}) {
    _danmakuFontSizePersistenceTimer?.cancel();
    if (immediate) {
      _danmakuFontSizePersistenceTimer = null;
      unawaited(_saveDanmakuFontSizePreference(_danmakuFontSize));
      return;
    }
    _danmakuFontSizePersistenceTimer = Timer(
      const Duration(milliseconds: 250),
      () {
        _danmakuFontSizePersistenceTimer = null;
        unawaited(_saveDanmakuFontSizePreference(_danmakuFontSize));
      },
    );
  }

  Future<void> _saveDanmakuFontSizePreference(double fontSize) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await SettingsAccess.persist(SettingsKeys.danmakuFontSize, () => prefs.setDouble(SettingsKeys.danmakuFontSize, fontSize));
    } catch (e) {
      debugPrint('[VideoPlayerState] 保存弹幕字号失败: $e');
    }
  }

  void _scheduleTitanDanmakuSettingsPersistence({bool immediate = false}) {
    _titanDanmakuSettingsPersistenceTimer?.cancel();
    if (immediate) {
      _titanDanmakuSettingsPersistenceTimer = null;
      unawaited(_saveTitanDanmakuSettingsPreference(_titanDanmakuSettings));
      return;
    }
    _titanDanmakuSettingsPersistenceTimer = Timer(
      const Duration(milliseconds: 250),
      () {
        _titanDanmakuSettingsPersistenceTimer = null;
        unawaited(_saveTitanDanmakuSettingsPreference(_titanDanmakuSettings));
      },
    );
  }

  Future<void> _saveTitanDanmakuSettingsPreference(
    TitanDanmakuSettings settings,
  ) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await SettingsAccess.persist(SettingsKeys.titanDanmakuSettings, () => prefs.setString(
        SettingsKeys.titanDanmakuSettings,
        jsonEncode(settings.toJson()),
      ));
    } catch (e) {
      debugPrint('[VideoPlayerState] 保存 Titan 弹幕设置失败: $e');
    }
  }

  Future<void> _savePlayerVolumePreference(double volume) async {
    if (_useSystemVolume) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await SettingsAccess.persist(_playerVolumeKey,
          () => prefs.setDouble(_playerVolumeKey, volume.clamp(0.0, 1.0)));
    } catch (e) {
      debugPrint('保存播放器音量失败: $e');
    }
  }

  Future<void> _initializeSystemVolumeController() async {
    if (!_useSystemVolume) return;
    try {
      _systemVolumeController ??= VolumeController.instance;
      _systemVolumeController!.showSystemUI = false;
      _systemVolumeSubscription?.cancel();
      _systemVolumeSubscription = _systemVolumeController!.addListener(
        _handleExternalSystemVolumeChange,
        // 初始音量由 _loadInitialVolume 主动读取，避免初始化阶段回调打乱持久化/恢复逻辑。
        fetchInitialVolume: false,
      );
    } catch (e) {
      debugPrint('初始化系统音量控制失败: $e');
    }
  }

  void _handleExternalSystemVolumeChange(double volume) {
    if (!_useSystemVolume) return;
    if (_isSystemVolumeUpdating) return;
    final double normalized = volume.clamp(0.0, 1.0);
    if ((_currentVolume - normalized).abs() < 0.001) {
      return;
    }
    _currentVolume = normalized;
    _initialDragVolume = normalized;
    _ensurePlayerVolumeMatchesPlatformPolicy();
    _showVolumeIndicator();
    _scheduleVolumePersistence();
    notifyListeners();
  }

  Future<void> _setSystemVolume(double volume) async {
    if (!_useSystemVolume || _isDisposed) return;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle == AppLifecycleState.paused ||
        lifecycle == AppLifecycleState.hidden ||
        lifecycle == AppLifecycleState.detached) {
      _pendingSystemVolume = null;
      return;
    }
    if (_systemVolumeController == null) return;
    _isSystemVolumeUpdating = true;
    try {
      await _systemVolumeController!.setVolume(volume.clamp(0.0, 1.0));
    } catch (e) {
      debugPrint('设置系统音量失败: $e');
    } finally {
      Future.microtask(() {
        _isSystemVolumeUpdating = false;
      });
    }
  }

  // Getters
  Rect? get macOSWindowHostedVideoRect => _macOSWindowHostedVideoRect;
  Rect? get windowHostedVideoRect => _macOSWindowHostedVideoRect;
  PlayerStatus get status => _status;
  List<String> get statusMessages => _statusMessages;
  bool get showControls => _showControls;
  bool get usesAppleNativePlatformVideoSurface =>
      !kIsWeb &&
      (Platform.isMacOS || Platform.isIOS) &&
      player.prefersPlatformVideoSurface;
  bool get usesMacOSNativePlatformVideoSurface =>
      !kIsWeb && Platform.isMacOS && player.prefersPlatformVideoSurface;

  int get effectiveUiUpdateIntervalMs {
    if (!usesAppleNativePlatformVideoSurface) {
      return _uiUpdateIntervalMs;
    }
    if (!_showControls && !_isSeeking) {
      return 1000;
    }
    return 250;
  }

  void setWindowHostedVideoRect(Rect? rect) {
    final normalizedRect = rect == null || rect.isEmpty
        ? null
        : Rect.fromLTWH(rect.left, rect.top, rect.width, rect.height);
    if (_rectsMatch(_macOSWindowHostedVideoRect, normalizedRect)) {
      return;
    }
    _macOSWindowHostedVideoRect = normalizedRect;
    notifyListeners();
  }

  void setMacOSWindowHostedVideoRect(Rect? rect) {
    setWindowHostedVideoRect(rect);
  }

  bool _rectsMatch(Rect? a, Rect? b) {
    if (a == null || b == null) {
      return a == b;
    }
    return (a.left - b.left).abs() < 0.01 &&
        (a.top - b.top).abs() < 0.01 &&
        (a.width - b.width).abs() < 0.01 &&
        (a.height - b.height).abs() < 0.01;
  }

  bool get isDisposed => _isDisposed;
  int get dfmStartupGateToken => _dfmStartupGateToken;
  bool get isDfmStartupGatePending => _isDfmStartupGatePending;

  void completeDfmStartupGate(int token) {
    if (!_isDfmStartupGatePending || token != _dfmStartupGateToken) return;
    _finishDfmStartupMessage(successful: true);
    final completer = _dfmStartupGateCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.complete();
    }
  }

  int _beginDfmStartupGate() {
    _cancelDfmStartupGate();
    _dfmStartupGateToken++;
    _dfmStartupGateCompleter = Completer<void>();
    _isDfmStartupGatePending = true;
    return _dfmStartupGateToken;
  }

  void _cancelDfmStartupGate() {
    final completer = _dfmStartupGateCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.complete();
    }
    _dfmStartupGateCompleter = null;
    _isDfmStartupGatePending = false;
  }

  Future<bool> _waitForDfmStartupGate(int token) async {
    final completer = _dfmStartupGateCompleter;
    if (completer == null || token != _dfmStartupGateToken) return false;
    var ready = false;
    try {
      await completer.future.timeout(const Duration(seconds: 4));
      ready = token == _dfmStartupGateToken && !_isDisposed;
    } on TimeoutException {
      debugPrint('DFM+ startup prewarm timed out; continuing playback');
      _finishDfmStartupMessage(successful: false);
    } finally {
      if (token == _dfmStartupGateToken) {
        _dfmStartupGateCompleter = null;
        _isDfmStartupGatePending = false;
        _notifyListeners();
      }
    }
    return ready;
  }

  void _finishDfmStartupMessage({required bool successful}) {
    const pending = '全舰弹幕装填...';
    final index = _statusMessages.lastIndexOf(pending);
    if (index < 0) return;
    _statusMessages[index] = '$pending${successful ? '[完成]' : '[失败]'}';
    _notifyListeners();
  }

  bool get showRightMenu => _showRightMenu;
  bool get desktopHoverSettingsMenuEnabled => _desktopHoverSettingsMenuEnabled;
  bool get instantHidePlayerUiEnabled => _instantHidePlayerUiEnabled;

  /// MKV 章节标记是否启用（进度条分割线标记 + 当前章节高亮 + 点击分割线跳转）。
  bool get chapterMarkersEnabled => _chapterMarkersEnabled;
  bool get isFullscreen => _isFullscreen;
  double get progress => _progress;
  int get bufferedPosition => _bufferedPositionMs;
  double get bufferedProgress {
    final durationMs = _duration.inMilliseconds;
    if (durationMs <= 0) {
      return 0.0;
    }
    final raw = _bufferedPositionMs / durationMs;
    if (raw.isNaN || raw.isInfinite) {
      return _progress.clamp(0.0, 1.0).toDouble();
    }
    final clamped = raw.clamp(0.0, 1.0).toDouble();
    return clamped < _progress ? _progress : clamped;
  }

  Duration get duration => _duration;
  Duration get position => _position;
  String? get error => _error;

  /// The playback step that set [error], for as long as that error stands.
  String? get errorStage {
    final tag = _errorStageTag;
    return tag != null && tag.$2 == _error ? tag.$1 : null;
  }

  void _tagError(String stage) {
    final error = _error;
    _errorStageTag = error == null ? null : (stage, error);
  }

  double get aspectRatio => _aspectRatio;
  bool get hasVideo =>
      _status == PlayerStatus.ready ||
      _status == PlayerStatus.playing ||
      _status == PlayerStatus.paused;
  bool get isPaused => _status == PlayerStatus.paused;
  FocusNode get focusNode => _focusNode;
  PlaybackEndAction get playbackEndAction => _playbackEndAction;
  int get autoNextCountdownSeconds => _autoNextCountdownSeconds;
  String? get screenshotSaveDirectory => _screenshotSaveDirectory;
  ScreenshotSaveTarget get screenshotSaveTarget => _screenshotSaveTarget;
  ScreenshotQuality get screenshotQuality => _screenshotQuality;
  ScreenshotFormat get screenshotFormat => _screenshotFormat;
  List<Map<String, dynamic>> get danmakuList => _danmakuList;
  int get danmakuListVersion => _danmakuListVersion;
  int get locallySentDanmakuRevision => _locallySentDanmakuRevision;
  int get locallySentDanmakuListVersion => _locallySentDanmakuListVersion;
  Map<String, dynamic>? get locallySentDanmaku => _locallySentDanmaku;
  bool get locallySentDanmakuDisplayable => _locallySentDanmakuDisplayable;
  Map<String, Map<String, dynamic>> get danmakuTracks => _danmakuTracks;
  Map<String, bool> get danmakuTrackEnabled => _danmakuTrackEnabled;
  double get controlBarHeight => _controlBarHeight;
  bool get minimalProgressBarEnabled => _minimalProgressBarEnabled;
  Color get minimalProgressBarColor => Color(_minimalProgressBarColor);
  bool get showDanmakuDensityChart => _showDanmakuDensityChart;
  int get precacheBufferSizeMb => _precacheBufferSizeMb;
  int get precacheBufferDurationSeconds => _precacheBufferDurationSeconds;
  double get danmakuOpacity => _danmakuOpacity; // 获取弹幕透明度
  bool get danmakuVisible => _danmakuVisible;
  bool get mergeDanmaku => _mergeDanmaku;
  double get danmakuFontSize => _danmakuFontSize;
  String get danmakuFontFilePath => _danmakuFontFilePath;
  String get danmakuFontFamily => _danmakuFontFamily;
  DanmakuOutlineStyle get danmakuOutlineStyle => _danmakuOutlineStyle;

  // 弹幕描边是否启用（仅在描边样式不为 none 且描边宽度大于 0 时启用）
  bool get danmakuOutlineEnabled =>
      _danmakuOutlineStyle != DanmakuOutlineStyle.none &&
      _next2DanmakuOutlineWidth > 0.0;

  DanmakuShadowStyle get danmakuShadowStyle => _danmakuShadowStyle;
  double get next2DanmakuOutlineWidth => _next2DanmakuOutlineWidth;
  TitanDanmakuSettings get titanDanmakuSettings => _titanDanmakuSettings;
  Future<void> get initialDanmakuSettingsReady =>
      _initialDanmakuSettingsReady.future;
  double get subtitleScale => _subtitleScale;
  double get srtSubtitleScale => _srtSubtitleScale;
  double get subtitleDelayCustomLimitSeconds {
    final durationSeconds = _duration.inMilliseconds / 1000;
    if (durationSeconds <= 0) {
      return subtitleDelayQuickAdjustRangeSeconds;
    }
    return durationSeconds.toDouble();
  }

  bool get hasSubtitleDelayDurationLimit => _duration.inMilliseconds > 0;
  bool get autoFullscreenEnabled => _autoFullscreenEnabled;
  bool get playerTopSendDanmakuButtonVisible =>
      _playerTopSendDanmakuButtonVisible;
  bool get playerTopSkipButtonVisible => _playerTopSkipButtonVisible;
  bool get playerTopResizeButtonVisible => _playerTopResizeButtonVisible;
  bool get playerTopFrameStepButtonsVisible =>
      _playerTopFrameStepButtonsVisible;
  bool get showPlayerMenuQuickControls => _showPlayerMenuQuickControls;

  double _resolveSubtitleDelaySecondsForCurrentVideo(double value) {
    final limit = subtitleDelayCustomLimitSeconds;
    return value.clamp(-limit, limit).toDouble();
  }

  double clampSubtitleDelayToCurrentVideoDuration(double value) {
    return _resolveSubtitleDelaySecondsForCurrentVideo(value);
  }

  double get subtitleDelaySeconds =>
      _resolveSubtitleDelaySecondsForCurrentVideo(_subtitleDelaySeconds);

  /// SRT 独立时轴偏移（秒），不与 ASS 冲突
  double get srtSubtitleDelaySeconds => _srtSubtitleDelaySeconds;

  /// 当前外挂字幕是否为 SRT（决定 overlay 用哪套时轴/交互）
  bool get currentExternalSubtitleIsSrt {
    final path = getActiveExternalSubtitlePath();
    if (path == null || path.isEmpty) return false;
    final ext = p.extension(path).toLowerCase();
    // .vtt 兼容：jellyfin/emby 远程字幕常为 vtt，与 SRT 同样走叠层+独立时轴
    return ext == '.srt' || ext == '.vtt';
  }

  double? _parseSeekStepFrameRateNumericToken(String value) {
    final directNumber = double.tryParse(value);
    if (directNumber != null && directNumber.isFinite && directNumber > 0) {
      return directNumber;
    }

    final fractionMatch = RegExp(
      r'^([0-9]+(?:\.[0-9]+)?)\s*/\s*([0-9]+(?:\.[0-9]+)?)$',
    ).firstMatch(value);
    if (fractionMatch == null) return null;

    final numerator = double.tryParse(fractionMatch.group(1) ?? '');
    final denominator = double.tryParse(fractionMatch.group(2) ?? '');
    if (numerator == null ||
        denominator == null ||
        !numerator.isFinite ||
        !denominator.isFinite ||
        denominator <= 0) {
      return null;
    }

    final fps = numerator / denominator;
    if (fps.isFinite && fps > 0) {
      return fps;
    }
    return null;
  }

  double? _parseSeekStepFrameRateValue(dynamic value) {
    if (value == null) return null;
    if (value is num) {
      final fps = value.toDouble();
      if (fps.isFinite && fps > 0) {
        return fps;
      }
      return null;
    }
    if (value is String) {
      final trimmed = value.trim().toLowerCase();
      if (trimmed.isEmpty) return null;

      final directValue = _parseSeekStepFrameRateNumericToken(trimmed);
      if (directValue != null) {
        return directValue;
      }

      final labeledFractionMatch = RegExp(
            r'([0-9]+(?:\.[0-9]+)?)\s*/\s*([0-9]+(?:\.[0-9]+)?)\s*(?:fps|frames?\s*(?:/|per)\s*second|frame\s*rate|framerate)',
          ).firstMatch(trimmed) ??
          RegExp(
            r'(?:fps|frames?\s*(?:/|per)\s*second|frame\s*rate|framerate)[\s:=]*([0-9]+(?:\.[0-9]+)?)\s*/\s*([0-9]+(?:\.[0-9]+)?)',
          ).firstMatch(trimmed);
      if (labeledFractionMatch != null) {
        final numerator = double.tryParse(labeledFractionMatch.group(1) ?? '');
        final denominator = double.tryParse(
          labeledFractionMatch.group(2) ?? '',
        );
        if (numerator != null &&
            denominator != null &&
            numerator.isFinite &&
            denominator.isFinite &&
            denominator > 0) {
          final fps = numerator / denominator;
          if (fps.isFinite && fps > 0) {
            return fps;
          }
        }
      }

      final labeledMatch = RegExp(
            r'([0-9]+(?:\.[0-9]+)?)\s*(?:fps|frames?\s*(?:/|per)\s*second|frame\s*rate|framerate)',
          ).firstMatch(trimmed) ??
          RegExp(
            r'(?:fps|frames?\s*(?:/|per)\s*second|frame\s*rate|framerate)[\s:=]*([0-9]+(?:\.[0-9]+)?)',
          ).firstMatch(trimmed);
      if (labeledMatch != null) {
        final fps = double.tryParse(labeledMatch.group(1) ?? '');
        if (fps != null && fps.isFinite && fps > 0) {
          return fps;
        }
      }
    }
    return null;
  }

  double? _extractSeekStepFrameRate(Map<String, dynamic> info) {
    Map<String, dynamic> toStringKeyedMap(dynamic raw) {
      if (raw is Map) {
        return raw.map(
          (dynamic key, dynamic value) => MapEntry(key.toString(), value),
        );
      }
      return <String, dynamic>{};
    }

    final mpvProperties = toStringKeyedMap(info['mpvProperties']);
    final directCandidates = <dynamic>[
      mpvProperties['container-fps'],
      mpvProperties['estimated-vf-fps'],
      info['fps'],
      info['frameRate'],
    ];
    for (final candidate in directCandidates) {
      final parsed = _parseSeekStepFrameRateValue(candidate);
      if (parsed != null) {
        return parsed;
      }
    }

    final videoEntries = info['video'];
    if (videoEntries is List) {
      for (final entry in videoEntries) {
        final mapEntry = toStringKeyedMap(entry);
        final parsed = _parseSeekStepFrameRateValue(mapEntry['fps']) ??
            _parseSeekStepFrameRateValue(mapEntry['frameRate']) ??
            _parseSeekStepFrameRateValue(mapEntry['frame_rate']) ??
            _parseSeekStepFrameRateValue(mapEntry['raw']);
        if (parsed != null) {
          return parsed;
        }
      }
    }

    final videoParams = toStringKeyedMap(info['videoParams']);
    return _parseSeekStepFrameRateValue(videoParams['fps']) ??
        _parseSeekStepFrameRateValue(videoParams['frameRate']);
  }

  String _trimTrailingZerosForDisplay(String value) {
    if (!value.contains('.')) return value;
    return value
        .replaceFirst(RegExp(r'0+$'), '')
        .replaceFirst(RegExp(r'\.$'), '');
  }

  String formatSeekStepSecondsValue(double value) {
    final safeValue = value.isFinite ? value : 0.0;
    if ((safeValue - safeValue.roundToDouble()).abs() <
        seekStepComparisonEpsilon) {
      return safeValue.round().toString();
    }
    final decimals = safeValue < 1 ? 3 : 2;
    return _trimTrailingZerosForDisplay(safeValue.toStringAsFixed(decimals));
  }

  double? _trackFrameRate(Player target) {
    final kernel = target.getPlayerKernelName();
    if (kernel != 'MDK' &&
        kernel != 'Media Kit' &&
        kernel != 'Erika' &&
        kernel != 'Video Player') {
      return null;
    }
    final fps = target.mediaInfo.video?.firstOrNull?.codec.frameRate;
    return fps != null && fps.isFinite && fps > 0 ? fps : null;
  }

  double get seekStepFrameRate {
    final estimate = _seekStepFrameRateEstimate;
    if (estimate != null) return estimate;
    final trackFps = _trackFrameRate(player);
    if (trackFps != null) return trackFps;
    if (player.getPlayerKernelName() == 'Media Kit') {
      return defaultSeekStepFrameRate;
    }
    return _extractSeekStepFrameRate(player.getDetailedMediaInfo()) ??
        defaultSeekStepFrameRate;
  }

  Future<void> refreshSeekStepFrameRateEstimate() {
    if (_isDisposed || !hasVideo) return Future.value();
    final target = player;
    final generation = _playbackGeneration;
    final pending = _seekStepFrameRateRead;
    if (pending != null &&
        identical(target, pending.player) &&
        generation == pending.generation) {
      return pending.read;
    }
    final read = _readSeekStepFrameRate(target, generation).whenComplete(() {
      final pending = _seekStepFrameRateRead;
      if (pending != null &&
          identical(target, pending.player) &&
          generation == pending.generation) {
        _seekStepFrameRateRead = null;
      }
    });
    _seekStepFrameRateRead =
        (player: target, generation: generation, read: read);
    return read;
  }

  Future<void> _readSeekStepFrameRate(Player target, int generation) async {
    try {
      var detected = _trackFrameRate(target);
      if (detected == null) {
        if (target.getPlayerKernelName() == 'Media Kit') {
          final values = await target.readNativeProperties(const [
            'container-fps',
            'estimated-vf-fps',
          ]);
          detected = _extractSeekStepFrameRate({'mpvProperties': values});
        } else {
          detected = _extractSeekStepFrameRate(
              await target.getDetailedMediaInfoAsync());
        }
      }
      if (!_ownsPlaybackCommand(target, generation) ||
          !hasVideo ||
          detected == null ||
          !detected.isFinite ||
          detected <= 0) {
        return;
      }
      final previous = _seekStepFrameRateEstimate;
      if (previous != null &&
          (previous - detected).abs() < seekStepComparisonEpsilon) {
        return;
      }
      _seekStepFrameRateEstimate = detected;
      _notifyListeners();
    } catch (_) {
      // Missing frame-rate data leaves the default step available.
    }
  }

  double get seekStepMinSeconds {
    final max = seekStepMaxSeconds;
    final frameSeconds = 1 / seekStepFrameRate;
    final safeFrameSeconds = frameSeconds.isFinite && frameSeconds > 0
        ? frameSeconds
        : (1 / defaultSeekStepFrameRate);
    if (max <= 0) {
      return safeFrameSeconds;
    }
    return safeFrameSeconds.clamp(0.001, max).toDouble();
  }

  double get seekStepMaxSeconds {
    final durationSeconds = _duration.inMilliseconds / 1000;
    if (durationSeconds <= 0) {
      return fallbackSeekStepMaxSeconds;
    }
    return durationSeconds.toDouble();
  }

  bool get hasSeekStepDurationLimit => _duration.inMilliseconds > 0;

  double _resolveSeekStepSecondsForCurrentVideo(double value) {
    final max = seekStepMaxSeconds;
    if (max <= 0) {
      return seekStepMinSeconds;
    }
    final min = seekStepMinSeconds.clamp(0.001, max).toDouble();
    return value.clamp(min, max).toDouble();
  }

  double clampSeekStepToCurrentVideoDuration(double value) {
    return _resolveSeekStepSecondsForCurrentVideo(value);
  }

  bool isFrameSeekStepValue(double value) =>
      (value - seekStepMinSeconds).abs() < seekStepComparisonEpsilon;

  String formatSeekStepLabel(
    double value, {
    bool preferFrameLabel = false,
    bool includeFrameApproximation = false,
  }) {
    final resolved = _resolveSeekStepSecondsForCurrentVideo(value);
    final secondsLabel = '${formatSeekStepSecondsValue(resolved)} 秒';
    if (preferFrameLabel && isFrameSeekStepValue(resolved)) {
      if (includeFrameApproximation) {
        return '1 帧（约 $secondsLabel）';
      }
      return '1 帧';
    }
    return secondsLabel;
  }

  double get seekStepSeconds =>
      _resolveSeekStepSecondsForCurrentVideo(_seekStepSeconds);

  Duration get seekStepDuration {
    final milliseconds = (seekStepSeconds * 1000).round();
    return Duration(milliseconds: milliseconds <= 0 ? 1 : milliseconds);
  }

  String get seekStepDisplayLabel =>
      formatSeekStepLabel(seekStepSeconds, preferFrameLabel: true);

  String get seekStepSummaryLabel => formatSeekStepLabel(
        seekStepSeconds,
        preferFrameLabel: true,
        includeFrameApproximation: true,
      );

  double get subtitleDelaySliderMinSeconds {
    final limit = subtitleDelayCustomLimitSeconds;
    final current = subtitleDelaySeconds;
    return (current - subtitleDelayQuickAdjustRangeSeconds)
        .clamp(-limit, limit)
        .toDouble();
  }

  double get subtitleDelaySliderMaxSeconds {
    final limit = subtitleDelayCustomLimitSeconds;
    final current = subtitleDelaySeconds;
    return (current + subtitleDelayQuickAdjustRangeSeconds)
        .clamp(-limit, limit)
        .toDouble();
  }

  int get subtitleDelaySliderDivisions {
    final span = subtitleDelaySliderMaxSeconds - subtitleDelaySliderMinSeconds;
    if (span <= 0) return 1;
    return (span / subtitleDelayStep).round().clamp(1, 600);
  }

  double get subtitlePosition => _subtitlePosition;
  SubtitleAlignX get subtitleAlignX => _subtitleAlignX;
  SubtitleAlignY get subtitleAlignY => _subtitleAlignY;
  double get subtitleMarginX => _subtitleMarginX;
  double get subtitleMarginY => _subtitleMarginY;
  double get subtitleOpacity => _subtitleOpacity;
  double get subtitleBorderSize => _subtitleBorderSize;
  double get subtitleShadowOffset => _subtitleShadowOffset;
  bool get subtitleBold => _subtitleBold;
  bool get subtitleItalic => _subtitleItalic;
  Color get subtitleColor => Color(_subtitleColorValue);
    Color get subtitleBorderColor => Color(_subtitleBorderColorValue);
    Color get subtitleShadowColor => Color(_subtitleShadowColorValue);
    Color get externalSubtitleColor => Color(_externalSubtitleColorValue);
  String get externalSubtitleFontName => _externalSubtitleFontName;
  String get subtitleFontName => _subtitleFontName;
  String get subtitleFontDir => _subtitleFontDir;
  SubtitleStyleOverrideMode get subtitleOverrideMode => _subtitleOverrideMode;
  double get danmakuDisplayArea => _danmakuDisplayArea;
  double get danmakuSpeedMultiplier => _danmakuSpeedMultiplier;
  double get danmakuDfmPlusTrackGap => _danmakuDfmPlusTrackGap;
  double get danmakuScrollDurationSeconds =>
      _baseDanmakuScrollDurationSeconds / _danmakuSpeedMultiplier;
  bool get danmakuStacking => _danmakuStacking;
  bool get danmakuRandomColorEnabled => _danmakuRandomColorEnabled;
  bool get rememberDanmakuOffset => _rememberDanmakuOffset;
  double get manualDanmakuOffset => _manualDanmakuOffset;
  double get autoDanmakuOffset => _autoDanmakuOffset;
  bool get pauseOnBackground => _pauseOnBackground;
  Anime4KProfile get anime4kProfile => _anime4kProfile;
  bool get isAnime4KEnabled => _anime4kProfile != Anime4KProfile.off;
  bool get isAnime4KSupported => _supportsAnime4KForCurrentPlayer();
  bool get doubleResolutionPlaybackEnabled => _doubleResolutionPlaybackEnabled;
  bool get isDoubleResolutionSupported => _supportsAnime4KForCurrentPlayer();
  PlayerUpscalerMode get erikaUpscalerMode => _erikaUpscalerMode;
  String get erikaUpscalerModelPath => _erikaUpscalerModelPath;
  bool get isErikaUpscalerSupported => _supportsErikaUpscalerForCurrentPlayer();
  List<String> get anime4kShaderPaths => List.unmodifiable(_anime4kShaderPaths);
  CrtProfile get crtProfile => _crtProfile;
  bool get isCrtEnabled => _crtProfile != CrtProfile.off;
  bool get isCrtSupported => _supportsAnime4KForCurrentPlayer();
  List<String> get crtShaderPaths => List.unmodifiable(_crtShaderPaths);
  Duration get videoDuration => _videoDuration;
  String? get currentVideoPath => _currentVideoPath;
  String? get currentMediaKey => _currentMediaKey;
  String? get currentActualPlayUrl => _currentActualPlayUrl; // 当前实际播放URL

  /// 当前已解析的媒体源 URL（实际播放地址优先，回退视频路径）；
  /// 截图/GIF 导出等需要直链的功能使用。
  String? get currentResolvedMediaSource {
    final actual = _currentActualPlayUrl?.trim();
    if (actual != null && actual.isNotEmpty) {
      final resolved = MediaSourceUtils.resolveRemotePathToUrl(actual);
      if (resolved != null && resolved.trim().isNotEmpty) return resolved;
    }

    final identityPath = _currentVideoPath?.trim();
    if (identityPath == null || identityPath.isEmpty) return null;
    return MediaSourceUtils.resolveRemotePathToUrl(identityPath);
  }
  PlaybackSession? get currentPlaybackSession => _currentPlaybackSession;
  EmbyResolvedTrackBundle? get currentEmbyTrackSelection =>
      _currentEmbyTrackSelection;
  String get danmakuOverlayKey => _danmakuOverlayKey; // 弹幕覆盖层的稳定key
  String? get animeTitle => _animeTitle; // 添加动画标题getter
  String? get episodeTitle => _episodeTitle; // 添加集数标题getter
  int? get animeId => _animeId; // 添加动画ID getter
  int? get episodeId => _episodeId; // 添加剧集ID getter
  PlaybackDetailContext? get playbackDetailContext => _playbackDetailContext;
  String? get loadingCoverImageUrl {
    final animeId = _animeId;
    if (animeId != null && animeId > 0) {
      final cachedUrl =
          BangumiService.instance.getAnimeDetailsFromMemory(animeId)?.imageUrl;
      if (_isNetworkImageUrl(cachedUrl)) return cachedUrl;
    }

    final detailUrl = _playbackDetailContext?.imageUrl;
    if (_isNetworkImageUrl(detailUrl)) return detailUrl;
    final historyUrl = _initialHistoryItem?.thumbnailPath;
    return _isNetworkImageUrl(historyUrl) ? historyUrl : null;
  }

  bool _isNetworkImageUrl(String? value) {
    final uri = Uri.tryParse(value?.trim() ?? '');
    return uri != null && (uri.scheme == 'http' || uri.scheme == 'https');
  }

  PlaybackDetailContext? get animeDetailContext {
    final detailContext = _playbackDetailContext;
    if (detailContext == null) return null;
    if (detailContext.isIdentified) return detailContext;

    final matchedAnimeId = _animeId;
    if (matchedAnimeId == null || matchedAnimeId <= 0) return null;
    return detailContext.withAnimeMatch(
      animeId: matchedAnimeId,
      title: _animeTitle,
    );
  }

  bool hasJellyfinServerAudioSelection(String itemId) =>
      _jellyfinServerAudioSelections.containsKey(itemId);

  int? getJellyfinServerAudioSelection(String itemId) =>
      _jellyfinServerAudioSelections[itemId];

  void setJellyfinServerAudioSelection(String itemId, int? index) {
    if (_jellyfinServerAudioSelections[itemId] == index) return;
    _jellyfinServerAudioSelections[itemId] = index;
    notifyListeners();
  }

  bool hasEmbyServerAudioSelection(String itemId) =>
      _embyServerAudioSelections.containsKey(itemId);

  int? getEmbyServerAudioSelection(String itemId) =>
      _embyServerAudioSelections[itemId];

  void setEmbyServerAudioSelection(String itemId, int? index) {
    if (_embyServerAudioSelections[itemId] == index) return;
    _embyServerAudioSelections[itemId] = index;
    notifyListeners();
  }

  // 获取时间轴告知弹幕轨道状态
  bool get isTimelineDanmakuEnabled => _isTimelineDanmakuEnabled;

  bool get spoilerPreventionEnabled => _spoilerPreventionEnabled;
  bool get spoilerAiUseCustomKey => _spoilerAiUseCustomKey;
  SpoilerAiApiFormat get spoilerAiApiFormat => _spoilerAiApiFormat;
  String get spoilerAiApiUrl => _spoilerAiApiUrl;
  String get spoilerAiApiKey => _spoilerAiApiKey;
  bool get spoilerAiHasApiKey => _spoilerAiApiKey.trim().isNotEmpty;
  bool get spoilerAiConfigReady =>
      _spoilerAiApiUrl.trim().isNotEmpty &&
      _spoilerAiApiKey.trim().isNotEmpty &&
      _spoilerAiModel.trim().isNotEmpty;
  String get spoilerAiModel => _spoilerAiModel;
  double get spoilerAiTemperature => _spoilerAiTemperature;
  bool get spoilerAiDebugPrintResponse => _spoilerAiDebugPrintResponse;

  // 字幕管理器相关的getter
  SubtitleManager get subtitleManager => _subtitleManager;

  // 外部音频管理器getter
  AudioTrackManager get audioTrackManager => _audioTrackManager;
  String? get currentExternalSubtitlePath =>
      _subtitleManager.currentExternalSubtitlePath;
  Map<String, Map<String, dynamic>> get subtitleTrackInfo =>
      _subtitleManager.subtitleTrackInfo;

  // Brightness Getters
  double get currentScreenBrightness => _currentBrightness;
  bool get isBrightnessIndicatorVisible => _isBrightnessIndicatorVisible;

  // Volume Getters
  double get currentSystemVolume => _currentVolume;

  Future<void> setPlaybackVolume(double value) async {
    if (!value.isFinite || value < 0 || value > 1) {
      throw ArgumentError.value(value, 'volume', 'Expected 0–1.');
    }
    if (_useSystemVolume) {
      await _initializeSystemVolumeController();
      _isSystemVolumeUpdating = true;
      try {
        await VolumeController.instance.setVolume(value);
      } finally {
        _isSystemVolumeUpdating = false;
      }
    }
    _currentVolume = value;
    _initialDragVolume = value;
    applyPlayerVolume();
    _notifyListeners();
    if (!_useSystemVolume) {
      _volumePersistenceTimer?.cancel();
      final prefs = await SharedPreferences.getInstance();
      await SettingsAccess.persist(_playerVolumeKey,
          () => prefs.setDouble(_playerVolumeKey, value));
    }
  }

  Future<void> setPlaybackBrightness(double value) async {
    if (!globals.isMobilePlatform || kIsWeb) {
      throw UnsupportedError('Playback brightness requires a mobile platform.');
    }
    if (!value.isFinite || value < 0 || value > 1) {
      throw ArgumentError.value(value, 'brightness', 'Expected 0–1.');
    }
    await ScreenBrightness().setScreenBrightness(value);
    _currentBrightness = value;
    _initialDragBrightness = value;
    _notifyListeners();
  }

  void _syncNativeDanmakuGlobalOffset() {
    try {
      if (!player.supportsNativeDanmaku) {
        return;
      }
      final offsetMicros = ((_manualDanmakuOffset + _autoDanmakuOffset) *
              Duration.microsecondsPerSecond)
          .round();
      unawaited(player.setNativeDanmakuGlobalOffset(
        Duration(microseconds: offsetMicros),
      ));
    } catch (_) {
      // The player is late-initialized; ignore calls made before it exists.
    }
  }

  void setManualDanmakuOffset(double offset) {
    if ((_manualDanmakuOffset - offset).abs() < 0.0001) {
      return;
    }
    final previous = _manualDanmakuOffset;
    _manualDanmakuOffset = offset;
    unawaited(SettingsAccess.recordRuntime('danmaku.manualOffset', previous, offset));
    _syncNativeDanmakuGlobalOffset();
    notifyListeners();
  }

  void _setAutoDanmakuOffset(double offset) {
    if ((_autoDanmakuOffset - offset).abs() < 0.0001) {
      return;
    }
    _autoDanmakuOffset = offset;
    if (_danmakuTracks.values.any((t) => t['usesMediaTimeline'] == true)) {
      _updateMergedDanmakuList();
    }
    _syncNativeDanmakuGlobalOffset();
    notifyListeners();
  }

  bool get isVolumeUIVisible =>
      _isVolumeIndicatorVisible; // Renamed for clarity

  // Seek Indicator Getter
  bool get isSeekIndicatorVisible =>
      _isSeekIndicatorVisible; // <<< ADDED THIS GETTER
  Duration get dragSeekTargetPosition =>
      _dragSeekTargetPosition; // <<< ADDED THIS GETTER

  // 弹幕类型屏蔽Getters
  bool get blockTopDanmaku => _blockTopDanmaku;
  bool get blockBottomDanmaku => _blockBottomDanmaku;
  bool get blockScrollDanmaku => _blockScrollDanmaku;
  List<String> get danmakuBlockWords => _danmakuBlockWords;
  int get totalDanmakuCount => _totalDanmakuCount;

  // 获取是否处于最终加载阶段
  bool get isInFinalLoadingPhase => _isInFinalLoadingPhase;

  // 解码器管理器相关的getter
  DecoderManager get decoderManager => _decoderManager;

  // 获取播放器内核名称（通过静态方法）
  String get playerCoreName => player.getPlayerKernelName();

  // 播放速度相关的getter
  double get playbackRate => _playbackRate;
  double get effectivePlaybackRate =>
      _isSpeedBoostActive ? _speedBoostRate : _playbackRate;
  bool get isSpeedBoostActive => _isSpeedBoostActive;
  int get seekRevision => _seekRevision;
  double get speedBoostRate => _speedBoostRate;

  // 跳过时间的getter
  int get skipSeconds => _skipSeconds;

  // 右边缘悬浮菜单的getter
  bool get isRightEdgeHovered => _isRightEdgeHovered;
  // 对外暴露的高频播放时间
  ValueListenable<double> get playbackTimeMs => _playbackTimeMs;

  @override
  void dispose() {
    _isDisposed = true;
    _resetTimelinePreviewState();
    _audioTrackManager.setCurrentVideoPath(null);
    _subtitleManager.dispose();
    _playerBuffering?.removeListener(_onPlayerBufferingChanged);
    _playerBuffering = null;
    _subtitleTrackChanges?.removeListener(_onPlayerSubtitleTrackChanged);
    _audioTrackChanges?.removeListener(_notifyListeners);
    _subtitleTrackChanges = null;
    _audioTrackChanges = null;
    unawaited(_durationChanges?.cancel());
    _durationChanges = null;
    _cancelDfmStartupGate();

    if (_currentVideoPath != null) {
      unawaited(
        AutoSyncService.instance.syncOnPlaybackEnd().catchError((error) {
          debugPrint('退出播放时增量同步失败: $error');
        }),
      );
    }

    // 关闭播放器时立即取消自动续播倒计时，避免倒计时在后台继续运行。
    try {
      AutoNextEpisodeService.instance.cancelAutoNext();
    } catch (e) {
      debugPrint('[VideoPlayerState] dispose时取消自动续播失败: $e');
    }

    PlayerRemoteControlBridge.instance.detach(this);
    if (identical(ApplicationSettings.video, this)) ApplicationSettings.video = null;
    _detachPluginDanmakuFilter();

    // Jellyfin同步：如果是Jellyfin流媒体，停止同步
    if (_currentVideoPath != null &&
        _currentVideoPath!.startsWith('jellyfin://')) {
      try {
        final syncService = JellyfinPlaybackSyncService();
        // 注意：dispose方法不能是async，所以这里使用同步方式处理
        // 在dispose中我们只清理同步服务状态，不发送网络请求
        syncService.dispose();
      } catch (e) {
        debugPrint('Jellyfin播放销毁同步失败: $e');
      }
    }

    // Emby同步：如果是Emby流媒体，停止同步
    if (_currentVideoPath != null && _currentVideoPath!.startsWith('emby://')) {
      try {
        final syncService = EmbyPlaybackSyncService();
        // 注意：dispose方法不能是async，所以这里使用同步方式处理
        // 在dispose中我们只清理同步服务状态，不发送网络请求
        syncService.dispose();
      } catch (e) {
        debugPrint('Emby播放销毁同步失败: $e');
      }
    }

    _scheduleVolumePersistence(immediate: true);
    _volumePersistenceTimer?.cancel();
    _scheduleDanmakuFontSizePersistence(immediate: true);
    _danmakuFontSizePersistenceTimer?.cancel();
    _scheduleTitanDanmakuSettingsPersistence(immediate: true);
    _titanDanmakuSettingsPersistenceTimer?.cancel();
    _systemVolumeSubscription?.cancel();
    _systemVolumeSubscription = null;
    _systemVolumeController?.removeListener();
    _systemVolumeController = null;
    unawaited(
      player.disposeAsync().catchError((Object error, StackTrace stackTrace) {
        debugPrint(
          '[VideoPlayerState] Native player disposal failed: '
          '$error\n$stackTrace',
        );
      }),
    );
    _focusNode.dispose();
    _uiUpdateTimer?.cancel(); // 清理UI更新定时器

    //  新增：清理Ticker资源
    if (_uiUpdateTicker != null) {
      _uiUpdateTicker!.stop();
      _uiUpdateTicker!.dispose();
      _uiUpdateTicker = null;
    }

    _hideControlsTimer?.cancel();
    _hideMouseTimer?.cancel();
    _autoHideTimer?.cancel();
    _screenshotTimer?.cancel();
    _spoilerDanmakuAnalysisDebounceTimer?.cancel();
    _spoilerDanmakuAnalysisDebounceTimer = null;
    _spoilerDanmakuPendingAnalysisHash = null;
    _spoilerDanmakuPendingRequestConfig = null;
    _spoilerDanmakuPendingTexts = null;
    _spoilerDanmakuPendingTargetVideoPath = null;
    _spoilerDanmakuRunningAnalysisHash = null;
    _brightnessIndicatorTimer
        ?.cancel(); // Already cancelled here or in _hideBrightnessIndicator
    if (_brightnessOverlayEntry != null) {
      // ADDED THIS BLOCK
      _brightnessOverlayEntry!.remove();
      _brightnessOverlayEntry = null;
    }
    _volumeIndicatorTimer?.cancel(); // <<< ADDED
    if (_volumeOverlayEntry != null) {
      // <<< ADDED
      _volumeOverlayEntry!.remove();
      _volumeOverlayEntry = null;
    }
    _seekIndicatorTimer?.cancel(); // <<< ADDED
    if (_seekOverlayEntry != null) {
      // <<< ADDED
      _seekOverlayEntry!.remove();
      _seekOverlayEntry = null;
    }
    _rightEdgeHoverTimer?.cancel(); // 清理右边缘悬浮定时器
    if (_hoverSettingsMenuOverlay != null) {
      // 清理悬浮设置菜单
      _hoverSettingsMenuOverlay!.remove();
      _hoverSettingsMenuOverlay = null;
    }
    _setWakelockSafely(false);
    //debugPrint("Wakelock disabled on dispose.");
    if (globals.isDesktop) {
      windowManager.removeListener(this);
    }
    _playerKernelChangeSubscription?.cancel(); // 取消播放器内核切换事件订阅
    _danmakuKernelChangeSubscription?.cancel(); // 取消弹幕内核切换事件订阅
    super.dispose();
  }

  // WSLg and minimal Linux sessions may not provide a ScreenSaver D-Bus service.
  // Wakelock failure must not become an unhandled playback exception.
  void _setWakelockSafely(bool enabled) {
    unawaited(WakelockPlus.toggle(enable: enabled).catchError((Object error) {
      debugPrint('Wakelock unavailable: $error');
    }));
  }

  // 设置窗口管理器监听器
  void _setupWindowManagerListener() {
    if (kIsWeb) return;
    if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
      windowManager.addListener(this);
    }
  }

  @override
  void onWindowEvent(String eventName) {
    if (eventName == 'enter-full-screen' || eventName == 'leave-full-screen') {
      unawaited(_refreshFullscreenStateFromWindowManager());
    }
  }

  @override
  void onWindowEnterFullScreen() {
    unawaited(_refreshFullscreenStateFromWindowManager());
  }

  @override
  void onWindowLeaveFullScreen() {
    unawaited(
      _refreshFullscreenStateFromWindowManager(onlyHandleExit: true),
    );
  }

  Future<void> _refreshFullscreenStateFromWindowManager({
    bool onlyHandleExit = false,
  }) async {
    try {
      final isFullscreen = await windowManager.isFullScreen();
      if (_isDisposed || (onlyHandleExit && isFullscreen)) {
        return;
      }
      if (isFullscreen != _isFullscreen) {
        _isFullscreen = isFullscreen;
        _notifyListeners();
      }
    } catch (error, stackTrace) {
      if (!_isDisposed) {
        debugPrint(
          '[VideoPlayerState] Failed to refresh desktop fullscreen state: '
          '$error\n$stackTrace',
        );
      }
    }
  }

  @override
  void onWindowBlur() {}

  @override
  void onWindowClose() async {
    await _saveCurrentPositionToHistory();
  }

  @override
  void onWindowDocked() {}

  @override
  void onWindowFocus() {}

  @override
  void onWindowMaximize() {}

  @override
  void onWindowMinimize() {}

  @override
  void onWindowMove() {}

  @override
  void onWindowMoved() {}

  @override
  void onWindowResize() {}

  @override
  void onWindowResized() {}

  @override
  void onWindowRestore() {}

  void onWindowUnDocked() {}

  @override
  void onWindowUndocked() {}

  @override
  void onWindowUnmaximize() {}

  /// 获取当前时间窗口内的弹幕（分批加载/懒加载）
  List<Map<String, dynamic>> getActiveDanmakuList(
    double currentTime, {
    double window = 15.0,
  }) {
    // 先过滤掉被屏蔽的弹幕
    final filteredDanmakuList = getFilteredDanmakuList();

    // 然后在过滤后的列表中查找时间窗口内的弹幕
    return filteredDanmakuList.where((d) {
      final t = d['time'] as double? ?? 0.0;
      return t >= currentTime - window && t <= currentTime + window;
    }).toList();
  }

  // 获取过滤后的弹幕列表
  List<Map<String, dynamic>> getFilteredDanmakuList() {
    return _danmakuList
        .where((danmaku) => !shouldBlockDanmaku(danmaku))
        .toList();
  }

  // 添加setter用于设置外部字幕自动加载回调
  set onExternalSubtitleAutoLoaded(Function(String, String)? callback) {
    _subtitleManager.onExternalSubtitleAutoLoaded = callback;
  }

  // 检查是否可以播放上一话
  bool get canPlayPreviousEpisode {
    if (_currentVideoPath == null) return false;

    final navigationService = EpisodeNavigationService.instance;

    // 如果有剧集信息，可以使用数据库导航
    if (navigationService.canUseDatabaseNavigation(_animeId, _episodeId)) {
      return true;
    }

    // 如果是本地文件，可以使用文件系统导航
    if (navigationService.canUseFileSystemNavigation(_currentVideoPath!)) {
      return true;
    }

    // 如果是流媒体，可以使用简单导航（Jellyfin/Emby的adjacentTo API）
    if (navigationService.canUseStreamingNavigation(_currentVideoPath!)) {
      return true;
    }

    return false;
  }

  // 检查是否可以播放下一话
  bool get canPlayNextEpisode {
    if (_currentVideoPath == null) return false;

    final navigationService = EpisodeNavigationService.instance;

    // 如果有剧集信息，可以使用数据库导航
    if (navigationService.canUseDatabaseNavigation(_animeId, _episodeId)) {
      return true;
    }

    // 如果是本地文件，可以使用文件系统导航
    if (navigationService.canUseFileSystemNavigation(_currentVideoPath!)) {
      return true;
    }

    // 如果是流媒体，可以使用简单导航（Jellyfin/Emby的adjacentTo API）
    if (navigationService.canUseStreamingNavigation(_currentVideoPath!)) {
      return true;
    }

    return false;
  }
}
