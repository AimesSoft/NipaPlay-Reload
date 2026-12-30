import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

import 'erika_web_backend.dart';
import 'erika_web_options.dart';

extension type _PlayerClass._(JSObject _) implements JSObject {
  external JSPromise<_JsPlayer> create(JSObject options);
}

extension type _JsPlayer._(JSObject _) implements web.EventTarget {
  external double get currentTime;
  external double getSubtitleDelay();
  external JSObject getVolume();
  external JSPromise<JSObject> open(JSAny source);
  external JSPromise<JSAny?> close();
  external JSPromise<JSAny?> play();
  external JSPromise<JSAny?> pause();
  external JSPromise<JSAny?> seek(double seconds);
  external JSPromise<JSAny?> setRate(double rate);
  external void setVolume(double volume);
  external void setMuted(bool muted);
  external JSPromise<JSAny?> selectAudio(int? id);
  external JSPromise<JSAny?> selectSubtitle(int? id);
  external JSPromise<JSAny?> addSubtitle(String text);
  external JSPromise<JSAny?> setSubtitleDelay(double seconds);
  external JSPromise<JSAny?> setSubtitleLayout(String layout);
  external JSPromise<JSAny?> configureSubtitles(JSObject options);
  external JSPromise<JSNumber> addDanmaku(String text);
  external JSPromise<JSAny?> clearDanmaku();
  external JSPromise<JSAny?> sendDanmaku(String text, int color);
  external JSPromise<JSAny?> configureDanmaku(JSObject options);
  external JSPromise<JSObject> setUpscaler(String mode);
  external JSPromise<JSObject> getUpscalerStatus();
  external JSPromise<JSAny?> loadUpscalerModel(String name, JSUint8Array data);
  external JSPromise<JSAny?> clearUpscalerModel();
  external JSPromise<web.Blob> capture(int? width);
  external JSPromise<JSAny?> destroy();
}

/// Relative URLs resolve against the document's `<base href>`, not the page.
Uri get _documentBase => Uri.parse(web.document.baseURI);

/// Turns a JS rejection into a [StateError] with the browser's message.
Never _rethrow(Object error) {
  var message = '$error';
  if (message.startsWith('Error: ')) message = message.substring(7);
  throw StateError(message);
}

Future<T> _guard<T>(Future<T> future) =>
    future.catchError((Object e, StackTrace s) => _rethrow(e));

JSObject _object(Map<String, Object?> values) {
  final object = JSObject();
  values.forEach((key, value) {
    if (value != null) object.setProperty(key.toJS, value.jsify());
  });
  return object;
}

Map<String, Object?> _map(JSObject object) =>
    (object.dartify() as Map).cast<String, Object?>();

ErikaWebMediaInfo _mediaInfo(JSObject object) {
  final map = _map(object);
  int? track(Object? value) => value is num ? value.toInt() : null;
  double number(Object? value) => value is num ? value.toDouble() : 0;
  final container = map['container'];
  return ErikaWebMediaInfo(
    duration: number(map['duration']),
    tracks: <ErikaWebTrack>[
      for (final raw in (map['tracks'] as List? ?? const <Object?>[]))
        if (raw is Map)
          ErikaWebTrack(
            id: track(raw['id']) ?? 0,
            type: '${raw['type']}',
            codec: '${raw['codec'] ?? ''}',
            name: '${raw['name'] ?? ''}',
            language: '${raw['language'] ?? ''}',
            width: track(raw['width']) ?? 0,
            height: track(raw['height']) ?? 0,
            sampleRate: track(raw['sampleRate']) ?? 0,
            channels: track(raw['channels']) ?? 0,
            profile: track(raw['profile']) ?? 0,
            level: track(raw['level']) ?? 0,
          ),
    ],
    chapters: <ErikaWebChapter>[
      for (final raw in (map['chapters'] as List? ?? const <Object?>[]))
        if (raw is Map)
          ErikaWebChapter(
            title: '${raw['title'] ?? ''}',
            start: number(raw['start']),
            end: raw['end'] is num ? number(raw['end']) : null,
          ),
    ],
    containerFormat: container is Map ? container['format'] as String? : null,
    containerBitRate: container is Map ? track(container['bitRate']) : null,
    videoTrack: track(map['videoTrack']),
    audioTrack: track(map['audioTrack']),
    subtitleTrack: track(map['subtitleTrack']),
    decoder: '${map['decoder'] ?? ''}',
  );
}

/// Loads `@aimessoft/liberika-web` on demand and creates its players.
final class ErikaJsRuntime implements ErikaWebRuntime {
  Future<_PlayerClass>? _module;

  Future<_PlayerClass> _load() {
    return _module ??= () async {
      final configured = ErikaWebOptions.runtimeUrl;
      final url = _documentBase
          .resolve(configured ?? ErikaWebOptions.defaultRuntimeUrl)
          .toString();
      try {
        final module = await importModule(url.toJS).toDart;
        return _PlayerClass._(module.getProperty('Player'.toJS) as JSObject);
      } catch (error) {
        _module = null;
        throw StateError(
          'Could not load the Erika Web runtime from $url ($error). Check '
          'the URL, CORS, and that the page allows script-src for it; see '
          'ErikaWebOptions to self-host the runtime.',
        );
      }
    }();
  }

  @override
  Future<ErikaWebPlayerHandle> createPlayer() async {
    if (!web.window.isSecureContext) {
      throw UnsupportedError(
        'Erika on Web needs a secure context: serve the app over HTTPS or '
        'from localhost.',
      );
    }
    for (final feature in <String>[
      'VideoDecoder',
      'AudioDecoder',
      'OffscreenCanvas',
    ]) {
      if (!web.window.has(feature)) {
        throw UnsupportedError(
          'This browser lacks $feature (WebCodecs/OffscreenCanvas), which '
          'Erika on Web requires.',
        );
      }
    }
    final player = await _load();
    final canvas =
        web.document.createElement('canvas') as web.HTMLCanvasElement;
    canvas.style
      ..width = '100%'
      ..height = '100%'
      ..display = 'block'
      ..pointerEvents = 'none';
    final created = await _guard(
      player
          .create(
            _object(<String, Object?>{
              'canvas': canvas,
              if (ErikaWebOptions.workerUrl != null)
                'workerURL': _documentBase
                    .resolve(ErikaWebOptions.workerUrl!)
                    .toString(),
            }),
          )
          .toDart,
    );
    return _JsPlayerHandle(created, canvas);
  }
}

final class _JsPlayerHandle implements ErikaWebPlayerHandle {
  _JsPlayerHandle(this._player, this.canvas) {
    _signals = StreamController<ErikaWebSignal>.broadcast();
    for (final type in <String>[
      'loaded',
      'timeupdate',
      'play',
      'pause',
      'ended',
      'playblocked',
      'error',
    ]) {
      _player.addEventListener(
        type,
        ((web.Event event) => _signals.add(_signal(type, event))).toJS,
      );
    }
  }

  final _JsPlayer _player;
  late final StreamController<ErikaWebSignal> _signals;

  /// Bumped by every open, close and destroy so an open that is still
  /// converting a blob: URL does not reach the runtime afterwards.
  int _openToken = 0;

  @override
  final web.HTMLCanvasElement canvas;

  ErikaWebSignal _signal(String type, web.Event event) {
    final detail = event.isA<web.CustomEvent>()
        ? (event as web.CustomEvent).detail
        : null;
    switch (type) {
      case 'timeupdate':
        return ErikaWebSignal(type, time: (detail as JSNumber?)?.toDartDouble);
      case 'loaded':
        return ErikaWebSignal(
          type,
          info: detail == null ? null : _mediaInfo(detail as JSObject),
        );
      case 'error':
        final message = detail.isA<JSObject>()
            ? (detail as JSObject).getProperty('message'.toJS)
            : detail;
        return ErikaWebSignal(type, message: message?.dartify()?.toString());
      default:
        return ErikaWebSignal(type);
    }
  }

  @override
  Stream<ErikaWebSignal> get signals => _signals.stream;

  @override
  double get currentTime => _player.currentTime;

  @override
  ({double volume, bool muted}) get volume {
    final map = _map(_player.getVolume());
    return (
      volume: (map['volume'] as num).toDouble(),
      muted: map['muted'] == true,
    );
  }

  @override
  double get subtitleDelay => _player.getSubtitleDelay();

  @override
  Future<ErikaWebMediaInfo> open(String uri) async {
    final token = ++_openToken;
    final absolute = Uri.parse(uri).hasScheme
        ? uri
        : _documentBase.resolve(uri).toString();
    final JSAny source;
    if (absolute.startsWith('blob:')) {
      // A blob: URL names a File/Blob the page holds; hand the runtime the
      // Blob itself so it reads it in chunks instead of over HTTP.
      final response = await _guard(web.window.fetch(absolute.toJS).toDart);
      source = await _guard(response.blob().toDart);
      if (token != _openToken) {
        throw StateError('The open request was superseded.');
      }
    } else {
      source = absolute.toJS;
    }
    return _mediaInfo(await _guard(_player.open(source).toDart));
  }

  @override
  Future<void> close() {
    _openToken++;
    return _guard(_player.close().toDart);
  }

  @override
  Future<void> play() => _guard(_player.play().toDart);

  @override
  Future<void> pause() => _guard(_player.pause().toDart);

  @override
  Future<void> seek(double seconds) => _guard(_player.seek(seconds).toDart);

  @override
  Future<void> setRate(double rate) => _guard(_player.setRate(rate).toDart);

  @override
  void setVolume(double volume) => _player.setVolume(volume);

  @override
  void setMuted(bool muted) => _player.setMuted(muted);

  @override
  Future<void> selectAudio(int? id) => _guard(_player.selectAudio(id).toDart);

  @override
  Future<void> selectSubtitle(int? id) =>
      _guard(_player.selectSubtitle(id).toDart);

  @override
  Future<String> fetchText(String uri) async {
    final absolute = _documentBase.resolve(uri).toString();
    final response = await _guard(web.window.fetch(absolute.toJS).toDart);
    if (!response.ok) {
      throw StateError('HTTP ${response.status} while fetching $uri');
    }
    return (await _guard(response.text().toDart)).toDart;
  }

  @override
  Future<void> addSubtitle(String text) =>
      _guard(_player.addSubtitle(text).toDart);

  @override
  Future<void> setSubtitleDelay(double seconds) =>
      _guard(_player.setSubtitleDelay(seconds).toDart);

  @override
  Future<void> setSubtitleLayout(String layout) =>
      _guard(_player.setSubtitleLayout(layout).toDart);

  @override
  Future<void> configureSubtitles({double? scale}) => _guard(
    _player
        .configureSubtitles(_object(<String, Object?>{'scale': scale}))
        .toDart,
  );

  @override
  Future<int> addDanmaku(String text) async =>
      (await _guard(_player.addDanmaku(text).toDart)).toDartInt;

  @override
  Future<void> clearDanmaku() => _guard(_player.clearDanmaku().toDart);

  @override
  Future<void> sendDanmaku(String text, int color) =>
      _guard(_player.sendDanmaku(text, color).toDart);

  @override
  Future<void> configureDanmaku(Map<String, Object?> options) =>
      _guard(_player.configureDanmaku(_object(options)).toDart);

  @override
  Future<Map<String, Object?>> setUpscaler(String mode) async =>
      _map(await _guard(_player.setUpscaler(mode).toDart));

  @override
  Future<Map<String, Object?>> getUpscalerStatus() async =>
      _map(await _guard(_player.getUpscalerStatus().toDart));

  @override
  Future<void> loadUpscalerModel(String name, Uint8List data) =>
      _guard(_player.loadUpscalerModel(name, data.toJS).toDart);

  @override
  Future<void> clearUpscalerModel() =>
      _guard(_player.clearUpscalerModel().toDart);

  @override
  Future<Uint8List> capture(int? width) async {
    final blob = await _guard(_player.capture(width).toDart);
    final buffer = await _guard(blob.arrayBuffer().toDart);
    return buffer.toDart.asUint8List();
  }

  @override
  Future<void> destroy() async {
    _openToken++;
    try {
      await _guard(_player.destroy().toDart);
    } finally {
      await _signals.close();
    }
  }
}
