import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:nipaplay/player_abstraction/abstract_player.dart';
import 'package:nipaplay/player_abstraction/player_enums.dart';
import 'package:path/path.dart' as p;

import 'video_frame_image.dart';

final class _PreviewRequest {
  _PreviewRequest(this.bucket);
  final int bucket;
  final result = Completer<String?>();

  void complete(String? value) {
    if (!result.isCompleted) result.complete(value);
  }
}

/// A single video owns the decoder, outstanding requests and cache directory.
/// Only one decode runs at once. Interactive requests take priority over
/// prefetch, and rapid pointer movement replaces the waiting position.
final class TimelinePreviewSession {
  TimelinePreviewSession({
    required this.directory,
    required this.source,
    required this.createPlayer,
  });

  final Directory directory;
  final String source;
  final AbstractPlayer Function() createPlayer;
  AbstractPlayer? _player;
  _PreviewRequest? _running;
  _PreviewRequest? _interactive;
  _PreviewRequest? _prefetch;
  Future<File>? _writing;
  bool _closed = false;

  static int _interval(int totalMs) =>
      (totalMs / 120).round().clamp(5000, 30000);

  static int? bucketFor(Duration time, Duration duration) {
    final total = duration.inMilliseconds;
    if (total <= 0) return null;
    final interval = _interval(total);
    final target = time.inMilliseconds.clamp(0, total - 1);
    return (target ~/ interval) * interval;
  }

  /// Select the same buckets the progress bar can actually request.
  static Iterable<int> prefetchBuckets(Duration duration) sync* {
    final total = duration.inMilliseconds;
    if (total <= 0) return;
    final step = _interval(total);
    final samples = <int>{
      0,
      (total ~/ 4 ~/ step) * step,
      (total ~/ 2 ~/ step) * step,
      ((total - 1) ~/ step) * step,
    };
    yield* samples;
    var remaining = 80 - samples.length;
    for (var i = 0; i < total && remaining > 0; i += step) {
      if (samples.contains(i)) continue;
      yield i;
      remaining--;
    }
  }

  Future<void> prefetch(Duration duration) async {
    for (final bucket in prefetchBuckets(duration)) {
      if (_closed) return;
      await _request(bucket, background: true);
      if (_closed) return;
      await Future<void>.delayed(const Duration(milliseconds: 220));
    }
  }

  Future<String?> at(int bucket) => _request(bucket, background: false);

  Future<String?> _request(int bucket, {required bool background}) {
    if (_closed) return Future.value();
    if (!background && _interactive?.bucket != bucket) {
      _interactive?.complete(null);
      _interactive = null;
    }
    for (final job in [_running, _interactive, _prefetch]) {
      if (job != null && job.bucket == bucket) return job.result.future;
    }
    final job = _PreviewRequest(bucket);
    if (background) {
      _prefetch?.complete(null);
      _prefetch = job;
    } else {
      _interactive = job;
    }
    if (_running == null) unawaited(_drain());
    return job.result.future;
  }

  Future<void> _drain() async {
    while (!_closed) {
      final job = _interactive ?? _prefetch;
      if (job == null) return;
      if (identical(job, _interactive)) {
        _interactive = null;
      } else {
        _prefetch = null;
      }
      _running = job;
      try {
        final path = await _thumbnail(job.bucket);
        job.complete(_closed ? null : path);
      } catch (error) {
        // Reopen on a later request if a transient decoder error occurred.
        _releasePlayer();
        if (!_closed) debugPrint('时间轴预览失败 (${error.runtimeType})');
        job.complete(null);
      } finally {
        _running = null;
      }
    }
  }

  Future<String?> _thumbnail(int bucket) async {
    final file = File(p.join(directory.path, 'thumb_${bucket}ms.jpg'));
    if (await file.exists() && await file.length() > 0) return file.path;
    if (_closed) return null;

    final opening = _player == null;
    final player = _player ??= createPlayer();
    if (opening) {
      player.volume = 0;
      // The primary input uses .media. Attaching a secondary video stream
      // instead can make MDK block in prepare when the URL uses a local proxy.
      player.media = source;
      await player.prepare();
      if (_closed) return null;
      player.state = PlayerPlaybackState.paused;
      await player.updateTexture();
      if (_closed) return null;
    }

    if (player is AsyncSeekPlayer) {
      await (player as AsyncSeekPlayer).seekAndWait(position: bucket);
    } else {
      player.seek(position: bucket);
      await Future<void>.delayed(const Duration(milliseconds: 140));
    }
    if (_closed) return null;
    final video = player.mediaInfo.video;
    final codec = video == null || video.isEmpty ? null : video.first.codec;
    const height = timelinePreviewMaxHeight;
    final width = codec != null && codec.width > 0 && codec.height > 0
        ? (height * codec.width / codec.height).round().clamp(1, 960)
        : 320;

    // The first snapshot may synchronously wait for the texture to render.
    // Give it a frame after the first seek. Subsequent seeks can capture
    // directly, with the preview player paused throughout.
    if (opening) {
      await Future<void>.delayed(const Duration(milliseconds: 45));
      if (_closed) return null;
    }
    for (var attempt = 0; attempt < 2; attempt++) {
      final frame = await player
          .snapshot(width: width, height: height)
          .timeout(const Duration(seconds: 3));
      if (_closed) return null;
      if (frame != null && frame.bytes.isNotEmpty) {
        final data = await compute(
          encodeTimelineThumbnail,
          VideoFrameImageRequest(
            bytes: frame.bytes,
            width: frame.width > 0 ? frame.width : width,
            height: frame.height > 0 ? frame.height : height,
            sourceWidth: codec?.width ?? 0,
            sourceHeight: codec?.height ?? 0,
          ),
          debugLabel: 'timeline-thumbnail',
        );
        if (_closed) return null;
        if (data != null && data.isNotEmpty) {
          await directory.create(recursive: true);
          if (_closed) return null;
          try {
            await (_writing = file.writeAsBytes(data));
          } finally {
            _writing = null;
          }
          return file.path;
        }
      }
      if (attempt == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 60));
        if (_closed) return null;
      }
    }
    return null;
  }

  void _releasePlayer() {
    final player = _player;
    _player = null;
    try {
      player?.dispose();
    } catch (error) {
      debugPrint('释放时间轴预览失败 (${error.runtimeType})');
    }
  }

  void dispose() {
    if (_closed) return;
    _closed = true;
    _running?.complete(null);
    _interactive?.complete(null);
    _prefetch?.complete(null);
    _interactive = null;
    _prefetch = null;
    _releasePlayer();
  }

  Future<void> clear() async {
    dispose();
    try {
      await _writing;
      if (await directory.exists()) await directory.delete(recursive: true);
    } on FileSystemException catch (error) {
      debugPrint('清理时间轴缩略图失败 (${error.runtimeType})');
    }
  }
}
