import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:nipaplay/models/media_library_scope.dart';
import 'package:nipaplay/models/watch_history_model.dart';
import 'package:nipaplay/services/file_picker_service.dart';
import 'package:nipaplay/services/shared_episode_index.dart';
import 'package:nipaplay/utils/platform_identity.dart' as platform;

typedef EpisodeFileCheck = Future<bool> Function(String path);

/// Only the local filesystem can be checked here. A remote URL, Android SAF
/// document or Web object URL is opened by its own playback backend.
Future<bool> isEpisodeFileAvailable(String path) async {
  if (path.trim().isEmpty) return false;
  if (kIsWeb) return true;
  try {
    final uri = Uri.tryParse(path);
    if (uri != null && uri.hasScheme && uri.scheme.length > 1) {
      if (uri.scheme != 'file') return true;
      path = uri.toFilePath();
    }
    if (Platform.isIOS || platform.isHarmonyOS) {
      return await FilePickerService().getValidFilePath(path) != null;
    }
    return await File(path).exists();
  } on FileSystemException {
    return false;
  } on PlatformException {
    return false;
  } on FormatException {
    return false;
  } on ArgumentError {
    return false;
  } on UnsupportedError {
    return false;
  }
}

/// Check only matched files, with bounded disk I/O even for long series.
/// Keep the original preference order regardless of completion order.
Future<List<WatchHistoryItem>> availableEpisodeFiles(
  List<WatchHistoryItem> matches, {
  EpisodeFileCheck isAvailable = isEpisodeFileAvailable,
}) async {
  final available = List<bool>.filled(matches.length, false);
  var next = 0;
  Future<void> checkFiles() async {
    while (next < matches.length) {
      final index = next++;
      available[index] = await isAvailable(matches[index].filePath);
    }
  }

  await Future.wait([
    for (var i = 0; i < matches.length && i < 8; i++) checkFiles(),
  ]);
  return [
    for (var i = 0; i < matches.length; i++)
      if (available[i]) matches[i],
  ];
}

/// A single read per detail page. Offline files and cleared matches keep
/// their stored progress, but cannot supply a playback target.
class EpisodeHistory {
  const EpisodeHistory._(this.byEpisode, this.lastWatched);
  static const empty = EpisodeHistory._({}, null);

  final Map<int, WatchHistoryItem> byEpisode;
  final WatchHistoryItem? lastWatched;

  static Future<EpisodeHistory> load(
    int animeId, {
    MediaLibraryScope? scope,
    SharedEpisodeIndex? index,
    Future<List<WatchHistoryItem>> Function(int) loadItems =
        WatchHistoryManager.getHistoryItemsByAnimeId,
    EpisodeFileCheck isAvailable = isEpisodeFileAvailable,
  }) async {
    final items = await loadItems(animeId);
    final matches = items.where((item) =>
        item.animeId == animeId &&
        item.episodeId != null &&
        item.animeName.trim().isNotEmpty &&
        item.filePath.trim().isNotEmpty &&
        (scope?.contains(item) ?? true));
    final rows = matches.toList(growable: false);
    final available = await availableEpisodeFiles(
      rows,
      isAvailable: isAvailable,
    );
    final byEpisode = <int, WatchHistoryItem>{};
    WatchHistoryItem? lastWatched;
    bool played(WatchHistoryItem item) =>
        item.lastPosition > 0 || item.watchProgress > 0;
    for (final item in available) {
      final id = item.episodeId!;
      final previous = byEpisode[id];
      // A fresh scan of an alternate encode must not displace a resumable
      // copy. Within each group, prefer the most recent record.
      if (previous == null ||
          (played(item) && !played(previous)) ||
          (played(item) == played(previous) &&
              item.lastWatchTime.isAfter(previous.lastWatchTime))) {
        byEpisode[id] = item;
      }
    }
    // Progress survives deletion. Never use this cursor as a playback path.
    void consider(WatchHistoryItem item) {
      if (played(item) &&
          (lastWatched == null ||
              item.lastWatchTime.isAfter(lastWatched!.lastWatchTime))) {
        lastWatched = item;
      }
    }

    rows.forEach(consider);
    if (index != null) {
      await Future.wait(index.renumbered.map((id) async {
        final item = await index.historyFor(animeId, id, scope);
        if (item == null) {
          byEpisode.remove(id);
        } else {
          byEpisode[id] = item;
          consider(item);
        }
      }));
    }
    return EpisodeHistory._(byEpisode, lastWatched);
  }
}
