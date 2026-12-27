import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;

/// An interactive lookup sees changes to the folder immediately.
Future<List<String>> localDanmakuCandidates(String videoPath) =>
    Isolate.run(() async {
      final base = p.basenameWithoutExtension(videoPath).toLowerCase();
      final folder =
          await _DanmakuFolder.read(File(videoPath).parent, target: base);
      return folder.matches(base);
    }, debugName: 'local-danmaku-candidates');

/// Keep one directory listing per folder during a catalogue pass only.
final class LocalDanmakuIndex {
  LocalDanmakuIndex({this.background = false});

  final bool background;
  final _directories = <String, Future<_DanmakuFolder>>{};

  Future<List<String>> forVideo(String path) async {
    final dir = p.dirname(path);
    final folder = await _directories.putIfAbsent(
        dir,
        () => background
            ? _listInWorker(dir)
            : _DanmakuFolder.read(Directory(dir)));
    return folder.matches(p.basenameWithoutExtension(path).toLowerCase());
  }
}

Future<_DanmakuFolder> _listInWorker(String dir) =>
    Isolate.run(() => _DanmakuFolder.read(Directory(dir)),
        debugName: 'danmaku-folder');

const _videoExtensions = {
  '.mp4',
  '.mkv',
  '.avi',
  '.mov',
  '.webm',
  '.wmv',
  '.m4v',
  '.3gp',
  '.flv',
  '.ts',
  '.m2ts',
  '.mpg',
  '.mpeg',
  '.m2v',
  '.vob',
  '.rmvb',
};
const _keywords = {
  'danmaku',
  'danmu',
  'barrage',
  'comments',
  'comment',
  '弹幕',
  '彈幕'
};
final _delimiter = RegExp(r'[\s._+\-()\[\]{}（）【】「」]');
final _episodeSuffix = RegExp(
    r'^[\s._+\-()\[\]{}（）【】「」]*(?:s\d+e|ep?|第)?\d+(?:$|[\s._\-话話集)\]】])');

// Only accept download decorations on a stem that already names an episode.
// In particular, "Show (1)" must not attach to "Show".
final _numberedTitle =
    RegExp(r'(?:^|[ ._\-]|s\d+e|ep?|第)\d{1,3}(?:话|話|集)?$|[\[【]\d{1,3}[\]】]$');
final _resolution = RegExp(r'(?:[ ._-]*\[?\d{3,4}p\]?)$');
final _downloadSuffix = RegExp(r'^(?: \(\d{1,3}\)|_\d{8,})$');

typedef _Candidate = ({String path, String name, int score});

int _matchScore(String stem, String base) {
  if (stem == base) return 100;
  if (base.isEmpty) return 0;
  var at = stem.indexOf(base);
  while (at >= 0) {
    final end = at + base.length;
    final prefix = stem.substring(0, at);
    final suffix = stem.substring(end);
    // '1' must not match '10', '11' or the season in 'S01E12'.
    if ((at == 0 ||
            _delimiter.hasMatch(stem[at - 1]) ||
            _keywords.any(prefix.endsWith)) &&
        (suffix.isEmpty ||
            _delimiter.hasMatch(suffix[0]) ||
            _keywords.any(suffix.startsWith)) &&
        (!_episodeSuffix.hasMatch(suffix) ||
            (at == 0 &&
                _numberedTitle.hasMatch(base.replaceFirst(_resolution, '')) &&
                _downloadSuffix.hasMatch(suffix)))) {
      return at == 0 ? 80 : 60;
    }
    at = stem.indexOf(base, at + 1);
  }
  return 0;
}

final class _DanmakuFolder {
  final _videos = <String>{};
  final _matches = <String, List<_Candidate>>{};
  final _unassigned = <({String path, String stem})>[];
  int _videoCount = 0;

  static Future<_DanmakuFolder> read(Directory dir, {String? target}) async {
    final result = _DanmakuFolder();
    if (!await dir.exists()) return result;
    final files = <({String path, String stem})>[];
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! File) continue;
      final name = p.basename(entity.path).toLowerCase();
      final ext = p.extension(name);
      if (ext == '.xml' || ext == '.json') {
        final stem = name.substring(0, name.length - ext.length);
        if (target == null ||
            stem.contains(target) ||
            _keywords.contains(stem)) {
          files.add((path: entity.path, stem: stem));
        }
      } else if (_videoExtensions.contains(ext)) {
        result._videos.add(name.substring(0, name.length - ext.length));
        result._videoCount++;
      }
    }
    final lengths = result._videos.map((name) => name.length).toSet();
    for (final file in files) {
      result._assign(file, lengths);
    }
    return result;
  }

  void _assign(({String path, String stem}) file, Set<int> lengths) {
    final stem = file.stem;
    String? owner;
    var score = 0;
    if (_videos.contains(stem)) {
      owner = stem;
      score = 100;
    } else if (_videoCount == 1 && _keywords.contains(stem)) {
      owner = _videos.single;
    } else {
      // Probe only substrings that could be a video name. A season often
      // has thousands of titles but only one or two distinct title lengths.
      var longest = 0;
      for (final length in lengths) {
        if (length < longest || length == 0) continue;
        for (var start = 0; start + length <= stem.length; start++) {
          final base = stem.substring(start, start + length);
          if (base == owner || !_videos.contains(base)) continue;
          final match = _matchScore(stem, base);
          if (match == 0) continue;
          // Equally specific titles are ambiguous. Prefer a longer one.
          owner = length == longest ? null : base;
          longest = length;
          score = match;
        }
      }
    }
    if (owner != null) {
      (_matches[owner] ??= []).add(_candidate(file, score));
    } else {
      _unassigned.add(file);
    }
  }

  _Candidate _candidate(({String path, String stem}) file, int score) {
    if (_keywords.any(file.stem.contains)) score += 20;
    if (file.path.toLowerCase().endsWith('.xml')) score += 3;
    return (path: file.path, name: p.basename(file.path), score: score);
  }

  List<String> matches(String base) {
    final candidates = <_Candidate>[...?_matches[base]];
    // The catalogue can register a locator before its video is visible.
    if (!_videos.contains(base)) {
      for (final file in _unassigned) {
        final score = _matchScore(file.stem, base);
        if (score > 0) candidates.add(_candidate(file, score));
      }
    }
    candidates.sort((a, b) => a.score != b.score
        ? b.score.compareTo(a.score)
        : a.name.compareTo(b.name));
    return candidates.take(8).map((c) => c.path).toList();
  }
}
