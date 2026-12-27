import 'package:fvp/mdk.dart' as mdk;
import 'package:flutter/foundation.dart';
// Required for Uint8List
import './abstract_player.dart';
import './mdk_frame_step.dart';
import './player_enums.dart';
import './player_data_models.dart';
import 'dart:async';
import 'package:nipaplay/utils/player_kernel_manager.dart';
import 'package:nipaplay/utils/subtitle_font_loader.dart';

@visibleForTesting
StreamSubscription<({mdk.MediaStatus oldValue, mdk.MediaStatus newValue})>?
    listenMdkMediaStatus(
  Object source,
  void Function(mdk.MediaStatus status) onStatus,
) {
  if (source
      is Stream<({mdk.MediaStatus oldValue, mdk.MediaStatus newValue})>) {
    return source.listen((event) => onStatus(event.newValue));
  }
  // Mainline FVP 0.33 registers a callback; the OHOS 0.37 fork uses a stream.
  (source as void Function(
    bool Function(mdk.MediaStatus oldStatus, mdk.MediaStatus status),
  ))((oldStatus, status) {
    onStatus(status);
    return true;
  });
  return null;
}

@visibleForTesting
void applyMdkUserAgentProperties(
  void Function(String key, String value) setter,
  String userAgent,
) {
  setter('avformat.user_agent', userAgent);
  setter('avio.user_agent', userAgent);
}

@visibleForTesting
void applyMdkHttpProxyProperties(
  void Function(String key, String value) setter,
  String httpProxy,
) {
  if (httpProxy.isEmpty) return;
  setter('avformat.http_proxy', httpProxy);
  setter('avio.http_proxy', httpProxy);
}

// Enum Converters
PlayerPlaybackState _toPlayerPlaybackState(mdk.PlaybackState state) {
  if (state == mdk.PlaybackState.stopped) return PlayerPlaybackState.stopped;
  if (state == mdk.PlaybackState.paused) return PlayerPlaybackState.paused;
  if (state == mdk.PlaybackState.playing) return PlayerPlaybackState.playing;
  return PlayerPlaybackState.stopped;
}

mdk.PlaybackState _fromPlayerPlaybackState(PlayerPlaybackState state) {
  switch (state) {
    case PlayerPlaybackState.stopped:
      return mdk.PlaybackState.stopped;
    case PlayerPlaybackState.paused:
      return mdk.PlaybackState.paused;
    case PlayerPlaybackState.playing:
      return mdk.PlaybackState.playing;
  }
}

mdk.MediaType _fromPlayerMediaType(PlayerMediaType type) {
  switch (type) {
    case PlayerMediaType.unknown:
      return mdk.MediaType.unknown;
    case PlayerMediaType.video:
      return mdk.MediaType.video;
    case PlayerMediaType.audio:
      return mdk.MediaType.audio;
    case PlayerMediaType.subtitle:
      return mdk.MediaType.subtitle;
  }
}

Future<T?> _probeMedia<T>(
  mdk.Player probe,
  String path,
  T? Function(mdk.MediaInfo) read,
) async {
  try {
    probe.mute = true;
    probe.media = path;
    final result = await probe.prepare().timeout(const Duration(seconds: 5));
    return result < 0 ? null : read(probe.mediaInfo);
  } finally {
    await Future<void>.sync(probe.dispose);
  }
}

Future<double?> probeLocalFrameRate(String path) => _probeMedia(
      mdk.Player(),
      path,
      (info) => info.video?.firstOrNull?.codec.frameRate,
    );

List<PlayerAudioStreamInfo> _audioStreams(
  List<mdk.AudioStreamInfo>? streams, {
  bool external = false,
}) {
  return [
    for (final (index, stream)
        in (streams ?? const <mdk.AudioStreamInfo>[]).indexed)
      PlayerAudioStreamInfo(
        codec: PlayerAudioCodecParams(
          name: stream.codec.codec,
          bitRate: stream.codec.bitRate,
          channels: stream.codec.channels,
          sampleRate: stream.codec.sampleRate,
        ),
        title: stream.metadata['title'] ?? 'Audio track $index',
        language: stream.metadata['language'] ?? 'unknown',
        metadata: {
          ...stream.metadata,
          'codec': stream.codec.codec,
          'channels': stream.codec.channels.toString(),
          'samplerate': stream.codec.sampleRate.toString(),
          'bitrate': stream.codec.bitRate.toString(),
        },
        rawRepresentation: stream.toString(),
        isExternal: external,
      ),
  ];
}

PlayerMediaInfo _toPlayerMediaInfo(
  mdk.MediaInfo mdkInfo,
  List<PlayerAudioStreamInfo> externalAudio,
) {
  return PlayerMediaInfo(
    duration: mdkInfo.duration,
    video: mdkInfo.video?.map((stream) {
      final codec = stream.codec;
      final name = codec.codec.isEmpty ? 'unknown' : codec.codec;
      return PlayerVideoStreamInfo(
        codec: PlayerVideoCodecParams(
          width: codec.width,
          height: codec.height,
          name: name,
          frameRate: codec.frameRate,
          bitRate: codec.bitRate,
        ),
        codecName: name,
      );
    }).toList(),
    subtitle: mdkInfo.subtitle?.indexed.map((entry) {
      final (index, track) = entry;
      return PlayerSubtitleStreamInfo(
        title: track.metadata['title'] ?? 'Subtitle track $index',
        language: track.metadata['language'] ?? 'unknown',
        metadata: track.metadata,
        rawRepresentation: track.toString(),
      );
    }).toList(),
    audio: [
      ..._audioStreams(mdkInfo.audio),
      ...externalAudio,
    ],
  );
}

class MdkPlayerAdapter
    implements
        AbstractPlayer,
        AsyncDisposablePlayer,
        AsyncSeekPlayer,
        ExternalAudioPlayer,
        AsyncStopPlayer,
        BufferingAwarePlayer {
  final ValueNotifier<bool> _buffering = ValueNotifier<bool>(false);

  @override
  ValueListenable<bool> get buffering => _buffering;
  late mdk.Player _mdkPlayer;
  double _playbackRate = 1.0;
  List<String> _videoDecoders = const [];
  List<String> _audioDecoders = const [];
  final Map<String, String> _stickyProperties = {};
  String? _activeVideoDecoder;
  String? _activeAudioDecoder;
  // MDK indexes tracks relative to the current audio source and only
  // exposes the main file in mediaInfo. Keep the menu's indices stable.
  final _audioTrackVersion = ValueNotifier<int>(0);
  @override
  Listenable get audioTrackChanges => _audioTrackVersion;
  int _audioRevision = 0;
  String? _externalAudioFile;
  List<PlayerAudioStreamInfo> _externalAudio = const [];
  int _embeddedAudioCount = 0;
  String? _playingAudioFile;
  ({String? file, List<int> tracks})? _pendingAudioSelection;
  final String _httpProxy;
  // 幂等守卫：热切换主路径（步骤 3.1）与 finally 兜底会先后调用
  // disposeAsync，必须合并为同一次 teardown，杜绝 double mdkPlayerAPI_delete。
  bool _isDisposed = false;
  Future<void>? _disposeAsyncFuture;
  Future<void>? _pendingStop;
  final Set<String> _callsAfterTeardown = {};
  // Bumped by every seek, so a resume seek stops asking again once anything
  // has asked for another position.
  int _seekGeneration = 0;
  int? _pendingUserSeekMs;
  Completer<void>? _seekDone;
  int _transportRevision = 0;
  int? _steppedVideoMs;
  Completer<void>? _seekSettled;
  StreamSubscription<({mdk.MediaStatus oldValue, mdk.MediaStatus newValue})>?
      _mediaStatusSubscription;
  MdkPlayerAdapter({String? httpProxy})
      : _httpProxy = (httpProxy ?? '').trim() {
    _mdkPlayer = mdk.Player();
    _attachMdkEventListeners();
    _applyInitialSettings();
  }

  mdk.Player Function() _createAudioProbe = mdk.Player.new;

  @visibleForTesting
  MdkPlayerAdapter.withPlayer(
    mdk.Player player, {
    mdk.Player Function()? createAudioProbe,
  }) : _httpProxy = '' {
    if (createAudioProbe != null) _createAudioProbe = createAudioProbe;
    _mdkPlayer = player;
    _attachMdkBufferingListener();
  }

  void _attachMdkBufferingListener() {
    _mediaStatusSubscription =
        listenMdkMediaStatus(_mdkPlayer.onMediaStatus, (status) {
      if (!_isDisposed) {
        _buffering.value = status.test(mdk.MediaStatus.buffering);
      }
      if (!status.test(mdk.MediaStatus.seeking)) _settleSeek();
      PlayerNativeLogTap.observer?.call(
          'mdk',
          identityHashCode(this),
          status.test(mdk.MediaStatus.invalid) ? 'error' : 'status',
          'media_status',
          status.toString());
    });
    _buffering.value = _mdkPlayer.mediaStatus.test(mdk.MediaStatus.buffering);
  }

  void _attachMdkEventListeners() {
    _attachMdkBufferingListener();
    try {
      void handleEvent(mdk.MediaEvent e) {
        switch (e.category) {
          case 'decoder.video':
            _activeVideoDecoder = e.detail;
            break;
          case 'decoder.audio':
            _activeAudioDecoder = e.detail;
            break;
        }
        PlayerNativeLogTap.observer?.call('mdk', identityHashCode(this),
            'event', e.category, 'error=${e.error} detail=${e.detail}');
      }

      // FVP 0.33 exposes onEvent as a callback registrar, while 0.37 exposes
      // it as a Stream. Keep both forms working so the shared dependency graph
      // can stay on the mainline version and HarmonyOS can use its newer fork.
      final dynamic eventSource = _mdkPlayer.onEvent;
      if (eventSource is Stream<mdk.MediaEvent>) {
        eventSource.listen(handleEvent);
      } else {
        (eventSource as void Function(void Function(mdk.MediaEvent)))
            .call(handleEvent);
      }
    } catch (e) {
      debugPrint('MDK: 注册事件监听失败: $e');
    }
  }

  void _setStickyProperty(String key, String value) {
    _stickyProperties[key] = value;
    _mdkPlayer.setProperty(key, value);
  }

  void _applyInitialSettings() {
    try {
      applyMdkHttpProxyProperties(_setStickyProperty, _httpProxy);
      _setStickyProperty('auto_load', '0');
      _setStickyProperty('subtitle', '1');
      // 重新应用播放速度设置
      if (_playbackRate != 1.0) {
        _mdkPlayer.playbackRate = _playbackRate;
        debugPrint('MDK: 初始化时应用播放速度: ${_playbackRate}x');
      }
    } catch (e) {
      debugPrint('MDK: 初始化设置失败: $e');
    }

    _configureSubtitleFonts();
  }

  void _configureSubtitleFonts() {
    if (!(defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS ||
        defaultTargetPlatform.name == 'ohos')) {
      return;
    }

    unawaited(() async {
      try {
        final fontInfo = await ensureSubtitleFontFromAsset(
          assetPath: 'assets/subfont.ttf',
          fileName: 'subfont.ttf',
        );

        if (fontInfo == null) {
          debugPrint('MDK: 字幕字体准备失败，使用系统默认字体');
          return;
        }

        if (_isDisposed) return;
        final fontsDir = fontInfo['directory'];
        final fontFile = fontInfo['filePath'];
        if (fontsDir == null || fontFile == null) {
          debugPrint('MDK: 字幕字体路径信息不完整');
          return;
        }
        const fontName = 'Droid Sans Fallback';

        try {
          _mdkPlayer.setProperty('subtitle.font', fontName);
          _mdkPlayer.setProperty('subtitle.fonts.dir', fontsDir);
          _mdkPlayer.setProperty('subtitle.fonts.file', fontFile);
        } catch (e) {
          debugPrint('MDK: 设置播放器字幕字体失败: $e');
        }

        try {
          mdk.setGlobalOption('subtitle.font', fontName);
          mdk.setGlobalOption('subtitle.fonts.dir', fontsDir);
          mdk.setGlobalOption('subtitle.fonts.file', fontFile);
        } catch (e) {
          debugPrint('MDK: 设置全局字幕字体失败: $e');
        }

        debugPrint('MDK: 字幕字体已配置，目录: $fontsDir');
      } catch (e) {
        debugPrint('MDK: 配置字幕字体过程中出错: $e');
      }
    }());
  }

  /// fvp deletes the native player on another isolate while this one runs
  /// on, and its members call through that player's function table, which
  /// is gone then. Once teardown begins, members answer as a stopped player
  /// with no media and change nothing; the first call of each is traced
  /// with its caller.
  bool _released(String member) {
    if (!_isDisposed) return false;
    if (_callsAfterTeardown.add(member)) {
      final caller = StackTrace.current.toString().split('\n').skip(1).take(14);
      PlayerKernelManager.traceHotSwapStage(
          'mdk $member called after teardown began\n${caller.join('\n')}');
    }
    return true;
  }

  @override
  double get volume => _mdkPlayer.volume;
  @override
  set volume(double value) {
    if (_released('volume=')) return;
    _mdkPlayer.volume = value;
  }

  @override
  double get playbackRate => _playbackRate;
  @override
  set playbackRate(double value) {
    _playbackRate = value;
    if (_released('playbackRate=')) return;
    try {
      _mdkPlayer.playbackRate = value;
      debugPrint('MDK: 设置播放速度: ${value}x');
    } catch (e) {
      debugPrint('MDK: 设置播放速度失败: $e');
    }
  }

  @override
  PlayerPlaybackState get state => _toPlayerPlaybackState(_mdkPlayer.state);
  @override
  set state(PlayerPlaybackState value) {
    if (_released('state=')) return;
    if (value != PlayerPlaybackState.paused) {
      _transportRevision++;
      _steppedVideoMs = null;
    }
    _mdkPlayer.state = _fromPlayerPlaybackState(value);
    final pending = _pendingAudioSelection;
    if (value == PlayerPlaybackState.playing && pending != null) {
      _pendingAudioSelection = null;
      _applyAudioSelection(pending.file, pending.tracks);
    }
  }

  @override
  ValueListenable<int?> get textureId => _mdkPlayer.textureId;

  @override
  String get media => _mdkPlayer.media;
  @override
  set media(String value) {
    if (_isDisposed) throw StateError('MDK player is disposed');
    if (_mdkPlayer.media != value) {
      _cancelPendingSeek();
      _buffering.value = false;
      _activeVideoDecoder = null;
      _activeAudioDecoder = null;
      _resetAudioSources();
    }
    _mdkPlayer.media = value;
  }

  @override
  PlayerMediaInfo get mediaInfo => _released('mediaInfo')
      ? PlayerMediaInfo(duration: 0)
      : _toPlayerMediaInfo(_mdkPlayer.mediaInfo, _externalAudio);

  @override
  List<int> get activeSubtitleTracks => _mdkPlayer.activeSubtitleTracks;
  @override
  set activeSubtitleTracks(List<int> value) {
    if (_released('activeSubtitleTracks=')) return;
    _mdkPlayer.activeSubtitleTracks = value;
  }

  @override
  List<int> get activeAudioTracks {
    final pending = _pendingAudioSelection;
    final active = pending?.tracks ?? _mdkPlayer.activeAudioTracks;
    if ((pending == null ? _playingAudioFile : pending.file) == null) {
      return active;
    }
    return [for (final index in active) _embeddedAudioCount + index];
  }

  @override
  set activeAudioTracks(List<int> value) {
    if (_released('activeAudioTracks=')) return;
    if (_externalAudio.isEmpty) {
      _mdkPlayer.activeAudioTracks = value;
      return;
    }
    if (value.isEmpty) {
      _selectAudio(_playingAudioFile, const []);
      return;
    }
    final external = value.first >= _embeddedAudioCount;
    final offset = external ? _embeddedAudioCount : 0;
    final count = external ? _externalAudio.length : _embeddedAudioCount;
    if (value.any((index) => index < offset || index >= offset + count)) return;
    final relative = [for (final index in value) index - offset];
    _selectAudio(external ? _externalAudioFile : null, relative);
  }

  void _selectAudio(String? file, List<int> tracks) {
    // While paused, detaching a source can join a decoder that is waiting
    // for the audio output to resume. Remember only the last menu choice.
    if (_mdkPlayer.state == mdk.PlaybackState.paused) {
      _pendingAudioSelection = (file: file, tracks: tracks);
      return;
    }
    _pendingAudioSelection = null;
    _applyAudioSelection(file, tracks);
  }

  void _applyAudioSelection(String? file, List<int> tracks) {
    if (file == _playingAudioFile) {
      if (!listEquals(tracks, _mdkPlayer.activeAudioTracks)) {
        _mdkPlayer.activeAudioTracks = tracks;
      }
      return;
    }
    // Native position can lag behind the last scrub still in the queue.
    final position = _pendingUserSeekMs ?? _mdkPlayer.position;
    _mdkPlayer.setMedia(file ?? '', mdk.MediaType.audio);
    _mdkPlayer.activeAudioTracks = tracks;
    _playingAudioFile = file;
    // The new source otherwise starts at zero and drags the playback clock
    // back. Seeking through the adapter also respects a later user seek.
    if (position > 0) {
      unawaited(_seek(timeMs: position, audioAlignment: true)
          .then<void>((_) {}, onError: (Object error) {
        debugPrint('MDK: 无法对齐外挂音轨 (${error.runtimeType})');
      }));
    }
  }

  @override
  int get position => _released('position') ? 0 : _mdkPlayer.position;

  @override
  int get bufferedPosition {
    if (_released('bufferedPosition')) return 0;
    try {
      final bufferedDuration = _mdkPlayer.buffered();
      if (bufferedDuration <= 0) {
        return 0;
      }
      final endPosition = _mdkPlayer.position + bufferedDuration;
      final duration = _mdkPlayer.mediaInfo.duration;
      if (duration > 0) {
        return endPosition.clamp(0, duration).toInt();
      }
      return endPosition;
    } catch (_) {
      return 0;
    }
  }

  @override
  void setBufferRange({int minMs = -1, int maxMs = -1, bool drop = false}) {
    if (_released('setBufferRange')) return;
    try {
      _mdkPlayer.setBufferRange(min: minMs, max: maxMs, drop: drop);
    } catch (e) {
      debugPrint('MDK: 设置缓冲范围失败: $e');
    }
  }

  @override
  bool get supportsExternalSubtitles => true;

  @override
  Future<int?> updateTexture() {
    try {
      final originalFuture = _mdkPlayer.updateTexture();
      return originalFuture.timeout(const Duration(seconds: 10), onTimeout: () {
        throw TimeoutException(
            'Texture update timed out for ${_mdkPlayer.media}');
      });
    } catch (e) {
      rethrow;
    }
  }

  void _resetAudioSources() {
    _audioRevision++;
    _externalAudioFile = null;
    _externalAudio = const [];
    _embeddedAudioCount = 0;
    _playingAudioFile = null;
    _pendingAudioSelection = null;
  }

  Future<List<PlayerAudioStreamInfo>> _probeAudio(String path) async =>
      await _probeMedia(_createAudioProbe(), path,
          (info) => _audioStreams(info.audio, external: true)) ??
      const [];

  @override
  Future<bool> attachExternalAudio(String path,
      {bool Function()? isCurrent}) async {
    if (path.isEmpty || _isDisposed || isCurrent?.call() == false) return false;
    if (_externalAudioFile == path) return true;
    final revision = ++_audioRevision;
    final tracks = await _probeAudio(path);
    if (_isDisposed ||
        revision != _audioRevision ||
        tracks.isEmpty ||
        isCurrent?.call() == false) {
      return false;
    }
    _embeddedAudioCount = _mdkPlayer.mediaInfo.audio?.length ?? 0;
    _externalAudio = tracks;
    _externalAudioFile = path;
    // A late download must not override a language selected by the user.
    if (_embeddedAudioCount == 0 || _playingAudioFile != null) {
      _selectAudio(path, [0]);
    }
    _audioTrackVersion.value++;
    return true;
  }

  @override
  void setMedia(String path, PlayerMediaType type) {
    if (_released('setMedia')) return;
    if (type == PlayerMediaType.video || type == PlayerMediaType.unknown) {
      _cancelPendingSeek();
      _resetAudioSources();
      _buffering.value = false;
    }
    if (type == PlayerMediaType.audio) {
      if (path.isEmpty && _externalAudio.isNotEmpty) {
        _audioRevision++;
        _externalAudioFile = null;
        _externalAudio = const [];
        _pendingAudioSelection = null;
        if (_playingAudioFile != null) {
          _selectAudio(null, _embeddedAudioCount > 0 ? [0] : []);
        }
        _audioTrackVersion.value++;
        return;
      }
      _resetAudioSources();
    }
    _mdkPlayer.setMedia(path, _fromPlayerMediaType(type));
  }

  @override
  Future<void> prepare() async {
    if (_released('prepare')) return;
    try {
      await _mdkPlayer.prepare().timeout(const Duration(seconds: 10));
      // prepare后重新应用播放速度，确保设置生效
      if (_playbackRate != 1.0) {
        _mdkPlayer.playbackRate = _playbackRate;
        debugPrint('MDK: prepare后应用播放速度: ${_playbackRate}x');
      }
    } catch (e) {
      rethrow;
    }
  }

  // MDK's default includes keyFrame. With a long GOP the selected keyframe
  // can be seconds away from the requested subtitle and danmaku timestamp.
  static const _timeSeekFlags =
      mdk.SeekFlag(mdk.SeekFlag.fromStart | mdk.SeekFlag.inCache);

  @override
  void seek({required int position}) {
    if (_released('seek')) return;
    unawaited(seekAndWait(position: position).catchError((Object error) {
      if (!_isDisposed) debugPrint('MDK: 跳转失败: ${error.runtimeType}');
    }));
  }

  @override
  Future<void> stopAndWait({bool clearMedia = false}) {
    if (_released('stopAndWait')) return Future<void>.value();
    _audioRevision++;
    _cancelPendingSeek();
    final stop = (_pendingStop ?? Future<void>.value())
        .then((_) => _stopNative(clearMedia: clearMedia));
    // Propagate failure to this caller, but let a later retry or disposal
    // proceed once the native operation has settled.
    _pendingStop = stop.catchError((Object _) {});
    return stop;
  }

  Future<void> _stopNative({required bool clearMedia}) async {
    debugPrint('[PlayerReset] MDK native stop requested');
    await _mdkPlayer.setStateOffThread(mdk.PlaybackState.stopped);
    debugPrint('[PlayerReset] MDK native stop completed');
    if (clearMedia) {
      _buffering.value = false;
      _activeVideoDecoder = null;
      _activeAudioDecoder = null;
      _resetAudioSources();
      debugPrint('[PlayerReset] MDK media clear requested');
      await _mdkPlayer.setMediaOffThread('');
      debugPrint('[PlayerReset] MDK media clear completed');
    }
  }

  @override
  Future<void> seekAndWait({required int position}) async {
    await _seek(timeMs: position);
  }

  @override
  Future<int?> stepForward() => _seek(forward: true);

  @override
  Future<int?> stepBackward() => _seek(forward: false);

  // FVP has one seek callback per player. Replacing it during a frame step
  // can cancel the pending callback (-2) AND reject the new time seek (-10).
  // Wait for the native operation. Only the latest time seek survives, with
  // any frame steps requested *after* it kept in order.
  Future<int?> _seek({
    int? timeMs,
    bool forward = false,
    bool audioAlignment = false,
  }) async {
    if (_released('seek')) return null;
    final frame = timeMs == null;
    final generation = frame ? _seekGeneration : ++_seekGeneration;
    // An alignment inherits a pending user target but never pins its own
    // clock snapshot across successive track changes.
    if (!frame && !audioAlignment) _pendingUserSeekMs = timeMs;
    final transport = _transportRevision;
    bool current() => !_isDisposed &&
        generation == _seekGeneration &&
        (!frame || transport == _transportRevision);

    final previous = _seekDone;
    final done = _seekDone = Completer<void>();
    try {
      if (previous != null) await previous.future;
      if (!current()) return null;
      if (frame && _mdkPlayer.mediaStatus.test(mdk.MediaStatus.seeking)) {
        await _untilSeekSettled();
        if (!current()) return null;
      }
      if (!frame) _steppedVideoMs = null;
      // With audio the master clock can stay ahead of paused video. Use
      // the last picture's PTS when stepping backward.
      final request = timeMs == null
          ? mdkFrameStep(forward ? 0 : _steppedVideoMs ?? position, forward)
          : (position: timeMs, flags: _timeSeekFlags);
      if (request == null) return null;
      for (var attempt = 0; attempt < 3; attempt++) {
        final at = await _mdkPlayer
            .seek(position: request.position, flags: request.flags)
            .timeout(const Duration(seconds: 3), onTimeout: () => -3);
        if (!current()) return null;
        if (at >= 0) {
          if (frame) _steppedVideoMs = at;
          return at;
        }
        // An active-track change can trigger a native seek of its own.
        if (at != -2 && at != -10) return null;
        await _untilSeekSettled();
        if (!current()) return null;
      }
      return null;
    } finally {
      if (!frame && generation == _seekGeneration) _pendingUserSeekMs = null;
      if (identical(_seekDone, done)) _seekDone = null;
      done.complete();
    }
  }

  Future<void> _untilSeekSettled() {
    if (!_mdkPlayer.mediaStatus.test(mdk.MediaStatus.seeking)) {
      return Future<void>.value();
    }
    return (_seekSettled ??= Completer<void>())
        .future
        .timeout(const Duration(seconds: 2), onTimeout: () {});
  }

  void _cancelPendingSeek() {
    _pendingUserSeekMs = null;
    _seekDone = null;
    _steppedVideoMs = null;
    _seekGeneration++;
    _settleSeek();
  }

  void _settleSeek() {
    final settled = _seekSettled;
    _seekSettled = null;
    if (settled != null && !settled.isCompleted) settled.complete();
  }

  @override
  void dispose() {
    unawaited(disposeAsync().catchError((Object error, StackTrace stack) {
      debugPrint('MDK: asynchronous disposal failed: $error');
    }));
  }

  @override
  Future<void> disposeAsync() =>
      _disposeAsyncFuture ??= _disposeAsyncInternal();

  Future<void> _disposeAsyncInternal() async {
    _isDisposed = true;
    try {
      await _pendingStop;
    } finally {
      _buffering.dispose();
      _audioTrackVersion.dispose();
      _settleSeek();
      await _mediaStatusSubscription?.cancel();
      PlayerKernelManager.traceHotSwapStage('mdk teardown: begin');
      await Future<void>.sync(_mdkPlayer.dispose);
      PlayerKernelManager.traceHotSwapStage('mdk teardown: complete');
    }
  }

  @override
  Future<PlayerFrame?> snapshot({int width = 0, int height = 0}) async {
    if (_released('snapshot')) return null;
    final Uint8List? frameBytes =
        await _mdkPlayer.snapshot(width: width, height: height);
    if (frameBytes == null) {
      if (width <= 0) width = 128;
      if (height <= 0) height = 72;
      final int numBytes = width * height * 4;
      final Uint8List blackBytes = Uint8List(numBytes);
      for (int i = 3; i < numBytes; i += 4) {
        blackBytes[i] = 255;
      }
      return PlayerFrame(width: width, height: height, bytes: blackBytes);
    }
    return PlayerFrame(
      width: width,
      height: height,
      bytes: frameBytes,
    );
  }

  @override
  void setDecoders(PlayerMediaType type, List<String> decoders) {
    switch (type) {
      case PlayerMediaType.video:
        _videoDecoders = List<String>.from(decoders);
        break;
      case PlayerMediaType.audio:
        _audioDecoders = List<String>.from(decoders);
        break;
      default:
        break;
    }
    if (_released('setDecoders')) return;
    _mdkPlayer.setDecoders(_fromPlayerMediaType(type), decoders);
  }

  @override
  List<String> getDecoders(PlayerMediaType type) {
    switch (type) {
      case PlayerMediaType.video:
        if (_videoDecoders.isNotEmpty) return List<String>.from(_videoDecoders);
        return List<String>.from(_mdkPlayer.videoDecoders);
      case PlayerMediaType.audio:
        if (_audioDecoders.isNotEmpty) return List<String>.from(_audioDecoders);
        return List<String>.from(_mdkPlayer.audioDecoders);
      default:
        return const [];
    }
  }

  @override
  String? getProperty(String key) {
    switch (key) {
      case 'decoder.video':
        return _activeVideoDecoder;
      case 'decoder.audio':
        return _activeAudioDecoder;
    }
    if (_released('getProperty')) return null;
    return _mdkPlayer.getProperty(key);
  }

  @override
  void setUserAgent(String ua) {
    applyMdkUserAgentProperties(setProperty, ua);
    debugPrint('MDK: 已设置 user-agent: ${ua.isEmpty ? "(默认)" : ua}');
  }

  @override
  void setProperty(String key, String value) {
    if (_released('setProperty')) return;
    try {
      _setStickyProperty(key, value);
    } catch (e) {
      debugPrint('MDK: 设置属性失败: $e');
    }
  }

  @override
  Future<void> setVideoSurfaceSize({int? width, int? height}) async {
    // MDK 内核由自身窗口管理渲染尺寸，这里保持空实现。
  }

  @override
  Future<void> setChapter(int index) async {
    // MDK 内核暂未暴露章节跳转（MediaInfo.ChapterInfo 存在但适配器未接入）。
  }

  @override
  Future<void> playDirectly() async {
    if (_released('playDirectly')) return;
    try {
      state = PlayerPlaybackState.playing;
    } catch (e) {}
  }

  @override
  Future<void> pauseDirectly() async {
    if (_released('pauseDirectly')) return;
    try {
      state = PlayerPlaybackState.paused;
    } catch (e) {}
  }

  @override
  void setPlaybackRate(double rate) {
    playbackRate = rate;
  }

  // 提供详细播放技术信息（MDK）
  Map<String, dynamic> getDetailedMediaInfo() {
    if (_released('getDetailedMediaInfo')) {
      return {'kernel': 'MDK', 'video': <dynamic>[], 'audio': <dynamic>[], 'duration': 0};
    }
    final info = _mdkPlayer.mediaInfo;
    return {
      'kernel': 'MDK',
      'duration': info.duration,
      'format': info.format,
      'bitRate': info.bitRate,
      'video': [
        for (final video in info.video ?? const <mdk.VideoStreamInfo>[])
          {
            'codecName': video.codec.codec,
            'width': video.codec.width,
            'height': video.codec.height,
            'frameRate': video.codec.frameRate,
            'bitRate': video.codec.bitRate,
            'raw': video.toString(),
          },
      ],
      'audio': [
        for (final audio in [
          ..._audioStreams(info.audio),
          ..._externalAudio,
        ])
          {
            'codecName': audio.codec.name,
            'bitRate': audio.codec.bitRate,
            'channels': audio.codec.channels,
            'sampleRate': audio.codec.sampleRate,
            'isExternal': audio.isExternal,
            'raw': audio.rawRepresentation,
          },
      ],
    };
  }

  // MDK 的异步接口：直接返回同步结果（MDK 获取多为同步）
  Future<Map<String, dynamic>> getDetailedMediaInfoAsync() async {
    return getDetailedMediaInfo();
  }

  /// libmdk's version as major.minor.patch. Classic never reads this.
  String? get nativeVersion {
    try {
      final v = mdk.version();
      return '${(v >> 16) & 0xff}.${(v >> 8) & 0xff}.${v & 0xff}';
    } catch (_) {
      return null;
    }
  }

  /// MDK's typed stream parameters and the decoders it was given, for
  /// diagnostics. Classic never calls this.
  Map<String, Object?> nativeStreamFacts() {
    Object? read(Object? Function() value) {
      try {
        return value();
      } catch (_) {
        return null;
      }
    }

    if (_released('nativeStreamFacts')) return const {};
    final dynamic info = _mdkPlayer.mediaInfo;
    return {
      'format': read(() => info.format),
      'bitRate': read(() => info.bitRate),
      'video': [
        for (final dynamic v in (read(() => info.video) as List?) ?? const [])
          {
            'codec': read(() => v.codec.codec),
            'bitRate': read(() => v.codec.bitRate),
            'frameRate': read(() => v.codec.frameRate),
            'formatName': read(() => v.codec.formatName),
            'width': read(() => v.codec.width),
            'height': read(() => v.codec.height),
          }
      ],
      'audio': [
        for (final dynamic a in (read(() => info.audio) as List?) ?? const [])
          {
            'codec': read(() => a.codec.codec),
            'bitRate': read(() => a.codec.bitRate),
            'channels': read(() => a.codec.channels),
            'sampleRate': read(() => a.codec.sampleRate),
          }
      ],
      'videoDecoders': read(() => getDecoders(PlayerMediaType.video)),
      'audioDecoders': read(() => getDecoders(PlayerMediaType.audio)),
    };
  }
}
