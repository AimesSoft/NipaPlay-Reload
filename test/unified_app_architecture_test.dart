import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart'
    show ElevatedButton, MaterialApp, TextField;
import 'package:flutter_test/flutter_test.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:nipaplay/app/app_display_surface.dart';
import 'package:nipaplay/app/app_display_surface_scope.dart';
import 'package:nipaplay/app/adaptive_app_page_content.dart';
import 'package:nipaplay/app/app_page_component.dart';
import 'package:nipaplay/app/app_page_ids.dart';
import 'package:nipaplay/app/unified_app_actions.dart';
import 'package:nipaplay/app/unified_app_pages.dart';
import 'package:nipaplay/app/unified_app_virtual_windows.dart';
import 'package:nipaplay/app/unified_home_components.dart';
import 'package:nipaplay/app/unified_media_library_sections.dart';
import 'package:nipaplay/downloads/unified_torrent_page_model.dart';
import 'package:nipaplay/l10n/app_localizations.dart';
import 'package:nipaplay/models/playable_item.dart';
import 'package:nipaplay/models/playback_detail_context.dart';
import 'package:nipaplay/models/watch_history_model.dart';
import 'package:nipaplay/models/torrent_task.dart';
import 'package:nipaplay/media_library/adaptive_media_library_page.dart';
import 'package:nipaplay/media_library/adaptive_library_management_overview.dart';
import 'package:nipaplay/media_library/media_collection_empty_content.dart';
import 'package:nipaplay/media_library/unified_library_management_model.dart';
import 'package:nipaplay/pages/dashboard_home_page.dart';
import 'package:nipaplay/pages/account/account_page_view_model.dart';
import 'package:nipaplay/pages/external_player_console_page.dart';
import 'package:nipaplay/pages/torrent_download_page.dart';
import 'package:nipaplay/pages/webdav_browser_page.dart';
import 'package:nipaplay/playback/adaptive_playback_entry_view.dart';
import 'package:nipaplay/playback/unified_playback_entry_model.dart';
import 'package:nipaplay/providers/appearance_settings_provider.dart';
import 'package:nipaplay/providers/bottom_bar_provider.dart';
import 'package:nipaplay/providers/home_sections_settings_provider.dart';
import 'package:nipaplay/settings/adaptive_settings_scope.dart';
import 'package:nipaplay/settings/adaptive_settings_widgets.dart';
import 'package:nipaplay/services/playback_source_service.dart';
import 'package:nipaplay/themes/cupertino/cupertino_adaptive_platform_ui.dart';
import 'package:nipaplay/themes/cupertino/widgets/cupertino_bottom_sheet.dart';
import 'package:nipaplay/themes/cupertino/widgets/cupertino_library_management_overview.dart';
import 'package:nipaplay/themes/nipaplay/pages/account/material_account_page.dart';
import 'package:nipaplay/themes/theme_descriptor.dart';
import 'package:nipaplay/utils/tab_change_notifier.dart';
import 'package:nipaplay/utils/theme_notifier.dart';
import 'package:nipaplay/widgets/desktop_player_page_slot.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('unified application pages', () {
    testWidgets('application chrome inherits the selected display surface',
        (tester) async {
      AppDisplaySurface? observedSurface;
      final themeContext = ThemeBuildContext(
        themeNotifier: ThemeNotifier(),
        navigatorKey: GlobalKey<NavigatorState>(),
        launchFilePath: null,
        environment: const ThemeEnvironment(
          isDesktop: false,
          isPhone: true,
          isWeb: false,
        ),
        locale: const Locale('zh'),
        supportedLocales: const <Locale>[Locale('zh')],
        localizationsDelegates: const <LocalizationsDelegate<dynamic>>[],
        settings: const <String, dynamic>{},
        overlayBuilder: (child) => child,
        homeBuilders: <AppDisplaySurface, Widget Function()>{
          AppDisplaySurface.phone: () => Builder(
                builder: (context) {
                  observedSurface = AppDisplaySurfaceScope.of(context);
                  return const SizedBox.shrink();
                },
              ),
        },
      );

      await tester.pumpWidget(themeContext.buildHome(AppDisplaySurface.phone));

      expect(observedSurface, AppDisplaySurface.phone);
    });

    test('settings is an action instead of a primary destination', () {
      final pages = buildUnifiedAppPages(
        availability: const AppPageAvailability(
          showWebDAV: false,
          showDownloader: false,
        ),
      );

      expect(
        pages.map((page) => page.id),
        <String>[
          AppPageIds.home,
          AppPageIds.video,
          AppPageIds.mediaLibrary,
          AppPageIds.account,
        ],
      );
      expect(pages.any((page) => page.id == AppPageIds.settings), isFalse);
      expect(
        pages
            .where((page) => page.id != AppPageIds.video)
            .every((page) => page.actionIds.contains(AppActionIds.settings)),
        isTrue,
      );
    });

    test('optional destinations have one canonical order on every surface', () {
      final pages = buildUnifiedAppPages(
        availability: const AppPageAvailability(
          showWebDAV: true,
          showDownloader: true,
          showExternalPlayerConsole: true,
        ),
      );

      expect(
        pages.map((page) => page.id),
        AppPageIds.primaryOrder,
      );
      expect(
        AppDisplaySurface.values,
        containsAll(<AppDisplaySurface>[
          AppDisplaySurface.desktopTablet,
          AppDisplaySurface.phone,
          AppDisplaySurface.television,
        ]),
      );
    });

    test('missing optional destinations fall back to home by id', () {
      final pages = buildUnifiedAppPages(
        availability: const AppPageAvailability(
          showWebDAV: false,
          showDownloader: false,
        ),
      );

      expect(
        effectiveAppPageId(pages, AppPageIds.webdav),
        AppPageIds.home,
      );
      expect(
        effectiveAppPageId(pages, AppPageIds.video),
        AppPageIds.video,
      );
    });

    test('page titles resolve from localization data without a widget context',
        () {
      final pages = buildUnifiedAppPages(
        availability: const AppPageAvailability(
          showWebDAV: false,
          showDownloader: false,
        ),
      );
      final localizations = lookupAppLocalizations(const Locale('zh'));

      expect(pages.first.title(localizations), localizations.tabHome);
    });

    test('settings action targets one shared virtual window definition', () {
      final action = unifiedAppActionById(AppActionIds.settings);
      final window = unifiedAppVirtualWindowById(AppPageIds.settings);
      final localizations = lookupAppLocalizations(const Locale('zh'));

      expect(action?.kind, UnifiedAppActionKind.openView);
      expect(action?.targetViewId, AppPageIds.settings);
      expect(window, isNotNull);
      expect(window!.title(localizations), localizations.settingsLabel);
      expect(window.contentType, UnifiedAppViewContentType.settings);
      expect(window.layout.phoneFloatingTitle, isTrue);
    });

    test('media library has one content type for every surface', () {
      final pages = buildUnifiedAppPages(
        availability: const AppPageAvailability(
          showWebDAV: false,
          showDownloader: false,
        ),
      );
      final mediaLibrary = pages.singleWhere(
        (page) => page.id == AppPageIds.mediaLibrary,
      );

      expect(mediaLibrary.components, hasLength(1));
      expect(
        mediaLibrary.components.single.type,
        AppPageComponentType.mediaLibrary,
      );
      final built = mediaLibrary.build(
        _FakeBuildContext(),
        AppDisplaySurface.phone,
      );
      expect(built, isA<AppDisplaySurfaceScope>());
    });

    test('one registry allocates the shared WebDAV state host', () {
      const component = AppPageComponent(
        id: 'webdav-browser',
        type: AppPageComponentType.webdavBrowser,
      );

      const controls = UnifiedAppControlRegistry();
      final featureHost = controls.build(_FakeBuildContext(), component);

      expect(featureHost, isA<WebDAVBrowserPage>());
    });

    test('all feature components resolve through one state-host registry', () {
      const components = <AppPageComponent>[
        AppPageComponent(
          id: 'home-feed',
          type: AppPageComponentType.homeFeed,
        ),
        AppPageComponent(
          id: 'playback',
          type: AppPageComponentType.playback,
        ),
        AppPageComponent(
          id: 'media-library',
          type: AppPageComponentType.mediaLibrary,
        ),
        AppPageComponent(
          id: 'torrent-tasks',
          type: AppPageComponentType.torrentTasks,
        ),
        AppPageComponent(
          id: 'account',
          type: AppPageComponentType.account,
        ),
        AppPageComponent(
          id: 'external-player-console',
          type: AppPageComponentType.externalPlayerConsole,
        ),
      ];
      const controls = UnifiedAppControlRegistry();

      for (final component in components) {
        expect(controls.build(_FakeBuildContext(), component), isNotNull);
      }
      expect(
        controls.build(_FakeBuildContext(), components[0]),
        isA<DashboardHomePage>(),
      );
      expect(
        controls.build(_FakeBuildContext(), components[1]),
        isA<DesktopPlayerPageSlot>(),
      );
      expect(
        controls.build(_FakeBuildContext(), components[2]),
        isA<AdaptiveMediaLibraryPage>(),
      );
      expect(
        controls.build(_FakeBuildContext(), components[3]),
        isA<TorrentDownloadPage>(),
      );
      expect(
        controls.build(_FakeBuildContext(), components[4]),
        isA<UnifiedAccountPage>(),
      );
      expect(
        controls.build(_FakeBuildContext(), components[5]),
        isA<ExternalPlayerConsolePage>(),
      );
    });
  });

  test('home renderers consume one ordered semantic component list', () {
    SharedPreferences.setMockInitialValues(const {});
    final settings = HomeSectionsSettingsProvider();
    final components = buildUnifiedHomeComponents(
      settings: settings,
      hasTodaySeries: true,
      hasRandomRecommendations: false,
      hasLocalLibrary: true,
    );

    expect(
      components.map((component) => component.type),
      <UnifiedHomeComponentType>[
        UnifiedHomeComponentType.hero,
        UnifiedHomeComponentType.todaySeries,
        UnifiedHomeComponentType.trending,
        UnifiedHomeComponentType.continueWatching,
        UnifiedHomeComponentType.remoteLibraries,
        UnifiedHomeComponentType.localLibrary,
      ],
    );
  });

  test('playback detail source is classified before portrait rendering', () {
    expect(
      PlaybackSourceService.sourceKindForPath(
        'https://share.example/api/media/local/manage/stream?path=%2FAnime%2F01.mkv',
      ),
      PlaybackSourceKind.sharedRemoteDirectory,
    );
    expect(
      PlaybackSourceService.sourceKindForPath(
        'https://share.example/api/media/local/manage/stream?path=%2FAnime%2F01.mkv',
        animeId: 42,
      ),
      PlaybackSourceKind.sharedRemoteAnime,
    );
    expect(
      PlaybackSourceService.sourceKindForPath('jellyfin://episode-id'),
      PlaybackSourceKind.jellyfin,
    );
    expect(
      PlaybackSourceService.sourceKindForPath('emby://episode-id'),
      PlaybackSourceKind.emby,
    );
    expect(
      PlaybackSourceService.sourceKindForPath(
        'https://dandan.example/api/v1/stream/hash-id',
      ),
      PlaybackSourceKind.dandanplayRemote,
    );
    expect(
      PlaybackSourceService.sourceKindForPath(
        'http://127.0.0.1:33221/smb/stream?conn=nas&path=%2FAnime%2F01.mkv',
      ),
      PlaybackSourceKind.smb,
    );
    expect(
      PlaybackSourceService.sourceKindForPath(
        'webdav://example/Anime/01.mkv',
      ),
      PlaybackSourceKind.webDav,
    );
  });

  test('only identified local media may mount the local anime detail', () {
    final local = PlaybackSourceService.fallback(
      PlayableItem(
        videoPath: '/media/Anime/01.mkv',
        animeId: 42,
        title: 'Example',
      ),
    );
    final shared = PlaybackSourceService.fallback(
      PlayableItem(
        videoPath:
            'https://share.example/api/media/local/manage/stream?path=%2FAnime%2F01.mkv',
        animeId: 42,
        title: 'Example',
      ),
    );

    expect(local.usesLocalLibraryDetail, isTrue);
    expect(shared.usesLocalLibraryDetail, isFalse);
  });

  test('unidentified playback keeps a source episode instead of local lookup',
      () async {
    final detail = PlaybackSourceService.fallback(
      PlayableItem(
        videoPath: 'https://media.example/Anime/01.mkv',
        title: '01',
      ),
    );
    final episodes = await detail.episodeLoader();

    expect(detail.displayTitle, '未识别');
    expect(detail.usesLocalLibraryDetail, isFalse);
    expect(episodes, hasLength(1));
    expect(episodes.single.videoPath, 'https://media.example/Anime/01.mkv');
  });

  test('episode playback preserves the shared detail context', () {
    final detail = PlaybackDetailContext(
      sourceKind: PlaybackSourceKind.webDav,
      sourceLabel: 'WebDAV',
      sourceKey: 'webdav:example:/Anime',
      title: 'Example',
      isIdentified: false,
      episodeLoader: () async => const <PlaybackDetailEpisode>[],
    );
    const episode = PlaybackDetailEpisode(
      id: 'episode-2',
      videoPath: 'webdav://example/Anime/02.mkv',
      title: '02',
    );

    final item = PlayableItem.fromDetailEpisode(
      episode,
      detailContext: detail,
    );

    expect(item.detailContext, same(detail));
    expect(item.videoPath, episode.videoPath);

    const recognizedEpisode = PlaybackDetailEpisode(
      id: 'episode-3',
      videoPath: 'webdav://example/Anime/03.mkv',
      title: '03',
      animeId: 42,
    );
    final recognizedItem = PlayableItem.fromDetailEpisode(
      recognizedEpisode,
      detailContext: detail,
    );
    expect(recognizedItem.detailContext, isNull);
  });

  test('anime matching preserves source-specific detail episodes', () async {
    var loadCount = 0;
    final localFile = PlaybackDetailContext(
      sourceKind: PlaybackSourceKind.localFile,
      sourceLabel: '本地文件',
      sourceKey: 'local:/media/Anime',
      title: '01',
      isIdentified: false,
      episodeLoader: () async {
        loadCount += 1;
        return const <PlaybackDetailEpisode>[
          PlaybackDetailEpisode(
            id: 'episode-1',
            videoPath: '/media/Anime/01.mkv',
            title: '01',
          ),
        ];
      },
    );

    final matched = localFile.withAnimeMatch(
      animeId: 42,
      title: 'Example',
    );
    final episodes = await matched.episodeLoader();

    expect(matched.sourceKind, PlaybackSourceKind.localLibrary);
    expect(matched.sourceLabel, '本地媒体库');
    expect(matched.sourceKey, 'local:/media/Anime:anime:42');
    expect(matched.title, 'Example');
    expect(matched.animeId, 42);
    expect(matched.isIdentified, isTrue);
    expect(matched.usesLocalLibraryDetail, isTrue);
    expect(episodes.single.videoPath, '/media/Anime/01.mkv');
    expect(loadCount, 1);

    final webDav = PlaybackDetailContext(
      sourceKind: PlaybackSourceKind.webDav,
      sourceLabel: 'WebDAV',
      sourceKey: 'webdav:example:/Anime',
      title: '01',
      isIdentified: false,
      episodeLoader: () async => const <PlaybackDetailEpisode>[],
    ).withAnimeMatch(animeId: 42);

    expect(webDav.sourceKind, PlaybackSourceKind.webDav);
    expect(webDav.sourceLabel, 'WebDAV');
    expect(webDav.usesLocalLibraryDetail, isFalse);
  });

  test('account model owns shared labels and action availability', () {
    var loginCount = 0;
    var syncCount = 0;
    final tokenController = TextEditingController();
    final dandanplay = DandanplayAccountViewModel(
      isLoggedIn: false,
      username: '未登录',
      avatarUrl: null,
      isLoading: false,
      onLogin: () => loginCount++,
      onRegister: () {},
      onLogout: () {},
      onDeleteAccount: () {},
    );
    final bangumi = BangumiAccountViewModel(
      isAuthorized: false,
      userInfo: null,
      isDandanplayLoggedIn: false,
      dandanLinkedInfo: null,
      dandanLinkedExpireTime: null,
      isRequestingDandanAuth: false,
      isRefreshingDandanStatus: false,
      isLoading: false,
      isSyncing: false,
      syncStatus: '',
      lastSyncTime: null,
      tokenController: tokenController,
      onRequestDandanAuth: () {},
      onOpenDandanManage: () {},
      onRefreshDandanStatus: () {},
      onSaveToken: () {},
      onClearToken: () {},
      onSync: () => syncCount++,
      onFullSync: () {},
      onTestConnection: () {},
      onClearCache: () {},
      onOpenDandanHelp: () {},
      onOpenNipaplayHelp: () {},
      onOpenTokenPage: () {},
    );

    expect(dandanplay.actions.map((action) => action.label), [
      '立即登录',
      '注册新账号',
    ]);
    dandanplay.actions.first.onPressed!();
    expect(loginCount, 1);
    expect(bangumi.requestDandanAuthAction.onPressed, isNull);
    expect(bangumi.syncActions.first.label, '增量同步');
    bangumi.syncActions.first.onPressed!();
    expect(syncCount, 1);
    tokenController.dispose();
  });

  test('media library sections share stable ids and ordering', () {
    final sections = buildUnifiedMediaLibrarySections(
      const MediaLibraryAvailability(
        showLocal: true,
        showWebDAVLibrary: true,
        showWebDAVManagement: true,
        showSMBLibrary: true,
        showSMBManagement: true,
        showShared: true,
        showDandanplay: true,
        showJellyfin: true,
        showEmby: true,
      ),
    );

    expect(sections.first.id, MediaLibrarySectionIds.local);
    expect(sections[1].id, MediaLibrarySectionIds.localManagement);
    expect(sections.last.id, MediaLibrarySectionIds.emby);
    expect(
      sections.first.contentType,
      UnifiedMediaLibraryContentType.mediaCollection,
    );
    expect(sections.first.source, UnifiedMediaLibrarySource.local);
    expect(
      sections.last.server,
      UnifiedMediaLibraryServer.emby,
    );
    expect(
      mediaLibrarySectionIndexById(
        sections,
        MediaLibrarySectionIds.sharedManagement,
      ),
      greaterThan(0),
    );
  });

  testWidgets('phone library management renders one item model in both views',
      (tester) async {
    final appearanceSettings = AppearanceSettingsProvider();
    addTearDown(appearanceSettings.dispose);
    const items = <UnifiedLibraryManagementItem>[
      UnifiedLibraryManagementItem(
        id: 'library-a',
        title: '动画目录',
        subtitle: '/media/anime',
        icon: LibraryManagementIcon.folder,
        onOpen: null,
      ),
    ];

    Future<void> pump(LibraryManagementViewMode viewMode) {
      return tester.pumpWidget(
        ChangeNotifierProvider(
          create: (_) => AppearanceSettingsProvider(),
          child: CupertinoApp(
            home: CupertinoPageScaffold(
              child: CupertinoLibraryManagementOverview(
                items: items,
                viewMode: viewMode,
                emptyTitle: '没有目录',
                emptySubtitle: '请添加目录',
              ),
            ),
          ),
        ),
      );
    }

    await pump(LibraryManagementViewMode.icons);
    expect(find.byType(GridView), findsOneWidget);
    expect(find.text('动画目录'), findsOneWidget);

    await pump(LibraryManagementViewMode.list);
    expect(find.byType(ListView), findsOneWidget);
    expect(find.text('动画目录'), findsOneWidget);
  });

  testWidgets('desktop library management honors the shared view mode',
      (tester) async {
    final appearanceSettings = AppearanceSettingsProvider();
    addTearDown(appearanceSettings.dispose);

    Future<void> pump(LibraryManagementViewMode viewMode) {
      return tester.pumpWidget(
        ChangeNotifierProvider(
          create: (_) => AppearanceSettingsProvider(),
          child: MaterialApp(
            home: AppDisplaySurfaceScope(
              surface: AppDisplaySurface.desktopTablet,
              child: SizedBox(
                width: 900,
                height: 600,
                child: AdaptiveLibraryManagementOverview(
                  items: const [
                    UnifiedLibraryManagementItem(
                      id: 'a',
                      title: '目录 A',
                      subtitle: '/media/a',
                      icon: LibraryManagementIcon.folder,
                      onOpen: null,
                    ),
                    UnifiedLibraryManagementItem(
                      id: 'b',
                      title: '目录 B',
                      subtitle: '/media/b',
                      icon: LibraryManagementIcon.folder,
                      onOpen: null,
                    ),
                  ],
                  viewMode: viewMode,
                  emptyContent: const LibraryManagementEmptyContent(
                    title: '没有目录',
                    subtitle: '请添加目录',
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    await pump(LibraryManagementViewMode.icons);
    expect(find.byType(SingleChildScrollView), findsOneWidget);
    expect(find.text('目录 A'), findsOneWidget);

    await pump(LibraryManagementViewMode.list);
    expect(find.byType(ListView), findsOneWidget);
    expect(find.text('目录 B'), findsOneWidget);
  });

  test('media library source filtering is shared by every renderer', () {
    final now = DateTime(2026, 7, 10);
    WatchHistoryItem item(String filePath, int animeId, {int minutes = 0}) {
      return WatchHistoryItem(
        filePath: filePath,
        animeName: 'Anime $animeId',
        animeId: animeId,
        watchProgress: 0,
        lastPosition: 0,
        duration: 0,
        lastWatchTime: now.add(Duration(minutes: minutes)),
      );
    }

    final history = <WatchHistoryItem>[
      item('/media/local-a.mkv', 1),
      item('/media/local-b.mkv', 1, minutes: 2),
      item('webdav://server/show.mkv', 2),
      item('smb://server/show.mkv', 3),
      item('jellyfin://item', 4),
      item('http://host/api/media/local/share/id', 5),
    ];

    expect(
      mediaLibraryLatestItemsByAnime(
        history,
        UnifiedMediaLibrarySource.local,
      ).single.filePath,
      '/media/local-b.mkv',
    );
    expect(
      mediaLibraryLatestItemsByAnime(
        history,
        UnifiedMediaLibrarySource.webdav,
      ).single.animeId,
      2,
    );
    expect(
      mediaLibraryLatestItemsByAnime(
        history,
        UnifiedMediaLibrarySource.smb,
      ).single.animeId,
      3,
    );
  });

  test('media collection empty content is shared by both renderers', () {
    final local = mediaCollectionEmptyContent(
      UnifiedMediaLibrarySource.local,
      sourceLabel: '本地媒体库',
    );
    final webdav = mediaCollectionEmptyContent(
      UnifiedMediaLibrarySource.webdav,
      sourceLabel: 'WebDAV媒体库',
    );

    expect(local.title, '本地媒体库为空');
    expect(local.subtitle, contains('观看或扫描识别'));
    expect(webdav.subtitle, contains('WebDAV 刮削'));
  });

  test('torrent search and sorting use one shared model', () {
    TorrentTask task(int id, String name, int progress) {
      return TorrentTask(
        id: id,
        infoHash: 'hash-$id',
        name: name,
        outputFolder: '/downloads/$name',
        state: 'live',
        progressBytes: progress,
        uploadedBytes: 0,
        totalBytes: 100,
        finished: false,
        downloadSpeedBytesPerSecond: 0,
        uploadSpeedBytesPerSecond: 0,
        error: null,
      );
    }

    final tasks = [task(1, 'Beta', 75), task(2, 'Alpha', 25)];
    expect(
      buildUnifiedTorrentVisibleTasks(
        tasks: tasks,
        scanSummaries: const {},
        query: '',
        sort: UnifiedTorrentTaskSort.name,
      ).map((item) => item.name),
      ['Alpha', 'Beta'],
    );
    expect(
      buildUnifiedTorrentVisibleTasks(
        tasks: tasks,
        scanSummaries: const {},
        query: 'beta',
        sort: UnifiedTorrentTaskSort.latest,
      ).single.id,
      1,
    );
  });

  test('torrent task and dialogs expose shared semantic data', () {
    const task = TorrentTask(
      id: 7,
      infoHash: 'hash-7',
      name: 'Example',
      outputFolder: '/downloads/example',
      state: 'completed',
      progressBytes: 100,
      uploadedBytes: 0,
      totalBytes: 100,
      finished: true,
      downloadSpeedBytesPerSecond: 0,
      uploadSpeedBytesPerSecond: 0,
      error: null,
    );
    var played = false;
    final item = UnifiedTorrentTaskItemViewModel(
      task: task,
      scanSummary: null,
      isAutoScanning: false,
      isAutoScanned: true,
      actions: [
        UnifiedTorrentTaskActionViewModel(
          action: UnifiedTorrentTaskAction.play,
          label: '播放',
          onPressed: () => played = true,
        ),
      ],
    );
    const deleteDialog = TorrentDeleteDialogViewModel(task: task);

    expect(item.primaryAction.label, '播放');
    expect(item.primaryAction.onPressed, isNotNull);
    item.primaryAction.onPressed!();
    expect(played, isTrue);
    expect(item.scanStatusText, '已加入媒体库');
    expect(deleteDialog.title, '删除任务和文件');
    expect(deleteDialog.message, contains('Example'));
    expect(formatTorrentBytes(1024), '1.00 KB');
  });

  test('navigation requests carry stable page and section ids', () {
    final notifier = TabChangeNotifier();

    notifier.changePage(AppPageIds.video);
    expect(notifier.targetPageId, AppPageIds.video);
    expect(notifier.targetTabIndex, isNull);

    notifier.changeToMediaLibrarySection(
      MediaLibrarySectionIds.localManagement,
    );
    expect(notifier.targetPageId, AppPageIds.mediaLibrary);
    expect(
      notifier.targetMediaLibrarySectionId,
      MediaLibrarySectionIds.localManagement,
    );
  });

  testWidgets('desktop playback actions fit a resized or detached window',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    var taps = 0;
    for (final detached in [false, true]) {
      for (final width in [800.0, 320.0, 1080.0]) {
        tester.view.physicalSize = Size(width, 480);
        await tester.pumpWidget(
          MaterialApp(
            home: AppDisplaySurfaceScope(
              surface: AppDisplaySurface.desktopTablet,
              child: AdaptivePlaybackEntryView(
                content: unifiedPlaybackEntryContent,
                mascotScale: const AlwaysStoppedAnimation<double>(1),
                onMascotTap: () {},
                onSelectFile: () => taps++,
                onAddMedia: () {},
                onOpenUrlInput: () => taps++,
                detachedPlayer: detached,
                onLocateDetachedPlayer: () => taps++,
                onReturnDetachedPlayer: () => taps++,
              ),
            ),
          ),
        );
        expect(tester.takeException(), isNull);
        for (final label in detached ? ['定位独立窗口', '移回主窗口'] : ['选择文件', '输入链接']) {
          final action = find.text(label);
          await tester.ensureVisible(action);
          await tester.pumpAndSettle();
          final bounds = tester.getRect(action);
          expect(bounds.left, greaterThanOrEqualTo(0));
          expect(bounds.right, lessThanOrEqualTo(width));
          await tester.tap(action);
        }
      }
    }
    expect(taps, 12);
  });

  testWidgets('playback entry builds Cupertino controls on phone',
      (tester) async {
    await tester.pumpWidget(
      CupertinoApp(
        home: AppDisplaySurfaceScope(
          surface: AppDisplaySurface.phone,
          child: AdaptivePlaybackEntryView(
            content: unifiedPlaybackEntryContent,
            mascotScale: const AlwaysStoppedAnimation<double>(1),
            onMascotTap: () {},
            onSelectFile: () {},
            onAddMedia: () {},
            onOpenUrlInput: () {},
          ),
        ),
      ),
    );

    expect(find.byType(CupertinoButton), findsWidgets);
    expect(find.byType(CupertinoTextField), findsNothing);
    expect(find.byType(TextField), findsNothing);
  });

  testWidgets('television playback entry only offers URL and add media',
      (tester) async {
    var selectFileCount = 0;
    var addMediaCount = 0;
    var openUrlCount = 0;

    await tester.pumpWidget(
      MaterialApp(
        home: AppDisplaySurfaceScope(
          surface: AppDisplaySurface.television,
          child: AdaptivePlaybackEntryView(
            content: unifiedPlaybackEntryContent,
            mascotScale: const AlwaysStoppedAnimation<double>(1),
            onMascotTap: () {},
            onSelectFile: () => selectFileCount += 1,
            onAddMedia: () => addMediaCount += 1,
            onOpenUrlInput: () => openUrlCount += 1,
          ),
        ),
      ),
    );

    expect(find.text('选择文件'), findsNothing);
    expect(find.text(unifiedPlaybackEntryContent.selectFileDescription),
        findsNothing);
    expect(find.text(unifiedPlaybackEntryContent.enterUrlDescription),
        findsOneWidget);
    expect(find.text('输入链接'), findsOneWidget);
    expect(find.text('添加媒体'), findsOneWidget);

    await tester.tap(find.text('输入链接'));
    await tester.tap(find.text('添加媒体'));
    expect(openUrlCount, 1);
    expect(addMediaCount, 1);
    expect(selectFileCount, 0);
  });

  testWidgets('playback URL popup builds one adaptive phone form',
      (tester) async {
    final controller = TextEditingController();
    final focusNode = FocusNode();
    final submitting = ValueNotifier<bool>(false);
    addTearDown(controller.dispose);
    addTearDown(focusNode.dispose);
    addTearDown(submitting.dispose);

    await tester.pumpWidget(
      CupertinoApp(
        home: AppDisplaySurfaceScope(
          surface: AppDisplaySurface.phone,
          child: AdaptivePlaybackUrlDialogContent(
            content: unifiedPlaybackEntryContent,
            controller: controller,
            focusNode: focusNode,
            isSubmitting: submitting,
            onPaste: () {},
            onEditOneTimeUserAgent: () {},
            onPlay: () async => false,
          ),
        ),
      ),
    );

    expect(find.byType(CupertinoTextField), findsOneWidget);
    expect(find.byType(TextField), findsNothing);
  });

  test('phone renderer can force Cupertino controls on Android', () {
    PlatformInfo.setPlatformOverride(PlatformOverride.android);
    PlatformInfo.setPreferCupertinoControls(true);
    addTearDown(() {
      PlatformInfo.setPreferCupertinoControls(false);
      PlatformInfo.clearPlatformOverride();
    });

    expect(PlatformInfo.isAndroid, isTrue);
    expect(PlatformInfo.prefersCupertinoControls, isTrue);
    expect(PlatformInfo.isIOS26OrHigher(), isFalse);
  });

  testWidgets('non-iOS 26 phones use liquid glass adaptive controls',
      (tester) async {
    PlatformInfo.setPlatformOverride(PlatformOverride.android);
    PlatformInfo.setPreferCupertinoControls(true);
    addTearDown(() {
      PlatformInfo.setPreferCupertinoControls(false);
      PlatformInfo.clearPlatformOverride();
    });

    await tester.pumpWidget(
      CupertinoApp(
        home: AppDisplaySurfaceScope(
          surface: AppDisplaySurface.phone,
          child: Column(
            children: [
              AdaptiveButton(
                label: 'Action',
                onPressed: () {},
              ),
              AdaptiveSwitch(value: true, onChanged: (_) {}),
              AdaptiveSlider(value: 0.5, onChanged: (_) {}),
              AdaptiveSegmentedControl(
                labels: const ['One', 'Two'],
                selectedIndex: 0,
                onValueChanged: (_) {},
              ),
            ],
          ),
        ),
      ),
    );

    expect(find.byType(GlassButton), findsWidgets);
    expect(find.byType(GlassSwitch), findsOneWidget);
    expect(find.byType(GlassSlider), findsOneWidget);
    expect(find.byType(GlassSegmentedControl), findsOneWidget);
    expect(find.byType(CupertinoButton), findsNothing);
    expect(find.byType(ElevatedButton), findsNothing);
  });

  testWidgets('phone settings tiles only hide requested switches on iOS 26',
      (tester) async {
    Widget buildTile() {
      return CupertinoApp(
        home: AdaptiveSettingsScope(
          style: AdaptiveSettingsStyle.phone,
          child: AdaptiveSettingsTile.toggle(
            title: 'Toggle',
            value: true,
            onChanged: (_) {},
            hideNativeIOS26Switch: true,
          ),
        ),
      );
    }

    PlatformInfo.setPlatformOverride(PlatformOverride.ios, iosVersion: 26);
    addTearDown(PlatformInfo.clearPlatformOverride);

    await tester.pumpWidget(buildTile());

    expect(find.byType(AdaptiveSwitch), findsNothing);
    expect(
      find.byWidgetPredicate(
        (widget) =>
            widget is SizedBox && widget.width == 51 && widget.height == 31,
      ),
      findsOneWidget,
    );

    PlatformInfo.setPlatformOverride(PlatformOverride.ios, iosVersion: 18);
    await tester.pumpWidget(buildTile());

    expect(find.byType(AdaptiveSwitch), findsOneWidget);
  });

  testWidgets('Cupertino bottom sheet keeps child navigation inside the sheet',
      (tester) async {
    final bottomBar = BottomBarProvider();

    await tester.pumpWidget(
      ChangeNotifierProvider<BottomBarProvider>.value(
        value: bottomBar,
        child: CupertinoApp(
          home: Builder(
            builder: (context) => CupertinoButton(
              key: const Key('open-sheet'),
              onPressed: () {
                CupertinoBottomSheet.showPage<void>(
                  context: context,
                  title: 'Settings',
                  rootPageBuilder: (sheetContext) => Center(
                    child: CupertinoButton(
                      key: const Key('open-child'),
                      onPressed: () {
                        CupertinoBottomSheetPageNavigator.push<void>(
                          sheetContext,
                          title: 'Child settings',
                          builder: (_) => const AdaptiveSettingsScope(
                            style: AdaptiveSettingsStyle.phone,
                            child: AdaptiveSettingsPage(
                              children: [
                                Text(
                                  'Child page',
                                  key: Key('sheet-child'),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                      child: const Text('Open child'),
                    ),
                  ),
                );
              },
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.byKey(const Key('open-sheet')));
    await tester.pumpAndSettle();

    expect(bottomBar.isBottomBarVisible, isFalse);
    expect(find.byType(CupertinoBottomSheet), findsOneWidget);
    expect(find.byType(CupertinoBottomSheetPageNavigator), findsOneWidget);
    expect(find.text('Settings'), findsOneWidget);
    expect(
      find.byKey(
        const ValueKey<String>('cupertino-bottom-sheet-top-scrim'),
      ),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const Key('open-child')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('sheet-child')), findsOneWidget);
    expect(find.text('Child settings'), findsOneWidget);
    expect(find.text('Settings'), findsNothing);
    expect(find.byType(AdaptiveScaffold), findsNothing);
    expect(find.byType(CupertinoBottomSheet), findsOneWidget);
    expect(
      find.byKey(
        const ValueKey<String>('cupertino-bottom-sheet-top-scrim'),
      ),
      findsOneWidget,
    );

    Navigator.of(tester.element(find.byKey(const Key('sheet-child')))).pop();
    await tester.pumpAndSettle();
    expect(find.text('Settings'), findsOneWidget);
    expect(find.text('Child settings'), findsNothing);

    Navigator.of(
      tester.element(find.byKey(const Key('open-child'))),
      rootNavigator: true,
    ).pop();
    await tester.pumpAndSettle();
    expect(bottomBar.isBottomBarVisible, isTrue);
  });
}

class _FakeBuildContext extends Fake implements BuildContext {}
