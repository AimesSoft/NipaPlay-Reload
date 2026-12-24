import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fvp/mdk.dart' as mdk;
import 'package:nipaplay/player_abstraction/mdk_player_adapter_io.dart';

/// MDK answers each seek through its callback; the test answers by hand.
class _NativePlayer extends Fake implements mdk.Player {
  @override
  int position = 0;
  @override
  String media = 'episode-1.mp4';
  @override
  mdk.MediaStatus mediaStatus = const mdk.MediaStatus(mdk.MediaStatus.loaded);
  bool Function(mdk.MediaStatus, mdk.MediaStatus)? statusCallback;
  final seeks = <int>[];
  final seekFlags = <mdk.SeekFlag>[];
  final answers = <Completer<int>>[];

  @override
  void onMediaStatus(
    bool Function(mdk.MediaStatus, mdk.MediaStatus)? callback, {
    bool reply = false,
  }) {
    statusCallback = callback;
  }

  void emitStatus(int flags) {
    final oldStatus = mediaStatus;
    mediaStatus = mdk.MediaStatus(flags);
    statusCallback?.call(oldStatus, mediaStatus);
  }

  @override
  Future<int> seek({
    required int position,
    mdk.SeekFlag flags = const mdk.SeekFlag(mdk.SeekFlag.defaultFlags),
  }) {
    seeks.add(position);
    seekFlags.add(flags);
    final answer = Completer<int>();
    answers.add(answer);
    return answer.future;
  }

  @override
  Future<void> dispose() async {}
}

const _prepared = mdk.MediaStatus.loaded | mdk.MediaStatus.prepared;

void main() {
  test('a backward frame uses the video PTS even if the audio clock is ahead',
      () async {
    final native = _NativePlayer()..position = 4963;
    final adapter = MdkPlayerAdapter.withPlayer(native);
    final forward = adapter.stepForward();
    expect(native.seeks, [1]);
    expect(native.seekFlags.single.test(mdk.SeekFlag.frame), isTrue);
    expect(native.seekFlags.single.test(mdk.SeekFlag.fromNow), isTrue);
    native.position = 5043;
    native.answers.single.complete(5005);
    expect(await forward, 5005);
    final back = adapter.stepBackward();
    expect(native.seeks.last, 5004);
    expect(native.seekFlags.last.test(mdk.SeekFlag.frame), isFalse);
    expect(native.seekFlags.last.test(mdk.SeekFlag.fromStart), isTrue);
    native.answers.last.complete(4963);
    expect(await back, 4963);
    final again = adapter.stepBackward();
    expect(native.seeks.last, 4962);
    native.answers.last.complete(4921);
    expect(await again, 4921);
    await adapter.disposeAsync();
  });

  test('a different episode cannot inherit a pending or previous frame',
      () async {
    final native = _NativePlayer()..position = 9000;
    final adapter = MdkPlayerAdapter.withPlayer(native);
    final step = adapter.stepBackward();
    adapter.media = 'second.mp4';
    native.position = 0;
    native.answers.single.complete(8960);
    expect(await step, isNull);
    expect(await adapter.stepBackward(), isNull);
    expect(native.seeks, [8999]);
    await adapter.disposeAsync();
  });

  test('stepping waits for a seek in flight and drops superseded frames',
      () async {
    final native = _NativePlayer();
    final adapter = MdkPlayerAdapter.withPlayer(native);
    native.emitStatus(_prepared | mdk.MediaStatus.seeking);
    final step = adapter.stepForward();
    expect(native.seeks, isEmpty);
    native.emitStatus(_prepared);
    await Future<void>.delayed(Duration.zero);
    expect(native.seeks, [1]);
    adapter.seek(position: 8000);
    expect(native.seeks, [1]);
    native.answers.first.complete(6000);
    expect(await step, isNull);
    await Future<void>.delayed(Duration.zero);
    expect(native.seeks, [1, 8000]);
    native.answers.last.complete(8000);
    await adapter.disposeAsync();
  });

  test('dragging during a step keeps the last target and its following step',
      () async {
    final native = _NativePlayer()..position = 5000;
    final adapter = MdkPlayerAdapter.withPlayer(native);
    final old = adapter.stepBackward();
    adapter.seek(position: 7000);
    final stale = adapter.stepForward();
    adapter.seek(position: 9500);
    adapter.seek(position: 10000);
    final next = adapter.stepForward();
    expect(native.seeks, [4999]);
    native.answers.first.complete(4963);
    expect(await old, isNull);
    expect(await stale, isNull);
    await Future<void>.delayed(Duration.zero);
    expect(native.seeks, [4999, 10000]);
    native.answers.last.complete(9968);
    await Future<void>.delayed(Duration.zero);
    expect(native.seeks, [4999, 10000, 1]);
    native.answers.last.complete(10010);
    expect(await next, 10010);
    await adapter.disposeAsync();
  });

  test('manual and resume seeks target the timestamp between keyframes',
      () async {
    final native = _NativePlayer();
    final adapter = MdkPlayerAdapter.withPlayer(native);
    adapter.seek(position: 8000);
    native.answers.single.complete(8000);
    final resume = adapter.seekAndWait(position: 12500);
    await Future<void>.delayed(Duration.zero);
    native.answers.last.complete(12500);
    await resume;
    expect(native.seeks, [8000, 12500]);
    for (final flags in native.seekFlags) {
      expect(flags.test(mdk.SeekFlag.fromStart), isTrue);
      expect(flags.test(mdk.SeekFlag.inCache), isTrue);
      expect(flags.test(mdk.SeekFlag.keyFrame), isFalse);
    }
    await adapter.disposeAsync();
  });

  test('a rejected seek from the previous episode cannot retry on new media',
      () async {
    final native = _NativePlayer();
    final adapter = MdkPlayerAdapter.withPlayer(native);
    native.emitStatus(_prepared | mdk.MediaStatus.seeking);
    final resume = adapter.seekAndWait(position: 8000);
    native.answers.single.complete(-2);
    await Future<void>.delayed(Duration.zero);
    adapter.media = 'episode-2.mp4';
    native.emitStatus(_prepared);
    await resume;
    expect(native.seeks, [8000]);
    await adapter.disposeAsync();
  });

  test('a resume seek MDK cancels for a seek of its own is asked again once '
      'that seek is done', () async {
    final native = _NativePlayer();
    final adapter = MdkPlayerAdapter.withPlayer(native);
    // An active-track change has MDK seeking to the current position.
    native.emitStatus(_prepared | mdk.MediaStatus.seeking);
    var done = false;
    final resume =
        adapter.seekAndWait(position: 453083).then((_) => done = true);
    await Future<void>.delayed(Duration.zero);
    expect(native.seeks, [453083]);

    native.answers[0].complete(-2);
    await Future<void>.delayed(Duration.zero);
    expect(native.seeks, [453083], reason: 'MDK is still seeking');

    native.emitStatus(_prepared);
    await Future<void>.delayed(Duration.zero);
    expect(native.seeks, [453083, 453083]);
    expect(done, isFalse);

    native.answers[1].complete(453083);
    await resume;
    expect(done, isTrue);
  });

  test('a resume seek MDK takes is asked once', () async {
    final native = _NativePlayer();
    final adapter = MdkPlayerAdapter.withPlayer(native);
    final resume = adapter.seekAndWait(position: 120000);
    await Future<void>.delayed(Duration.zero);
    native.answers.single.complete(121500);
    await resume;
    expect(native.seeks, [120000]);
  });

  test('a resume seek is not asked again once another position was asked for',
      () async {
    final native = _NativePlayer();
    final adapter = MdkPlayerAdapter.withPlayer(native);
    final resume = adapter.seekAndWait(position: 300000);
    await Future<void>.delayed(Duration.zero);
    adapter.seek(position: 5000);
    native.answers[0].complete(-2);
    await resume;
    await Future<void>.delayed(Duration.zero);
    expect(native.seeks, [300000, 5000]);
    native.answers.last.complete(5000);
    await adapter.disposeAsync();
  });
}
