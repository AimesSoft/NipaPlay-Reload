import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/player_abstraction/player_abstraction.dart';
import 'package:nipaplay/utils/storage_service.dart';
import 'package:nipaplay/utils/video_player_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _SeekPlayer extends Fake implements AbstractPlayer {
  final frameRequested = Completer<void>();
  final frame = Completer<PlayerFrame?>();

  @override
  Future<PlayerFrame?> snapshot({int width = 0, int height = 0}) {
    frameRequested.complete();
    return frame.future;
  }

  final seeks = <int>[];
  final chapterSeeks = <int>[];
  final steps = <int>[];
  final frames = <Completer<int?>>[];

  Future<int?> _step(int delta) {
    steps.add(delta);
    final result = Completer<int?>();
    frames.add(result);
    return result.future;
  }

  @override
  Future<int?> stepForward() => _step(1);

  @override
  Future<int?> stepBackward() => _step(-1);

  List<PlayerChapter> chapters = const [];
  final stateChanges = <PlayerPlaybackState>[];

  @override
  PlayerPlaybackState get state =>
      stateChanges.lastOrNull ?? PlayerPlaybackState.paused;

  @override
  set state(PlayerPlaybackState next) => stateChanges.add(next);

  @override
  String get media => '';
  @override
  double volume = 1;
  @override
  int get position => seeks.lastOrNull ?? 0;
  @override
  int get bufferedPosition => position;
  @override
  PlayerMediaInfo get mediaInfo =>
      PlayerMediaInfo(duration: 30000, chapters: chapters);

  @override
  Future<void> setChapter(int index) async => chapterSeeks.add(index);

  @override
  void setDecoders(PlayerMediaType type, List<String> decoders) {}

  @override
  void setProperty(String key, String value) {}

  @override
  String? getProperty(String key) => null;

  @override
  void seek({required int position}) => seeks.add(position);

  @override
  Future<void> playDirectly() async => state = PlayerPlaybackState.playing;

  @override
  void dispose() {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _SeekPlayer delegate;
  late VideoPlayerState video;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    delegate = _SeekPlayer();
    video = VideoPlayerState.forSettings(
      Player.withDelegate(delegate),
      initialStatus: PlayerStatus.paused,
      initialDuration: const Duration(seconds: 30),
      initialVideoPath: 'https://media.invalid/episode.mp4',
    );
  });

  test('paused chapter highlighting follows late metadata and precise seeks',
      () async {
    addTearDown(video.dispose);
    video.seekTo(const Duration(seconds: 8));
    expect(video.currentChapter, -1);
    delegate.chapters = const [
      PlayerChapter(index: 0, startMs: 1000, title: 'Opening'),
      PlayerChapter(index: 1, startMs: 6400, title: 'Part 1'),
      PlayerChapter(index: 2, startMs: 13333, title: 'Part 2'),
    ];
    expect(video.currentChapter, 1);
    expect(video.currentChapterTitle, 'Part 1');
    video.seekTo(const Duration(milliseconds: 999));
    expect(video.currentChapter, -1);
    expect(video.currentChapterTitle, isNull);
    await video.seekToChapter(2);
    expect(video.currentChapter, 2);
    expect(delegate.chapterSeeks, [2]);
    final pending = video.seekToChapter(1);
    video.seekTo(const Duration(seconds: 3));
    await pending;
    expect(video.currentChapter, 0);
    expect(delegate.chapterSeeks, [2]);
    expect(video.isPaused, isTrue);
  });

  test('a failed thumbnail capture restores only its own pause', () async {
    delegate.state = PlayerPlaybackState.playing;
    final pending = video.captureVideoFrame();
    await delegate.frameRequested.future.timeout(const Duration(seconds: 2));
    expect(delegate.state, PlayerPlaybackState.paused);
    delegate.frame.completeError(StateError('failed snapshot'));
    expect(await pending, isNull);
    expect(delegate.state, PlayerPlaybackState.playing);
    video.dispose();
  });

  test('a late thumbnail cannot restart stopped playback', () async {
    delegate.state = PlayerPlaybackState.playing;
    final pending = video.captureVideoFrame();
    await delegate.frameRequested.future.timeout(const Duration(seconds: 2));
    final revision = video.timelinePreviewRevision;
    await video.stop();
    expect(video.timelinePreviewRevision, greaterThan(revision));
    expect(video.isTimelinePreviewAvailable, isFalse);
    delegate.frame.complete(
        PlayerFrame(width: 2, height: 2, bytes: Uint8List(16)..fillRange(0, 16, 210)));
    expect(await pending, isNull);
    expect(delegate.state, PlayerPlaybackState.stopped);
    expect(video.currentVideoPath, isNull);
    video.dispose();
  });

  test('a paused capture saves a thumbnail without resuming', () async {
    final temp = await Directory.systemTemp.createTemp('thumbnail-');
    StorageService.debugAppStorageDirectoryOverride = temp;
    addTearDown(() async {
      StorageService.debugAppStorageDirectoryOverride = null;
      await temp.delete(recursive: true);
    });
    delegate.frame.complete(
        PlayerFrame(width: 2, height: 2, bytes: Uint8List(16)..fillRange(0, 16, 210)));
    final thumbnail = await video.captureVideoFrame();
    expect(thumbnail, isNotNull);
    expect(thumbnail, startsWith(temp.path));
    expect(await File(thumbnail!).length(), greaterThan(0));
    expect(delegate.stateChanges, isEmpty);
    video.dispose();
  });

  testWidgets('frame steps arrive in order and anchor both paused clocks',
      (tester) async {
    video.seekTo(const Duration(seconds: 5));
    video.stepForward();
    video.stepForward();
    video.stepBackward();
    await tester.pump();
    expect(delegate.steps, [1]);
    delegate.frames.first.complete(5016);
    await tester.pump();
    expect(video.position.inMilliseconds, 5016);
    expect(video.playbackTimeMs.value, 5016);
    expect(video.progress, closeTo(5016 / 30000, 0.000001));
    expect(delegate.steps, [1, 1]);
    delegate.frames[1].complete(5033);
    await tester.pump();
    expect(delegate.steps, [1, 1, -1]);
    delegate.frames[2].complete(5016);
    await tester.pump(const Duration(milliseconds: 150));
    expect(video.position.inMilliseconds, 5016);
    expect(video.isPaused, isTrue);
    expect(delegate.stateChanges, isEmpty);
    expect(delegate.seeks, [5000]);
    video.dispose();
  });

  testWidgets('a new seek supersedes both running and queued frame steps',
      (tester) async {
    video.stepBackward();
    video.stepForward();
    await tester.pump();
    video.seekTo(const Duration(seconds: 12));
    video.stepForward();
    await tester.pump();
    expect(delegate.steps, [-1, 1]);
    delegate.frames.last.complete(12042);
    await tester.pump();
    delegate.frames.first.complete(4900);
    await tester.pump(const Duration(milliseconds: 150));
    expect(delegate.steps, [-1, 1]);
    expect(video.position.inMilliseconds, 12042);
    expect(video.playbackTimeMs.value, 12042);
    video.dispose();
  });

  testWidgets('resuming cancels the rest of a frame burst', (tester) async {
    video.seekTo(const Duration(seconds: 9));
    video.stepBackward();
    video.stepBackward();
    await tester.pump();
    video.play();
    delegate.frames.first.complete(8958);
    await tester.pump(const Duration(milliseconds: 150));
    expect(delegate.steps, [-1]);
    expect(video.status, PlayerStatus.playing);
    expect(video.playbackTimeMs.value, greaterThanOrEqualTo(9000));
    video.dispose();
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('a rejected or timed out frame does not poison the next step',
      (tester) async {
    video.stepBackward();
    video.stepForward();
    video.stepForward();
    await tester.pump();
    delegate.frames.first.complete(null);
    await tester.pump();
    delegate.frames[1].completeError(TimeoutException('frame'));
    await tester.pump();
    delegate.frames[2].complete(42);
    await tester.pump();
    expect(video.playbackTimeMs.value, 42);
    expect(video.position.inMilliseconds, 42);
    expect(video.isPaused, isTrue);
    video.dispose();
  });

  testWidgets('a late frame cannot update a retired state', (tester) async {
    video.stepForward();
    video.stepForward();
    await tester.pump();
    video.dispose();
    delegate.frames.first.complete(500);
    await tester.pump();
    expect(delegate.steps, [1]);
    expect(video.position, Duration.zero);
  });

  testWidgets('paused seeks update the timeline without starting playback',
      (tester) async {
    video.seekTo(const Duration(seconds: 8));
    await tester.pump(const Duration(milliseconds: 60));
    video.seekTo(const Duration(seconds: 42));
    expect(video.position, const Duration(seconds: 30));
    expect(video.progress, 1);
    expect(video.playbackTimeMs.value, 30000);
    expect(delegate.seeks, [8000, 30000]);
    expect(video.isPaused, isTrue);
    await tester.pump(const Duration(milliseconds: 120));
    expect(delegate.stateChanges, isEmpty);
    video.dispose();
  });

  testWidgets('an immediate play after a paused seek stays playing',
      (tester) async {
    video.seekTo(const Duration(seconds: 12));
    video.play();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 180));
    expect(video.status, PlayerStatus.playing);
    expect(delegate.state, PlayerPlaybackState.playing);
    expect(video.playbackTimeMs.value, greaterThanOrEqualTo(12000));
    video.dispose();
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('closing during a seek does not change the retired player',
      (tester) async {
    video.seekTo(const Duration(seconds: 3));
    video.dispose();
    await tester.pump(const Duration(milliseconds: 150));
    expect(delegate.stateChanges, isEmpty);
  });
}
