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
  late Directory root;
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({
      NetworkSettings.autoRegionKey: NetworkSettings.autoRegionOverseas,
      NetworkSettings.autoRegionAtKey: DateTime.now().millisecondsSinceEpoch,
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
