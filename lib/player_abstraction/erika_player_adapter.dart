import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:erika_flutter/erika_flutter.dart';
import 'package:nipaplay/services/windows_tray_state.dart';
import 'package:nipaplay/utils/font_library.dart' show findFontPath;
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' show RenderProxyBox;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

import './abstract_player.dart';
import './frame_step.dart';
import './erika_gpu.dart';

export './erika_gpu.dart' show ErikaGpu;
import './erika_gif_export.dart';
import './player_data_models.dart';
import './player_enums.dart';

class _ErikaDanmakuConfigPatch {
  _ErikaDanmakuConfigPatch({
    this.enabled,
    this.fontSize,
    this.opacity,
    this.displayArea,
    this.scrollDurationSeconds,
    this.scrollSpeedFactor,
    this.trackGapRatio,
    this.outlineWidth,
    this.shadowStyle,
    this.customFontFamily,
    this.customFontFilePath,
    this.mergeDuplicates,
    this.allowStacking,
    this.maxQuantity,
    this.maxLinesPerMode,
    this.blockTop,
    this.blockBottom,
    this.blockScroll,
    List<String>? blockWords,
  }) : blockWords =
            blockWords == null ? null : List<String>.unmodifiable(blockWords);

  final bool? enabled;
  final double? fontSize;
  final double? opacity;
  final double? displayArea;
  final double? scrollDurationSeconds;
  final double? scrollSpeedFactor;
  final double? trackGapRatio;
  final double? outlineWidth;
  final int? shadowStyle;
  final String? customFontFamily;
  final String? customFontFilePath;
  final bool? mergeDuplicates;
  final bool? allowStacking;
  final int? maxQuantity;
  final int? maxLinesPerMode;
  final bool? blockTop;
  final bool? blockBottom;
  final bool? blockScroll;
  final List<String>? blockWords;

  bool get isEmpty =>
      enabled == null &&
      fontSize == null &&
      opacity == null &&
      displayArea == null &&
      scrollDurationSeconds == null &&
      scrollSpeedFactor == null &&
      trackGapRatio == null &&
      outlineWidth == null &&
      shadowStyle == null &&
      customFontFamily == null &&
      customFontFilePath == null &&
      mergeDuplicates == null &&
      allowStacking == null &&
      maxQuantity == null &&
      maxLinesPerMode == null &&
      blockTop == null &&
      blockBottom == null &&
      blockScroll == null &&
      blockWords == null;

  _ErikaDanmakuConfigPatch merge(_ErikaDanmakuConfigPatch other) {
    return _ErikaDanmakuConfigPatch(
      enabled: other.enabled ?? enabled,
      fontSize: other.fontSize ?? fontSize,
      opacity: other.opacity ?? opacity,
      displayArea: other.displayArea ?? displayArea,
      scrollDurationSeconds:
          other.scrollDurationSeconds ?? scrollDurationSeconds,
      scrollSpeedFactor: other.scrollSpeedFactor ?? scrollSpeedFactor,
      trackGapRatio: other.trackGapRatio ?? trackGapRatio,
      outlineWidth: other.outlineWidth ?? outlineWidth,
      shadowStyle: other.shadowStyle ?? shadowStyle,
      customFontFamily: other.customFontFamily ?? customFontFamily,
      customFontFilePath: other.customFontFilePath ?? customFontFilePath,
      mergeDuplicates: other.mergeDuplicates ?? mergeDuplicates,
      allowStacking: other.allowStacking ?? allowStacking,
      maxQuantity: other.maxQuantity ?? maxQuantity,
      maxLinesPerMode: other.maxLinesPerMode ?? maxLinesPerMode,
      blockTop: other.blockTop ?? blockTop,
      blockBottom: other.blockBottom ?? blockBottom,
      blockScroll: other.blockScroll ?? blockScroll,
      blockWords: other.blockWords ?? blockWords,
    );
  }

  _ErikaDanmakuConfigPatch differenceFrom(_ErikaDanmakuConfigPatch? previous) {
    return _ErikaDanmakuConfigPatch(
      enabled: _changed(enabled, previous?.enabled) ? enabled : null,
      fontSize: _changed(fontSize, previous?.fontSize) ? fontSize : null,
      opacity: _changed(opacity, previous?.opacity) ? opacity : null,
      displayArea:
          _changed(displayArea, previous?.displayArea) ? displayArea : null,
      scrollDurationSeconds:
          _changed(scrollDurationSeconds, previous?.scrollDurationSeconds)
              ? scrollDurationSeconds
              : null,
      scrollSpeedFactor:
          _changed(scrollSpeedFactor, previous?.scrollSpeedFactor)
              ? scrollSpeedFactor
              : null,
      trackGapRatio: _changed(trackGapRatio, previous?.trackGapRatio)
          ? trackGapRatio
          : null,
      outlineWidth:
          _changed(outlineWidth, previous?.outlineWidth) ? outlineWidth : null,
      shadowStyle:
          _changed(shadowStyle, previous?.shadowStyle) ? shadowStyle : null,
      customFontFamily: _changed(customFontFamily, previous?.customFontFamily)
          ? customFontFamily
          : null,
      customFontFilePath:
          _changed(customFontFilePath, previous?.customFontFilePath)
              ? customFontFilePath
              : null,
      mergeDuplicates: _changed(mergeDuplicates, previous?.mergeDuplicates)
          ? mergeDuplicates
          : null,
      allowStacking: _changed(allowStacking, previous?.allowStacking)
          ? allowStacking
          : null,
      maxQuantity:
          _changed(maxQuantity, previous?.maxQuantity) ? maxQuantity : null,
      maxLinesPerMode: _changed(maxLinesPerMode, previous?.maxLinesPerMode)
          ? maxLinesPerMode
          : null,
      blockTop: _changed(blockTop, previous?.blockTop) ? blockTop : null,
      blockBottom:
          _changed(blockBottom, previous?.blockBottom) ? blockBottom : null,
      blockScroll:
          _changed(blockScroll, previous?.blockScroll) ? blockScroll : null,
      blockWords:
          _changedList(blockWords, previous?.blockWords) ? blockWords : null,
    );
  }

  static bool _changed<T>(T? value, T? previous) =>
      value != null && value != previous;

  static bool _changedList(List<String>? value, List<String>? previous) =>
      value != null && !listEquals(value, previous);
}

bool get _erikaWindowOverlayTraceEnabled =>
    !kIsWeb && Platform.environment['ERIKA_WINDOW_OVERLAY_TRACE'] == '1';

void _traceErikaWindowOverlay(String message) {
  if (_erikaWindowOverlayTraceEnabled) {
    debugPrint('[NipaPlayErikaWindowOverlay] $message');
  }
}

Rect _transformedGlobalRectOf(RenderBox box) {
  final topLeft = box.localToGlobal(Offset.zero);
  final topRight = box.localToGlobal(Offset(box.size.width, 0));
  final bottomLeft = box.localToGlobal(Offset(0, box.size.height));
  final bottomRight = box.localToGlobal(
    Offset(box.size.width, box.size.height),
  );

  final left = math.min(
    math.min(topLeft.dx, topRight.dx),
    math.min(bottomLeft.dx, bottomRight.dx),
  );
  final top = math.min(
    math.min(topLeft.dy, topRight.dy),
    math.min(bottomLeft.dy, bottomRight.dy),
  );
  final right = math.max(
    math.max(topLeft.dx, topRight.dx),
    math.max(bottomLeft.dx, bottomRight.dx),
  );
  final bottom = math.max(
    math.max(topLeft.dy, topRight.dy),
    math.max(bottomLeft.dy, bottomRight.dy),
  );

  return Rect.fromLTRB(left, top, right, bottom);
}

Rect _screenRectToScaledFlutterRect(BuildContext context, Rect rect) {
  final view = View.maybeOf(context);
  if (view == null) {
    return rect;
  }
  final mediaSize = MediaQuery.maybeSizeOf(context);
  if (mediaSize == null || mediaSize.isEmpty) {
    return rect;
  }
  final screenSize = view.physicalSize / view.devicePixelRatio;
  final scaleX = screenSize.width / mediaSize.width;
  final scaleY = screenSize.height / mediaSize.height;
  if (!scaleX.isFinite || !scaleY.isFinite || scaleX <= 0 || scaleY <= 0) {
    return rect;
  }
  return Rect.fromLTRB(
    rect.left / scaleX,
    rect.top / scaleY,
    rect.right / scaleX,
    rect.bottom / scaleY,
  );
}

class _NipaplayErikaWindowOverlayVideoView extends StatefulWidget {
  const _NipaplayErikaWindowOverlayVideoView({
    required this.player,
    required this.retired,
    this.debugLabel,
    this.onPlatformViewIdChanged,
    this.onFrameRectChanged,
    this.onRelease,
    this.pollLayout = true,
  });

  final ErikaPlayer player;
  final bool Function() retired;
  final String? debugLabel;
  final ValueChanged<int?>? onPlatformViewIdChanged;
  final ValueChanged<Rect?>? onFrameRectChanged;
  final ValueChanged<Future<void>>? onRelease;
  final bool pollLayout;

  @override
  State<_NipaplayErikaWindowOverlayVideoView> createState() =>
      _NipaplayErikaWindowOverlayVideoViewState();
}

class _NipaplayErikaWindowOverlayVideoViewState
    extends State<_NipaplayErikaWindowOverlayVideoView>
    with WidgetsBindingObserver {
  static final Expando<Object> _cutoutOwners =
      Expando<Object>('Erika overlay cutout owners');

  final Object _cutoutOwner = Object();
  Timer? _retryTimer;
  Timer? _frameTimer;
  int _bindAttempts = 0;
  bool _isBound = false;
  int? _bindingRevision;
  bool _attachScheduled = false;
  bool _frameScheduled = false;
  bool _forceFrame = false;
  late final int _surfaceGeneration;
  String? _lastFrameSignature;
  int? _flutterViewId;
  bool _secondaryWindow = false;
  int _targetRevision = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    windowsTrayHidden.addListener(_trayChanged);
    _surfaceGeneration = identityHashCode(this);
    widget.onPlatformViewIdChanged?.call(ErikaPlayer.windowOverlayViewId);
    if (widget.pollLayout) _startFrameTimer();
    _scheduleAttach();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_captureWindowTarget()) {
      _handleWindowTargetChanged();
    }
  }

  @override
  void didUpdateWidget(
      covariant _NipaplayErikaWindowOverlayVideoView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.pollLayout != widget.pollLayout ||
        oldWidget.player != widget.player) {
      _frameTimer?.cancel();
      if (widget.pollLayout) _startFrameTimer();
    }
    if (oldWidget.player != widget.player) {
      _targetRevision++;
      _retryTimer?.cancel();
      _bindAttempts = 0;
      _isBound = false;
      _lastFrameSignature = null;
      if (!oldWidget.retired()) {
        final release = _releaseOverlaySurface(oldWidget, hide: false);
        oldWidget.onRelease?.call(release);
      }
      widget.onPlatformViewIdChanged?.call(ErikaPlayer.windowOverlayViewId);
      _scheduleAttach();
    }
  }

  void _trayChanged() {
    if (!mounted || _secondaryWindow || widget.retired()) return;
    _lastFrameSignature = null;
    if (windowsTrayHidden.value) {
      if (widget.player.id != null) unawaited(_hideOverlayFrame(widget));
    } else {
      _scheduleFrameUpdate(force: true);
      WidgetsBinding.instance.ensureVisualUpdate();
    }
  }

  @override
  void didChangeMetrics() {
    _scheduleFrameUpdate(force: true);
  }

  @override
  void dispose() {
    windowsTrayHidden.removeListener(_trayChanged);
    WidgetsBinding.instance.removeObserver(this);
    _retryTimer?.cancel();
    _frameTimer?.cancel();
    widget.onPlatformViewIdChanged?.call(null);
    // Removing this surface can happen while Flutter has locked the widget
    // tree for a rebuild. Clearing the shared cutout synchronously would call
    // notifyListeners() from dispose(), so defer it until that frame finishes.
    final onFrameRectChanged = widget.onFrameRectChanged;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (onFrameRectChanged != null &&
          identical(_cutoutOwners[onFrameRectChanged], _cutoutOwner)) {
        _cutoutOwners[onFrameRectChanged] = null;
        onFrameRectChanged(null);
      }
    });
    if (!widget.retired()) {
      final release = _releaseOverlaySurface(widget);
      widget.onRelease?.call(release);
    }
    super.dispose();
  }

  Future<void> _releaseOverlaySurface(
      _NipaplayErikaWindowOverlayVideoView surface, {bool hide = true}) async {
    // Disposal may race a replacement in the same element. Always release
    // the player that owned this surface, even after the await.
    if (hide && surface.player.id != null) {
      await _hideOverlayFrame(surface);
    }
    try {
      await surface.player.detachWindowOverlay(
        generation: _surfaceGeneration,
      );
    } catch (error) {
      debugPrint(
        'NipaplayErikaWindowOverlayVideoView: detach overlay failed: $error',
      );
    }
  }

  void _startFrameTimer() {
    _frameTimer?.cancel();
    // The Windows plugin follows WM_MOVE/WM_SIZE natively. This timer is only a
    // fallback for Flutter-only layout changes; polling at display refresh rate
    // duplicates native window movement work and makes live dragging stutter.
    const interval = Duration(milliseconds: 250);
    _frameTimer = Timer.periodic(
      interval,
      (timer) {
        if (!mounted || widget.retired()) {
          timer.cancel();
          return;
        }
        _scheduleFrameUpdate();
      },
    );
  }

  void _scheduleAttach() {
    if (_attachScheduled) return;
    _attachScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _attachScheduled = false;
      if (!mounted || widget.retired()) {
        return;
      }
      unawaited(_attachOverlaySurface());
      _scheduleFrameUpdate(force: true);
    });
  }

  Future<void> _attachOverlaySurface() async {
    if (!mounted || widget.retired() || _isBound ||
        _bindingRevision == _targetRevision || kIsWeb) {
      return;
    }

    final targetChanged = _captureWindowTarget();
    if (targetChanged) {
      _handleWindowTargetChanged();
    }
    final player = widget.player;
    final targetRevision = _targetRevision;
    final flutterViewId = _flutterViewId;
    final secondaryWindow = _secondaryWindow;
    _bindingRevision = targetRevision;
    try {
      _traceErikaWindowOverlay(
        'attach generation=$_surfaceGeneration revision=$targetRevision '
        'flutterView=$flutterViewId secondary=$secondaryWindow',
      );
      await player.attachWindowOverlay(
        flutterViewId: flutterViewId,
        secondaryWindow: secondaryWindow,
      );
      if (!mounted || widget.retired() ||
          widget.player != player ||
          _targetRevision != targetRevision ||
          _flutterViewId != flutterViewId ||
          _secondaryWindow != secondaryWindow) {
        return;
      }
      _bindAttempts = 0;
      _isBound = true;
      // A hidden host may stop scheduling frames before attach completes.
      if (!secondaryWindow && windowsTrayHidden.value) {
        await _hideOverlayFrame(widget);
      }
      _traceErikaWindowOverlay(
        'attached generation=$_surfaceGeneration revision=$targetRevision '
        'flutterView=$flutterViewId secondary=$secondaryWindow',
      );
    } catch (error) {
      if (!mounted || widget.retired() || _targetRevision != targetRevision) {
        return;
      }
      debugPrint('NipaplayErikaWindowOverlayVideoView: bind failed: $error');
      _scheduleRetry();
    } finally {
      if (_bindingRevision == targetRevision) {
        _bindingRevision = null;
        if (mounted && _isBound) _scheduleFrameUpdate(force: true);
      }
    }
  }

  void _scheduleRetry() {
    if (_isBound || !mounted) {
      return;
    }
    final attempt = _bindAttempts;
    _bindAttempts += 1;
    final delay = switch (attempt) {
      0 => const Duration(milliseconds: 150),
      1 => const Duration(milliseconds: 300),
      2 => const Duration(milliseconds: 600),
      3 => const Duration(milliseconds: 1200),
      _ => const Duration(seconds: 2),
    };
    _retryTimer?.cancel();
    _retryTimer = Timer(delay, () => unawaited(_attachOverlaySurface()));
  }

  void _scheduleFrameUpdate({bool force = false}) {
    // Paint, layout, metrics and the idle timer can all request the same
    // update. In a paused window there may be no next frame for a long time.
    _forceFrame |= force;
    if (_frameScheduled) return;
    _frameScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _frameScheduled = false;
      final force = _forceFrame;
      _forceFrame = false;
      if (!mounted || widget.retired()) return;
      unawaited(_sendOverlayFrame(visible: true, force: force));
    });
  }

  Future<void> _sendOverlayFrame({
    required bool visible,
    bool force = false,
  }) async {
    if (kIsWeb) {
      return;
    }

    // Layout or attachment can finish after a close. Keep the native
    // popup hidden even when a pending frame asks to show it again.
    if (!_secondaryWindow && windowsTrayHidden.value) visible = false;
    final Rect nativeFrame;
    Rect? flutterCutout;
    if (visible) {
      if (!mounted) {
        return;
      }
      final renderObject = context.findRenderObject();
      if (renderObject is! RenderBox) {
        return;
      }
      final box = renderObject;
      if (!box.hasSize || box.size.isEmpty) {
        return;
      }
      if (_captureWindowTarget()) {
        _handleWindowTargetChanged();
      }
      nativeFrame = _transformedGlobalRectOf(box);
      flutterCutout = _screenRectToScaledFlutterRect(context, nativeFrame);
    } else {
      nativeFrame = Rect.zero;
    }

    final signature = <Object>[
      visible,
      nativeFrame.left.toStringAsFixed(2),
      nativeFrame.top.toStringAsFixed(2),
      nativeFrame.width.toStringAsFixed(2),
      nativeFrame.height.toStringAsFixed(2),
      _flutterViewId ?? -1,
      _secondaryWindow,
    ].join('|');
    if (!force && signature == _lastFrameSignature) {
      return;
    }
    _lastFrameSignature = signature;
    final flutterViewId = _flutterViewId;
    final secondaryWindow = _secondaryWindow;
    final targetRevision = _targetRevision;
    _traceErikaWindowOverlay(
      'frame generation=$_surfaceGeneration flutterView=$flutterViewId '
      'secondary=$secondaryWindow visible=$visible rect=$nativeFrame',
    );

    try {
      await widget.player.setWindowOverlayFrame(
        frame: nativeFrame,
        visible: visible,
        generation: _surfaceGeneration,
        flutterViewId: flutterViewId,
        secondaryWindow: secondaryWindow,
        debugLabel: widget.debugLabel,
      );
      if (!mounted ||
          widget.retired() ||
          _targetRevision != targetRevision ||
          _flutterViewId != flutterViewId ||
          _secondaryWindow != secondaryWindow) {
        return;
      }
      // A native show may have been in flight when the host was hidden.
      if (visible && !secondaryWindow && windowsTrayHidden.value) {
        await _hideOverlayFrame(widget);
        return;
      }
      final onFrameRectChanged = widget.onFrameRectChanged;
      if (onFrameRectChanged != null) {
        if (visible) {
          _cutoutOwners[onFrameRectChanged] = _cutoutOwner;
          onFrameRectChanged(flutterCutout);
        } else if (identical(_cutoutOwners[onFrameRectChanged], _cutoutOwner)) {
          _cutoutOwners[onFrameRectChanged] = null;
          onFrameRectChanged(null);
        }
      }
    } catch (error) {
      if (!mounted || widget.retired() || _targetRevision != targetRevision) {
        return;
      }
      _lastFrameSignature = null;
      debugPrint(
        'NipaplayErikaWindowOverlayVideoView: frame update failed: $error',
      );
    }
  }

  Future<void> _hideOverlayFrame(_NipaplayErikaWindowOverlayVideoView surface) async {
    try {
      await surface.player.setWindowOverlayFrame(
        frame: Rect.zero,
        visible: false,
        generation: _surfaceGeneration,
        flutterViewId: _flutterViewId,
        secondaryWindow: _secondaryWindow,
        debugLabel: surface.debugLabel,
      );
    } catch (error) {
      debugPrint(
        'NipaplayErikaWindowOverlayVideoView: hide overlay failed: $error',
      );
    }
  }

  bool _captureWindowTarget() {
    final flutterViewId = View.maybeOf(context)?.viewId;
    final secondaryWindow = DesktopMultiWindow.isSecondaryWindow(context);
    if (_flutterViewId == flutterViewId &&
        _secondaryWindow == secondaryWindow) {
      return false;
    }
    _flutterViewId = flutterViewId;
    _secondaryWindow = secondaryWindow;
    _targetRevision += 1;
    _traceErikaWindowOverlay(
      'target generation=$_surfaceGeneration revision=$_targetRevision '
      'flutterView=$_flutterViewId secondary=$_secondaryWindow',
    );
    return true;
  }

  void _handleWindowTargetChanged() {
    _retryTimer?.cancel();
    _bindAttempts = 0;
    _isBound = false;
    _lastFrameSignature = null;
    _scheduleAttach();
    _scheduleFrameUpdate(force: true);
  }

  @override
  Widget build(BuildContext context) {
    if (kIsWeb) {
      return const SizedBox.shrink();
    }
    _scheduleFrameUpdate();
    return _OverlayFrameProbe(
      onPainted: _scheduleFrameUpdate,
      child: const SizedBox.expand(),
    );
  }
}

/// Tells the window overlay where it is after every paint. The overlay is a
/// separate native window: it learns its rect only from what is sent, and a
/// layout-only change (Next resizing the picture beside the conversation)
/// rebuilds nothing. Without the layout poll, such a change left the native
/// picture at its old size and the rest of the punched-through area showed
/// the desktop (#1158). Unchanged rects are not resent.
class _OverlayFrameProbe extends SingleChildRenderObjectWidget {
  const _OverlayFrameProbe({required this.onPainted, super.child});

  final VoidCallback onPainted;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderOverlayFrameProbe(onPainted);

  @override
  void updateRenderObject(
          BuildContext context, _RenderOverlayFrameProbe renderObject) =>
      renderObject.onPainted = onPainted;
}

class _RenderOverlayFrameProbe extends RenderProxyBox {
  _RenderOverlayFrameProbe(this.onPainted);

  VoidCallback onPainted;

  @override
  void paint(PaintingContext context, Offset offset) {
    super.paint(context, offset);
    onPainted();
  }
}

class ErikaPlayerAdapter
    implements
        AbstractPlayer,
        AsyncDisposablePlayer,
        AsyncSeekPlayer,
        AsyncStopPlayer,
        AsyncExternalSubtitlePlayer,
        BufferingAwarePlayer,
        GifExportCapablePlayer {
  ErikaPlayerAdapter({
    this.sessionOwned = false,
    PlayerErikaAndroidOutputMode androidOutputMode =
        PlayerErikaAndroidOutputMode.sdr,
  })  : _androidOutputMode = androidOutputMode,
        _player = ErikaPlayer(
          outputMode: _resolveNativeOutputMode(androidOutputMode),
        );

  void _listenForEvents() {
    if (_isSupported && !_disposed) {
      _eventSubscription ??= _player.events.listen(
        _handleEvent,
        onError: (Object error, StackTrace stackTrace) {
          debugPrint('ErikaPlayerAdapter event error: $error');
        },
      );
    }
  }

  final PlayerErikaAndroidOutputMode _androidOutputMode;
  final ErikaPlayer _player;
  final bool sessionOwned;
  Future<void> _surfaceRelease = Future.value();
  /// Next's session driver hears each event once the adapter has taken it
  /// in (its tracks, its duration, a position past the seek fence), so what
  /// the driver reads of [mediaInfo] is already up to date.
  void Function(ErikaPlayerEvent event)? onSessionEvent;
  final ValueNotifier<bool> _buffering = ValueNotifier<bool>(false);

  @override
  ValueListenable<bool> get buffering => _buffering;
  final ValueNotifier<int?> _textureIdNotifier = ValueNotifier<int?>(null);
  final Map<PlayerMediaType, List<String>> _decoders = {
    PlayerMediaType.video: const <String>[],
    PlayerMediaType.audio: const <String>[],
    PlayerMediaType.subtitle: const <String>[],
    PlayerMediaType.unknown: const <String>[],
  };
  final Map<String, String> _properties = <String, String>{};

  StreamSubscription<ErikaPlayerEvent>? _eventSubscription;
  Future<void>? _disposeFuture;
  PlayerPlaybackState _state = PlayerPlaybackState.stopped;
  int _playbackRevision = 0;
  PlayerMediaInfo _mediaInfo = PlayerMediaInfo(duration: 0);
  String _media = '';
  String _userAgent = '';
  double _volume = 1.0;
  double _playbackRate = 1.0;
  PlayerUpscalerStatus _lastUpscalerStatus = const PlayerUpscalerStatus.off();
  Map<String, dynamic> _lastPresenterStats = const <String, dynamic>{};
  Map<String, dynamic> _lastOutputStatus = const <String, dynamic>{};
  Map<String, dynamic> _lastDecoderStatus = const <String, dynamic>{};
  Map<String, dynamic> _lastAudioOutputStatus = const <String, dynamic>{};
  // Kept for NipaPlay Next; Classic reads neither. Erika starts without its
  // debug HUD and only [setDebugHud] turns it on.
  Map<String, Object?>? _lastVideoParams;
  Map<String, Object?>? _container;
  int? _dolbyVisionProfile;
  bool _debugHudEnabled = false;
  String? _lastNativeError;
  int _lastPositionMs = 0;
  DateTime _lastPositionUpdate = DateTime.now();
  int? _pendingSeekTargetMs;
  int _seekRevision = 0;
  ({int playback, int pictureMs})? _frameAnchor;
  DateTime? _seekFenceUntil;
  bool _disposed = false;

  static const Duration _danmakuConfigCoalesceDelay = Duration(
    milliseconds: 50,
  );
  Timer? _danmakuConfigTimer;
  bool _danmakuConfigInFlight = false;
  _ErikaDanmakuConfigPatch? _pendingDanmakuConfig;
  _ErikaDanmakuConfigPatch? _lastAppliedDanmakuConfig;
  final List<Completer<void>> _pendingDanmakuConfigCompleters =
      <Completer<void>>[];

  // Real Erika track descriptors, kept so the UI's index-based
  // activeAudioTracks/activeSubtitleTracks can be mapped back to native ids.
  List<ErikaTrackInfo> _videoTrackInfos = const <ErikaTrackInfo>[];
  List<ErikaTrackInfo> _audioTrackInfos = const <ErikaTrackInfo>[];
  List<ErikaTrackInfo> _subtitleTrackInfos = const <ErikaTrackInfo>[];
  List<int> _activeAudioTracks = const <int>[];
  List<int> _activeSubtitleTracks = const <int>[];
  final Set<int> _externalSubtitleTrackIds = <int>{};
  int _externalSubtitleGeneration = 0;
  Future<void> _externalSubtitleOperation = Future<void>.value();

  /// Completes when the media set last has finished opening (or failed to,
  /// or was replaced): Erika takes an external subtitle only on an open
  /// media, so one asked for meanwhile waits for this.
  Completer<void> _mediaOpened = Completer<void>()..complete();
  Completer<void>? _initialTracks;

  static const bool _subtitleTraceEnabled = bool.fromEnvironment(
    'NIPAPLAY_ERIKA_SUBTITLE_TRACE',
  );

  static ErikaOutputMode? _resolveNativeOutputMode(
    PlayerErikaAndroidOutputMode mode,
  ) {
    if (!kIsWeb &&
        defaultTargetPlatform == TargetPlatform.linux &&
        linuxNativeSurfaceEnabled) {
      return ErikaOutputMode.auto;
    }
    if (defaultTargetPlatform != TargetPlatform.android) {
      return null;
    }
    return switch (mode) {
      PlayerErikaAndroidOutputMode.sdr => ErikaOutputMode.sdr,
      PlayerErikaAndroidOutputMode.extendedLinearHdr =>
        ErikaOutputMode.extendedLinear,
    };
  }

  static bool get _isHarmonyOS =>
      !kIsWeb && defaultTargetPlatform.name == 'ohos';

  // Enabled by Linux builds that bundle the matching Erika native runtime.
  static const bool linuxBuildEnabled =
      bool.fromEnvironment('NIPAPLAY_LINUX_ERIKA');

  static bool get linuxNativeSurfaceEnabled =>
      linuxBuildEnabled &&
      !kIsWeb &&
      defaultTargetPlatform == TargetPlatform.linux &&
      Platform.environment['ERIKA_LINUX_PRESENTATION'] != 'texture' &&
      Platform.environment['GDK_BACKEND']?.split(',').first.trim() != 'x11' &&
      (Platform.environment['WAYLAND_DISPLAY']?.isNotEmpty ?? false);

  static bool get _isSupported =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.macOS ||
          defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.android ||
          (defaultTargetPlatform == TargetPlatform.linux && linuxBuildEnabled) ||
          _isHarmonyOS);

  @override
  bool get supportsGifExport => supportsHeadlessGifExport;

  static bool get supportsHeadlessGifExport => _isSupported;

  @override
  Future<GifExportResult> exportGif(GifExportRequest request) =>
      exportGifHeadless(request);

  static Future<GifExportResult> exportGifHeadless(
    GifExportRequest request,
  ) async {
    if (!supportsHeadlessGifExport) {
      throw UnsupportedError(
        'Erika GIF export is unavailable on this platform.',
      );
    }
    if (request.start.isNegative || request.end <= request.start) {
      throw ArgumentError('GIF export end must be later than its start.');
    }
    if (request.framesPerSecond < 1 || request.framesPerSecond > 60) {
      throw ArgumentError('GIF export frame rate must be in 1..=60.');
    }
    if (request.outputWidth < 1 ||
        request.outputWidth > 8192 ||
        request.outputHeight < 1 ||
        request.outputHeight > 8192) {
      throw ArgumentError('GIF export dimensions must be in 1..=8192.');
    }
    final exported = await exportGifWithErika(<String, Object?>{
      'inputUri': request.inputUri,
      'outputPath': request.outputPath,
      'startMillis': request.start.inMilliseconds,
      'endMillis': request.end.inMilliseconds,
      'framesPerSecond': request.framesPerSecond,
      'outputWidth': request.outputWidth,
      'outputHeight': request.outputHeight,
      'quality': request.quality == GifExportQuality.high ? 1 : 0,
      if (request.httpHeaders.isNotEmpty) 'httpHeaders': request.httpHeaders,
    });
    return GifExportResult(
      outputPath: exported['outputPath'] as String,
      width: exported['width'] as int,
      height: exported['height'] as int,
      frameCount: exported['frameCount'] as int,
      fileSize: exported['fileSize'] as int,
    );
  }

  bool get prefersPlatformVideoSurface => _isSupported;

  bool get usesWindowOverlayVideoSurface =>
      _isSupported &&
      defaultTargetPlatform != TargetPlatform.android &&
      (defaultTargetPlatform != TargetPlatform.linux ||
          linuxNativeSurfaceEnabled) &&
      !_isHarmonyOS;

  @override
  double get volume => _volume;

  @override
  set volume(double value) {
    if (_disposed) return;
    _volume = value.clamp(0.0, 1.0).toDouble();
    if (_isSupported) {
      _dispatchCommand('set volume', () => _player.setVolume(_volume));
    }
  }

  @override
  double get playbackRate => _playbackRate;

  @override
  set playbackRate(double value) {
    setPlaybackRate(value);
  }

  @override
  PlayerPlaybackState get state => _state;

  @override
  set state(PlayerPlaybackState value) {
    if (_disposed) return;
    if (value == PlayerPlaybackState.stopped) _playbackRevision++;
    if (value == _state) {
      return;
    }
    switch (value) {
      case PlayerPlaybackState.playing:
        _dispatchCommand('play', playDirectly);
        break;
      case PlayerPlaybackState.paused:
        _dispatchCommand('pause', pauseDirectly);
        break;
      case PlayerPlaybackState.stopped:
        _state = PlayerPlaybackState.stopped;
        _lastPositionMs = 0;
        _dispatchCommand('stop', _player.stop);
        break;
    }
  }

  void _dispatchCommand(
    String operation,
    Future<void> Function() command,
  ) {
    if (_disposed) return;
    unawaited(
      command().catchError((Object error, StackTrace stackTrace) {
        if (_disposed) return;
        final message = '$operation failed: $error';
        _lastNativeError = message;
        debugPrint('[Erika] $message');
      }),
    );
  }

  @override
  ValueListenable<int?> get textureId => _textureIdNotifier;

  @override
  String get media => _media;

  @override
  set media(String value) {
    setMedia(value, PlayerMediaType.video);
  }

  @override
  PlayerMediaInfo get mediaInfo => _mediaInfo;

  @override
  List<int> get activeSubtitleTracks => _activeSubtitleTracks;

  @override
  set activeSubtitleTracks(List<int> value) {
    if (_disposed) return;
    _activeSubtitleTracks = List<int>.from(value);
    _subtitleTrace(
      'activeSubtitleTracks set value=$value '
      'known=${_subtitleTrackInfos.map(_subtitleTrackLabel).join(', ')}',
    );
    if (!_isSupported) {
      return;
    }
    // Empty selection means "no subtitle".
    if (value.isEmpty) {
      unawaited(_selectSubtitleTrack(null, reason: 'activeSubtitleTracks=off'));
      return;
    }
    final index = value.first;
    if (index >= 0 && index < _subtitleTrackInfos.length) {
      unawaited(
        _selectSubtitleTrack(
          _subtitleTrackInfos[index].id,
          reason: 'activeSubtitleTracks index=$index',
        ),
      );
    } else {
      _subtitleTrace(
        'activeSubtitleTracks ignored out-of-range index=$index '
        'known_count=${_subtitleTrackInfos.length}',
      );
    }
  }

  /// The frame rate Erika declares for the video it plays (null: none).
  double? get videoFrameRate => _videoTrack?.framesPerSecond;

  ErikaTrackInfo? get _videoTrack =>
      _videoTrackInfos.where((t) => t.selected).firstOrNull ??
      _videoTrackInfos.firstOrNull;

  String? get videoProfile => _videoTrack?.profile;
  String? get videoPixelFormat => _videoTrack?.pixelFormat;
  int? get videoBitRate => _videoTrack?.bitRate;

  /// `dolby_vision` when the container signals a Dolby Vision profile for
  /// the video; else `sdr`, `pq` or `hlg`, by the transfer Erika reads from
  /// it (null: it reads none).
  String? get videoDynamicRange {
    if ((_dolbyVisionProfile ?? 0) > 0) return 'dolby_vision';
    return switch (_lastVideoParams?['transfer']) {
      1 || 2 => 'sdr',
      3 => 'pq',
      4 => 'hlg',
      _ => null,
    };
  }

  /// The container's format and overall bit rate, once [readMediaFacts] has
  /// asked Erika for them.
  String? get containerFormat => _container?['format'] as String?;
  int? get containerBitRate => (_container?['bitRate'] as num?)?.toInt();

  /// Asks Erika what the opened container says of itself, and of its video's
  /// Dolby Vision profile; an Erika without the `container` method or the
  /// profile in `tracks` leaves them unknown.
  Future<void> readMediaFacts() async {
    if (_disposed || !_isSupported) return;
    final media = _mediaOpened;
    final reply = await invokeNative('container', const {});
    if (_disposed || !identical(_mediaOpened, media)) return;
    final result = reply.result;
    if (reply.error != null || result is! Map || result['mediaOpen'] != true) {
      return;
    }
    _container = <String, Object?>{
      'format': result['format'] as String?,
      'bitRate': result['bitRate'] as num?,
    };
    final tracks = (await invokeNative('tracks', const {})).result;
    if (_disposed || !identical(_mediaOpened, media) || tracks is! List) {
      return;
    }
    final video = tracks.whereType<Map>().where((t) =>
        t['kind'] == ErikaTrackKind.video.index && t['selected'] == true);
    _dolbyVisionProfile = (video.firstOrNull?['dolbyVisionProfile'] as num?)?.toInt();
  }

  /// Turns tracks on and returns once Erika has taken the request (Next's
  /// session driver; the setters above fire and forget). [audio] and
  /// [subtitles] are indices of [mediaInfo]'s lists; an empty [subtitles]
  /// turns the subtitle off.
  Future<void> selectTracksForSession(
      {int? audio, List<int>? subtitles}) async {
    if (_disposed) return;
    _ensureSupported();
    if (audio != null && audio >= 0 && audio < _audioTrackInfos.length) {
      await _player.selectAudioTrack(_audioTrackInfos[audio].id);
    }
    if (subtitles != null) {
      final index = subtitles.firstOrNull;
      if (index == null) {
        await _player.selectSubtitleTrack(null);
      } else if (index >= 0 && index < _subtitleTrackInfos.length) {
        await _player.selectSubtitleTrack(_subtitleTrackInfos[index].id);
      }
    }
  }

  @override
  List<int> get activeAudioTracks => _activeAudioTracks;

  @override
  set activeAudioTracks(List<int> value) {
    if (_disposed) return;
    _activeAudioTracks = List<int>.from(value);
    if (!_isSupported) {
      return;
    }
    // Empty selection falls back to the first real audio track.
    if (value.isEmpty) {
      if (_audioTrackInfos.isNotEmpty) {
        _dispatchCommand('select audio track',
            () => _player.selectAudioTrack(_audioTrackInfos.first.id));
      }
      return;
    }
    final index = value.first;
    if (index >= 0 && index < _audioTrackInfos.length) {
      _dispatchCommand('select audio track',
          () => _player.selectAudioTrack(_audioTrackInfos[index].id));
    }
  }

  @override
  int get position {
    if (_state != PlayerPlaybackState.playing || _buffering.value) {
      return _lastPositionMs;
    }
    final elapsedMs =
        DateTime.now().difference(_lastPositionUpdate).inMilliseconds;
    return _lastPositionMs + (elapsedMs * _playbackRate).round();
  }

  @override
  int get bufferedPosition => position;

  @override
  void setBufferRange({int minMs = -1, int maxMs = -1, bool drop = false}) {}

  @override
  bool get supportsExternalSubtitles => _isSupported;

  @override
  Future<int?> updateTexture() async {
    // The native surface needs no Flutter texture. open() can finish before
    // the initial track list reaches Dart, which subtitle selection needs.
    final pending = _initialTracks;
    if (pending != null) {
      await pending.future.timeout(
        const Duration(milliseconds: 300),
        onTimeout: () {},
      );
    }
    return null;
  }

  void _finishInitialTracks() {
    _initialTracks?.complete();
    _initialTracks = null;
  }

  @override
  void setMedia(String path, PlayerMediaType type) {
    if (_disposed) return;
    if (type == PlayerMediaType.subtitle) {
      _subtitleTrace('setMedia subtitle path=${_describeSubtitlePath(path)}');
      _setExternalSubtitle(path);
      return;
    }
    if (type == PlayerMediaType.video || type == PlayerMediaType.unknown) {
      _playbackRevision++;
      _subtitleTrace('setMedia video path=$path clears external tracks');
      if (path.isNotEmpty) _listenForEvents();
      _finishInitialTracks();
      _media = path;
      _state = PlayerPlaybackState.stopped;
      _videoTrackInfos = const [];
      _audioTrackInfos = const [];
      _subtitleTrackInfos = const [];
      _activeAudioTracks = const [];
      _activeSubtitleTracks = const [];
      _pendingSeekTargetMs = null;
      _seekFenceUntil = null;
      _lastPositionMs = 0;
      _lastPositionUpdate = DateTime.now();
      _buffering.value = false;
      _mediaInfo = PlayerMediaInfo(duration: 0);
      _lastPresenterStats = const <String, dynamic>{};
      _lastOutputStatus = const <String, dynamic>{};
      _lastDecoderStatus = const <String, dynamic>{};
      _lastVideoParams = null;
      _container = null;
      _dolbyVisionProfile = null;
      _properties.remove('decoder.video');
      _properties.remove('video.decoder');
      _lastAudioOutputStatus = const <String, dynamic>{};
      _lastNativeError = null;
      _externalSubtitleTrackIds.clear();
      _externalSubtitleGeneration++;
      if (!_mediaOpened.isCompleted) {
        _mediaOpened.complete();
      }
      _mediaOpened = Completer<void>();
    }
  }

  @override
  Future<void> stopAndWait({bool clearMedia = false}) async {
    if (_disposed) return;
    _playbackRevision++;
    _finishInitialTracks();
    final opened = _mediaOpened;
    _state = PlayerPlaybackState.stopped;
    _lastPositionMs = 0;
    await _player.stop();
    if (_disposed || !identical(opened, _mediaOpened)) return;
    if (clearMedia) setMedia('', PlayerMediaType.video);
  }

  @override
  Future<void> prepare() async {
    _ensureSupported();
    final opened = _mediaOpened;
    final revision = _playbackRevision;
    bool cancelled() => _disposed || revision != _playbackRevision;
    try {
      if (_disposed || _media.isEmpty) {
        return;
      }
      // Before the player exists: its renderer takes its device from the
      // preference when it first draws, and keeps it for software-decoded
      // video (only hardware frames move it to the decoder's GPU).
      await _applyGraphicsAdapter();
      if (cancelled()) return;
      await _player.ensureCreated();
      if (cancelled()) return;
      _finishInitialTracks();
      _initialTracks = Completer<void>();
      await _player.open(
        _media,
        httpHeaders: _userAgent.isEmpty ? null : {'User-Agent': _userAgent},
      );
      if (cancelled()) return;
      _subtitleTrace('prepare open complete media=$_media');
      _state = PlayerPlaybackState.paused;
    } catch (_) {
      if (cancelled()) return;
      rethrow;
    } finally {
      if (!opened.isCompleted) {
        opened.complete();
      }
    }
  }

  @override
  void seek({required int position}) {
    unawaited(
      seekAndWait(position: position).catchError(
        (Object error, StackTrace stackTrace) {
          if (_disposed) return;
          _lastNativeError = 'seek failed: $error';
          debugPrint('[Erika] seek failed: $error');
        },
      ),
    );
  }

  @override
  Future<void> seekAndWait({required int position}) async {
    if (_disposed) return;
    _seekRevision++;
    _frameAnchor = null;
    final clamped = position < 0 ? 0 : position;
    _lastPositionMs = clamped;
    _lastPositionUpdate = DateTime.now();
    _pendingSeekTargetMs = clamped;
    _seekFenceUntil = DateTime.now().add(const Duration(milliseconds: 1500));
    try {
      await _player.seek(Duration(milliseconds: clamped));
    } catch (_) {
      if (!_disposed) rethrow;
    }
  }

  /// Erika 0.3.8 identifies callbacks by player ID and has no media unload.
  /// Retire this ID on exit. A fresh adapter first subscribes when given media.
  /// The original dispose future retains ownership of pending native teardown.
  ErikaPlayerAdapter retireMediaAfterExit() {
    if (!_disposed && _eventSubscription == null) return this;
    dispose();
    return ErikaPlayerAdapter(androidOutputMode: _androidOutputMode, sessionOwned: sessionOwned);
  }

  @override
  void dispose() {
    unawaited(
      disposeAsync().catchError((Object error, StackTrace stackTrace) {
        debugPrint('Erika: asynchronous dispose failed: $error');
      }),
    );
  }

  @override
  Future<void> disposeAsync() {
    final existing = _disposeFuture;
    if (existing != null) {
      return existing;
    }
    _disposed = true;
    _finishInitialTracks();
    if (!_mediaOpened.isCompleted) {
      _mediaOpened.complete();
    }
    _buffering.dispose();
    _danmakuConfigTimer?.cancel();
    _danmakuConfigTimer = null;
    for (final completer in _pendingDanmakuConfigCompleters) {
      if (!completer.isCompleted) {
        completer.complete();
      }
    }
    _pendingDanmakuConfigCompleters.clear();
    _pendingDanmakuConfig = null;
    final eventSubscription = _eventSubscription;
    _eventSubscription = null;
    _textureIdNotifier.dispose();
    return _disposeFuture = _finishDispose(eventSubscription);
  }

  Future<void> _finishDispose(
    StreamSubscription<ErikaPlayerEvent>? eventSubscription,
  ) async {
    try {
      await _surfaceRelease;
      // Erika's log outlives the player only in native memory; what Next
      // keeps is copied before the player that reads it goes away.
      await PlayerNativeLogTap.engineLog
          ?.call('erika', (sinceSeq) => readEngineLog(sinceSeq: sinceSeq))
          .catchError((Object _) {});
    } finally {
      // Disposal also interrupts a pending cold open on hosts that support it.
      // The adapter already ignores events; cancelling its stream may settle later.
      final unsubscribe = eventSubscription?.cancel();
      await Future.wait([
        _player.dispose(),
        if (unsubscribe != null)
          unsubscribe.catchError((Object error) {
            // events is an async generator; its initial ensureCreated can race
            // teardown. Native dispose also closes the player's event controller.
            debugPrint('Erika: closing event subscription: $error');
          }),
      ]);
    }
  }

  @override
  Future<PlayerFrame?> snapshot({int width = 0, int height = 0}) async {
    if (_disposed || !_isSupported) {
      return null;
    }
    // The Windows plugin draws into a window of its own and has no picture to
    // hand back: the frame comes from liberika's headless frame export, at
    // the position the player is at (without the subtitles Erika draws).
    if (!kIsWeb && Platform.isWindows) return _exportedFrame(width, height);
    try {
      final captureWidth = width > 0 ? width : null;
      final captureHeight = height > 0 ? height : null;
      final Uint8List? bytes = await _player.screenshot(
        width: captureWidth,
        height: captureHeight,
      );
      if (_disposed || bytes == null || bytes.isEmpty) {
        return null;
      }
      if (captureWidth != null && captureHeight != null) {
        final expectedRgbaBytes = captureWidth * captureHeight * 4;
        if (bytes.length != expectedRgbaBytes) {
          debugPrint(
            'Erika: screenshot native capture unavailable '
            '(expected $expectedRgbaBytes RGBA bytes, got ${bytes.length})',
          );
          return null;
        }
      }
      final video = _mediaInfo.video;
      final codec =
          video != null && video.isNotEmpty ? video.first.codec : null;
      return PlayerFrame(
        width: width > 0 ? width : (codec?.width ?? 0),
        height: height > 0 ? height : (codec?.height ?? 0),
        bytes: bytes,
      );
    } catch (error) {
      debugPrint('Erika: screenshot failed: $error');
      return null;
    }
  }

  Future<PlayerFrame?> _exportedFrame(int width, int height) async {
    final at = position;
    if (_media.isEmpty || at < 0) return null;
    try {
      final frame = await ErikaPlayer.exportFrame(
        _media,
        position: Duration(milliseconds: at),
        width: width,
        height: height,
        format: ErikaFrameFormat.rgba,
        httpHeaders: _userAgent.isEmpty ? const {} : {'User-Agent': _userAgent},
      );
      return PlayerFrame(
          width: frame.width, height: frame.height, bytes: frame.bytes);
    } catch (error) {
      debugPrint('Erika: frame export failed: $error');
      return null;
    }
  }

  @override
  void setDecoders(PlayerMediaType type, List<String> decoders) {
    _decoders[type] = List<String>.from(decoders);
  }

  @override
  List<String> getDecoders(PlayerMediaType type) =>
      List<String>.from(_decoders[type] ?? const <String>[]);

  @override
  String? getProperty(String key) => _properties[key];

  @override
  void setProperty(String key, String value) {
    _properties[key] = value;
    if (!_isSupported || _disposed) {
      return;
    }
    switch (key) {
      case 'sub-scale':
        final scale = double.tryParse(value);
        if (scale != null && scale.isFinite) {
          unawaited(
            _player.setSubtitleScale(scale).catchError((Object error) {
              debugPrint('Erika: set subtitle scale failed: $error');
            }),
          );
        }
      case final style when _subtitleStyleKeys.contains(style):
        // NipaPlay sets the subtitle style one mpv property at a time; Erika
        // takes it whole, once per batch.
        if (_subtitleStyleQueued) return;
        _subtitleStyleQueued = true;
        scheduleMicrotask(() {
          _subtitleStyleQueued = false;
          unawaited(_applySubtitleStyle());
        });
    }
  }

  /// The mpv subtitle properties NipaPlay sets on a kernel that draws the
  /// subtitles itself, which Erika takes as one `setSubtitleStyle`. It has no
  /// subtitle position (`sub-pos`) nor a shadow colour, and liberika 0.2.1 no
  /// subtitle delay.
  static const _subtitleStyleKeys = {
    'sub-color',
    'sub-border-color',
    'sub-opacity',
    'sub-border-size',
    'sub-shadow-offset',
    'sub-bold',
    'sub-italic',
    'sub-align-x',
    'sub-align-y',
    'sub-margin-x',
    'sub-margin-y',
    'sub-font',
    'sub-fonts-dir',
    'sub-ass-override',
  };
  bool _subtitleStyleQueued = false;

  Future<void> _applySubtitleStyle() async {
    if (!_isSupported || _disposed) return;
    final force = _properties['sub-ass-override'] == 'force';
    final fontFile = await findFontPath(
        _properties['sub-fonts-dir'] ?? '',
        force ? _properties['sub-font'] ?? '' : '');
    if (_disposed) return;
    final style = erikaSubtitleStyleFromMpv(_properties, fontFile: fontFile);
    try {
      await _player.setSubtitleStyle(
        primaryColorRgba: style['primaryColorRgba'] as int?,
        outlineColorRgba: style['outlineColorRgba'] as int?,
        outlineWidth: style['outlineWidth'] as double?,
        shadowDepth: style['shadowDepth'] as double?,
        bold: style['bold'] as bool?,
        italic: style['italic'] as bool?,
        alignment: style['alignment'] as int?,
        marginLeft: style['marginLeft'] as int?,
        marginRight: style['marginRight'] as int?,
        marginVertical: style['marginVertical'] as int?,
        fontFamily: style['fontFamily'] as String?,
        fontFilePath: style['fontFilePath'] as String?,
        overrideMask: style['overrideMask'] as int?,
      );
    } catch (error) {
      debugPrint('Erika: set subtitle style failed: $error');
    }
  }

  @override
  void setUserAgent(String ua) {
    _userAgent = ua;
  }

  @override
  Future<void> setVideoSurfaceSize({int? width, int? height}) async {}

  @override
  Future<void> setChapter(int index) async {
    // Erika 内核不支持 MKV 章节标识。
  }

  @override
  Future<void> playDirectly() async {
    if (_disposed) return;
    _ensureSupported();
    final revision = ++_playbackRevision;
    try {
      await _player.ensureCreated();
      if (_disposed || revision != _playbackRevision) return;
      await _player.play();
    } catch (_) {
      if (_disposed || revision != _playbackRevision) return;
      rethrow;
    }
    if (_disposed || revision != _playbackRevision) return;
    _state = PlayerPlaybackState.playing;
    _lastPositionUpdate = DateTime.now();
  }

  @override
  Future<void> pauseDirectly() async {
    if (_disposed) return;
    _ensureSupported();
    if (_state != PlayerPlaybackState.playing) return;
    final revision = ++_playbackRevision;
    try {
      await _player.ensureCreated();
      if (_disposed || revision != _playbackRevision) return;
      _lastPositionMs = position;
      await _player.pause();
    } catch (error) {
      if (_disposed || revision != _playbackRevision) return;
      if (_state == PlayerPlaybackState.stopped) {
        debugPrint(
            '[Erika] pause ignored after native playback stopped: $error');
        return;
      }
      rethrow;
    }
    if (_disposed || revision != _playbackRevision) return;
    _state = PlayerPlaybackState.paused;
    _lastPositionUpdate = DateTime.now();
  }

  @override
  void setPlaybackRate(double rate) {
    if (_disposed) return;
    // Settle elapsed playback at the old rate before changing the slope.
    // Otherwise releasing a long press recalculates that same interval at
    // normal speed and moves the displayed position (and relative seeks) back.
    _lastPositionMs = position;
    _lastPositionUpdate = DateTime.now();
    _playbackRate = rate <= 0 ? 1.0 : rate;
    if (_isSupported) {
      _dispatchCommand('set playback rate',
          () => _player.setPlaybackRate(_playbackRate));
    }
  }

  void _setExternalSubtitle(String path) {
    if (!_isSupported || _disposed) {
      return;
    }
    unawaited(
      setExternalSubtitleAsync(path).catchError(
        (Object error, StackTrace stackTrace) {
          debugPrint('Erika: set external subtitle failed: $error');
        },
      ),
    );
  }

  @override
  Future<void> setExternalSubtitleAsync(String path) {
    if (!_isSupported || _disposed) {
      return Future<void>.value();
    }
    final generation = ++_externalSubtitleGeneration;
    final previousOperation = _externalSubtitleOperation;
    final operation = () async {
      try {
        await previousOperation;
      } catch (_) {
        // A failed replacement must not block a newer subtitle request.
      }
      await _replaceExternalSubtitle(path, generation);
    }();
    _externalSubtitleOperation = operation.then<void>(
      (_) {},
      onError: (Object _, StackTrace __) {},
    );
    return operation;
  }

  Future<void> _replaceExternalSubtitle(String path, int generation) async {
    if (_disposed || generation != _externalSubtitleGeneration) return;
    final oldTrackIds = Set<int>.from(_externalSubtitleTrackIds);
    _subtitleTrace(
      'setExternalSubtitle generation=$generation '
      'path=${_describeSubtitlePath(path)} old_track_ids=$oldTrackIds',
    );

    for (final trackId in oldTrackIds) {
      await _player.removeSubtitleTrack(trackId);
      _externalSubtitleTrackIds.remove(trackId);
      if (_disposed || generation != _externalSubtitleGeneration) return;
    }

    if (path.trim().isEmpty) {
      _activeSubtitleTracks = const <int>[];
      await _player.selectSubtitleTrack(null);
      return;
    }

    // A subtitle can only join a media that is open.
    await _mediaOpened.future;
    if (_disposed || generation != _externalSubtitleGeneration) return;

    final addWatch = Stopwatch()..start();
    _subtitleTrace(
      'addExternalSubtitle begin generation=$generation '
      'path=${_describeSubtitlePath(path)}',
    );
    final trackId = await _player.addExternalSubtitle(path);
    addWatch.stop();
    _subtitleTrace(
      'addExternalSubtitle ok generation=$generation track_id=$trackId '
      'elapsed_ms=${addWatch.elapsedMilliseconds}',
    );
    if (_disposed || generation != _externalSubtitleGeneration) {
      await _player.removeSubtitleTrack(trackId);
      _subtitleTrace(
        'addExternalSubtitle stale generation=$generation '
        'current=$_externalSubtitleGeneration removed track_id=$trackId',
      );
      return;
    }
    _externalSubtitleTrackIds.add(trackId);
    await _player.selectSubtitleTrack(trackId);
    if (_disposed || generation != _externalSubtitleGeneration) {
      await _player.removeSubtitleTrack(trackId);
      _externalSubtitleTrackIds.remove(trackId);
    }
  }

  Future<void> _selectSubtitleTrack(
    int? trackId, {
    required String reason,
  }) async {
    final watch = Stopwatch()..start();
    try {
      _subtitleTrace(
        'selectSubtitleTrack begin track_id=$trackId reason=$reason',
      );
      await _player.selectSubtitleTrack(trackId);
      watch.stop();
      _subtitleTrace(
        'selectSubtitleTrack ok track_id=$trackId '
        'elapsed_ms=${watch.elapsedMilliseconds} reason=$reason',
      );
    } catch (error) {
      watch.stop();
      debugPrint('Erika: select subtitle track failed: $error');
      _subtitleTrace(
        'selectSubtitleTrack failed track_id=$trackId '
        'elapsed_ms=${watch.elapsedMilliseconds} reason=$reason error=$error',
      );
    }
  }

  // Neural modes remain hidden on Android/OHOS pending phone performance
  // validation. FSR 1.0 is available there without a neural network.
  static bool get supportsNeuralUpscaler =>
      _isSupported && defaultTargetPlatform != TargetPlatform.android && !_isHarmonyOS;

  static List<PlayerUpscalerMode> get availableUpscalerModes {
    final apple = defaultTargetPlatform == TargetPlatform.macOS ||
        defaultTargetPlatform == TargetPlatform.iOS;
    final desktop = defaultTargetPlatform == TargetPlatform.macOS ||
        defaultTargetPlatform == TargetPlatform.windows ||
        (defaultTargetPlatform == TargetPlatform.linux && !_isHarmonyOS);
    return PlayerUpscalerMode.values.where((mode) {
      if (mode == PlayerUpscalerMode.off) return true;
      if (!_isSupported) return false;
      if (mode == PlayerUpscalerMode.erikaFsr1) return true;
      if (mode == PlayerUpscalerMode.erikaPlatformVideo) {
        return apple || defaultTargetPlatform == TargetPlatform.windows;
      }
      if (mode == PlayerUpscalerMode.erikaMetalFxSpatial) return apple;
      if (mode == PlayerUpscalerMode.erikaArtCnnR8F64) return desktop;
      return supportsNeuralUpscaler;
    }).toList(growable: false);
  }

  bool get supportsUpscaler => _isSupported;

  /// Where the GPU choice is stored: 'auto' or a [graphicsAdapterId].
  static const graphicsAdapterPrefKey = 'erika_graphics_adapter';

  /// The physical GPUs Erika can use on this device (Windows), read once at
  /// startup. Empty where there is no choice.
  static List<ErikaGpu> get graphicsAdapters => ErikaGpus.available;

  /// The erika_flutter plugin's channel for the GPU calls. Only the Windows
  /// plugin answers them.
  static const _erikaChannel = MethodChannel('erika_flutter/player');

  static Future<void> loadGraphicsAdapters() async {
    // Only the Windows plugin answers; ask the real OS, not the target
    // platform a test or a desktop layout may set.
    if (!_isSupported || kIsWeb || !Platform.isWindows) {
      return;
    }
    try {
      // Software and virtual adapters have no PCI location; a virtual one can
      // carry a real GPU's name.
      final json =
          await _erikaChannel.invokeMethod<String>('graphicsAdapters');
      ErikaGpus.available = (json == null || json.isEmpty
              ? const <Object?>[]
              : jsonDecode(json) as List<Object?>)
          .whereType<Map<String, Object?>>()
          .map(ErikaGpu.fromJson)
          .where((a) => !a.software && a.pciLocation != null)
          .toList(growable: false);
    } catch (error) {
      debugPrint('Erika: listing GPUs failed: $error');
    }
  }

  static String graphicsAdapterId(ErikaGpu adapter) => ErikaGpus.id(adapter);

  static String graphicsAdapterLabel(ErikaGpu adapter) =>
      ErikaGpus.label(adapter);

  static ErikaGpu? resolveGraphicsAdapter(String choice,
          [List<ErikaGpu>? adapters]) =>
      ErikaGpus.resolve(choice, adapters);

  Future<void> _applyGraphicsAdapter() async {
    if (graphicsAdapters.length < 2) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final adapter = resolveGraphicsAdapter(
          prefs.getString(graphicsAdapterPrefKey) ?? 'auto');
      await _erikaChannel.invokeMethod<bool>('setPreferredGraphicsAdapter',
          <String, Object?>{'luid': adapter?.luid});
    } catch (error) {
      debugPrint('Erika: choosing GPU failed: $error');
    }
  }

  Future<void> setUpscaler(PlayerUpscalerMode mode) async {
    if (_disposed || !availableUpscalerModes.contains(mode)) return;
    _lastUpscalerStatus = PlayerUpscalerStatus(
      requestedMode: mode,
      activeBackend: mode == PlayerUpscalerMode.off
          ? PlayerUpscalerBackendStatus.off
          : PlayerUpscalerBackendStatus.inactive,
      fallbackCount: _lastUpscalerStatus.fallbackCount,
      upscaledFrames: _lastUpscalerStatus.upscaledFrames,
      lastEncodeDuration: _lastUpscalerStatus.lastEncodeDuration,
      lastGpuDuration: _lastUpscalerStatus.lastGpuDuration,
    );
    try {
      await _player.setUpscaler(_toNativeUpscalerMode(mode));
      await getUpscalerStatus();
    } catch (error) {
      debugPrint('Erika: set upscaler failed: $error');
    }
  }

  Future<void> loadUpscalerModelFile(String path) async {
    if (defaultTargetPlatform == TargetPlatform.linux && !_isHarmonyOS) {
      final response = await _player.invokeJson('loadUpscalerModelFile', {'path': path});
      if (response['ok'] != true) {
        throw StateError('${response['error'] ?? response['status']}');
      }
    } else {
      await _player.loadUpscalerModel(await File(path).readAsBytes(),
          name: path.split(RegExp(r'[/\\]')).last);
    }
  }

  Future<void> clearUpscalerModel() => _player.clearUpscalerModel();

  Future<PlayerUpscalerStatus> getUpscalerStatus() async {
    if (_disposed || !_isSupported) {
      return _lastUpscalerStatus;
    }
    final media = _mediaOpened;
    try {
      final status = await _player.getUpscalerStatus();
      if (_disposed || !identical(_mediaOpened, media)) return _lastUpscalerStatus;
      _lastUpscalerStatus = _convertUpscalerStatus(status);
    } catch (error) {
      debugPrint('Erika: get upscaler status failed: $error');
    }
    return _lastUpscalerStatus;
  }

  @override
  Future<int?> stepForward() => _stepFrame(forward: true);

  @override
  Future<int?> stepBackward() => _stepFrame(forward: false);

  Future<int?> _stepFrame({required bool forward}) async {
    if (_disposed || !_isSupported) return null;
    final playback = _playbackRevision;
    final seek = _seekRevision;
    // Erika can still deliver position events from an earlier request after
    // accepting a paused seek. Continue the burst from the last picture.
    final anchor = _frameAnchor;
    final target = frameStepTarget(
      positionMs: anchor?.playback == playback ? anchor!.pictureMs : position,
      durationMs: _mediaInfo.duration,
      frameRate: videoFrameRate,
      forward: forward,
      firstFrameAtOrAfter: true,
      pendingSeek: anchor == null && _pendingSeekTargetMs != null,
    );
    if (target == null) return null;
    await seekAndWait(position: target.requestMs);
    if (_disposed || playback != _playbackRevision || _seekRevision != seek + 1) {
      return null;
    }
    _frameAnchor = (playback: playback, pictureMs: target.pictureMs);
    return target.pictureMs;
  }

  Widget buildPlatformVideoSurface({
    String? debugLabel,
    ValueChanged<int?>? onPlatformViewIdChanged,
    ValueChanged<Rect?>? onFrameRectChanged,
  }) {
    _ensureSupported();
    if (defaultTargetPlatform == TargetPlatform.linux &&
        !linuxNativeSurfaceEnabled) {
      return ErikaTextureVideoView(
        player: _player,
        debugLabel: debugLabel,
        onTextureIdChanged: onPlatformViewIdChanged,
      );
    }
    if (defaultTargetPlatform == TargetPlatform.android || _isHarmonyOS) {
      return ErikaVideoView(
        player: _player,
        debugLabel: debugLabel,
        onPlatformViewIdChanged: onPlatformViewIdChanged,
      );
    }
    return _NipaplayErikaWindowOverlayVideoView(
      player: _player,
      retired: () => _disposed,
      pollLayout: !sessionOwned,
      onRelease: (release) => _surfaceRelease = release,
      debugLabel: debugLabel,
      onPlatformViewIdChanged: onPlatformViewIdChanged,
      onFrameRectChanged: onFrameRectChanged,
    );
  }

  // ---- Erika native danmaku passthrough ----
  //
  // Erika composites danmaku into the video frame natively, so when the Erika
  // kernel is active NipaPlay feeds its danmaku list + settings here instead of
  // driving its own Flutter danmaku overlay. The list uses NipaPlay's standard
  // danmaku maps ({time, content, type, color, ...}); Erika's JSON parser
  // accepts that shape directly, so it is forwarded as-is.

  bool get supportsNativeDanmaku => _isSupported;

  Future<void> loadDanmakuList(List<Map<String, dynamic>> danmakuList) async {
    if (!_isSupported) {
      return;
    }
    await _player.loadDanmakuJson(jsonEncode(danmakuList));
  }

  /// The list already encoded (Next encodes it off the main isolate).
  Future<void> loadDanmakuJson(String json) async {
    if (!_isSupported) {
      return;
    }
    await _player.loadDanmakuJson(json);
  }

  Future<void> clearDanmaku() async {
    if (!_isSupported) {
      return;
    }
    await _player.clearDanmaku();
  }

  Future<void> setDanmakuEnabled(bool enabled) async {
    if (!_isSupported) {
      return;
    }
    await _player.setDanmakuEnabled(enabled);
  }

  Future<void> setDanmakuGlobalOffset(Duration offset) async {
    if (!_isSupported) {
      return;
    }
    await _player.setDanmakuGlobalOffset(offset);
  }

  /// Bridges NipaPlay's danmaku display settings onto Erika's DFM+ config.
  /// All arguments are optional; only the supplied ones are pushed down.
  Future<void> setDanmakuConfig({
    bool? enabled,
    double? fontSize,
    double? opacity,
    double? displayArea,
    double? scrollDurationSeconds,
    double? scrollSpeedFactor,
    double? trackGapRatio,
    double? outlineWidth,
    int? shadowStyle,
    String? customFontFamily,
    String? customFontFilePath,
    bool? mergeDuplicates,
    bool? allowStacking,
    int? maxQuantity,
    int? maxLinesPerMode,
    bool? blockTop,
    bool? blockBottom,
    bool? blockScroll,
    List<String>? blockWords,
  }) async {
    if (!_isSupported || _disposed) {
      return;
    }
    final patch = _ErikaDanmakuConfigPatch(
      enabled: enabled,
      fontSize: fontSize,
      opacity: opacity,
      displayArea: displayArea,
      scrollDurationSeconds: scrollDurationSeconds,
      scrollSpeedFactor: scrollSpeedFactor,
      trackGapRatio: trackGapRatio,
      outlineWidth: outlineWidth,
      shadowStyle: shadowStyle,
      customFontFamily: customFontFamily,
      customFontFilePath: customFontFilePath,
      mergeDuplicates: mergeDuplicates,
      allowStacking: allowStacking,
      maxQuantity: maxQuantity,
      maxLinesPerMode: maxLinesPerMode,
      blockTop: blockTop,
      blockBottom: blockBottom,
      blockScroll: blockScroll,
      blockWords: blockWords,
    );
    if (patch.isEmpty) {
      return;
    }

    final completer = Completer<void>();
    _pendingDanmakuConfig = _pendingDanmakuConfig?.merge(patch) ?? patch;
    _pendingDanmakuConfigCompleters.add(completer);
    _scheduleDanmakuConfigFlush();
    return completer.future;
  }

  void _scheduleDanmakuConfigFlush() {
    if (_disposed || _danmakuConfigInFlight || _danmakuConfigTimer != null) {
      return;
    }
    _danmakuConfigTimer = Timer(_danmakuConfigCoalesceDelay, () {
      _danmakuConfigTimer = null;
      unawaited(_flushDanmakuConfig());
    });
  }

  Future<void> _flushDanmakuConfig() async {
    if (_disposed || _danmakuConfigInFlight) {
      return;
    }

    final requestedPatch = _pendingDanmakuConfig;
    if (requestedPatch == null) {
      return;
    }
    final completers = List<Completer<void>>.from(
      _pendingDanmakuConfigCompleters,
    );
    _pendingDanmakuConfigCompleters.clear();
    _pendingDanmakuConfig = null;

    final outgoingPatch = requestedPatch.differenceFrom(
      _lastAppliedDanmakuConfig,
    );
    if (outgoingPatch.isEmpty) {
      for (final completer in completers) {
        if (!completer.isCompleted) {
          completer.complete();
        }
      }
      if (_pendingDanmakuConfig != null) {
        _scheduleDanmakuConfigFlush();
      }
      return;
    }

    _danmakuConfigInFlight = true;
    try {
      await _player.setDanmakuConfig(
        enabled: outgoingPatch.enabled,
        fontSize: outgoingPatch.fontSize,
        opacity: outgoingPatch.opacity,
        displayArea: outgoingPatch.displayArea,
        scrollDurationSeconds: outgoingPatch.scrollDurationSeconds,
        scrollSpeedFactor: outgoingPatch.scrollSpeedFactor,
        trackGapRatio: outgoingPatch.trackGapRatio,
        outlineWidth: outgoingPatch.outlineWidth,
        shadowStyle: outgoingPatch.shadowStyle,
        customFontFamily: outgoingPatch.customFontFamily,
        customFontFilePath: outgoingPatch.customFontFilePath,
        mergeDuplicates: outgoingPatch.mergeDuplicates,
        allowStacking: outgoingPatch.allowStacking,
        maxQuantity: outgoingPatch.maxQuantity,
        maxLinesPerMode: outgoingPatch.maxLinesPerMode,
        blockTop: outgoingPatch.blockTop,
        blockBottom: outgoingPatch.blockBottom,
        blockScroll: outgoingPatch.blockScroll,
        blockWords: outgoingPatch.blockWords,
      );
      _lastAppliedDanmakuConfig =
          _lastAppliedDanmakuConfig?.merge(requestedPatch) ?? requestedPatch;
      for (final completer in completers) {
        if (!completer.isCompleted) {
          completer.complete();
        }
      }
    } catch (error, stackTrace) {
      for (final completer in completers) {
        if (!completer.isCompleted) {
          completer.completeError(error, stackTrace);
        }
      }
    } finally {
      _danmakuConfigInFlight = false;
      if (_pendingDanmakuConfig != null) {
        _scheduleDanmakuConfigFlush();
      }
    }
  }

  Map<String, dynamic> getDetailedMediaInfo() {
    return <String, dynamic>{
      'kernel': 'Erika',
      'state': _state.name,
      'position': position,
      'duration': _mediaInfo.duration,
      'upscaler': _lastUpscalerStatus.toMap(),
      'presenterStats': _lastPresenterStats,
      'outputStatus': _lastOutputStatus,
      'decoder': _lastDecoderStatus,
      'audioOutput': _lastAudioOutputStatus,
      'container': _container,
      'videoParams': _lastVideoParams,
      'dolbyVisionProfile': _dolbyVisionProfile,
      if (_lastNativeError != null) 'lastError': _lastNativeError,
      'tracks': <String, dynamic>{
        'video': _videoTrackInfos.map(_erikaTrackToDebugMap).toList(),
        'audio': _audioTrackInfos.map(_erikaTrackToDebugMap).toList(),
        'subtitle': _subtitleTrackInfos.map(_erikaTrackToDebugMap).toList(),
      },
      'videoWidth': _mediaInfo.video?.isNotEmpty == true
          ? _mediaInfo.video!.first.codec.width
          : null,
      'videoHeight': _mediaInfo.video?.isNotEmpty == true
          ? _mediaInfo.video!.first.codec.height
          : null,
    };
  }

  Future<Map<String, dynamic>> getDetailedMediaInfoAsync() async {
    final media = _mediaOpened;
    bool current() => !_disposed && identical(_mediaOpened, media);
    if (_container == null) await readMediaFacts();
    if (current()) await getUpscalerStatus();
    if (current()) await _refreshPresenterStats();
    return getDetailedMediaInfo();
  }

  // Read and set by NipaPlay Next; Classic does not call these.

  bool get debugHudEnabled => _debugHudEnabled;

  /// Hands [method] and [arguments] to Erika's JSON method table as they are
  /// (`listMethods` returns the table): Erika's value, or Erika's own error;
  /// `supported: false` when this Erika has no such method or no table.
  Future<({Object? result, String? error, bool supported})> invokeNative(
      String method, Map<String, Object?> arguments) async {
    _ensureSupported();
    final Map<String, Object?> envelope;
    try {
      envelope = await _player.invokeJson(method, arguments);
    } on UnsupportedError catch (error) {
      return (result: null, error: '${error.message}', supported: false);
    } catch (error) {
      return (result: null, error: '$error', supported: true);
    }
    if (envelope['ok'] == true) {
      return (result: envelope['value'], error: null, supported: true);
    }
    return (
      result: null,
      error: '${envelope['error'] ?? 'Erika status ${envelope['status']}'}',
      supported: envelope['code'] != 'unknown_method',
    );
  }

  /// Entries of Erika's process-wide log (its own diagnostics and FFmpeg's
  /// warnings and errors, redacted by Erika) from [sinceSeq] on, as Erika
  /// exports them (schema 1); null when this Erika keeps no log.
  Future<Map<String, Object?>?> readEngineLog({int? sinceSeq}) async {
    if (!_isSupported) return null;
    try {
      return await _player.getLogs(limit: 0, sinceSeq: sinceSeq);
    } on UnsupportedError {
      return null;
    }
  }

  /// Shows or hides Erika's debug HUD over the video.
  Future<void> setDebugHud(bool enabled) async {
    _ensureSupported();
    await _player.setDebugHudEnabled(enabled);
    _debugHudEnabled = enabled;
  }

  /// What Erika reports now, each part asked for once: presenter counters
  /// (cumulative since the session began), output, resources, upscaler,
  /// Erika's own diagnostics snapshot and tracks, with the last decoder,
  /// audio output and video parameter events.
  /// A part Erika does not answer is null, its error under `errors`. Leaves
  /// the values [getDetailedMediaInfo] shows as they were.
  Future<Map<String, Object?>> readKernelStatus() async {
    final errors = <String, String>{};
    Future<Object?> part(String name, Future<Object?> Function() read) async {
      if (!_isSupported || _disposed) return null;
      try {
        return await read();
      } catch (error) {
        errors[name] = '$error';
        return null;
      }
    }

    final stats = await part(
        'presenterStats', () async => (await _player.getPresenterStats()).toMap());
    final at = DateTime.now().toUtc();
    final output = await part('outputStatus',
        () async => _outputStatusToMap(await _player.getOutputStatus()));
    final resources = await part('resourceStatus', () async {
      final r = await _player.getResourceStatus();
      return <String, Object?>{
        'deviceCurrentAllocatedBytes': r.deviceCurrentAllocatedBytes,
        'deviceRecommendedWorkingSetBytes': r.deviceRecommendedWorkingSetBytes,
        'drawableEstimatedBytes': r.drawableEstimatedBytes,
        'videoFrameBytes': r.videoFrameBytes,
        'overlayAtlasBytes': r.overlayAtlasBytes,
        'danmakuAtlasBytes': r.danmakuAtlasBytes,
        'danmakuVertexBufferBytes': r.danmakuVertexBufferBytes,
        'upscalerBytes': r.upscalerBytes,
        'rendererTrackedBytes': r.rendererTrackedBytes,
        'presenterCpuDanmakuAtlasBytes': r.presenterCpuDanmakuAtlasBytes,
        'drawableCount': r.drawableCount,
        'outputModeSwitches': r.outputModeSwitches,
      };
    });
    final upscaler = await part('upscalerStatus', () async {
      final u = await _player.getUpscalerStatus();
      return <String, Object?>{
        'requestedMode': u.requestedMode.name,
        'activeBackend': u.activeBackend.name,
        'fallbackCount': u.fallbackCount,
        'upscaledFrames': u.upscaledFrames,
        'lastEncodeMicros': u.lastEncodeDuration.inMicroseconds,
        'lastGpuMicros': u.lastGpuDuration.inMicroseconds,
      };
    });
    final diagnostics = await part(
        'diagnostics', () async => await _player.getDiagnosticsSnapshot());
    final tracks = await part('tracks', () async => [
          for (final t in await _player.tracks())
            <String, Object?>{
              ..._erikaTrackToDebugMap(t),
              'bitRate': t.bitRate,
              'frameRateNumerator': t.frameRateNumerator,
              'frameRateDenominator': t.frameRateDenominator,
            }
        ]);
    return <String, Object?>{
      'presenterStats': stats,
      'presenterStatsAt': stats == null ? null : at.toIso8601String(),
      'diagnostics': diagnostics,
      'outputStatus': output,
      'resourceStatus': resources,
      'upscalerStatus': upscaler,
      'tracks': tracks,
      'decoder': _lastDecoderStatus.isEmpty ? null : _lastDecoderStatus,
      'audioOutput':
          _lastAudioOutputStatus.isEmpty ? null : _lastAudioOutputStatus,
      'videoParams': _lastVideoParams,
      'debugHud': _debugHudEnabled,
      'lastError': _lastNativeError,
      'errors': errors,
    };
  }

  Future<void> _refreshPresenterStats() async {
    if (_disposed || !_isSupported) return;
    final media = _mediaOpened;
    try {
      final stats = await _player.getPresenterStats();
      if (_disposed || !identical(_mediaOpened, media)) return;
      _lastPresenterStats = Map<String, dynamic>.from(stats.toMap());
    } catch (error) {
      debugPrint('Erika: get presenter stats failed: $error');
    }
    if (_disposed || !identical(_mediaOpened, media)) return;
    try {
      final output = await _player.getOutputStatus();
      if (_disposed || !identical(_mediaOpened, media)) return;
      _lastOutputStatus = _outputStatusToMap(output);
    } catch (error) {
      debugPrint('Erika: get output status failed: $error');
    }
  }

  static Map<String, dynamic> _outputStatusToMap(ErikaOutputStatus status) {
    return <String, dynamic>{
      'requestedMode': status.requestedMode.name,
      'activeEncoding': status.activeEncoding.name,
      'surfaceFormat': status.surfaceFormat.name,
      'nativeDataSpace': status.nativeDataSpace,
      'requestedHeadroom': status.requestedHeadroom,
      'activeHeadroom': status.activeHeadroom,
      'activeHeadroomKnown': status.activeHeadroomKnown,
      'extendedLinearActive': status.extendedLinearActive,
      'fallbackReason': status.fallbackReason.label,
      'fallbackCount': status.fallbackCount,
      'dataSpaceFailures': status.dataSpaceFailures,
      'headroomUpdates': status.headroomUpdates,
      'extendedLinearFrames': status.extendedLinearFrames,
    };
  }

  ErikaUpscalerMode _toNativeUpscalerMode(PlayerUpscalerMode mode) =>
      ErikaUpscalerMode.values.byName(mode.nativeName);

  PlayerUpscalerMode _fromNativeUpscalerMode(ErikaUpscalerMode mode) =>
      PlayerUpscalerMode.values.firstWhere((value) => value.nativeName == mode.name);

  PlayerUpscalerBackendStatus _fromNativeUpscalerBackend(
    ErikaUpscalerBackendStatus status,
  ) => PlayerUpscalerBackendStatus.values.byName(status.name);

  PlayerUpscalerStatus _convertUpscalerStatus(ErikaUpscalerStatus status) {
    return PlayerUpscalerStatus(
      requestedMode: _fromNativeUpscalerMode(status.requestedMode),
      activeBackend: _fromNativeUpscalerBackend(status.activeBackend),
      fallbackCount: status.fallbackCount,
      upscaledFrames: status.upscaledFrames,
      lastEncodeDuration: status.lastEncodeDuration,
      lastGpuDuration: status.lastGpuDuration,
    );
  }

  void _handleEvent(ErikaPlayerEvent event) {
    if (_disposed) {
      return;
    }
    if (event.kind == ErikaEventKind.bufferingChanged) {
      // BufferingChanged is a sparse event: its position field defaults to 0.
      // Freeze the current anchor on entry, then reuse the latest real
      // PositionChanged sample on recovery without extrapolating the wait.
      if (event.buffering) {
        _lastPositionMs = position;
      }
      _lastPositionUpdate = DateTime.now();
      _buffering.value = event.buffering;
    }
    if (event.kind == ErikaEventKind.error) {
      final errorMessage = _formatPlaybackError(event);
      _lastNativeError = errorMessage;
      _mediaInfo = _mediaInfo.copyWith(specificErrorMessage: errorMessage);
      debugPrint(
        '[Erika] playback error '
        'player=${event.playerId} state=${event.state.name} '
        'status=${event.status} error=${event.error ?? '-'} '
        'message=${event.message ?? '-'}',
      );
      PlayerNativeLogTap.observer?.call('erika', identityHashCode(this),
          'error', 'playback', errorMessage);
    }

    final decoder = event.decoder;
    if (event.kind == ErikaEventKind.videoDecoderChanged && decoder != null) {
      final decoderName = switch (decoder.activeBackend) {
        'cuda' => 'CUDA / NVDEC',
        'vaapi' => 'VA-API',
        'videotoolbox' => 'VideoToolbox',
        'd3d11va' => 'D3D11VA',
        'mediacodec' => 'MediaCodec',
        'software' => 'FFmpeg (software)',
        final backend => backend,
      };
      _properties['decoder.video'] = decoderName;
      _properties['video.decoder'] = decoderName;
      _lastDecoderStatus = <String, dynamic>{
        'stage': decoder.stage,
        'requestedBackend': decoder.requestedBackend,
        'previousBackend': decoder.previousBackend,
        'activeBackend': decoder.activeBackend,
        'fallbackCount': decoder.fallbackCount,
        'codec': decoder.codec,
        'pixelFormat': decoder.pixelFormat,
        'lineSizes': decoder.lineSizes,
        'reason': decoder.reason,
      };
      debugPrint(
        '[Erika] video decoder changed '
        'stage=${decoder.stage} requested=${decoder.requestedBackend} '
        'previous=${decoder.previousBackend ?? '-'} '
        'active=${decoder.activeBackend} fallbacks=${decoder.fallbackCount} '
        'codec=${decoder.codec ?? '-'} format=${decoder.pixelFormat ?? '-'} '
        'reason=${decoder.reason ?? '-'}',
      );
      PlayerNativeLogTap.observer?.call(
          'erika',
          identityHashCode(this),
          'event',
          'video_decoder',
          'stage=${decoder.stage} requested=${decoder.requestedBackend} '
              'previous=${decoder.previousBackend ?? '-'} '
              'active=${decoder.activeBackend} '
              'fallbacks=${decoder.fallbackCount} '
              'codec=${decoder.codec ?? '-'} '
              'format=${decoder.pixelFormat ?? '-'} '
              'reason=${decoder.reason ?? '-'}');
    }

    final audio = event.audio;
    if (event.kind == ErikaEventKind.audioOutputChanged && audio != null) {
      _lastAudioOutputStatus = <String, dynamic>{
        'recoveryState': audio.recoveryState,
        'lastErrorCode': audio.lastErrorCode,
        'recoveryAttempts': audio.recoveryAttempts,
        'recoveryCount': audio.recoveryCount,
        'recoveryFailures': audio.recoveryFailures,
        'transitionSequence': audio.transitionSequence,
      };
      debugPrint(
        '[Erika] audio output changed '
        'state=${audio.recoveryState} errorCode=${audio.lastErrorCode} '
        'attempts=${audio.recoveryAttempts} recoveries=${audio.recoveryCount} '
        'failures=${audio.recoveryFailures} '
        'sequence=${audio.transitionSequence}',
      );
      PlayerNativeLogTap.observer?.call(
          'erika',
          identityHashCode(this),
          'event',
          'audio_output',
          'state=${audio.recoveryState} errorCode=${audio.lastErrorCode} '
              'attempts=${audio.recoveryAttempts} '
              'recoveries=${audio.recoveryCount} '
              'failures=${audio.recoveryFailures} '
              'sequence=${audio.transitionSequence}');
    }

    if (event.kind == ErikaEventKind.videoParamsChanged) {
      _lastVideoParams = <String, Object?>{
        'width': event.video.width,
        'height': event.video.height,
        'primaries': event.video.primaries,
        'transfer': event.video.transfer,
      };
      PlayerNativeLogTap.observer?.call(
          'erika',
          identityHashCode(this),
          'event',
          'video_params',
          'width=${event.video.width} height=${event.video.height} '
              'primaries=${event.video.primaries} '
              'transfer=${event.video.transfer}');
    }

    if (event.kind == ErikaEventKind.stateChanged ||
        event.kind == ErikaEventKind.error) {
      switch (event.state) {
        case ErikaPlaybackState.playing:
          _state = PlayerPlaybackState.playing;
          break;
        case ErikaPlaybackState.paused:
        case ErikaPlaybackState.ready:
        case ErikaPlaybackState.opening:
          _state = PlayerPlaybackState.paused;
          break;
        case ErikaPlaybackState.stopped:
        case ErikaPlaybackState.closed:
        case ErikaPlaybackState.idle:
        case ErikaPlaybackState.error:
          _state = PlayerPlaybackState.stopped;
          break;
      }
    }

    if (event.kind == ErikaEventKind.positionChanged &&
        event.position >= Duration.zero) {
      final eventPositionMs = event.position.inMilliseconds;
      final now = DateTime.now();
      final seekTarget = _pendingSeekTargetMs;
      final fenceUntil = _seekFenceUntil;
      if (seekTarget != null &&
          fenceUntil != null &&
          now.isBefore(fenceUntil)) {
        final distance = (eventPositionMs - seekTarget).abs();
        if (distance > 1500) {
          return;
        }
        _pendingSeekTargetMs = null;
        _seekFenceUntil = null;
      } else if (fenceUntil != null && !now.isBefore(fenceUntil)) {
        _pendingSeekTargetMs = null;
        _seekFenceUntil = null;
      }
      _lastPositionMs = eventPositionMs;
      _lastPositionUpdate = now;
    }

    var updatedInfo = _mediaInfo;
    if (event.duration > Duration.zero) {
      updatedInfo = updatedInfo.copyWith(
        duration: event.duration.inMilliseconds,
      );
    }
    // The video's parameters follow its track list; they give the size of
    // tracks that state none, and stand alone only until the list arrives.
    if (event.video.width > 0 && event.video.height > 0) {
      updatedInfo = updatedInfo.copyWith(
        video: _videoTrackInfos.isEmpty
            ? <PlayerVideoStreamInfo>[
                PlayerVideoStreamInfo(
                  codec: PlayerVideoCodecParams(
                    width: event.video.width,
                    height: event.video.height,
                    name: 'Erika Video',
                  ),
                  codecName: 'unknown',
                ),
              ]
            : _videoStreams(event.video.width, event.video.height),
      );
    }
    // Erika emits the full descriptor list (with native ids, titles and the
    // selected flag) on TracksChanged/TrackSelectionChanged. Use it to build
    // mediaInfo so the UI's index-based track selection maps to real ids.
    if (event.trackList.isNotEmpty) {
      final videoInfos = event.trackList
          .where((t) => t.kind == ErikaTrackKind.video)
          .toList(growable: false);
      final audioInfos = event.trackList
          .where((t) => t.kind == ErikaTrackKind.audio)
          .toList(growable: false);
      final subtitleInfos = event.trackList
          .where((t) => t.kind == ErikaTrackKind.subtitle)
          .toList(growable: false);
      _subtitleTrace(
        'event trackList kind=${event.kind} '
        'subtitles=${subtitleInfos.map(_subtitleTrackLabel).join(', ')}',
      );
      _audioTrackInfos = audioInfos;
      _videoTrackInfos = videoInfos;
      _subtitleTrackInfos = subtitleInfos;
      updatedInfo = updatedInfo.copyWith(
        video: videoInfos.isEmpty
            ? null
            : _videoStreams(
                (_lastVideoParams?['width'] as int?) ?? event.video.width,
                (_lastVideoParams?['height'] as int?) ?? event.video.height,
              ),
        audio: <PlayerAudioStreamInfo>[
          for (var i = 0; i < audioInfos.length; i++)
            PlayerAudioStreamInfo(
              codec: PlayerAudioCodecParams(
                name: audioInfos[i].codec ?? 'unknown',
                channels:
                    audioInfos[i].channels > 0 ? audioInfos[i].channels : null,
                sampleRate: audioInfos[i].sampleRate > 0
                    ? audioInfos[i].sampleRate
                    : null,
                bitRate: audioInfos[i].bitRate,
              ),
              title: audioInfos[i].title ?? 'Audio ${i + 1}',
              language: audioInfos[i].language,
              metadata: <String, String>{
                'id': '${audioInfos[i].id}',
                if (audioInfos[i].sampleFormat != null)
                  'sampleFormat': audioInfos[i].sampleFormat!,
              },
              rawRepresentation: 'Erika Audio ${i + 1}',
            ),
        ],
        subtitle: <PlayerSubtitleStreamInfo>[
          for (var i = 0; i < subtitleInfos.length; i++)
            PlayerSubtitleStreamInfo(
              title: subtitleInfos[i].title ?? 'Subtitle ${i + 1}',
              language: subtitleInfos[i].language,
              metadata: <String, String>{'id': '${subtitleInfos[i].id}'},
              rawRepresentation: 'Erika Subtitle ${i + 1}',
            ),
        ],
      );
      _activeAudioTracks = <int>[
        for (var i = 0; i < audioInfos.length; i++)
          if (audioInfos[i].selected) i,
      ];
      _activeSubtitleTracks = <int>[
        for (var i = 0; i < subtitleInfos.length; i++)
          if (subtitleInfos[i].selected) i,
      ];
      _subtitleTrace(
        'event activeSubtitleTracks=$_activeSubtitleTracks '
        'external_track_ids=$_externalSubtitleTrackIds',
      );
    }
    _mediaInfo = updatedInfo;
    if (event.kind == ErikaEventKind.tracksChanged ||
        event.trackList.isNotEmpty ||
        event.kind == ErikaEventKind.error) {
      _finishInitialTracks();
    }
    onSessionEvent?.call(event);
  }

  static String _formatPlaybackError(ErikaPlayerEvent event) {
    final error = event.error?.trim();
    final message = event.message?.trim();
    final details = <String>[
      if (error != null && error.isNotEmpty) error,
      if (message != null && message.isNotEmpty && message != error) message,
      if (event.status != 0) 'status=${event.status}',
    ];
    return details.isEmpty
        ? 'Erika 播放失败（未返回详细原因）'
        : 'Erika 播放失败：${details.join('；')}';
  }

  List<PlayerVideoStreamInfo> _videoStreams(int width, int height) => [
        for (final track in _videoTrackInfos)
          PlayerVideoStreamInfo(
            codec: PlayerVideoCodecParams(
              width: track.width > 0 ? track.width : width,
              height: track.height > 0 ? track.height : height,
              name: _formatErikaVideoCodecParams(track),
              frameRate: track.framesPerSecond,
              bitRate: track.bitRate,
            ),
            codecName: track.codec ?? 'unknown',
          ),
      ];

  static String _formatErikaVideoCodecParams(ErikaTrackInfo track) {
    final parts = <String>[
      if (track.codec != null) 'codec: ${track.codec}',
      if (track.profile != null) 'profile: ${track.profile}',
      if (track.level > 0) 'level: ${track.level}',
      if (track.bitRate != null) 'bitRate: ${track.bitRate}',
      if (track.width > 0 && track.height > 0) '${track.width}x${track.height}',
      if (track.framesPerSecond case final fps?) '${fps}fps',
      if (track.pixelFormat != null) 'format: ${track.pixelFormat}',
    ];
    return parts.isEmpty ? 'Erika Video' : parts.join(', ');
  }

  static Map<String, dynamic> _erikaTrackToDebugMap(ErikaTrackInfo track) {
    return <String, dynamic>{
      'id': track.id,
      'kind': track.kind.name,
      'source': track.source.name,
      'selected': track.selected,
      'canRemove': track.canRemove,
      if (track.title != null) 'title': track.title,
      if (track.language != null) 'language': track.language,
      if (track.codec != null) 'codec': track.codec,
      if (track.width > 0) 'width': track.width,
      if (track.height > 0) 'height': track.height,
      if (track.sampleRate > 0) 'sampleRate': track.sampleRate,
      if (track.channels > 0) 'channels': track.channels,
      if (track.pixelFormat != null) 'pixelFormat': track.pixelFormat,
      if (track.sampleFormat != null) 'sampleFormat': track.sampleFormat,
      if (track.profile != null) 'profile': track.profile,
      if (track.level > 0) 'level': track.level,
      if (track.bitRate != null) 'bitRate': track.bitRate,
      if (track.framesPerSecond case final fps?) 'frameRate': fps,
    };
  }

  static void _subtitleTrace(String message) {
    if (_subtitleTraceEnabled) {
      debugPrint('[nipa-erika-subtitle-trace] $message');
    }
  }

  static String _subtitleTrackLabel(ErikaTrackInfo track) {
    return '{id=${track.id}, source=${track.source.name}, '
        'selected=${track.selected}, canRemove=${track.canRemove}, '
        'title=${track.title}, lang=${track.language}, codec=${track.codec}}';
  }

  static String _describeSubtitlePath(String path) {
    final trimmed = path.trim();
    if (trimmed.isEmpty) {
      return '<empty>';
    }
    try {
      final file = File(trimmed);
      final stat = file.statSync();
      return '$trimmed exists=${stat.type != FileSystemEntityType.notFound} '
          'size=${stat.size} modified=${stat.modified.toIso8601String()}';
    } catch (error) {
      return '$trimmed stat_error=$error';
    }
  }

  void _ensureSupported() {
    if (!_isSupported) {
      throw UnsupportedError(
        'Erika requires a supported platform and a matching native plugin.',
      );
    }
  }
}

/// What Erika's `setSubtitleStyle` takes from the mpv subtitle properties
/// NipaPlay sets, by argument name: colours `#RRGGBB` with `sub-opacity`
/// (0–255) as their alpha, mpv alignment as the ASS numpad, the font only in
/// the custom style (`sub-ass-override=force`, which also pushes the style
/// onto ASS dialogue), as [fontFile] when the fonts folder holds it.
@visibleForTesting
Map<String, Object?> erikaSubtitleStyleFromMpv(Map<String, String> p,
    {String? fontFile}) {
  int? rgb(String? value) => value == null
      ? null
      : int.tryParse(value.replaceFirst('#', ''), radix: 16);
  int? whole(String? value) => value == null ? null : int.tryParse(value);
  double? number(String? value) =>
      value == null ? null : double.tryParse(value);
  bool? yes(String? value) => value == null ? null : value == 'yes';
  final alpha = (whole(p['sub-opacity']) ?? 255).clamp(0, 255);
  final color = rgb(p['sub-color']);
  final border = rgb(p['sub-border-color']);
  final row = switch (p['sub-align-y']) {
    'top' => 6,
    'center' => 3,
    _ => 0,
  };
  final column = switch (p['sub-align-x']) {
    'left' => 1,
    'right' => 3,
    _ => 2,
  };
  final force = p['sub-ass-override'] == 'force';
  final font = force ? p['sub-font'] ?? '' : '';
  final marginX = whole(p['sub-margin-x']);
  return {
    'primaryColorRgba': color == null ? null : (color << 8) | alpha,
    'outlineColorRgba': border == null ? null : (border << 8) | alpha,
    'outlineWidth': number(p['sub-border-size']),
    'shadowDepth': number(p['sub-shadow-offset']),
    'bold': yes(p['sub-bold']),
    'italic': yes(p['sub-italic']),
    'alignment': row + column,
    'marginLeft': marginX,
    'marginRight': marginX,
    'marginVertical': whole(p['sub-margin-y']),
    'fontFamily': fontFile == null ? font : '',
    'fontFilePath': fontFile ?? '',
    'overrideMask': force ? kErikaSubtitleOverrideAll : 0,
  };
}
