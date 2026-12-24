import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/utils/danmaku_source_merge.dart';
import 'package:nipaplay/utils/danmaku_track_timing.dart';

Map<String, dynamic> entry(String track, String platform,
        {String? id,
        String? video,
        String text = '这是一条较长的合成弹幕',
        double time = 1,
        bool aggregation = false,
        bool fold = true}) =>
    {
      'nextTrackId': track,
      'source': platform,
      'sourceId': track,
      'platformVideoId': video,
      'platformDanmakuId': id,
      'content': text,
      'time': time,
      'type': 'scroll',
      'color': 'rgb(255,255,255)',
      'aggregation': aggregation,
      'foldEnabled': fold
    };
void main() {
  test(
      'reliable origin identity folds across tracks without mutating originals',
      () {
    final original = [
      entry('related', 'bilibili', id: 'a', video: 'v', aggregation: true),
      entry('direct', 'bilibili', id: 'a', video: 'v')
    ];
    final result = foldDanmakuSources(original);
    expect(result, hasLength(1));
    expect(result.single['displayCount'], 2);
    expect(result.single['displayMembers'], hasLength(2));
    expect(original.first.containsKey('displayMembers'), isFalse);
  });
  test(
      'distinct same-platform IDs remain distinct even with identical text and time',
      () {
    expect(
        foldDanmakuSources([
          entry('one', 'bilibili', id: '1', video: 'v'),
          entry('two', 'bilibili', id: '2', video: 'v')
        ]),
        hasLength(2));
    expect(
        foldDanmakuSources([
          entry('one', 'bilibili', id: '1', video: 'v'),
          entry('one', 'bilibili', id: '2', video: 'v')
        ]),
        hasLength(2));
  });
  test(
      'unknown related overlap is only display-folded at a short exact-text window and can be disabled',
      () {
    expect(
        foldDanmakuSources([
          entry('related', 'unknown', aggregation: true),
          entry('direct', 'youku', time: 1.05)
        ]),
        hasLength(1));
    expect(
        foldDanmakuSources([
          entry('related', 'unknown', aggregation: true),
          entry('direct', 'youku', time: 1.2)
        ]),
        hasLength(2));
    expect(
        foldDanmakuSources([
          entry('related', 'unknown', aggregation: true),
          entry('direct', 'youku', fold: false)
        ]),
        hasLength(2));
    expect(
        foldDanmakuSources([
          entry('related', 'unknown', aggregation: true, text: '哈哈'),
          entry('direct', 'youku', text: '哈哈')
        ]),
        hasLength(2));
  });
  test(
      'one unknown aggregate item never removes two distinct direct sender entries',
      () {
    expect(
        foldDanmakuSources([
          entry('related', 'unknown', aggregation: true),
          entry('direct', 'bilibili', id: '1', video: 'v'),
          entry('direct', 'bilibili', id: '2', video: 'v')
        ]),
        hasLength(2));
  });
  test(
      'display folding compares aligned local times while original times remain immutable',
      () {
    final first = entry('related', 'bilibili', id: 'a', video: 'v', time: 5),
        second = entry('direct', 'bilibili', id: 'a', video: 'v', time: 7);
    expect(foldDanmakuSources([first, second]), hasLength(2));
    expect(foldDanmakuSources([first, DanmakuTrackTiming.shift(second, 2)]),
        hasLength(1));
    expect(second['time'], 7);
  });

  test('a disabled copy cannot hide an earlier eligible identity', () {
    final rows = [
      entry('one', 'youku', id: '7', video: 'v'),
      entry('raw', 'youku', id: '7', video: 'v', fold: false, time: 1.02),
      entry('two', 'youku', id: '7', video: 'v', time: 1.04),
    ];
    final result = foldDanmakuSources(rows);
    expect(result.map((e) => e['displayCount']), [2, 1]);
    expect((result.first['displayMembers'] as List).map((e) => e['trackId']),
        ['one', 'two']);
    expect(rows.any((e) => e.containsKey('displayMembers')), isFalse);
  });
  test(
      'repeat senders are paired across tracks without merging within one track',
      () {
    final rows = [
      for (final track in ['a', 'b', 'c'])
        for (var i = 0; i < 200; i++) entry(track, 'youku', id: '7', video: 'v')
    ];
    final result = foldDanmakuSources(rows);
    expect(result, hasLength(200));
    for (final row in result) {
      expect((row['displayMembers'] as List).map((m) => m['trackId']),
          ['a', 'b', 'c']);
    }
  });
  test('the 100 ms boundary is inclusive for identities and long text', () {
    for (final unknown in [true, false]) {
      for (final t in [1.099, 1.1, 1.1001]) {
        final rows = [
          entry('a', unknown ? 'unknown' : 'youku',
              aggregation: unknown, id: '7', video: 'v'),
          entry('b', 'youku', time: t, id: '7', video: 'v'),
        ];
        expect(foldDanmakuSources(rows), hasLength(t <= 1.1 ? 1 : 2),
            reason: 'unknown=$unknown time=$t');
      }
    }
  });
  test('sourceId identifies tracks for imported rows without a Next track id',
      () {
    final rows = [
      for (final track in ['one', 'two'])
        entry(track, 'bilibili', id: '7', video: 'v')..remove('nextTrackId')
    ];
    expect(foldDanmakuSources(rows), hasLength(1));
  });
  test('out-of-order timestamps outside the text window remain separate', () {
    expect(
        foldDanmakuSources([
          entry('one', 'unknown', time: 10, aggregation: true),
          entry('two', 'youku', time: 2)
        ]),
        hasLength(2));
  });

  test('an unknown aggregate cannot bridge two distinct platform identities',
      () {
    final rows = [
      entry('aggregate', 'unknown', aggregation: true),
      entry('first', 'bilibili', id: '1', video: 'v'),
      entry('second', 'bilibili', id: '2', video: 'v'),
      entry('third', 'bilibili', id: '1', video: 'v', text: '校正后的内容'),
    ];
    final result = foldDanmakuSources(rows);
    expect(result, hasLength(2));
    expect((result.first['displayMembers'] as List).map((e) => e['trackId']),
        ['aggregate', 'first', 'third']);
    expect(result.last['nextTrackId'], 'second');
  });

  test('shuffled copies follow the identified sender of each aggregate group',
      () {
    final rows = [
      for (var i = 0; i < 50; i++)
        entry('aggregate', 'unknown', aggregation: true),
      for (var i = 0; i < 50; i++)
        entry('first', 'bilibili', id: '$i', video: 'v'),
      for (var i = 49; i >= 0; i--)
        entry('second', 'bilibili', id: '$i', video: 'v'),
    ];
    final result = foldDanmakuSources(rows);
    expect(result, hasLength(50));
    for (final row in result) {
      final members = row['displayMembers'] as List;
      expect(members, hasLength(3));
      expect(members[1]['id'], members[2]['id']);
    }
  });

  test('empty origin fields and short emoji strings never identify a sender',
      () {
    for (final origin in ['', null]) {
      final rows = [
        for (final track in ['a', 'b'])
          entry(track, 'bilibili', id: origin, video: 'v')
      ];
      expect(foldDanmakuSources(rows), hasLength(2));
    }
    for (final n in [7, 8]) {
      final rows = [
        entry('a', 'unknown', aggregation: true, text: '🎬' * n),
        entry('b', 'youku', text: '🎬' * n)
      ];
      expect(foldDanmakuSources(rows), hasLength(n == 8 ? 1 : 2));
    }
  });
}
