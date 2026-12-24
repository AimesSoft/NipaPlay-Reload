import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;

import 'subtitle_file_utils.dart';
import 'subtitle_language_utils.dart';

typedef LocalSubtitleCandidate = ({String path, int score});

/// A playback lookup runs outside the UI isolate. A new lookup sees renames,
/// deletions and newly dropped subtitles immediately.
Future<List<LocalSubtitleCandidate>> localSubtitleCandidates(
  String video, {
  bool includeLanguageFolders = false,
}) =>
    Isolate.run(
      () => LocalSubtitleIndex(includeLanguageFolders: includeLanguageFolders)
          .forVideo(video),
      debugName: 'local-subtitles',
    );

/// One folder listing per directory for the lifetime of a library scan.
final class LocalSubtitleIndex {
  LocalSubtitleIndex({this.includeLanguageFolders = false});

  final bool includeLanguageFolders;
  final _directories = <String, Future<_DirectorySubtitles>>{};

  Future<List<LocalSubtitleCandidate>> forVideo(String path) async {
    final folder = File(path).parent;
    final index = await _directories.putIfAbsent(
      folder.path,
      () => _DirectorySubtitles.read(folder, includeLanguageFolders),
    );
    return index.matches(p.basenameWithoutExtension(path));
  }
}

typedef _Subtitle = ({String path, SubtitleMatchName name});

final class _DirectorySubtitles {
  final _all = <_Subtitle>[];
  final _byEpisode = <int?, List<_Subtitle>>{};
  final _inSubfolder = <_Subtitle>[];

  static const _videoExtensions = {
    '.mkv',
    '.mp4',
    '.avi',
    '.mov',
    '.m4v',
    '.webm',
    '.ts',
  };

  static Future<_DirectorySubtitles> read(
      Directory folder, bool includeLanguageFolders) async {
    final result = _DirectorySubtitles();
    final files = <String>[];
    final folders = <Directory>[];
    var videos = 0;
    await for (final entry in folder.list()) {
      if (entry is File) {
        final ext = p.extension(entry.path).toLowerCase();
        if (supportedSubtitleExtensions.contains(ext)) files.add(entry.path);
        if (_videoExtensions.contains(ext)) videos++;
      } else if (includeLanguageFolders &&
          entry is Directory &&
          const {'subs', 'subtitles'}
              .contains(p.basename(entry.path).toLowerCase())) {
        folders.add(entry);
      }
    }

    for (final path in _completeSubtitles(files)) {
      final name = SubtitleMatchName(p.basenameWithoutExtension(path));
      final entry = (path: path, name: name);
      result._all.add(entry);
      (result._byEpisode[name.episode] ??= []).add(entry);
    }
    if (videos == 1) {
      for (final dir in folders) {
        final children = <String>[];
        await for (final entry in dir.list()) {
          if (entry is File &&
              supportedSubtitleExtensions
                  .contains(p.extension(entry.path).toLowerCase())) {
            children.add(entry.path);
          }
        }
        for (final path in _completeSubtitles(children)) {
          result._inSubfolder.add((
            path: path,
            name: SubtitleMatchName(p.basenameWithoutExtension(path))
          ));
        }
      }
    }
    return result;
  }

  // Binary .sub data is represented by its .idx. A text .sub is standalone.
  // Use the actual filenames on disk so mixed-case pairs work on Linux too.
  static Iterable<String> _completeSubtitles(List<String> paths) sync* {
    final bitmaps = <String>{};
    final indexes = <String>[];
    for (final path in paths) {
      final ext = p.extension(path).toLowerCase();
      if (ext == '.idx') {
        indexes.add(path);
      } else if (ext == '.sub' && isVobSubBinaryFile(path)) {
        bitmaps.add(p.basenameWithoutExtension(path).toLowerCase());
      } else {
        yield path;
      }
    }
    for (final path in indexes) {
      if (bitmaps.contains(p.basenameWithoutExtension(path).toLowerCase()) &&
          isReadableVobSubIndex(path)) {
        yield path;
      }
    }
  }

  Iterable<_Subtitle> _possibleMatches(int? episode) sync* {
    if (episode == null) {
      yield* _all;
    } else {
      yield* _byEpisode[episode] ?? const [];
      yield* _byEpisode[null] ?? const [];
    }
  }

  List<LocalSubtitleCandidate> matches(String videoName) {
    if (_all.isEmpty && _inSubfolder.isEmpty) return const [];
    final video = SubtitleMatchName(videoName);
    final episode = pickLikelyEpisodeNumber(video.numbers);
    final matches = <LocalSubtitleCandidate>[];
    for (final file in _possibleMatches(video.episode)) {
      if (!video.matches(file.name)) continue;
      final score = computeLocalSubtitleMatchScore(
        videoName: videoName,
        subtitleName: file.name.value,
        extension: p.extension(file.path).toLowerCase(),
        videoNumbers: video.numbers,
        episodeNumber: episode,
      );
      matches.add((path: file.path, score: score));
    }
    for (final file in _inSubfolder) {
      if (subtitleLanguage(file.name.value) != 'und' ||
          video.matches(file.name)) {
        matches
            .add((path: file.path, score: minReliableLocalSubtitleMatchScore));
      }
    }
    matches.sort((a, b) {
      final score = b.score.compareTo(a.score);
      return score == 0 ? a.path.compareTo(b.path) : score;
    });
    return matches;
  }
}
