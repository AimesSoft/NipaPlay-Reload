import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/player_abstraction/player_abstraction.dart';
import 'package:nipaplay/utils/subtitle_manager.dart';
import 'package:nipaplay/services/subtitle_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _UnusedPlayerDelegate extends Fake implements AbstractPlayer {
  @override
  bool get supportsExternalSubtitles => false;

  @override
  List<int> get activeSubtitleTracks => [];
}

class _KernelDelegate extends Fake implements AbstractPlayer {
  List<int> _active = [0];
  final List<String> mediaSet = [];

  @override
  bool get supportsExternalSubtitles => true;

  @override
  List<int> get activeSubtitleTracks => _active;

  @override
  set activeSubtitleTracks(List<int> value) => _active = List<int>.of(value);

  @override
  void setMedia(String path, PlayerMediaType type) {
    if (type == PlayerMediaType.subtitle) mediaSet.add(path);
  }

  @override
  PlayerMediaInfo get mediaInfo => PlayerMediaInfo(duration: 0);

  @override
  void setProperty(String name, String value) {}
}

class _RejectingDetach extends _KernelDelegate
    implements AsyncExternalSubtitlePlayer {
  @override
  Future<void> setExternalSubtitleAsync(String path) async {
    throw StateError('native detach rejected');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('subtitle preloading', () {
    late Directory directory;
    late SubtitleManager manager;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      directory = await Directory.systemTemp.createTemp('preload-subs-');
      manager =
          SubtitleManager(player: Player.withDelegate(_UnusedPlayerDelegate()));
    });

    tearDown(() async {
      manager.dispose();
      await directory.delete(recursive: true);
    });

    Future<File> subtitle(int number) => File(
          '${directory.path}/$number.srt',
        ).writeAsString('1\n00:00:00,000 --> 00:00:01,000\nCue $number\n');

    test('overlapping requests for one file share a single parse', () async {
      final file = await subtitle(1);
      var notifications = 0;
      manager.addListener(() => notifications++);
      final loads = List.generate(
        32,
        (_) => manager.preloadSubtitleFile(file.path),
      );
      await Future.wait(loads);
      expect(notifications, 1);
      expect(manager.pathSubtitleTextAt(file.path, 500), 'Cue 1');
      await manager.preloadSubtitleFile(file.path);
      expect(notifications, 1);
    });

    test('new episodes release old entries and keep stacked tracks', () async {
      final first = await subtitle(0);
      final second = await subtitle(1);
      await manager.addExternalSubtitleToStack(first.path);
      await manager.addExternalSubtitleToStack(second.path);
      await manager.preloadSubtitleFile(first.path);
      await manager.preloadSubtitleFile(second.path);
      for (var i = 2; i <= 16; i++) {
        await manager.preloadSubtitleFile((await subtitle(i)).path);
      }
      expect(manager.pathSubtitleTextAt(first.path, 500), 'Cue 0');
      expect(manager.pathSubtitleTextAt(second.path, 500), 'Cue 1');
      expect(manager.getCachedSubtitle('${directory.path}/2.srt'), isNull);
      expect(manager.pathSubtitleTextAt('${directory.path}/16.srt', 500),
          'Cue 16');
    });

    test('a missing file can be retried and closed loads cannot repopulate',
        () async {
      final path = '${directory.path}/1.srt';
      await manager.preloadSubtitleFile(path);
      await subtitle(1);
      await manager.preloadSubtitleFile(path);
      expect(manager.pathSubtitleTextAt(path, 500), 'Cue 1');
      final other =
          SubtitleManager(player: Player.withDelegate(_UnusedPlayerDelegate()));
      final loading = other.preloadSubtitleFile(path);
      other.dispose();
      await loading;
      expect(other.getCachedSubtitle(path), isNull);
    });
  });

  test('subtitle index is replaced when a cached file changes', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final directory =
        await Directory.systemTemp.createTemp('subtitle-index-refresh-');
    final file = File('${directory.path}/track.srt');
    final manager =
        SubtitleManager(player: Player.withDelegate(_UnusedPlayerDelegate()));
    await file.writeAsString('1\n00:00:00,000 --> 00:00:01,000\nFirst\n');
    manager.setExternalSubtitle(file.path);
    await manager.preloadSubtitleFile(file.path);
    expect(manager.getCurrentExternalSubtitleTextAt(500), 'First');
    await file
        .writeAsString('1\n00:00:00,000 --> 00:00:01,000\nReplacement text\n');
    await manager.preloadSubtitleFile(file.path);
    expect(manager.getCurrentExternalSubtitleTextAt(500), 'Replacement text');
    expect(manager.getCurrentExternalSubtitleTextAt(1000), 'Replacement text');
    expect(manager.getCurrentExternalSubtitleTextAt(1001), '');
    manager.dispose();
    await directory.delete(recursive: true);
  });

  test('preserves a saved remote subtitle with the current SHA-1 cache name',
      () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final cacheDir = await Directory.systemTemp.createTemp('subtitle_mapping_');
    final cacheName =
        '${sha1.convert(utf8.encode('webdav:connection:episode.srt'))}.srt';
    final subtitle = File('${cacheDir.path}/$cacheName');
    await subtitle.writeAsString('1\n00:00:00,000 --> 00:00:01,000\nHello\n');

    final manager = SubtitleManager(
      player: Player.withDelegate(_UnusedPlayerDelegate()),
    );
    try {
      await manager.saveVideoSubtitleMapping(
          'webdav://connection/episode.mkv', subtitle.path);

      expect(
        await manager.getVideoSubtitlePath('webdav://connection/episode.mkv'),
        subtitle.path,
      );
      final prefs = await SharedPreferences.getInstance();
      final mappings = json.decode(prefs.getString('video_subtitle_map')!);
      expect(mappings['webdav://connection/episode.mkv'], subtitle.path);
    } finally {
      manager.dispose();
      await cacheDir.delete(recursive: true);
    }
  });

  test('retains stacked subtitles when the primary subtitle reloads', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final subtitleDir =
        await Directory.systemTemp.createTemp('subtitle_stack_');
    final primary = File('${subtitleDir.path}/primary.srt');
    final secondary = File('${subtitleDir.path}/secondary.srt');
    const content = '1\n00:00:00,000 --> 00:00:01,000\nHello\n';
    await primary.writeAsString(content);
    await secondary.writeAsString(content);

    final manager = SubtitleManager(
      player: Player.withDelegate(_UnusedPlayerDelegate()),
    );
    try {
      manager.setExternalSubtitle(primary.path);
      await manager.addExternalSubtitleToStack(secondary.path);

      manager.setExternalSubtitle(primary.path, preserveStack: true);
      await Future.wait(<Future<void>>[
        manager.preloadSubtitleFile(primary.path),
        manager.preloadSubtitleFile(secondary.path),
      ]);

      expect(manager.getAllActiveExternalSubtitlePaths(),
          <String>[primary.path, secondary.path]);
    } finally {
      manager.dispose();
      await subtitleDir.delete(recursive: true);
    }
  });
  test('episode reset clears the stack and pending stack additions', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final dir = await Directory.systemTemp.createTemp('subtitle_reset_');
    final subtitle = File('${dir.path}/episode1.srt');
    await subtitle.writeAsString('1\n00:00:00,000 --> 00:00:01,000\nHello\n');
    final manager =
        SubtitleManager(player: Player.withDelegate(_UnusedPlayerDelegate()));
    try {
      manager.setCurrentVideoPath('${dir.path}/episode1.mkv');
      manager.setExternalSubtitle(subtitle.path);
      await manager.preloadSubtitleFile(subtitle.path);
      manager.clearExternalSubtitle(notifyListenersToo: false);
      manager.setCurrentVideoPath('${dir.path}/episode2.mkv');
      expect(manager.getAllActiveExternalSubtitlePaths(), isEmpty);
      expect(manager.shouldRenderCurrentExternalSubtitleInApp(), isFalse);
      final pending = manager.addExternalSubtitleToStack(subtitle.path);
      manager.clearExternalSubtitle(notifyListenersToo: false);
      await pending;
      expect(manager.getAllActiveExternalSubtitlePaths(), isEmpty);
    } finally {
      manager.dispose();
      await dir.delete(recursive: true);
    }
  });

  group('subtitle multi-select coexistence', () {
    late Directory dir;
    late File srt;
    // 测试替身无法冒充 Media Kit 适配器，用 .sup 代表由内核渲染、占内核字幕轨的外挂
    // （与 libmpv 下的 ASS/SSA 走同一条路径）。
    late File ass;
    late _KernelDelegate delegate;
    late SubtitleManager manager;

    setUp(() async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      dir = await Directory.systemTemp.createTemp('subtitle_multi_');
      srt = File('${dir.path}/movie.zh-Hans.srt');
      ass = File('${dir.path}/movie.sup');
      const content = '1\n00:00:00,000 --> 00:00:01,000\nHello\n';
      await srt.writeAsString(content);
      await ass.writeAsString('kernel-track');
      delegate = _KernelDelegate();
      manager = SubtitleManager(player: Player.withDelegate(delegate));
    });

    tearDown(() async {
      manager.dispose();
      await dir.delete(recursive: true);
    });

    test('attaching an app-rendered srt keeps the embedded track on', () {
      expect(delegate.activeSubtitleTracks, [0]);
      manager.setExternalSubtitle(srt.path);
      expect(manager.getAllActiveExternalSubtitlePaths(), [srt.path]);
      // 外挂叠层与内核内嵌轨共存，不再清 activeSubtitleTracks
      expect(delegate.activeSubtitleTracks, [0]);
    });

    test('stacking an srt via the stack also keeps the embedded track on',
        () async {
      await manager.addExternalSubtitleToStack(srt.path);
      expect(delegate.activeSubtitleTracks, [0]);
    });

    test('choosing an embedded track keeps the external srt attached', () {
      manager.setExternalSubtitle(srt.path);
      manager.selectEmbeddedSubtitleTrack(0);
      // 内嵌轨由内核渲染、外挂 SRT 由叠层渲染，互不占用画面，选择内嵌不摘外挂
      expect(manager.getAllActiveExternalSubtitlePaths(), [srt.path]);
      expect(delegate.activeSubtitleTracks, [0]);
    });

    test('turning subtitles off clears only the embedded side', () {
      manager.setExternalSubtitle(srt.path);
      manager.selectEmbeddedSubtitleTrack(-1);
      // 关闭字幕只关内嵌轨；外挂的移除走菜单的"移除外挂"项。
      expect(manager.getAllActiveExternalSubtitlePaths(), [srt.path]);
      expect(delegate.activeSubtitleTracks, isEmpty);

      delegate.activeSubtitleTracks = [2];
      manager.selectEmbeddedSubtitleTrack(-1);
      expect(delegate.activeSubtitleTracks, isEmpty);
      expect(manager.getAllActiveExternalSubtitlePaths(), [srt.path]);
    });

    test('a kernel-rendered external track keeps its existing behavior', () {
      manager.setExternalSubtitle(ass.path);
      expect(manager.getAllActiveExternalSubtitlePaths(), [ass.path]);
      expect(manager.externalSubtitleRenderedInApp(ass.path), isFalse);
      expect(delegate.mediaSet, [ass.path]);
      expect(delegate.activeSubtitleTracks, [0]);
    });

    test('replacing a native subtitle with an SRT unloads the native file', () {
      manager.setExternalSubtitle(ass.path);
      manager.setExternalSubtitle(srt.path);
      expect(delegate.mediaSet, [ass.path, '']);
      expect(manager.getAllActiveExternalSubtitlePaths(), [srt.path]);
    });

    test('turning off embedded tracks leaves the active native external alone',
        () {
      manager.setExternalSubtitle(ass.path);
      final initial = List.of(delegate.activeSubtitleTracks);
      manager.selectEmbeddedSubtitleTrack(-1);
      expect(delegate.activeSubtitleTracks, initial);
      expect(manager.getAllActiveExternalSubtitlePaths(), [ass.path]);
    });

    test('selecting an embedded track replaces only the native external track',
        () async {
      manager.setExternalSubtitle(ass.path);
      await manager.addExternalSubtitleToStack(srt.path);
      await manager.selectEmbeddedSubtitleTrack(1);
      expect(manager.getAllActiveExternalSubtitlePaths(), [srt.path]);
      expect(delegate.activeSubtitleTracks, [1]);
    });

    test(
        'deleting a displaced native subtitle preserves the new embedded track',
        () async {
      manager.setExternalSubtitle(ass.path);
      await manager.selectEmbeddedSubtitleTrack(1);
      await manager.removeExternalSubtitleFromStack(ass.path);
      expect(delegate.activeSubtitleTracks, [1]);
    });

    test('a native subtitle recorded only as the current path is displaced',
        () async {
      manager.setCurrentExternalSubtitlePath(ass.path);
      await manager.selectEmbeddedSubtitleTrack(1);
      expect(manager.hasActiveNativeExternalSubtitle, isFalse);
      expect(delegate.activeSubtitleTracks, [1]);
    });

    test('removing a primary restores the remaining overlay after reopening',
        () async {
      final video = await File('${dir.path}/movie.mkv').writeAsString('video');
      final other = await File('${dir.path}/movie.en.srt')
          .writeAsString(await srt.readAsString());
      manager.setCurrentVideoPath(video.path);
      await manager.addExternalSubtitleToStack(srt.path);
      await manager.addExternalSubtitleToStack(other.path);
      await Future.wait([manager.preloadSubtitleFile(other.path), manager.preloadSubtitleFile(srt.path)]);
      expect(await manager.getVideoSubtitlePath(video.path), srt.path);
      await manager.removeExternalSubtitleFromStack(srt.path);
      expect(await manager.getVideoSubtitlePath(video.path), other.path);

      manager.clearExternalSubtitle();
      await manager.autoDetectAndLoadSubtitle(video.path);
      expect(manager.getAllActiveExternalSubtitlePaths(), [other.path]);
      await manager.removeExternalSubtitleFromStack(other.path);
      expect(await manager.getVideoSubtitlePath(video.path), isNull);
      expect(await SubtitleService().getLastActiveSubtitleIndex(video.path), isNull);
    });

    test('clearing a playback preserves the mapping while explicit off clears it',
        () async {
      final video = '${dir.path}/movie.mkv';
      manager.setCurrentVideoPath(video);
      await manager.addExternalSubtitleToStack(srt.path);
      manager.clearExternalSubtitle();
      expect(await manager.getVideoSubtitlePath(video), srt.path);
      await manager.addExternalSubtitleToStack(srt.path);
      await manager.preloadSubtitleFile(srt.path);
      await manager.disableAllSubtitles();
      expect(await manager.getVideoSubtitlePath(video), isNull);
    });

    test('after displacement the persisted stack contains only the active SRT',
        () async {
      final video = '${dir.path}/movie.mkv';
      manager.setCurrentVideoPath(video);
      await manager.addExternalSubtitleToStack(ass.path);
      await manager.addExternalSubtitleToStack(srt.path);
      final service = SubtitleService();
      final before = await service.loadExternalSubtitles(video);
      expect(before.where((entry) => entry['isActive'] == true), hasLength(2));

      await manager.selectEmbeddedSubtitleTrack(1);
      final list = await service.loadExternalSubtitles(video);
      expect({
        for (final entry in list) entry['path']: entry['isActive']
      }, {
        ass.path: false,
        srt.path: true,
      });
      final srtIndex = list.indexWhere((entry) => entry['path'] == srt.path);
      expect(await service.removeExternalSubtitle(video, srtIndex), isTrue);
      service.clearCache(video);
      final remaining = (await service.loadExternalSubtitles(video)).single;
      expect(remaining['path'], ass.path);
      expect(remaining['isActive'], isFalse);
    });

    test(
        'a rejected native detach keeps the external selection available for retry',
        () async {
      final rejecting = _RejectingDetach();
      manager.setPlayer(Player.withDelegate(rejecting));
      await manager.addExternalSubtitleToStack(ass.path);
      await expectLater(
          manager.selectEmbeddedSubtitleTrack(1), throwsStateError);
      expect(manager.getAllActiveExternalSubtitlePaths(), [ass.path]);
      expect(rejecting.activeSubtitleTracks, [0]);
    });

    test('stacking an srt keeps a kernel-rendered external track alive',
        () async {
      manager.setExternalSubtitle(ass.path);
      await manager.addExternalSubtitleToStack(srt.path);
      expect(manager.getAllActiveExternalSubtitlePaths(),
          containsAll(<String>[ass.path, srt.path]));
      expect(delegate.activeSubtitleTracks, [0]);
    });
  });
}
