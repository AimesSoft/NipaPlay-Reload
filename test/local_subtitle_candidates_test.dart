import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/utils/local_subtitle_candidates.dart';
import 'package:nipaplay/utils/subtitle_file_utils.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory dir;
  File file(String name) => File(p.join(dir.path, name));

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('local-subtitles-');
  });
  tearDown(() => dir.delete(recursive: true));

  test('one shared directory index agrees with per-name matching and ranking',
      () async {
    const videos = [
      'Show.S01E01',
      'Show.S01E02',
      'Show.S02E01',
      'Other.S01E01',
      '[Group] 作品 02 [1080p]',
      'Some Film (2023)',
      'Film',
      '12',
    ];
    final names = [
      for (final video in videos) ...['$video.SC.ass', '$video.TC.srt'],
      'Show.eng.srt',
      'Show 01.en.vtt',
      'Show.S01E03.JP.ass',
      '作品 02.简中.ssa',
      '作品 03.简中.ssa',
      'random.srt',
      '12.eng.srt',
      'Some Film.en.vtt',
    ];
    for (final name in names) {
      file(name).writeAsStringSync('text');
    }
    for (final video in videos) {
      file('$video.mkv').writeAsStringSync('video');
    }
    final index = LocalSubtitleIndex();
    final results = await Future.wait([
      for (final video in videos) index.forVideo(file('$video.mkv').path),
    ]);
    for (final (i, video) in videos.indexed) {
      final numbers =
          RegExp(r'\d+').allMatches(video).map((m) => m[0]!).toList();
      final expected = <LocalSubtitleCandidate>[];
      for (final name in names) {
        final stem = p.basenameWithoutExtension(name);
        if (!subtitleMatchesVideo(video, stem)) continue;
        final score = computeLocalSubtitleMatchScore(
          videoName: video,
          subtitleName: stem,
          extension: p.extension(name),
          videoNumbers: numbers,
          episodeNumber: pickLikelyEpisodeNumber(numbers),
        );
        expected.add((path: file(name).path, score: score));
      }
      expected.sort((a, b) => a.score == b.score
          ? a.path.compareTo(b.path)
          : b.score.compareTo(a.score));
      expect(results[i], expected, reason: video);
    }
  });

  test('bitmap indexes are unique, nonempty and backed by actual data',
      () async {
    final video = file('Film.mkv')..writeAsStringSync('video');
    const bitmap = [0, 0, 1, 0xba, 1];
    final index = file('Film.chs.IDX')..writeAsStringSync('data');
    file('film.CHS.Sub').writeAsBytesSync(bitmap);
    file('Film.orphan.idx').writeAsStringSync('data');
    file('Film.only.sub').writeAsBytesSync(bitmap);
    final empty = file('Film.empty.idx')..writeAsStringSync('');
    file('Film.empty.sub').writeAsBytesSync(bitmap);
    file('Film.text.idx').writeAsStringSync('index');
    final text = file('Film.text.sub')..writeAsStringSync('{1}{30}Hello');
    final matches = await localSubtitleCandidates(video.path);
    expect(
        matches.map((s) => s.path), unorderedEquals([index.path, text.path]));
    expect(isVobSubPairComplete(index.path), isTrue);
    expect(isVobSubPairComplete(empty.path), isFalse);
  });

  test(
      'a new playback lookup sees additions, removals and changed folder ownership',
      () async {
    final video = file('Film.mkv')..writeAsStringSync('video');
    final first = file('Film.srt')..writeAsStringSync('text');
    final folder = Directory(p.join(dir.path, 'SuBtiTles'))..createSync();
    final chinese = File(p.join(folder.path, 'zh-Hans.srt'))
      ..writeAsStringSync('text');
    File(p.join(folder.path, 'unrelated.srt')).writeAsStringSync('text');
    Future<Iterable<String>> lookup({bool folders = true}) async =>
        (await localSubtitleCandidates(video.path,
                includeLanguageFolders: folders))
            .map((s) => s.path);
    expect(await lookup(folders: false), [first.path]);
    expect(await lookup(), unorderedEquals([first.path, chinese.path]));
    first.deleteSync();
    final next = file('Film.vtt')..writeAsStringSync('WEBVTT');
    file('Other.mp4').writeAsStringSync('video');
    expect(await lookup(), [next.path]);
    file('Other.mp4').deleteSync();
    expect(await lookup(), unorderedEquals([next.path, chinese.path]));
  });
}
