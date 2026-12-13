import 'package:nipaplay/models/media_library_scope.dart';
import 'package:nipaplay/themes/nipaplay/widgets/apple_native_media_control.dart';
import 'package:nipaplay/services/tmdb_media_artwork_service.dart';
import 'package:nipaplay/models/tmdb_artwork.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:nipaplay/services/bangumi_service.dart';
import 'package:nipaplay/services/bangumi_api_service.dart';
import 'package:nipaplay/services/quarterly_review_cache.dart';
import 'package:nipaplay/models/bangumi_model.dart';
import 'package:nipaplay/models/shared_remote_library.dart';
import 'package:nipaplay/services/intro_skip/episode_number_extractor.dart';
import 'package:nipaplay/models/watch_history_model.dart';
import 'package:nipaplay/themes/nipaplay/widgets/cached_network_image_widget.dart';
// import 'package:nipaplay/themes/nipaplay/widgets/translation_button.dart'; // Removed
import 'package:kmbal_ionicons/kmbal_ionicons.dart';
// import 'dart:convert'; // No longer needed for local translation state
// import 'package:http/http.dart' as http; // No longer needed for local translation state
import 'package:nipaplay/services/dandanplay_service.dart'; // 重新添加DandanplayService导入
import 'package:nipaplay/themes/nipaplay/widgets/blur_snackbar.dart'; // Added for blur snackbar
import 'package:nipaplay/themes/nipaplay/widgets/blur_dialog.dart';
import 'package:nipaplay/themes/nipaplay/widgets/hover_scale_text_button.dart';
import 'package:provider/provider.dart'; // 重新添加
// import 'package:nipaplay/utils/video_player_state.dart'; // Removed from here
// import 'package:nipaplay/utils/tab_change_notifier.dart'; // Removed from here
import 'package:nipaplay/themes/nipaplay/widgets/tag_search_widget.dart'; // 添加标签搜索组件
import 'package:nipaplay/themes/nipaplay/widgets/rating_dialog.dart'; // 添加评分对话框
import 'package:nipaplay/models/bangumi_collection_submit_result.dart';
import 'package:nipaplay/themes/nipaplay/widgets/bangumi_collection_dialog.dart';
import 'package:nipaplay/themes/nipaplay/widgets/bangumi_comment_dialog.dart';
import 'package:nipaplay/services/playback_service.dart';
import 'package:nipaplay/models/playable_item.dart';
import 'package:nipaplay/models/playback_detail_context.dart';
import 'dart:convert';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:http/http.dart' as http;
import 'package:nipaplay/providers/appearance_settings_provider.dart';
import 'package:nipaplay/providers/watch_history_provider.dart';
import 'package:nipaplay/utils/globals.dart' as globals;
import 'package:nipaplay/utils/media_source_utils.dart';
import 'package:nipaplay/utils/network_settings.dart';
import 'package:nipaplay/themes/nipaplay/widgets/anime_detail_shell.dart';
import 'package:nipaplay/themes/nipaplay/widgets/anime_detail_metadata_sliver.dart';
import 'package:nipaplay/themes/nipaplay/widgets/large_screen_anime_detail_page.dart';
import 'package:nipaplay/themes/nipaplay/widgets/large_screen_focusable_action.dart';
import 'package:nipaplay/themes/nipaplay/widgets/large_screen_mode_scope.dart';
import 'package:nipaplay/themes/nipaplay/widgets/large_screen_home_scope.dart';
import 'package:nipaplay/themes/nipaplay/widgets/settings_no_ripple_theme.dart';
import 'package:nipaplay/themes/nipaplay/widgets/nipaplay_window.dart';
import 'package:nipaplay/themes/nipaplay/widgets/large_screen_window_page.dart';
import 'package:nipaplay/services/large_screen_ui_sfx_service.dart';
import 'package:nipaplay/services/web_remote_access_service.dart';
import 'package:nipaplay/utils/app_accent_color.dart';
import 'package:nipaplay/utils/app_theme.dart';
import 'package:nipaplay/themes/nipaplay/widgets/bangumi_comments_widget.dart';
import 'package:nipaplay/themes/nipaplay/widgets/adaptive_media_detail_action.dart';
import 'package:nipaplay/themes/nipaplay/widgets/blur_dropdown.dart';
import 'package:nipaplay/themes/nipaplay/widgets/immersive_anime_detail_scaffold.dart';
import 'package:nipaplay/themes/nipaplay/widgets/immersive_episode_rail.dart';
import 'package:nipaplay/themes/nipaplay/widgets/immersive_media_detail_route.dart';
import 'package:nipaplay/themes/nipaplay/widgets/text_input_dialog.dart';
import 'package:nipaplay/pages/tab_labels.dart';
import 'package:nipaplay/themes/nipaplay/widgets/nipaplay_main_tab_bar.dart';
import 'package:nipaplay/app/app_display_surface.dart';
import 'package:nipaplay/app/app_display_surface_scope.dart';
import 'package:nipaplay/media_library/adaptive_media_library_primitives.dart';

enum _EpisodeCleanupAction {
  clearMatchInfo,
  deleteWatchHistory,
}

enum _ImmersiveMoreAction {
  changeBackdrop,
  searchTags,
  reverseEpisodes,
  clearHistory,
}

/// 观看进度达到该比例即认为该集已播完（沿用原版卡片口径：超过 95%）。
const double _kFinishedWatchThreshold = 0.95;

class AnimeDetailPage extends StatefulWidget {
  final MediaLibraryScope? mediaLibraryScope;
  final int animeId;
  final SharedRemoteAnimeSummary? sharedSummary;
  final Future<List<SharedRemoteEpisode>> Function()? sharedEpisodeLoader;
  final PlayableItem Function(SharedRemoteEpisode episode)?
      sharedEpisodeBuilder;
  final String? sharedSourceLabel;
  final PlaybackDetailContext? playbackDetailContext;
  final bool renderInWindowScaffold;
  final bool embeddedInPlayback;
  final Object? posterHeroTag;
  final String? posterImageUrl;

  const AnimeDetailPage({
    super.key,
    required this.animeId,
    this.mediaLibraryScope,
    this.sharedSummary,
    this.sharedEpisodeLoader,
    this.sharedEpisodeBuilder,
    this.sharedSourceLabel,
    this.playbackDetailContext,
    this.renderInWindowScaffold = true,
    this.embeddedInPlayback = false,
    this.posterHeroTag,
    this.posterImageUrl,
  });

  @override
  State<AnimeDetailPage> createState() => _AnimeDetailPageState();

  static void popIfOpen() {
    if (_AnimeDetailPageState._openPageContext != null &&
        _AnimeDetailPageState._openPageContext!.mounted) {
      Navigator.of(_AnimeDetailPageState._openPageContext!).pop();
      _AnimeDetailPageState._openPageContext = null;
    }
  }

  static Future<WatchHistoryItem?> show(
    BuildContext context,
    int animeId, {
    MediaLibraryScope? mediaLibraryScope,
    SharedRemoteAnimeSummary? sharedSummary,
    Future<List<SharedRemoteEpisode>> Function()? sharedEpisodeLoader,
    PlayableItem Function(SharedRemoteEpisode episode)? sharedEpisodeBuilder,
    String? sharedSourceLabel,
    PlaybackDetailContext? playbackDetailContext,
    Object? posterHeroTag,
    String? posterImageUrl,
  }) async {
    if (NipaplayLargeScreenModeScope.isActiveOf(context) &&
        playbackDetailContext == null) {
      context.read<LargeScreenUiSfxService>().playOpenSubPage();
      return Navigator.of(context)
          .push<WatchHistoryItem>(
        NipaplayLargeScreenWindowPageRoute<WatchHistoryItem>(
          enableAnimation: true,
          dismissible: false,
          builder: (_) => NipaplayLargeScreenAnimeDetailPage(
            animeId: animeId,
            mediaLibraryScope:
                mediaLibraryScope ?? playbackDetailContext?.mediaLibraryScope,
            sharedSummary: sharedSummary,
            sharedEpisodeLoader: sharedEpisodeLoader,
            sharedEpisodeBuilder: sharedEpisodeBuilder,
            sharedSourceLabel: sharedSourceLabel,
          ),
        ),
      )
          .then((result) {
        if (context.mounted) {
          context.read<LargeScreenUiSfxService>().playCloseSubPage();
        }
        return result;
      });
    }

    final surface = AppDisplaySurfaceScope.of(context);
    if (surface != AppDisplaySurface.television) {
      final enableAnimation =
          context.read<AppearanceSettingsProvider>().enablePageAnimation;
      return Navigator.of(context).push<WatchHistoryItem>(
        ImmersiveMediaDetailPageRoute<WatchHistoryItem>(
          enableAnimation: enableAnimation,
          animatePoster: posterHeroTag != null,
          builder: (_) => AnimeDetailPage(
            animeId: animeId,
            mediaLibraryScope:
                mediaLibraryScope ?? playbackDetailContext?.mediaLibraryScope,
            sharedSummary: sharedSummary,
            sharedEpisodeLoader: sharedEpisodeLoader,
            sharedEpisodeBuilder: sharedEpisodeBuilder,
            sharedSourceLabel: sharedSourceLabel,
            playbackDetailContext: playbackDetailContext,
            renderInWindowScaffold: false,
            posterHeroTag: posterHeroTag,
            posterImageUrl: posterImageUrl,
          ),
        ),
      );
    }

    // 获取外观设置Provider
    final appearanceSettings =
        Provider.of<AppearanceSettingsProvider>(context, listen: false);
    final enableAnimation = appearanceSettings.enablePageAnimation;

    return NipaplayWindow.show<WatchHistoryItem>(
      context: context,
      enableAnimation: enableAnimation,
      child: AnimeDetailPage(
        animeId: animeId,
        mediaLibraryScope:
            mediaLibraryScope ?? playbackDetailContext?.mediaLibraryScope,
        sharedSummary: sharedSummary,
        sharedEpisodeLoader: sharedEpisodeLoader,
        sharedEpisodeBuilder: sharedEpisodeBuilder,
        sharedSourceLabel: sharedSourceLabel,
        playbackDetailContext: playbackDetailContext,
      ),
    );
  }
}

class _AnimeDetailPageState extends State<AnimeDetailPage>
    with TickerProviderStateMixin {
  static BuildContext? _openPageContext;
  final BangumiService _bangumiService = BangumiService.instance;
  BangumiAnime? _detailedAnime;
  SharedRemoteAnimeSummary? _sharedSummary;
  MediaLibraryScope? get _mediaLibraryScope =>
      widget.mediaLibraryScope ?? _playbackDetailContext?.mediaLibraryScope;

  String? _sharedSourceLabel;
  Future<List<SharedRemoteEpisode>> Function()? _sharedEpisodeLoader;
  PlayableItem Function(SharedRemoteEpisode episode)? _sharedEpisodeBuilder;
  final Map<int, SharedRemoteEpisode> _sharedEpisodeMap = {};
  final Map<int, PlayableItem> _sharedPlayableMap = {};
  // 远程库剧集编号不保证与 Bangumi 一致（手动匹配、清除匹配记录后都可能
  // 缺号），保留原始列表以便按集数回退匹配。
  final List<SharedRemoteEpisode> _sharedEpisodes = <SharedRemoteEpisode>[];
  final Map<String, PlayableItem> _sharedPlayableByShareId = {};
  PlaybackDetailContext? _playbackDetailContext;
  final Map<int, PlaybackDetailEpisode> _playbackEpisodeMap = {};
  final Map<int, PlayableItem> _playbackPlayableMap = {};
  final Map<int, Future<WatchHistoryItem?>> _episodeHistoryFutures = {};
  // 已完成解析的历史记录缓存，供同步判断剧集是否有可播放资源。
  final Map<int, WatchHistoryItem?> _resolvedEpisodeHistory = {};
  bool _isLoadingSharedEpisodes = false;
  String? _sharedEpisodesError;
  bool _isLoadingPlaybackEpisodes = false;
  String? _playbackEpisodesError;
  bool _isLoading = true;
  String? _error;
  TabController? _tabController;
  TabController? _detailTabController;
  // 添加外观设置
  AppearanceSettingsProvider? _appearanceSettings;
  bool _isEpisodeListReversed = false;
  bool _isCleaningEpisodeHistory = false;
  final GlobalKey _immersiveMoreDropdownKey = GlobalKey();
  int? _hoveredEpisodeTileId;
  int? _hoveredWatchToggleEpisodeId;
  final FocusNode _largeScreenDetailsFocusNode = FocusNode(
    debugLabel: 'large_screen_anime_detail_content_focus',
  );

  // 弹弹play观看状态相关
  /// 存储弹弹play的观看状态
  Map<int, bool> _dandanplayWatchStatus = {};

  /// 是否正在加载弹弹play状态
  bool _isLoadingDandanplayStatus = false;

  // 弹弹play收藏状态相关
  /// 是否已收藏
  bool _isFavorited = false;

  /// 是否正在加载收藏状态
  bool _isLoadingFavoriteStatus = false;

  /// 是否正在切换收藏状态
  bool _isTogglingFavorite = false;

  // 弹弹play用户评分相关
  int _userRating = 0; // 用户评分（0-10，0代表未评分）
  bool _isLoadingUserRating = false; // 是否正在加载用户评分
  bool _isSubmittingRating = false; // 是否正在提交评分

  // Bangumi云端收藏相关
  int? _bangumiSubjectId;
  String? _bangumiComment;
  bool _isLoadingBangumiCollection = false;
  bool _hasBangumiCollection = false;
  int _bangumiUserRating = 0;
  int _bangumiCollectionType = 0;
  int _bangumiEpisodeStatus = 0;
  bool _isSavingBangumiCollection = false;
  int _commentsVersion = 0;
  final GlobalKey _commentsWidgetKey = GlobalKey();
  int _myCommentTimestamp = 0;
  bool _hasOpenedCommentsTab = false;
  bool _isImmersiveDescriptionExpanded = false;
  bool _isImmersiveCommentsOpen = false;
  String? _immersiveBackdropUrl;
  String? _immersiveLogoUrl;
  Map<int, String> _immersiveEpisodeStills = const {};
  List<String> _immersiveBackdropFallbacks = const [];
  static final _tmdbArtworkService = TmdbMediaArtworkService(
    loadDetails: (id) =>
        BangumiService.instance.getAnimeDetails(id, forceRefresh: true),
    bangumiServer: NetworkSettings.getBangumiServer,
    requestUri: WebRemoteAccessService.proxyUri,
  );

  int _immersiveBackdropRequestId = 0;

  static const String _commentTimestampPrefix = 'bangumi_comment_ts_';

  Future<void> _loadPersistedCommentTimestamp(int subjectId) async {
    final prefs = await SharedPreferences.getInstance();
    final ts = prefs.getInt('$_commentTimestampPrefix$subjectId');
    if (ts != null && ts > 0 && mounted) {
      setState(() => _myCommentTimestamp = ts);
    }
  }

  Future<void> _saveCommentTimestamp(int subjectId, int timestamp) async {
    if (subjectId <= 0 || timestamp <= 0) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('$_commentTimestampPrefix$subjectId', timestamp);
  }

  // 上次观看的剧集信息
  WatchHistoryItem? _lastWatchedEpisode;
  bool _isLoadingLastWatched = false;

  // 新增：评分到评价文本的映射
  static const Map<int, String> _ratingEvaluationMap = {
    1: '不忍直视',
    2: '很差',
    3: '差',
    4: '较差',
    5: '不过不失',
    6: '还行',
    7: '推荐',
    8: '力荐',
    9: '神作',
    10: '超神作',
  };

  static const Map<int, String> _collectionTypeLabels = {
    1: '想看',
    2: '已看',
    3: '在看',
    4: '搁置',
    5: '抛弃',
  };

  // Standalone desktop/tablet/phone details always use the full-page design.
  // The player panel and remote-control surface have their own compact layouts.
  bool get _usesImmersiveLayout =>
      !widget.embeddedInPlayback &&
      AppDisplaySurfaceScope.of(context) != AppDisplaySurface.television;

  bool get _isLargeScreenModeActive {
    return NipaplayLargeScreenHomeScope.isActive(context) ||
        NipaplayLargeScreenModeScope.isActiveOf(context);
  }

  Widget _wrapLargeScreenFocusable({
    required Widget child,
    required VoidCallback? onActivate,
    BorderRadius borderRadius = BorderRadius.zero,
    EdgeInsetsGeometry? padding,
    bool autofocus = false,
  }) {
    if (!_isLargeScreenModeActive) {
      return child;
    }
    return NipaplayLargeScreenFocusableAction(
      onActivate: onActivate,
      borderRadius: borderRadius,
      padding: padding,
      autofocus: autofocus,
      child: child,
    );
  }

  @override
  void initState() {
    super.initState();
    if (!widget.embeddedInPlayback) {
      _openPageContext = context;
    }
    _tabController = TabController(
        length: 2,
        vsync: this,
        initialIndex:
            Provider.of<AppearanceSettingsProvider>(context, listen: false)
                        .animeCardAction ==
                    AnimeCardAction.synopsis
                ? 0
                : 1);

    _sharedSummary = widget.sharedSummary;
    _sharedSourceLabel = widget.sharedSourceLabel;
    _sharedEpisodeLoader = widget.sharedEpisodeLoader;
    _sharedEpisodeBuilder = widget.sharedEpisodeBuilder;
    _playbackDetailContext = widget.playbackDetailContext;

    if (_sharedEpisodeLoader != null && _sharedEpisodeBuilder != null) {
      _loadSharedEpisodes();
    }
    if (_shouldLoadPlaybackEpisodes) {
      _isLoadingPlaybackEpisodes = true;
      _loadPlaybackEpisodes();
    }

    // 添加TabController监听
    _tabController!.addListener(_handleTabChange);

    _detailTabController = TabController(length: 2, vsync: this);
    _detailTabController!.addListener(_handleDetailTabChange);

    // 添加Bangumi登录状态监听
    BangumiApiService.loginStatusNotifier
        .addListener(_onBangumiLoginStatusChanged);

    // 启动时异步清理过期缓存
    _bangumiService.cleanExpiredDetailCache().then((_) {
      debugPrint("[番剧详情] 已清理过期的番剧详情缓存");
    });
    _fetchAnimeDetails().then((_) {
      if (_detailedAnime != null &&
          _detailedAnime!.id > 0 &&
          DandanplayService.isLoggedIn &&
          _dandanplayWatchStatus.isEmpty &&
          (globals.isDesktopOrTablet || _tabController!.index == 1)) {
        _fetchDandanplayWatchStatus(_detailedAnime!);
      }
    });
  }

  Future<void> _loadSharedEpisodes() async {
    if (_sharedEpisodeLoader == null || _sharedEpisodeBuilder == null) {
      return;
    }
    setState(() {
      _isLoadingSharedEpisodes = true;
      _sharedEpisodesError = null;
      _sharedEpisodeMap.clear();
      _sharedPlayableMap.clear();
      _sharedEpisodes.clear();
      _sharedPlayableByShareId.clear();
    });
    try {
      final episodes = await _sharedEpisodeLoader!.call();
      if (mounted) {
        setState(() {
          _sharedEpisodes.addAll(episodes);
          for (final episode in episodes) {
            final episodeId = episode.episodeId;
            if (episodeId == null) continue;
            _sharedEpisodeMap[episodeId] = episode;
            final playableItem = _sharedEpisodeBuilder!
                .call(episode)
                .withMediaLibraryScope(_mediaLibraryScope);
            _sharedPlayableMap[episodeId] = playableItem;
          }
          _isLoadingSharedEpisodes = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _sharedEpisodesError = e.toString();
          _isLoadingSharedEpisodes = false;
          _sharedEpisodeMap.clear();
          _sharedPlayableMap.clear();
          _sharedEpisodes.clear();
          _sharedPlayableByShareId.clear();
        });
      }
    }
  }

  bool get _shouldLoadPlaybackEpisodes =>
      _playbackDetailContext != null &&
      !_playbackDetailContext!.usesLocalLibraryDetail;

  int _episodeKeyForPlaybackEpisode(PlaybackDetailEpisode episode) {
    final sourceEpisodeId = episode.episodeId;
    if (sourceEpisodeId != null && sourceEpisodeId > 0) {
      return sourceEpisodeId;
    }

    var key = (episode.id.hashCode & 0x3fffffff) + 1;
    while (_playbackEpisodeMap.containsKey(key) &&
        _playbackEpisodeMap[key]!.videoPath != episode.videoPath) {
      key = key == 0x3fffffff ? 1 : key + 1;
    }
    return key;
  }

  List<EpisodeData> _playbackEpisodeData() {
    return _playbackEpisodeMap.entries
        .map(
          (entry) => EpisodeData(
            id: entry.key,
            title: entry.value.title,
          ),
        )
        .toList(growable: false);
  }

  BangumiAnime _playbackFallbackAnime() {
    final detail = _playbackDetailContext!;
    final episodes = _playbackEpisodeData();
    final sourceTitle = detail.title.trim();
    final sourceSubtitle = detail.subtitle?.trim();
    return BangumiAnime(
      id: detail.animeId ?? 0,
      name: sourceSubtitle?.isNotEmpty == true ? sourceSubtitle! : sourceTitle,
      nameCn: detail.displayTitle,
      imageUrl: detail.imageUrl?.trim() ?? '',
      summary: detail.summary,
      totalEpisodes: episodes.length,
      episodeList: episodes,
    );
  }

  BangumiAnime _mergePlaybackDetail(BangumiAnime anime) {
    final detail = _playbackDetailContext;
    if (detail == null || detail.usesLocalLibraryDetail) return anime;

    final sourceTitle = detail.title.trim();
    final sourceSubtitle = detail.subtitle?.trim();
    final sourceSummary = detail.summary?.trim();
    final sourceImage = detail.imageUrl?.trim();
    final sourceEpisodes = _playbackEpisodeData();
    return anime.copyWith(
      name: sourceSubtitle?.isNotEmpty == true ? sourceSubtitle : anime.name,
      nameCn: detail.isIdentified && sourceTitle.isNotEmpty
          ? sourceTitle
          : anime.nameCn,
      imageUrl: sourceImage?.isNotEmpty == true ? sourceImage : anime.imageUrl,
      summary:
          sourceSummary?.isNotEmpty == true ? sourceSummary : anime.summary,
      totalEpisodes: sourceEpisodes.isNotEmpty
          ? sourceEpisodes.length
          : anime.totalEpisodes,
      episodeList:
          sourceEpisodes.isNotEmpty ? sourceEpisodes : anime.episodeList,
    );
  }

  Future<void> _loadPlaybackEpisodes() async {
    final detail = _playbackDetailContext;
    if (detail == null || !_shouldLoadPlaybackEpisodes) return;

    if (!_isLoadingPlaybackEpisodes || _playbackEpisodesError != null) {
      setState(() {
        _isLoadingPlaybackEpisodes = true;
        _playbackEpisodesError = null;
      });
    }

    try {
      final episodes = await detail.episodeLoader();
      if (!mounted || _playbackDetailContext?.sourceKey != detail.sourceKey) {
        return;
      }
      setState(() {
        _playbackEpisodeMap.clear();
        _playbackPlayableMap.clear();
        for (final episode in episodes) {
          final key = _episodeKeyForPlaybackEpisode(episode);
          _playbackEpisodeMap[key] = episode;
          _playbackPlayableMap[key] = PlayableItem.fromDetailEpisode(
            episode,
            detailContext: detail,
          );
        }
        if (_detailedAnime != null) {
          _detailedAnime = _mergePlaybackDetail(_detailedAnime!);
        } else if ((detail.animeId ?? 0) <= 0) {
          _detailedAnime = _playbackFallbackAnime();
          _isLoading = false;
          _error = null;
        }
        _episodeHistoryFutures.clear();
        _isLoadingPlaybackEpisodes = false;
        _playbackEpisodesError = null;
      });
    } catch (error) {
      if (!mounted || _playbackDetailContext?.sourceKey != detail.sourceKey) {
        return;
      }
      setState(() {
        _isLoadingPlaybackEpisodes = false;
        _playbackEpisodesError = error.toString();
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 获取外观设置provider
    _appearanceSettings =
        Provider.of<AppearanceSettingsProvider>(context, listen: false);
  }

  @override
  void dispose() {
    if (_openPageContext == context) {
      _openPageContext = null;
    }
    BangumiApiService.loginStatusNotifier
        .removeListener(_onBangumiLoginStatusChanged);
    _tabController?.removeListener(_handleTabChange);
    _tabController?.dispose();
    _detailTabController?.removeListener(_handleDetailTabChange);
    _detailTabController?.dispose();
    _largeScreenDetailsFocusNode.dispose();
    super.dispose();
  }

  void _dismissDetailIfNeeded() {
    if (!mounted || widget.embeddedInPlayback) return;
    if (ModalRoute.of(context)?.isCurrent == false) return;
    final navigator = Navigator.of(context);
    if (navigator.canPop()) {
      navigator.pop();
    }
  }

  void _onBangumiLoginStatusChanged() {
    if (mounted) {
      if (_detailedAnime != null && _detailedAnime!.id > 0) {
        _loadBangumiUserData(_detailedAnime!);
      }
      setState(() {});
    }
  }

  // 处理标签切换
  void _handleTabChange() {
    if (_tabController!.indexIsChanging) {
      // 当切换到剧集列表标签（索引1）时，刷新观看状态
      if (_tabController!.index == 1 &&
          _detailedAnime != null &&
          _detailedAnime!.id > 0 &&
          DandanplayService.isLoggedIn) {
        // 只有在没有加载过状态时才获取
        if (_dandanplayWatchStatus.isEmpty) {
          _fetchDandanplayWatchStatus(_detailedAnime!);
        }
      }
      setState(() {
        // 更新UI以显示新的页面
      });
    }
  }

  void _handleDetailTabChange() {
    if (!mounted || _detailTabController?.index != 1 || _hasOpenedCommentsTab) {
      return;
    }
    setState(() {
      // 评论组件首次进入时再创建，之后保持挂载作为本次详情页的内存缓存。
      _hasOpenedCommentsTab = true;
    });
  }

  Future<void> _fetchAnimeDetails() async {
    if (!mounted) return;
    setState(() {
      _isLoading = true;
      _error = null;
      _episodeHistoryFutures.clear();
      _bangumiSubjectId = null;
      _bangumiComment = null;
      _isLoadingBangumiCollection = false;
      _hasBangumiCollection = false;
      _bangumiUserRating = 0;
      _bangumiCollectionType = 0;
      _bangumiEpisodeStatus = 0;
      _isSavingBangumiCollection = false;
      _myCommentTimestamp = 0;
    });

    final playbackAnimeId = _playbackDetailContext?.animeId;
    final animeId = playbackAnimeId != null && playbackAnimeId > 0
        ? playbackAnimeId
        : widget.animeId;
    if (animeId <= 0 && _playbackDetailContext != null) {
      setState(() {
        _detailedAnime = _playbackFallbackAnime();
        _isLoading = false;
        _error = null;
      });
      return;
    }

    try {
      BangumiAnime anime;

      if (kIsWeb) {
        // Web environment: fetch from local API
        try {
          final apiUri =
              WebRemoteAccessService.apiUri('/api/bangumi/detail/$animeId');
          if (apiUri == null) {
            throw Exception('未配置远程访问地址');
          }
          final response = await http.get(apiUri);
          if (response.statusCode == 200) {
            final data = json.decode(utf8.decode(response.bodyBytes));
            anime = BangumiAnime.fromJson(data as Map<String, dynamic>);
          } else {
            throw Exception(
                'Failed to load details from API: ${response.statusCode}');
          }
        } catch (e) {
          throw Exception('Failed to connect to the local details API: $e');
        }
      } else {
        // Mobile/Desktop environment: fetch from service
        anime = await BangumiService.instance.getAnimeDetails(animeId);
      }

      if (mounted) {
        final mergedAnime = _mergePlaybackDetail(anime);
        unawaited(QuarterlyReviewCache.instance
            .recordAnime(mergedAnime)
            .catchError((Object _) {}));
        setState(() {
          _detailedAnime = mergedAnime;
          _isLoading = false;
        });

        if (_usesImmersiveLayout) {
          _resolveImmersiveBackdrop();
        }
        _loadBangumiUserData(mergedAnime);
      }
    } catch (e) {
      if (mounted) {
        final detail = _playbackDetailContext;
        if (detail != null) {
          setState(() {
            _detailedAnime = _playbackFallbackAnime();
            _error = null;
            _isLoading = false;
          });
        } else {
          setState(() {
            _error = e.toString();
            _isLoading = false;
          });
        }
      }
    }
  }

  // 获取弹弹play观看状态
  Future<void> _fetchDandanplayWatchStatus(BangumiAnime anime) async {
    // 如果未登录弹弹play或没有剧集信息，跳过
    if (!DandanplayService.isLoggedIn ||
        anime.id <= 0 ||
        anime.episodeList == null ||
        anime.episodeList!.isEmpty) {
      // 重置加载状态
      setState(() {
        _isLoadingDandanplayStatus = false;
        _isLoadingFavoriteStatus = false;
        _isLoadingUserRating = false;
      });
      return;
    }

    setState(() {
      _isLoadingDandanplayStatus = true;
      _isLoadingFavoriteStatus = true;
      _isLoadingUserRating = true;
    });

    try {
      // 提取所有剧集的episodeId（使用id属性）
      final List<int> episodeIds = anime.episodeList!
          .where((episode) => episode.id > 0) // 确保id有效
          .map((episode) => episode.id)
          .toList();

      // 并行获取观看状态、收藏状态和用户评分
      final Future<Map<int, bool>> watchStatusFuture = episodeIds.isNotEmpty
          ? DandanplayService.getEpisodesWatchStatus(episodeIds)
          : Future.value(<int, bool>{});

      final Future<bool> favoriteStatusFuture =
          DandanplayService.isAnimeFavorited(anime.id);
      final Future<int> userRatingFuture =
          DandanplayService.getUserRatingForAnime(anime.id);

      final results = await Future.wait(
          [watchStatusFuture, favoriteStatusFuture, userRatingFuture]);
      final watchStatus = results[0] as Map<int, bool>;
      final isFavorited = results[1] as bool;
      final userRating = results[2] as int;

      if (mounted) {
        setState(() {
          _dandanplayWatchStatus = watchStatus;
          _isFavorited = isFavorited;
          _userRating = userRating;
          _isLoadingDandanplayStatus = false;
          _isLoadingFavoriteStatus = false;
          _isLoadingUserRating = false;
        });
      }
    } catch (e) {
      debugPrint('[番剧详情] 获取弹弹play状态失败: $e');
      if (mounted) {
        setState(() {
          _isLoadingDandanplayStatus = false;
          _isLoadingFavoriteStatus = false;
          _isLoadingUserRating = false;
        });
      }
    }
  }

  int? _extractBangumiSubjectId(BangumiAnime anime) {
    final url = anime.bangumiUrl;
    if (url == null || url.isEmpty) {
      return null;
    }

    final directMatch = RegExp(r'/subject/(\d+)').firstMatch(url);
    if (directMatch != null) {
      return int.tryParse(directMatch.group(1)!);
    }

    final uri = Uri.tryParse(url);
    if (uri != null) {
      if (uri.queryParameters.containsKey('subject_id')) {
        final parsed = int.tryParse(uri.queryParameters['subject_id'] ?? '');
        if (parsed != null) {
          return parsed;
        }
      }

      for (var i = uri.pathSegments.length - 1; i >= 0; i--) {
        final segment = uri.pathSegments[i];
        final parsed = int.tryParse(segment);
        if (parsed != null) {
          return parsed;
        }
      }
    }

    RegExpMatch? lastMatch;
    for (final match in RegExp(r'(\d+)').allMatches(url)) {
      lastMatch = match;
    }
    if (lastMatch != null) {
      return int.tryParse(lastMatch.group(1)!);
    }

    return null;
  }

  Future<void> _loadBangumiUserData(BangumiAnime anime) async {
    // 先提取Bangumi subject ID（评论功能不需要登录）
    final subjectId = _extractBangumiSubjectId(anime);
    debugPrint(
        '[番剧详情] Bangumi subjectId=$subjectId, bangumiUrl=${anime.bangumiUrl}');

    if (subjectId == null) {
      if (mounted) {
        setState(() {
          _bangumiSubjectId = null;
          _bangumiComment = null;
          _isLoadingBangumiCollection = false;
          _hasBangumiCollection = false;
          _bangumiUserRating = 0;
          _bangumiCollectionType = 0;
          _bangumiEpisodeStatus = 0;
        });
      }
      debugPrint('[番剧详情] 未能解析Bangumi条目ID: ${anime.bangumiUrl}');
      return;
    }

    // 设置 subjectId（评论功能可用）
    if (mounted) {
      setState(() {
        _bangumiSubjectId = subjectId;
      });
    }

    // 从本地恢复评论时间戳
    _loadPersistedCommentTimestamp(subjectId);

    // 以下收藏相关功能需要登录
    if (!BangumiApiService.isLoggedIn) {
      try {
        await BangumiApiService.initialize();
      } catch (e) {
        debugPrint('[番剧详情] 初始化Bangumi API失败: $e');
      }
    }

    if (!BangumiApiService.isLoggedIn) {
      if (mounted) {
        setState(() {
          _bangumiComment = null;
          _isLoadingBangumiCollection = false;
          _hasBangumiCollection = false;
          _bangumiUserRating = 0;
          _bangumiCollectionType = 0;
          _bangumiEpisodeStatus = 0;
        });
      }
      return;
    }

    if (mounted) {
      setState(() {
        _bangumiSubjectId = subjectId;
        _bangumiComment = null;
        _isLoadingBangumiCollection = true;
        _hasBangumiCollection = false;
        _bangumiUserRating = 0;
        _bangumiCollectionType = 0;
        _bangumiEpisodeStatus = 0;
      });
    }

    try {
      final result = await BangumiApiService.getUserCollection(subjectId);

      if (!mounted) return;

      if (result['success'] == true) {
        Map<String, dynamic>? data;
        if (result['data'] is Map) {
          data = Map<String, dynamic>.from(result['data'] as Map);
        }

        if (data == null) {
          setState(() {
            _bangumiSubjectId = subjectId;
            _bangumiComment = null;
            _isLoadingBangumiCollection = false;
            _hasBangumiCollection = false;
            _bangumiUserRating = 0;
            _bangumiCollectionType = 0;
            _bangumiEpisodeStatus = 0;
          });
          return;
        }

        int userRating = 0;
        final ratingData = data['rating'];
        if (ratingData is Map && ratingData['score'] is num) {
          userRating = (ratingData['score'] as num).round();
        } else if (ratingData is num) {
          userRating = ratingData.round();
        } else {
          final rateValue = data['rate'];
          if (rateValue is num) {
            userRating = rateValue.round();
          }
        }

        int collectionType = 0;
        final typeData = data['type'];
        if (typeData is int) {
          collectionType = typeData;
        }

        int episodeStatus = 0;
        final epStatusData = data['ep_status'];
        if (epStatusData is int) {
          episodeStatus = epStatusData;
        }

        String? comment;
        final rawComment = data['comment'];
        if (rawComment is String) {
          final trimmed = rawComment.trim();
          if (trimmed.isNotEmpty) {
            comment = trimmed;
          }
        }

        setState(() {
          _bangumiSubjectId = subjectId;
          _hasBangumiCollection = true;
          _bangumiComment = comment;
          _bangumiUserRating = userRating;
          _bangumiCollectionType = collectionType;
          _bangumiEpisodeStatus = episodeStatus;
          _isLoadingBangumiCollection = false;
          if (_myCommentTimestamp == 0 &&
              (userRating > 0 || (comment != null && comment.isNotEmpty))) {
            _myCommentTimestamp = DateTime.now().millisecondsSinceEpoch ~/ 1000;
            _saveCommentTimestamp(subjectId, _myCommentTimestamp);
          }
        });
      } else {
        setState(() {
          _bangumiSubjectId = subjectId;
          _bangumiComment = null;
          _isLoadingBangumiCollection = false;
          _hasBangumiCollection = false;
          _bangumiUserRating = 0;
          _bangumiCollectionType = 0;
          _bangumiEpisodeStatus = 0;
        });

        if (result['statusCode'] != 404) {
          debugPrint('[番剧详情] 获取Bangumi收藏信息失败: ${result['message']}');
        }
      }
    } catch (e) {
      if (!mounted) return;
      debugPrint('[番剧详情] 获取Bangumi评论失败: $e');
      setState(() {
        _bangumiSubjectId = subjectId;
        _isLoadingBangumiCollection = false;
      });
    }
  }

  String _collectionTypeLabel(int type) {
    return _collectionTypeLabels[type] ?? '未收藏';
  }

  Future<void> _playEpisodeFromSourceOrHistory({
    required BangumiAnime anime,
    required EpisodeData episode,
    required WatchHistoryItem? historyItem,
    required ConnectionState historyState,
    required bool sourcePlayableAvailable,
    required PlayableItem? sourcePlayable,
  }) async {
    if (sourcePlayableAvailable && sourcePlayable != null) {
      if (await PlaybackService()
          .play(sourcePlayable.withMediaLibraryScope(_mediaLibraryScope))) {
        _dismissDetailIfNeeded();
      }
      return;
    }

    if (historyState == ConnectionState.done &&
        historyItem != null &&
        historyItem.filePath.isNotEmpty) {
      final filePath = historyItem.filePath;
      // Choose among all matches before checking any single file's availability.
      final playableItem = PlayableItem(
        mediaLibraryScope: _mediaLibraryScope,
        videoPath: filePath,
        title: anime.nameCn,
        subtitle: episode.title,
        animeId: anime.id,
        episodeId: episode.id,
        historyItem: historyItem,
      );
      if (await PlaybackService().play(playableItem)) {
        _dismissDetailIfNeeded();
      }
      return;
    }

    if (mounted) {
      BlurSnackBar.show(context, '媒体库中找不到此剧集的视频文件');
    }
  }

  int _getTotalEpisodeCount(BangumiAnime anime) {
    if (anime.totalEpisodes != null && anime.totalEpisodes! > 0) {
      return anime.totalEpisodes!;
    }
    if (anime.episodeList != null && anime.episodeList!.isNotEmpty) {
      return anime.episodeList!.length;
    }
    return 0;
  }

  String _formatEpisodeTotal(BangumiAnime anime) {
    final total = _getTotalEpisodeCount(anime);
    return total > 0 ? total.toString() : '-';
  }

  Future<bool> _syncBangumiCollection({
    int? rating,
    int? collectionType,
    String? comment,
    int? episodeStatus,
  }) async {
    if (_detailedAnime == null) return false;

    if (!BangumiApiService.isLoggedIn) {
      try {
        await BangumiApiService.initialize();
      } catch (e) {
        debugPrint('[番剧详情] 初始化Bangumi API失败: $e');
      }
    }

    if (!BangumiApiService.isLoggedIn) {
      return false;
    }

    final subjectId =
        _bangumiSubjectId ?? _extractBangumiSubjectId(_detailedAnime!);
    if (subjectId == null) {
      return false;
    }

    final int normalizedType;
    if (collectionType != null && collectionType >= 1 && collectionType <= 5) {
      normalizedType = collectionType;
    } else {
      normalizedType = _bangumiCollectionType != 0 ? _bangumiCollectionType : 3;
    }

    final int? ratingPayload =
        (rating != null && rating >= 1 && rating <= 10) ? rating : null;
    final String? commentPayload = comment == null ? null : comment.trim();

    try {
      Map<String, dynamic> result;
      if (_hasBangumiCollection) {
        result = await BangumiApiService.updateUserCollection(
          subjectId,
          type: normalizedType,
          comment: commentPayload,
          rate: ratingPayload,
        );
      } else {
        result = await BangumiApiService.addUserCollection(
          subjectId,
          normalizedType,
          rate: ratingPayload,
          comment: commentPayload,
        );
      }

      if (result['success'] == true) {
        if (mounted) {
          setState(() {
            _bangumiSubjectId = subjectId;
            _hasBangumiCollection = true;
            _bangumiCollectionType = normalizedType;
            if (commentPayload != null) {
              _bangumiComment =
                  commentPayload.isNotEmpty ? commentPayload : null;
            }
            if (ratingPayload != null) {
              _bangumiUserRating = ratingPayload;
            }
            _myCommentTimestamp = DateTime.now().millisecondsSinceEpoch ~/ 1000;
            _saveCommentTimestamp(subjectId, _myCommentTimestamp);
          });
        }
        if (episodeStatus != null) {
          if (episodeStatus != _bangumiEpisodeStatus) {
            await _syncBangumiEpisodeProgress(subjectId, episodeStatus);
          } else if (mounted) {
            _bangumiEpisodeStatus = episodeStatus;
          }
        }
        return true;
      }

      debugPrint('[番剧详情] Bangumi收藏更新失败: ${result['message']}');
    } catch (e) {
      debugPrint('[番剧详情] Bangumi收藏更新异常: $e');
    }

    return false;
  }

  Future<void> _syncBangumiEpisodeProgress(
      int subjectId, int desiredStatus) async {
    final episodes = _detailedAnime?.episodeList;
    final totalEpisodes = _getTotalEpisodeCount(_detailedAnime!);
    final int clampedTarget = totalEpisodes > 0
        ? desiredStatus.clamp(0, totalEpisodes)
        : desiredStatus.clamp(0, 999);

    if (episodes == null || episodes.isEmpty) {
      if (mounted) {
        setState(() {
          _bangumiEpisodeStatus = clampedTarget;
        });
      }
      return;
    }

    try {
      // 先获取Bangumi的episode列表
      final episodesResult = await BangumiApiService.getSubjectEpisodes(
        subjectId,
        type: 0, // 正片
        limit: 200, // 获取更多episodes
      );

      if (!episodesResult['success'] || episodesResult['data'] == null) {
        debugPrint('[番剧详情] 获取Bangumi episodes失败');
        return;
      }

      final bangumiEpisodes =
          List<Map<String, dynamic>>.from(episodesResult['data']['data'] ?? []);

      if (bangumiEpisodes.isEmpty) {
        debugPrint('[番剧详情] Bangumi episodes为空');
        return;
      }

      // 建立episode映射（基于集数序号）
      final List<Map<String, dynamic>> payload = [];
      for (int index = 0;
          index < clampedTarget && index < bangumiEpisodes.length;
          index++) {
        final bangumiEpisode = bangumiEpisodes[index];
        final bangumiEpisodeId = bangumiEpisode['id'] as int?;

        if (bangumiEpisodeId != null) {
          final type = index < clampedTarget ? 2 : 0; // 2=看过, 0=未收藏
          payload.add({'id': bangumiEpisodeId, 'type': type});
        }
      }

      if (payload.isEmpty) {
        if (mounted) {
          setState(() {
            _bangumiEpisodeStatus = clampedTarget;
          });
        }
        return;
      }

      final result = await BangumiApiService.batchUpdateEpisodeCollections(
        subjectId,
        payload,
      );

      if (result['success'] == true) {
        if (mounted) {
          setState(() {
            _bangumiEpisodeStatus = clampedTarget;
          });
        }
      } else {
        final message = result['message'] ?? '进度同步失败';
        throw Exception(message);
      }
    } catch (e) {
      debugPrint('[番剧详情] Bangumi进度同步异常: $e');
      rethrow;
    }
  }

  Future<void> updateEpisodeWatchStatus(int episodeId, bool isWatched) async {
    if (_detailedAnime == null) return;

    // 检查登录状态
    if (!DandanplayService.isLoggedIn) {
      throw Exception('请先登录弹弹play账号');
    }

    try {
      // 1. 同步到弹弹play
      await DandanplayService.updateEpisodeWatchStatus(episodeId, isWatched);

      // 2. 同步到Bangumi（如果已登录）
      bool bangumiSuccess = true;
      String? bangumiError;
      if (BangumiApiService.isLoggedIn && _bangumiSubjectId != null) {
        try {
          // 确保番剧已被收藏
          if (!_hasBangumiCollection) {
            await _syncBangumiCollection(
              collectionType: 3, // "在看"状态
            );
          }

          // 计算新的观看进度
          final newProgress = isWatched
              ? (_bangumiEpisodeStatus + 1)
                  .clamp(0, _getTotalEpisodeCount(_detailedAnime!))
              : _bangumiEpisodeStatus;

          // 更新Bangumi进度
          await _syncBangumiEpisodeProgress(_bangumiSubjectId!, newProgress);
        } catch (e) {
          bangumiSuccess = false;
          bangumiError = e.toString();
          debugPrint('[番剧详情] Bangumi进度同步失败: $e');
        }
      }

      // 3. 更新本地状态
      setState(() {
        _dandanplayWatchStatus[episodeId] = isWatched;
      });

      // 4. 显示同步结果
      if (mounted) {
        if (bangumiSuccess) {
          _showBlurSnackBar(context, '观看状态已同步到弹弹play和Bangumi');
        } else {
          _showBlurSnackBar(
              context, '观看状态已同步到弹弹play，Bangumi同步失败: $bangumiError');
        }
      }
    } catch (e) {
      debugPrint('[番剧详情] 更新观看状态失败: $e');
      rethrow;
    }
  }

  static const Map<int, String> _weekdays = {
    0: '周日',
    1: '周一',
    2: '周二',
    3: '周三',
    4: '周四',
    5: '周五',
    6: '周六',
    -1: '未知',
  };

  // 新增：构建星星评分的 Widget
  Widget _buildRatingStars(double rating) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    if (rating < 0 || rating > 10) {
      return Text('N/A',
          style:
              TextStyle(color: Colors.white.withOpacity(0.85), fontSize: 13));
    }

    List<Widget> stars = [];
    int fullStars = rating.floor();
    bool halfStar = (rating - fullStars) >= 0.5;

    final Color bangumiColor = AppAccentColors.current;

    for (int i = 0; i < 10; i++) {
      if (i < fullStars) {
        stars.add(Icon(Ionicons.star, color: bangumiColor, size: 16));
      } else if (i == fullStars && halfStar) {
        stars.add(Icon(Ionicons.star_half, color: bangumiColor, size: 16));
      } else {
        stars.add(Icon(Ionicons.star_outline,
            color: bangumiColor.withOpacity(isDark ? 0.7 : 0.4), size: 16));
      }
      if (i < 9) {
        stars.add(SizedBox(width: 1)); // 星星之间的小间距
      }
    }
    return Row(mainAxisSize: MainAxisSize.min, children: stars);
  }

  Widget _buildSummaryView(BangumiAnime anime) {
    final sharedSummary = _sharedSummary;
    final playbackDetail = _playbackDetailContext;
    final allowPlaybackOverrides =
        playbackDetail != null && !playbackDetail.usesLocalLibraryDetail;
    final playbackSummary =
        allowPlaybackOverrides ? playbackDetail.summary?.trim() : null;
    final String summaryText = (playbackSummary?.isNotEmpty == true
            ? playbackSummary!
            : sharedSummary?.summary?.isNotEmpty == true
                ? sharedSummary!.summary!
                : (anime.summary ?? '暂无简介'))
        .replaceAll('<br>', ' ')
        .replaceAll('<br/>', ' ')
        .replaceAll('<br />', ' ')
        .replaceAll('```', '');
    final airWeekday = anime.airWeekday;
    final String weekdayString =
        airWeekday != null && _weekdays.containsKey(airWeekday)
            ? _weekdays[airWeekday]!
            : '待定';

    // -- 开始修改 --
    final playbackImageUrl =
        allowPlaybackOverrides ? playbackDetail.imageUrl?.trim() : null;
    String coverImageUrl = playbackImageUrl?.isNotEmpty == true
        ? playbackImageUrl!
        : sharedSummary?.imageUrl ?? anime.imageUrl;
    if (kIsWeb) {
      coverImageUrl =
          WebRemoteAccessService.imageProxyUrl(coverImageUrl) ?? coverImageUrl;
    }
    // -- 结束修改 --

    final bangumiRatingValue = anime.ratingDetails?['Bangumi评分'];
    String bangumiEvaluationText = '';
    if (bangumiRatingValue is num &&
        _ratingEvaluationMap.containsKey(bangumiRatingValue.round())) {
      bangumiEvaluationText =
          '(${_ratingEvaluationMap[bangumiRatingValue.round()]!})';
    }

    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color textColor = isDark ? Colors.white : Colors.black87;
    final Color secondaryTextColor = isDark ? Colors.white70 : Colors.black54;

    final baseTextStyle = DefaultTextStyle.of(context).style;
    final valueStyle = baseTextStyle.copyWith(
      color: textColor.withOpacity(0.85),
      fontSize: 13,
      height: 1.5,
      fontWeight: FontWeight.normal,
      decoration: TextDecoration.none,
      decorationColor: Colors.transparent,
    );
    final boldWhiteKeyStyle =
        valueStyle.copyWith(color: textColor, fontWeight: FontWeight.w600);
    final sectionTitleStyle =
        baseTextStyle.merge(Theme.of(context).textTheme.titleMedium).copyWith(
              color: textColor,
              fontWeight: FontWeight.w600,
              decoration: TextDecoration.none,
              decorationColor: Colors.transparent,
            );

    return NotificationListener<ScrollNotification>(
      onNotification: (notification) {
        if (_detailTabController?.index == 1 &&
            notification is ScrollEndNotification) {
          final metrics = notification.metrics;
          if (metrics.pixels >= metrics.maxScrollExtent) {
            (_commentsWidgetKey.currentState as dynamic)?.loadMore();
          }
        }
        return false;
      },
      child: CustomScrollView(
        slivers: [
          SliverPadding(
            padding:
                const EdgeInsets.symmetric(horizontal: 16.0, vertical: 12.0),
            sliver: SliverMainAxisGroup(slivers: [
              SliverToBoxAdapter(
                  child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  if (anime.name != anime.nameCn)
                    Padding(
                        padding: const EdgeInsets.only(bottom: 8.0),
                        child: Text(anime.name,
                            style: valueStyle.copyWith(
                                fontSize: 14, fontStyle: FontStyle.italic))),
                  Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    if (coverImageUrl.isNotEmpty)
                      Padding(
                          padding:
                              const EdgeInsets.only(right: 16.0, bottom: 8.0),
                          child: ClipRRect(
                              borderRadius: BorderRadius.circular(8),
                              child: CachedNetworkImageWidget(
                                  imageUrl: coverImageUrl, // 使用处理后的URL
                                  width: 130,
                                  height: 195,
                                  fit: BoxFit.cover,
                                  loadMode: CachedImageLoadMode
                                      .legacy))), // 番剧详情页面统一使用legacy模式，避免海报突然切换
                    Expanded(
                      child: SizedBox(
                        height: 195,
                        child: SingleChildScrollView(
                          padding: const EdgeInsets.only(right: 8.0),
                          child: Text(summaryText, style: valueStyle),
                        ),
                      ),
                    ),
                  ]),
                  SizedBox(height: 16),
                  Divider(color: textColor.withOpacity(0.15)),
                  SizedBox(height: 8),
                ],
              )),
              // 详情 / 评论 切换导航栏
              AnimatedBuilder(
                animation: _detailTabController!,
                builder: (context, _) {
                  return SliverMainAxisGroup(
                    slivers: [
                      SliverToBoxAdapter(
                          child: NipaplayMainTabBar(
                        controller: _detailTabController!,
                        showLeadingLogoOnMobile: false,
                        preferredHeight: 34,
                        labelPadding: const EdgeInsets.only(
                          left: 2,
                          right: 14,
                          bottom: 7,
                        ),
                        tabs: const [
                          HoverZoomTab(
                            text: '详情',
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                          ),
                          HoverZoomTab(
                            text: '评论',
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                          ),
                        ],
                      )),
                      const SliverToBoxAdapter(child: SizedBox(height: 12)),
                      if (_detailTabController!.index == 0) ...[
                        SliverToBoxAdapter(
                            child: _buildDetailContent(
                                anime,
                                valueStyle,
                                boldWhiteKeyStyle,
                                sectionTitleStyle,
                                textColor,
                                secondaryTextColor,
                                bangumiRatingValue,
                                bangumiEvaluationText)),
                        AnimeDetailMetadataSliver(
                          metadata: anime.metadata ?? const [],
                          titles: anime.titles ?? const [],
                          valueStyle: valueStyle,
                          keyStyle: boldWhiteKeyStyle,
                          sectionTitleStyle: sectionTitleStyle,
                          secondaryTextColor: secondaryTextColor,
                        ),
                        SliverToBoxAdapter(
                            child: _buildDetailTags(
                                anime, sectionTitleStyle, secondaryTextColor)),
                      ],
                      if (_hasOpenedCommentsTab)
                        SliverVisibility(
                          key: const ValueKey('anime-detail-comments'),
                          visible: _detailTabController!.index == 1,
                          maintainState: true,
                          sliver: SliverToBoxAdapter(
                              child: Builder(builder: (context) {
                            debugPrint(
                                '[AnimeDetail] 评论tab: _bangumiSubjectId=$_bangumiSubjectId, anime.id=${anime.id}');
                            final userInfo = BangumiApiService.userInfo;
                            final int currentUserId = userInfo != null
                                ? (userInfo['id'] as int? ?? 0)
                                : 0;
                            String userAvatar = '';
                            if (userInfo != null) {
                              final raw = userInfo['avatar'];
                              if (raw is String) {
                                userAvatar = raw;
                              } else if (raw is Map<String, dynamic>) {
                                userAvatar = (raw['large'] as String?) ??
                                    (raw['medium'] as String?) ??
                                    '';
                              }
                            }
                            final String userNickname = userInfo != null
                                ? ((userInfo['nickname'] as String?) ??
                                    (userInfo['username'] as String?) ??
                                    '')
                                : '';
                            final BangumiMyCommentData? myComment =
                                BangumiApiService.isLoggedIn
                                    ? BangumiMyCommentData(
                                        nickname: userNickname,
                                        avatarUrl: userAvatar,
                                        rate: _bangumiUserRating,
                                        comment: _bangumiComment ?? '',
                                        updatedAt: _myCommentTimestamp > 0
                                            ? _myCommentTimestamp
                                            : DateTime.now()
                                                    .millisecondsSinceEpoch ~/
                                                1000,
                                      )
                                    : null;
                            return BangumiCommentsWidget(
                              key: _commentsWidgetKey,
                              subjectId: _bangumiSubjectId,
                              dandanplayId: anime.id,
                              onEditRating: BangumiApiService.isLoggedIn
                                  ? _showCommentDialog
                                  : null,
                              myComment: myComment,
                              currentUserId: currentUserId,
                              commentsVersion: _commentsVersion,
                              onMyCommentTimestamp: (timestamp) {
                                if (mounted &&
                                    timestamp != _myCommentTimestamp) {
                                  setState(() {
                                    _myCommentTimestamp = timestamp;
                                  });
                                  if (_bangumiSubjectId != null) {
                                    _saveCommentTimestamp(
                                        _bangumiSubjectId!, timestamp);
                                  }
                                }
                              },
                            );
                          })),
                        ),
                    ],
                  );
                },
              ),
              const SliverToBoxAdapter(child: SizedBox(height: 20)),
            ]),
          ),
        ],
      ),
    );
  }

  Widget _buildDetailContent(
    BangumiAnime anime,
    TextStyle valueStyle,
    TextStyle boldWhiteKeyStyle,
    TextStyle? sectionTitleStyle,
    Color textColor,
    Color secondaryTextColor,
    dynamic bangumiRatingValue,
    String bangumiEvaluationText,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (bangumiRatingValue is num && bangumiRatingValue > 0) ...[
          RichText(
              text: TextSpan(style: valueStyle, children: [
            TextSpan(text: 'Bangumi评分: ', style: boldWhiteKeyStyle),
            WidgetSpan(child: _buildRatingStars(bangumiRatingValue.toDouble())),
            TextSpan(
                text: ' ${bangumiRatingValue.toStringAsFixed(1)} ',
                locale: const Locale("zh-Hans", "zh"),
                style: TextStyle(
                    color: AppAccentColors.current,
                    fontWeight: FontWeight.bold,
                    fontSize: 14)),
            TextSpan(
                text: bangumiEvaluationText,
                locale: const Locale("zh-Hans", "zh"),
                style: TextStyle(color: secondaryTextColor, fontSize: 12))
          ])),
          SizedBox(height: 6),
        ],

        // Bangumi云端收藏信息
        if (BangumiApiService.isLoggedIn) ...[
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              if (_isLoadingBangumiCollection)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(
                      width: 16,
                      height: 16,
                      child: AdaptiveMediaActivityIndicator(
                        color: secondaryTextColor,
                        size: 16,
                      ),
                    ),
                    SizedBox(width: 8),
                    Text(
                      '正在加载Bangumi收藏信息...',
                      style: valueStyle.copyWith(fontSize: 12),
                    ),
                  ],
                )
              else
                RichText(
                  text: TextSpan(
                    style: valueStyle.copyWith(fontSize: 12),
                    children: [
                      TextSpan(
                        text: '我的Bangumi评分: ',
                        style: TextStyle(
                            color: AppAccentColors.current,
                            fontWeight: FontWeight.bold),
                      ),
                      if (_bangumiUserRating > 0) ...[
                        TextSpan(
                          text: '$_bangumiUserRating 分',
                          style: TextStyle(
                            color: AppAccentColors.current,
                            fontWeight: FontWeight.bold,
                            fontSize: 14,
                          ),
                        ),
                        TextSpan(
                          text: _ratingEvaluationMap[_bangumiUserRating] != null
                              ? ' (${_ratingEvaluationMap[_bangumiUserRating]})'
                              : '',
                          style: TextStyle(
                            color: AppAccentColors.current.withOpacity(0.75),
                            fontSize: 12,
                          ),
                        ),
                      ] else
                        TextSpan(
                          text: '未评分',
                          style: TextStyle(color: secondaryTextColor),
                        ),
                    ],
                  ),
                ),
              SizedBox(width: 12),
              Builder(
                builder: (context) {
                  final bool isBangumiActionEnabled =
                      !_isLoadingBangumiCollection &&
                          !_isSavingBangumiCollection;
                  final Color idleColor = isBangumiActionEnabled
                      ? textColor.withOpacity(0.9)
                      : textColor.withOpacity(0.45);

                  final button = HoverScaleTextButton(
                    onPressed:
                        isBangumiActionEnabled ? _showRatingDialog : null,
                    idleColor: idleColor,
                    hoverColor: AppAccentColors.current,
                    hoverScale: 1.1,
                    duration: const Duration(milliseconds: 180),
                    curve: Curves.easeOutCubic,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 4,
                    ),
                    textStyle: const TextStyle(fontSize: 12),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (_isSavingBangumiCollection)
                          SizedBox(
                            width: 14,
                            height: 14,
                            child: AdaptiveMediaActivityIndicator(
                              color: idleColor,
                              size: 14,
                            ),
                          )
                        else
                          const Icon(Icons.edit, size: 16),
                        const SizedBox(width: 4),
                        const Text('编辑Bangumi评分'),
                      ],
                    ),
                  );
                  return _wrapLargeScreenFocusable(
                    child: button,
                    onActivate:
                        isBangumiActionEnabled ? _showRatingDialog : null,
                    borderRadius: BorderRadius.circular(6),
                  );
                },
              ),
            ],
          ),
          SizedBox(height: 6),
          if (!_isLoadingBangumiCollection && _hasBangumiCollection) ...[
            Wrap(
              spacing: 12,
              runSpacing: 4,
              children: [
                Text(
                  '收藏状态: ${_collectionTypeLabel(_bangumiCollectionType)}',
                  style: valueStyle.copyWith(fontSize: 12),
                ),
                Text(
                  '观看进度: ${_bangumiEpisodeStatus}/${_formatEpisodeTotal(anime)}',
                  style: valueStyle.copyWith(fontSize: 12),
                ),
              ],
            ),
            SizedBox(height: 6),
          ] else if (!_isLoadingBangumiCollection) ...[
            Text(
              '尚未在Bangumi收藏此番剧',
              style:
                  valueStyle.copyWith(fontSize: 12, color: secondaryTextColor),
            ),
            SizedBox(height: 6),
          ],
          if (!_isLoadingBangumiCollection)
            Builder(builder: (context) {
              if (_bangumiComment != null && _bangumiComment!.isNotEmpty) {
                return Container(
                  width: double.infinity,
                  margin: const EdgeInsets.only(bottom: 6.0),
                  padding: const EdgeInsets.all(8.0),
                  decoration: BoxDecoration(
                    color: textColor.withOpacity(0.08),
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(
                      color: textColor.withOpacity(0.15),
                      width: 0.8,
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '我的Bangumi短评',
                        style: boldWhiteKeyStyle.copyWith(
                            fontSize: 12, fontWeight: FontWeight.w600),
                      ),
                      SizedBox(height: 4),
                      Text(
                        _bangumiComment!,
                        style: valueStyle.copyWith(fontSize: 12, height: 1.4),
                      ),
                    ],
                  ),
                );
              }
              if (_hasBangumiCollection) {
                return Text(
                  '暂无Bangumi短评',
                  style: valueStyle.copyWith(
                      fontSize: 12, color: secondaryTextColor),
                );
              }
              return const SizedBox.shrink();
            }),
        ],
        if (anime.ratingDetails != null &&
            anime.ratingDetails!.entries.any((entry) =>
                entry.key != 'Bangumi评分' &&
                entry.value is num &&
                (entry.value as num) > 0))
          Padding(
              padding: const EdgeInsets.only(bottom: 4.0, top: 2.0),
              child: Wrap(
                  spacing: 12.0,
                  runSpacing: 4.0,
                  children: anime.ratingDetails!.entries
                      .where((entry) =>
                          entry.key != 'Bangumi评分' &&
                          entry.value is num &&
                          (entry.value as num) > 0)
                      .map((entry) {
                    String siteName = entry.key;
                    if (siteName.endsWith('评分')) {
                      siteName = siteName.substring(0, siteName.length - 2);
                    }
                    final score = entry.value as num;
                    return RichText(
                        text: TextSpan(
                            style: valueStyle.copyWith(fontSize: 12),
                            children: [
                          TextSpan(
                              text: '$siteName: ',
                              style: boldWhiteKeyStyle.copyWith(
                                  fontSize: 12, fontWeight: FontWeight.normal)),
                          TextSpan(
                              text: score.toStringAsFixed(1),
                              locale: const Locale("zh-Hans", "zh"),
                              style:
                                  TextStyle(color: textColor.withOpacity(0.95)))
                        ]));
                  }).toList())),
        RichText(
          text: TextSpan(
            style: valueStyle,
            children: [
              TextSpan(text: '开播: ', style: boldWhiteKeyStyle),
              TextSpan(
                  text: (anime.airDate ?? '未知').split('T').first,
                  style: valueStyle),
            ],
          ),
        ),
        if (anime.typeDescription != null)
          Padding(
            padding: const EdgeInsets.only(top: 4.0),
            child: RichText(
              text: TextSpan(
                style: valueStyle,
                children: [
                  TextSpan(text: '类型: ', style: boldWhiteKeyStyle),
                  TextSpan(text: anime.typeDescription!),
                ],
              ),
            ),
          ),
        if (anime.totalEpisodes != null)
          Padding(
            padding: const EdgeInsets.only(top: 4.0),
            child: RichText(
              text: TextSpan(
                style: valueStyle,
                children: [
                  TextSpan(text: '话数: ', style: boldWhiteKeyStyle),
                  TextSpan(text: '${anime.totalEpisodes}'),
                ],
              ),
            ),
          ),
        if (anime.isOnAir != null)
          Padding(
            padding: const EdgeInsets.only(top: 4.0),
            child: RichText(
              text: TextSpan(
                style: valueStyle,
                children: [
                  TextSpan(text: '状态: ', style: boldWhiteKeyStyle),
                  TextSpan(text: anime.isOnAir! ? '正连载' : '已完结'),
                ],
              ),
            ),
          ),

        if (anime.isNSFW == true)
          Padding(
            padding: const EdgeInsets.only(top: 4.0),
            child: RichText(
                text: TextSpan(style: valueStyle, children: [
              TextSpan(
                  text: '限制内容: ',
                  style: boldWhiteKeyStyle.copyWith(color: Colors.redAccent)),
              TextSpan(
                  text: '是',
                  style: TextStyle(color: Colors.redAccent.withOpacity(0.85)))
            ])),
          ),
      ],
    );
  }

  Widget _buildDetailTags(BangumiAnime anime, TextStyle? sectionTitleStyle,
      Color secondaryTextColor) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (anime.tags != null && anime.tags!.isNotEmpty) ...[
          SizedBox(height: 16),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text('标签:', style: sectionTitleStyle),
              _wrapLargeScreenFocusable(
                onActivate: _openTagSearch,
                borderRadius: BorderRadius.circular(6),
                child: AdaptiveMediaIconButton(
                  onPressed: _isLargeScreenModeActive ? null : _openTagSearch,
                  desktopIcon: Ionicons.search,
                  phoneIcon: Ionicons.search,
                  tooltip: '搜索标签',
                  color: secondaryTextColor,
                ),
              ),
            ],
          ),
          SizedBox(height: 8),
          Wrap(
              spacing: 8.0,
              runSpacing: 4.0,
              children: anime.tags!
                  .map((tag) => _HoverableTag(
                        tag: tag,
                        onTap: () => _searchByTag(tag),
                        isLargeScreenMode: _isLargeScreenModeActive,
                      ))
                  .toList())
        ],
      ],
    );
  }

  Widget _buildEpisodesListView(BangumiAnime anime) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color textColor = isDark ? Colors.white : Colors.black87;
    final Color secondaryTextColor = isDark ? Colors.white70 : Colors.black54;
    final Color accentColor = AppAccentColors.current;
    final Color progressOrange =
        isDark ? Colors.orangeAccent : const Color(0xFFB45309);
    final Color progressGreen =
        isDark ? Colors.greenAccent : const Color(0xFF2E7D32);
    final Color progressBlue =
        isDark ? Colors.blueAccent : const Color(0xFF1565C0);
    final Color watchedChipBase =
        isDark ? Colors.green : const Color(0xFF2E7D32);

    final bool hasSharedEpisodes = _sharedEpisodeBuilder != null &&
        (_sharedEpisodeMap.isNotEmpty || _sharedEpisodes.isNotEmpty);
    final bool hasPlaybackEpisodes =
        _playbackDetailContext != null && _playbackEpisodeMap.isNotEmpty;

    if (_shouldLoadPlaybackEpisodes && _isLoadingPlaybackEpisodes) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(20.0),
          child: AdaptiveMediaActivityIndicator(color: textColor),
        ),
      );
    }

    if (_shouldLoadPlaybackEpisodes && _playbackEpisodesError != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(20.0),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Ionicons.alert_circle_outline,
                  color: Colors.orangeAccent, size: 42),
              SizedBox(height: 12),
              Text(
                _playbackEpisodesError!,
                style: TextStyle(color: secondaryTextColor),
                textAlign: TextAlign.center,
              ),
              SizedBox(height: 16),
              AdaptiveMediaActionButton(
                label: '重新加载',
                onPressed: _loadPlaybackEpisodes,
                desktopIcon: Icons.refresh,
                phoneIcon: Icons.refresh,
                compact: true,
              ),
            ],
          ),
        ),
      );
    }

    if (_sharedEpisodeBuilder != null && _isLoadingSharedEpisodes) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(20.0),
          child: AdaptiveMediaActivityIndicator(color: textColor),
        ),
      );
    }

    if (_sharedEpisodeBuilder != null && _sharedEpisodesError != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(20.0),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Ionicons.alert_circle_outline,
                  color: Colors.orangeAccent, size: 42),
              SizedBox(height: 12),
              Text(
                _sharedEpisodesError!,
                style: TextStyle(color: secondaryTextColor),
                textAlign: TextAlign.center,
              ),
              SizedBox(height: 16),
              AdaptiveMediaActionButton(
                label: '重新加载',
                onPressed: _loadSharedEpisodes,
                desktopIcon: Icons.refresh,
                phoneIcon: Icons.refresh,
                compact: true,
              )
            ],
          ),
        ),
      );
    }

    if (anime.episodeList == null || anime.episodeList!.isEmpty) {
      return Center(
        child: Text(
          '暂无剧集信息',
          locale: const Locale("zh-Hans", "zh"),
          style: TextStyle(color: secondaryTextColor),
        ),
      );
    }

    final episodes = anime.episodeList!;
    final displayEpisodes =
        _isEpisodeListReversed ? episodes.reversed.toList() : episodes;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 8, 8, 0),
          child: Row(
            children: [
              Text(
                '共${displayEpisodes.length}集',
                locale: const Locale('zh-Hans', 'zh'),
                style: TextStyle(
                  color: secondaryTextColor,
                  fontSize: 12,
                ),
              ),
              SizedBox(width: 12),
              Builder(builder: (context) {
                final lastWatched = _lastWatchedEpisode;
                if (lastWatched == null) {
                  // 没有任何实际播放记录时明确提示，而不是隐藏该元素。
                  return Text(
                    '上次观看：没有记录',
                    locale: const Locale('zh-Hans', 'zh'),
                    style: TextStyle(
                      color: secondaryTextColor,
                      fontSize: 12,
                    ),
                  );
                }
                final episodeId = lastWatched.episodeId;
                if (episodeId != null) {
                  // 查找对应的剧集
                  final episode = episodes.firstWhere(
                    (ep) => ep.id == episodeId,
                    orElse: () => episodes.first,
                  );
                  // 提取标题的第一个词作为剧集标识
                  final title = episode.title;
                  final parts = title.split(' ');
                  if (parts.isNotEmpty) {
                    final firstPart = parts[0];
                    return Text(
                      '上次观看：$firstPart',
                      locale: const Locale('zh-Hans', 'zh'),
                      style: TextStyle(
                        color: secondaryTextColor,
                        fontSize: 12,
                      ),
                    );
                  }
                }
                return const SizedBox.shrink();
              }),
              const Spacer(),
              _wrapLargeScreenFocusable(
                onActivate: _isCleaningEpisodeHistory
                    ? null
                    : () => _showEpisodeListCleanupDialog(anime),
                borderRadius: BorderRadius.circular(6),
                child: HoverScaleTextButton(
                  onPressed:
                      _isLargeScreenModeActive || _isCleaningEpisodeHistory
                          ? null
                          : () => _showEpisodeListCleanupDialog(anime),
                  idleColor: _isCleaningEpisodeHistory
                      ? secondaryTextColor.withOpacity(0.35)
                      : secondaryTextColor,
                  hoverColor: accentColor,
                  hoverScale: 1.1,
                  duration: const Duration(milliseconds: 180),
                  curve: Curves.easeOutCubic,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 6,
                  ),
                  textStyle: const TextStyle(fontSize: 12),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Ionicons.trash_outline, size: 16),
                      const SizedBox(width: 4),
                      Text(
                        _isCleaningEpisodeHistory ? '处理中' : '清理记录',
                        locale: const Locale('zh-Hans', 'zh'),
                      ),
                    ],
                  ),
                ),
              ),
              _wrapLargeScreenFocusable(
                onActivate: () {
                  setState(() {
                    _isEpisodeListReversed = !_isEpisodeListReversed;
                  });
                },
                borderRadius: BorderRadius.circular(6),
                child: HoverScaleTextButton(
                  onPressed: _isLargeScreenModeActive
                      ? null
                      : () {
                          setState(() {
                            _isEpisodeListReversed = !_isEpisodeListReversed;
                          });
                        },
                  idleColor: secondaryTextColor,
                  hoverColor: accentColor,
                  hoverScale: 1.1,
                  duration: const Duration(milliseconds: 180),
                  curve: Curves.easeOutCubic,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 6,
                  ),
                  textStyle: const TextStyle(fontSize: 12),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Ionicons.swap_vertical_outline, size: 16),
                      const SizedBox(width: 4),
                      Text(
                        _isEpisodeListReversed ? '倒序' : '正序',
                        locale: const Locale('zh-Hans', 'zh'),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
        SizedBox(height: 4),
        Expanded(
          child: SettingsNoRippleTheme(
            child: ListView.builder(
              key: ValueKey(_isEpisodeListReversed),
              padding:
                  const EdgeInsets.symmetric(horizontal: 8.0, vertical: 8.0),
              itemCount: displayEpisodes.length,
              itemBuilder: (context, index) {
                final episode = displayEpisodes[index];
                final playbackEpisode = hasPlaybackEpisodes
                    ? _playbackEpisodeMap[episode.id]
                    : null;
                final playbackPlayable = playbackEpisode != null
                    ? _playbackPlayableMap[episode.id]
                    : null;
                final sharedEpisode =
                    hasSharedEpisodes ? _resolveSharedEpisode(episode) : null;
                final sharedPlayable = sharedEpisode != null
                    ? _sharedPlayableFor(sharedEpisode)
                    : null;
                final sourcePlayable = playbackPlayable ?? sharedPlayable;
                final bool sourcePlayableAvailable =
                    (playbackEpisode != null && playbackPlayable != null) ||
                        (sharedEpisode != null &&
                            sharedPlayable != null &&
                            sharedEpisode.fileExists);
                final sourceProgress =
                    playbackEpisode?.progress ?? sharedEpisode?.progress;
                final sourceAvailabilityLabel = playbackEpisode != null
                    ? _playbackDetailContext!.sourceLabel
                    : '共享媒体';
                final historyFuture = _episodeHistoryFutures.putIfAbsent(
                  episode.id,
                  () {
                    final sourceHistory = playbackEpisode?.historyItem;
                    if (sourceHistory != null) {
                      return Future<WatchHistoryItem?>.value(sourceHistory);
                    }
                    if (_mediaLibraryScope != null) {
                      return WatchHistoryManager.getMatchedItemsForEpisode(
                              anime.id, episode.id)
                          .then((items) => items
                              .where(_mediaLibraryScope!.contains)
                              .firstOrNull);
                    }
                    return WatchHistoryManager.getHistoryItemByEpisode(
                        anime.id, episode.id);
                  },
                );

                return FutureBuilder<WatchHistoryItem?>(
                  future: historyFuture,
                  builder: (context, historySnapshot) {
                    final bool enableEpisodeHover = !globals.isTouch;
                    final bool isEpisodeHovered = enableEpisodeHover &&
                        _hoveredEpisodeTileId == episode.id;
                    Widget leadingIcon =
                        SizedBox(width: 20); // Default empty space
                    String? progressText;
                    Color? tileColor;
                    Color iconColor =
                        progressOrange.withOpacity(0.8); // Default for playing

                    double progress = sourceProgress ?? 0.0;
                    bool progressFromHistory = false;
                    bool isFromScan = false;
                    final historyItem =
                        historySnapshot.connectionState == ConnectionState.done
                            ? historySnapshot.data
                            : null;

                    if (historyItem != null) {
                      final historyProgress = historyItem.watchProgress;
                      if (historyProgress >= progress) {
                        progress = historyProgress;
                        progressFromHistory = true;
                      }
                      isFromScan = historyItem.isFromScan;
                    }

                    if (progress > 0.95) {
                      leadingIcon = Icon(Ionicons.checkmark_circle,
                          color: progressGreen.withOpacity(0.8), size: 16);
                      tileColor = textColor.withOpacity(0.03);
                      progressText = '已看完';
                    } else if (progress > 0.01) {
                      leadingIcon = Icon(Ionicons.play_circle_outline,
                          color: iconColor, size: 16);
                      progressText = '${(progress * 100).toStringAsFixed(0)}%';
                    } else if (isFromScan) {
                      leadingIcon = Icon(Ionicons.play_circle_outline,
                          color: progressGreen.withOpacity(0.8), size: 16);
                      progressText = '未播放';
                    } else if (sourcePlayableAvailable) {
                      leadingIcon = Icon(Ionicons.play_circle_outline,
                          color: progressBlue.withOpacity(0.8), size: 16);
                      progressText = sourceAvailabilityLabel;
                    } else if (historySnapshot.connectionState ==
                            ConnectionState.done &&
                        historyItem == null) {
                      leadingIcon = Icon(Ionicons.play_circle_outline,
                          color: secondaryTextColor.withOpacity(0.4), size: 16);
                      progressText = '未找到';
                    }
                    final bool isEpisodeWatched =
                        _dandanplayWatchStatus[episode.id] == true;
                    Color? progressTextColor;
                    if (progressText != null) {
                      if (progress > 0.95) {
                        progressTextColor = progressGreen.withOpacity(0.9);
                      } else if (progress > 0.01) {
                        progressTextColor = progressOrange
                            .withOpacity(progressFromHistory ? 0.95 : 0.9);
                      } else if (progressText == '未播放') {
                        progressTextColor = progressGreen.withOpacity(0.9);
                      } else if (progressText == sourceAvailabilityLabel) {
                        progressTextColor = progressBlue.withOpacity(0.85);
                      } else {
                        progressTextColor = secondaryTextColor.withOpacity(0.6);
                      }
                    }

                    final tile = MouseRegion(
                      cursor: enableEpisodeHover
                          ? SystemMouseCursors.click
                          : SystemMouseCursors.basic,
                      onEnter: enableEpisodeHover
                          ? (_) =>
                              setState(() => _hoveredEpisodeTileId = episode.id)
                          : null,
                      onExit: enableEpisodeHover
                          ? (_) {
                              if (_hoveredEpisodeTileId == episode.id) {
                                setState(() => _hoveredEpisodeTileId = null);
                              }
                            }
                          : null,
                      child: ColoredBox(
                        color: tileColor ?? Colors.transparent,
                        child: AdaptiveMediaListTile(
                          leading: leadingIcon,
                          title: Row(
                            children: [
                              Expanded(
                                child: Text(episode.title,
                                    locale: const Locale('zh-Hans', 'zh'),
                                    style: TextStyle(
                                        color: isEpisodeHovered
                                            ? accentColor
                                            : textColor.withOpacity(0.9),
                                        fontSize: 13),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis),
                              ),
                              if (DandanplayService.isLoggedIn &&
                                  _dandanplayWatchStatus
                                      .containsKey(episode.id))
                                Container(
                                  margin: const EdgeInsets.only(left: 8),
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 6, vertical: 2),
                                  decoration: BoxDecoration(
                                    color: isEpisodeWatched
                                        ? watchedChipBase.withOpacity(0.2)
                                        : Colors.transparent,
                                    border: Border.all(
                                      color: isEpisodeWatched
                                          ? watchedChipBase.withOpacity(0.6)
                                          : Colors.transparent,
                                      width: 1,
                                    ),
                                    borderRadius: BorderRadius.circular(4),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      if (isEpisodeWatched)
                                        Icon(
                                          Ionicons.cloud,
                                          color:
                                              watchedChipBase.withOpacity(0.9),
                                          size: 12,
                                        ),
                                      if (isEpisodeWatched) SizedBox(width: 4),
                                      Text(
                                        isEpisodeWatched ? '已看' : '',
                                        locale: const Locale('zh-Hans', 'zh'),
                                        style: TextStyle(
                                          color:
                                              watchedChipBase.withOpacity(0.9),
                                          fontSize: 10,
                                          fontWeight: FontWeight.w500,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                            ],
                          ),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (progressText != null)
                                Text(
                                  progressText,
                                  locale: const Locale('zh-Hans', 'zh'),
                                  style: TextStyle(
                                    color: progressTextColor,
                                    fontSize: 11,
                                  ),
                                ),
                              if (DandanplayService.isLoggedIn)
                                _EpisodeWatchToggleButton(
                                  isEnabled: !isEpisodeWatched,
                                  isHovered: !globals.isTouch &&
                                      !isEpisodeWatched &&
                                      _hoveredWatchToggleEpisodeId ==
                                          episode.id,
                                  isLargeScreenMode: _isLargeScreenModeActive,
                                  onHoverChanged: (value) {
                                    if (!mounted || isEpisodeWatched) return;
                                    setState(() {
                                      _hoveredWatchToggleEpisodeId =
                                          value ? episode.id : null;
                                    });
                                  },
                                  onTap: isEpisodeWatched
                                      ? null
                                      : () async {
                                          try {
                                            final newStatus =
                                                !(_dandanplayWatchStatus[
                                                        episode.id] ??
                                                    false);
                                            await updateEpisodeWatchStatus(
                                              episode.id,
                                              newStatus,
                                            );
                                            setState(() {
                                              _dandanplayWatchStatus[
                                                  episode.id] = newStatus;
                                            });
                                          } catch (e) {
                                            _showBlurSnackBar(context,
                                                '更新观看状态失败: ${e.toString()}');
                                          }
                                        },
                                  icon: isEpisodeWatched
                                      ? Ionicons.checkmark_circle
                                      : Ionicons.checkmark_circle_outline,
                                  idleColor: isEpisodeWatched
                                      ? progressGreen
                                      : secondaryTextColor.withOpacity(0.4),
                                ),
                            ],
                          ),
                          onTap: _isLargeScreenModeActive
                              ? null
                              : () => _playEpisodeFromSourceOrHistory(
                                    anime: anime,
                                    episode: episode,
                                    historyItem: historyItem,
                                    historyState:
                                        historySnapshot.connectionState,
                                    sourcePlayableAvailable:
                                        sourcePlayableAvailable,
                                    sourcePlayable: sourcePlayable,
                                  ),
                        ),
                      ),
                    );
                    return _wrapLargeScreenFocusable(
                      child: tile,
                      onActivate: () => _playEpisodeFromSourceOrHistory(
                        anime: anime,
                        episode: episode,
                        historyItem: historyItem,
                        historyState: historySnapshot.connectionState,
                        sourcePlayableAvailable: sourcePlayableAvailable,
                        sourcePlayable: sourcePlayable,
                      ),
                      borderRadius: BorderRadius.circular(6),
                      autofocus: index == 0,
                    );
                  },
                );
              },
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildContent({Widget? inlineHeaderAction}) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color textColor = isDark ? Colors.white : Colors.black87;
    final Color secondaryTextColor = isDark ? Colors.white70 : Colors.black54;

    if (_isLoading) {
      return Center(child: AdaptiveMediaActivityIndicator(color: textColor));
    }
    if (_error != null || _detailedAnime == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(16.0),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text('加载详情失败:',
                  locale: Locale("zh-Hans", "zh"),
                  style: TextStyle(color: textColor.withOpacity(0.8))),
              SizedBox(height: 8),
              Text(
                _error ?? '未知错误',
                locale: Locale("zh-Hans", "zh"),
                style: TextStyle(color: secondaryTextColor.withOpacity(0.9)),
                textAlign: TextAlign.center,
              ),
              SizedBox(height: 20),
              AdaptiveMediaActionButton(
                label: '重试',
                onPressed: _fetchAnimeDetails,
                desktopIcon: Icons.refresh,
                phoneIcon: Icons.refresh,
                compact: true,
              ),
              SizedBox(height: 10),
              if (!widget.embeddedInPlayback)
                AdaptiveMediaActionButton(
                  label: '关闭',
                  onPressed: _dismissDetailIfNeeded,
                  compact: true,
                ),
            ],
          ),
        ),
      );
    }

    final anime = _detailedAnime!;
    final playbackDetail = _playbackDetailContext;
    final usesPlaybackHeader =
        playbackDetail != null && !playbackDetail.usesLocalLibraryDetail;
    final displayTitle = usesPlaybackHeader
        ? playbackDetail.displayTitle
        : (_sharedSummary?.nameCn?.isNotEmpty == true)
            ? _sharedSummary!.nameCn!
            : anime.nameCn;
    final playbackSubtitle = playbackDetail?.subtitle?.trim();
    final displaySubTitle = usesPlaybackHeader
        ? playbackDetail.isIdentified
            ? playbackSubtitle?.isNotEmpty == true
                ? playbackSubtitle!
                : anime.name
            : playbackDetail.title
        : (_sharedSummary?.name.isNotEmpty == true)
            ? _sharedSummary!.name
            : anime.name;
    // 获取是否启用页面切换动画
    final enableAnimation = _appearanceSettings?.enablePageAnimation ?? false;
    final bool isDesktopOrTablet =
        AppDisplaySurfaceScope.of(context) != AppDisplaySurface.phone;

    // 加载上次观看记录
    if (anime.id > 0 && _lastWatchedEpisode == null && !_isLoadingLastWatched) {
      _loadLastWatchedEpisode(anime.id);
    }

    return NipaplayAnimeDetailLayout(
      title: displayTitle,
      subtitle: displaySubTitle,
      sourceLabel: playbackDetail?.sourceLabel ?? _sharedSourceLabel,
      headerActions:
          inlineHeaderAction == null ? null : <Widget>[inlineHeaderAction],
      onClose: widget.embeddedInPlayback ? null : _dismissDetailIfNeeded,
      tabController: _tabController,
      showTabs: !isDesktopOrTablet,
      enableAnimation: enableAnimation,
      isDesktopOrTablet: isDesktopOrTablet,
      infoView: RepaintBoundary(child: _buildSummaryView(anime)),
      episodesView: RepaintBoundary(child: _buildEpisodesListView(anime)),
      desktopView: isDesktopOrTablet ? _buildDesktopTabletLayout(anime) : null,
    );
  }

  String? _getPosterUrl() {
    final anime = _detailedAnime;
    final sharedSummary = _sharedSummary;
    final playbackDetail = _playbackDetailContext;
    final playbackImageUrl =
        playbackDetail != null && !playbackDetail.usesLocalLibraryDetail
            ? playbackDetail.imageUrl?.trim()
            : null;
    if (anime == null &&
        sharedSummary == null &&
        playbackImageUrl?.isNotEmpty != true) {
      return null;
    }

    String coverImageUrl = playbackImageUrl?.isNotEmpty == true
        ? playbackImageUrl!
        : sharedSummary?.imageUrl ?? anime?.imageUrl ?? '';
    if (coverImageUrl.isEmpty) return null;

    if (kIsWeb) {
      coverImageUrl =
          WebRemoteAccessService.imageProxyUrl(coverImageUrl) ?? coverImageUrl;
    }
    return coverImageUrl;
  }

  Future<void> _resolveImmersiveBackdrop() async {
    final requestId = ++_immersiveBackdropRequestId;
    final anime = _detailedAnime;
    final custom = anime?.backgroundImageUrl?.trim();

    String? bangumiLarge;
    final subjectId = anime == null ? null : _extractBangumiSubjectId(anime);
    if (subjectId != null) {
      final server = Uri.parse(await NetworkSettings.getBangumiServer());
      bangumiLarge = server.replace(
        path:
            '${server.path}/v0/subjects/$subjectId/image'.replaceAll('//', '/'),
        queryParameters: const {'type': 'large'},
      ).toString();
    }
    if (!mounted || requestId != _immersiveBackdropRequestId) return;
    List<String> candidates(String? tmdb) => mediaDetailBackdropCandidates(
          custom: custom,
          tmdb: tmdb,
          bangumiLarge: bangumiLarge,
          poster: _getPosterUrl(),
        )
            .map((url) =>
                kIsWeb ? WebRemoteAccessService.imageProxyUrl(url) ?? url : url)
            .toList();
    // Cached/custom/Bangumi artwork remains visible while TMDB is resolved.
    if (_immersiveBackdropUrl == null || custom?.isNotEmpty == true) {
      final initial = candidates(null);
      setState(() {
        _immersiveBackdropUrl = initial.firstOrNull;
        _immersiveBackdropFallbacks = initial.skip(1).toList();
      });
    }
    final artwork = anime != null && anime.id > 0
        ? await _tmdbArtworkService.resolve(anime)
        : null;
    if (!mounted || requestId != _immersiveBackdropRequestId) return;
    final backgrounds = candidates(artwork?.backdropUrl);
    final logo = artwork?.logoUrl;
    setState(() {
      _immersiveBackdropUrl = backgrounds.firstOrNull;
      _immersiveBackdropFallbacks = backgrounds.skip(1).toList();
      _immersiveLogoUrl = kIsWeb && logo != null
          ? WebRemoteAccessService.imageProxyUrl(logo) ?? logo
          : logo;
    });
    if (artwork != null && anime != null) {
      final stills = await _tmdbArtworkService.resolveEpisodeStills(
          anime, artwork.reference);
      if (!mounted || requestId != _immersiveBackdropRequestId) return;
      setState(() => _immersiveEpisodeStills = stills.map((id, url) => MapEntry(
          id, kIsWeb ? WebRemoteAccessService.imageProxyUrl(url) ?? url : url)));
    }
  }

  String _immersiveSummary(BangumiAnime anime) {
    final playbackDetail = _playbackDetailContext;
    final allowPlaybackOverrides =
        playbackDetail != null && !playbackDetail.usesLocalLibraryDetail;
    final playbackSummary =
        allowPlaybackOverrides ? playbackDetail.summary?.trim() : null;
    return normalizeImmersiveSummaryText(
      playbackSummary?.isNotEmpty == true
          ? playbackSummary!
          : _sharedSummary?.summary?.trim().isNotEmpty == true
              ? _sharedSummary!.summary!
              : (anime.summary ?? ''),
    );
  }

  List<String> _immersiveMetadata(BangumiAnime anime) {
    final values = <String>[];
    final type = anime.typeDescription?.trim();
    if (type?.isNotEmpty == true) values.add(type!);

    final airDate = anime.airDate?.trim();
    if (airDate?.isNotEmpty == true) {
      final match = RegExp(r'^(\d{4})').firstMatch(airDate!);
      if (match != null) values.add(match.group(1)!);
    }

    final total = _getTotalEpisodeCount(anime);
    if (total > 0) values.add('共 $total 集');

    final studio = _studioFromMetadata(anime.metadata);
    if (studio != null) values.add(studio);
    return values;
  }

  String? _studioFromMetadata(List<String>? metadata) {
    if (metadata == null) return null;
    const acceptedKeys = <String>{
      '动画制作',
      '動畫製作',
      '制作公司',
      '製作公司',
      'studio',
    };
    for (final item in metadata) {
      final parts = item.split(RegExp(r'[:：]'));
      if (parts.length < 2) continue;
      final key = parts.first.trim().toLowerCase();
      if (!acceptedKeys.contains(key)) continue;
      final value = parts.sublist(1).join(':').trim();
      if (value.isNotEmpty) return value;
    }
    return null;
  }

  double? _immersiveBangumiRating(BangumiAnime anime) {
    final value = anime.ratingDetails?['Bangumi评分'];
    if (value is num && value > 0) return value.toDouble();
    return null;
  }

  String _formatPlaybackTime(int seconds) {
    if (seconds <= 0) return '0:00';
    final duration = Duration(seconds: seconds);
    final minutes = duration.inMinutes.remainder(60).toString().padLeft(2, '0');
    final secs = duration.inSeconds.remainder(60).toString().padLeft(2, '0');
    if (duration.inHours > 0) {
      return '${duration.inHours}:$minutes:$secs';
    }
    return '${duration.inMinutes}:$secs';
  }

  /// 远程库记录的 Bangumi 剧集编号可能与详情页不一致（手动匹配、清除匹配
  /// 记录都会留下缺号），此时按归一化后的「第 N 话」集数回退匹配，避免
  /// 整集显示为「找不到视频文件」。
  SharedRemoteEpisode? _resolveSharedEpisode(EpisodeData episode) {
    final direct = _sharedEpisodeMap[episode.id];
    if (direct != null) return direct;
    if (_sharedEpisodes.isEmpty) return null;

    final number = EpisodeNumberExtractor.extract(episode.title);
    if (number == null) return null;

    final claimed = <int>{
      for (final row in _detailedAnime?.episodeList ?? const <EpisodeData>[])
        row.id,
    };
    for (final candidate in _sharedEpisodes) {
      final candidateId = candidate.episodeId;
      // 已被精确编号占用的记录不参与回退，防止同一文件播两次。
      if (candidateId != null && claimed.contains(candidateId)) continue;
      if (EpisodeNumberExtractor.extract(candidate.title) == number) {
        return candidate;
      }
    }
    return null;
  }

  PlayableItem? _sharedPlayableFor(SharedRemoteEpisode? episode) {
    if (episode == null) return null;
    final episodeId = episode.episodeId;
    if (episodeId != null) {
      final direct = _sharedPlayableMap[episodeId];
      if (direct != null) return direct;
    }
    final builder = _sharedEpisodeBuilder;
    if (builder == null) return null;
    return _sharedPlayableByShareId.putIfAbsent(
      episode.shareId,
      () => builder(episode).withMediaLibraryScope(_mediaLibraryScope),
    );
  }

  PlayableItem? _sourcePlayableForEpisode(EpisodeData episode) {
    return _playbackPlayableMap[episode.id] ??
        _sharedPlayableFor(_resolveSharedEpisode(episode));
  }

  bool _sourcePlayableAvailableForEpisode(EpisodeData episode) {
    final playbackEpisode = _playbackEpisodeMap[episode.id];
    if (playbackEpisode != null && _playbackPlayableMap[episode.id] != null) {
      return true;
    }
    final sharedEpisode = _resolveSharedEpisode(episode);
    return sharedEpisode != null &&
        sharedEpisode.fileExists &&
        _sharedPlayableFor(sharedEpisode) != null;
  }

  double? _sourceProgressForEpisode(EpisodeData episode) {
    return _playbackEpisodeMap[episode.id]?.progress ??
        _resolveSharedEpisode(episode)?.progress;
  }

  Future<WatchHistoryItem?> _historyForEpisode(
    BangumiAnime anime,
    EpisodeData episode,
  ) {
    return _episodeHistoryFutures.putIfAbsent(episode.id, () async {
      final sourceHistory = _playbackEpisodeMap[episode.id]?.historyItem;
      final WatchHistoryItem? result = sourceHistory ??
          (_mediaLibraryScope == null
              ? await WatchHistoryManager.getHistoryItemByEpisode(
                  anime.id, episode.id)
              : (await WatchHistoryManager.getMatchedItemsForEpisode(
                      anime.id, episode.id))
                  .where(_mediaLibraryScope!.contains)
                  .firstOrNull);
      _resolvedEpisodeHistory[episode.id] = result;
      return result;
    });
  }

  /// 剧集是否已有可播放资源（媒体源文件匹配信息或本地/远程历史文件）。
  bool _episodeHasPlayableResource(EpisodeData episode) {
    if (_sourcePlayableAvailableForEpisode(episode)) return true;
    final history = _resolvedEpisodeHistory[episode.id];
    return history != null && history.filePath.isNotEmpty;
  }

  Future<void> _playImmersiveEpisode(
    BangumiAnime anime,
    EpisodeData episode, {
    WatchHistoryItem? knownHistory,
  }) async {
    final history = knownHistory ?? await _historyForEpisode(anime, episode);
    if (!mounted) return;
    await _playEpisodeFromSourceOrHistory(
      anime: anime,
      episode: episode,
      historyItem: history,
      historyState: ConnectionState.done,
      sourcePlayableAvailable: _sourcePlayableAvailableForEpisode(episode),
      sourcePlayable: _sourcePlayableForEpisode(episode),
    );
  }

  /// 解析主“播放”按钮的目标剧集、按钮文案与详情。
  ///
  /// 规则：
  /// - 无观看记录：开始观看第一话。
  /// - 上次观看未播完（<90%）：继续观看该话。
  /// - 上次观看已播完（≥90%）：优先指向下一话（若下一话存在可播放资源）；
  ///   找不到下一话的资源/文件匹配信息时，停留在观看当前话。
  ({
    EpisodeData episode,
    String label,
    String? detail,
    WatchHistoryItem? knownHistory
  }) _resolveImmersivePrimary(List<EpisodeData> episodes) {
    final lastWatched = _lastWatchedEpisode;
    if (lastWatched == null) {
      return (
        episode: episodes.first,
        label: '开始观看',
        detail: null,
        knownHistory: null,
      );
    }

    final lastIndex =
        episodes.indexWhere((episode) => episode.id == lastWatched.episodeId);
    if (lastIndex < 0) {
      return (
        episode: episodes.first,
        label: '开始观看',
        detail: null,
        knownHistory: null,
      );
    }

    final lastEpisode = episodes[lastIndex];
    final isFinished = lastWatched.watchProgress >= _kFinishedWatchThreshold;
    if (!isFinished) {
      // 历史记录的 lastPosition/duration 单位为毫秒，格式化前换算为秒。
      final detail = _hasReliableLocalDuration(lastWatched)
          ? '${lastWatched.episodeTitle ?? '上次观看'}  ${_formatPlaybackTime(lastWatched.lastPosition ~/ 1000)} / ${_formatPlaybackTime(lastWatched.duration ~/ 1000)}'
          : lastWatched.episodeTitle ?? '上次观看';
      return (
        episode: lastEpisode,
        label: '继续观看',
        detail: detail,
        knownHistory: lastWatched,
      );
    }

    final nextIndex = lastIndex + 1;
    if (nextIndex < episodes.length &&
        _episodeHasPlayableResource(episodes[nextIndex])) {
      return (
        episode: episodes[nextIndex],
        label: '观看第 ${nextIndex + 1} 话',
        detail: null,
        knownHistory: null,
      );
    }
    return (
      episode: lastEpisode,
      label: '观看第 ${lastIndex + 1} 话',
      detail: null,
      knownHistory: lastWatched,
    );
  }

  Future<void> _playImmersivePrimary(BangumiAnime anime) async {
    final episodes = anime.episodeList ?? const <EpisodeData>[];
    if (episodes.isEmpty) {
      _showBlurSnackBar(context, '当前没有可播放的剧集');
      return;
    }
    final resolved = _resolveImmersivePrimary(episodes);
    await _playImmersiveEpisode(
      anime,
      resolved.episode,
      knownHistory: resolved.knownHistory,
    );
  }

  void _openImmersiveComments() {
    if (_hasOpenedCommentsTab) {
      setState(() => _isImmersiveCommentsOpen = true);
      return;
    }
    setState(() => _hasOpenedCommentsTab = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      setState(() => _isImmersiveCommentsOpen = true);
    });
  }

  void _handleImmersiveEscape() {
    if (_isImmersiveCommentsOpen) {
      setState(() => _isImmersiveCommentsOpen = false);
      return;
    }
    _dismissDetailIfNeeded();
  }

  Widget _buildImmersiveCommentsPanel(BangumiAnime anime) {
    final userInfo = BangumiApiService.userInfo;
    final currentUserId = userInfo?['id'] as int? ?? 0;
    String userAvatar = '';
    final rawAvatar = userInfo?['avatar'];
    if (rawAvatar is String) {
      userAvatar = rawAvatar;
    } else if (rawAvatar is Map<String, dynamic>) {
      userAvatar = (rawAvatar['large'] as String?) ??
          (rawAvatar['medium'] as String?) ??
          '';
    }
    final userNickname = (userInfo?['nickname'] as String?) ??
        (userInfo?['username'] as String?) ??
        '';
    final myComment = BangumiApiService.isLoggedIn
        ? BangumiMyCommentData(
            nickname: userNickname,
            avatarUrl: userAvatar,
            rate: _bangumiUserRating,
            comment: _bangumiComment ?? '',
            updatedAt: _myCommentTimestamp > 0
                ? _myCommentTimestamp
                : DateTime.now().millisecondsSinceEpoch ~/ 1000,
          )
        : null;

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 12, 8, 8),
          child: Row(
            children: [
              const Text(
                '评论',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const Spacer(),
              IconButton(
                tooltip: '关闭评论',
                onPressed: () =>
                    setState(() => _isImmersiveCommentsOpen = false),
                icon: const Icon(Ionicons.close, color: Colors.white70),
              ),
            ],
          ),
        ),
        Divider(height: 1, color: Colors.white.withValues(alpha: 0.1)),
        Expanded(
          child: NotificationListener<ScrollNotification>(
            onNotification: (notification) {
              if (notification is ScrollEndNotification &&
                  notification.metrics.pixels >=
                      notification.metrics.maxScrollExtent) {
                (_commentsWidgetKey.currentState as dynamic)?.loadMore();
              }
              return false;
            },
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(18, 14, 18, 24),
              child: BangumiCommentsWidget(
                key: _commentsWidgetKey,
                subjectId: _bangumiSubjectId,
                dandanplayId: anime.id,
                onEditRating:
                    BangumiApiService.isLoggedIn ? _showCommentDialog : null,
                myComment: myComment,
                currentUserId: currentUserId,
                commentsVersion: _commentsVersion,
                onMyCommentTimestamp: (timestamp) {
                  if (!mounted || timestamp == _myCommentTimestamp) return;
                  setState(() => _myCommentTimestamp = timestamp);
                  if (_bangumiSubjectId != null) {
                    _saveCommentTimestamp(_bangumiSubjectId!, timestamp);
                  }
                },
              ),
            ),
          ),
        ),
      ],
    );
  }

  Future<void> _showImmersiveEpisodeSelector(BangumiAnime anime) async {
    final episodes = anime.episodeList ?? const <EpisodeData>[];
    if (episodes.isEmpty) return;
    // 弹窗打开前先解析各集观看历史（本地 + dandanplay），
    // 保证列表能同步展示观看标记。
    await Future.wait(episodes.map(
      (e) => _historyForEpisode(anime, e).catchError((_) => null),
    ));
    if (!mounted) return;
    final selected = await BlurDialog.show<EpisodeData>(
      context: context,
      title: '选择剧集',
      desktopMaxWidth: 560,
      desktopMaxHeightFactor: 0.8,
      contentWidget: SizedBox(
        height: 430,
        child: ListView.separated(
          itemCount: episodes.length,
          separatorBuilder: (_, __) =>
              Divider(height: 1, color: Colors.white.withValues(alpha: 0.08)),
          itemBuilder: (dialogContext, index) {
            final episode = episodes[index];
            final history = _resolvedEpisodeHistory[episode.id];
            final sourceProgress = _sourceProgressForEpisode(episode) ?? 0;
            final progress = history == null
                ? sourceProgress
                : history.watchProgress > sourceProgress
                    ? history.watchProgress
                    : sourceProgress;
            final completed = progress >= _kFinishedWatchThreshold ||
                _dandanplayWatchStatus[episode.id] == true;
            final unavailable = !_episodeHasPlayableResource(episode);
            return ListTile(
              dense: true,
              title: Text(
                '第 ${index + 1} 话',
                style: const TextStyle(color: Colors.white),
              ),
              subtitle: Text(
                episode.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white60),
              ),
              trailing: unavailable
                  ? const ImmersiveEpisodeUnavailableBadge()
                  : completed
                      ? Container(
                          width: 20,
                          height: 20,
                          decoration: BoxDecoration(
                            color: const Color(0xFF2E7D32),
                            shape: BoxShape.circle,
                            // 深色描边+阴影，与剧集轨道上的绿勾一致
                            border: Border.all(
                              color: Colors.black.withValues(alpha: 0.45),
                              width: 1.5,
                            ),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withValues(alpha: 0.25),
                                blurRadius: 2,
                                offset: const Offset(0, 1),
                              ),
                            ],
                          ),
                          child: const Icon(
                            Ionicons.checkmark,
                            color: Colors.white,
                            size: 13,
                          ),
                        )
                      : const Icon(
                          Ionicons.play_outline,
                          color: Colors.white54,
                          size: 19,
                        ),
              onTap: () => Navigator.of(dialogContext).pop(episode),
            );
          },
        ),
      ),
    );
    if (!mounted || selected == null) return;
    await _playImmersiveEpisode(anime, selected);
  }

  bool _isRemoteHistoryItem(WatchHistoryItem history) {
    final filePath = history.filePath;
    final lowerPath = filePath.toLowerCase();
    return history.isDandanplayRemote ||
        lowerPath.startsWith('http://') ||
        lowerPath.startsWith('https://') ||
        lowerPath.startsWith('jellyfin://') ||
        lowerPath.startsWith('emby://') ||
        MediaSourceUtils.isWebDavPath(filePath) ||
        MediaSourceUtils.isSmbPath(filePath);
  }

  bool _hasReliableLocalDuration(WatchHistoryItem? history) {
    return history != null &&
        history.filePath.isNotEmpty &&
        !_isRemoteHistoryItem(history) &&
        history.duration > 0;
  }

  Future<void> _changeImmersiveBackdrop(BangumiAnime anime) async {
    final result = await TextInputDialog.show(
      context,
      title: '修改背景图',
      subtitle: '填写 HTTP(S) 图片 URL；留空保存将恢复使用海报。',
      hintText: 'https://example.com/background.jpg',
      initialValue: anime.backgroundImageUrl ?? '',
      minLines: 1,
      allowEmpty: true,
    );
    if (!mounted || result == null) return;

    final value = result.trim();
    if (value.isNotEmpty) {
      final uri = Uri.tryParse(value);
      if (uri == null ||
          !(uri.scheme == 'http' || uri.scheme == 'https') ||
          uri.host.isEmpty) {
        _showBlurSnackBar(context, '请输入有效的 HTTP(S) 图片 URL');
        return;
      }
    }

    try {
      final updated = await _bangumiService.updateBackgroundImageUrl(
        anime.id,
        value.isEmpty ? null : value,
        fallbackAnime: anime,
      );
      if (!mounted) return;
      setState(() {
        _detailedAnime = _mergePlaybackDetail(updated);
      });
      await _resolveImmersiveBackdrop();
      if (!mounted) return;
      _showBlurSnackBar(
        context,
        value.isEmpty ? '已恢复使用海报背景' : '背景图已保存',
      );
    } catch (e) {
      if (mounted) {
        _showBlurSnackBar(context, '保存背景图失败: $e');
      }
    }
  }

  void _handleImmersiveMoreAction(
    _ImmersiveMoreAction action,
    BangumiAnime anime,
  ) {
    switch (action) {
      case _ImmersiveMoreAction.changeBackdrop:
        _changeImmersiveBackdrop(anime);
      case _ImmersiveMoreAction.searchTags:
        _openTagSearch();
      case _ImmersiveMoreAction.reverseEpisodes:
        setState(() => _isEpisodeListReversed = !_isEpisodeListReversed);
      case _ImmersiveMoreAction.clearHistory:
        _showEpisodeListCleanupDialog(anime);
    }
  }

  Widget _buildImmersiveActions(BangumiAnime anime) {
    final episodes = anime.episodeList ?? const <EpisodeData>[];
    final resolved = episodes.isEmpty
        ? null
        : _resolveImmersivePrimary(episodes);
    final moreItems = [
      DropdownMenuItemData<_ImmersiveMoreAction>(
        title: '修改背景图',
        value: _ImmersiveMoreAction.changeBackdrop,
      ),
      if (anime.tags?.isNotEmpty == true)
        DropdownMenuItemData<_ImmersiveMoreAction>(
          title: '浏览标签',
          value: _ImmersiveMoreAction.searchTags,
        ),
      DropdownMenuItemData<_ImmersiveMoreAction>(
        title: _isEpisodeListReversed ? '剧集正序' : '剧集倒序',
        value: _ImmersiveMoreAction.reverseEpisodes,
      ),
      DropdownMenuItemData<_ImmersiveMoreAction>(
        title: '清理本地记录',
        value: _ImmersiveMoreAction.clearHistory,
      ),
    ];
    return Wrap(
      spacing: 10,
      runSpacing: 10,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        AdaptiveMediaDetailActionButton(
          icon: Ionicons.play,
          label: resolved?.label ?? '开始观看',
          detail: resolved?.detail,
          emphasis: MediaDetailActionEmphasis.primary,
          onPressed: () => _playImmersivePrimary(anime),
        ),
        AdaptiveMediaDetailActionGroup(
          nativeActions: [
            AppleNativeMediaAction(
              label: _isFavorited ? '取消收藏' : '收藏',
              symbol: _isFavorited ? 'heart.fill' : 'heart',
              onPressed:
                  DandanplayService.isLoggedIn &&
                      anime.id > 0 &&
                      !_isTogglingFavorite
                  ? _toggleFavorite
                  : null,
            ),
            AppleNativeMediaAction(
              label: '评论',
              symbol: 'bubble.left.and.bubble.right',
              selected: _isImmersiveCommentsOpen,
              onPressed: _openImmersiveComments,
            ),
            AppleNativeMediaAction(
              label: '编辑 Bangumi 评分',
              symbol: 'square.and.pencil',
              onPressed: BangumiApiService.isLoggedIn
                  ? _showRatingDialog
                  : null,
            ),
            AppleNativeMediaAction(
              label: '更多',
              symbol: 'ellipsis',
              items: [
                for (final item in moreItems)
                  {'label': item.title, 'enabled': item.enabled},
              ],
              onSelected: (index) =>
                  _handleImmersiveMoreAction(moreItems[index].value, anime),
            ),
          ],
          children: [
            Tooltip(
              message: _isFavorited ? '取消收藏' : '收藏',
              child: AdaptiveMediaDetailActionButton(
                icon: _isFavorited ? Ionicons.heart : Ionicons.heart_outline,
                label: _isFavorited ? '取消收藏' : '收藏',
                iconOnly: true,
                grouped: true,
                onPressed:
                    DandanplayService.isLoggedIn &&
                        anime.id > 0 &&
                        !_isTogglingFavorite
                    ? _toggleFavorite
                    : null,
              ),
            ),
            Tooltip(
              message: '评论',
              child: AdaptiveMediaDetailActionButton(
                icon: Ionicons.chatbubbles_outline,
                label: '评论',
                iconOnly: true,
                grouped: true,
                onPressed: _openImmersiveComments,
              ),
            ),
            Tooltip(
              message: '编辑 Bangumi 评分',
              child: AdaptiveMediaDetailActionButton(
                icon: Ionicons.create_outline,
                label: '编辑 Bangumi 评分',
                iconOnly: true,
                grouped: true,
                onPressed: BangumiApiService.isLoggedIn
                    ? _showRatingDialog
                    : null,
              ),
            ),
            BlurDropdown<_ImmersiveMoreAction>(
              dropdownKey: _immersiveMoreDropdownKey,
              onItemSelected: (action) =>
                  _handleImmersiveMoreAction(action, anime),
              // 纯动作菜单，没有“当前选中项”，不预先高亮第一行。
              highlightInitialItem: false,
              items: moreItems,
              controlBuilder: (context, selectedLabel) => IgnorePointer(
                child: AdaptiveMediaDetailActionButton(
                  icon: Ionicons.ellipsis_horizontal,
                  label: '更多',
                  iconOnly: true,
                  grouped: true,
                  onPressed: () {},
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildImmersiveEpisodeRail(BangumiAnime anime) {
    final episodes = anime.episodeList ?? const <EpisodeData>[];
    final displayed =
        _isEpisodeListReversed ? episodes.reversed.toList() : episodes;
    if (displayed.isEmpty) {
      return Center(
        child: Text(
          '暂无剧集',
          style: TextStyle(color: Colors.white.withValues(alpha: 0.56)),
        ),
      );
    }
    final targetEpisode = _resolveImmersivePrimary(episodes).episode;
    return ImmersiveEpisodeRail(
      key: ValueKey('immersive-episode-rail-${anime.id}'),
      episodeCount: displayed.length,
      targetEpisodeIndex: displayed.indexWhere(
        (episode) => episode.id == targetEpisode.id,
      ),
      onSelectEpisodes: () => _showImmersiveEpisodeSelector(anime),
      itemBuilder: (context, index) {
        final episode = displayed[index];
        final originalIndex = episodes.indexOf(episode);
        return FutureBuilder<WatchHistoryItem?>(
          future: _historyForEpisode(anime, episode),
          builder: (context, snapshot) {
            final history = snapshot.data;
            final sourceProgress = _sourceProgressForEpisode(episode) ?? 0;
            final progress = history == null
                ? sourceProgress
                : history.watchProgress > sourceProgress
                    ? history.watchProgress
                    : sourceProgress;
            final duration =
                _hasReliableLocalDuration(history) ? history!.duration : 0;
            final availabilityResolved =
                _sourcePlayableAvailableForEpisode(episode) ||
                    snapshot.connectionState == ConnectionState.done;
            final episodeTitle = episode.title.trim();
            // dandanplay 的 episodeTitle 自带“第N话”前缀（如“第1话 翻转孤独”），
            // 有前缀时直接单行显示，避免与“第 N 话”重复。
            final hasEpisodePrefix =
                RegExp(r'^第\s*\d+\s*[话集]').hasMatch(episodeTitle);
            return ImmersiveEpisodeCard(
              episodeLabel: hasEpisodePrefix || episodeTitle.isEmpty
                  ? (episodeTitle.isEmpty
                      ? '第 ${originalIndex + 1} 话'
                      : episodeTitle)
                  : '第 ${originalIndex + 1} 话',
              title:
                  hasEpisodePrefix || episodeTitle.isEmpty ? '' : episodeTitle,
              thumbnailPath: history?.thumbnailPath,
              fallbackThumbnailUrl: _immersiveEpisodeStills[episode.id],
              progress: progress,
              // duration 单位为毫秒，格式化前换算为秒。
              durationLabel:
                  duration > 0 ? _formatPlaybackTime(duration ~/ 1000) : null,
              isCurrent: _lastWatchedEpisode?.episodeId == episode.id,
              isCompleted: progress >= _kFinishedWatchThreshold ||
                  _dandanplayWatchStatus[episode.id] == true,
              isUnavailable:
                  availabilityResolved && !_episodeHasPlayableResource(episode),
              onTap: snapshot.connectionState == ConnectionState.waiting &&
                      !_sourcePlayableAvailableForEpisode(episode)
                  ? null
                  : () => _playEpisodeFromSourceOrHistory(
                        anime: anime,
                        episode: episode,
                        historyItem: history,
                        historyState: snapshot.connectionState,
                        sourcePlayableAvailable:
                            _sourcePlayableAvailableForEpisode(episode),
                        sourcePlayable: _sourcePlayableForEpisode(episode),
                      ),
            );
          },
        );
      },
    );
  }

  /// 构建沉浸式页面大标题下的副标题：日文名 / 英文名或罗马音名称。
  ///
  /// dandanplay 的 titles[].language 是中文描述（如“官方标题，日语”“主标题”），
  /// 部分数据源为语言代码（ja/en/zh），两种都兼容。
  String _buildImmersiveSubtitle(BangumiAnime anime) {
    final entries = anime.titles ?? const <Map<String, String>>[];
    bool isJapanese(String lang) =>
        (lang.contains('ja') || lang.contains('日语')) && !lang.contains('罗马字');
    bool isChinese(String lang) =>
        lang.contains('zh') || lang.contains('cn') || lang.contains('中文');
    bool isEnglish(String lang) => lang.contains('en') || lang.contains('英语');

    String primary = '';
    for (final entry in entries) {
      final title = (entry['title'] ?? '').trim();
      if (title.isEmpty) continue;
      if (isJapanese((entry['language'] ?? '').toLowerCase())) {
        primary = title;
        break;
      }
    }
    if (primary.isEmpty) {
      // 回退：第一个非中文条目（排除“主标题”自身），最后回退 anime.name。
      for (final entry in entries) {
        final title = (entry['title'] ?? '').trim();
        if (title.isEmpty) continue;
        final lang = (entry['language'] ?? '').toLowerCase();
        if (isChinese(lang) || lang.contains('主标题')) continue;
        primary = title;
        break;
      }
    }
    if (primary.isEmpty) primary = anime.name.trim();
    if (primary.isEmpty) return '';

    String? latin;
    for (final entry in entries) {
      final title = (entry['title'] ?? '').trim();
      if (title.isEmpty || title == primary) continue;
      final lang = (entry['language'] ?? '').toLowerCase();
      if (isEnglish(lang)) {
        latin = title;
        break;
      }
      if (lang.contains('罗马字') && _isMostlyLatinText(title)) {
        latin ??= title;
      }
    }
    if (latin == null) {
      for (final entry in entries) {
        final title = (entry['title'] ?? '').trim();
        if (title.isEmpty || title == primary) continue;
        final lang = (entry['language'] ?? '').toLowerCase();
        if (isChinese(lang) || lang.contains('主标题')) continue;
        if (_isMostlyLatinText(title)) {
          latin ??= title;
        }
      }
    }
    if (latin == null || latin.isEmpty) return primary;
    return '$primary / $latin';
  }

  bool _isMostlyLatinText(String text) {
    if (text.isEmpty) return false;
    var latinCount = 0;
    for (final rune in text.runes) {
      final ch = String.fromCharCode(rune);
      if (RegExp(r'[A-Za-zÀ-ÿ]').hasMatch(ch)) latinCount++;
    }
    return latinCount / text.runes.length >= 0.6;
  }

  Widget _buildImmersiveContent() {
    if (_isLoading) {
      if (widget.posterHeroTag != null && _sharedSummary != null) {
        final summary = _sharedSummary!;
        return Stack(fit: StackFit.expand, children: [
          ImmersiveAnimeDetailScaffold(
            title: summary.nameCn?.isNotEmpty == true
                ? summary.nameCn!
                : summary.name,
            posterUrl: widget.posterImageUrl ?? summary.imageUrl,
            posterHeroTag: widget.posterHeroTag,
            onBack: _dismissDetailIfNeeded,
            actions: const SizedBox(height: 44),
            episodeRail: const SizedBox.shrink(),
          ),
          const Center(child: CircularProgressIndicator()),
        ]);
      }
      return const ColoredBox(
        color: Color(0xFF080B12),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    final anime = _detailedAnime;
    if (_error != null || anime == null) {
      return ColoredBox(
        color: const Color(0xFF080B12),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                '加载详情失败',
                style: TextStyle(color: Colors.white, fontSize: 18),
              ),
              const SizedBox(height: 8),
              Text(
                _error ?? '未知错误',
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white60),
              ),
              const SizedBox(height: 18),
              AdaptiveMediaDetailActionButton(
                icon: Ionicons.refresh,
                label: '重试',
                onPressed: _fetchAnimeDetails,
              ),
            ],
          ),
        ),
      );
    }

    final playbackDetail = _playbackDetailContext;
    final usesPlaybackHeader =
        playbackDetail != null && !playbackDetail.usesLocalLibraryDetail;
    final displayTitle = usesPlaybackHeader
        ? playbackDetail.displayTitle
        : (_sharedSummary?.nameCn?.isNotEmpty == true)
            ? _sharedSummary!.nameCn!
            : anime.nameCn;
    final displaySubtitle = _buildImmersiveSubtitle(anime);
    final summary = _immersiveSummary(anime);

    if (anime.id > 0 && _lastWatchedEpisode == null && !_isLoadingLastWatched) {
      _loadLastWatchedEpisode(anime.id);
    }

    return ImmersiveAnimeDetailScaffold(
      title: displayTitle.isNotEmpty ? displayTitle : anime.name,
      subtitle: displaySubtitle,
      backdropUrl: _immersiveBackdropUrl,
      logoUrl: _immersiveLogoUrl,
      posterUrl: widget.posterImageUrl ?? _getPosterUrl(),
      posterHeroTag: widget.posterHeroTag,
      fallbackBackdropUrls: _immersiveBackdropFallbacks,
      metadata: _immersiveMetadata(anime),
      rating: _immersiveBangumiRating(anime),
      description: summary.isEmpty ? null : summary,
      descriptionExpanded: _isImmersiveDescriptionExpanded,
      // 显隐交给 Scaffold 内部按实测溢出情况决定，不再按字符数猜测。
      onToggleDescription: () => setState(() {
        _isImmersiveDescriptionExpanded = !_isImmersiveDescriptionExpanded;
      }),
      actions: _buildImmersiveActions(anime),
      episodeRail: _buildImmersiveEpisodeRail(anime),
      onBack: _dismissDetailIfNeeded,
      commentsPanel:
          _hasOpenedCommentsTab ? _buildImmersiveCommentsPanel(anime) : null,
      commentsOpen: _isImmersiveCommentsOpen,
      onCloseComments: () => setState(() => _isImmersiveCommentsOpen = false),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_usesImmersiveLayout) {
      return CallbackShortcuts(
        bindings: <ShortcutActivator, VoidCallback>{
          const SingleActivator(LogicalKeyboardKey.escape):
              _handleImmersiveEscape,
        },
        child: Focus(
          autofocus: true,
          child: AnnotatedRegion<SystemUiOverlayStyle>(
            value: const SystemUiOverlayStyle(
              statusBarColor: Colors.transparent,
              statusBarIconBrightness: Brightness.light,
              statusBarBrightness: Brightness.dark,
            ),
            child: Theme(
              // 全新构造的局部主题必须经过 AppTheme.applyHansLocale：
              // 按钮/菜单内部的 Material 会用该主题的 bodyMedium/
              // labelLarge 替换式注入 DefaultTextStyle，绕过 Scaffold 根部
              // 的 zh-Hans locale，导致 CJK 字形退回日文变体。
              data: AppTheme.applyHansLocale(
                ThemeData.dark(useMaterial3: false).copyWith(
                  colorScheme: ThemeData.dark(useMaterial3: false)
                      .colorScheme
                      .copyWith(primary: AppAccentColors.current),
                ),
              ),
              child: Material(
                color: const Color(0xFF080B12),
                child: _buildImmersiveContent(),
              ),
            ),
          ),
        ),
      );
    }

    if (_isLargeScreenModeActive) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (!_largeScreenDetailsFocusNode.hasFocus) {
          _largeScreenDetailsFocusNode.requestFocus();
        }
      });
    }

    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color secondaryTextColor = isDark ? Colors.white70 : Colors.black54;
    final Widget? topRightAction =
        DandanplayService.isLoggedIn && (_detailedAnime?.id ?? 0) > 0
            ? _WindowFavoriteButton(
                isFavorited: _isFavorited,
                isToggling: _isTogglingFavorite,
                onTap: _toggleFavorite,
                secondaryTextColor: secondaryTextColor,
                isLargeScreenMode: _isLargeScreenModeActive,
              )
            : null;
    final Widget? inlineHeaderAction =
        widget.renderInWindowScaffold ? null : topRightAction;

    final content = Focus(
      focusNode: _largeScreenDetailsFocusNode,
      canRequestFocus: _isLargeScreenModeActive,
      child: _buildContent(inlineHeaderAction: inlineHeaderAction),
    );

    if (!widget.renderInWindowScaffold) {
      return content;
    }

    return NipaplayWindowScaffold(
      backgroundImageUrl: _getPosterUrl(),
      blurBackground: true, // Bangumi通常返回的是竖向封面，开启模糊以提升质感
      onClose: _dismissDetailIfNeeded,
      topRightAction: topRightAction,
      child: content,
    );
  }

  // 桌面/平板使用左右分屏展示
  Widget _buildDesktopTabletLayout(BangumiAnime anime) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color textColor = isDark ? Colors.white : Colors.black87;

    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 0, 8, 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: RepaintBoundary(child: _buildSummaryView(anime)),
          ),
          Container(
            width: 1,
            margin: const EdgeInsets.symmetric(vertical: 12),
            color: textColor.withOpacity(0.12),
          ),
          Expanded(
            child: RepaintBoundary(child: _buildEpisodesListView(anime)),
          ),
        ],
      ),
    );
  }

  // 打开标签搜索页面
  void _openTagSearch() {
    // 获取当前番剧的标签列表
    final currentTags = _detailedAnime?.tags ?? [];

    TagSearchModal.show(
      context,
      preselectedTags: currentTags,
      onBeforeOpenAnimeDetail: () {
        // 关闭当前的番剧详情页面
        _dismissDetailIfNeeded();
      },
    );
  }

  // 通过单个标签搜索
  void _searchByTag(String tag) {
    TagSearchModal.show(
      context,
      prefilledTag: tag,
      onBeforeOpenAnimeDetail: () {
        // 关闭当前的番剧详情页面
        _dismissDetailIfNeeded();
      },
    );
  }

  // 切换收藏状态
  Future<void> _toggleFavorite() async {
    if (!DandanplayService.isLoggedIn) {
      _showBlurSnackBar(context, '请先登录弹弹play账号');
      return;
    }

    if (_detailedAnime == null || _isTogglingFavorite) {
      return;
    }

    setState(() {
      _isTogglingFavorite = true;
    });

    try {
      if (_isFavorited) {
        // 取消收藏
        await DandanplayService.removeFavorite(_detailedAnime!.id);
        _showBlurSnackBar(context, '已取消收藏');
      } else {
        // 添加收藏
        await DandanplayService.addFavorite(
          animeId: _detailedAnime!.id,
          favoriteStatus: 'favorited',
        );
        _showBlurSnackBar(context, '已添加到收藏');
      }

      // 更新本地状态
      setState(() {
        _isFavorited = !_isFavorited;
      });
    } catch (e) {
      debugPrint('[番剧详情] 切换收藏状态失败: $e');
      _showBlurSnackBar(context, '操作失败: ${e.toString()}');
    } finally {
      setState(() {
        _isTogglingFavorite = false;
      });
    }
  }

  // 显示模糊Snackbar
  void _showBlurSnackBar(BuildContext context, String message) {
    BlurSnackBar.show(context, message);
  }

  Future<void> _showEpisodeListCleanupDialog(BangumiAnime anime) async {
    if (_isCleaningEpisodeHistory) return;

    final displayName = anime.nameCn.isNotEmpty ? anime.nameCn : anime.name;
    final action = await BlurDialog.show<_EpisodeCleanupAction>(
      context: context,
      title: '清理本地记录',
      content:
          '将对《$displayName》的本地记录进行批量处理：\n\n• 清除所有匹配信息：移除匹配显示信息（含扫描与手动匹配），保留观看进度。重新匹配同一番剧时可自动迁移进度。\n• 批量删除观看记录：移除该番剧的所有观看记录（不可恢复）。',
      actionsBuilder: (dialogContext) => [
        HoverScaleTextButton(
          child: const Text('清除所有匹配信息', locale: Locale('zh-Hans', 'zh')),
          onPressed: () {
            Navigator.of(dialogContext)
                .pop(_EpisodeCleanupAction.clearMatchInfo);
          },
        ),
        HoverScaleTextButton(
          child: const Text(
            '批量删除观看记录',
            locale: Locale('zh-Hans', 'zh'),
            style: TextStyle(color: Colors.redAccent),
          ),
          onPressed: () {
            Navigator.of(dialogContext)
                .pop(_EpisodeCleanupAction.deleteWatchHistory);
          },
        ),
        HoverScaleTextButton(
          child: const Text(
            '取消',
            locale: Locale('zh-Hans', 'zh'),
            style: TextStyle(color: Colors.white70),
          ),
          onPressed: () {
            Navigator.of(dialogContext).pop();
          },
        ),
      ],
    );

    if (!mounted || action == null) return;

    setState(() {
      _isCleaningEpisodeHistory = true;
    });

    int affectedCount = 0;
    try {
      if (action == _EpisodeCleanupAction.clearMatchInfo) {
        affectedCount =
            await WatchHistoryManager.clearMatchInfoByAnimeId(anime.id);
        if (mounted) {
          _showBlurSnackBar(
            context,
            affectedCount > 0 ? '已清除 $affectedCount 条匹配信息' : '没有可清除的匹配信息',
          );
        }
      } else {
        affectedCount =
            await WatchHistoryManager.removeHistoryByAnimeId(anime.id);
        if (mounted) {
          _showBlurSnackBar(
            context,
            affectedCount > 0 ? '已删除 $affectedCount 条观看记录' : '没有可删除的观看记录',
          );
        }
      }

      _episodeHistoryFutures.clear();
      await _refreshWatchHistoryProvider();
    } catch (e) {
      if (mounted) {
        _showBlurSnackBar(context, '操作失败: ${e.toString()}');
      }
    } finally {
      if (mounted) {
        setState(() {
          _isCleaningEpisodeHistory = false;
        });
      }
    }
  }

  Future<void> _refreshWatchHistoryProvider() async {
    try {
      final provider =
          Provider.of<WatchHistoryProvider>(context, listen: false);
      await provider.refresh();
    } catch (_) {}
  }

  // 加载上次观看的剧集
  Future<void> _loadLastWatchedEpisode(int animeId) async {
    if (_isLoadingLastWatched) return;

    setState(() {
      _isLoadingLastWatched = true;
    });

    try {
      final historyItems =
          await WatchHistoryManager.getHistoryItemsByAnimeId(animeId);
      // 过滤掉仅由媒体库扫描/文件匹配生成、没有任何实际播放痕迹的记录，
      // 避免未看过的番剧把“上次观看”错标为某个文件（如最后一话）。
      final watchedItems = historyItems
          .where((item) =>
              (_mediaLibraryScope?.contains(item) ?? true) &&
              (item.lastPosition > 0 || item.watchProgress > 0))
          .toList();
      if (watchedItems.isNotEmpty) {
        // 按最后观看时间排序，取最近的一个
        watchedItems.sort((a, b) => b.lastWatchTime.compareTo(a.lastWatchTime));
        setState(() {
          _lastWatchedEpisode = watchedItems.first;
        });
      }
    } catch (e) {
      debugPrint('[番剧详情] 获取上次观看记录失败: $e');
    } finally {
      setState(() {
        _isLoadingLastWatched = false;
      });
    }
  }

  // 显示评分对话框
  void _showRatingDialog() {
    if (_detailedAnime == null) return;

    if (BangumiApiService.isLoggedIn) {
      final initialRating =
          _bangumiUserRating > 0 ? _bangumiUserRating : _userRating;
      final initialType =
          _bangumiCollectionType != 0 ? _bangumiCollectionType : 3;
      final int totalEpisodes =
          _detailedAnime != null ? _getTotalEpisodeCount(_detailedAnime!) : 0;

      BangumiCollectionDialog.show(
        context: context,
        animeTitle: _detailedAnime!.nameCn,
        initialRating: initialRating,
        initialCollectionType: initialType,
        initialComment: _bangumiComment,
        initialEpisodeStatus: _bangumiEpisodeStatus,
        totalEpisodes: totalEpisodes,
        onSubmit: _handleBangumiCollectionSubmitted,
      );
    } else {
      RatingDialog.show(
        context: context,
        animeTitle: _detailedAnime!.nameCn,
        initialRating: _userRating,
        onRatingSubmitted: _handleRatingSubmitted,
      );
    }
  }

  // 显示轻量版短评对话框
  void _showCommentDialog() {
    if (_detailedAnime == null || !BangumiApiService.isLoggedIn) return;

    final int effectiveCollectionType =
        _bangumiCollectionType != 0 ? _bangumiCollectionType : 3;

    BangumiCommentDialog.show(
      context: context,
      animeTitle: _detailedAnime!.nameCn,
      initialRating: _bangumiUserRating > 0 ? _bangumiUserRating : _userRating,
      initialComment: _bangumiComment,
      collectionType: effectiveCollectionType,
      onSubmit: _handleBangumiCollectionSubmitted,
    );
  }

  Future<void> _handleBangumiCollectionSubmitted(
    BangumiCollectionSubmitResult result,
  ) async {
    if (_detailedAnime == null) return;

    setState(() {
      _isSavingBangumiCollection = true;
    });

    final int rating = result.rating;
    final int collectionType = result.collectionType;
    final String comment = result.comment.trim();
    final int episodeStatus = result.episodeStatus;

    bool bangumiSuccess = false;
    Object? bangumiError;

    final bool shouldSyncDandan = DandanplayService.isLoggedIn && rating >= 1;
    bool dandanSuccess = !shouldSyncDandan;
    Object? dandanError;

    try {
      bangumiSuccess = await _syncBangumiCollection(
        rating: rating,
        collectionType: collectionType,
        comment: comment,
        episodeStatus: episodeStatus,
      );
      if (!bangumiSuccess) {
        bangumiError = '未知错误';
      }
    } catch (e) {
      bangumiSuccess = false;
      bangumiError = e;
    }

    if (shouldSyncDandan) {
      try {
        await DandanplayService.submitUserRating(
          animeId: _detailedAnime!.id,
          rating: rating,
        );
        dandanSuccess = true;
        if (mounted) {
          setState(() {
            _userRating = rating;
          });
        }
      } catch (e) {
        dandanError = e;
      }
    } else if (mounted) {
      setState(() {
        _userRating = rating;
      });
    }

    if (mounted) {
      setState(() {
        _isSavingBangumiCollection = false;
        if (bangumiSuccess) {
          _commentsVersion++;
        }
      });

      if (bangumiSuccess && dandanSuccess) {
        final String message =
            shouldSyncDandan ? 'Bangumi收藏、评分与进度已同步' : 'Bangumi收藏已更新';
        _showBlurSnackBar(context, message);
      } else {
        final List<String> parts = [];
        if (!bangumiSuccess) {
          parts.add('Bangumi: ${bangumiError ?? '更新失败'}');
        }
        if (!dandanSuccess) {
          parts.add('弹弹play: ${dandanError ?? '评分同步失败'}');
        }
        _showBlurSnackBar(context, parts.join('；'));
      }
    }
  }

  // 处理评分提交
  Future<void> _handleRatingSubmitted(int rating) async {
    if (_detailedAnime == null) return;

    setState(() {
      _isSubmittingRating = true;
    });

    try {
      await DandanplayService.submitUserRating(
        animeId: _detailedAnime!.id,
        rating: rating,
      );

      final bool bangumiSynced = await _syncBangumiCollection(rating: rating);

      if (mounted) {
        setState(() {
          _userRating = rating;
          _isSubmittingRating = false;
        });
        if (bangumiSynced) {
          _showBlurSnackBar(context, '评分提交成功，已同步Bangumi');
        } else {
          _showBlurSnackBar(context, '评分提交成功');
        }
      }
    } catch (e) {
      debugPrint('[番剧详情] 提交评分失败: $e');
      if (mounted) {
        setState(() {
          _isSubmittingRating = false;
        });
        _showBlurSnackBar(context, '评分提交失败: ${e.toString()}');
      }
    }
  }
}

// 可悬浮的标签widget
class _HoverableTag extends StatefulWidget {
  final String tag;
  final VoidCallback onTap;
  final bool isLargeScreenMode;

  const _HoverableTag({
    required this.tag,
    required this.onTap,
    required this.isLargeScreenMode,
  });

  @override
  State<_HoverableTag> createState() => _HoverableTagState();
}

class _HoverableTagState extends State<_HoverableTag> {
  bool _isHovered = false;

  @override
  Widget build(BuildContext context) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color textColor = isDark ? Colors.white : Colors.black87;

    final bool enableHover = !globals.isTouch;
    final bool isHovered = enableHover && _isHovered;
    final Color borderColor =
        isHovered ? textColor.withOpacity(0.6) : textColor.withOpacity(0.25);
    final List<Color> backgroundColors = isHovered
        ? [
            textColor.withOpacity(0.22),
            textColor.withOpacity(0.12),
          ]
        : [
            textColor.withOpacity(0.12),
            textColor.withOpacity(0.06),
          ];

    Widget chip = AnimatedContainer(
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeInOut,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(20),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: backgroundColors,
        ),
        border: Border.all(color: borderColor, width: 0.8),
      ),
      child: Text(
        widget.tag,
        locale: const Locale("zh-Hans", "zh"),
        style: TextStyle(
          fontSize: 12,
          color: isHovered ? textColor : textColor.withOpacity(0.9),
          fontWeight: isHovered ? FontWeight.w600 : FontWeight.w500,
        ),
      ),
    );

    if (enableHover) {
      chip = MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _isHovered = true),
        onExit: (_) => setState(() => _isHovered = false),
        child: chip,
      );
    }

    final tappable = GestureDetector(
      onTap: widget.isLargeScreenMode ? null : widget.onTap,
      child: chip,
    );
    if (!widget.isLargeScreenMode) {
      return tappable;
    }
    return NipaplayLargeScreenFocusableAction(
      onActivate: widget.onTap,
      borderRadius: BorderRadius.circular(20),
      child: tappable,
    );
  }
}

class _EpisodeWatchToggleButton extends StatelessWidget {
  final bool isEnabled;
  final bool isHovered;
  final IconData icon;
  final Color idleColor;
  final VoidCallback? onTap;
  final ValueChanged<bool>? onHoverChanged;
  final bool isLargeScreenMode;

  const _EpisodeWatchToggleButton({
    required this.isEnabled,
    required this.isHovered,
    required this.icon,
    required this.idleColor,
    required this.onTap,
    required this.onHoverChanged,
    required this.isLargeScreenMode,
  });

  @override
  Widget build(BuildContext context) {
    final Color displayColor = isHovered ? AppAccentColors.current : idleColor;

    final button = MouseRegion(
      cursor: isEnabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: isEnabled ? (_) => onHoverChanged?.call(true) : null,
      onExit: isEnabled ? (_) => onHoverChanged?.call(false) : null,
      child: GestureDetector(
        onTap: isLargeScreenMode ? null : onTap,
        behavior: HitTestBehavior.opaque,
        child: AnimatedScale(
          scale: isHovered ? 1.1 : 1.0,
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOutCubic,
          child: SizedBox(
            width: 32,
            height: 32,
            child: Center(
              child: Icon(
                icon,
                color: displayColor,
                size: 20,
              ),
            ),
          ),
        ),
      ),
    );
    if (!isLargeScreenMode) {
      return button;
    }
    return NipaplayLargeScreenFocusableAction(
      onActivate: onTap,
      borderRadius: BorderRadius.circular(8),
      child: button,
    );
  }
}

class _WindowFavoriteButton extends StatefulWidget {
  final bool isFavorited;
  final bool isToggling;
  final VoidCallback onTap;
  final Color secondaryTextColor;
  final bool isLargeScreenMode;

  const _WindowFavoriteButton({
    required this.isFavorited,
    required this.isToggling,
    required this.onTap,
    required this.secondaryTextColor,
    required this.isLargeScreenMode,
  });

  @override
  State<_WindowFavoriteButton> createState() => _WindowFavoriteButtonState();
}

class _WindowFavoriteButtonState extends State<_WindowFavoriteButton>
    with SingleTickerProviderStateMixin {
  late AnimationController _controller;
  late Animation<double> _scaleAnimation;
  bool _isHovered = false;
  bool _isPressed = false;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      duration: const Duration(milliseconds: 200),
      vsync: this,
    );
    _scaleAnimation = TweenSequence<double>([
      TweenSequenceItem(tween: Tween(begin: 1.0, end: 1.2), weight: 50),
      TweenSequenceItem(tween: Tween(begin: 1.2, end: 1.0), weight: 50),
    ]).animate(CurvedAnimation(parent: _controller, curve: Curves.easeInOut));
  }

  @override
  void didUpdateWidget(_WindowFavoriteButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isFavorited != oldWidget.isFavorited && widget.isFavorited) {
      _controller.forward(from: 0.0);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final Color baseColor =
        widget.isFavorited ? Colors.red : widget.secondaryTextColor;
    final Color iconColor = _isHovered ? baseColor : baseColor;
    final double scale = _isPressed ? 0.92 : (_isHovered ? 1.1 : 1.0);

    final button = ScaleTransition(
      scale: _scaleAnimation,
      child: MouseRegion(
        cursor: widget.isToggling
            ? SystemMouseCursors.basic
            : SystemMouseCursors.click,
        onEnter: (_) => setState(() => _isHovered = true),
        onExit: (_) => setState(() => _isHovered = false),
        child: GestureDetector(
          onTap: (widget.isToggling || widget.isLargeScreenMode)
              ? null
              : widget.onTap,
          onTapDown: widget.isToggling
              ? null
              : (_) => setState(() => _isPressed = true),
          onTapUp: widget.isToggling
              ? null
              : (_) => setState(() => _isPressed = false),
          onTapCancel: () => setState(() => _isPressed = false),
          behavior: HitTestBehavior.opaque,
          child: AnimatedScale(
            scale: scale,
            duration: const Duration(milliseconds: 120),
            child: Tooltip(
              message: widget.isFavorited ? '已收藏' : '收藏',
              child: SizedBox(
                width: 28,
                height: 28,
                child: Center(
                  child: widget.isToggling
                      ? SizedBox(
                          width: 14,
                          height: 14,
                          child: AdaptiveMediaActivityIndicator(
                            color: baseColor,
                            size: 14,
                          ),
                        )
                      : Icon(
                          widget.isFavorited
                              ? Ionicons.heart
                              : Ionicons.heart_outline,
                          size: 16,
                          color: iconColor,
                        ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    if (!widget.isLargeScreenMode) {
      return button;
    }
    return NipaplayLargeScreenFocusableAction(
      onActivate: widget.isToggling ? null : widget.onTap,
      borderRadius: BorderRadius.circular(6),
      child: button,
    );
  }
}
