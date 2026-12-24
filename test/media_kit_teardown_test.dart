import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:nipaplay/player_abstraction/media_kit_player_adapter.dart';
import 'package:nipaplay/player_abstraction/player_abstraction.dart' as classic;
import 'package:nipaplay/utils/video_player_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The mpv side of the player: records every read and write that reaches it.
class _Native extends Fake implements NativePlayer {
  final calls = <String>[];
  final properties = <String, String>{};
  Completer<String>? pending;
  final commands = <List<String>>[];
  Future<void> Function(String)? observer;
  @override
  Future<void> observeProperty(String name, Future<void> Function(String) listener,
      {bool waitForInitialization = true}) async {
    expect(name, 'seeking');
    observer = listener;
  }

  @override
  Future<void> unobserveProperty(String name,
      {bool waitForInitialization = true}) async {
    expect(name, 'seeking');
    observer = null;
  }

  @override
  Future<void> command(List<String> command,
      {bool waitForInitialization = true}) async {
    commands.add(command);
  }

  @override
  Future<String> getProperty(
    String property, {
    bool waitForInitialization = true,
  }) async {
    calls.add('get $property');
    final blocked = pending;
    if (blocked != null) {
      pending = null;
      return blocked.future;
    }
    return properties[property] ?? '0';
  }

  @override
  Future<void> setProperty(
    String property,
    String value, {
    bool waitForInitialization = true,
  }) async {
    calls.add('set $property');
  }
}

class _Streams extends Fake implements PlayerStream {
  final positions = StreamController<Duration>.broadcast(sync: true);
  final durations = StreamController<Duration>.broadcast(sync: true);
  final playback = StreamController<bool>.broadcast(sync: true);
  final trackLists = StreamController<Tracks>.broadcast(sync: true);
  final activeTracks = StreamController<Track>.broadcast(sync: true);

  @override
  Stream<Duration> get duration => durations.stream;
  @override
  Stream<Tracks> get tracks => trackLists.stream;
  @override
  Stream<bool> get buffering => const Stream.empty();
  @override
  Stream<bool> get playing => playback.stream;
  @override
  Stream<VideoParams> get videoParams => const Stream.empty();
  @override
  Stream<Duration> get position => positions.stream;
  @override
  Stream<Track> get track => activeTracks.stream;
  @override
  Stream<String> get error => const Stream.empty();
  @override
  Stream<PlayerLog> get log => const Stream.empty();
}

class _Player extends Fake implements Player {
  _Player(this.platform);

  @override
  PlatformPlayer? platform;
  final _Streams events = _Streams();
  final teardown = Completer<void>();
  final stopped = Completer<void>();
  int stops = 0;
  final seeked = Completer<void>();
  Duration? lastSeek;
  int opens = 0;
  final subtitleChoices = <String>[];
  final audioChoices = <String>[];
  Completer<void>? pendingAudio;
  @override
  Future<void> setAudioTrack(AudioTrack track) {
    audioChoices.add(track.id);
    final wait = pendingAudio;
    pendingAudio = null;
    return wait?.future ?? Future.value();
  }

  @override
  Future<void> setSubtitleTrack(SubtitleTrack track) async {
    subtitleChoices.add(track.id);
  }

  @override
  PlayerState state = const PlayerState();
  @override
  PlayerStream get stream => events;

  @override
  Future<void> open(Playable playable, {bool play = true}) async {
    opens++;
  }

  @override
  Future<void> stop() {
    stops++;
    return stopped.future;
  }

  @override
  Future<void> seek(Duration duration) {
    lastSeek = duration;
    return seeked.future;
  }

  @override
  Future<void> dispose() => teardown.future;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('paused mpv frame steps', () {
    late _Native native;
    late _Player player;
    late MediaKitPlayerAdapter adapter;

    void report(int ms) {
      final at = Duration(milliseconds: ms);
      player.state = player.state.copyWith(position: at);
      player.events.positions.add(at);
    }

    setUp(() {
      native = _Native();
      player = _Player(native);
      adapter = MediaKitPlayerAdapter.withPlayer(player);
      adapter.media = 'frames.mp4';
      report(5000);
    });

    tearDown(() async {
      player.teardown.complete();
      await adapter.disposeAsync();
    });

    test('a backward step waits for a changed sample and retimes interpolation',
        () async {
      var settled = false;
      final back = adapter.stepBackward().whenComplete(() => settled = true);
      report(5000);
      report(5001);
      await Future<void>.delayed(Duration.zero);
      expect(settled, isFalse);
      report(4983);
      expect(await back, 4983);
      expect(adapter.position, 4983);
      expect(player.lastSeek, isNull);
      final forward = adapter.stepForward();
      report(5000);
      expect(await forward, 5000);
      expect(native.commands, [
        ['frame-back-step'],
        ['frame-step'],
      ]);
    });

    test('seeking to another time cancels a step without pending samples',
        () async {
      final back = adapter.stepBackward();
      final seek = adapter.seekAndWait(position: 9000);
      player.seeked.complete();
      await seek;
      expect(await back, isNull);
      expect(adapter.position, 9000);
      expect(player.lastSeek, const Duration(seconds: 9));
    });

    test('a frame immediately after a seek waits for that seek to arrive',
        () async {
      final seek = adapter.seekAndWait(position: 8400);
      final frame = adapter.stepForward();
      player.seeked.complete();
      await seek;
      report(5010);
      await Future<void>.delayed(Duration.zero);
      expect(native.commands, isEmpty);
      report(8425);
      await Future<void>.delayed(Duration.zero);
      expect(native.commands, [
        ['frame-step']
      ]);
      report(8466);
      expect(await frame, 8466);
      expect(adapter.position, 8466);
    });

    test('mpv can report the requested time before decoding the frame',
        () async {
      player.seeked.complete();
      native.properties['seeking'] = 'yes';
      await adapter.seekAndWait(position: 5000);
      final frame = adapter.stepForward();
      report(5000);
      await Future<void>.delayed(Duration.zero);
      expect(native.commands, isEmpty);
      await native.observer!('yes');
      expect(native.commands, isEmpty);
      native.properties['time-pos'] = '5.005000';
      await native.observer!('no');
      await Future<void>.delayed(Duration.zero);
      expect(native.observer, isNull);
      expect(native.commands, [
        ['frame-step']
      ]);
      report(5005);
      report(5046);
      expect(await frame, 5046);
      expect(adapter.position, 5046);
    });

    test('a superseded frame detaches its native seek observer', () async {
      player.seeked.complete();
      native.properties['seeking'] = 'yes';
      await adapter.seekAndWait(position: 8400);
      final frame = adapter.stepForward();
      report(8400);
      await Future<void>.delayed(Duration.zero);
      expect(native.observer, isNotNull);
      await adapter.seekAndWait(position: 2000);
      expect(await frame, isNull);
      expect(native.observer, isNull);
      expect(native.commands, isEmpty);
    });

    test('another seek during that wait drops the pending frame', () async {
      player.seeked.complete();
      await adapter.seekAndWait(position: 8400);
      final frame = adapter.stepForward();
      await adapter.seekAndWait(position: 2000);
      report(2040);
      expect(await frame, isNull);
      expect(native.commands, isEmpty);
    });

    test('a late sample never completes the previous episode', () async {
      final forward = adapter.stepForward();
      adapter.media = 'new.mkv';
      report(5042);
      expect(await forward, isNull);
    });

    test('cannot seek before the first frame', () async {
      report(0);
      expect(await adapter.stepBackward(), isNull);
      expect(native.commands, isEmpty);
    });
  });

  group('音轨选择', () {
    late _Player player;
    late MediaKitPlayerAdapter adapter;
    late classic.Player root;
    const english = AudioTrack('3', 'english', 'eng');
    const chinese = AudioTrack('6', '中文', 'zho', isExternal: true);
    const japanese = AudioTrack('7', '日本語', 'jpn', isExternal: true);

    void publish(List<AudioTrack> audio) {
      final tracks = Tracks(audio: audio);
      player.state = player.state.copyWith(tracks: tracks);
      player.events.trackLists.add(tracks);
    }

    setUp(() async {
      player = _Player(_Native());
      adapter = MediaKitPlayerAdapter.withPlayer(player);
      root = classic.Player.withDelegate(adapter);
      adapter.media = 'episode.mkv';
      publish([english, chinese, japanese]);
      await Future<void>.delayed(Duration.zero);
    });

    tearDown(() async {
      player.teardown.complete();
      await adapter.disposeAsync();
    });

    test('用内核 ID 保留选择，列表顺序变化后更新菜单', () async {
      await root.selectAudioTrack(1);
      expect(player.audioChoices.last, '6');
      expect(adapter.activeAudioTracks, [1]);
      var changes = 0;
      adapter.audioTrackChanges.addListener(() => changes++);
      publish([chinese, japanese, english]);
      expect(adapter.activeAudioTracks, [0]);
      expect(player.audioChoices.last, '6');
      expect(changes, 1);
      publish([chinese, japanese, english]);
      expect(changes, 1);
      player.events.activeTracks.add(const Track(audio: japanese));
      expect(adapter.activeAudioTracks, [1]);
      expect(changes, 2);
    });

    test('内核拒绝切换时保留当前音轨并向调用者报告错误', () async {
      final wait = player.pendingAudio = Completer<void>();
      final pending = root.selectAudioTrack(1);
      expect(adapter.activeAudioTracks, [0]);
      wait.completeError(StateError('rejected'));
      await expectLater(pending, throwsStateError);
      expect(adapter.activeAudioTracks, [0]);
    });

    for (final change in ['switch', 'select', 'stop']) {
      test('迟到的选择结果不覆盖 $change', () async {
        final wait = player.pendingAudio = Completer<void>();
        final pending = root.selectAudioTrack(1);
        switch (change) {
          case 'switch':
            adapter.media = 'new.mkv';
          case 'select':
            await root.selectAudioTrack(2);
          case 'stop':
            player.stopped.complete();
            await adapter.stopAndWait();
        }
        wait.complete();
        expect(await pending, isFalse);
        expect(adapter.activeAudioTracks, isNot(contains(1)));
        if (change == 'select') expect(adapter.activeAudioTracks, [2]);
      });
    }
  });

  test('预加载音轨在当前媒体就绪后立即挂载一次，清除或切集不会误加载', () async {
    final native = _Native();
    final player = _Player(native);
    final adapter = MediaKitPlayerAdapter.withPlayer(player);
    addTearDown(() {
      player.teardown.complete();
      return adapter.disposeAsync();
    });
    adapter.setMedia('old.mka', classic.PlayerMediaType.audio);
    adapter.media = 'a.mkv';
    adapter.media = 'b.mkv';
    player.events.durations.add(const Duration(seconds: 30));
    await Future<void>.delayed(Duration.zero);
    expect(native.commands, isEmpty);
    adapter.setMedia('cancel.mka', classic.PlayerMediaType.audio);
    adapter.media = 'c.mkv';
    adapter.setMedia('', classic.PlayerMediaType.audio);
    player.events.durations.add(const Duration(seconds: 29));
    await Future<void>.delayed(Duration.zero);
    expect(native.commands, isEmpty);
    adapter.setMedia('current.mka', classic.PlayerMediaType.audio);
    adapter.media = 'd.mkv';
    await Future<void>.delayed(Duration.zero);
    expect(native.commands, isEmpty);
    player.events.durations.add(const Duration(seconds: 28));
    player.events.durations.add(const Duration(seconds: 27));
    await Future<void>.delayed(Duration.zero);
    expect(native.commands, [
      ['audio-add', 'current.mka', 'auto']
    ]);
  });

  test('a stream metadata update never reactivates manually disabled subtitles', () async {
    final player = _Player(_Native());
    final adapter = MediaKitPlayerAdapter.withPlayer(player);
    addTearDown(() {
      player.teardown.complete();
      return adapter.disposeAsync();
    });
    const tracks = Tracks(subtitle: [
      SubtitleTrack('1', 'English description', 'eng'),
      SubtitleTrack('2', '中文', 'chi'),
    ]);
    adapter.media = 'a.mkv';
    player.state = player.state.copyWith(tracks: tracks);
    player.events.trackLists.add(tracks);
    expect(player.subtitleChoices, ['2']);
    adapter.activeSubtitleTracks = [];
    player.events.trackLists.add(tracks);
    expect(player.subtitleChoices, ['2', 'no']);
    adapter.media = 'b.mkv';
    player.events.trackLists.add(tracks);
    expect(player.subtitleChoices, ['2', 'no', '2']);
  });

  test('demuxed dimensions are available before the first rendered frame',
      () async {
    final native = _Player(_Native());
    final adapter = MediaKitPlayerAdapter.withPlayer(native);
    addTearDown(() {
      native.teardown.complete();
      return adapter.disposeAsync();
    });
    adapter.media = 'wide.mkv';
    native.events.trackLists.add(const Tracks(video: [
      VideoTrack('1', 'Wide', null, codec: 'h264', w: 1280, h: 544),
    ]));
    final track = adapter.mediaInfo.video!.single;
    expect(track.codec.width, 1280);
    expect(track.codec.height, 544);
    expect(adapter.isMediaReady, isTrue);
  });

  test('zero duration during open cannot consume the chapter lookup', () async {
    final native = _Native();
    final player = _Player(native);
    final adapter = MediaKitPlayerAdapter.withPlayer(player);
    addTearDown(() {
      player.teardown.complete();
      return adapter.disposeAsync();
    });
    adapter.media = 'chaptered.mkv';
    player.events.durations.add(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(native.calls, isNot(contains('get chapter-list/count')));
    native.properties.addAll({
      'chapter-list/count': '2',
      'chapter-list/0/time': '0',
      'chapter-list/0/title': 'Intro',
      'chapter-list/1/time': '6.4',
      'chapter-list/1/title': 'Main',
    });
    player.events.durations.add(const Duration(seconds: 26));
    player.events.durations.add(const Duration(seconds: 27));
    await Future<void>.delayed(Duration.zero);
    expect(native.calls.where((e) => e == 'get chapter-list/count'), hasLength(1));
    final chapters = adapter.mediaInfo.chapters!;
    expect(chapters.map((c) => c.title), ['Intro', 'Main']);
    expect(chapters.map((c) => c.startMs), [0, 6400]);
  });

  test('a previous episode cannot add chapters after a switch', () async {
    final native = _Native();
    final player = _Player(native);
    final adapter = MediaKitPlayerAdapter.withPlayer(player);
    addTearDown(() {
      player.teardown.complete();
      return adapter.disposeAsync();
    });
    adapter.media = 'a.mkv';
    final count = native.pending = Completer<String>();
    player.events.durations.add(const Duration(seconds: 26));
    adapter.media = 'b.mkv';
    count.complete('1');
    await Future<void>.delayed(Duration.zero);
    expect(native.calls.where((call) => call.startsWith('get chapter-list')),
        ['get chapter-list/count']);
    expect(adapter.mediaInfo.chapters, isEmpty);
    native.properties.addAll({
      'chapter-list/count': '1',
      'chapter-list/0/time': '2.3',
      'chapter-list/0/title': 'B',
    });
    player.events.durations.add(const Duration(seconds: 20));
    await Future<void>.delayed(Duration.zero);
    expect(adapter.mediaInfo.chapters!.single.title, 'B');
  });

  test('overlapping switches wait for one mpv stop without opening an empty URI',
      () async {
    final native = _Player(_Native());
    final adapter = MediaKitPlayerAdapter.withPlayer(native);
    final player = classic.Player.withDelegate(adapter);
    addTearDown(() {
      native.teardown.complete();
      return player.disposeAsync();
    });
    await player.releaseForMediaChange();
    expect(native.stops, 0);
    player.media = 'episode.mkv';
    native.events.durations.add(const Duration(seconds: 30));
    expect(player.state, classic.PlaybackState.paused);
    expect(native.opens, 1);

    final first = player.releaseForMediaChange();
    expect(player.media, isEmpty);
    expect(player.state, classic.PlaybackState.stopped);
    final second = player.releaseForMediaChange();
    expect(second, same(first));
    expect(native.stops, 1);
    native.state = native.state.copyWith(position: const Duration(seconds: 8));
    native.events.playback.add(false);
    expect(player.state, classic.PlaybackState.stopped);
    expect(player.position, 0);
    native.stopped.complete();
    await second;
    expect(native.opens, 1);
    expect(player.mediaInfo.duration, 0);
    expect(player.isMediaReady, isFalse);
    player.media = 'next.mkv';
    native.events.durations.add(const Duration(seconds: 35));
    expect(player.state, classic.PlaybackState.paused);
    expect(player.mediaInfo.duration, 35000);
    expect(native.opens, 2);
  });

  test('a late duration updates paused playback only for its own player',
      () async {
    SharedPreferences.setMockInitialValues({});
    final old = _Player(_Native());
    final next = _Player(_Native());
    final initial = MediaKitPlayerAdapter.withPlayer(old);
    final replacement = MediaKitPlayerAdapter.withPlayer(next);
    final video = VideoPlayerState.forSettings(
      classic.Player.withDelegate(initial),
      initialStatus: PlayerStatus.paused,
    );
    addTearDown(() async {
      video.dispose();
      old.teardown.complete();
      next.teardown.complete();
      await initial.disposeAsync();
      await replacement.disposeAsync();
    });
    var notifications = 0;
    video.addListener(() => notifications++);
    expect(video.duration, Duration.zero);
    old.events.durations.add(const Duration(seconds: 26));
    old.events.durations.add(const Duration(seconds: 26));
    old.events.durations.add(Duration.zero);
    expect(video.duration, const Duration(seconds: 26));
    expect(notifications, 1);
    expect(video.isPaused, isTrue);

    video.player = classic.Player.withDelegate(replacement);
    next.events.durations.add(const Duration(seconds: 30));
    old.events.durations.add(const Duration(seconds: 60));
    expect(video.duration, const Duration(seconds: 30));
    expect(notifications, 2);
  });

  test('a paused resume waits for a usable timeline, not just tracks', () async {
    final player = _Player(_Native());
    final adapter = MediaKitPlayerAdapter.withPlayer(player);
    addTearDown(() {
      if (!player.seeked.isCompleted) player.seeked.complete();
      player.teardown.complete();
      return adapter.disposeAsync();
    });
    adapter.media = 'a.mkv';
    player.events.trackLists.add(const Tracks(video: [
      VideoTrack('1', 'Main', null, codec: 'h264', w: 640, h: 360),
    ]));
    expect(adapter.isMediaReady, isTrue);
    final resume = adapter.seekAndWait(position: 8000);
    player.events.durations.add(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(player.lastSeek, isNull);
    player.events.durations.add(const Duration(seconds: 26));
    await Future<void>.delayed(Duration.zero);
    expect(player.lastSeek, const Duration(seconds: 8));
    player.seeked.complete();
    await resume;
    expect(adapter.position, 8000);
  });

  for (final change in ['seek', 'media', 'stop', 'dispose']) {
    test('a pending resume cannot outlive a newer $change', () async {
      final player = _Player(_Native());
      final adapter = MediaKitPlayerAdapter.withPlayer(player);
      player.seeked.complete();
      player.teardown.complete();
      player.stopped.complete();
      addTearDown(adapter.disposeAsync);
      adapter.media = 'a.mkv';
      player.events.trackLists.add(const Tracks(video: [
        VideoTrack('1', 'Main', null, codec: 'h264', w: 640, h: 360),
      ]));
      final resume = adapter.seekAndWait(position: 8000);
      switch (change) {
        case 'seek':
          adapter.seek(position: 3000);
        case 'media':
          adapter.media = 'b.mkv';
        case 'stop':
          await adapter.stopAndWait();
        case 'dispose':
          await adapter.disposeAsync();
      }
      player.events.durations.add(const Duration(seconds: 26));
      await resume;
      await Future<void>.delayed(Duration.zero);
      expect(player.lastSeek, change == 'seek' ? const Duration(seconds: 3) : null);
    });
  }

  test('resume waits for mpv to finish processing the seek command', () async {
    final player = _Player(_Native());
    final adapter = MediaKitPlayerAdapter.withPlayer(player);
    final result = adapter.seekAndWait(position: 8000);
    var completed = false;
    result.then((_) => completed = true);
    await Future<void>.delayed(Duration.zero);
    expect(player.lastSeek, const Duration(seconds: 8));
    expect(completed, isFalse);
    player.seeked.complete();
    await result;
    expect(completed, isTrue);
    player.teardown.complete();
    await adapter.disposeAsync();
  });

  group('媒体属性按需读取', () {
    late _Native native;
    late _Player player;
    late MediaKitPlayerAdapter adapter;
    late VideoPlayerState video;
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      native = _Native();
      player = _Player(native);
      adapter = MediaKitPlayerAdapter.withPlayer(player);
      video = VideoPlayerState.forSettings(
        classic.Player.withDelegate(adapter),
        initialStatus: PlayerStatus.paused,
      );
      adapter.media = 'first.mkv';
      native.calls.clear();
    });
    tearDown(() async {
      video.dispose();
      if (!player.teardown.isCompleted) player.teardown.complete();
      await adapter.disposeAsync();
    });

    test('合并同时打开的跳转设置，只查询帧率，支持分数帧率', () async {
      native.properties['container-fps'] = '24000/1001';
      await Future.wait([
        for (var i = 0; i < 5; i++) video.refreshSeekStepFrameRateEstimate()
      ]);
      expect(video.seekStepFrameRate, closeTo(23.976, .001));
      expect(native.calls.where((s) => s == 'get container-fps'), hasLength(1));
      expect(native.calls,
          everyElement(isIn(['get container-fps', 'get estimated-vf-fps'])));
      expect(native.calls.length, lessThanOrEqualTo(2));
    });

    test('切换内核后不能继续显示旧帧率', () async {
      native.properties['container-fps'] = '50';
      await video.refreshSeekStepFrameRateEstimate();
      expect(video.seekStepFrameRate, 50);
      final next = _Player(_Native());
      final replacement = MediaKitPlayerAdapter.withPlayer(next);
      video.player = classic.Player.withDelegate(replacement);
      next.teardown.complete();
      expect(video.seekStepFrameRate, isNot(50));
    });

    test('帧率已经在轨道元数据中时，不用读取 mpv 属性', () async {
      const tracks = Tracks(
          video: [VideoTrack('1', 'main', null, fps: 59.94, bitrate: 3700000)]);
      player.state = player.state.copyWith(tracks: tracks);
      player.events.trackLists.add(tracks);
      native.calls.clear();
      expect(video.seekStepFrameRate, 59.94);
      await video.refreshSeekStepFrameRateEstimate();
      expect(video.seekStepFrameRate, 59.94);
      expect(adapter.mediaInfo.video!.first.codec.bitRate, 3700000);
      expect(native.calls, isEmpty);
    });

    test('并行诊断复用一次读取，完成后仍可获取最新数据', () async {
      native.properties['container-fps'] = '29.97';
      final snapshots = await Future.wait(
          [for (var i = 0; i < 4; i++) adapter.getDetailedMediaInfoAsync()]);
      expect(
          snapshots.every(
              (entry) => entry['mpvProperties']['container-fps'] == '29.97'),
          isTrue);
      expect(native.calls.toSet().length, greaterThan(35));
      expect(native.calls, native.calls.toSet().toList());
      native.properties['container-fps'] = '60';
      final fresh = await adapter.getDetailedMediaInfoAsync();
      expect(fresh['mpvProperties']['container-fps'], '60');
    });

    for (final action in ['stop', 'dispose', 'switch']) {
      test('$action 后停止读取旧媒体属性，旧诊断不包含新视频数据', () async {
        final blocked = native.pending = Completer<String>();
        final old = adapter.getDetailedMediaInfoAsync();
        await Future<void>.delayed(Duration.zero);
        expect(native.calls, isNotEmpty);
        switch (action) {
          case 'stop':
            player.stopped.complete();
            await adapter.stopAndWait();
          case 'switch':
            adapter.media = 'second.mkv';
          case 'dispose':
            player.teardown.complete();
            await adapter.disposeAsync();
        }
        native.calls.clear();
        blocked.complete('50');
        final result = await old;
        expect(native.calls, isEmpty);
        expect(result, isEmpty);
      });
    }
  });

  test('sizing a video surface reads only the four available dimensions',
      () async {
    final native = _Native();
    native.properties.addAll({
      'video-params/w': '1920',
      'video-params/h': '1080',
      'dwidth': '3840',
      'dheight': '2160',
    });
    final player = _Player(native);
    final adapter = MediaKitPlayerAdapter.withPlayer(player);
    addTearDown(() {
      player.teardown.complete();
      return adapter.disposeAsync();
    });
    native.calls.clear();
    expect(await adapter.videoSurfaceDimensions(),
        (width: 1920, height: 1080, displayWidth: 3840, displayHeight: 2160));
    expect(native.calls, [
      'get video-params/w',
      'get video-params/h',
      'get dwidth',
      'get dheight',
    ]);
  });

  test('missing output sizes do not hold up the decoded frame size', () async {
    final dimensions = await readMediaKitVideoDimensions(
      (key) async => {
        'video-params/w': '0',
        'video-params/h': 'NaN',
        'video-out-params/w': '1920.0',
        'video-params/dh': 'not ready',
      }[key],
      fallbackWidth: 1280,
      fallbackHeight: 720,
    );
    expect(dimensions,
        (width: 1280, height: 720, displayWidth: 1920, displayHeight: null));
    expect(await readMediaKitVideoDimensions((_) async => '0'), isNull);
  });

  test('disposal in the middle of a size read stops further mpv requests',
      () async {
    final native = _Native();
    final player = _Player(native);
    final adapter = MediaKitPlayerAdapter.withPlayer(player);
    native.calls.clear();
    final blocked = native.pending = Completer<String>();
    final pending = adapter.videoSurfaceDimensions();
    expect(native.calls, ['get video-params/w']);
    final disposal = adapter.disposeAsync();
    blocked.complete('1280');
    expect(await pending, isNull);
    expect(await adapter.videoSurfaceDimensions(), isNull);
    expect(native.calls, ['get video-params/w']);
    player.teardown.complete();
    await disposal;
  });

  test('a player being torn down stays torn down when its media is cleared',
      () async {
    final native = _Native();
    final player = _Player(native);
    final adapter = MediaKitPlayerAdapter.withPlayer(player);
    var disposed = false;
    expect(player.events.trackLists.hasListener, isTrue);
    expect(player.events.durations.hasListener, isTrue);
    final disposal = adapter.disposeAsync().then((_) => disposed = true);
    await Future<void>.delayed(Duration.zero);
    expect(player.events.trackLists.hasListener, isFalse);
    expect(player.events.durations.hasListener, isFalse);

    // An outgoing surface can still send a clear while mpv is being disposed.
    adapter.media = '';
    player.events.durations.add(Duration.zero);
    player.events.trackLists.add(const Tracks());
    await Future<void>.delayed(const Duration(milliseconds: 1200));

    expect(player.opens, 0);
    expect(player.stops, 0);
    expect(native.calls, isEmpty);
    expect(disposed, isFalse);

    player.teardown.complete();
    await disposal;
  });
}
