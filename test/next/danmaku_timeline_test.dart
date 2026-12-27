import 'dart:collection';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/next/player/danmaku/timeline_build.dart';
import 'package:nipaplay/utils/danmaku_track_merge.dart';

typedef _Row = Map<String, dynamic>;

class _CountedList extends ListBase<_Row> {
  _CountedList(this.entries);
  final List<_Row> entries;
  int reads = 0;
  @override
  int get length => entries.length;
  @override
  set length(int value) => throw UnsupportedError('read-only');
  @override
  _Row operator [](int index) {
    reads++;
    return entries[index];
  }

  @override
  void operator []=(int index, _Row value) =>
      throw UnsupportedError('read-only');
}

DanmakuTimeline _timeline(List<_Row> entries) =>
    DanmakuTimeline(entries, const [], const [], 0, entries.length, const []);

void main() {
  test('small pages skip unrelated entries, even with a large cursor', () {
    final rows = _CountedList([
      for (var i = 0; i < 30000; i++) {'time': i / 10}
    ]);
    final page = pageTimeline(
        _timeline(rows),
        {'startMs': 100, 'endMs': 2950000, 'limit': 3, 'cursor': 28300},
        7,
        's',
        0);
    expect(page['total'], 29500);
    expect(page['nextCursor'], 28303);
    expect((page['items'] as List).map((item) => item['id']),
        ['7:28301', '7:28302', '7:28303']);
    expect(rows.reads, lessThan(50));
  });

  test('paging agrees with a complete scan at inclusive rounded bounds', () {
    final random = Random(33);
    final entries = <_Row>[
      for (var i = -100; i <= 100; i++)
        for (var copy = 0; copy < 3; copy++)
          {'time': i / 2000, 'content': '$i.$copy'}
    ];
    final timeline = _timeline(entries);
    for (final offset in [-.101, -.0005, 0.0, .0005, .102]) {
      for (var n = 0; n < 60; n++) {
        final start = random.nextInt(140) - 70 - (offset * 1000).round();
        final end = start + random.nextInt(50);
        final limit = 1 + random.nextInt(15);
        final cursor = n % 3 == 0 ? 0 : random.nextInt(300);
        int at(_Row row) =>
            ((row['time'] as num) * 1000 - offset * 1000).round();
        final matches = entries.indexed
            .where((pair) => at(pair.$2) >= start && at(pair.$2) <= end)
            .toList();
        final expected = matches.skip(cursor).take(limit);
        final actual = pageTimeline(
            timeline,
            {'startMs': start, 'endMs': end, 'cursor': cursor, 'limit': limit},
            8,
            's',
            offset);
        final page = actual['items'] as List;
        expect(actual['total'], matches.length);
        expect(page.map((e) => (e['id'], e['text'], e['mappedTimeMs'])),
            expected.map((m) => ('8:${m.$1}', m.$2['content'], at(m.$2))));
        expect(actual['nextCursor'],
            cursor + limit < matches.length ? cursor + limit : null);
      }
    }
    expect(
        pageTimeline(DanmakuTimeline.empty, {}, 0, null, 0)['items'], isEmpty);
    expect(windowOf(timeline, 0, .001).map((e) => e['content']),
        ['0.0', '0.1', '0.2', '1.0', '1.1', '1.2']);
  });

  test(
      'Classic and Next retain the same stable equal-time order and provenance',
      () {
    final tracks = <String, _Row>{};
    final classic = <String, _Row>{};
    for (final id in ['related', 'direct', 'other']) {
      final aggregate = id == 'related';
      final rows = <_Row>[
        for (var i = 0; i < 60; i++)
          {
            'sourceTimeMs': 1000 + (i ~/ 20) * 120,
            'time': (1000 + (i ~/ 20) * 120) / 1000,
            'source': aggregate ? 'unknown' : 'bilibili',
            'content': '相同的组合弹幕第${i % 2}条',
            'type': 'scroll',
            'color': 'rgb(255,255,255)',
            if (!aggregate) ...{
              'platformDanmakuId': '$i',
              'platformVideoId': 'v'
            }
          }
      ];
      classic[id] = {
        'danmakuList': rows,
        'deduplicate': true,
        'aggregation': aggregate
      };
      tracks[id] = {
        'enabled': true,
        'entries': [
          for (final row in rows) <String, dynamic>{...row}
        ],
        'startMs': 0,
        'binding': {
          'deduplicate': 1,
          'video': {'sourceId': aggregate ? 'dandanplay' : 'bilibili'}
        }
      };
    }
    final expected = mergeDanmakuTracks(
        classic, {for (final id in tracks.keys) id: true}, 0);
    final timeline = buildTimeline(tracks, {}, 30000, []);
    expect(expected, hasLength(60));
    expect(timeline.total, 180);
    expect(timeline.entries, expected);
    expect(timeline.entries.map((e) => e['displayCount']), everyElement(3));
    expect((classic['direct']!['danmakuList'] as List).first,
        isNot(contains('displayMembers')));
    final before = timeline.entries.first['displayMembers'];
    (tracks['direct']!['binding'] as Map)['deduplicate'] = 0;
    final updated = buildTimeline(tracks, {}, 30000, []);
    expect(updated.count, 120);
    expect(before, hasLength(3));
    expect(updated.entries.first['displayCount'], 2);
  });
}
