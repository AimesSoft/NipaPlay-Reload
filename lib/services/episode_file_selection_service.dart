import 'package:nipaplay/models/media_library_scope.dart';
import 'package:flutter/widgets.dart';
import 'package:nipaplay/models/episode_file_candidate.dart';
import 'package:nipaplay/models/playable_item.dart';
import 'package:nipaplay/models/watch_history_model.dart';
import 'package:nipaplay/providers/watch_history_provider.dart';
import 'package:nipaplay/services/episode_history.dart';
import 'package:nipaplay/themes/nipaplay/widgets/episode_file_selection_dialog.dart';
import 'package:nipaplay/themes/nipaplay/widgets/blur_snackbar.dart';
import 'package:nipaplay/utils/media_identity_resolver.dart';
import 'package:provider/provider.dart';

typedef EpisodeFileChooser = Future<EpisodeFileCandidate?> Function(
  List<EpisodeFileCandidate> candidates,
  Future<bool> Function(EpisodeFileCandidate) unmatch,
);

/// Shared by card playback, external players and direct player initialization.
class EpisodeFileSelectionService {
  EpisodeFileSelectionService({
    Future<List<WatchHistoryItem>> Function(int, int)? loadMatches,
    Future<WatchHistoryItem?> Function(String)? loadHistory,
    Future<bool> Function(WatchHistoryItem)? clearMatch,
    EpisodeFileCheck isAvailable = isEpisodeFileAvailable,
  })  : _loadMatches =
            loadMatches ?? WatchHistoryManager.getMatchedItemsForEpisode,
        _loadHistory = loadHistory ?? WatchHistoryManager.getHistoryItem,
        _isAvailable = isAvailable,
        _clearMatch = clearMatch ?? WatchHistoryManager.clearMatchInfoForFile;

  final EpisodeFileCheck _isAvailable;
  final Future<List<WatchHistoryItem>> Function(int, int) _loadMatches;
  final Future<WatchHistoryItem?> Function(String) _loadHistory;
  final Future<bool> Function(WatchHistoryItem) _clearMatch;

  static Future<PlayableItem?> select(
    BuildContext context,
    PlayableItem requested, {
    bool Function()? isCancelled,
  }) async {
    try {
      return await EpisodeFileSelectionService().resolve(
        requested,
        isCancelled: () => !context.mounted || (isCancelled?.call() ?? false),
        onUnavailable: () {
          if (context.mounted) BlurSnackBar.show(context, '当前媒体库中找不到此剧集的视频文件');
        },
        choose: (candidates, unmatch) => EpisodeFileSelectionDialog.show(
          context: context,
          candidates: candidates,
          onUnmatch: (candidate) async {
            final changed = await unmatch(candidate);
            if (changed && context.mounted) {
              WatchHistoryProvider? provider;
              try {
                provider = context.read<WatchHistoryProvider>();
              } on ProviderNotFoundException {
                // The resolver also works outside the media library subtree.
              }
              try {
                await provider?.refresh();
              } catch (error) {
                // Persistence already succeeded; a refresh must not undo the UI.
                debugPrint('解除匹配后刷新媒体库失败: $error');
              }
            }
            return changed;
          },
        ),
      );
    } catch (error) {
      debugPrint('读取剧集匹配文件失败: $error');
      if (context.mounted && !(isCancelled?.call() ?? false)) {
        BlurSnackBar.show(context, '读取剧集匹配文件失败，请重试');
      }
      return null;
    }
  }

  Future<PlayableItem?> resolve(
    PlayableItem requested, {
    required EpisodeFileChooser choose,
    void Function()? onUnavailable,
    bool Function()? isCancelled,
  }) async {
    bool cancelled() => isCancelled?.call() ?? false;
    if (cancelled()) return null;
    final scope = requested.mediaLibraryScope ??
        requested.detailContext?.mediaLibraryScope;
    if (scope != null && requested.mediaLibraryScope == null) {
      requested = requested.withMediaLibraryScope(scope);
    }
    final stored = await _loadHistory(requested.videoPath);
    final history = requested.historyItem ?? stored;
    if (cancelled()) return null;
    final animeId = requested.animeId ?? history?.animeId;
    final episodeId = requested.episodeId ?? history?.episodeId;
    bool inScope(WatchHistoryItem item) => scope?.contains(item) ?? true;
    if (animeId == null || episodeId == null) {
      return (scope?.containsPath(requested.videoPath) ?? true)
          ? requested
          : null;
    }
    if (requested.animeId == null &&
        (history == null || history.animeName.trim().isEmpty)) {
      return (scope?.containsPath(requested.videoPath) ?? true)
          ? requested
          : null;
    }

    // A stale record can exist for the same stream URL while carrying a
    // different anime/episode — e.g. a TMDB-matched history row written before
    // the file was matched in 弹弹play. Such a record must not suppress the
    // authoritative remote item, or the episode reports "no file" despite a
    // valid stream URL.
    final storedIsUsable = stored != null &&
        stored.animeId == animeId &&
        stored.episodeId == episodeId &&
        stored.animeName.trim().isNotEmpty;
    // Remote hosts supply files which may never have been saved on this client.
    // Include that authoritative request alongside locally remembered versions.
    final suppliedRemote = scope != null &&
            const {
              MediaLibraryScopeKind.sharedRemote,
              MediaLibraryScopeKind.dandanplay,
              MediaLibraryScopeKind.jellyfin,
              MediaLibraryScopeKind.emby
            }.contains(scope.kind) &&
            !storedIsUsable &&
            history != null &&
            inScope(history) &&
            history.animeName.trim().isNotEmpty &&
            history.animeId == animeId &&
            history.episodeId == episodeId
        ? history
        : null;
    Future<List<WatchHistoryItem>> loadMatches() async {
      final items = await _loadMatches(animeId, episodeId);
      if (suppliedRemote == null) return items;
      final current = await _loadHistory(suppliedRemote.filePath);
      final currentIsUsable = current != null &&
          current.animeId == animeId &&
          current.episodeId == episodeId &&
          current.animeName.trim().isNotEmpty;
      return [...items, currentIsUsable ? current : suppliedRemote];
    }

    final matches = await loadMatches();
    if (cancelled()) return null;
    bool eligible(WatchHistoryItem match) =>
        match.animeId == animeId &&
        match.episodeId == episodeId &&
        match.animeName.trim().isNotEmpty &&
        match.filePath.trim().isNotEmpty &&
        inScope(match);
    final scoped = matches.where(eligible).toList(growable: false);
    final available =
        await availableEpisodeFiles(scoped, isAvailable: _isAvailable);
    if (cancelled()) return null;
    final byIdentity = <String, EpisodeFileCandidate>{};
    for (final match in available) {
      final candidate = EpisodeFileCandidate(match);
      byIdentity.putIfAbsent(candidate.identity, () => candidate);
    }
    if (byIdentity.isEmpty) {
      if (scope != null || scoped.isNotEmpty) {
        onUnavailable?.call();
        return null;
      }
      return stored != null && stored.animeName.trim().isEmpty
          ? null
          : requested;
    }
    if (byIdentity.length == 1) {
      final only = byIdentity.values.single;
      return MediaIdentityResolver.samePath(
              only.history.filePath, requested.videoPath)
          ? requested
          : only.toPlayable(requested);
    }

    final selected =
        await choose(byIdentity.values.toList(), (candidate) async {
      // A stable URI and an old proxy URL can refer to the same video file.
      final aliases = scoped.where((match) =>
          EpisodeFileCandidate(match).identity == candidate.identity);
      for (final alias in aliases) {
        // An unsaved host listing has no local record to clear. In
        // particular, never clear an unrelated TMDB row for the same URL.
        if (identical(alias, suppliedRemote)) continue;
        if (!await _clearMatch(alias)) return false;
      }
      // A remote listing stays authoritative on the next visit, but an
      // already open chooser must never play a candidate it just unlinked.
      byIdentity.remove(candidate.identity);
      return true;
    });
    if (cancelled() ||
        selected == null ||
        !inScope(selected.history) ||
        !byIdentity.containsKey(selected.identity)) {
      return null;
    }
    // Re-read after an asynchronous dialog so a stale/unlinked file cannot play.
    final remaining = await loadMatches();
    if (cancelled()) return null;
    for (final match in remaining) {
      if (eligible(match) &&
          EpisodeFileCandidate(match).identity == selected.identity) {
        final exists = await _isAvailable(match.filePath);
        if (cancelled()) return null;
        if (!exists) {
          onUnavailable?.call();
          return null;
        }
        return EpisodeFileCandidate(match).toPlayable(requested);
      }
    }
    return null;
  }
}
