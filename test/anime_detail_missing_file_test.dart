import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/app/app_display_surface.dart';
import 'package:nipaplay/app/app_display_surface_scope.dart';
import 'package:nipaplay/models/bangumi_model.dart';
import 'package:nipaplay/models/watch_history_database.dart';
import 'package:nipaplay/models/watch_history_model.dart';
import 'package:nipaplay/pages/anime_detail_page.dart';
import 'package:nipaplay/providers/appearance_settings_provider.dart';
import 'package:nipaplay/services/quarterly_review_cache.dart';
import 'package:nipaplay/themes/nipaplay/widgets/immersive_episode_rail.dart';
import 'package:nipaplay/utils/storage_service.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationDocumentsPath() async => path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const animeId = -1232;
  late Directory temp;
  late PathProviderPlatform previousPaths;

  setUpAll(() async {
    final anime = BangumiAnime(
      id: animeId,
      name: 'Test title',
      nameCn: 'Test title',
      imageUrl: '',
      summary: 'Summary',
      tags: const [],
      language: 'zh',
      episodeList: [
        EpisodeData(id: 1, title: '第1话 已删除'),
        EpisodeData(id: 2, title: '第2话 还在'),
      ],
    );
    SharedPreferences.setMockInitialValues({
      'macos_storage_migration_completed': true,
      'macos_storage_migration_version': 1,
      'bangumi_detail_$animeId': jsonEncode({
        'timestamp': DateTime.now().millisecondsSinceEpoch,
        'animeDetail': anime.toJson(),
      }),
    });
    temp = await Directory.systemTemp.createTemp('detail_missing_file_');
    previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(temp.path);
    StorageService.debugAppStorageDirectoryOverride = temp;
    final present = await File('${temp.path}/02.mkv').create();
    final db = await WatchHistoryDatabase.instance.database;
    for (final (id, path) in [
      (1, '${temp.path}/01.mkv'),
      (2, present.path),
    ]) {
      await db.insert('watch_history', {
        'file_path': path,
        'media_key': 'identity:$path',
        'anime_name': 'Test title',
        'episode_title': '第$id话',
        'anime_id': animeId,
        'episode_id': id,
        'watch_progress': 0.0,
        'last_position': 0,
        'duration': 0,
        'last_watch_time': '2026-12-20T00:00:00.000',
        'is_from_scan': 1,
      });
    }
    await WatchHistoryManager.initialize();
    await QuarterlyReviewCache.instance.load();
  });

  tearDownAll(() async {
    QuarterlyReviewCache.instance.dispose();
    await WatchHistoryDatabase.instance.close();
    PathProviderPlatform.instance = previousPaths;
    StorageService.debugAppStorageDirectoryOverride = null;
    await temp.delete(recursive: true);
  });

  testWidgets('a scanned episode whose file was deleted is unavailable',
      (tester) async {
    tester.view
      ..physicalSize = const Size(1280, 800)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final appearance = _TestAppearance();
    addTearDown(appearance.dispose);
    await tester.pumpWidget(
      ChangeNotifierProvider<AppearanceSettingsProvider>.value(
        value: appearance,
        child: const AppDisplaySurfaceScope(
          surface: AppDisplaySurface.desktopTablet,
          child: MaterialApp(
            home: Scaffold(
              body: AnimeDetailPage(
                animeId: animeId,
                renderInWindowScaffold: false,
              ),
            ),
          ),
        ),
      ),
    );
    // Database and file checks need real time between frames.
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 100));
    }

    ImmersiveEpisodeCard card(String label) => tester.widget(
          find.byWidgetPredicate(
            (widget) =>
                widget is ImmersiveEpisodeCard &&
                widget.episodeLabel.startsWith(label),
          ),
        );
    expect(card('第1话').isUnavailable, isTrue);
    expect(card('第2话').isUnavailable, isFalse);
    expect(find.byType(ImmersiveEpisodeUnavailableBadge), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 3));
  });
}

class _TestAppearance extends ChangeNotifier
    implements AppearanceSettingsProvider {
  @override
  AnimeCardAction get animeCardAction => AnimeCardAction.synopsis;

  @override
  bool get enablePageAnimation => false;

  @override
  bool get enableWidgetBlurEffect => false;

  @override
  bool get enableMediaDetailLiquidGlass => true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
