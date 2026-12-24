// Export all necessary enums, data models, and the abstract interface
export './player_enums.dart' show PlayerPlaybackState, PlayerMediaType;
export './playback_ready_gate.dart';
export './player_data_models.dart';
export './abstract_player.dart'
    show
        AbstractPlayer,
        AsyncDisposablePlayer,
        AsyncExternalSubtitlePlayer,
        AsyncSeekPlayer,
        AsyncStopPlayer,
        BufferingAwarePlayer,
        ExternalAudioPlayer,
        GifExportCapablePlayer,
        GifExportQuality,
        PlatformVideoSurfaceTarget,
        GifExportRequest,
        GifExportResult,
        MediaLoadAwarePlayer,
        PlayerNativeLogTap,
        networkMediaLoadMaxAttempts;
export './player_factory.dart'
    show PlayerKernelType; // Export PlayerKernelType enum

import 'dart:async';
import 'dart:ui' show Rect;

import 'package:flutter/foundation.dart'; // For ValueListenable, used in AbstractPlayer
import 'package:flutter/widgets.dart' show GlobalKey, Widget;
import 'package:video_player/video_player.dart';
import './abstract_player.dart'
    as core_player; // Alias for the true AbstractPlayer
import './player_enums.dart' as core_enums; // Alias for our pure enums
import './player_data_models.dart';
import './player_factory.dart'; // Import PlayerFactory directly
import './mdk_player_adapter.dart'; // 导入具体适配器类
import './video_player_adapter.dart'; // 导入具体适配器类
import './media_kit_player_adapter.dart'; // 导入MediaKit适配器类
import './erika_player_adapter.dart';

/// MDK-compatible PlaybackState.
/// Code using the abstraction layer can use `PlaybackState.paused`.
enum PlaybackState { stopped, paused, playing }

/// MDK-compatible MediaType.
/// Code using the abstraction layer can use `MediaType.video`.
enum MediaType { unknown, video, audio, subtitle }

/// The main player class that client code (like VideoPlayerState) will interact with.
/// It instantiates to `Player()` and delegates all operations to an internal `AbstractPlayer` instance
/// obtained from the `PlayerFactory`.
class Player
    implements
        core_player.AsyncExternalSubtitlePlayer,
        core_player.PlatformVideoSurfaceTarget {
  static final ValueNotifier<bool> _noBuffering = ValueNotifier<bool>(false);
  final core_player.AbstractPlayer _delegate;
  Future<void>? _mediaRelease;
  Future<void>? _disposeFuture;
  bool _disposeErrorHandlerAttached = false;

  /// Factory constructor that allows `Player()` to be called.
  /// This is what `VideoPlayerState` will use, e.g., `Player player = Player();`.
  factory Player() {
    // PlayerFactory 会自动从 SharedPreferences 读取播放器内核设置
    return Player._forPlayback(null);
  }

  /// A player VideoPlayerState plays with: what it was built from is no
  /// longer waiting on a rebuild ([DeferredReloads]).
  factory Player._forPlayback(PlayerKernelType? kernelType) {
    final player = Player._internal(PlayerFactory().createPlayer(kernelType: kernelType));
    if (!kIsWeb) {
      DeferredReloads.built(
          PlayerFactory.resolveKernel(kernelType), PlayerFactory.getKernelType());
    }
    return player;
  }

  /// A player on [kernelType] whatever the kernel setting says (an
  /// unsupported kernel falls back as [PlayerFactory.createPlayer] does).
  /// Classic never asks for one.
  factory Player.forKernel(PlayerKernelType kernelType) =>
      Player._forPlayback(kernelType);

  @visibleForTesting
  Player.withDelegate(this._delegate);

  // Private internal constructor
  Player._internal(this._delegate);

  // Delegate all AbstractPlayer methods and properties to the internal _delegate instance.
  // This ensures that calls like `player.volume` work as expected.

  double get volume => _delegate.volume;
  set volume(double value) => _delegate.volume = value;

  // 添加播放速度属性
  double get playbackRate => _delegate.playbackRate;
  set playbackRate(double value) => _delegate.playbackRate = value;

  /// Gets the current playback state using MDK-compatible [PlaybackState] enum.
  PlaybackState get state {
    switch (_delegate.state) {
      // _delegate.state is core_enums.PlayerPlaybackState
      case core_enums.PlayerPlaybackState.stopped:
        return PlaybackState.stopped;
      case core_enums.PlayerPlaybackState.paused:
        return PlaybackState.paused;
      case core_enums.PlayerPlaybackState.playing:
        return PlaybackState.playing;
    }
  }

  /// Sets the playback state using MDK-compatible [PlaybackState] enum.
  set state(PlaybackState value) {
    switch (value) {
      case PlaybackState.stopped:
        _delegate.state = core_enums.PlayerPlaybackState.stopped;
        break;
      case PlaybackState.paused:
        _delegate.state = core_enums.PlayerPlaybackState.paused;
        break;
      case PlaybackState.playing:
        _delegate.state = core_enums.PlayerPlaybackState.playing;
        break;
    }
  }

  ValueListenable<int?> get textureId => _delegate.textureId;

  GlobalKey? get videoFrameBoundaryKey {
    final delegate = _delegate;
    return delegate is VideoPlayerAdapter ? delegate.frameBoundaryKey : null;
  }

  String get media => _delegate.media;
  set media(String value) => _delegate.media = value;

  PlayerMediaInfo get mediaInfo => _delegate.mediaInfo;

  // mpv can report tracks before it knows the duration, even while paused.
  Stream<Duration>? get durationChanges {
    final delegate = _delegate;
    return delegate is MediaKitPlayerAdapter
        ? delegate.durationChanges
        : null;
  }

  List<int> get activeSubtitleTracks => _delegate.activeSubtitleTracks;
  set activeSubtitleTracks(List<int> value) =>
      _delegate.activeSubtitleTracks = value;

  /// Media Kit confirms its requested subtitle asynchronously via mpv.
  Listenable? get subtitleTrackChanges {
    final delegate = _delegate;
    return delegate is MediaKitPlayerAdapter
        ? delegate.subtitleTrackChanges
        : null;
  }

  Future<void> removeNativeSubtitleSidecar(String id) async {
    final delegate = _delegate;
    if (delegate is MediaKitPlayerAdapter) {
      await delegate.removeNativeSubtitleSidecar(id);
    }
  }

  Listenable? get audioTrackChanges {
    final Object delegate = _delegate;
    return delegate is core_player.ExternalAudioPlayer
        ? delegate.audioTrackChanges
        : null;
  }

  bool get supportsExternalAudio => _delegate is core_player.ExternalAudioPlayer;

  Future<bool> attachExternalAudio(String path, {bool Function()? isCurrent}) {
    final Object delegate = _delegate;
    return delegate is core_player.ExternalAudioPlayer
        ? delegate.attachExternalAudio(path, isCurrent: isCurrent)
        : Future.value(false);
  }

  Future<bool> selectAudioTrack(int index) async {
    final delegate = _delegate;
    if (delegate is MediaKitPlayerAdapter) return delegate.selectAudioTrack(index);
    delegate.activeAudioTracks = [index];
    return true;
  }

  List<int> get activeAudioTracks => _delegate.activeAudioTracks;
  set activeAudioTracks(List<int> value) => _delegate.activeAudioTracks = value;

  int get position => _delegate.position;
  ValueListenable<bool> get buffering {
    final delegate = _delegate;
    return delegate is core_player.BufferingAwarePlayer
        ? (delegate as core_player.BufferingAwarePlayer).buffering
        : _noBuffering;
  }

  bool get isBuffering => buffering.value;
  bool get supportsBufferingTelemetry => _delegate is core_player.BufferingAwarePlayer;
  int get bufferedPosition => _delegate.bufferedPosition;
  void setBufferRange({int minMs = -1, int maxMs = -1, bool drop = false}) =>
      _delegate.setBufferRange(minMs: minMs, maxMs: maxMs, drop: drop);

  bool get supportsExternalSubtitles => _delegate.supportsExternalSubtitles;

  Future<int?> updateTexture() => _delegate.updateTexture();

  /// Sets the media source using MDK-compatible [MediaType] enum.
  void setMedia(String path, MediaType type) {
    core_enums.PlayerMediaType coreType;
    switch (type) {
      case MediaType.unknown:
        coreType = core_enums.PlayerMediaType.unknown;
        break;
      case MediaType.video:
        coreType = core_enums.PlayerMediaType.video;
        break;
      case MediaType.audio:
        coreType = core_enums.PlayerMediaType.audio;
        break;
      case MediaType.subtitle:
        coreType = core_enums.PlayerMediaType.subtitle;
        break;
    }
    _delegate.setMedia(path, coreType);
  }

  @override
  Future<void> setExternalSubtitleAsync(String path) async {
    final delegate = _delegate;
    if (delegate is core_player.AsyncExternalSubtitlePlayer) {
      await (delegate as core_player.AsyncExternalSubtitlePlayer)
          .setExternalSubtitleAsync(path);
      return;
    }
    delegate.setMedia(path, core_enums.PlayerMediaType.subtitle);
  }

  Future<void> prepare() => _delegate.prepare();

  /// An Erika event identifies its player, not the media on that player. On
  /// exit, retire that ID so queued callbacks cannot reach the next media.
  /// Native disposal is tracked by disposeAsync(), even when open is pending.
  Player resetAfterMediaExit({bool switchingKernel = false}) {
    final delegate = _delegate;
    if (!switchingKernel && delegate is ErikaPlayerAdapter) {
      final next = delegate.retireMediaAfterExit();
      if (!identical(next, delegate)) return Player._internal(next);
    } else if (state != PlaybackState.stopped) {
      state = PlaybackState.stopped;
    }
    return this;
  }

  bool get supportsMediaLoadReadiness =>
      _delegate is core_player.MediaLoadAwarePlayer;

  bool get isMediaReady {
    final delegate = _delegate;
    if (delegate is core_player.MediaLoadAwarePlayer) {
      return (delegate as core_player.MediaLoadAwarePlayer).isMediaReady;
    }
    return delegate.mediaInfo.duration > 0;
  }

  bool get hasReceivedRealPosition {
    final delegate = _delegate;
    if (delegate is core_player.MediaLoadAwarePlayer) {
      return (delegate as core_player.MediaLoadAwarePlayer)
          .hasReceivedRealPosition;
    }
    return true;
  }

  bool get hasMediaLoadFailed {
    final delegate = _delegate;
    return delegate is core_player.MediaLoadAwarePlayer &&
        (delegate as core_player.MediaLoadAwarePlayer).hasMediaLoadFailed;
  }

  String? get mediaLoadError {
    final delegate = _delegate;
    return delegate is core_player.MediaLoadAwarePlayer
        ? (delegate as core_player.MediaLoadAwarePlayer).mediaLoadError
        : null;
  }

  Future<bool> waitUntilMediaReady({required Duration timeout}) {
    final delegate = _delegate;
    if (delegate is core_player.MediaLoadAwarePlayer) {
      return (delegate as core_player.MediaLoadAwarePlayer)
          .waitUntilMediaReady(timeout: timeout);
    }
    return Future<bool>.value(delegate.mediaInfo.duration > 0);
  }

  Future<bool> retryCurrentMediaLoad() {
    final delegate = _delegate;
    if (delegate is core_player.MediaLoadAwarePlayer) {
      return (delegate as core_player.MediaLoadAwarePlayer)
          .retryCurrentMediaLoad();
    }
    return Future<bool>.value(false);
  }

  void seek({required int position}) => _delegate.seek(position: position);

  Future<void> seekAndWait({required int position}) {
    final delegate = _delegate;
    if (delegate is core_player.AsyncSeekPlayer) {
      return (delegate as core_player.AsyncSeekPlayer)
          .seekAndWait(position: position);
    }
    delegate.seek(position: position);
    return Future<void>.value();
  }

  void dispose() {
    final future = _startDispose();
    if (_disposeErrorHandlerAttached) {
      return;
    }
    _disposeErrorHandlerAttached = true;
    unawaited(
      future.then<void>(
        (_) {},
        onError: (Object error, StackTrace stackTrace) {
          debugPrint('[Player] asynchronous disposal failed: $error');
        },
      ),
    );
  }

  Future<void> disposeAsync() => _startDispose();

  Future<void> _startDispose() {
    final existing = _disposeFuture;
    if (existing != null) {
      return existing;
    }

    // Publish the future before calling the delegate so a re-entrant or
    // concurrent dispose call observes the same teardown operation.
    final completer = Completer<void>();
    _disposeFuture = completer.future;
    final delegate = _delegate;
    try {
      if (delegate is core_player.AsyncDisposablePlayer) {
        (delegate as core_player.AsyncDisposablePlayer)
            .disposeAsync()
            .then<void>(
          (_) => completer.complete(),
          onError: (Object error, StackTrace stackTrace) {
            completer.completeError(error, stackTrace);
          },
        );
      } else {
        delegate.dispose();
        completer.complete();
      }
    } catch (error, stackTrace) {
      completer.completeError(error, stackTrace);
    }
    return completer.future;
  }

  Future<PlayerFrame?> snapshot({int width = 0, int height = 0}) =>
      _delegate.snapshot(width: width, height: height);

  bool get supportsGifExport {
    final delegate = _delegate;
    return (delegate is core_player.GifExportCapablePlayer &&
            (delegate as core_player.GifExportCapablePlayer)
                .supportsGifExport) ||
        ErikaPlayerAdapter.supportsHeadlessGifExport;
  }

  Future<core_player.GifExportResult> exportGif(
    core_player.GifExportRequest request,
  ) {
    final delegate = _delegate;
    if (delegate is core_player.GifExportCapablePlayer &&
        (delegate as core_player.GifExportCapablePlayer).supportsGifExport) {
      return (delegate as core_player.GifExportCapablePlayer)
          .exportGif(request);
    }
    if (ErikaPlayerAdapter.supportsHeadlessGifExport) {
      return ErikaPlayerAdapter.exportGifHeadless(request);
    }
    throw UnsupportedError('The active player kernel cannot export GIF files.');
  }

  // Delegate new methods for DecoderManager
  void setDecoders(MediaType type, List<String> decoders) {
    core_enums.PlayerMediaType coreType;
    switch (type) {
      case MediaType.unknown:
        coreType = core_enums.PlayerMediaType.unknown;
        break;
      case MediaType.video:
        coreType = core_enums.PlayerMediaType.video;
        break;
      case MediaType.audio:
        coreType = core_enums.PlayerMediaType.audio;
        break;
      case MediaType.subtitle:
        coreType = core_enums.PlayerMediaType.subtitle;
        break;
    }
    _delegate.setDecoders(coreType, decoders);
  }

  List<String> getDecoders(MediaType type) {
    core_enums.PlayerMediaType coreType;
    switch (type) {
      case MediaType.unknown:
        coreType = core_enums.PlayerMediaType.unknown;
        break;
      case MediaType.video:
        coreType = core_enums.PlayerMediaType.video;
        break;
      case MediaType.audio:
        coreType = core_enums.PlayerMediaType.audio;
        break;
      case MediaType.subtitle:
        coreType = core_enums.PlayerMediaType.subtitle;
        break;
    }
    return _delegate.getDecoders(coreType);
  }

  String? getProperty(String key) => _delegate.getProperty(key);

  void setProperty(String key, String value) =>
      _delegate.setProperty(key, value);

  /// 设置 HTTP User-Agent（播放器请求视频时）。空字符串 = 用内核默认 UA。
  void setUserAgent(String ua) => _delegate.setUserAgent(ua);

  Future<PlayerVideoDimensions?> videoSurfaceDimensions() {
    final adapter = _delegate;
    if (adapter is MediaKitPlayerAdapter) return adapter.videoSurfaceDimensions();
    return Future.value();
  }

  Future<void> setVideoSurfaceSize({int? width, int? height}) =>
      _delegate.setVideoSurfaceSize(width: width, height: height);

  Future<void> setChapter(int index) => _delegate.setChapter(index);

  // 直接播放控制方法
  Future<void> playDirectly() => _delegate.playDirectly();
  Future<void> pauseDirectly() => _delegate.pauseDirectly();

  bool get supportsAsyncStop => _delegate is core_player.AsyncStopPlayer;

  /// A second open can arrive while the first is waiting for native stop.
  /// Both must wait for the same clear, even if the adapter already looks idle.
  Future<void> releaseForMediaChange() {
    final pending = _mediaRelease;
    if (pending != null) return pending;
    if (state == PlaybackState.stopped && media.isEmpty) {
      return Future<void>.value();
    }
    return _mediaRelease = stopAndWait(clearMedia: true).whenComplete(() {
      _mediaRelease = null;
    });
  }

  Future<void> stopAndWait({bool clearMedia = false}) async {
    final delegate = _delegate;
    if (delegate is core_player.AsyncStopPlayer) {
      await (delegate as core_player.AsyncStopPlayer)
          .stopAndWait(clearMedia: clearMedia);
    } else {
      delegate.state = core_enums.PlayerPlaybackState.stopped;
      if (clearMedia) delegate.media = '';
    }
  }

  // 逐帧控制方法
  Future<int?> stepForward() => _delegate.stepForward();

  Future<int?> stepBackward() => _delegate.stepBackward();

  /// Erika fits the video inside its surface and composites native overlays
  /// across that entire surface, including the letterbox/pillarbox area.
  bool get handlesVideoAspectFit => _delegate is ErikaPlayerAdapter;

  @override
  bool get prefersPlatformVideoSurface {
    try {
      final dyn = _delegate as dynamic;
      final value = dyn.prefersPlatformVideoSurface;
      if (value is bool) {
        return value;
      }
    } catch (_) {}
    return false;
  }

  bool get usesWindowOverlayVideoSurface {
    try {
      final dyn = _delegate as dynamic;
      final value = dyn.usesWindowOverlayVideoSurface;
      if (value is bool) {
        return value;
      }
    } catch (_) {}
    return false;
  }

  @override
  Future<void> attachPlatformVideoSurface({
    required int viewHandle,
    int? windowHandle,
    int? platformViewId,
  }) async {
    try {
      final dyn = _delegate as dynamic;
      final future = dyn.attachPlatformVideoSurface(
        viewHandle: viewHandle,
        windowHandle: windowHandle,
        platformViewId: platformViewId,
      );
      if (future is Future) {
        await future;
      }
    } on NoSuchMethodError {
      throw UnsupportedError(
        'Delegate does not support attachPlatformVideoSurface.',
      );
    } catch (error) {
      debugPrint('[Player] attachPlatformVideoSurface failed: $error');
      rethrow;
    }
  }

  @override
  Future<void> detachPlatformVideoSurface({int? platformViewId}) async {
    try {
      final dyn = _delegate as dynamic;
      final future = dyn.detachPlatformVideoSurface(
        platformViewId: platformViewId,
      );
      if (future is Future) {
        await future;
      }
    } on NoSuchMethodError {
      throw UnsupportedError(
        'Delegate does not support detachPlatformVideoSurface.',
      );
    } catch (error) {
      debugPrint('[Player] detachPlatformVideoSurface failed: $error');
      rethrow;
    }
  }

  Widget? buildPlatformVideoSurface({
    String? debugLabel,
    ValueChanged<int?>? onPlatformViewIdChanged,
    ValueChanged<Rect?>? onFrameRectChanged,
  }) {
    try {
      final dyn = _delegate as dynamic;
      final surface = dyn.buildPlatformVideoSurface(
        debugLabel: debugLabel,
        onPlatformViewIdChanged: onPlatformViewIdChanged,
        onFrameRectChanged: onFrameRectChanged,
      );
      if (surface is Widget) {
        return surface;
      }
      return null;
    } on NoSuchMethodError {
      return null;
    } catch (error) {
      debugPrint('[Player] buildPlatformVideoSurface failed: $error');
      rethrow;
    }
  }

  // 获取当前使用的播放器内核类型的名称
  String getPlayerKernelName() {
    if (_delegate is MdkPlayerAdapter) {
      return "MDK";
    } else if (_delegate is VideoPlayerAdapter) {
      return "Video Player";
    } else if (_delegate is MediaKitPlayerAdapter) {
      return "Media Kit";
    } else if (_delegate is ErikaPlayerAdapter) {
      return "Erika";
    } else {
      return "未知";
    }
  }

  VideoPlayerController? get videoPlayerController {
    try {
      final dyn = _delegate as dynamic;
      final ctrl = dyn.controller;
      if (ctrl is VideoPlayerController) return ctrl;
    } catch (_) {}
    return null;
  }

  // 添加setPlaybackRate方法实现
  void setPlaybackRate(double rate) => _delegate.setPlaybackRate(rate);

  // 播放技术信息（可选）
  // 返回一个同步的 Map，用于暴露底层内核的技术细节（fps/bitrate/mpv属性/轨道等）。
  // 若底层未实现，则返回空映射。
  Map<String, dynamic> getDetailedMediaInfo() {
    try {
      final dyn = _delegate as dynamic;
      final info = dyn.getDetailedMediaInfo?.call();
      if (info is Map<String, dynamic>) return info;
    } catch (_) {}
    return const <String, dynamic>{};
  }

  // 异步版本：允许底层等待获取属性（例如 mpv 的 getProperty 通常是异步的）
  Future<Map<String, dynamic>> getDetailedMediaInfoAsync() async {
    try {
      final dyn = _delegate as dynamic;
      final f = dyn.getDetailedMediaInfoAsync?.call();
      if (f is Future) {
        final info = await f;
        if (info is Map<String, dynamic>) return info;
      }
    } catch (_) {}
    // 回退到同步版本
    return getDetailedMediaInfo();
  }

  // Diagnostics read by NipaPlay Next; Classic does not call these.

  /// Tells this player's lines apart in [PlayerNativeLogTap].
  int get kernelInstance => identityHashCode(_delegate);

  /// The kernel's own judgement whether its current load error is retried;
  /// null when the kernel makes none.
  bool? get mediaLoadErrorRetryable {
    try {
      final value = (_delegate as dynamic).mediaLoadErrorRetryable;
      return value is bool ? value : null;
    } catch (_) {
      return null;
    }
  }

  /// mpv's current values for [names]; empty for kernels without mpv.
  Future<Map<String, String?>> readNativeProperties(List<String> names) async {
    try {
      final values =
          await (_delegate as dynamic).readMpvProperties(names) as Map;
      return {
        for (final entry in values.entries)
          '${entry.key}': entry.value as String?
      };
    } catch (_) {
      return const {};
    }
  }

  /// MDK's typed stream parameters; empty for other kernels.
  Map<String, Object?> nativeStreamFacts() {
    try {
      final facts = (_delegate as dynamic).nativeStreamFacts();
      if (facts is Map<String, Object?>) return facts;
    } catch (_) {}
    return const {};
  }

  /// mpv's own answer for each of [names]: the value as given, or mpv's
  /// error. Empty for kernels without mpv.
  Future<Map<String, ({String? value, String? error})>>
      readNativePropertiesChecked(List<String> names) async {
    try {
      final values =
          await (_delegate as dynamic).readMpvPropertiesChecked(names) as Map;
      return {
        for (final entry in values.entries)
          '${entry.key}': entry.value as ({String? value, String? error})
      };
    } catch (error) {
      if (_absent(error)) return const {};
      rethrow;
    }
  }

  /// Sets an mpv property now, for what plays, without carrying it to the
  /// files opened later. mpv's error, or null when it took the value;
  /// [UnsupportedError] for kernels without mpv.
  Future<String?> writeNativeProperty(String name, String value) async {
    try {
      return await (_delegate as dynamic).writeMpvProperty(name, value)
          as String?;
    } catch (error) {
      if (_absent(error)) {
        throw UnsupportedError('The kernel has no mpv properties.');
      }
      rethrow;
    }
  }

  /// Runs an mpv command as given: its result data, or mpv's error.
  /// [UnsupportedError] for kernels without mpv.
  Future<({Object? result, String? error})> runNativeCommand(List<String> args,
      {Duration timeout = const Duration(seconds: 10)}) async {
    try {
      final dynamic reply = await (_delegate as dynamic)
          .runMpvCommand(args, timeout: timeout);
      return (result: reply.result as Object?, error: reply.error as String?);
    } catch (error) {
      if (_absent(error)) {
        throw UnsupportedError('The kernel has no mpv commands.');
      }
      rethrow;
    }
  }

  /// Hands a method and its arguments to Erika as they are.
  /// [UnsupportedError] for other kernels.
  Future<({Object? result, String? error, bool supported})> invokeNative(
      String method, Map<String, Object?> arguments) async {
    try {
      final dynamic reply =
          await (_delegate as dynamic).invokeNative(method, arguments);
      return (
        result: reply.result as Object?,
        error: reply.error as String?,
        supported: reply.supported as bool,
      );
    } catch (error) {
      if (_absent(error)) {
        throw UnsupportedError('The kernel takes no invoke.');
      }
      rethrow;
    }
  }

  /// The kernel's own log entries from [sinceSeq] on (Erika's ring, as
  /// Erika exports it); null for kernels that keep none.
  Future<Map<String, Object?>?> readEngineLog({int? sinceSeq}) async {
    try {
      final value =
          await (_delegate as dynamic).readEngineLog(sinceSeq: sinceSeq);
      return value is Map<String, Object?> ? value : null;
    } catch (error) {
      if (_absent(error)) return null;
      rethrow;
    }
  }

  /// The kernel library's own version where it reports one (MDK).
  String? get nativeVersion {
    try {
      final value = (_delegate as dynamic).nativeVersion;
      return value is String ? value : null;
    } catch (_) {
      return null;
    }
  }

  /// Erika's own report (presenter counters, output, resources, upscaler,
  /// tracks, last decoder and audio events); empty for other kernels.
  Future<Map<String, Object?>> readKernelStatus() async {
    try {
      final status = await (_delegate as dynamic).readKernelStatus();
      if (status is Map<String, Object?>) return status;
    } catch (error) {
      if (!_absent(error)) rethrow;
    }
    return const {};
  }

  /// Whether Erika's debug HUD is shown; null for other kernels.
  bool? get debugHudEnabled {
    try {
      final value = (_delegate as dynamic).debugHudEnabled;
      return value is bool ? value : null;
    } catch (_) {
      return null;
    }
  }

  /// Shows or hides Erika's debug HUD; [UnsupportedError] for other kernels.
  Future<void> setDebugHud(bool enabled) async {
    try {
      await (_delegate as dynamic).setDebugHud(enabled);
    } catch (error) {
      if (_absent(error)) {
        throw UnsupportedError('The kernel has no debug HUD.');
      }
      rethrow;
    }
  }

  /// The kernel has no such member (test doubles say so with
  /// [UnimplementedError]).
  static bool _absent(Object error) =>
      error is NoSuchMethodError || error is UnimplementedError;

  /// Has the kernel write its full log to [path] (empty stops). False when
  /// the kernel has no such log.
  Future<bool> setNativeLogFile(String path) async {
    try {
      await (_delegate as dynamic).setNativeLogFile(path);
      return true;
    } on NoSuchMethodError {
      return false;
    } catch (error) {
      debugPrint('[Player] setNativeLogFile failed: $error');
      return false;
    }
}

  /// 读取底层内核的实时属性（绕过适配器的本地缓存 getProperty）。
  /// 用于需要逐帧新鲜值的场景，如 sub-text（内嵌字幕整块移动模式的
  /// 文本源）。不支持的内核返回 null。
  Future<String?> getLiveProperty(String name) async {
    try {
      final dyn = _delegate as dynamic;
      final f = dyn.getLiveProperty(name);
      if (f is Future) {
        return await f as String?;
      }
    } on NoSuchMethodError {
      return null;
    } catch (_) {
      return null;
    }
    return null;
  }

  bool get supportsUpscaler {
    try {
      final value = (_delegate as dynamic).supportsUpscaler;
      return value is bool ? value : false;
    } catch (_) {
      return false;
    }
  }

  Future<void> setUpscaler(PlayerUpscalerMode mode) async {
    try {
      final result = (_delegate as dynamic).setUpscaler(mode);
      if (result is Future) {
        await result;
      }
    } catch (_) {}
  }

  Future<void> loadUpscalerModelFile(String path) async {
    await (_delegate as dynamic).loadUpscalerModelFile(path);
  }

  Future<void> clearUpscalerModel() async {
    await (_delegate as dynamic).clearUpscalerModel();
  }

  Future<PlayerUpscalerStatus?> getUpscalerStatus() async {
    try {
      final result = (_delegate as dynamic).getUpscalerStatus();
      final status = result is Future ? await result : result;
      if (status is PlayerUpscalerStatus) {
        return status;
      }
    } catch (_) {}
    return null;
  }

  // ---- Native danmaku passthrough ----
  // Some kernels (Erika) composite danmaku into the video frame natively.
  // These forward to the delegate via dynamic dispatch so the abstraction
  // layer does not need to depend on a concrete adapter type.

  bool get supportsNativeDanmaku {
    try {
      final v = (_delegate as dynamic).supportsNativeDanmaku;
      return v is bool ? v : false;
    } catch (_) {
      return false;
    }
  }

  Future<void> loadNativeDanmaku(List<Map<String, dynamic>> danmakuList) async {
    try {
      final r = (_delegate as dynamic).loadDanmakuList(danmakuList);
      if (r is Future) await r;
    } catch (_) {}
  }

  Future<void> clearNativeDanmaku() async {
    try {
      final r = (_delegate as dynamic).clearDanmaku();
      if (r is Future) await r;
    } catch (_) {}
  }

  Future<void> setNativeDanmakuEnabled(bool enabled) async {
    try {
      final r = (_delegate as dynamic).setDanmakuEnabled(enabled);
      if (r is Future) await r;
    } catch (_) {}
  }

  Future<void> setNativeDanmakuConfig({
    bool? enabled,
    double? opacity,
    double? fontSize,
    double? displayArea,
    bool? mergeDuplicates,
    bool? allowStacking,
    double? scrollDurationSeconds,
    double? trackGapRatio,
    double? outlineWidth,
    int? shadowStyle,
    String? customFontFamily,
    String? customFontFilePath,
  }) async {
    try {
      final r = (_delegate as dynamic).setDanmakuConfig(
        enabled: enabled,
        opacity: opacity,
        fontSize: fontSize,
        displayArea: displayArea,
        mergeDuplicates: mergeDuplicates,
        allowStacking: allowStacking,
        scrollDurationSeconds: scrollDurationSeconds,
        trackGapRatio: trackGapRatio,
        outlineWidth: outlineWidth,
        shadowStyle: shadowStyle,
        customFontFamily: customFontFamily,
        customFontFilePath: customFontFilePath,
      );
      if (r is Future) await r;
    } catch (_) {}
  }

  Future<void> setNativeDanmakuGlobalOffset(Duration offset) async {
    try {
      final r = (_delegate as dynamic).setDanmakuGlobalOffset(offset);
      if (r is Future) await r;
    } catch (_) {}
  }
}

// Type aliases for full compatibility if VideoPlayerState uses these type names
typedef MediaInfo = PlayerMediaInfo;
typedef Frame = PlayerFrame;
