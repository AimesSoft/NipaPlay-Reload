import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/player_abstraction/frame_step.dart';

void main() {
  for (final nextFrame in [false, true]) {
    for (final fps in [
      23.976,
      24000 / 1001,
      25.0,
      30000 / 1001,
      50.0,
      60.0,
      120.0
    ]) {
      test('$fps Hz, first frame at or after = $nextFrame, no drift in a burst',
          () {
        var position = 0;
        var picture = 0;
        for (final forward in [true, false]) {
          for (var i = 0; i < 2500; i++) {
            final target = frameStepTarget(
              positionMs: position,
              durationMs: 130000,
              frameRate: fps,
              forward: forward,
              firstFrameAtOrAfter: nextFrame,
            )!;
            picture += forward ? 1 : -1;
            position = target.requestMs;
            final frame = position * fps / 1000;
            final displayed = nextFrame ? frame.ceil() : frame.floor();
            if (displayed != picture ||
                target.pictureMs != (picture * 1000 / fps).round()) {
              fail('expected picture $picture, got $displayed for $target');
            }
          }
        }
      });
    }
  }

  test('never wraps around or requests the end of the file', () {
    for (final nextFrame in [false, true]) {
      for (final forward in [false, true]) {
        expect(
          frameStepTarget(
            positionMs: forward ? 4985 : 0,
            durationMs: 5000,
            frameRate: 60,
            forward: forward,
            firstFrameAtOrAfter: nextFrame,
          ),
          isNull,
        );
      }
    }
  });

  test('invalid or missing frame rates use a finite fallback', () {
    for (final fps in [null, 0.0, -1.0, double.nan, double.infinity]) {
      final target = frameStepTarget(
        positionMs: 0,
        durationMs: 0,
        frameRate: fps,
        forward: true,
        firstFrameAtOrAfter: false,
      );
      expect(target?.pictureMs, 42);
    }
  });
}
