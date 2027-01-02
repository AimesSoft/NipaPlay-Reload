import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:nipa_harness/nipa_harness.dart';
import 'package:nipaplay/services/windows_tray_state.dart';
import 'package:nipaplay/models/playable_item.dart';
import 'package:nipaplay/danmaku_abstraction/danmaku_kernel_factory.dart';
import 'package:nipaplay/services/file_picker_service.dart';
import 'package:nipaplay/services/intro_skip/skip_segment.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:window_manager/window_manager.dart';

import '../../capabilities/media_models.dart';
import '../../capabilities/player_facts.dart';
import '../../harness_redaction.dart';
import '../../settings/registry.dart';
import '../core/clock.dart';
import '../core/host.dart';
import '../core/session.dart';
import '../kernel/driver.dart';
import '../next_playback.dart';
import '../perf/budget.dart';
import '../../danmaku/service.dart';
import '../danmaku/controller.dart';
import '../danmaku/native_sink.dart';
import '../danmaku/session_port.dart';
import '../danmaku/settings.dart';
import '../subtitles/controller.dart';
import '../subtitles/look.dart';
import '../sources/playback_sources.dart';
import '../sources/resolver.dart';
import '../skip/skip_sources.dart';
import '../track_labels.dart';
import '../features/capture.dart';
import '../features/external_handoff.dart';
import '../features/navigation.dart';
import '../features/timeline_preview.dart';
import '../features/windows.dart';
import '../../ui/player/detached_stage.dart';
import 'session_ports.dart';

/// Makes Next's local operations (window, levels…) for this playback; the
/// runtime supplies it (they are Classic's, told what plays here).
typedef LocalOperationsFactory = Capability Function(SettingsRegistry settings,
    BuildContext Function() context, SessionPlayback playback);

/// [NextPlayback] over Next's own playback layer ([NextPlayerHost]): what
/// the controls over the video, the capabilities and the rest of Next read
/// and drive from P1 on (D5). Nothing here reads the kernel: the session's
/// listenables and its clock only (I3).
///
/// [frame] tells the controls over the video to redraw: when what plays,
/// its transport, the volume, the speed or full screen change, and, only
/// while the controls show, when the clock jumps and once a second as it
/// runs. With the controls hidden nothing over the video is rebuilt.
final class SessionPlayback
    implements NextPlayback, VideoStageHost, StageControlsVisibility {
  SessionPlayback(this.host,
      {LocalOperationsFactory? localOperations,
      NextSourceResolver? sourceResolver,
      this.externalHandoff,
      this.skipSources,
      PlaybackWindows? windows,
      this.hideAfter = const Duration(seconds: 3),
      Future<void> Function(bool enable)? setWakelock})
      : _localOperations = localOperations,
        _setWakelock = setWakelock ?? _defaultWakelock,
        windows = windows ?? PlaybackWindows() {
    _frame = _Frame(this);
    danmaku.addListener(_danmakuChanged);
    unawaited(danmaku.loadSettings());
    sources = PlaybackSources(host, sourceResolver ?? NextSourceResolver());
    sources.addListener(_frame.poke);
    _fullscreen.addListener(_frame.poke);
    _transport.addListener(_keepAwake);
    host.current.addListener(_bind);
    _bind();
    externalHandoff?.addListener(_externalChanged);
    _keepAwake();
    unawaited(_readLevels());
    if (_desktop) {
      _window = _FullscreenWatch(_fullscreen,
          onClose: () => _setAwake(false), onFocus: _keepAwake);
      windowManager.addListener(_window!);
      windowsTrayHidden.addListener(_trayChanged);
    }
  }

  final NextPlayerHost host;
  final Duration hideAfter;
  final LocalOperationsFactory? _localOperations;
  late final PlaybackSources sources;
  final ExternalHandoff? externalHandoff;

  /// What Nipa set and AniSkip knows of the playing file; none in a rig that
  /// has no media store.
  final SessionSkipSources? skipSources;
  final PlaybackWindows windows;
  final capture = PlaybackCapture();
  final preview = TimelinePreview();
  final navigation = const PlaybackNavigation();
  final aspectMode = ValueNotifier(VideoAspectMode.contain);

  double get videoAspect => _session?.media.value?.aspect ?? 16 / 9;

  void _externalChanged() {
    if (externalHandoff?.active == true) {
      _transport.value = const PlaybackTransport(
          status: 'external',
          phase: PlaybackPhase.playing,
          hasVideo: false,
          systemDrawn: false);
    } else {
      _sync();
    }
    _frame.poke();
  }

  static Future<void> _defaultWakelock(bool enable) =>
      WakelockPlus.toggle(enable: enable);

  final Future<void> Function(bool enable) _setWakelock;

  /// The screen stays on while this player plays, whichever kernel draws it,
  /// and is let go on pause, stop, failure and dispose (#1121; Classic's
  /// VideoPlayerState does the same for its own). An external player keeps
  /// the screen on itself.
  bool _awake = false;
  Future<void> _trayChanged() async {
    final session = _session;
    if (!windowsTrayHidden.value ||
        windows.detached ||
        session == null ||
        _transport.value.status == 'external' ||
        !session.transport.value.playIntent) {
      return;
    }
    try {
      await session.setPaused(true, origin: 'gui');
    } catch (error) {
      debugPrint('[NextPlayer] Could not pause on tray close: $error');
    }
  }

  void _keepAwake() {
    final t = _transport.value;
    _setAwake(t.phase == PlaybackPhase.playing && t.status != 'external');
  }

  void _setAwake(bool on) {
    if (on == _awake) return;
    _awake = on;
    // A session without a ScreenSaver service (WSLg, a bare Linux) has no
    // wakelock; that must not interrupt playback.
    unawaited(_setWakelock(on).catchError((Object error) {
      debugPrint('[NextPlayer] wakelock unavailable: $error');
    }));
  }

  static bool get _desktop =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.macOS ||
          defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux);

  PlaybackSession? _session;
  int _generation = 0;
  final _media = ValueNotifier(PlaybackMedia.none);
  final _transport = ValueNotifier(PlaybackTransport.idle);
  final _surface = ValueNotifier<VideoSurface?>(null);
  final _controls = ValueNotifier(false);
  final _fullscreen = ValueNotifier(false);
  final _danmaku = ValueNotifier(0);
  late final _Frame _frame;
  _FullscreenWatch? _window;
  Timer? _hide;
  bool _hovered = false;
  bool _held = false;
  double _volume = 1;
  double _rate = 1;
  Timer? _persistVolume;

  PlaybackSession? get session => _session;

  /// What was asked to play before its session exists: the player shows at
  /// once, with the title, while the source is found (a Mesh device asked,
  /// a server's address resolved). Gone when the session comes, or a moment
  /// after the open failed.
  PendingOpen? get pendingOpen => _pending;
  PendingOpen? _pending;
  Timer? _pendingTimer;

  /// The player opens now, before anything about the source is known.
  void announceOpening({String? title, String? episode}) {
    final s = _session;
    // A video already up stays up while the next one is found.
    if (s != null && !s.phase.value.done) return;
    _pendingTimer?.cancel();
    _pending = PendingOpen(
        title: title ?? _pending?.title, episode: episode ?? _pending?.episode);
    // An open that never makes a session does not hold the screen.
    _pendingTimer = Timer(const Duration(seconds: 60), openingEnded);
    _sync();
    _frame.poke();
  }

  /// The open failed before a session: said for a moment, then left.
  void openingFailed() {
    final pending = _pending;
    if (pending == null) return;
    _pendingTimer?.cancel();
    _pending = PendingOpen(
        title: pending.title, episode: pending.episode, failed: true);
    _sync();
    _frame.poke();
    _pendingTimer = Timer(const Duration(milliseconds: 2400), openingEnded);
  }

  /// No session is coming (backed out, played elsewhere, opened a page).
  void openingEnded() {
    _pendingTimer?.cancel();
    _pendingTimer = null;
    if (_pending == null) return;
    _pending = null;
    _sync();
    _frame.poke();
  }

  /// Back out of what is opening, whether its session exists yet or not.
  Future<void> cancelOpening() async {
    final s = _session;
    if (s != null && !s.phase.value.done) {
      await close(reason: 'user_cancelled_open');
    } else {
      sources.cancelPendingOpen();
    }
    openingEnded();
  }

  final danmaku = SessionDanmakuController();
  SessionDanmakuPort? _danmakuPort;
  Future<bool> Function(String path)? _localDanmakuLoader;
  String? _sidecarSession;

  void _danmakuChanged() {
    _danmaku.value = danmaku.version;
    _frame.poke();
    // The skip segments or the setting may have changed.
    _armSkipEdge();
    // Skipping turned on while a file plays: AniSkip is asked then.
    final enabled = danmaku.settings['player.introSkipEnabled'] == true;
    final turnedOn = enabled && !_introSkipWas;
    _introSkipWas = enabled;
    final s = _session;
    if (turnedOn && s != null && s.phase.value.open && _skipSession == s.id) {
      unawaited(_lookupAniSkip(s));
    }
  }

  bool _introSkipWas = true;
  String? _skipSession;

  /// What AniSkip said for the playing file, or why it was not asked
  /// (`playback.chapters` reports it as `aniskip`).
  JsonMap aniskipFacts = const {'available': false, 'reason': 'not_asked'};

  Future<void> _loadSkipSources(PlaybackSession s) async {
    final sources = skipSources;
    if (sources == null) return;
    try {
      final remembered = await sources.store.read(s.path);
      if (!identical(_session, s) || s.phase.value.done) return;
      if (remembered.isNotEmpty) danmaku.setSkipSegments('agent', remembered);
    } catch (error) {
      debugPrint('[NextSkip] remembered segments: $error');
    }
    await _lookupAniSkip(s);
  }

  Future<void> _lookupAniSkip(PlaybackSession s) async {
    final sources = skipSources;
    if (sources == null) return;
    if (danmaku.settings['player.introSkipEnabled'] != true) {
      aniskipFacts = const {
        'available': false,
        'reason': 'intro_skip_disabled'
      };
      return;
    }
    try {
      final length = s.duration.inMicroseconds / 1e6;
      final outcome = await sources.aniskip
          .lookup(s.path, lengthSeconds: length > 0 ? length : null);
      if (!identical(_session, s) || s.phase.value.done) return;
      aniskipFacts = outcome.facts;
      if (outcome.segments.isNotEmpty) {
        danmaku.setSkipSegments('aniskip', outcome.segments);
      }
    } catch (error) {
      aniskipFacts = {
        'available': false,
        'reason': 'lookup_failed',
        'error': error.toString()
      };
      debugPrint('[NextSkip] AniSkip: $error');
    }
  }

  JsonMap get danmakuRendererFacts {
    final plugin = DanmakuKernelFactory.activePluginRenderer;
    final selected = DanmakuKernelFactory.selectedPluginRendererId;
    // What draws: the player kernel when it composites the comments, else a
    // plugin's renderer chosen in the settings, else the engine chosen.
    final drawing = danmaku.native
        ? 'player_native'
        : plugin?.selectionId ??
            switch (DanmakuKernelFactory.getKernelType()) {
              DanmakuRenderEngine.dfmPlus => 'dfm_plus',
              DanmakuRenderEngine.nipaplayNext => 'nipaplay_next',
              final engine => engine.name,
            };
    return {
      'id': drawing,
      if (danmaku.native) 'kernel': _session?.driver?.kernel.id,
      if (selected != null)
        'pluginRenderer': {
          'selected': selected,
          'drawing': !danmaku.native && plugin != null,
          if (danmaku.native)
            'reason': 'player_native_draws'
          else if (plugin == null)
            'reason': 'plugin_not_enabled_or_not_supported'
          else ...{
            'status': danmaku.pluginRendererStatus,
            if (danmaku.pluginRendererError case final error?) 'error': error,
          },
        },
      ...danmaku.facts(),
    };
  }

  // ---- following the host's session ----

  void _bind() {
    final next = host.current.value;
    if (identical(next, _session)) return;
    final old = _session;
    if (old != null) {
      old.phase.removeListener(_sync);
      old.transport.removeListener(_transportChanged);
      old.media.removeListener(_sync);
      old.surface.removeListener(_sync);
      old.clock.removeListener(_frame.clockChanged);
      old.clock.removeListener(_armSkipEdge);
      old.subtitles.state.removeListener(_frame.poke);
      old.audio.removeListener(_frame.poke);
      old.subtitles.overlay.removeListener(_overlayChanged);
    }
    _session = next;
    if (next != null) {
      _pendingTimer?.cancel();
      _pending = null;
    }
    aniskipFacts = const {'available': false, 'reason': 'not_asked'};
    final driver = next?.driver;
    danmaku.bind(next?.id,
        sink: driver is SessionNativeDanmakuDriver
            ? (driver as SessionNativeDanmakuDriver).danmakuSink
            : null);
    unawaited(preview.reset());
    if (next != null) {
      _generation++;
      next.phase.addListener(_sync);
      next.transport.addListener(_transportChanged);
      next.media.addListener(_sync);
      next.surface.addListener(_sync);
      next.clock.addListener(_frame.clockChanged);
      next.clock.addListener(_armSkipEdge);
      // The menus' ticks follow the choices; the overlay its lines.
      next.subtitles.state.addListener(_frame.poke);
      next.audio.addListener(_frame.poke);
      next.subtitles.overlay.addListener(_overlayChanged);
      unawaited(readSeekStep());
      _show();
    }
    _overlayChanged();
    _sync();
    _armSkipEdge();
  }

  final _subtitleOverlay = ValueNotifier<OverlayFrame?>(null);
  void _overlayChanged() =>
      _subtitleOverlay.value = _session?.subtitles.overlay.value;

  @override
  ValueListenable<OverlayFrame?> get subtitleOverlay => _subtitleOverlay;

  /// What the controls show of the transport, last told.
  (bool, KernelTransport, double, double)? _shownTransport;

  void _transportChanged() => PlayerPerf.span('facade.transport', () {
        final t = _session?.transport.value;
        if (t != null) {
          _volume = t.volume;
          _rate = t.rate;
          // Paused, the controls stay.
          if (!t.playIntent) {
            _hide?.cancel();
            _controls.value = true;
          } else if (_controls.value && _hide == null) {
            _scheduleHide();
          }
        }
        _sync();
        final shown =
            t == null ? null : (t.playIntent, t.observed, t.rate, t.volume);
        if (shown == _shownTransport) return;
        _shownTransport = shown;
        _frame.poke();
      });

  void _sync() => PlayerPerf.span('facade.sync', () {
        final s = _session;
        final phase = s?.phase.value;
        if (phase?.done ?? true) {
          danmaku.fence();
        } else {
          final driver = s?.driver;
          if (driver is SessionNativeDanmakuDriver && !danmaku.native) {
            danmaku.attachNative(
                (driver as SessionNativeDanmakuDriver).danmakuSink);
          }
          danmaku.inputs(
              duration: s?.duration.inMilliseconds ?? 0,
              chapterFacts: s?.media.value?.chapters);
          if (s != null &&
              phase!.open &&
              _skipSession != s.id &&
              skipSources != null) {
            _skipSession = s.id;
            aniskipFacts = const {'available': false, 'reason': 'not_asked'};
            unawaited(_loadSkipSources(s));
          }
          if (s != null &&
              phase!.open &&
              _sidecarSession != s.id &&
              _localDanmakuLoader != null) {
            _sidecarSession = s.id;
            unawaited(_loadSidecar(s.path));
          }
        }
        _surface.value = s?.surface.value;
        _media.value = s == null || phase == SessionPhase.closed
            ? PlaybackMedia.none
            : PlaybackMedia(
                path: s.path,
                generation: _generation,
                requestGeneration: _generation,
                request: s.request,
                durationKnown: s.duration > Duration.zero,
                kernel: s.driver,
              );
        _transport.value = _pending != null && (s == null || phase!.done)
            ? const PlaybackTransport(
                status: 'loading',
                phase: PlaybackPhase.opening,
                hasVideo: false,
                systemDrawn: false)
            : _transportOf(s);
        _frame.sync();
      });

  static PlaybackTransport _transportOf(PlaybackSession? s) {
    final phase = s?.phase.value;
    if (s == null || phase == null) return PlaybackTransport.idle;
    PlaybackTransport t(String status, PlaybackPhase phase, bool video) =>
        PlaybackTransport(
            status: status,
            phase: phase,
            hasVideo: video,
            systemDrawn: s.surface.value is PlatformVideoSurface);
    return switch (phase) {
      SessionPhase.resolving ||
      SessionPhase.starting ||
      SessionPhase.loading ||
      SessionPhase.swapping =>
        t('loading', PlaybackPhase.opening, false),
      SessionPhase.preparing => t('ready', PlaybackPhase.ready, true),
      SessionPhase.active =>
        s.transport.value.observed == KernelTransport.playing
            ? t('playing', PlaybackPhase.playing, true)
            : t('paused', PlaybackPhase.paused, true),
      SessionPhase.failed => t('error', PlaybackPhase.failed, false),
      SessionPhase.closing || SessionPhase.closed => PlaybackTransport.idle,
    };
  }

  // ---- pushed, low frequency ----

  @override
  ValueListenable<PlaybackMedia> get media => _media;
  @override
  ValueListenable<PlaybackTransport> get transport => _transport;
  @override
  ValueListenable<int> get danmakuVersion => _danmaku;
  @override
  Listenable get frame => _frame;
  @override
  ValueListenable<VideoSurface?> get surface => _surface;

  // ---- what the controls show ----

  @override
  bool get hasVideo => _transport.value.hasVideo;
  @override
  bool get showControls => _controls.value;

  @override
  ValueListenable<bool> get controlsShown => _controls;
  @override
  String? get path => _media.value.path;
  @override
  String? get workTitle =>
      _session?.record?.animeName ?? _session?.request.title ?? _pending?.title;
  @override
  String? get episodeTitle =>
      _session?.record?.episodeTitle ??
      _session?.request.episodeTitle ??
      _pending?.episode;
  @override
  Duration get position => _session?.position ?? Duration.zero;
  @override
  Duration get duration => _session?.duration ?? Duration.zero;
  @override
  Duration get buffered => Duration.zero;
  @override
  bool get danmakuVisible => danmaku.visible;
  @override
  bool get fullscreen => _fullscreen.value;
  @override
  double get volume => _session?.transport.value.volume ?? _volume;
  @override
  bool get canPlayNext => sources.canNext;
  @override
  bool get playIntent => _session?.transport.value.playIntent ?? false;
  @override
  bool get offersDanmaku => true;
  @override
  bool get offersSubtitles => _session?.phase.value.open ?? false;
  @override
  bool get offersScreenshot => hasVideo;

  // ---- for capabilities and the rest of Next ----

  @override
  late final SessionPlayerPort port = SessionPlayerPort(this);
  late final SessionControls _controlsPort = SessionControls(this);
  @override
  SessionControls get controls => _controlsPort;
  @override
  SessionControls get inspection => _controlsPort;
  @override
  late final KernelHost kernelHost = SessionKernelHost(this);
  @override
  late final SubtitleTarget subtitleTarget = SessionSubtitleTarget(this);

  @override
  PlaybackDanmakuPort danmakuPort(
          {Future<void> Function(
                  String bindingId, String operation, Object? value)?
              requestChange}) =>
      _danmakuPort ??= SessionDanmakuPort(danmaku, () {
        final s = _session;
        if (s == null || s.phase.value.done) return null;
        return DanmakuPlaybackTarget(s.path, _generation,
            durationMs: s.duration.inMilliseconds);
      }, requestChange: requestChange);

  @override
  set localDanmakuLoader(Future<bool> Function(String path)? loader) {
    _localDanmakuLoader = loader;
    final s = _session;
    if (loader != null && s != null && s.phase.value.open) {
      _sidecarSession = s.id;
      unawaited(_loadSidecar(s.path));
    }
  }

  Future<void> _loadSidecar(String path) async {
    try {
      await _localDanmakuLoader?.call(path);
    } catch (error) {
      debugPrint('[NextDanmaku] sidecar: $error');
    }
  }

  @override
  Capability localOperations(
          SettingsRegistry settings, BuildContext Function() context) =>
      (_localOperations ??
              (throw StateError('No local operations for Next\'s playback.')))(
          settings, context, this);

  @override
  PlaybackSnapshot snapshot() =>
      PlayerPerf.span('session.snapshot', port.snapshot);

  @override
  Future<JsonMap> diagnostics() async => {
        'available': true,
        'layer': 'next_core',
        ...host.facts(),
        'sources': {'autoNext': sources.autoNext},
        'perf': PlayerPerf.read(),
        'danmaku': danmaku.facts(),
      };

  @override
  JsonMap errorContext() {
    final s = _session;
    return {
      'status': _transport.value.status,
      'path': s == null ? null : redactHarnessText(s.path),
      'kernel': KernelId.mdk.id,
      'positionMs': position.inMilliseconds,
    };
  }

  @override
  JsonMap captureFailure() {
    final s = _session;
    final fault = s?.fault.value;
    return {
      'at': DateTime.now().toUtc().toIso8601String(),
      'sessionId': s?.id,
      'path': s == null ? null : redactHarnessText(s.path),
      'kernel': KernelId.mdk.id,
      'stage': fault?.stage,
      'kernelRetryable': fault?.retryable,
      'messages': {
        'player': null,
        'kernel': safePlayerText(fault?.message),
        'media': null,
      },
      '_localPath': PlaybackFailures.localPathOf(s?.path),
    };
  }

  @override
  Future<void> spoilerKeyChanged(String key) async {}

  @override
  void installDebug() {}

  @override
  Future<void> close({required String reason}) async {
    sources.cancelPendingOpen();
    _hide?.cancel();
    if (_fullscreen.value) await _setFullscreen(false);
    await host.close(reason: reason);
    externalHandoff?.clear();
    await windows.returnToMain();
    await preview.reset();
  }

  /// Plays [item] in Next's layer: what playback.open, the library, the
  /// downloads and Classic's own opens (handed over) start with. Completes
  /// once the open plan ended; a failed open shows in the state's error.
  /// What the layer cannot play yet is unavailable, with the reason (D5).
  Future<bool> openItem(PlayableItem item,
      {Duration? start, String? origin}) async {
    final history = item.historyItem;
    final external = externalHandoff;
    if (external != null && external.enabled()) {
      openingEnded();
      await host.close(reason: 'external_handoff');
      await windows.returnToMain();
      try {
        final resume = start ??
            Duration(
                milliseconds: history?.lastPosition ??
                    await host.records.resumeAt(item.videoPath));
        await external.open(item, start: resume);
      } on ProcessException catch (error) {
        throw Failure(FailureCode.unavailable, '外部播放器启动失败：${error.message}',
            details: {'reason': 'external_player_launch_failed'});
      }
      return true;
    }
    external?.clear();
    announceOpening(
        title: item.title ?? history?.animeName,
        episode: item.subtitle ?? history?.episodeTitle);
    try {
      await sources.open(item, start: start, origin: origin ?? commandOrigin());
    } on OpenRefused catch (refused) {
      openingFailed();
      throw Failure(FailureCode.unavailable, refused.message,
          details: {'reason': refused.reason, ...refused.facts});
    } catch (_) {
      openingFailed();
      rethrow;
    }
    return true;
  }

  // ---- the player's own controls ----

  @override
  void togglePlay() {
    _session?.togglePlay(origin: 'gui');
    _show();
  }

  @override
  void seek(Duration position) =>
      unawaited(_session?.seek(position, origin: 'gui'));

  @override
  void toggleDanmaku() =>
      unawaited(danmaku.writeSetting('danmaku.visible', !danmaku.visible));

  @override
  Future<void> toggleFullscreen() => _setFullscreen(!_fullscreen.value);

  Future<void> _setFullscreen(bool on) async {
    if (!_desktop) return;
    final window = windows.nativeWindow;
    if (window != null) {
      await window.setFullscreen(on);
      _fullscreen.value = window.isFullscreen;
      return;
    }
    await windowManager.setFullScreen(on);
    _fullscreen.value = await windowManager.isFullScreen();
    _frame.poke();
  }

  /// Full screen as a window command asks it (window.control).
  Future<void> setFullscreen(bool on) => _setFullscreen(on);

  @override
  Future<void> nextEpisode() => sources.switchEpisode(true);

  @override
  Future<void> setVolume(double value) async {
    final volume = value.clamp(0.0, 1.0);
    _volume = volume;
    await _session?.setVolume(volume, origin: 'gui');
    // Kept as Classic keeps it, once the slider rests.
    _persistVolume?.cancel();
    _persistVolume = Timer(const Duration(milliseconds: 400), () {
      unawaited(SettingsAccess.persist(
          'player_volume',
          () async => (await SharedPreferences.getInstance())
              .setDouble('player_volume', volume)));
    });
  }

  @override
  void hover(bool over) {
    _hovered = over;
    over ? _show() : _scheduleHide();
  }

  @override
  void pointerMoved() => _show();

  void _show() {
    if (!_controls.value) {
      _controls.value = true;
      _frame.poke();
    }
    _scheduleHide();
  }

  void _scheduleHide() {
    _hide?.cancel();
    _hide = null;
    final s = _session;
    // Not while the pointer is on them, a menu is open or it is paused.
    if (_hovered || _held || s == null || !s.transport.value.playIntent) {
      return;
    }
    _hide = Timer(hideAfter, () {
      _hide = null;
      if (_hovered || _held) return;
      if (_controls.value) {
        _controls.value = false;
        _frame.poke();
      }
    });
  }

  @override
  SkipSegmentKind? get skippable => activeSkipSegment?.kind;

  // ---- the Skip button follows the position through the segments ----

  Timer? _skipEdge;
  SkipSegmentKind? _skipPushed;

  /// Tells the controls when the position enters or leaves a skip segment,
  /// whether or not they show: pushed at the edge, by the clock's own
  /// arithmetic (one timer, set to the next edge of the segments; never a
  /// per-frame check). Called again whenever the clock re-anchors (a seek,
  /// play or pause, another rate, a drift), the segments or the setting
  /// change, or the session does.
  void _armSkipEdge() {
    _skipEdge?.cancel();
    _skipEdge = null;
    final kind = skippable;
    if (kind != _skipPushed) {
      _skipPushed = kind;
      _frame.poke();
    }
    final s = _session;
    final clock = s?.clock;
    if (s == null ||
        s.phase.value.done ||
        clock == null ||
        !clock.advancing ||
        danmaku.settings['player.introSkipEnabled'] != true) {
      return;
    }
    final now = clock.now().inMicroseconds / 1e6;
    double? edge;
    for (final segment in danmaku.timeline.segments) {
      for (final at in [segment.startSeconds, segment.endSeconds]) {
        if (at > now && (edge == null || at < edge)) edge = at;
      }
    }
    if (edge == null) return;
    final rate = clock.rate <= 0 ? 1.0 : clock.rate;
    // A little past the edge, so the clock has crossed it when asked.
    final wait =
        Duration(microseconds: ((edge - now) / rate * 1e6).ceil() + 20000);
    _skipEdge = Timer(wait, () {
      _skipEdge = null;
      PlayerPerf.span('facade.skipEdge', _armSkipEdge);
    });
  }

  SkipSegment? get activeSkipSegment {
    if (danmaku.settings['player.introSkipEnabled'] != true) return null;
    final seconds = position.inMicroseconds / 1e6;
    return danmaku.timeline.segments
        .where((s) => s.containsSeconds(seconds))
        .firstOrNull;
  }

  @override
  Future<void> skip() async {
    final segment = activeSkipSegment;
    if (segment != null) await skipTo(segment, origin: 'gui');
  }

  /// To the end of [segment], held inside the length: a seek past the end
  /// makes kernels report EOF (Classic's `skipCurrentSegment` clamps alike).
  Future<void> skipTo(SkipSegment segment, {required String origin}) async {
    var target = segment.end;
    final length = _session?.duration ?? Duration.zero;
    if (length > Duration.zero) {
      final limit = length - const Duration(milliseconds: 500);
      if (target > limit) target = limit.isNegative ? Duration.zero : limit;
    }
    await _session?.seek(target, origin: origin);
  }

  /// Back to where the video was opened from, out of full screen; the
  /// position kept.
  @override
  Future<void> leave() async {
    if (_fullscreen.value) {
      await _setFullscreen(false);
      return;
    }
    await close(reason: 'left');
  }

  @override
  void holdHotkeys() {
    _held = true;
    _hide?.cancel();
    _hide = null;
  }

  @override
  void releaseHotkeys() {
    _held = false;
    _scheduleHide();
  }

  /// Space plays or pauses, ←/→ move by the seek step, Esc leaves full
  /// screen. Not while a menu or the conversation holds the keys, nor
  /// while text is being typed.
  @override
  bool key(KeyEvent event) {
    final s = _session;
    // → let go: a press seeks, a hold's faster speed ends.
    if (event is KeyUpEvent &&
        event.logicalKey == LogicalKeyboardKey.arrowRight &&
        _rightDown) {
      _rightUp();
      return true;
    }
    if (s == null || !hasVideo || _held) return false;
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return false;
    final focus = FocusManager.instance.primaryFocus?.context;
    if (focus != null &&
        (focus.widget is EditableText ||
            focus.findAncestorStateOfType<EditableTextState>() != null)) {
      return false;
    }
    final keys = HardwareKeyboard.instance;
    if (keys.isMetaPressed || keys.isControlPressed || keys.isAltPressed) {
      return false;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.comma || key == LogicalKeyboardKey.period) {
      unawaited(inspection.inspect('playback.navigate', {
        'frameDelta': key == LogicalKeyboardKey.comma ? -1 : 1
      }).catchError((Object error) => <String, Object?>{'error': '$error'}));
      _show();
      return true;
    }
    if (key == LogicalKeyboardKey.keyF && event is KeyDownEvent) {
      unawaited(toggleFullscreen());
      return true;
    }
    if (key == LogicalKeyboardKey.keyM && event is KeyDownEvent) {
      unawaited(setVolume(volume > 0 ? 0 : 1));
      return true;
    }
    if (key == LogicalKeyboardKey.arrowUp ||
        key == LogicalKeyboardKey.arrowDown) {
      unawaited(setVolume(
          volume + (key == LogicalKeyboardKey.arrowUp ? 0.05 : -0.05)));
      _show();
      return true;
    }
    if (key == LogicalKeyboardKey.space && event is KeyDownEvent) {
      togglePlay();
      return true;
    }
    // → held plays faster (Classic's 长按右键倍速) until let go; a press
    // seeks on release.
    if (key == LogicalKeyboardKey.arrowRight) {
      if (event is KeyDownEvent) {
        _rightDown = true;
        _boostTimer?.cancel();
        _boostTimer = Timer(const Duration(milliseconds: 350), _boost);
      }
      return true;
    }
    if (key == LogicalKeyboardKey.arrowLeft) {
      seek(position - _seekStep);
      _show();
      return true;
    }
    if (key == LogicalKeyboardKey.escape && _fullscreen.value) {
      unawaited(_setFullscreen(false));
      return true;
    }
    return false;
  }

  Duration _seekStep = const Duration(seconds: 10);

  bool _rightDown = false;
  Timer? _boostTimer;

  /// The speed before → was held; null while it is not.
  double? _unboosted;

  Future<void> _boost() async {
    _boostTimer = null;
    final s = _session;
    if (!_rightDown || s == null) return;
    final prefs = await SharedPreferences.getInstance();
    final boost = prefs.getDouble('speed_boost_rate') ?? 2.0;
    if (!_rightDown) return;
    _unboosted = rate;
    await s.setRate(boost, origin: 'gui');
    _frame.poke();
  }

  void _rightUp() {
    _rightDown = false;
    _boostTimer?.cancel();
    _boostTimer = null;
    final before = _unboosted;
    _unboosted = null;
    if (before != null) {
      unawaited(_session?.setRate(before, origin: 'gui'));
      _frame.poke();
      return;
    }
    if (_session == null || !hasVideo) return;
    seek(position + _seekStep);
    _show();
  }

  /// Faster while → is held ([_boost]).
  bool get boosted => _unboosted != null;

  /// The shared volume and speed, for what is shown with nothing playing.
  Future<void> _readLevels() async {
    try {
      final levels = await host.levels();
      _volume = levels.volume;
      _rate = levels.rate;
      final prefs = await SharedPreferences.getInstance();
      preview.enabled = prefs.getBool('timeline_preview_enabled') ?? false;
      aspectMode.value = VideoAspectMode.values
              .where((m) => m.name == prefs.getString('video_aspect_mode'))
              .firstOrNull ??
          VideoAspectMode.contain;
    } catch (error) {
      debugPrint('[NextPlayer] levels: $error');
    }
  }

  /// The shared seek step setting, read once a session opens.
  Future<void> readSeekStep() async {
    try {
      final seconds = (await SharedPreferences.getInstance())
          .getDouble('seek_step_seconds');
      if (seconds != null && seconds > 0) {
        _seekStep = Duration(microseconds: (seconds * 1e6).round());
      }
    } catch (error) {
      debugPrint('[NextPlayer] seek step: $error');
    }
  }

  @override
  List<double>? heat() =>
      danmaku.settings['danmaku.showDensityChart'] == true &&
              danmaku.timeline.heat.isNotEmpty
          ? danmaku.timeline.heat
          : null;

  // ---- subtitles and audio, as the menus show and set them ----

  /// Off, the media's own tracks, then the files known to this playback;
  /// the one chosen is ticked (the intent, as the play button shows it).
  @override
  Future<List<SubtitleChoice>> subtitles() async {
    final s = _session;
    if (s == null) return const [SubtitleChoice.off(selected: true)];
    final want = s.subtitles.want;
    return [
      SubtitleChoice.off(selected: want.off),
      for (final t in s.media.value?.subtitles ?? const <TrackFacts>[])
        SubtitleChoice.embedded(
            TrackLabels.of(t.title, t.language, t.index), t.index,
            selected: want == SubtitleWant.embedded(t.index)),
      for (final f in s.subtitles.files)
        SubtitleChoice.file(p.basenameWithoutExtension(f.title), f.path,
            selected: want == SubtitleWant.file(f.path)),
    ];
  }

  /// One subtitle at a time: the person's choice, put on alone and told to
  /// the subtitle library.
  @override
  Future<void> choose(SubtitleChoice choice) async {
    final s = _session;
    if (s == null) return;
    await s.chooseSubtitle(
        choice.path != null
            ? SubtitleWant.file(choice.path!)
            : choice.index >= 0
                ? SubtitleWant.embedded(choice.index)
                : const SubtitleWant.off(),
        origin: 'gui',
        title: choice.label);
  }

  /// A subtitle file the person picks, put on alone and kept in the shared
  /// subtitle list; false when none was picked or it could not be used.
  @override
  Future<bool> addSubtitleFile() async {
    final s = _session;
    if (s == null) return false;
    final file = await FilePickerService().pickSubtitleFile();
    if (file == null || !identical(_session, s)) return false;
    try {
      // In the shared list first: the subtitle library finds the file there
      // when the choice is told to it.
      await SessionControls.rememberSubtitle(s.path, file, active: true);
      final receipt = await s.chooseSubtitle(SubtitleWant.file(file),
          origin: 'gui', title: p.basename(file));
      return receipt.outcome != 'rejected';
    } catch (e) {
      debugPrint('[NextPlayer] subtitle file: $e');
      return false;
    }
  }

  @override
  Future<List<EpisodeChoice>> episodes() async {
    await sources.playlist();
    return [
      for (final (i, episode) in sources.episodes.indexed)
        EpisodeChoice(
            title: episode.title,
            work: episode.subtitle,
            progress: episode.progress,
            current: i == sources.currentIndex,
            source: episode)
    ];
  }

  @override
  Future<void> play(EpisodeChoice episode) async {
    if (episode.source case final source?) await sources.playEpisode(source);
  }

  @override
  double get rate => _session?.transport.value.rate ?? _rate;

  @override
  Future<void> setRate(double rate) async {
    _rate = rate;
    await _session?.setRate(rate, origin: 'gui');
    unawaited(SettingsAccess.persist(
        'playback_rate',
        () async => (await SharedPreferences.getInstance())
            .setDouble('playback_rate', rate)));
  }

  /// The media's audio tracks; the one asked for (or the kernel's first)
  /// ticked.
  @override
  List<AudioChoice> audio() {
    final s = _session;
    final tracks = s?.media.value?.audio ?? const <TrackFacts>[];
    if (s == null || tracks.isEmpty) return const [];
    final on = s.audio.value.want ?? s.audio.value.kernel ?? 0;
    final labels = [
      for (final t in tracks)
        TrackLabels.of(t.title, t.language, t.index, fallback: '音轨')
    ];
    return [
      for (final (i, t) in tracks.indexed)
        AudioChoice(TrackLabels.distinct(labels, i, t.codec), t.index,
            selected: t.index == on),
    ];
  }

  @override
  Future<void> chooseAudio(AudioChoice choice) async {
    if (choice.selected) return;
    await _session?.selectAudio(choice.index, origin: 'gui');
  }

  @override
  bool get canFit => hasVideo;
  @override
  VideoAspectMode get fit => aspectMode.value;
  @override
  Future<void> setFit(VideoAspectMode mode) async {
    aspectMode.value = mode;
    _frame.poke();
    await SettingsAccess.persist(
        'video_aspect_mode',
        () async => (await SharedPreferences.getInstance())
            .setString('video_aspect_mode', mode.name));
  }

  @override
  Future<String?> screenshot() async {
    final s = _session;
    if (s == null) return null;
    final prefs = await SharedPreferences.getInstance();
    String? output;
    if (prefs.getInt('screenshot_save_target') == 0) {
      final extension =
          prefs.getString('screenshot_format') == 'png' ? 'png' : 'jpg';
      final location = await getSaveLocation(
          suggestedName:
              'NipaPlay_${DateTime.now().millisecondsSinceEpoch}.$extension',
          acceptedTypeGroups: [
            XTypeGroup(label: '图片', extensions: [extension])
          ]);
      if (location == null) return null;
      output = location.path;
    }
    return (await controls.capture({
      'kind': 'screenshot',
      if (output != null) 'outputPath': output
    }))['path'] as String;
  }

  @override
  Future<void> open(String path) =>
      launchUrl(Uri.file(path), mode: LaunchMode.externalApplication);
  @override
  bool get canPictureInPicture => hasVideo && PlaybackWindows.supported;
  @override
  Future<void> pictureInPicture(BuildContext context) async {
    await detach();
    await windows.setPictureInPicture(!windows.pictureInPicture, videoAspect);
  }

  Future<void> detach() =>
      windows.detach((_) => NextDetachedPlayer(playback: this), videoAspect);

  Future<void> featureSettingChanged(String key, Object? value) async {
    if (key == 'player.timelinePreviewEnabled') {
      preview.enabled = value == true;
      if (!preview.enabled) await preview.reset();
      _frame.poke();
    } else if (key == 'seek.stepSeconds' && value is num && value > 0) {
      _seekStep = Duration(microseconds: (value * 1e6).round());
    } else if (key == 'player.videoAspectMode' && value is String) {
      aspectMode.value = VideoAspectMode.values.byName(value);
      _frame.poke();
    }
  }

  // While a plugin renderer that has settings of its own (Titan) draws, the
  // opacity and size dials are those settings, as in Classic.
  bool get _titan =>
      !danmaku.native &&
      DanmakuKernelFactory.activePluginRenderer?.usesTitanSettings == true;

  @override
  PlayerDial get danmakuOpacity => _titan
      ? PlayerDial(danmaku.titan.opacity, 0.2, 1, 0.05, DialUnit.percent)
      : PlayerDial(
          danmaku.number('danmaku.opacity'), 0, 1, 0.01, DialUnit.percent);
  @override
  Future<void> setDanmakuOpacity(double value) async {
    if (_titan) {
      danmaku.setTitan(danmaku.titan.copyWith(opacity: value));
    } else {
      await danmaku.writeSetting('danmaku.opacity', value);
    }
  }

  @override
  PlayerDial get danmakuSize => _titan
      ? PlayerDial(danmaku.titan.fontSize, 0.5, 2, 0.05, DialUnit.times)
      : PlayerDial(danmaku.fontSize, 12, 60, 0.5, DialUnit.points);
  @override
  Future<void> setDanmakuSize(double value, {bool done = false}) async {
    if (!_titan) return danmaku.writeSetting('danmaku.fontSize', value);
    danmaku.setTitan(danmaku.titan.copyWith(fontSize: value), commit: done);
  }

  @override
  double get danmakuArea => danmaku.number('danmaku.displayArea');
  @override
  Future<void> setDanmakuArea(double area) =>
      danmaku.writeSetting('danmaku.displayArea', area);
  @override
  bool blocked(DanmakuLane lane) =>
      danmaku.settings[
          'danmaku.block${lane.name[0].toUpperCase()}${lane.name.substring(1)}'] ==
      true;
  @override
  Future<void> block(DanmakuLane lane, bool on) => danmaku.writeSetting(
      'danmaku.block${lane.name[0].toUpperCase()}${lane.name.substring(1)}',
      on);
  @override
  PlayerDial get danmakuOffset =>
      PlayerDial(danmaku.offset, -30, 30, 0.1, DialUnit.seconds);
  @override
  void setDanmakuOffset(double seconds) =>
      unawaited(danmaku.writeSetting('danmaku.manualOffset', seconds));
  // The subtitle on: a file NipaPlay draws over the video keeps its own
  // delay (per file) and size; the kernel's take the player's size, and
  // its delay where the kernel shifts subtitles (MDK does not).

  /// The file of [on] when NipaPlay draws it over the video, not the kernel.
  @override
  String? drawnOver(SubtitleChoice? on) {
    final path = on?.path;
    final s = _session;
    if (path == null || s == null) return null;
    return s.subtitles.rendererOf(path) == SubtitleRenderer.overlay
        ? path
        : null;
  }

  bool get _kernelDelays =>
      _session?.driver?.capabilities.subtitleDelay ?? false;

  /// The registry's subtitle style settings the kernel playing draws its
  /// own subtitles with (`KernelCapabilities.subtitleStyle`).
  Set<String> get kernelSubtitleStyle =>
      _session?.driver?.capabilities.subtitleStyle ?? const {};

  /// Where the file of [on] sits when NipaPlay draws it over the video
  /// (kept per file); null when the kernel draws it.
  OverlayPlacement? overlayPlacement(SubtitleChoice? on) {
    final path = drawnOver(on);
    return path == null ? null : host.placementOf(path);
  }

  /// Where the kernel finds the font library's fonts ('' for none).
  Future<void> setSubtitleFontsDir(String dir) async {
    await host.setSubtitleText('subtitle_font_dir', dir);
    _frame.poke();
  }

  Future<void> setOverlayPlacement(
      SubtitleChoice? on, OverlayPlacement placement) async {
    final path = drawnOver(on);
    if (path == null) return;
    await host.setPlacement(path, placement);
    _frame.poke();
  }

  @override
  bool canDelaySubtitles(SubtitleChoice? on) =>
      on != null && !on.off && (drawnOver(on) != null || _kernelDelays);

  /// Seconds the subtitle comes later (earlier when negative), within the
  /// media's length.
  @override
  PlayerDial subtitleDelay(SubtitleChoice? on) {
    final seconds = duration.inMilliseconds / 1000;
    final limit = seconds > 0 ? seconds : 30.0;
    final overlay = drawnOver(on);
    final value = overlay != null
        ? host.placementOf(overlay).delaySeconds
        : host.look.kernelDelaySeconds;
    return PlayerDial(value.clamp(-limit, limit).toDouble(), -limit, limit,
        SubtitleLook.delayStep, DialUnit.seconds);
  }

  @override
  Future<void> setSubtitleDelay(SubtitleChoice? on, double seconds) async {
    final overlay = drawnOver(on);
    if (overlay != null) {
      await host.setPlacement(
          overlay, host.placementOf(overlay).withDelay(seconds));
    } else if (_kernelDelays) {
      await host.setSubtitleSetting('subtitle_delay_seconds', seconds);
    }
    _frame.poke();
  }

  @override
  bool canScaleSubtitles(SubtitleChoice? on) =>
      on != null &&
      !on.off &&
      (drawnOver(on) != null ||
          (_session?.driver?.capabilities.subtitleScale ?? false));

  @override
  PlayerDial subtitleScale(SubtitleChoice? on) => PlayerDial(
      drawnOver(on) != null ? host.look.overlayScale : host.look.kernelScale,
      SubtitleLook.minScale,
      SubtitleLook.maxScale,
      0.05,
      DialUnit.percent);

  @override
  Future<void> setSubtitleScale(SubtitleChoice? on, double scale) async {
    final value = scale.clamp(SubtitleLook.minScale, SubtitleLook.maxScale);
    await host.setSubtitleSetting(
        drawnOver(on) != null ? 'srt_subtitle_scale' : 'subtitle_scale',
        value.toDouble());
    _frame.poke();
  }

  Future<void> dispose() async {
    _transport.removeListener(_keepAwake);
    _setAwake(false);
    setDanmakuSettingsActive(false);
    danmaku.removeListener(_danmakuChanged);
    danmaku.dispose();
    sources.removeListener(_frame.poke);
    sources.dispose();
    host.current.removeListener(_bind);
    _hide?.cancel();
    _skipEdge?.cancel();
    _boostTimer?.cancel();
    _persistVolume?.cancel();
    windowsTrayHidden.removeListener(_trayChanged);
    if (_window case final watch?) windowManager.removeListener(watch);
    _frame.stop();
    await preview.dispose();
    await windows.shutdown();
    externalHandoff?.removeListener(_externalChanged);
    externalHandoff?.dispose();
  }

  void setDanmakuSettingsActive(bool active) {
    if (active) {
      NextDanmakuSettings.active = danmaku;
    } else if (identical(NextDanmakuSettings.active, danmaku)) {
      NextDanmakuSettings.active = null;
    }
  }
}

/// Tells the controls over the video to redraw (see [SessionPlayback]).
final class _Frame extends ChangeNotifier {
  _Frame(this._owner);
  final SessionPlayback _owner;
  Timer? _tick;
  (Object?, Object?)? _last;

  bool get _shown => _owner._controls.value;

  void poke() {
    _syncTick();
    if (hasListeners) notifyListeners();
  }

  /// What plays or its transport changed.
  void sync() {
    final now = (_owner._media.value, _owner._transport.value);
    if (now == _last) return;
    _last = now;
    poke();
  }

  /// The clock jumped (a seek, play or pause, another speed, a drift):
  /// only what shows needs it.
  void clockChanged() {
    if (!_shown) return;
    poke();
  }

  /// Once a second as the clock runs, while the controls show: at the
  /// clock's own second boundary, so the time reads whole seconds.
  void _syncTick() {
    final clock = _owner._session?.clock;
    final want = _shown && hasListeners && (clock?.advancing ?? false);
    if (!want) {
      _tick?.cancel();
      _tick = null;
      return;
    }
    if (_tick != null) return;
    _schedule(clock!);
  }

  void _schedule(PlaybackClockView clock) {
    final ms = clock.now().inMilliseconds;
    final rate = clock.rate <= 0 ? 1.0 : clock.rate;
    final wait = ((1000 - ms % 1000) / rate).ceil().clamp(16, 1000);
    _tick = Timer(Duration(milliseconds: wait), () {
      _tick = null;
      PlayerPerf.span('facade.tick', () {
        if (hasListeners) notifyListeners();
      });
      _syncTick();
    });
  }

  @override
  void addListener(VoidCallback listener) {
    super.addListener(listener);
    _syncTick();
  }

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    _syncTick();
  }

  void stop() {
    _tick?.cancel();
    _tick = null;
  }
}

/// Full screen as the window says, whoever asked for it; and the window
/// closing (it may only go to the tray while playback goes on: the screen is
/// let go) and coming back (whether it is held is asked again).
final class _FullscreenWatch with WindowListener {
  _FullscreenWatch(this._full, {required this.onClose, required this.onFocus});
  final ValueNotifier<bool> _full;
  final VoidCallback onClose, onFocus;
  @override
  void onWindowEnterFullScreen() => _full.value = true;
  @override
  void onWindowLeaveFullScreen() => _full.value = false;
  @override
  void onWindowClose() => onClose();
  @override
  void onWindowFocus() => onFocus();
}

/// What was asked to play while its session does not exist yet.
final class PendingOpen {
  const PendingOpen({this.title, this.episode, this.failed = false});
  final String? title;
  final String? episode;

  /// The open failed; the player says so for a moment and leaves.
  final bool failed;
}
