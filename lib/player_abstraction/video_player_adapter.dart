import 'dart:async';
import 'dart:io';
import 'dart:math' show min;
import 'dart:ui' as ui;

import 'package:erika_flutter/erika_flutter.dart'
    show ErikaFrameFormat, ErikaPlayer;
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/widgets.dart' show GlobalKey;
import 'package:flutter/foundation.dart';
import 'package:video_player/video_player.dart';
import 'package:flutter/services.dart';

import './abstract_player.dart';
import './frame_step.dart';
import './mdk_player_adapter.dart' show probeLocalFrameRate;
import './video_player_frame_rate.dart';
import './player_enums.dart';
import './player_data_models.dart';

/// video_player 插件的适配器，实现 AbstractPlayer 接口
class VideoPlayerAdapter
    implements
        AbstractPlayer,
        AsyncDisposablePlayer,
        AsyncSeekPlayer,
        AsyncStopPlayer,
        BufferingAwarePlayer {
  VideoPlayerAdapter({Future<double?> Function(String) frameRateProbe = probeLocalFrameRate})
      : _frameRateProbe = frameRateProbe;

  final Future<double?> Function(String) _frameRateProbe;
  Future<void>? _readingFrameRate;
  double? _frameRate;
  VideoPlayerController? _controller;
  final _textureIdNotifier = ValueNotifier<int?>(null);
  final _buffering = ValueNotifier(false);
  String _mediaPath = '';
  String _userAgent = '';
  int _generation = 0;
  bool _disposed = false;
  Future<void>? _disposal;
  Future<void>? _release;
  Future<void>? _preparing;
  Future<void>? _pendingControl;
  int _seekRevision = 0;
  int _playRevision = 0;
  Completer<void>? _pendingSeek;
  Completer<void>? _cancelInitialization;
  Future<void>? _missingTexture;
  PlayerMediaInfo _mediaInfo = PlayerMediaInfo(duration: 0);
  double _volume = 1;
  double _playbackRate = 1;
  bool _advancing = false;
  final _clock = Stopwatch()..start();
  Duration _lastReportedPosition = Duration.zero;
  Duration _lastActualPosition = Duration.zero;
  int _lastPositionTimestampUs = 0;

  final List<int> _activeSubtitleTracks = [];
  final List<int> _activeAudioTracks = [];
  final Map<String, String> _properties = {};
  final Map<PlayerMediaType, List<String>> _decoders = {
    PlayerMediaType.video: ['default'],
    PlayerMediaType.audio: ['default'],
    PlayerMediaType.subtitle: ['default'],
  };

  @override
  ValueListenable<bool> get buffering => _buffering;

  void _anchor(Duration position) {
    _lastActualPosition = position;
    _lastPositionTimestampUs = _clock.elapsedMicroseconds;
  }

  // video_player reports position every 100 ms. Interpolate when read
  // instead of scheduling an extra frame callback for the whole playback.
  Duration get _interpolatedPosition {
    if (!_advancing) return _lastActualPosition;
    final delta = _clock.elapsedMicroseconds - _lastPositionTimestampUs;
    final position = _lastActualPosition +
        Duration(microseconds: (delta * _playbackRate).round());
    final duration = _controller!.value.duration;
    return duration > Duration.zero && position > duration
        ? duration
        : position;
  }

  void _controllerListener() {
    final value = _controller?.value;
    if (_disposed || value == null) return;
    final moving = value.isInitialized && value.isPlaying && !value.isBuffering;
    if (value.position != _lastReportedPosition || moving != _advancing) {
      _lastReportedPosition = value.position;
      _anchor(value.position);
      _advancing = moving;
    }
    _buffering.value = value.isBuffering;
  }

  void _dispatch(Future<void> operation) {
    unawaited(operation.catchError((Object error) {
      if (!_disposed) {
        debugPrint('Video Player command failed: ${error.runtimeType}');
      }
    }));
  }

  @override
  double get volume => _volume;

  @override
  set volume(double value) {
    _volume = value.clamp(0.0, 1.0);
    final controller = _controller;
    if (controller != null) _dispatch(controller.setVolume(_volume));
  }

  @override
  double get playbackRate => _playbackRate;

  @override
  set playbackRate(double value) {
    if (!value.isFinite || value <= 0) return;
    _anchor(_interpolatedPosition);
    _playbackRate = value;
    final controller = _controller;
    if (controller != null) _dispatch(controller.setPlaybackSpeed(value));
  }

  @override
  PlayerPlaybackState get state {
    final value = _controller?.value;
    if (value == null || !value.isInitialized) {
      return PlayerPlaybackState.stopped;
    }
    return value.isPlaying
        ? PlayerPlaybackState.playing
        : PlayerPlaybackState.paused;
  }

  @override
  set state(PlayerPlaybackState value) {
    if (_disposed) return;
    _dispatch(switch (value) {
      PlayerPlaybackState.playing => playDirectly(),
      PlayerPlaybackState.paused => pauseDirectly(),
      PlayerPlaybackState.stopped => stopAndWait(),
    });
  }

  @override
  ValueListenable<int?> get textureId => _textureIdNotifier;

  VideoPlayerController? get controller => _controller;

  @override
  String get media => _mediaPath;

  @override
  set media(String value) {
    if (_disposed || value == _mediaPath) return;
    _generation++;
    _mediaPath = value;
    _preparing = null;
    _dispatch(_releaseController());
  }

  @override
  void setMedia(String path, PlayerMediaType type) {
    if (type == PlayerMediaType.audio || type == PlayerMediaType.subtitle) {
      return;
    }
    media = path;
  }

  @override
  Future<void> stopAndWait({bool clearMedia = false}) {
    if (_disposed) return _disposal ?? Future<void>.value();
    _generation++;
    if (clearMedia) _mediaPath = '';
    _preparing = null;
    return _releaseController();
  }

  Future<void> _releaseController() {
    final controller = _controller;
    _controller = null;
    _readingFrameRate = null;
    _frameRate = null;
    final seek = _pendingSeek;
    _pendingSeek = null;
    if (seek != null && !seek.isCompleted) seek.complete();
    _cancelInitialization?.complete();
    _cancelInitialization = null;
    _advancing = false;
    _lastReportedPosition = Duration.zero;
    _anchor(Duration.zero);
    _mediaInfo = PlayerMediaInfo(duration: 0);
    _buffering.value = false;
    _textureIdNotifier.value = null;
    if (controller == null) return _release ?? Future<void>.value();
    controller.removeListener(_controllerListener);
    // video_player installs its periodic timer *after* native play returns.
    // Disposing it sooner would leave that timer alive permanently.
    final active = _pendingControl;
    _pendingControl = null;
    final release = active == null
        ? controller.dispose()
        : active.then((_) => controller.dispose());
    // In video_player 2.9 a rejected create leaves dispose() waiting for
    // a texture ID that will never arrive. This can happen after cancellation.
    final missing = _missingTexture;
    _missingTexture = null;
    final done = missing == null ? release : Future.any([release, missing]);
    return _release = done.whenComplete(() => _release = null);
  }

  @override
  void dispose() => _dispatch(disposeAsync());

  @override
  Future<void> disposeAsync() => _disposal ??= _dispose();

  Future<void> _dispose() async {
    _disposed = true;
    _generation++;
    try {
      await _releaseController();
    } finally {
      _clock.stop();
      _textureIdNotifier.dispose();
      _buffering.dispose();
    }
  }

  @override
  PlayerMediaInfo get mediaInfo => _mediaInfo;

  @override
  List<int> get activeSubtitleTracks => _activeSubtitleTracks;

  @override
  set activeSubtitleTracks(List<int> value) {
    _activeSubtitleTracks.clear();
    _activeSubtitleTracks.addAll(value);
    // video_player 不直接支持字幕管理
  }

  @override
  List<int> get activeAudioTracks => _activeAudioTracks;

  @override
  set activeAudioTracks(List<int> value) {
    _activeAudioTracks.clear();
    _activeAudioTracks.addAll(value);
    // video_player 不直接支持音轨选择
  }

  @override
  int get position {
    if (_controller == null || !_controller!.value.isInitialized) return 0;
    return _interpolatedPosition.inMilliseconds;
  }

  @override
  int get bufferedPosition {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) {
      return 0;
    }
    final buffered = controller.value.buffered;
    if (buffered.isEmpty) {
      return 0;
    }
    Duration maxEnd = buffered.first.end;
    for (final range in buffered) {
      if (range.end > maxEnd) {
        maxEnd = range.end;
      }
    }
    final durationMs = controller.value.duration.inMilliseconds;
    final endMs = maxEnd.inMilliseconds;
    if (durationMs > 0) {
      return endMs.clamp(0, durationMs).toInt();
    }
    return endMs;
  }

  @override
  void setBufferRange({int minMs = -1, int maxMs = -1, bool drop = false}) {
    // video_player 不支持设置缓冲范围。
  }

  @override
  bool get supportsExternalSubtitles => false; // video_player 不支持外挂字幕

  VideoPlayerController _createController() {
    // VideoPlayerState owns background policy and intentionally does
    // not auto-resume on foreground. Do not register a second observer.
    final options =
        kIsWeb ? null : VideoPlayerOptions(allowBackgroundPlayback: true);
    final uri = Uri.tryParse(_mediaPath);
    if (uri != null &&
        (uri.scheme == 'http' ||
            uri.scheme == 'https' ||
            (kIsWeb && uri.scheme == 'blob'))) {
      return VideoPlayerController.networkUrl(
        uri,
        videoPlayerOptions: options,
        httpHeaders: {
          if (!kIsWeb && _userAgent.isNotEmpty) 'User-Agent': _userAgent,
        },
      );
    }
    if (kIsWeb) throw UnsupportedError('Web 播放器需要网络或 blob 地址');
    if (Platform.isAndroid && uri?.scheme == 'content') {
      return VideoPlayerController.contentUri(uri!,
          videoPlayerOptions: options);
    }
    return VideoPlayerController.file(
      uri?.scheme == 'file' ? File.fromUri(uri!) : File(_mediaPath),
      videoPlayerOptions: options,
    );
  }

  // The pinned plugin exposes the native texture ID only on the controller.
  int? _readTextureId(VideoPlayerController controller) {
    try {
      final dynamic platformController = controller;
      final Object? id = platformController.textureId;
      return id is int && id >= 0 ? id : null;
    } catch (_) {
      return null;
    }
  }

  String? _formatError(Object error) {
    if (error is! PlatformException) return null;
    final message = error.message ?? '';
    if (message.contains('不支持此媒体的格式') || message.contains('OSStatus错误-12847')) {
      return '当前播放内核不支持此视频格式。';
    }
    if (message.contains('此媒体可能已损坏') || message.contains('OSStatus错误-12848')) {
      return '视频文件可能已损坏或无法读取。';
    }
    return null;
  }

  @override
  Future<int?> updateTexture() async {
    final generation = _generation;
    await prepare();
    return !_disposed && generation == _generation
        ? _textureIdNotifier.value
        : null;
  }

  @override
  Future<void> prepare() {
    if (_disposed || _mediaPath.isEmpty) return Future<void>.value();
    // prepare and updateTexture may run concurrently. Reinitializing a
    // controller creates another texture and loses the first texture ID.
    return _preparing ??= _prepare(_generation);
  }

  Future<void> _prepare(int generation) async {
    bool current() => !_disposed && generation == _generation;
    final pending = _release;
    if (pending != null) await pending;
    for (var attempt = 0; attempt < 2 && current(); attempt++) {
      final controller = _createController();
      _controller = controller;
      controller.addListener(_controllerListener);
      final cancelled = _cancelInitialization = Completer<void>();
      try {
        await controller.setVolume(_volume);
        if (!current()) return;
        if (_playbackRate != 1) {
          await controller.setPlaybackSpeed(_playbackRate);
          if (!current()) return;
        }
        final missing = Completer<void>();
        _missingTexture = missing.future;
        final initialization = controller
            .initialize()
            .timeout(const Duration(seconds: 15))
            .catchError((Object error, StackTrace stack) {
          if (_readTextureId(controller) == null) missing.complete();
          Error.throwWithStackTrace(error, stack);
        });
        await Future.any<void>([initialization, cancelled.future]);
        if (!current()) return;
        _missingTexture = null;
        if (controller.value.isPlaying) {
          await controller.pause();
          if (!current()) return;
        }
        _updateMediaInfo(controller.value);
        _textureIdNotifier.value = _readTextureId(controller);
        return;
      } catch (error) {
        if (!current()) return;
        final detail = _formatError(error);
        await _releaseController();
        if (!current()) return;
        if (detail != null) {
          _mediaInfo =
              PlayerMediaInfo(duration: 0, specificErrorMessage: detail);
          return;
        }
        if (attempt == 1) rethrow;
      } finally {
        if (identical(cancelled, _cancelInitialization)) {
          _cancelInitialization = null;
        }
      }
    }
  }

  void _updateMediaInfo(VideoPlayerValue value) {
    final size = value.size;
    final hasSize = size.isFinite && !size.isEmpty;
    _mediaInfo = PlayerMediaInfo(
      duration: value.duration.isNegative ? 0 : value.duration.inMilliseconds,
      video: [
        PlayerVideoStreamInfo(
          codec: PlayerVideoCodecParams(
            width: hasSize ? size.width.round() : 0,
            height: hasSize ? size.height.round() : 0,
            frameRate: _frameRate,
            name: 'default',
          ),
          codecName: 'default',
        ),
      ],
      audio: [
        PlayerAudioStreamInfo(
          codec: PlayerAudioCodecParams(name: 'default'),
          title: 'Default Audio Track',
          language: 'unknown',
          rawRepresentation: 'Default Audio Track',
        ),
      ],
      subtitle: [],
    );
  }

  Future<void> _control(
      Future<void> Function(VideoPlayerController) action) async {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    final previous = _pendingControl;
    final settled = Completer<void>();
    _pendingControl = settled.future;
    try {
      if (previous != null) await previous;
      if (identical(_controller, controller)) await action(controller);
    } finally {
      if (identical(_pendingControl, settled.future)) _pendingControl = null;
      settled.complete();
    }
  }

  @override
  void seek({required int position}) {
    _dispatch(seekAndWait(position: position));
  }

  @override
  Future<void> seekAndWait({required int position}) {
    final revision = ++_seekRevision;
    return _control((controller) async {
      if (revision != _seekRevision) return;
      final duration = controller.value.duration.inMilliseconds;
      final target = Duration(milliseconds: position.clamp(0, duration));
      _anchor(target);
      // AVFoundation sometimes completes a paused seek without sending
      // its callback. Confirm against the native position, never against
      // the optimistic UI clock, and let teardown abandon the wait.
      final pending = _pendingSeek = Completer<void>();
      final probe = Timer(const Duration(milliseconds: 250), () async {
        try {
          final actual = await controller.position;
          if (actual != null &&
              identical(_pendingSeek, pending) &&
              (actual - target).inMilliseconds.abs() <= 50) {
            pending.complete();
          }
        } catch (_) {
          // The original command still owns the result.
        }
      });
      try {
        await Future.any<void>([
          controller.seekTo(target),
          pending.future,
        ]).timeout(const Duration(seconds: 5));
      } catch (_) {
        if (!identical(_controller, controller)) return;
        _anchor(controller.value.position);
        rethrow;
      } finally {
        probe.cancel();
        if (identical(_pendingSeek, pending)) _pendingSeek = null;
      }
    });
  }

  @override
  Future<void> playDirectly() {
    _playRevision++;
    return _control((controller) => controller.play());
  }

  @override
  Future<void> pauseDirectly() => _control((controller) => controller.pause());

  /// Only the hardware texture is painted inside this boundary.
  final frameBoundaryKey = GlobalKey(debugLabel: 'VideoPlayer.frame');

  @override
  Future<PlayerFrame?> snapshot({int width = 0, int height = 0}) async {
    final generation = _generation;
    bool current() =>
        !_disposed &&
        generation == _generation &&
        (_controller?.value.isInitialized ?? false);
    if (kIsWeb || !current()) return null;
    final controller = _controller!;
    final at = position;
    try {
      final surface = frameBoundaryKey.currentContext?.findRenderObject();
      if (surface is RenderRepaintBoundary &&
          surface.attached &&
          surface.hasSize &&
          !surface.size.isEmpty) {
        final ratio = width > 0 && height > 0
            ? min(width / surface.size.width, height / surface.size.height)
            : 1.0;
        final frame = await surface.toImage(pixelRatio: ratio);
        try {
          if (!current()) return null;
          final data =
              await frame.toByteData(format: ui.ImageByteFormat.rawRgba);
          if (!current()) return null;
          if (data != null) {
            // External textures (e.g. Metal) can be omitted from toImage,
            // leaving a fully transparent buffer even for a playing video.
            final bytes =
                data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
            for (var i = 3; i < bytes.length; i += 4) {
              if (bytes[i] != 0) {
                return PlayerFrame(
                  width: frame.width,
                  height: frame.height,
                  bytes: bytes,
                );
              }
            }
          }
        } finally {
          frame.dispose();
        }
      }
    } catch (error) {
      debugPrint('Video Player texture unavailable: ${error.runtimeType}');
    }

    // Extracting a frame from the active local file runs off the UI thread.
    // Never open a second network stream or pass artwork off as a video frame.
    if (!current() ||
        controller.dataSourceType != DataSourceType.file ||
        at < 0) {
      return null;
    }
    try {
      final fileUri = Uri.parse(controller.dataSource);
      if (fileUri.host.isNotEmpty) return null;
      final frame = await ErikaPlayer.exportFrame(
        fileUri.toFilePath(),
        position: Duration(milliseconds: at),
        width: width,
        height: height,
        format: ErikaFrameFormat.rgba,
      );
      if (!current() ||
          frame.format != ErikaFrameFormat.rgba ||
          frame.width <= 0 ||
          frame.height <= 0 ||
          frame.bytes.length != frame.width * frame.height * 4) {
        return null;
      }
      return PlayerFrame(
        width: frame.width,
        height: frame.height,
        bytes: frame.bytes,
      );
    } catch (error) {
      debugPrint('Video Player frame unavailable: ${error.runtimeType}');
      return null;
    }
  }

  @override
  void setDecoders(PlayerMediaType type, List<String> decoders) {
    if (decoders.isEmpty) return;
    _decoders[type] = List.from(decoders);
    // video_player 不支持解码器选择
  }

  @override
  List<String> getDecoders(PlayerMediaType type) {
    return _decoders[type] ?? ['default'];
  }

  @override
  String? getProperty(String key) {
    return _properties[key];
  }

  @override
  void setProperty(String key, String value) {
    _properties[key] = value;
  }

  @override
  void setUserAgent(String ua) {
    _userAgent = ua.trim();
  }

  @override
  Future<void> setVideoSurfaceSize({int? width, int? height}) async {
    // video_player 插件使用 Flutter 纹理，由外层控制，保持空实现。
  }

  @override
  Future<void> setChapter(int index) async {
    // video_player 适配器不支持 MKV 章节。
  }

  @override
  void setPlaybackRate(double rate) {
    playbackRate = rate; // 这将调用setter
  }

  Future<void> _ensureFrameRate() {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return Future.value();
    return _readingFrameRate ??= _readFrameRate(controller);
  }

  Future<void> _readFrameRate(VideoPlayerController controller) async {
    final rate = await videoPlayerFrameRate(controller, probe: _frameRateProbe);
    if (!identical(_controller, controller) || rate == null) return;
    _frameRate = rate;
    _updateMediaInfo(controller.value);
  }

  @override
  Future<int?> stepForward() => _stepFrame(forward: true);

  @override
  Future<int?> stepBackward() => _stepFrame(forward: false);

  Future<int?> _stepFrame({required bool forward}) async {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return null;
    final revision = _seekRevision;
    final playback = _playRevision;
    await _ensureFrameRate();
    if (!identical(_controller, controller) ||
        playback != _playRevision ||
        _seekRevision != revision ||
        controller.value.isPlaying) {
      return null;
    }
    final target = frameStepTarget(
      positionMs: position,
      durationMs: _mediaInfo.duration,
      frameRate: _frameRate,
      forward: forward,
      firstFrameAtOrAfter: false,
    );
    if (target == null) return null;
    await seekAndWait(position: target.requestMs);
    if (!identical(_controller, controller) ||
        playback != _playRevision ||
        _seekRevision != revision + 1) {
      return null;
    }
    return target.pictureMs;
  }

  // 提供详细播放技术信息（video_player能力有限，返回基础信息）
  Map<String, dynamic> getDetailedMediaInfo() {
    final Map<String, dynamic> result = {
      'kernel': 'VideoPlayer',
      'videoParams': <String, dynamic>{},
      'audioParams': <String, dynamic>{},
      'tracks': <String, dynamic>{},
    };
    try {
      final v = _controller?.value;
      if (v != null && v.isInitialized) {
        result['videoParams'] = {
          'width': v.size.width.toInt(),
          'height': v.size.height.toInt(),
          'durationMs': v.duration.inMilliseconds,
          if (_frameRate != null) 'frameRate': _frameRate,
          'isPlaying': v.isPlaying,
        };
      }
    } catch (_) {}
    return result;
  }

  Future<Map<String, dynamic>> getDetailedMediaInfoAsync() async {
    await _ensureFrameRate();
    return getDetailedMediaInfo();
  }
}
