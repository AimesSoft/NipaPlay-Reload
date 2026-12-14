import 'package:nipaplay/widgets/lazy_page_stack.dart';
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:nipaplay/app/app_navigation_scope.dart';
import 'package:nipaplay/app/app_display_surface.dart';
import 'package:nipaplay/app/app_page_ids.dart';
import 'package:nipaplay/app/app_size_class_scope.dart';
import 'package:nipaplay/app/unified_app_pages.dart';
import 'package:nipaplay/l10n/l10n.dart';
import 'package:nipaplay/plugins/plugin_service.dart';
import 'package:nipaplay/providers/bottom_bar_provider.dart';
import 'package:nipaplay/providers/service_provider.dart';
import 'package:nipaplay/providers/downloader_settings_provider.dart';
import 'package:nipaplay/providers/webdav_quick_access_provider.dart';
import 'package:nipaplay/services/external_player_console_service.dart';
import 'package:nipaplay/services/file_association_service.dart';
import 'package:nipaplay/themes/nipaplay/widgets/blur_snackbar.dart';
import 'package:nipaplay/themes/cupertino/cupertino_adaptive_platform_ui.dart';
import 'package:nipaplay/themes/cupertino/cupertino_imports.dart';
import 'package:nipaplay/themes/cupertino/utils/cupertino_bottom_navigation_style.dart';
import 'package:nipaplay/themes/cupertino/utils/cupertino_glass_navigation_insets.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:nipaplay/themes/cupertino/widgets/cupertino_app_page_actions.dart';
import 'package:nipaplay/themes/cupertino/widgets/cupertino_page_actions_scope.dart';
import 'package:nipaplay/themes/cupertino/widgets/cupertino_bounce_wrapper.dart';
import 'package:nipaplay/themes/cupertino/widgets/cupertino_vertical_glass_tab_bar.dart';
import 'package:nipaplay/themes/cupertino/widgets/android_liquid_nav.dart';
import 'package:nipaplay/utils/android_storage_helper.dart';
import 'package:nipaplay/themes/nipaplay/widgets/background_with_blur.dart';
import 'package:nipaplay/utils/app_accent_color.dart';
import 'package:nipaplay/utils/globals.dart' as globals;
import 'package:nipaplay/utils/tab_change_notifier.dart';
import 'package:nipaplay/utils/launch_file_handler.dart';
import 'package:nipaplay/utils/system_window_traits.dart';
import 'package:nipaplay/utils/video_player_state.dart';
import 'package:path/path.dart' as path;
import 'package:provider/provider.dart';

const _lightPhoneNavigationGlassSettings = LiquidGlassSettings(
  thickness: 30,
  blur: 6,
  chromaticAberration: 0.2,
  lightIntensity: 0.62,
  refractiveIndex: 1.5,
  saturation: 1.05,
  ambientStrength: 0.65,
  glassColor: Color(0x70FFFFFF),
  backerColor: Color(0xA6FFFFFF),
  whitenStrength: 0.25,
  whitenGated: false,
);

const _darkPhoneNavigationGlassSettings = LiquidGlassSettings(
  thickness: 30,
  blur: 6,
  chromaticAberration: 0.2,
  lightIntensity: 0.45,
  refractiveIndex: 1.5,
  saturation: 0.9,
  ambientStrength: 0.35,
  glassColor: Color(0x52000000),
  backerColor: Color(0x99000000),
);

class CupertinoMainPage extends StatefulWidget {
  const CupertinoMainPage({super.key, this.launchFilePath});

  final String? launchFilePath;

  @override
  State<CupertinoMainPage> createState() => _CupertinoMainPageState();
}

class _CupertinoMainPageState extends State<CupertinoMainPage> {
  String _selectedPageId = AppPageIds.home;
  bool _showWebDAV = false;
  bool _showDownloader = false;
  int _androidSdkVersion = 0;
  bool _didApplyInitialPage = false;
  final Map<String, CupertinoPageActionsController> _pageActionControllers = {};
  CupertinoPageActionsController _actionsFor(String id) =>
      _pageActionControllers.putIfAbsent(
          id, CupertinoPageActionsController.new);

  TabChangeNotifier? _tabChangeNotifier;
  StreamSubscription<String>? _fileAssociationSubscription;
  StreamSubscription<String>? _fileAssociationErrorSubscription;
  WebDAVQuickAccessProvider? _webdavProvider;
  DownloaderSettingsProvider? _downloaderProvider;
  PluginService? _pluginService;

  final Map<String, GlobalKey<CupertinoBounceWrapperState>> _bounceKeys =
      <String, GlobalKey<CupertinoBounceWrapperState>>{};

  List<UnifiedAppPage> get _pages => buildUnifiedAppPages(
        availability: AppPageAvailability(
          showWebDAV: _showWebDAV,
          showDownloader: _showDownloader,
          showExternalPlayerConsole:
              ExternalPlayerConsoleService.isSupportedPlatform,
        ),
      );

  int get _selectedIndex {
    final index = appPageIndexById(_pages, _selectedPageId);
    return index < 0 ? 0 : index;
  }

  GlobalKey<CupertinoBounceWrapperState> _bounceKey(String pageId) {
    return _bounceKeys.putIfAbsent(
      pageId,
      () => GlobalKey<CupertinoBounceWrapperState>(),
    );
  }

  @override
  void initState() {
    super.initState();
    SystemWindowTraitsObserver.instance
      ..ensureStarted()
      ..traits.addListener(_handleWindowTraitsChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _initialize());
    unawaited(_loadAndroidSdkVersion());
  }

  Future<void> _loadAndroidSdkVersion() async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      final sdk = await AndroidStorageHelper.getAndroidSDKVersion();
      if (mounted && sdk != _androidSdkVersion) {
        setState(() => _androidSdkVersion = sdk);
      }
    } catch (_) {
      // Keep the Flutter liquid-glass fallback when the SDK probe fails.
    }
  }

  Future<void> _initialize() async {
    if (!mounted) return;

    _tabChangeNotifier = context.read<TabChangeNotifier>()
      ..addListener(_handleNavigationRequest);
    _webdavProvider = context.read<WebDAVQuickAccessProvider>()
      ..addListener(_handleWebDAVChanged);
    await _webdavProvider?.loadSettings();
    if (!mounted) return;

    _downloaderProvider = context.read<DownloaderSettingsProvider>()
      ..addListener(_handleDownloaderChanged);
    _pluginService = context.read<PluginService>()
      ..addListener(_handleDownloaderChanged);
    PluginService.setBuildContext(context);

    final downloader = _downloaderProvider;
    setState(() {
      _showWebDAV = _webdavProvider?.showWebDAVTab ?? false;
      _showDownloader = globals.isDownloaderSupportedPlatform &&
          (downloader == null || !downloader.isLoaded || downloader.enabled);
      _applyInitialPage();
    });
    _playBounce(_selectedPageId);
    _initializeFileAssociationListeners();
    final launchPath = widget.launchFilePath;
    final playbackReady = launchPath == null
        ? Future<void>.value()
        : _handleLaunchFile(launchPath);
    unawaited(ServiceProvider.scanService.startStartupRefresh(
      playbackReady: playbackReady,
    ));
  }

  void _initializeFileAssociationListeners() {
    if (kIsWeb) return;
    if (Platform.isAndroid || Platform.isIOS) {
      _fileAssociationSubscription ??=
          FileAssociationService.openFileStream.listen((filePath) {
        unawaited(_handleLaunchFile(filePath));
      });
    }
    if (Platform.isIOS) {
      _fileAssociationErrorSubscription ??=
          FileAssociationService.openFileErrorStream.listen((message) {
        if (mounted) BlurSnackBar.show(context, message);
      });
    }
  }

  Future<void> _handleLaunchFile(String filePath) async {
    if (!await FileAssociationService.validateFilePath(filePath)) {
      if (mounted) {
        BlurSnackBar.show(context, '无法播放启动文件: ${path.basename(filePath)}');
      }
      return;
    }
    if (!mounted) return;
    await LaunchFileHandler.handle(
      filePath,
      onError: (message) {
        if (mounted) BlurSnackBar.show(context, message);
      },
    );
  }

  void _applyInitialPage() {
    if (_didApplyInitialPage) return;
    _didApplyInitialPage = true;
    _selectedPageId = effectiveAppPageId(
      _pages,
      _webdavProvider?.effectiveDefaultHomeTab,
    );
  }

  void _handleWebDAVChanged() {
    if (!mounted) return;
    final show = _webdavProvider?.showWebDAVTab ?? false;
    if (show == _showWebDAV) return;
    setState(() {
      _showWebDAV = show;
      _selectedPageId = effectiveAppPageId(_pages, _selectedPageId);
    });
  }

  void _handleDownloaderChanged() {
    if (!mounted) return;
    final provider = _downloaderProvider;
    if (provider == null || !provider.isLoaded) return;
    final show = globals.isDownloaderSupportedPlatform && provider.enabled;
    if (show == _showDownloader) return;
    setState(() {
      _showDownloader = show;
      _selectedPageId = effectiveAppPageId(_pages, _selectedPageId);
    });
  }

  void _handleWindowTraitsChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    SystemWindowTraitsObserver.instance.traits
        .removeListener(_handleWindowTraitsChanged);
    _tabChangeNotifier?.removeListener(_handleNavigationRequest);
    _fileAssociationSubscription?.cancel();
    _fileAssociationErrorSubscription?.cancel();
    _webdavProvider?.removeListener(_handleWebDAVChanged);
    _downloaderProvider?.removeListener(_handleDownloaderChanged);
    _pluginService?.removeListener(_handleDownloaderChanged);
    for (final controller in _pageActionControllers.values) {
      controller.dispose();
    }
    super.dispose();
  }

  void _handleNavigationRequest() {
    final notifier = _tabChangeNotifier;
    if (notifier == null) return;
    final pageId = notifier.targetPageId ??
        AppPageIds.fromLegacyIndex(notifier.targetTabIndex ?? -1);
    if (pageId == null) return;
    _selectPage(pageId);
    notifier.clearMainTabIndex();
  }

  void _selectPage(String pageId) {
    final effectiveId = effectiveAppPageId(_pages, pageId);
    if (effectiveId == _selectedPageId) return;
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => _selectedPageId = effectiveId);
    _playBounce(effectiveId);
  }

  void _selectIndex(int index) {
    final pages = _pages;
    if (index < 0 || index >= pages.length) return;
    _selectPage(pages[index].id);
  }

  void _playBounce(String pageId) {
    Future<void>.delayed(const Duration(milliseconds: 50), () {
      if (!mounted || pageId != _selectedPageId) return;
      CupertinoBounceWrapper.playAnimation(_bounceKey(pageId));
    });
  }

  List<BottomNavigationBarItem> _buildCupertinoItems(
    BuildContext context,
    List<UnifiedAppPage> pages,
  ) {
    return pages
        .map(
          (page) => BottomNavigationBarItem(
            icon: Icon(page.phoneActiveIcon),
            activeIcon: Icon(page.phoneActiveIcon),
            label: page.title(context.l10n),
          ),
        )
        .toList(growable: false);
  }

  List<AdaptiveNavigationDestination> _buildNativeItems(
    BuildContext context,
    List<UnifiedAppPage> pages,
  ) {
    return pages
        .map(
          (page) => AdaptiveNavigationDestination(
            icon: page.phoneActiveSymbol,
            selectedIcon: page.phoneActiveSymbol,
            label: page.title(context.l10n),
          ),
        )
        .toList(growable: false);
  }

  List<GlassTab> _buildGlassTabs(
    BuildContext context,
    List<UnifiedAppPage> pages,
  ) {
    return pages
        .map(
          (page) => GlassTab(
            icon: Icon(page.phoneActiveIcon),
            activeIcon: Icon(page.phoneActiveIcon),
            label: page.title(context.l10n),
          ),
        )
        .toList(growable: false);
  }

  List<CupertinoVerticalGlassTab> _buildVerticalTabs(
    BuildContext context,
    List<UnifiedAppPage> pages,
  ) {
    return pages
        .map(
          (page) => CupertinoVerticalGlassTab(
            icon: page.phoneActiveIcon,
            label: page.title(context.l10n),
          ),
        )
        .toList(growable: false);
  }

  @override
  Widget build(BuildContext context) {
    final pages = _pages;
    final selectedIndex = _selectedIndex;
    // Android 13+ uses the native Compose glass bar; older Android and every
    // other platform keep the existing Flutter liquid-glass implementation.
    final useNativeAndroidLiquidNav = !kIsWeb &&
        Platform.isAndroid &&
        _androidSdkVersion >= 33 &&
        pages.length <= 5;
    final selectedPage = pages[selectedIndex];
    final bottomNavigationColors = resolveCupertinoBottomNavigationColors(
      brightness: CupertinoTheme.brightnessOf(context),
      accentColor: AppAccentColors.current,
    );
    final bottomInset = MediaQuery.viewPaddingOf(context).bottom;
    final nativeTabBarHeight = bottomInset > 0 ? 56.0 : 50.0;
    final glassTabBarBottom = resolveGlassTabBarBottomOffset(
      viewPaddingBottom: bottomInset,
    );
    final usesNativeIOS26Toolbar = PlatformInfo.isIOS26OrHigher();
    final pageActionsTrailingOffset = resolvePageActionsTrailingOffset(
      viewPaddingRight: MediaQuery.paddingOf(context).right,
      iosMajorVersion: PlatformInfo.iOSVersion,
    );
    final glassTabBarSettings =
        CupertinoTheme.brightnessOf(context) == Brightness.light
            ? _lightPhoneNavigationGlassSettings
            : _darkPhoneNavigationGlassSettings;
    final windowTraits = SystemWindowTraitsObserver.instance.traits.value;

    return Selector2<BottomBarProvider, VideoPlayerState,
        (bool, bool, bool, bool, Rect?, bool)>(
      selector: (_, bar, video) => (
        bar.isBottomBarVisible,
        video.hasVideo,
        video.isFullscreen,
        video.player.usesWindowOverlayVideoSurface,
        video.windowHostedVideoRect,
        bar.useNativeBottomBar
      ),
      builder: (context, snapshot, _) {
        final bottomBar = context.read<BottomBarProvider>();
        final videoState = context.read<VideoPlayerState>();
        final isFullscreenPlayback = selectedPage.id == AppPageIds.video &&
            videoState.hasVideo &&
            videoState.isFullscreen;
        final isBottomNavigationVisible =
            bottomBar.isBottomBarVisible && !isFullscreenPlayback;
        final useWindowHostedVideoUnderlay =
            selectedPage.id == AppPageIds.video &&
                videoState.hasVideo &&
                videoState.player.usesWindowOverlayVideoSurface;
        // Fullscreen playback keeps the whole window, like the bottom bar.
        final sideNavigation = isFullscreenPlayback
            ? null
            : resolveSideNavigationLayout(
                placement: windowTraits.navigationPlacement,
                windowSize: MediaQuery.sizeOf(context),
                viewPadding: MediaQuery.viewPaddingOf(context),
                occlusions: windowTraits.occlusions,
                barWidth: cupertinoVerticalGlassTabBarWidth,
              );
        Widget pageStack = AppSizeClassScope(
          isRegularWidth: windowTraits.isRegularWidth,
          child: LazyPageStack(
            pageIds: pages.map((page) => page.id).toList(growable: false),
            selectedId: selectedPage.id,
            builder: (context, id) => CupertinoPageActionsScope(
              controller: _actionsFor(id),
              child: CupertinoBounceWrapper(
                key: _bounceKey(id),
                autoPlay: false,
                child: pages.firstWhere((page) => page.id == id).build(
                      context,
                      AppDisplaySurface.phone,
                    ),
              ),
            ),
          ),
        );
        if (sideNavigation != null) {
          // The column already clears the system inset on the bar edge.
          pageStack = Padding(
            padding: sideNavigation.contentPadding,
            child: MediaQuery.removePadding(
              context: context,
              removeLeft: sideNavigation.isLeft,
              removeRight: !sideNavigation.isLeft,
              child: pageStack,
            ),
          );
        }
        final body = BackgroundWithBlur(
          transparentCutout: useWindowHostedVideoUnderlay
              ? videoState.windowHostedVideoRect
              : null,
          child: CupertinoPageActionsScope(
            controller: _actionsFor(selectedPage.id),
            child: AppNavigationScope(
              selectedPageId: selectedPage.id,
              pageIds: pages.map((page) => page.id).toList(growable: false),
              onSelectPage: _selectPage,
              child: Stack(
                children: [
                  pageStack,
                  if (sideNavigation == null)
                    Positioned(
                      top: MediaQuery.paddingOf(context).top + 4,
                      right: pageActionsTrailingOffset,
                      child: CupertinoAppPageActions(
                        actionIds: selectedPage.actionIds,
                      ),
                    )
                  else
                    Positioned(
                      top: sideNavigation.pageActionsTop,
                      left: sideNavigation.isLeft
                          ? sideNavigation.edgeOffsetFor(
                              cupertinoPageActionButtonSize,
                            )
                          : null,
                      right: sideNavigation.isLeft
                          ? null
                          : sideNavigation.edgeOffsetFor(
                              cupertinoPageActionButtonSize,
                            ),
                      child: CupertinoAppPageActions(
                        actionIds: selectedPage.actionIds,
                        direction: Axis.vertical,
                      ),
                    ),
                ],
              ),
            ),
          ),
        );

        final cupertinoTabBar = CupertinoTabBar(
          currentIndex: selectedIndex,
          onTap: _selectIndex,
          activeColor: bottomNavigationColors.selected,
          inactiveColor: bottomNavigationColors.unselected,
          height: nativeTabBarHeight,
          items: _buildCupertinoItems(context, pages),
        );

        if (sideNavigation != null) {
          // iPhone Duo places the tab bar vertically at the bottom of the side
          // column. UITabBar has no vertical layout outside UITabBarController,
          // so both iOS paths use the liquid-glass implementation here.
          final tabBarEdgeOffset =
              sideNavigation.edgeOffsetFor(cupertinoVerticalGlassTabBarWidth);
          return CupertinoPageScaffold(
            backgroundColor: const Color(0x00000000),
            child: Stack(
              fit: StackFit.expand,
              children: [
                Positioned.fill(child: body),
                if (isBottomNavigationVisible)
                  Positioned(
                    left: sideNavigation.isLeft ? tabBarEdgeOffset : null,
                    right: sideNavigation.isLeft ? null : tabBarEdgeOffset,
                    bottom: sideNavigation.tabBarBottom,
                    child: CupertinoVerticalGlassTabBar(
                      tabs: _buildVerticalTabs(context, pages),
                      selectedIndex: selectedIndex,
                      onTabSelected: _selectIndex,
                      selectedColor: bottomNavigationColors.selected,
                      unselectedColor: bottomNavigationColors.unselected,
                      settings: glassTabBarSettings,
                    ),
                  ),
              ],
            ),
          );
        }

        if (usesNativeIOS26Toolbar) {
          return AdaptiveScaffold(
            minimizeBehavior: TabBarMinimizeBehavior.never,
            enableBlur: true,
            backgroundColor:
                useWindowHostedVideoUnderlay ? const Color(0x00000000) : null,
            body: body,
            bottomNavigationBar: isBottomNavigationVisible
                ? AdaptiveBottomNavigationBar(
                    useNativeBottomBar: bottomBar.useNativeBottomBar,
                    selectedItemColor: bottomNavigationColors.selected,
                    unselectedItemColor: bottomNavigationColors.unselected,
                    cupertinoTabBar: cupertinoTabBar,
                    items: _buildNativeItems(context, pages),
                    selectedIndex: selectedIndex,
                    onTap: _selectIndex,
                  )
                : null,
          );
        }

        // Older iOS and other phone platforms render the same tab semantics
        // with the Flutter liquid-glass implementation.
        return CupertinoPageScaffold(
          backgroundColor: const Color(0x00000000),
          child: Stack(
            fit: StackFit.expand,
            children: [
              Positioned.fill(child: body),
              if (isBottomNavigationVisible)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: useNativeAndroidLiquidNav ? 0 : glassTabBarBottom,
                  child: useNativeAndroidLiquidNav
                      ? AndroidLiquidNav(
                          items: [
                            for (final page in pages)
                              AndroidLiquidNavItem(
                                label: page.title(context.l10n),
                                symbol: page.phoneActiveSymbol,
                              ),
                          ],
                          selectedIndex: selectedIndex,
                          onSelected: _selectIndex,
                          primaryColor: bottomNavigationColors.selected,
                          onSurfaceColor: bottomNavigationColors.unselected,
                          surfaceColor: CupertinoDynamicColor.resolve(
                            CupertinoColors.secondarySystemBackground,
                            context,
                          ),
                          dark: CupertinoTheme.brightnessOf(context) ==
                              Brightness.dark,
                        )
                      : GlassTabBar.bottom(
                          tabs: _buildGlassTabs(context, pages),
                          selectedIndex: selectedIndex,
                          onTabSelected: _selectIndex,
                          horizontalPadding: 12,
                          verticalPadding: 0,
                          barHeight: cupertinoGlassTabBarHeight,
                          settings: glassTabBarSettings,
                          selectedIconColor: bottomNavigationColors.selected,
                          selectedLabelColor: bottomNavigationColors.selected,
                          unselectedIconColor:
                              bottomNavigationColors.unselected,
                          unselectedLabelColor:
                              bottomNavigationColors.unselected,
                          quality: GlassQuality.standard,
                        ),
                ),
            ],
          ),
        );
      },
    );
  }
}
