import 'package:nipa_harness/nipa_harness.dart';
import 'package:nipaplay/player_abstraction/frame_step.dart';

import '../core/session.dart';
import '../kernel/driver.dart';
import 'kernel_features.dart';

final class PlaybackNavigation {
  const PlaybackNavigation();

  JsonMap chapters(PlaybackSession session) {
    final provided = session.media.value?.chapters;
    final chapters = provided ?? const <ChapterFacts>[];
    final at = session.position.inMilliseconds;
    // Binary search; capabilities and UI never scan a growing chapter list.
    var lo = 0, hi = chapters.length;
    while (lo < hi) {
      final mid = (lo + hi) ~/ 2;
      if (chapters[mid].startMs <= at) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return {
      'sessionId': session.id,
      'items': [for (final c in chapters) c.toJson()],
      'index': lo - 1,
      'source': 'kernel',
      // False: the kernel does not report chapters at all (an empty list
      // with this true is a file without any).
      'kernelProvidesChapters': provided != null,
      'skipSegments': const [],
      'activeSkipKind': null
    };
  }

  Future<JsonMap> navigate(
      PlaybackSession s, JsonMap input, String origin) async {
    if (!s.phase.value.open) {
      throw const Failure(FailureCode.unavailable, 'No open video session.');
    }
    if (input['chapterIndex'] case final int index) {
      final chapters = s.media.value?.chapters ?? const <ChapterFacts>[];
      if (index < 0 || index >= chapters.length) {
        throw const Failure(
            FailureCode.invalidInput, 'Chapter index out of range.');
      }
      final receipt = await s.seek(
          Duration(milliseconds: chapters[index].startMs),
          origin: origin);
      return {
        'commandStatus': receipt.applied ? 'accepted' : receipt.outcome,
        'method': 'chapter',
        'receipt': receipt.toJson()
      };
    }
    if (input['frameDelta'] case final int delta) {
      if (delta != -1 && delta != 1) {
        throw const Failure(
            FailureCode.invalidInput, 'frameDelta must be -1 or +1.');
      }
      final steps = s.frameSteps;
      try {
        return await steps.run(() async {
          final driver = s.driver;
          if (s.transport.value.playIntent ||
              s.transport.value.observed == KernelTransport.playing) {
            await s.setPaused(true, origin: origin);
            steps.live();
          }
          if (s.phase.value.done) throw const KernelFenced();
          if (driver is KernelFrameStep) {
            final outcome = await (driver as KernelFrameStep).stepFrame(delta);
            steps.live();
            if (outcome.landed case final landed?) {
              s.clock.anchor(landed,
                  advancing: false, source: 'native_frame_step');
            }
            return {
              'commandStatus':
                  outcome.result == SeekResult.done ? 'accepted' : 'rejected',
              'method': 'native_frame_step',
              'landedMs': outcome.landed?.inMilliseconds
            };
          }
          // A seek by the reported interval is an estimate for VFR media.
          final timing =
              driver is KernelFrameTiming ? driver as KernelFrameTiming : null;
          final fps =
              s.media.value?.frameRate ?? await timing?.frameRateForStep();
          steps.live();
          if (fps == null || !fps.isFinite || fps <= 0) {
            throw const Failure(
                FailureCode.unavailable, 'The media reports no frame rate.');
          }
          final target = frameStepTarget(
            positionMs: s.position.inMilliseconds,
            durationMs: s.duration.inMilliseconds,
            frameRate: fps,
            forward: delta > 0,
            firstFrameAtOrAfter: timing?.seeksToFirstFrameAtOrAfter ?? false,
            // Paused seeks can report the requested time even after the
            // decoder has presented the next frame within the drift limit.
            pendingSeek: switch (s.clock.source) {
              'kernel_open' || 'seek_target' || 'seek_landed' => true,
              _ => false,
            },
            atPicture: s.clock.source == 'frame_interval_seek',
          );
          const method = 'reported_frame_interval_seek';
          if (target == null) {
            return {'commandStatus': 'rejected', 'method': method, 'fps': fps};
          }
          final receipt = await s.seek(Duration(milliseconds: target.requestMs),
              origin: origin,
              pictureTime: Duration(milliseconds: target.pictureMs));
          steps.live();
          return {
            'commandStatus': receipt.applied ? 'accepted' : receipt.outcome,
            'method': method,
            'fps': fps,
            'receipt': receipt.toJson()
          };
        });
      } on KernelFenced {
        if (s.phase.value.done) rethrow;
        return {'commandStatus': 'superseded'};
      }
    }
    throw const Failure(FailureCode.unavailable,
        'Requested skip segment is not active at this position.');
  }
}
