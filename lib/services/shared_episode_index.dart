import 'package:nipaplay/models/bangumi_model.dart';
import 'package:nipaplay/models/shared_remote_library.dart';
import 'package:nipaplay/models/watch_history_model.dart';
import 'package:nipaplay/models/media_library_scope.dart';
import 'package:nipaplay/services/intro_skip/episode_number_extractor.dart';
import 'package:nipaplay/utils/local_media_file.dart';

typedef _Number = ({int? season, int episode});

final _explicitEpisode =
    RegExp(r'(?:s\d{1,2}e|\bep?)\d{1,3}\b|第\d{1,3}[话集]', caseSensitive: false);
final _checksum = RegExp(r'\b[a-fA-F0-9]{8,}\b');

final _specialType =
    RegExp(r'^(?:OVA|OAD|ONA|SP|特别篇|特別篇|剧场版|劇場版)$', caseSensitive: false);
final _specialMarker = RegExp(
    r'(?:^|[^a-z])(?:ova|oad|ona|sp|specials?|pv|ncop|nced|op|ed|trailer|extra)(?![a-z])|番外|特别篇|特別篇|剧场版|劇場版|预告|予告|特典|総集編|总集篇',
    caseSensitive: false);
final _seasonZero = RegExp(r's0+e\d|\d+\.\d+话', caseSensitive: false);

_Number? _parseNumber(String title, String file, BangumiAnime? anime) {
  String clean(String text) {
    text = text.replaceAll(_checksum, '');
    for (final name in [anime?.name, anime?.nameCn]) {
      if (name != null &&
          name.trim().isNotEmpty &&
          _specialMarker.hasMatch(name)) {
        text = text.replaceFirst(
            RegExp(RegExp.escape(name), caseSensitive: false), '');
      }
    }
    return text;
  }

  final mediaType = [anime?.dandanplayType, anime?.typeDescription]
      .whereType<String>()
      .map((type) => type.trim().toLowerCase())
      .toSet();
  bool extra(String text) {
    if (_seasonZero.hasMatch(text)) return true;
    final marker = _explicitEpisode.firstMatch(text);
    final label = marker == null ? text : text.substring(0, marker.start);
    for (final match in _specialMarker.allMatches(label)) {
      final token = match
          .group(0)!
          .replaceFirst(RegExp(r'^[^a-zA-Z\u4e00-\u9fff]'), '')
          .toLowerCase();
      if (!_specialType.hasMatch(token) || !mediaType.contains(token)) {
        return true;
      }
    }
    return false;
  }

  title = clean(title);
  file = clean(file);
  if (extra(title) || extra(file)) return null;
  // A numeric series name is weaker evidence than an explicit episode.
  final explicit = [title, file].where(_explicitEpisode.hasMatch).toList();
  final numbers = (explicit.isEmpty ? [title, file] : explicit)
      .map(EpisodeNumberExtractor.extract)
      .whereType<int>()
      .toSet();
  final seasons = [title, file]
      .map(EpisodeNumberExtractor.extractSeason)
      .whereType<int>()
      .toSet();
  if (numbers.length != 1 || seasons.length > 1) return null;
  return (season: seasons.firstOrNull, episode: numbers.single);
}

/// Reserve exact IDs first. A fallback requires a unique file and a unique
/// row in both directions. The server's display order never breaks a tie.
class SharedEpisodeIndex {
  SharedEpisodeIndex(
    this.rows,
    List<SharedRemoteEpisode> files, {
    BangumiAnime? anime,
    this.playbackPath,
    this.loadByPath = WatchHistoryManager.getHistoryItem,
    this.loadMatches = WatchHistoryManager.getMatchedItemsForEpisode,
    this.isFileMissing = isLocalMediaFileMissing,
  }) {
    _ids.addAll(rows.map((row) => row.id));
    final unique = <(String, int?, String), SharedRemoteEpisode>{};
    for (final file in files) {
      final key = (file.shareId, file.episodeId, file.streamPath);
      if (unique[key]?.fileExists != true) unique[key] = file;
    }
    files = unique.values.toList(growable: false);
    final reserved = <int>{};
    final shares = <String, int>{};
    final remoteIds = <int, _Number?>{};
    final offered = <int>{};
    for (final file in files) {
      final id = file.episodeId;
      if (id != null && _ids.contains(id)) reserved.add(id);
      shares.update(file.shareId, (count) => count + 1, ifAbsent: () => 1);
      if (file.fileExists && id != null && id > 0) {
        // Multiple encodes may share an ID. Group them only when every
        // live file describes the same regular episode and season.
        final number = _parseNumber(file.title, file.fileName, anime);
        final previous = remoteIds[id];
        if (!remoteIds.containsKey(id)) {
          remoteIds[id] = number;
        } else if (number == null ||
            previous == null ||
            previous.episode != number.episode ||
            (previous.season != null &&
                number.season != null &&
                number.season != previous.season)) {
          // Keep a conflict sticky even if another version agrees later.
          remoteIds[id] = null;
        } else if (previous.season == null) {
          remoteIds[id] = number;
        }
      }
    }
    final candidates = <int, List<({int? season, SharedRemoteEpisode file})>>{};
    for (final file in files) {
      final id = file.episodeId;
      if (file.shareId.trim().isEmpty || shares[file.shareId] != 1) continue;
      if (id != null && reserved.contains(id)) {
        final current = _resolved[id];
        if (current == null || (!current.fileExists && file.fileExists)) {
          _resolved[id] = file;
        }
        continue;
      }
      if (!file.fileExists) continue;
      final numbered = id != null && id > 0;
      if (numbered && !offered.add(id)) continue;
      final key = numbered
          ? remoteIds[id]
          : _parseNumber(file.title, file.fileName, anime);
      if (key != null) {
        (candidates[key.episode] ??= []).add((season: key.season, file: file));
      }
    }

    final owners = <String, int>{};
    final pending = <int, SharedRemoteEpisode>{};
    for (final row in rows) {
      if (reserved.contains(row.id)) continue;
      final key = _parseNumber(row.title, '', anime);
      if (key == null) continue;
      final options = candidates[key.episode];
      if (options == null) continue;
      final matching = options
          .where((option) =>
              key.season == null ||
              option.season == null ||
              key.season == option.season)
          .toList();
      for (final match in matching) {
        owners.update(match.file.shareId, (count) => count + 1,
            ifAbsent: () => 1);
      }
      if (matching.length == 1) pending[row.id] = matching.single.file;
    }
    for (final entry in pending.entries) {
      if (owners[entry.value.shareId] == 1) _resolved[entry.key] = entry.value;
    }
    final used = _resolved.values.toSet();
    unassigned = [
      for (final file in files)
        if (file.fileExists &&
            file.streamPath.trim().isNotEmpty &&
            !used.contains(file))
          file,
    ];
  }

  final _ids = <int>{};
  late final List<SharedRemoteEpisode> unassigned;
  final List<EpisodeData> rows;
  final String? Function(SharedRemoteEpisode)? playbackPath;
  final Future<WatchHistoryItem?> Function(String) loadByPath;
  final Future<List<WatchHistoryItem>> Function(int, int) loadMatches;
  final Future<bool> Function(String) isFileMissing;

  String _path(SharedRemoteEpisode file) =>
      playbackPath == null ? file.streamPath : playbackPath!(file) ?? '';
  final _resolved = <int, SharedRemoteEpisode>{};
  SharedRemoteEpisode? operator [](int detailId) => _resolved[detailId];
  int historyId(int detailId) => _resolved[detailId]?.episodeId ?? detailId;

  bool matchesHistory(int detailId, WatchHistoryItem item) {
    final remote = _resolved[detailId];
    if (remote != null && remote.episodeId != detailId) {
      final path = _path(remote);
      if (path.isNotEmpty &&
          item.filePath == path &&
          (item.episodeId == detailId ||
              item.episodeId == remote.episodeId ||
              ((remote.episodeId ?? 0) <= 0 &&
                  !_ids.contains(item.episodeId)))) {
        return true;
      }
      if ((remote.episodeId ?? 0) <= 0) return false;
    }
    return historyId(detailId) == item.episodeId;
  }

  /// Series queries omit rows with NULL episode_id. Include path matches
  /// for those files without changing SQL used by other screens.
  Future<WatchHistoryItem?> latestWatched(int animeId,
      Iterable<WatchHistoryItem> numbered, MediaLibraryScope? scope,
      {Future<WatchHistoryItem?> Function(EpisodeData)? lookup}) async {
    WatchHistoryItem? latest;
    void consider(WatchHistoryItem? item) {
      if (item == null ||
          item.animeId != animeId ||
          !(scope?.contains(item) ?? true) ||
          (item.lastPosition <= 0 && item.watchProgress <= 0)) {
        return;
      }
      if (latest == null || item.lastWatchTime.isAfter(latest!.lastWatchTime)) {
        latest = item;
      }
    }

    for (final item in numbered) {
      consider(item);
    }
    final missing = rows.where((row) {
      final file = _resolved[row.id];
      return file != null && (file.episodeId ?? 0) <= 0;
    }).iterator;
    Future<void> read() async {
      while (missing.moveNext()) {
        final row = missing.current;
        consider(
            await (lookup?.call(row) ?? historyFor(animeId, row.id, scope)));
      }
    }

    if (_resolved.isNotEmpty) {
      await Future.wait([for (var i = 0; i < 4; i++) read()]);
    }
    return latest;
  }

  /// Whether [history], or another version of the same episode, still has a
  /// file to play. Records outlive their files on purpose, so progress survives
  /// an unplugged drive; a record alone does not make an episode playable.
  Future<bool> hasPlayableFile(int animeId, int detailId,
      WatchHistoryItem? history, MediaLibraryScope? scope) async {
    if (history == null || history.filePath.isEmpty) return false;
    if (!await isFileMissing(history.filePath)) return true;
    final List<WatchHistoryItem> matches;
    try {
      matches = await loadMatches(animeId, historyId(detailId));
    } catch (_) {
      return false;
    }
    for (final match in matches) {
      if (match.filePath != history.filePath &&
          (scope?.contains(match) ?? true) &&
          !await isFileMissing(match.filePath)) {
        return true;
      }
    }
    return false;
  }

  Future<WatchHistoryItem?> historyFor(
      int animeId, int detailId, MediaLibraryScope? scope) async {
    final remote = _resolved[detailId];
    if (remote != null && remote.episodeId != detailId) {
      final path = _path(remote);
      if (path.isNotEmpty) {
        final item = await loadByPath(path);
        if (item != null &&
            item.animeId == animeId &&
            (scope?.contains(item) ?? true) &&
            matchesHistory(detailId, item)) {
          return item;
        }
      }
      if ((remote.episodeId ?? 0) <= 0) return null;
    }
    final id = historyId(detailId);
    if (scope == null) {
      return WatchHistoryManager.getHistoryItemByEpisode(animeId, id);
    }
    final matches =
        await WatchHistoryManager.getMatchedItemsForEpisode(animeId, id);
    return matches.where(scope.contains).firstOrNull;
  }
}
