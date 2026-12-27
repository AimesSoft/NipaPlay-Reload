import 'package:flutter/material.dart';
import 'package:nipaplay/models/emby_model.dart';
import 'package:nipaplay/models/watch_history_model.dart';
import 'package:nipaplay/services/emby_episode_mapping_service.dart';
import 'package:nipaplay/services/emby_service.dart';
import 'package:nipaplay/services/media_server_danmaku_match.dart';
import 'package:nipaplay/services/media_server_video_probe.dart';
import 'package:nipaplay/widgets/media_server_match_dialog.dart';

/// 负责将Emby媒体与DandanPlay的内容匹配，以获取弹幕和元数据
class EmbyDandanplayMatcher {
  static final EmbyDandanplayMatcher instance =
      EmbyDandanplayMatcher._internal();

  EmbyDandanplayMatcher._internal();

  final _videoProbe = MediaServerVideoProbe();

  Future<WatchHistoryItem?> createPlayableHistoryItem(
    BuildContext context,
    EmbyEpisodeInfo episode, {
    bool showMatchDialog = true,
    bool Function()? isCancelled,
  }) {
    return MediaServerDanmakuMatch.createItem(
      context: context,
      service: EmbyService.instance,
      item: episode.toWatchHistoryItem(),
      seriesName: episode.seriesName,
      episodeName: episode.name,
      indexNumber: episode.indexNumber,
      showMatchDialog: showMatchDialog,
      isCancelled: isCancelled,
      probe: () => calculateVideoHash(episode),
      dialogBuilder: (matches) => AnimeMatchDialog(
        matches: matches,
        episodeInfo: episode,
      ),
      saveMapping: (match) => _saveMappingToDatabase(episode, match),
    );
  }

  /// 创建一个可播放的历史记录条目（电影版本）
  ///
  /// 将Emby电影信息转换为可播放的WatchHistoryItem，同时尝试匹配DandanPlay元数据
  /// 复用现有的剧集匹配逻辑，内部进行兼容性转换
  ///
  /// [context] 用于显示匹配对话框
  /// [movie] Emby电影信息
  /// [showMatchDialog] 是否显示匹配对话框（默认true）
  Future<WatchHistoryItem?> createPlayableHistoryItemFromMovie(
    BuildContext context,
    EmbyMovieInfo movie, {
    bool showMatchDialog = true,
    bool Function()? isCancelled,
  }) async {
    // 创建虚拟的EmbyEpisodeInfo来复用现有匹配逻辑
    final episodeInfo = _createVirtualEpisodeFromMovie(movie);
    // 直接调用现有的剧集匹配方法
    final result = await createPlayableHistoryItem(
      context,
      episodeInfo,
      showMatchDialog: showMatchDialog,
      isCancelled: isCancelled,
    );
    if (result == null) return null;
    return result;
  }

  /// 创建虚拟的剧集信息从电影，用于复用现有匹配逻辑
  EmbyEpisodeInfo _createVirtualEpisodeFromMovie(EmbyMovieInfo movie) {
    return EmbyEpisodeInfo(
      id: movie.id,
      name: '电影', // 电影设置为通用标题，这样搜索时会是"电影名 电影"
      overview: movie.overview,
      seriesId: movie.id,
      seriesName: movie.name, // 电影名作为系列名，这是主要的搜索关键词
      seasonId: null,
      seasonName: null,
      indexNumber: 1, // 电影默认为第1集
      parentIndexNumber: null,
      imagePrimaryTag: movie.imagePrimaryTag,
      dateAdded: movie.dateAdded,
      premiereDate: movie.premiereDate,
      runTimeTicks: movie.runTimeTicks,
    );
  }

  /// 获取播放URL
  ///
  /// 根据Emby剧集信息获取媒体流URL
  Future<String> getPlayUrl(EmbyEpisodeInfo episode) async {
    final url = EmbyService.instance.getStreamUrlWithOptions(
      episode.id,
      forceDirectPlay: true,
    );
    return url;
  }

  /// 从Emby流媒体URL中提取元数据
  ///
  /// [streamUrl]是Emby流媒体URL
  ///
  /// 返回包含视频元数据的Map
  Future<Map<String, dynamic>> extractMetadataFromStreamUrl(
    String streamUrl,
  ) async {
    try {
      // 尝试从URL中提取itemId
      final RegExp regExp = RegExp(r'/Videos/([^/]+)/stream');
      final match = regExp.firstMatch(streamUrl);

      if (match != null && match.groupCount >= 1) {
        final String itemId = match.group(1)!;
        debugPrint('从流媒体URL中提取的itemId: $itemId');

        // 从EmbyService获取更多详细信息
        try {
          // 尝试从服务获取剧集详情
          final episodeDetails = await EmbyService.instance.getEpisodeDetails(
            itemId,
          );

          if (episodeDetails != null) {
            debugPrint(
              '成功获取剧集详情: ${episodeDetails.seriesName} - ${episodeDetails.name}',
            );

            return {
              'seriesName': episodeDetails.seriesName,
              'episodeTitle': episodeDetails.name,
              'episodeId': itemId,
              'emby': true,
              'success': true,
            };
          }
        } catch (detailsError) {
          debugPrint('获取剧集详情时出错: $detailsError');
        }
      }
    } catch (e) {
      debugPrint('从流媒体URL中提取元数据时出错: $e');
    }

    return {'success': false};
  }

  /// 计算Emby流媒体视频的哈希值（使用前16MB数据）
  /// 获取原始文件名和文件大小信息
  ///
  /// [episode] Emby剧集信息
  ///
  /// 返回包含哈希值、原始文件名和文件大小的Map
  ///
  /// 优先通过直连流+WebDAV首段策略自动计算哈希，失败时回退到手动匹配
  Future<Map<String, dynamic>> calculateVideoHash(EmbyEpisodeInfo episode) {
    return _videoProbe.probe(
      service: EmbyService.instance,
      itemId: episode.id,
      runTimeTicks: episode.runTimeTicks,
      seriesName: episode.seriesName,
      episodeName: episode.name,
      getPlayUrl: () => getPlayUrl(episode),
    );
  }

  Future<void> _saveMappingToDatabase(
    EmbyEpisodeInfo episode,
    MediaServerEpisodeMatch match,
  ) async {
    final seriesId = episode.seriesId;
    if (seriesId == null || seriesId.isEmpty) return;

    final mappings = EmbyEpisodeMappingService.instance;
    final mappingId = await mappings.createOrUpdateAnimeMapping(
      embySeriesId: seriesId,
      embySeriesName: episode.seriesName ?? '',
      embySeasonId: episode.seasonId,
      dandanplayAnimeId: match.animeId,
      dandanplayAnimeTitle: match.animeTitle,
    );
    final index = episode.indexNumber;
    if (mappingId <= 0 || index == null) return;
    await mappings.recordEpisodeMapping(
      embyEpisodeId: episode.id,
      embyIndexNumber: index,
      dandanplayEpisodeId: match.episodeId,
      mappingId: mappingId,
      confirmed: true,
    );
  }
}

/// 动画匹配对话框
///
/// 显示候选的动画匹配列表，让用户选择正确的匹配项，并提供手动搜索功能
class AnimeMatchDialog extends StatelessWidget {
  final List<Map<String, dynamic>> matches;
  final EmbyEpisodeInfo episodeInfo;

  const AnimeMatchDialog({
    super.key,
    required this.matches,
    required this.episodeInfo,
  });

  @override
  Widget build(BuildContext context) => MediaServerMatchDialog(
        matches: matches,
        seriesName: episodeInfo.seriesName,
        episodeName: episodeInfo.name,
        indexNumber: episodeInfo.indexNumber,
      );
}
