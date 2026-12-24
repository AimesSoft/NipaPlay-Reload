import 'package:flutter/material.dart';
import 'package:nipaplay/models/watch_history_model.dart';
import 'package:nipaplay/providers/settings_provider.dart';
import 'package:nipaplay/services/danmaku_matching_service.dart';
import 'package:nipaplay/services/intro_skip/episode_number_extractor.dart';
import 'package:nipaplay/services/media_server_service_base.dart';
import 'package:nipaplay/services/media_server_video_probe.dart';
import 'package:nipaplay/utils/media_filename_parser.dart';
import 'package:nipaplay/widgets/in_view_dialog.dart';
import 'package:provider/provider.dart';

typedef MediaServerMatchEntry = Map<String, dynamic>;

/// 仅把服务返回的有效 ID 写入历史和映射表。
typedef MediaServerEpisodeMatch = ({
  int animeId,
  String animeTitle,
  int episodeId,
  String episodeTitle,
});

abstract final class MediaServerDanmakuMatch {
  static final _api = DanmakuMatchingService.instance;

  static int? _positiveInt(Object? raw) {
    if (raw is num && raw.isFinite && raw > 0 && raw == raw.toInt()) {
      return raw.toInt();
    }
    final value = int.tryParse(raw?.toString().trim() ?? '');
    return value != null && value > 0 ? value : null;
  }

  static Future<List<MediaServerMatchEntry>> searchAnime(String query) async {
    if (query.trim().isEmpty) return const [];
    try {
      final results = await _api.searchAnime(query.trim());
      return [
        for (final anime in results)
          if (_positiveInt(anime['animeId']) case final int id)
            if (anime['animeTitle']?.toString().trim().isNotEmpty == true)
              {
                ...anime,
                'animeId': id,
                'animeTitle': anime['animeTitle'].toString().trim(),
              }
      ];
    } catch (error) {
      debugPrint('搜索动画失败 (${error.runtimeType})');
      return const [];
    }
  }

  static List<MediaServerMatchEntry> normalizeEpisodes(List<dynamic> entries) {
    final results = <MediaServerMatchEntry>[];
    final seen = <int>{};
    for (final raw in entries.whereType<Map>()) {
      final id = _positiveInt(raw['episodeId']);
      if (id == null || !seen.add(id)) continue;
      final title = raw['episodeTitle']?.toString().trim() ?? '';
      final number = raw['episodeNumber'] ?? raw['episodeIndex'];
      // Explicit special numbers (S1, 0, 12.5) must not become main episodes
      // merely because the title or the position in the list contains digits.
      final index = number == null || number.toString().trim().isEmpty
          ? EpisodeNumberExtractor.extract(title)
          : _positiveInt(number);
      results.add({
        'episodeId': id,
        'episodeTitle': title,
        'episodeNumber': number,
        'episodeIndex': index,
      });
    }
    return results;
  }

  static Future<List<MediaServerMatchEntry>> getEpisodes(
    int animeId,
    String title, {
    bool Function()? isCancelled,
  }) async {
    try {
      final episodes = normalizeEpisodes(await _api.getAnimeEpisodes(animeId));
      if (episodes.isNotEmpty) return episodes;
    } catch (error) {
      debugPrint('读取动画详情失败 (${error.runtimeType})');
    }
    if (title.trim().isEmpty || (isCancelled?.call() ?? false)) return const [];
    try {
      final results = await _api.searchEpisodes(title);
      for (final anime in results) {
        if (_positiveInt(anime['animeId']) != animeId) continue;
        final episodes = anime['episodes'];
        if (episodes is List) return normalizeEpisodes(episodes);
      }
    } catch (error) {
      debugPrint('按标题读取剧集失败 (${error.runtimeType})');
    }
    return const [];
  }

  /// An incomplete or reordered list cannot be indexed by episode number.
  /// Multiple matches require an explicit user choice.
  static MediaServerMatchEntry? episodeForNumber(
      List<MediaServerMatchEntry> episodes, int? number) {
    if (number == null || number <= 0) return null;
    MediaServerMatchEntry? found;
    for (final episode in episodes) {
      if (episode['episodeIndex'] != number) continue;
      if (found != null) return null;
      found = episode;
    }
    return found;
  }

  static MediaServerEpisodeMatch? _readMatch(
    MediaServerMatchEntry raw, {
    String? animeTitle,
    String? episodeTitle,
  }) {
    final animeId = _positiveInt(raw['animeId']);
    final episodeId = _positiveInt(raw['episodeId']);
    if (animeId == null || episodeId == null) return null;
    return (
      animeId: animeId,
      episodeId: episodeId,
      animeTitle: (raw['animeTitle'] ?? animeTitle ?? '').toString().trim(),
      episodeTitle:
          (raw['episodeTitle'] ?? episodeTitle ?? '').toString().trim(),
    );
  }

  static MediaServerEpisodeMatch? exactMatch(MediaServerMatchEntry result) {
    if (result['isMatched'] != true) return null;
    final candidates = result['matches'];
    if (candidates is List) {
      for (final raw in candidates.whereType<MediaServerMatchEntry>()) {
        final match = _readMatch(
          raw,
          animeTitle: result['animeTitle']?.toString(),
          episodeTitle: result['episodeTitle']?.toString(),
        );
        if (match != null) return match;
      }
    }
    return _readMatch(result);
  }

  /// A null result means cancellation. No match, unavailable service and an
  /// explicit skip still allow playback of the original item.
  static Future<WatchHistoryItem?> createItem({
    required BuildContext context,
    required MediaServerServiceBase service,
    required WatchHistoryItem item,
    required String? seriesName,
    required String episodeName,
    required int? indexNumber,
    required bool showMatchDialog,
    required bool Function()? isCancelled,
    required Future<MediaServerMatchEntry> Function() probe,
    required Widget Function(List<MediaServerMatchEntry>) dialogBuilder,
    required Future<void> Function(MediaServerEpisodeMatch) saveMapping,
  }) async {
    final scope = mediaServerProbeScope(service);
    bool cancelled() =>
        !context.mounted ||
        (isCancelled?.call() ?? false) ||
        mediaServerProbeScope(service) != scope;
    if (cancelled()) return null;
    final settings = context.read<SettingsProvider>();
    if (settings.skipDanmakuMatching) return item;

    try {
      // Check access before asking the media server for up to 16 MiB.
      await _api.ensureAccess();
      if (cancelled()) return null;
      final info = await probe();
      if (cancelled()) return null;
      final hash = info['hash']?.toString().trim() ?? '';
      final fileName = info['fileName']?.toString() ?? '';
      final size = _positiveInt(info['fileSize']);
      final canMatchFile = hash.isNotEmpty && size != null;
      MediaServerEpisodeMatch? match;
      if (canMatchFile) {
        try {
          match = exactMatch(await _api.matchVideo(
            fileName: fileName,
            fileHash: hash,
            fileSize: size,
          ));
        } catch (error) {
          debugPrint('按文件匹配失败，改用标题 (${error.runtimeType})');
        }
      }

      if (match == null) {
        if (cancelled()) return null;
        final keywords = {
          if (canMatchFile && fileName.isNotEmpty)
            MediaFilenameParser.extractAnimeSearchKeyword(
              fileName,
              episodeNumber: indexNumber,
            ),
          '${seriesName ?? ''} $episodeName'.trim(),
          seriesName?.trim() ?? '',
        }..remove('');
        List<MediaServerMatchEntry> candidates = const [];
        for (final keyword in keywords) {
          candidates = await searchAnime(keyword);
          if (cancelled()) return null;
          if (candidates.isNotEmpty) break;
        }
        final autoPick = !showMatchDialog ||
            (canMatchFile &&
                settings.autoMatchDanmakuFirstSearchResultOnHashFail);
        if (autoPick && candidates.isNotEmpty) {
          final anime = candidates.first;
          final episodes = await getEpisodes(
            anime['animeId'],
            anime['animeTitle'],
            isCancelled: cancelled,
          );
          if (cancelled()) return null;
          final episode = episodeForNumber(episodes, indexNumber);
          if (episode != null) match = _readMatch({...anime, ...episode});
        }

        if (match == null && showMatchDialog) {
          if (cancelled() || !context.mounted) return null;
          final selection = await showInViewDialog<MediaServerMatchEntry>(
            context: context,
            barrierDismissible: false,
            builder: (_) => dialogBuilder(candidates),
          );
          if (cancelled() ||
              selection == null ||
              selection['__cancel__'] == true) {
            return null;
          }
          if (selection['__skip__'] == true) return item;
          match = _readMatch(selection);
        }
      }

      if (cancelled()) return null;
      if (match == null) return item;
      final updated = item.copyWith(
        animeId: match.animeId,
        episodeId: match.episodeId,
        animeName: match.animeTitle.isEmpty ? item.animeName : match.animeTitle,
        episodeTitle:
            match.episodeTitle.isEmpty ? item.episodeTitle : match.episodeTitle,
        videoHash: hash.isEmpty ? null : hash,
        isFromScan: false,
      );
      try {
        await saveMapping(match);
      } catch (error) {
        debugPrint('保存媒体库弹幕映射失败 (${error.runtimeType})');
      }
      return cancelled() ? null : updated;
    } catch (error) {
      debugPrint('弹幕匹配不可用 (${error.runtimeType})');
      return cancelled() ? null : item;
    }
  }
}
