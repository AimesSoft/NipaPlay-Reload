import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../erika_event.dart';
import '../platform/erika_transport.dart';

/// A track as reported by `@aimessoft/liberika-web`.
@immutable
class ErikaWebTrack {
  const ErikaWebTrack({
    required this.id,
    required this.type,
    this.codec = '',
    this.name = '',
    this.language = '',
    this.width = 0,
    this.height = 0,
    this.sampleRate = 0,
    this.channels = 0,
    this.profile = 0,
    this.level = 0,
  });

  final int id;

  /// `video`, `audio`, `subtitle` or `attachment`.
  final String type;
  final String codec;
  final String name;
  final String language;
  final int width;
  final int height;
  final int sampleRate;
  final int channels;
  final int profile;
  final int level;
}

@immutable
class ErikaWebChapter {
  const ErikaWebChapter({required this.title, required this.start, this.end});

  final String title;
  final double start;
  final double? end;
}

/// The result of `Player.open`.
@immutable
class ErikaWebMediaInfo {
  const ErikaWebMediaInfo({
    required this.duration,
    required this.tracks,
    this.chapters = const <ErikaWebChapter>[],
    this.containerFormat,
    this.containerBitRate,
    this.videoTrack,
    this.audioTrack,
    this.subtitleTrack,
    this.decoder = '',
  });

  final double duration;
  final List<ErikaWebTrack> tracks;
  final List<ErikaWebChapter> chapters;
  final String? containerFormat;
  final int? containerBitRate;
  final int? videoTrack;
  final int? audioTrack;
  final int? subtitleTrack;
  final String decoder;
}

/// A DOM event of the browser player, reduced to what the backend needs.
@immutable
class ErikaWebSignal {
  const ErikaWebSignal(this.type, {this.time, this.message, this.info});

  /// `loaded`, `timeupdate`, `play`, `pause`, `ended`, `playblocked` or
  /// `error`.
  final String type;
  final double? time;
  final String? message;
  final ErikaWebMediaInfo? info;
}

/// One `Player` of `@aimessoft/liberika-web` bound to one canvas.
///
/// The production implementation is JS interop; tests substitute a fake.
abstract interface class ErikaWebPlayerHandle {
  /// The `HTMLCanvasElement` the player draws to.
  Object get canvas;
  Stream<ErikaWebSignal> get signals;
  double get currentTime;
  ({double volume, bool muted}) get volume;
  double get subtitleDelay;

  Future<ErikaWebMediaInfo> open(String uri);
  Future<void> close();
  Future<void> play();
  Future<void> pause();
  Future<void> seek(double seconds);
  Future<void> setRate(double rate);
  void setVolume(double volume);
  void setMuted(bool muted);
  Future<void> selectAudio(int? id);
  Future<void> selectSubtitle(int? id);
  Future<String> fetchText(String uri);
  Future<void> addSubtitle(String text);
  Future<void> setSubtitleDelay(double seconds);
  Future<void> setSubtitleLayout(String layout);
  Future<void> configureSubtitles({double? scale});
  Future<int> addDanmaku(String text);
  Future<void> clearDanmaku();
  Future<void> sendDanmaku(String text, int color);
  Future<void> configureDanmaku(Map<String, Object?> options);

  /// `status` keys: `requestedMode`, `activeBackend` (strings),
  /// `fallbackCount`, `upscaledFrames`.
  Future<Map<String, Object?>> setUpscaler(String mode);
  Future<Map<String, Object?>> getUpscalerStatus();
  Future<void> loadUpscalerModel(String name, Uint8List data);
  Future<void> clearUpscalerModel();
  Future<Uint8List> capture(int? width);
  Future<void> destroy();
}

/// Loads the browser runtime and creates players.
abstract interface class ErikaWebRuntime {
  Future<ErikaWebPlayerHandle> createPlayer();
}

const int _stateIdle = 0;

/// Implements `erika_flutter/player` commands and `erika_flutter/events` on
/// top of `@aimessoft/liberika-web`, so `ErikaPlayer` needs no Web-specific
/// code path. Everything the browser runtime cannot do throws
/// [UnsupportedError].
class ErikaWebBackend implements ErikaTransport {
  ErikaWebBackend(this._runtime);

  final ErikaWebRuntime _runtime;
  final Map<int, _Session> _sessions = <int, _Session>{};
  final StreamController<dynamic> _events =
      StreamController<dynamic>.broadcast();
  int _nextPlayerId = 1;

  /// The canvas of player [playerId], for the platform view to host.
  Object? canvasOf(int playerId) => _sessions[playerId]?.handle.canvas;

  @override
  Stream<dynamic> receiveBroadcastStream() => _events.stream;

  @override
  Future<T?> invokeMethod<T>(String method, [dynamic arguments]) async {
    final args = arguments is Map
        ? Map<String, Object?>.from(arguments)
        : const <String, Object?>{};
    final Object? result = await _dispatch(method, args);
    return result as T?;
  }

  static Future<Object?> _void(Future<void> future) async {
    await future;
    return null;
  }

  _Session _session(Map<String, Object?> args) {
    final id = args['playerId'];
    final session = id is int ? _sessions[id] : null;
    if (session == null) {
      throw StateError('Erika player $id does not exist.');
    }
    return session;
  }

  Future<Object?> _dispatch(String method, Map<String, Object?> args) async {
    // Unsupported methods fail first: some (textures) carry no player id.
    if (_unsupportedHint.containsKey(method)) {
      throw UnsupportedError(
        'Erika $method is not supported on Web. ${_unsupportedHint[method]}',
      );
    }
    switch (method) {
      case 'create':
        return _create(args);
      case 'dispose':
        return _void(_disposeSession(args));
      // Web draws to a canvas the player owns; a view only hosts it, and the
      // native window overlay has nothing to detach.
      case 'attachView':
      case 'detachView':
      case 'detachOverlay':
        return null;
    }
    final session = _session(args);
    switch (method) {
      case 'open':
        return session.open(args);
      case 'close':
        return _void(session.closeMedia());
      case 'play':
        return _void(session.play());
      case 'pause':
        return _void(session.pause());
      case 'stop':
        return _void(session.stop());
      case 'seek':
        return _void(session.seek(_micros(args['positionMicros'])));
      case 'setPlaybackRate':
        return _void(session.handle.setRate(_double(args['rate'])));
      case 'setVolume':
        session.handle.setVolume(_double(args['volume']));
        return null;
      case 'tracks':
        return session.trackMaps();
      case 'selectAudioTrack':
        return _void(session.selectAudio(args['trackId'] as int?));
      case 'selectSubtitleTrack':
        return _void(session.selectSubtitle(args['trackId'] as int?));
      case 'addExternalSubtitle':
        return session.addExternalSubtitle(args['uri'] as String);
      case 'removeSubtitleTrack':
        return _void(session.removeSubtitleTrack(args['trackId'] as int));
      case 'setSubtitleScale':
        return _void(
          session.handle.configureSubtitles(scale: _double(args['scale'])),
        );
      case 'loadDanmakuFile':
        return session.loadDanmakuFile(args['uri'] as String, replace: true);
      case 'loadDanmakuJson':
        return session.loadDanmaku(args['json'] as String, replace: true);
      case 'addDanmakuTrackFile':
        _requireNoTrackOffset(args);
        return session.loadDanmakuFile(
          args['uri'] as String,
          name: args['name'] as String?,
        );
      case 'addDanmakuTrackJson':
        _requireNoTrackOffset(args);
        return session.loadDanmaku(
          args['json'] as String,
          name: args['name'] as String?,
        );
      case 'danmakuTracks':
        return session.danmakuTrackMaps();
      case 'clearDanmaku':
        return _void(session.clearDanmaku());
      case 'setDanmakuEnabled':
        return _void(
          session.handle.configureDanmaku(<String, Object?>{
            'enabled': args['enabled'],
          }),
        );
      case 'setDanmakuConfig':
        return _void(session.handle.configureDanmaku(_danmakuOptions(args)));
      case 'setDanmakuGlobalOffset':
        return _void(
          session.handle.configureDanmaku(<String, Object?>{
            'delay': _micros(args['offsetMicros']).inMicroseconds / 1e6,
          }),
        );
      case 'setUpscaler':
        await session.handle.setUpscaler(_upscalerName(args['mode']));
        return null;
      case 'loadUpscalerModel':
        return _void(
          session.handle.loadUpscalerModel(
            args['name'] as String? ?? 'custom',
            args['data'] as Uint8List,
          ),
        );
      case 'clearUpscalerModel':
        return _void(session.handle.clearUpscalerModel());
      case 'getUpscalerStatus':
        return _upscalerStatus(await session.handle.getUpscalerStatus());
      case 'screenshot':
        // The browser always composites subtitles and danmaku into a capture
        // and sizes it by width only.
        return session.handle.capture(args['width'] as int?);
      case 'invokeJson':
        return session.invokeJson(
          args['method'] as String,
          (args['arguments'] as Map?)?.cast<String, Object?>() ??
              const <String, Object?>{},
        );
    }
    throw UnsupportedError('Erika $method is not supported on Web.');
  }

  static const Map<String, String> _unsupportedHint = <String, String>{
    'getOutputStatus': 'The browser output is always SDR.',
    'getResourceStatus': 'There is no native presenter to inspect.',
    'getPresenterStats': 'There is no native presenter to inspect.',
    'getDiagnosticsSnapshot': 'There is no native runtime to inspect.',
    'getLogs': 'There is no native runtime to inspect.',
    'setDebugHudEnabled': 'There is no native debug HUD.',
    'registerSubtitleMemoryFont':
        'Fonts attached to the media are loaded automatically.',
    'removeDanmakuTrack':
        'The browser runtime merges comments; use clearDanmaku.',
    'setDanmakuTrackEnabled':
        'The browser runtime merges comments; use setDanmakuEnabled.',
    'setDanmakuTrackOffset': 'Use setDanmakuGlobalOffset.',
    'setSubtitleStyle':
        'Subtitles keep the style of their ASS script; use setSubtitleScale.',
    'graphicsAdapters': 'The browser chooses the GPU.',
    'setMediaMetadata': 'The browser runtime has no system media session.',
    'setSystemMediaNavigation':
        'The browser runtime has no system media session.',
    'createTexture': 'Use ErikaVideoView, which hosts the player canvas.',
    'resizeTexture': 'Use ErikaVideoView, which hosts the player canvas.',
    'releaseTexture': 'Use ErikaVideoView, which hosts the player canvas.',
    'attachOverlay': 'Use ErikaVideoView, which hosts the player canvas.',
    'setOverlayFrame': 'Use ErikaVideoView, which hosts the player canvas.',
  };

  Future<int> _create(Map<String, Object?> args) async {
    final outputMode = args['outputMode'];
    // ErikaOutputMode.appleEdr (1) and .extendedLinear (2) are HDR; sdr (0)
    // and auto (3) resolve to SDR. Native values are inlined because
    // erika_player.dart imports the transport this file serves.
    if (outputMode == 1 || outputMode == 2) {
      throw UnsupportedError('HDR output is not available on Web (SDR only).');
    }
    if (args['edrHeadroom'] != null) {
      throw UnsupportedError('edrHeadroom is not available on Web (SDR only).');
    }
    if (args['videoAlphaMode'] != null && args['videoAlphaMode'] != 0) {
      throw UnsupportedError('Packed alpha video is not available on Web.');
    }
    final mode = args['upscaler'];
    final upscaler = mode == null ? null : _upscalerName(mode);
    final handle = await _runtime.createPlayer();
    final id = _nextPlayerId++;
    final session = _Session(id, handle, _events.add);
    _sessions[id] = session;
    if (upscaler != null && upscaler != 'off') {
      try {
        await handle.setUpscaler(upscaler);
      } catch (_) {
        _sessions.remove(id);
        await session.dispose();
        rethrow;
      }
    }
    return id;
  }

  Future<void> _disposeSession(Map<String, Object?> args) async {
    final id = args['playerId'];
    final session = id is int ? _sessions.remove(id) : null;
    await session?.dispose();
  }

  static void _requireNoTrackOffset(Map<String, Object?> args) {
    final offset = args['offsetMicros'];
    if (offset is num && offset != 0) {
      throw UnsupportedError(
        'Per-track danmaku offsets are not available on Web; '
        'use setDanmakuGlobalOffset.',
      );
    }
  }

  static Duration _micros(Object? value) =>
      Duration(microseconds: (value as num).toInt());

  static double _double(Object? value) => (value as num).toDouble();

  /// Maps `setDanmakuConfig` onto `Player.configureDanmaku`. Native tuning
  /// knobs without a browser counterpart (outline, shadow, custom font, track
  /// spacing, stacking, quantity limits) are ignored.
  static Map<String, Object?> _danmakuOptions(Map<String, Object?> args) {
    Object? pick(String key) => args[key];
    final options = <String, Object?>{};
    void put(String from, String to) {
      final value = pick(from);
      if (value != null) options[to] = value;
    }

    put('enabled', 'enabled');
    put('fontSize', 'fontSize');
    put('opacity', 'opacity');
    put('displayArea', 'area');
    put('scrollDurationSeconds', 'duration');
    put('scrollSpeedFactor', 'speed');
    put('mergeDuplicates', 'mergeDuplicates');
    put('blockTop', 'blockTop');
    put('blockBottom', 'blockBottom');
    put('blockScroll', 'blockScroll');
    final words = pick('blockWordsJson');
    if (words is String) {
      options['blockWords'] = _decodeStringList(words);
    }
    return options;
  }

  static List<String> _decodeStringList(String json) {
    final trimmed = json.trim();
    if (trimmed == '[]' || trimmed.isEmpty) return const <String>[];
    return (jsonDecode(trimmed) as List).cast<String>();
  }

  static const Map<int, String> _upscalerNames = <int, String>{
    0: 'off',
    1: 'artcnn_c4f16',
    2: 'artcnn_c4f32',
    3: 'artcnn_c4f16_ds',
    4: 'artcnn_c4f16_dn',
    5: 'artcnn_c4f32_ds',
    6: 'artcnn_c4f32_dn',
    16: 'anime4k_s',
    17: 'anime4k_m',
    18: 'anime4k_l',
    19: 'anime4k_vl',
    20: 'anime4k_ul',
    21: 'anime4k_denoise_s',
    22: 'anime4k_denoise_m',
    23: 'anime4k_denoise_l',
    24: 'anime4k_denoise_vl',
    25: 'anime4k_denoise_ul',
    32: 'fsr1',
    64: 'custom',
  };

  static String _upscalerName(Object? nativeValue) {
    final name = _upscalerNames[(nativeValue as num).toInt()];
    if (name == null) {
      throw UnsupportedError(
        'Upscaler mode $nativeValue is not available on Web. Web offers '
        'off, FSR 1, ArtCNN C4, Anime4K and custom models (WebGPU only).',
      );
    }
    return name;
  }

  static Map<String, Object?> _upscalerStatus(Map<String, Object?> web) {
    int modeValue(Object? name) => _upscalerNames.entries
        .firstWhere(
          (entry) => entry.value == name,
          orElse: () => const MapEntry<int, String>(0, 'off'),
        )
        .key;
    // ErikaUpscalerBackendStatus: off 0, inactive 1, building 2, scalar 3.
    final backend = switch (web['activeBackend']) {
      'building' => 2,
      'compute' => 3,
      'inactive' || 'unsupported' => 1,
      _ => 0,
    };
    return <String, Object?>{
      'requestedMode': modeValue(web['requestedMode']),
      'activeBackend': backend,
      'fallbackCount': web['fallbackCount'] ?? 0,
      'upscaledFrames': web['upscaledFrames'] ?? 0,
      'lastEncodeMicros': 0,
      'lastGpuMicros': 0,
    };
  }
}

/// First id handed to external subtitle tracks, clear of the container's.
const int _externalTrackBase = 1 << 20;

class _Session {
  _Session(this.id, this.handle, this._emitEvent) {
    _subscription = handle.signals.listen(_onSignal);
  }

  final int id;
  final ErikaWebPlayerHandle handle;
  final void Function(Map<String, Object?>) _emitEvent;
  late final StreamSubscription<ErikaWebSignal> _subscription;

  int _state = _stateIdle;
  double _duration = 0;
  Duration _position = Duration.zero;
  Duration _lastEmittedPosition = Duration.zero;
  ErikaWebMediaInfo? _info;
  int? _audioTrack;
  int? _subtitleTrack;
  int? _videoTrack;

  /// Script text of external subtitle tracks; the browser runtime keeps only
  /// the active script, so switching tracks re-adds it.
  final Map<int, ({String name, String text})> _externalSubtitles =
      <int, ({String name, String text})>{};
  int _nextExternalTrack = _externalTrackBase;
  final List<Map<String, Object?>> _danmakuTracks = <Map<String, Object?>>[];
  int _nextDanmakuTrack = 1;
  int _openGeneration = 0;
  bool _ended = false;

  /// Detaches the session at once and releases the player in the background.
  ///
  /// The runtime's `destroy()` queues behind a media request that the worker
  /// has not answered, so awaiting it could hang the caller; it frees the
  /// worker, decoders and audio as soon as the worker responds.
  Future<void> dispose() async {
    _openGeneration++;
    await _subscription.cancel();
    unawaited(
      handle.destroy().catchError((Object error) {
        debugPrint('Erika Web player destroy failed: $error');
      }),
    );
  }

  // ---- state and events ----

  void _setState(ErikaPlaybackState state, ErikaEventKind kind) {
    if (_state == state.index && kind == ErikaEventKind.stateChanged) return;
    _state = state.index;
    _emit(kind);
  }

  void _onSignal(ErikaWebSignal signal) {
    switch (signal.type) {
      case 'timeupdate':
        final time = signal.time ?? 0;
        _position = Duration(microseconds: (time * 1e6).round());
        if ((_position - _lastEmittedPosition).abs() >=
            const Duration(milliseconds: 100)) {
          _emit(ErikaEventKind.positionChanged);
        }
      case 'play':
        if (_info != null) {
          _setState(ErikaPlaybackState.playing, ErikaEventKind.stateChanged);
        }
      case 'pause':
        if (_state == ErikaPlaybackState.playing.index) {
          _setState(ErikaPlaybackState.paused, ErikaEventKind.stateChanged);
        }
      case 'ended':
        // Native contract: the final position, then `stopped`, then `ended`.
        _ended = true;
        _position = Duration(microseconds: (_duration * 1e6).round());
        _emit(ErikaEventKind.positionChanged);
        _state = ErikaPlaybackState.stopped.index;
        _emit(ErikaEventKind.stateChanged);
        _emit(ErikaEventKind.ended);
      case 'error':
        _state = ErikaPlaybackState.error.index;
        _emit(
          ErikaEventKind.error,
          error: signal.message ?? 'Erika Web player error',
        );
    }
  }

  void _emit(ErikaEventKind kind, {String? error}) {
    _lastEmittedPosition = _position;
    final info = _info;
    ErikaWebTrack? video;
    for (final track in info?.tracks ?? const <ErikaWebTrack>[]) {
      if (track.id == _videoTrack) video = track;
    }
    _emitEvent(<String, Object?>{
      'playerId': id,
      'kind': kind.index,
      'state': _state,
      'durationMicros': (_duration * 1e6).round(),
      'positionMicros': _position.inMicroseconds,
      'buffering': false,
      'video': <String, Object?>{
        'width': video?.width ?? 0,
        'height': video?.height ?? 0,
        'primaries': 0,
        'transfer': 0,
      },
      'tracks': <String, Object?>{
        'video': _count('video'),
        'audio': _count('audio'),
        'subtitle': _count('subtitle') + _externalSubtitles.length,
      },
      'trackList': trackMaps(),
      'trackSelection': _selectionMap(),
      'status': error == null ? 0 : 3,
      if (error != null) 'error': error,
      if (error != null) 'message': error,
    });
  }

  int _count(String type) =>
      _info?.tracks.where((track) => track.type == type).length ?? 0;

  Map<String, Object?> _selectionMap() => <String, Object?>{
    'video': _videoTrack ?? -1,
    'audio': _audioTrack ?? -1,
    'subtitle': _subtitleTrack ?? -1,
  };

  List<Map<String, Object?>> trackMaps() {
    final maps = <Map<String, Object?>>[];
    for (final track in _info?.tracks ?? const <ErikaWebTrack>[]) {
      final kind = switch (track.type) {
        'video' => ErikaTrackKind.video,
        'audio' => ErikaTrackKind.audio,
        'subtitle' => ErikaTrackKind.subtitle,
        _ => null,
      };
      if (kind == null) continue;
      final selected = switch (kind) {
        ErikaTrackKind.video => track.id == _videoTrack,
        ErikaTrackKind.audio => track.id == _audioTrack,
        ErikaTrackKind.subtitle => track.id == _subtitleTrack,
      };
      maps.add(<String, Object?>{
        'id': track.id,
        'kind': kind.index,
        'source': ErikaTrackSource.embedded.index,
        'selected': selected,
        'canRemove': false,
        'title': track.name.isEmpty ? null : track.name,
        'language': track.language.isEmpty ? null : track.language,
        'codec': track.codec.isEmpty ? null : track.codec,
        'width': track.width,
        'height': track.height,
        'sampleRate': track.sampleRate,
        'channels': track.channels,
        'profile': track.profile == 0 ? null : '${track.profile}',
        'level': track.level,
      });
    }
    _externalSubtitles.forEach((trackId, subtitle) {
      maps.add(<String, Object?>{
        'id': trackId,
        'kind': ErikaTrackKind.subtitle.index,
        'source': ErikaTrackSource.external.index,
        'selected': trackId == _subtitleTrack,
        'canRemove': true,
        'title': subtitle.name,
      });
    });
    return maps;
  }

  // ---- commands ----

  Future<Object?> open(Map<String, Object?> args) async {
    final headers = args['httpHeaders'];
    if (headers is Map && headers.isNotEmpty) {
      throw UnsupportedError(
        'Custom HTTP headers are not available on Web: the browser runtime '
        'cannot attach them to its requests. Use a URL that authenticates '
        'itself (for example a signed URL) or a blob: URL.',
      );
    }
    if (args['httpProxy'] != null) {
      throw UnsupportedError(
        'httpProxy is not available on Web: requests go through the browser.',
      );
    }
    for (final key in <String>['httpReadAheadBytes', 'httpBackBufferBytes']) {
      final value = args[key];
      if (value is num && value > 0) {
        throw UnsupportedError(
          '$key is not available on Web: the browser runtime manages its own '
          'HTTP range cache.',
        );
      }
    }
    final uri = args['uri'] as String;
    final generation = ++_openGeneration;
    _ended = false;
    _info = null;
    _externalSubtitles.clear();
    _danmakuTracks.clear();
    _duration = 0;
    _position = Duration.zero;
    _setState(ErikaPlaybackState.opening, ErikaEventKind.stateChanged);
    final ErikaWebMediaInfo info;
    try {
      info = await handle.open(uri);
    } catch (error) {
      if (generation == _openGeneration) {
        _state = ErikaPlaybackState.error.index;
        _emit(ErikaEventKind.error, error: '$error');
      }
      rethrow;
    }
    if (generation != _openGeneration) {
      throw StateError('The open request was superseded.');
    }
    _info = info;
    _duration = info.duration;
    _videoTrack = info.videoTrack;
    _audioTrack = info.audioTrack;
    _subtitleTrack = info.subtitleTrack;
    _state = ErikaPlaybackState.ready.index;
    _emit(ErikaEventKind.stateChanged);
    _emit(ErikaEventKind.durationChanged);
    _emit(ErikaEventKind.tracksChanged);
    _emit(ErikaEventKind.videoParamsChanged);
    return null;
  }

  Future<void> closeMedia() async {
    _openGeneration++;
    await handle.close();
    _info = null;
    _externalSubtitles.clear();
    _danmakuTracks.clear();
    _duration = 0;
    _position = Duration.zero;
    _videoTrack = _audioTrack = _subtitleTrack = null;
    _state = ErikaPlaybackState.closed.index;
    _emit(ErikaEventKind.stateChanged);
  }

  Future<void> play() async {
    if (_ended) {
      _ended = false;
      await handle.seek(0);
      _position = Duration.zero;
    }
    await handle.play();
  }

  Future<void> pause() => handle.pause();

  Future<void> stop() async {
    _ended = false;
    await handle.pause();
    if (_info != null) await handle.seek(0);
    _position = Duration.zero;
    _state = ErikaPlaybackState.stopped.index;
    _emit(ErikaEventKind.stateChanged);
  }

  Future<void> seek(Duration position) async {
    _ended = false;
    await handle.seek(position.inMicroseconds / 1e6);
    // The runtime clamps a seek past the end; report where it landed.
    _position = Duration(microseconds: (handle.currentTime * 1e6).round());
    _emit(ErikaEventKind.positionChanged);
  }

  Future<void> selectAudio(int? trackId) async {
    await handle.selectAudio(trackId);
    _audioTrack = trackId;
    _emit(ErikaEventKind.trackSelectionChanged);
  }

  Future<void> _activateSubtitle(int? trackId) async {
    final external = trackId == null ? null : _externalSubtitles[trackId];
    if (external != null) {
      await handle.selectSubtitle(null);
      await handle.addSubtitle(external.text);
    } else {
      await handle.selectSubtitle(trackId);
    }
  }

  Future<void> selectSubtitle(int? trackId) async {
    final previous = _subtitleTrack;
    try {
      await _activateSubtitle(trackId);
    } catch (_) {
      // Put the previous subtitle back, best effort, and report the failure.
      try {
        await _activateSubtitle(previous);
      } catch (_) {}
      rethrow;
    }
    _subtitleTrack = trackId;
    _emit(ErikaEventKind.trackSelectionChanged);
  }

  Future<int> addExternalSubtitle(String uri) async {
    if (_info == null) {
      throw StateError('Open media before adding an external subtitle.');
    }
    final generation = _openGeneration;
    final text = await handle.fetchText(uri);
    _requireGeneration(generation);
    final trackId = _nextExternalTrack++;
    final name = Uri.tryParse(uri)?.pathSegments.lastOrNull ?? uri;
    _externalSubtitles[trackId] = (name: name, text: text);
    try {
      // Applies the script; announces the track only once it worked.
      await selectSubtitle(trackId);
    } catch (_) {
      _externalSubtitles.remove(trackId);
      rethrow;
    }
    _emit(ErikaEventKind.tracksChanged);
    return trackId;
  }

  Future<void> removeSubtitleTrack(int trackId) async {
    if (_externalSubtitles.remove(trackId) == null) {
      throw UnsupportedError(
        'Only external subtitle tracks can be removed on Web.',
      );
    }
    if (_subtitleTrack == trackId) {
      await handle.selectSubtitle(null);
      _subtitleTrack = null;
    }
    _emit(ErikaEventKind.tracksChanged);
  }

  void _requireGeneration(int generation) {
    if (generation != _openGeneration) {
      throw StateError('The media changed while the download was in flight.');
    }
  }

  Future<int> loadDanmakuFile(
    String uri, {
    bool replace = false,
    String? name,
  }) async {
    final generation = _openGeneration;
    final text = await handle.fetchText(uri);
    _requireGeneration(generation);
    return loadDanmaku(text, replace: replace, name: name, source: uri);
  }

  Future<int> loadDanmaku(
    String text, {
    bool replace = false,
    String? name,
    String? source,
  }) async {
    if (replace) {
      await clearDanmaku();
    }
    final count = await handle.addDanmaku(text);
    final trackId = _nextDanmakuTrack++;
    _danmakuTracks.add(<String, Object?>{
      'id': trackId,
      'enabled': true,
      'offsetMicros': 0,
      'itemCount': count,
      if (name != null) 'name': name,
      if (source != null) 'source': source,
    });
    return trackId;
  }

  List<Map<String, Object?>> danmakuTrackMaps() =>
      List<Map<String, Object?>>.of(_danmakuTracks);

  Future<void> clearDanmaku() async {
    await handle.clearDanmaku();
    _danmakuTracks.clear();
  }

  /// The subset of liberika's JSON method table the browser runtime backs.
  /// Everything else answers `unknown_method`, which `ErikaPlayer` turns into
  /// its documented "unsupported" results (`false`, `null`, empty list).
  Future<Map<String, Object?>> invokeJson(
    String method,
    Map<String, Object?> arguments,
  ) async {
    try {
      return await _invokeJson(method, arguments);
    } catch (error) {
      // Command failures are reported in the envelope, as natively.
      return <String, Object?>{
        'ok': false,
        'status': 3,
        'error': error is TypeError
            ? 'Invalid arguments for $method.'
            : '$error',
      };
    }
  }

  Future<Map<String, Object?>> _invokeJson(
    String method,
    Map<String, Object?> arguments,
  ) async {
    Map<String, Object?> ok([Object? value]) => <String, Object?>{
      'ok': true,
      'status': 0,
      'value': value,
    };
    switch (method) {
      case 'setMuted':
        handle.setMuted(arguments['muted'] as bool);
        return ok();
      case 'volume':
        final volume = handle.volume;
        return ok(<String, Object?>{
          'volume': volume.volume,
          'muted': volume.muted,
        });
      case 'setSubtitleLayout':
        final layout = arguments['layout'];
        if (layout is! int || (layout != 0 && layout != 1)) {
          throw ArgumentError.value(layout, 'layout', 'expected 0 or 1');
        }
        await handle.setSubtitleLayout(layout == 0 ? 'picture' : 'output');
        return ok();
      case 'setSubtitleDelay':
        await handle.setSubtitleDelay(
          (arguments['delayMicros'] as num).toDouble() / 1e6,
        );
        return ok();
      case 'subtitleDelay':
        return ok(<String, Object?>{
          'delayMicros': (handle.subtitleDelay * 1e6).round(),
        });
      case 'trackSelection':
        return ok(_selectionMap());
      case 'chapters':
        final chapters = _info?.chapters ?? const <ErikaWebChapter>[];
        return ok(<String, Object?>{
          'chapters': <Map<String, Object?>>[
            for (final (index, chapter) in chapters.indexed)
              <String, Object?>{
                'index': index,
                'title': chapter.title,
                'startMs': (chapter.start * 1000).round(),
                if (chapter.end != null) 'endMs': (chapter.end! * 1000).round(),
              },
          ],
        });
      case 'container':
        return ok(<String, Object?>{
          'format': _info?.containerFormat,
          'bitRate': _info?.containerBitRate,
          'mediaOpen': _info != null,
        });
      case 'sendDanmaku':
        final mode = arguments['mode'] ?? 'scroll';
        if (mode != 'scroll' || arguments['positionMicros'] != null) {
          return <String, Object?>{
            'ok': false,
            'status': 3,
            'error':
                'Web sends scrolling comments at the current position only.',
          };
        }
        await handle.sendDanmaku(
          arguments['text'] as String,
          (arguments['color'] as int?) ?? 0xFFFFFF,
        );
        return ok(<String, Object?>{'trackId': 0});
      case 'setOpenStartPosition':
        // The browser runtime opens at 0; the caller seeks after open.
        return <String, Object?>{
          'ok': false,
          'status': 3,
          'error': 'Open start positions are not available on Web.',
        };
      case 'listMethods':
        return ok(<String, Object?>{
          'methods': <String>[
            'setMuted',
            'volume',
            'setSubtitleLayout',
            'setSubtitleDelay',
            'subtitleDelay',
            'trackSelection',
            'chapters',
            'container',
            'sendDanmaku',
          ],
        });
    }
    return <String, Object?>{
      'ok': false,
      'status': 3,
      'code': 'unknown_method',
      'error': 'unknown method: $method',
    };
  }
}
