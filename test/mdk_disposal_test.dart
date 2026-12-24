import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:fvp/mdk.dart' as mdk;
import 'package:nipaplay/player_abstraction/mdk_player_adapter_io.dart';
import 'package:nipaplay/player_abstraction/player_enums.dart';

class _NativePlayer extends Fake implements mdk.Player {
  final completion = Completer<void>();
  int disposals = 0;
  final stopped = Completer<void>();
  final mediaCleared = Completer<void>();
  String? requestedMedia;
  mdk.PlaybackState? requestedState;
  bool failStop = false;

  @override
  Future<void> setMediaOffThread(String value) {
    requestedMedia = value;
    return mediaCleared.future;
  }

  @override
  Future<void> setStateOffThread(mdk.PlaybackState value) {
    requestedState = value;
    if (failStop) return Future<void>.error(StateError('stop failed'));
    return stopped.future;
  }

  @override
  String media = '';
  @override
  mdk.MediaStatus mediaStatus = const mdk.MediaStatus(mdk.MediaStatus.loaded);
  bool Function(mdk.MediaStatus, mdk.MediaStatus)? statusCallback;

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
  Future<void> dispose() {
    disposals++;
    return completion.future;
  }
}

void main() {
  test('a failed stop does not poison the next release', () async {
    final native = _NativePlayer()..failStop = true;
    final adapter = MdkPlayerAdapter.withPlayer(native);
    await expectLater(adapter.stopAndWait(clearMedia: true), throwsStateError);
    expect(native.requestedMedia, isNull);
    native.failStop = false;
    native.stopped.complete();
    native.mediaCleared.complete();
    await adapter.stopAndWait(clearMedia: true);
    expect(native.requestedMedia, '');
    native.completion.complete();
    await adapter.disposeAsync();
    expect(native.disposals, 1);
  });

  test('disposal keeps the native handle alive until queued clear finishes',
      () async {
    final native = _NativePlayer();
    final adapter = MdkPlayerAdapter.withPlayer(native);
    final stopping = adapter.stopAndWait(clearMedia: true);
    final disposing = adapter.disposeAsync();
    native.stopped.complete();
    await Future<void>.delayed(Duration.zero);
    expect(native.disposals, 0);
    native.mediaCleared.complete();
    await stopping;
    await Future<void>.delayed(Duration.zero);
    expect(native.disposals, 1);
    native.completion.complete();
    await disposing;
  });

  test('reset waits for native stop and media clear in order', () async {
    final native = _NativePlayer();
    final adapter = MdkPlayerAdapter.withPlayer(native);
    var completed = false;
    final stopping =
        adapter.stopAndWait(clearMedia: true).then((_) => completed = true);
    expect(native.requestedMedia, isNull);
    native.stopped.complete();
    await Future<void>.delayed(Duration.zero);
    expect(native.requestedMedia, '');
    expect(completed, isFalse);
    native.mediaCleared.complete();
    await stopping;
    expect(completed, isTrue);
    native.completion.complete();
    await adapter.disposeAsync();
  });

  test('stopping MDK awaits the native stop without a synchronous state write',
      () async {
    final native = _NativePlayer();
    final adapter = MdkPlayerAdapter.withPlayer(native);
    var completed = false;
    final stopping = adapter.stopAndWait().then((_) => completed = true);
    await Future<void>.delayed(Duration.zero);
    expect(native.requestedState, mdk.PlaybackState.stopped);
    expect(completed, isFalse);
    native.stopped.complete();
    await stopping;
    expect(completed, isTrue);
    native.completion.complete();
    await adapter.disposeAsync();
  });

  test('OHOS MDK status streams forward changes and cancel on teardown',
      () async {
    final source = StreamController<
        ({mdk.MediaStatus oldValue, mdk.MediaStatus newValue})>(sync: true);
    final statuses = <mdk.MediaStatus>[];
    final subscription = listenMdkMediaStatus(source.stream, statuses.add);
    final buffering = const mdk.MediaStatus(mdk.MediaStatus.buffering);
    final buffered = const mdk.MediaStatus(mdk.MediaStatus.buffered);
    source.add((oldValue: buffered, newValue: buffering));
    source.add((oldValue: buffering, newValue: buffered));
    expect(statuses, [buffering, buffered]);
    await subscription!.cancel();
    source.add((oldValue: buffered, newValue: buffering));
    expect(statuses, [buffering, buffered]);
    await source.close();
  });

  test('MDK buffering follows native status and ignores post-dispose events',
      () async {
    final native = _NativePlayer();
    final adapter = MdkPlayerAdapter.withPlayer(native);
    final changes = <bool>[];
    adapter.buffering.addListener(() => changes.add(adapter.buffering.value));

    native.emitStatus(mdk.MediaStatus.loaded | mdk.MediaStatus.buffering);
    native.emitStatus(mdk.MediaStatus.loaded | mdk.MediaStatus.buffering);
    expect(adapter.buffering.value, isTrue);
    native.emitStatus(mdk.MediaStatus.loaded | mdk.MediaStatus.buffered);
    expect(changes, [true, false]);

    final disposal = adapter.disposeAsync();
    expect(() => native.emitStatus(mdk.MediaStatus.buffering), returnsNormally);
    native.completion.complete();
    await disposal;
  });

  test('MDK samples buffering already active when the adapter attaches',
      () async {
    final native = _NativePlayer()
      ..mediaStatus = const mdk.MediaStatus(mdk.MediaStatus.buffering);
    final adapter = MdkPlayerAdapter.withPlayer(native);
    expect(adapter.buffering.value, isTrue);
    adapter.media = 'new-episode.mkv';
    expect(adapter.buffering.value, isFalse);
    native.completion.complete();
    await adapter.disposeAsync();
  });

  test('media changes reuse MDK and teardown waits for the native future once',
      () async {
    final native = _NativePlayer();
    final adapter = MdkPlayerAdapter.withPlayer(native);
    adapter.media = 'episode1.mkv';
    adapter.media = 'episode2.mkv';
    expect(native.media, 'episode2.mkv');
    expect(native.disposals, 0);
    final disposal = adapter.disposeAsync();
    adapter.dispose();
    expect(identical(disposal, adapter.disposeAsync()), isTrue);
    var completed = false;
    disposal.then((_) {
      completed = true;
    });
    await Future<void>.delayed(Duration.zero);
    expect(completed, isFalse);
    native.completion.complete();
    await disposal;
    expect(native.disposals, 1);
    expect(() => adapter.media = 'episode3.mkv', throwsStateError);
  });

  test('a player being torn down answers without reaching the native player',
      () async {
    // fvp deletes the native player on another isolate while the UI keeps
    // building; the fake throws for any member a read or write would reach.
    final native = _NativePlayer();
    final adapter = MdkPlayerAdapter.withPlayer(native);
    final disposal = adapter.disposeAsync();
    expect(adapter.mediaInfo.duration, 0);
    expect(adapter.mediaInfo.video, isNull);
    expect(adapter.position, 0);
    expect(adapter.bufferedPosition, 0);
    expect(adapter.getProperty('video.decoder'), isNull);
    expect(adapter.getDetailedMediaInfo()['duration'], 0);
    expect(adapter.nativeStreamFacts(), isEmpty);
    expect(await adapter.snapshot(), isNull);
    expect(() {
      adapter.seek(position: 1000);
      adapter.state = PlayerPlaybackState.paused;
      adapter.volume = 0.5;
      adapter.playbackRate = 2;
      adapter.activeSubtitleTracks = [1];
      adapter.activeAudioTracks = [0];
      adapter.setProperty('subtitle.font', 'x');
      adapter.setDecoders(PlayerMediaType.video, ['VT']);
      adapter.setBufferRange(minMs: 1);
      adapter.setMedia('next.mkv', PlayerMediaType.video);
    }, returnsNormally);
    await adapter.prepare();
    native.completion.complete();
    await disposal;
    expect(adapter.position, 0);
  });

  test('native errors remain errors on repeated disposal', () async {
    final native = _NativePlayer();
    final adapter = MdkPlayerAdapter.withPlayer(native);
    final result = expectLater(adapter.disposeAsync(), throwsStateError);
    // Teardown first drains any pending native work. Report the fake native
    // failure after dispose has actually attached to that native future.
    await Future<void>.delayed(Duration.zero);
    expect(native.disposals, 1);
    native.completion.completeError(StateError('native release failed'));
    await result;
    await expectLater(adapter.disposeAsync(), throwsStateError);
    expect(native.disposals, 1);
  });
}
