import 'dart:convert';
import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/gestures.dart' show kSecondaryMouseButton;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/app/app_display_surface.dart';
import 'package:nipaplay/app/app_display_surface_scope.dart';
import 'package:nipaplay/models/bangumi_model.dart';
import 'package:nipaplay/models/media_library_scope.dart';
import 'package:nipaplay/models/playable_item.dart';
import 'package:nipaplay/models/shared_remote_library.dart';
import 'package:nipaplay/models/watch_history_database.dart';
import 'package:nipaplay/models/watch_history_model.dart';
import 'package:nipaplay/pages/anime_detail_page.dart';
import 'package:nipaplay/providers/appearance_settings_provider.dart';
import 'package:nipaplay/services/large_screen_ui_sfx_service.dart';
import 'package:nipaplay/services/quarterly_review_cache.dart';
import 'package:nipaplay/themes/nipaplay/widgets/immersive_episode_rail.dart';
import 'package:nipaplay/themes/nipaplay/widgets/large_screen_anime_detail_page.dart';
import 'package:nipaplay/themes/nipaplay/widgets/large_screen_mode_scope.dart';
import 'package:nipaplay/utils/network_settings.dart';
import 'package:nipaplay/utils/storage_service.dart';
import 'package:nipaplay/widgets/context_menu/context_menu.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const local = MediaLibraryScope(MediaLibraryScopeKind.local);
  final anime = BangumiAnime(
    id: 94101,
    name: 'Test',
    nameCn: 'Test',
    imageUrl: '',
    language: 'zh',
    tags: ['fixture'],
    episodeList: [
      EpisodeData(id: 1, title: 'Missing'),
      EpisodeData(id: 2, title: 'Present'),
    ],
  );
  BangumiAnime series(int id, int offset) => BangumiAnime(
        id: id,
        name: 'Resume',
        nameCn: 'Resume',
        imageUrl: '',
        language: 'zh',
        tags: ['fixture'],
        episodeList: [
          for (var i = 1; i <= 3; i++)
            EpisodeData(id: offset + i, title: 'Episode $i'),
        ],
      );
  final completed = series(94102, 10);
  final partial = series(94103, 20);
  // The remote library numbers its first file differently from the detail row.
  const remoteUrl = 'http://server/api/v1/stream/first';
  const remoteScope = MediaLibraryScope(MediaLibraryScopeKind.dandanplay);
  final renumbered = BangumiAnime(
    id: 94104,
    name: 'Remote',
    nameCn: 'Remote',
    imageUrl: '',
    language: 'zh',
    tags: ['fixture'],
    episodeList: [
      EpisodeData(id: 41, title: '第1话'),
      EpisodeData(id: 42, title: '第2话'),
    ],
  );
  Future<List<SharedRemoteEpisode>> loadRemote() async => [
        SharedRemoteEpisode(
            shareId: 'first',
            title: '第1话',
            fileName: '',
            streamPath: remoteUrl,
            fileExists: true,
            episodeId: 9901),
      ];
  PlayableItem buildRemote(SharedRemoteEpisode file) => PlayableItem(
      videoPath: file.streamPath,
      animeId: renumbered.id,
      episodeId: file.episodeId);
  late Directory root;
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({
      NetworkSettings.autoRegionKey: NetworkSettings.autoRegionOverseas,
      NetworkSettings.autoRegionAtKey: DateTime.now().millisecondsSinceEpoch,
      for (final resume in [completed, partial, renumbered])
        'bangumi_detail_${resume.id}': jsonEncode({
          'timestamp': DateTime.now().millisecondsSinceEpoch,
          'animeDetail': resume.toJson(),
        }),
      'bangumi_detail_${anime.id}': jsonEncode({
        'timestamp': DateTime.now().millisecondsSinceEpoch,
        'animeDetail': anime.toJson(),
      }),
    });
    root = await Directory.systemTemp.createTemp('detail-availability-');
    StorageService.debugAppStorageDirectoryOverride = root;
    await QuarterlyReviewCache.instance.load();
    final database = WatchHistoryDatabase.instance;
    for (final episode in anime.episodeList!) {
      final file = await File('${root.path}/${episode.id}.mkv').create();
      await database.insertOrUpdateWatchHistory(WatchHistoryItem(
        filePath: file.path,
        animeName: anime.name,
        animeId: anime.id,
        episodeId: episode.id,
        episodeTitle: episode.title,
        lastWatchTime: DateTime.now(),
        lastPosition: 0,
        duration: 10000,
        watchProgress: 0,
        isFromScan: true,
      ));
      if (episode.id == 1) await file.delete();
    }
    // Episode 2 also had a different copy that was watched and removed.
    // The remaining unplayed file must not advertise the old progress.
    await database.insertOrUpdateWatchHistory(WatchHistoryItem(
      filePath: '${root.path}/removed-version.mkv',
      animeName: anime.name,
      animeId: anime.id,
      episodeId: 2,
      episodeTitle: 'Removed version',
      lastWatchTime: DateTime.now().add(const Duration(seconds: 10)),
      lastPosition: 5000,
      duration: 10000,
      watchProgress: 0.5,
      isFromScan: false,
    ));
    for (final resume in [completed, partial]) {
      for (final episode in resume.episodeList!) {
        final file = await File('${root.path}/${episode.id}.mkv').create();
        final played = episode.id % 10 != 3;
        final progress = !played
            ? 0.0
            : episode.id == 22
                ? 0.93
                : 1.0;
        await database.insertOrUpdateWatchHistory(WatchHistoryItem(
          filePath: file.path,
          animeName: resume.name,
          animeId: resume.id,
          episodeId: episode.id,
          episodeTitle: episode.title,
          lastWatchTime: DateTime(2025, 1, episode.id),
          lastPosition: (progress * 10000).round(),
          duration: 10000,
          watchProgress: progress,
          isFromScan: !played,
        ));
        if (episode.id % 10 == 2) await file.delete();
      }
    }
    await database.insertOrUpdateWatchHistory(WatchHistoryItem(
      filePath: remoteUrl,
      animeName: renumbered.name,
      animeId: renumbered.id,
      episodeId: 9901,
      episodeTitle: '第1话',
      lastWatchTime: DateTime(2026),
      lastPosition: 4000,
      duration: 10000,
      watchProgress: 0.4,
      isFromScan: false,
    ));
    await WatchHistoryManager.initialize();
  });
  tearDownAll(() async {
    QuarterlyReviewCache.instance.dispose();
    await WatchHistoryDatabase.instance.close();
    WatchHistoryManager.resetForTesting();
    StorageService.debugAppStorageDirectoryOverride = null;
    await root.delete(recursive: true);
  });

  Future<void> mount(WidgetTester tester, Widget page, Finder ready) async {
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => AppearanceSettingsProvider()),
        ChangeNotifierProvider(create: (_) => LargeScreenUiSfxService()),
      ],
      child: AppDisplaySurfaceScope(
        surface: AppDisplaySurface.desktopTablet,
        child: MaterialApp(home: Scaffold(body: page)),
      ),
    ));
    // The SQLite worker and filesystem complete outside the fake widget clock.
    for (var i = 0; i < 100 && ready.evaluate().isEmpty; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    await tester.pumpAndSettle();
    expect(ready, findsOneWidget);
  }

  testWidgets(
      'missing local file disables both the episode card and selector entry',
      (tester) async {
    await mount(
        tester,
        AnimeDetailPage(animeId: anime.id, mediaLibraryScope: local),
        find.byType(ImmersiveEpisodeUnavailableBadge));
    final cards = tester
        .widgetList<ImmersiveEpisodeCard>(find.byType(ImmersiveEpisodeCard))
        .toList();
    expect(cards.map((card) => card.isUnavailable), [true, false]);
    expect(cards.first.onTap, isNull);
    expect(cards.last.onTap, isNotNull);
    expect(find.text('继续观看'), findsNothing);
    expect(find.text('观看第 2 话'), findsOneWidget);
    await tester.tap(find.text('剧集').last);
    await tester.pumpAndSettle();
    expect(find.text('选择剧集'), findsOneWidget);
    final tiles = tester.widgetList<ListTile>(find.byType(ListTile)).toList();
    expect(tiles, hasLength(2));
    expect(tiles.first.trailing, isA<ImmersiveEpisodeUnavailableBadge>());
    expect(tiles.first.enabled, isFalse);
    expect(tiles.first.onTap, isNull);
    expect(tiles.last.onTap, isNotNull);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });

  for (final resume in [completed, partial]) {
    testWidgets(
        'offer only the adjacent file after deletion (completed=${resume == completed})',
        (tester) async {
      await mount(
          tester,
          AnimeDetailPage(animeId: resume.id, mediaLibraryScope: local),
          find.byType(ImmersiveEpisodeUnavailableBadge));
      expect(find.text('观看第 3 话'), findsOneWidget);
      expect(find.text('观看第 1 话'), findsNothing);
      expect(find.text('继续观看'), findsNothing);
      if (resume == partial) {
        expect(find.text('第 2 话未看完，文件缺失'), findsOneWidget);
      }
      await tester.pumpWidget(const SizedBox.shrink());
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('a renumbered remote file stays playable with its progress',
      (tester) async {
    await mount(
        tester,
        AnimeDetailPage(
            animeId: renumbered.id,
            mediaLibraryScope: remoteScope,
            sharedEpisodeLoader: loadRemote,
            sharedEpisodeBuilder: buildRemote),
        find.text('继续观看'));
    final cards = tester
        .widgetList<ImmersiveEpisodeCard>(find.byType(ImmersiveEpisodeCard))
        .toList();
    expect(cards.map((card) => card.isUnavailable), [false, true]);
    expect(cards.map((card) => card.isCurrent), [true, false]);
    expect(cards.first.progress, 0.4);
    expect(cards.first.onTap, isNotNull);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });

  testWidgets('television detail matches a renumbered remote file',
      (tester) async {
    const charging = MethodChannel('dev.fluttercommunity.plus/charging');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(charging, (_) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(charging, null));
    await mount(
        tester,
        NipaplayLargeScreenModeScope(
          isActive: true,
          child: NipaplayLargeScreenAnimeDetailPage(
              animeId: renumbered.id,
              mediaLibraryScope: remoteScope,
              animeLoader: (_) async => renumbered,
              sharedEpisodeLoader: loadRemote,
              sharedEpisodeBuilder: buildRemote),
        ),
        find.text('40%'));
    // The file belongs to the first row instead of being listed a third time.
    expect(find.text('剧集: 2'), findsOneWidget);
    expect(find.text('可播放: 1'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });

  testWidgets('secondary click targets its episode without starting playback',
      (tester) async {
    String? copied;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String;
      }
      return null;
    });
    addTearDown(() =>
        messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await mount(
        tester,
        AnimeDetailPage(animeId: anime.id, mediaLibraryScope: local),
        find.byType(ImmersiveEpisodeUnavailableBadge));
    final cards = find.byType(ImmersiveEpisodeCard);
    final menu = find.byType(ContextMenu);
    Future<void> open(Finder card) async {
      await tester.tap(card,
          kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      expect(menu, findsOneWidget);
    }

    await open(cards.last);
    expect(find.text('复制文件路径'), findsOneWidget);
    await tester.tap(find.text('复制文件路径'));
    await tester.pumpAndSettle();
    expect(copied, '${root.path}/2.mkv');
    expect(menu, findsNothing);

    await open(cards.first);
    expect(find.text('复制文件路径'), findsNothing);
    final actions = tester.widget<ContextMenu>(menu).actions;
    expect(actions.singleWhere((a) => a.label == '播放').enabled, isFalse);
    await tester.tap(find.text('复制剧集标题'));
    await tester.pumpAndSettle();
    expect(copied, 'Missing');
    await open(cards.last);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(menu, findsNothing);
    expect(cards, findsNWidgets(2));
    await open(cards.last);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    // Let the last copy notice expire.
    await tester.pump(const Duration(seconds: 3));
    expect(menu, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('television detail only counts files that still exist',
      (tester) async {
    const charging = MethodChannel('dev.fluttercommunity.plus/charging');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(charging, (_) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(charging, null));
    await mount(
        tester,
        NipaplayLargeScreenModeScope(
          isActive: true,
          child: NipaplayLargeScreenAnimeDetailPage(
            animeId: anime.id,
            mediaLibraryScope: local,
            animeLoader: (_) async => anime,
          ),
        ),
        find.textContaining('可播放: 1'));
    expect(find.text('未找到'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });
}
