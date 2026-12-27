import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart' show PlatformException;

import 'package:nipa_harness/nipa_harness.dart';
import 'package:video_player/video_player.dart';
import 'package:nipaplay/player_abstraction/video_player_frame_rate.dart';

import '../core/arbiter.dart';
import '../features/kernel_features.dart';
import 'adapter_driver.dart';
import 'driver.dart';
import 'native.dart';
import 'versions.dart';

/// video_player as a [KernelDriver], on the controller itself: a texture,
/// a state the platform reports through the controller's value, no list of
/// tracks and no choice among them, and no subtitles. It says that plainly
/// ([listsTracks], [UnsupportedError]) rather than making the facts up.
///
/// The controller's disposal is awaited: the instance is gone when
/// [release] completes.
/// Containers AVFoundation does not open; video_player on macOS and iOS
/// plays what it plays.
const _avFoundationCannot = {'mkv', 'webm', 'avi', 'flv', 'wmv', 'rmvb', 'ogv'};

final class VideoPlayerDriver extends AdapterDriver
    implements StateNative, KernelFrameTiming {
  factory VideoPlayerDriver(KernelLease lease, KernelConfig config) {
    requireLease(lease, 'video_player');
    return VideoPlayerDriver._(config);
  }

  VideoPlayerDriver._(super.config);

  VideoPlayerController? _controller;
  bool _completed = false;
  Future<double?>? _frameRate;

  @override
  bool get seeksToFirstFrameAtOrAfter => false;

  @override
  Future<double?> frameRateForStep() {
    final controller = _controller;
    if (controller == null || fenced) return Future.value();
    return _frameRate ??= videoPlayerFrameRate(controller);
  }

  @override
  KernelId get kernel => KernelId.videoPlayer;
  @override
  KernelNative get native => this;
  @override
  final KernelCapabilities capabilities = const KernelCapabilities(
    transportEvents: true,
    seekConfirm: true,
    bufferingTelemetry: true,
    endEvent: true,
    openAtPosition: false,
  );
  @override
  bool get listsTracks => false;

  double _volume = 1;
  double _speed = 1;

  /// While a frame is made to go up on a paused picture, what the
  /// controller says of playing is not told (it is no transport change).
  bool _flashing = false;
  Completer<void>? _moved;

  void _changed() {
    final controller = _controller;
    if (fenced || controller == null) return;
    final value = controller.value;
    if (value.hasError) {
      failed(value.errorDescription ?? 'video_player reported an error.');
      return;
    }
    if (_flashing) {
      final waiter = _moved;
      if (waiter != null && !waiter.isCompleted && value.isPlaying) {
        waiter.complete();
      }
      return;
    }
    transportChanged(
        value.isPlaying ? KernelTransport.playing : KernelTransport.paused);
    positionChanged(value.position);
    bufferingChanged(value.isBuffering);
    if (value.isCompleted && !_completed) {
      _completed = true;
      ended();
    } else if (!value.isCompleted) {
      _completed = false;
    }
  }

  // ---- the kernel's part ----

  @override
  void applyVolume(double volume) {
    _volume = volume.clamp(0.0, 1.0);
    _controller?.setVolume(_volume);
  }

  @override
  void applyRate(double rate) {
    _speed = rate;
    _controller?.setPlaybackSpeed(rate);
  }

  @override
  Future<void> configure() async {}

  @override
  Future<Duration> openMedia(ResolvedSource source, Duration start) async {
    final uri = Uri.tryParse(source.uri);
    final controller = _controller = uri != null &&
            uri.hasScheme &&
            uri.scheme != 'file' &&
            uri.scheme.length > 1
        ? VideoPlayerController.networkUrl(uri)
        : VideoPlayerController.file(File(uri != null && uri.scheme == 'file'
            ? uri.toFilePath()
            : source.uri));
    try {
      await controller.initialize();
    } catch (error) {
      // AVFoundation says "cannot open" and no more; when the file is of a
      // container it does not play, that is the reason.
      final name = source.uri.split('?').first;
      final dot = name.lastIndexOf('.');
      final container = dot < 0 ? '' : name.substring(dot + 1).toLowerCase();
      final unsupported = !kIsWeb &&
          (Platform.isMacOS || Platform.isIOS) &&
          _avFoundationCannot.contains(container);
      final said = error is PlatformException
          ? (error.message ?? error.code)
          : error.toString();
      throw KernelOpenFailure(
          'media_open',
          unsupported
              ? 'video_player cannot play the .$container container on this platform (AVFoundation does not open it): $said'
              : 'video_player could not open the media: $said');
    }
    queue.live();
    await controller.setVolume(_volume);
    await controller.setPlaybackSpeed(_speed);
    queue.live();
    if (start > Duration.zero) {
      await controller.seekTo(start);
      queue.live();
    }
    controller.addListener(_changed);
    return await controller.position ?? start;
  }

  @override
  Future<void> seekMedia(Duration target, {required bool exact}) async {
    _completed = false;
    await _controller?.seekTo(target);
  }

  @override
  Future<void> pauseMedia(bool paused) async {
    final controller = _controller;
    if (controller == null) return;
    await (paused ? controller.pause() : controller.play());
  }

  @override
  Future<Duration?> readPosition() async => _controller?.position;

  @override
  MediaFacts readMedia() {
    final value = _controller!.value;
    return MediaFacts(
      duration: value.duration,
      width: value.size.width.round(),
      height: value.size.height.round(),
    );
  }

  @override
  Future<void> showPicture(MediaFacts media) async {
    // video_player's own view of its controller: the platform decides what
    // the picture is made of (a texture, a platform view).
    picture = WidgetSurface(VideoPlayer(_controller!),
        width: media.width, height: media.height);
  }

  // ---- tracks: video_player lists none and draws no subtitle ----

  @override
  Future<KernelTracks> planOpened(
          KernelTrackPlan plan, MediaFacts media) async =>
      KernelTracks(
          audio: plan.audio,
          subtitle: KernelSubtitle.none,
          // It cannot select an audio track; it draws no subtitle, which is
          // what none is.
          audioConfirmed: plan.audio == null,
          subtitleConfirmed: !plan.subtitle.drawn,
          basis: 'unsupported');

  @override
  Future<TrackReport> switchAudio(int index) =>
      throw UnsupportedError('video_player lists and selects no audio tracks.');

  @override
  Future<TrackReport> switchSubtitle(KernelSubtitle subtitle, Duration? probe) {
    if (!subtitle.drawn) {
      return Future.value((confirmed: true, basis: 'unsupported'));
    }
    throw UnsupportedError('video_player draws no subtitles.');
  }

  @override
  Future<void> applySubtitleProperties(Map<String, String> properties) async {}

  /// The platform draws a frame only while the media plays: a paused
  /// picture is made by playing it, silent, for as long as the platform
  /// takes to put a frame out, then pausing and putting the position back
  /// to where it was.
  @override
  Future<void> showFrame() async {
    final controller = _controller;
    if (controller == null || observed == KernelTransport.playing) return;
    final at = controller.value.position;
    _flashing = true;
    final moved = _moved = Completer<void>();
    try {
      await controller.setVolume(0);
      await controller.play();
      queue.live();
      await moved.future
          .timeout(const Duration(milliseconds: 400), onTimeout: () {});
      await Future<void>.delayed(const Duration(milliseconds: 60));
      queue.live();
      await controller.pause();
      await controller.seekTo(at);
    } finally {
      _moved = null;
      _flashing = false;
      if (!fenced) await controller.setVolume(_volume);
    }
  }

  // ---- StateNative: what the controller says, by name ----

  @override
  List<String> get names => const [
        'position',
        'duration',
        'size',
        'isPlaying',
        'isBuffering',
        'isCompleted',
        'volume',
        'playbackSpeed',
        'bufferedAheadMs',
        'hasError',
        'errorDescription',
      ];

  @override
  Future<Object?> version() => queue.run(() async => videoPlayerVersions());

  @override
  Future<Map<String, NativeRead>> read(List<String> asked) =>
      queue.run(() async {
        final value = _controller?.value;
        String? state(String name) => switch (name) {
              'position' => '${value?.position.inMilliseconds}',
              'duration' => '${value?.duration.inMilliseconds}',
              'size' =>
                '${value?.size.width.round()}x${value?.size.height.round()}',
              'isPlaying' => '${value?.isPlaying}',
              'isBuffering' => '${value?.isBuffering}',
              'isCompleted' => '${value?.isCompleted}',
              'volume' => '$_volume',
              'playbackSpeed' => '$_speed',
              'bufferedAheadMs' => '${_bufferedAhead()}',
              'hasError' => '${value?.hasError}',
              'errorDescription' => value?.errorDescription,
              _ => null,
            };
        return {
          for (final name in asked)
            name: names.contains(name)
                ? (value: state(name), error: null)
                : (
                    value: null,
                    error: 'video_player reports no state named $name.'
                  )
        };
      });

  @override
  Future<JsonMap> kernelFacts() async => {
        'version': videoPlayerVersions(),
        'decoders': {
          'video': null,
          'audio': null,
          'requested': config.videoDecoders
        },
        'bufferedAheadMs': _bufferedAhead(),
      };

  int? _bufferedAhead() {
    final value = _controller?.value;
    if (value == null || value.buffered.isEmpty) return null;
    final end = value.buffered
        .map((range) => range.end)
        .reduce((a, b) => a > b ? a : b);
    return (end - value.position).inMilliseconds;
  }

  @override
  Future<void> disposeKernel() async {
    final controller = _controller;
    _controller = null;
    if (controller == null) return;
    controller.removeListener(_changed);
    await controller.dispose();
  }
}
