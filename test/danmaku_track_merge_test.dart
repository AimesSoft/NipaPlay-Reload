import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/services/dandanplay_comment_loader.dart';
import 'package:nipaplay/utils/danmaku_block_rules.dart';
import 'package:nipaplay/utils/danmaku_track_merge.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a provider track keeps all metadata after offsets, JSON and isolates',
      () async {
    final bytes = utf8.encode(jsonEncode({
      'comments': List.generate(
          1000,
          (i) => {
                'p': '${i * 0.5},5,16711680,${i + 100}',
                'm': '多语言内容 $i',
                'source': 'bilibili',
                'sourceVideoId': '321',
                'originalId': '${i + 1000}',
              }),
    }));
    final batch = await DandanplayCommentBatch.parse(bytes, cacheAnimeId: 100);
    final rows = await prepareDandanplayTrack(batch.comments);
    final track = {'danmakuList': rows, 'timeOffset': .75};
    final merged = mergeDanmakuTracks({'sub': track}, {'sub': true}, 0);
    expect(merged, hasLength(1000));
    expect(merged.first['time'], -.75);
    expect(merged.first.containsKey('t'), isFalse);
    expect(merged.first['sourceTimeMs'], 0);
    expect(rows.first['time'], 0);
    expect(merged.last['senderId'], '1099');
    expect(merged.last['source'], 'bilibili');
    final serialized = jsonDecode(await compute(jsonEncode, merged)) as List;
    expect(serialized.first, {...rows.first, 'time': -.75});
    expect(serialized.last, {...rows.last, 'time': 498.75});

    final restored = DandanplayCommentBatch.restore(jsonDecode(
      utf8.decode(batch.bytes!),
    ));
    expect(restored['comments'], rows);
    track['timeOffset'] = 0;
    expect(mergeDanmakuTracks({'sub': track}, {'sub': true}, 0), rows);
  });

  test('legacy and modern times interleave stably across enabled tracks', () {
    final rng = Random(2434);
    for (var sample = 0; sample < 30; sample++) {
      final tracks = <String, Map<String, dynamic>>{};
      final expected = <(double, int)>[];
      final enabled = <String, bool>{};
      for (var k = 0; k < 4; k++) {
        final offset = rng.nextInt(5) * .5;
        final active = rng.nextBool();
        final rows = <Map<String, dynamic>>[];
        for (var j = 0; j < 120; j++) {
          final sequence = k * 120 + j;
          final time = rng.nextInt(20).toDouble();
          rows.add({
            if (j.isEven) 'time': time else 't': time.toString(),
            'index': sequence,
          });
          if (active) expected.add((time - offset, sequence));
        }
        tracks['$k'] = {'danmakuList': rows, 'timeOffset': offset};
        enabled['$k'] = active;
      }
      expected.sort(
          (a, b) => a.$1 == b.$1 ? a.$2.compareTo(b.$2) : a.$1.compareTo(b.$1));
      final actual = mergeDanmakuTracks(tracks, enabled, 0);
      expect(
          actual
              .map((e) => (double.parse('${e['time'] ?? e['t']}'), e['index'])),
          expected);
      actual.clear();
      expect(tracks['0']!['danmakuList'], hasLength(120));
    }
  });

  test('managed track time accounts for both offsets and retains metadata', () {
    final entry = <String, dynamic>{
      'time': 1.5,
      'content': 'hello',
      'source': 'bilibili'
    };
    final managed = <String, dynamic>{
      'usesMediaTimeline': true,
      'timeOffset': 2.5,
      'danmakuList': [entry],
      'deduplicate': true,
    };
    final merged =
        mergeDanmakuTracks({'online': managed}, {'online': true}, 1.25);
    expect(merged.single['time'], .25);
    expect(merged.single['nextTrackId'], 'online');
    expect(merged.single['displayCount'], 1);
    expect(entry['time'], 1.5);
    expect(entry.containsKey('displayCount'), isFalse);
  });

  test('literal batching keeps exact matching and regex capture semantics', () {
    final rules = DanmakuBlockRules([
      for (var i = 0; i < 140; i++) 'term($i)',
      r'a/^(abc)\1$/',
      r'b/^(\d+) = \1$/',
      'path/^dir/data/',
      'bad/[/',
      'name//',
      r'test$',
      '单字',
      '|',
      '^',
    ]);
    for (final text in [
      'abcabc',
      '17 = 17',
      'dir/data',
      'term(139)',
      'term(55)',
      r'test$',
      'a|b',
      '^',
      '单字词'
    ]) {
      expect(rules.matches(text), isTrue, reason: text);
    }
    for (final text in [
      '',
      'abc',
      'term139',
      '17 = 18',
      'a/dir/data',
      'test',
      'other'
    ]) {
      expect(rules.matches(text), isFalse, reason: text);
    }
  });
}
