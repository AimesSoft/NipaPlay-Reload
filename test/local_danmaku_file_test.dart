import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/utils/danmaku_parser.dart';
import 'package:nipaplay/utils/danmaku_xml_parse.dart';
import 'package:nipaplay/utils/local_danmaku_bytes.dart';

void main() {
  test('XML text and CDATA are decoded exactly once', () {
    const xml = '<i>'
        '<d p="1.25,1,25,255,0,0,hash,42">&amp;lt; &amp;amp; &#x96ea;</d>'
        '<d p="2,5,25,255"><![CDATA[<字幕>&amp;]]></d>'
        '<d p="3,4,25,255">A<!--comment--> &amp; <b>B</b> C</d>'
        '<chatid> 123 </chatid><chatserver>BILIBILI</chatserver></i>';
    final data = parseLocalDanmakuBytes(utf8.encode(xml));
    final rows = parseDanmakuListInBackground(data['comments'] as List);
    expect(rows.map((row) => row['content']),
        ['&lt; &amp; 雪', '<字幕>&amp;', 'A & B C']);
    expect(rows.map((row) => row['type']), ['scroll', 'top', 'bottom']);
    expect(rows.first['senderId'], 'hash');
    expect(rows.first['platformDanmakuId'], '42');
    expect(rows.first['platformVideoId'], '123');
    expect(rows.first['source'], 'bilibili');
    expect(parseBilibiliXmlDanmakuComments(xml).first['c'], '&lt; &amp; 雪');
  });

  test('XML round trips literal encoded tags, emoji, and quote text', () {
    const text = '“评论” < & > &lt; &amp; " 🎬';
    final data = parseLocalDanmakuBytes(utf8
        .encode('<i><d p="0,1,25,255">${encodeDanmakuXmlText(text)}</d></i>'));
    expect((data['comments'] as List).single['c'], text);
  });

  test('missing or invalid timestamps do not insert comments at the start', () {
    final data = parseLocalDanmakuBytes(utf8.encode('<i>'
        '<d p="x,1,25,255">invalid</d>'
        '<d p="-1,1,25,255">negative</d>'
        '<d p="Infinity,1,25,255">infinite</d>'
        '<d p="0,1,25,255">valid</d></i>'));
    expect((data['comments'] as List).map((row) => row['c']), ['valid']);
  });

  test(
      'strict local imports reject incomplete pools and tolerate empty only on opt in',
      () {
    for (final xml in ['<i/>', '<i></i>']) {
      expect(() => parseLocalDanmakuBytes(utf8.encode(xml)),
          throwsFormatException);
      expect(
          parseLocalDanmakuBytes(utf8.encode(xml), allowEmpty: true)['count'],
          0);
    }
    for (final xml in [
      '<i><d p="0,1,25,255">a</d>',
      '<i><d/></i>',
      '<i/><i/>'
    ]) {
      expect(() => parseLocalDanmakuBytes(utf8.encode(xml), allowEmpty: true),
          throwsFormatException);
    }
  });

  test('one invalid row or timestamp never discards the rest of a local pool',
      () {
    final valid = {
      'time': 1.2,
      'content': 'first',
      'color': 'white',
      'originalMode': 1
    };
    final rows = parseDanmakuListInBackground([
      valid,
      {'time': 'NaN', 'content': 'bad'},
      {'time': 'invalid', 'content': 'bad'},
      {'time': double.infinity, 'content': 'bad'},
      {'time': -1, 'content': 'bad'},
      {1: 'bad key'},
      {
        't': '2.3',
        'c': 'second',
        'y': 'top',
        'user': {'uid': 'ID2'}
      },
    ]);
    expect(rows.map((row) => row['content']), ['first', 'second']);
    expect(rows.first['originalMode'], 1);
    expect(rows.last['time'], 2.3);
    expect(rows.last['type'], 'top');
    expect(rows.last['senderId'], 'ID2');
    expect(valid.containsKey('type'), isFalse);
  });

  test('invalid compact rows do not count as comments or an empty pool', () {
    final bytes = utf8.encode(jsonEncode({
      'comments': [
        {'t': 0, 'c': '首条'},
        {'p': 'NaN,1,1,abc', 'm': '无效'},
        {'p': '1.05,1,255,u', 'm': '中间'},
        {'p': 'broken', 'm': '无效'},
        {'time': 3, 'content': '末条'},
      ],
    }));
    final raw = parseLocalDanmakuBytes(bytes);
    expect(raw['platform'], 'unknown');
    expect(
        () => parseLocalDanmakuBytes(utf8
            .encode('{"platform":7,"comments":[{"time":1,"content":"test"}]}')),
        throwsFormatException);
    expect(raw['count'], 3);
    expect(raw['comments'], hasLength(3));
    final entries = prepareLocalDanmakuBytes(bytes)['comments'] as List;
    expect(entries.map((r) => r['content']), ['首条', '中间', '末条']);
    final broken = utf8.encode('[{"p":"broken","m":"无效"}]');
    expect(() => parseLocalDanmakuBytes(broken, allowEmpty: true),
        throwsFormatException);
  });

  test(
      'missing timestamps stay out of the first frame and sender IDs are normalized',
      () {
    final rows = parseDanmakuListInBackground([
      {'content': 'plain metadata'},
      {'t': null, 'c': 'missing'},
      {'time': 0, 'content': 'start', 'senderId': 0},
      {'sourceTimeMs': 3456, 'content': 'milliseconds', 'senderId': 19},
    ]);
    expect(rows.map((r) => r['time']), [0.0, 3.456]);
    expect(rows.first['senderId'], isNull);
    expect(rows.last['senderId'], '19');
  });
}
