import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fvp/mdk.dart' as mdk;
import 'package:nipaplay/player_abstraction/mdk_player_adapter_io.dart';
import 'package:nipaplay/player_abstraction/player_enums.dart';

class _Native extends Fake implements mdk.Player {
  @override
  String media = 'episode.mp4';
  @override
  mdk.PlaybackState state = mdk.PlaybackState.playing;
  @override
  final mediaInfo = mdk.MediaInfo()..duration = 30000;
  @override
  List<int> activeAudioTracks = [0];
  @override
  int position = 4200;
  @override
  bool mute = false;
  @override
  mdk.MediaStatus mediaStatus = const mdk.MediaStatus(mdk.MediaStatus.loaded);
  @override
  void onMediaStatus(bool Function(mdk.MediaStatus, mdk.MediaStatus)? callback,
      {bool reply = false}) {}

  final sources = <String>[];
  final seeks = <int>[];
  Completer<int>? firstSeek;
  final prepared = Completer<int>();
  int releases = 0;

  @override
  void setMedia(String uri, mdk.MediaType type) {
    expect(type, mdk.MediaType.audio);
    sources.add(uri);
  }

  @override
  Future<int> seek({required int position, mdk.SeekFlag? flags}) async {
    seeks.add(position);
    if (seeks.length == 1 && firstSeek != null) return firstSeek!.future;
    return position;
  }

  @override
  Future<int> prepare(
          {int position = 0,
          mdk.SeekFlag? flags,
          Future<bool> Function()? callback,
          bool reply = false}) =>
      prepared.future;
  @override
  Future<void> dispose() async {
    releases++;
  }

  @override
  Future<void> setStateOffThread(mdk.PlaybackState value) async {}
}

mdk.AudioStreamInfo _track(String language, String title) {
  final track = mdk.AudioStreamInfo()
    ..metadata = {'language': language, 'title': title};
  track.codec
    ..codec = 'aac'
    ..bitRate = 192000
    ..sampleRate = 48000
    ..channels = 2;
  return track;
}

void main() {
  late _Native main;
  late _Native probe;
  late MdkPlayerAdapter adapter;

  setUp(() {
    main = _Native();
    probe = _Native();
    probe.mediaInfo.audio = [_track('zho', '中文'), _track('jpn', '日语')];
    adapter = MdkPlayerAdapter.withPlayer(main, createAudioProbe: () => probe);
  });
  tearDown(() async {
    await adapter.disposeAsync();
  });

  test('展示内核实际的音视频编码名称和尺寸', () {
    final video = mdk.VideoStreamInfo();
    video.codec
      ..codec = 'hevc'
      ..width = 3840
      ..height = 2160
      ..frameRate = 23.976
      ..bitRate = 4000000;
    main.mediaInfo.video = [video];
    main.mediaInfo.audio = [_track('jpn', '日本語')];
    final info = adapter.mediaInfo;
    expect(info.video!.single.codecName, 'hevc');
    expect(info.video!.single.codec.name, 'hevc');
    expect(info.video!.single.codec.width, 3840);
    expect(info.video!.single.codec.height, 2160);
    expect(info.audio!.single.codec.name, 'aac');
    expect(info.video!.single.codec.frameRate, 23.976);
    expect(info.video!.single.codec.bitRate, 4000000);
    final details = adapter.getDetailedMediaInfo();
    expect(details['video'].single['codecName'], 'hevc');
    expect(details['video'].single['frameRate'], 23.976);
    expect(details['audio'].single['codecName'], 'aac');
    expect(details['audio'].single['sampleRate'], 48000);
  });

  test('保留已选内嵌音轨，按各音源的索引切换并对齐当前进度', () async {
    main.mediaInfo.audio = [_track('eng', '英语'), _track('fra', '法语')];
    main.activeAudioTracks = [1];
    probe.prepared.complete(0);
    expect(await adapter.attachExternalAudio('episode.mka'), isTrue);
    expect(probe.media, 'episode.mka');
    expect(probe.mute, isTrue);
    expect(probe.releases, 1);
    expect(main.sources, isEmpty);
    expect(main.seeks, isEmpty);
    expect(adapter.activeAudioTracks, [1]);
    final options = adapter.mediaInfo.audio!;
    expect(options.map((t) => t.title), ['英语', '法语', '中文', '日语']);
    expect(options.map((t) => t.isExternal), [false, false, true, true]);
    for (final t in options) {
      expect(t.codec.name, 'aac');
      expect(t.codec.sampleRate, 48000);
      expect(t.codec.bitRate, 192000);
      expect(t.codec.channels, 2);
    }
    adapter.activeAudioTracks = [3];
    expect(main.sources, ['episode.mka']);
    expect(main.activeAudioTracks, [1]);
    expect(adapter.activeAudioTracks, [3]);
    expect(main.seeks, [4200]);
    adapter.activeAudioTracks = [2];
    expect(main.sources, ['episode.mka']);
    expect(main.activeAudioTracks, [0]);
    expect(adapter.activeAudioTracks, [2]);
    main.position = 8900;
    adapter.activeAudioTracks = [0];
    expect(main.sources, ['episode.mka', '']);
    expect(main.activeAudioTracks, [0]);
    expect(adapter.activeAudioTracks, [0]);
    await Future<void>.delayed(Duration.zero);
    expect(main.seeks, [4200, 8900]);
    adapter.media = 'next.mp4';
    expect(adapter.mediaInfo.audio, hasLength(2));
  });

  test('没有内嵌音轨时自动选择第一条外挂音轨，清除后菜单不残留', () async {
    probe.prepared.complete(0);
    expect(await adapter.attachExternalAudio('episode.mka'), isTrue);
    expect(main.sources, ['episode.mka']);
    expect(main.seeks, [4200]);
    expect(adapter.mediaInfo.audio, hasLength(2));
    expect(adapter.activeAudioTracks, [0]);
    adapter.setMedia('', PlayerMediaType.audio);
    expect(main.sources.last, isEmpty);
    expect(adapter.mediaInfo.audio ?? [], isEmpty);
  });

  test('恢复时对齐外挂音轨不会覆盖仍在排队的最后一次跳转', () async {
    main.mediaInfo.audio = [_track('eng', '英语')];
    probe.prepared.complete(0);
    await adapter.attachExternalAudio('episode.mka');
    await adapter.pauseDirectly();
    adapter.activeAudioTracks = [1];
    final gate = main.firstSeek = Completer<int>();
    final first = adapter.seekAndWait(position: 8000);
    adapter.seek(position: 15000);
    await adapter.playDirectly();
    expect(main.seeks, [8000]);
    gate.complete(8000);
    await first;
    await Future<void>.delayed(Duration.zero);
    expect(main.seeks, [8000, 15000]);
    main.position = 19000;
    adapter.activeAudioTracks = [0];
    await Future<void>.delayed(Duration.zero);
    expect(main.seeks.last, 19000);
  });

  test('暂停时只记录最后选择，恢复时才切换音源并对齐新进度', () async {
    main.mediaInfo.audio = [_track('eng', '英语')];
    probe.prepared.complete(0);
    await adapter.attachExternalAudio('episode.mka');
    await adapter.pauseDirectly();
    for (final index in [2, 0, 1]) {
      adapter.activeAudioTracks = [index];
      expect(adapter.activeAudioTracks, [index]);
    }
    expect(main.sources, isEmpty);
    expect(main.seeks, isEmpty);
    main.position = 8300;
    await adapter.playDirectly();
    expect(main.sources, ['episode.mka']);
    expect(main.activeAudioTracks, [0]);
    expect(main.seeks, [8300]);
    adapter.state = PlayerPlaybackState.paused;
    adapter.activeAudioTracks = [0];
    expect(main.sources, ['episode.mka']);
    expect(adapter.activeAudioTracks, [0]);
    adapter.state = PlayerPlaybackState.playing;
    expect(main.sources, ['episode.mka', '']);
    expect(main.seeks, [8300, 8300]);
  });

  test('无内嵌音轨时暂停期间收到附件，切集丢弃待应用选择', () async {
    probe.prepared.complete(0);
    adapter.state = PlayerPlaybackState.paused;
    await adapter.attachExternalAudio('episode.mka');
    expect(adapter.activeAudioTracks, [0]);
    expect(main.sources, isEmpty);
    adapter.media = 'new.mp4';
    adapter.state = PlayerPlaybackState.playing;
    expect(main.sources, isEmpty);
    expect(main.seeks, isEmpty);
  });

  for (final action in [
    'failed',
    'empty',
    'switch',
    'cancel',
    'stop',
    'dispose'
  ]) {
    test('探测音轨 $action 时释放探测器且不替换音源', () async {
      bool current = true;
      final attaching =
          adapter.attachExternalAudio('episode.mka', isCurrent: () => current);
      switch (action) {
        case 'empty':
          probe.mediaInfo.audio = [];
        case 'switch':
          adapter.media = 'next.mp4';
        case 'cancel':
          current = false;
        case 'stop':
          await adapter.stopAndWait();
        case 'dispose':
          await adapter.disposeAsync();
      }
      probe.prepared.complete(action == 'failed' ? -1 : 0);
      expect(await attaching, isFalse);
      expect(probe.releases, 1);
      expect(main.sources, isEmpty);
      expect(main.seeks, isEmpty);
    });
  }
}
