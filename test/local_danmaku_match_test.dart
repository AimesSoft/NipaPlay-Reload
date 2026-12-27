import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/utils/local_danmaku_match.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory root;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('local_danmaku_names_');
  });
  tearDown(() => root.delete(recursive: true));

  Future<void> add(List<String> names) async {
    for (final name in names) {
      await File(p.join(root.path, name)).create();
    }
  }

  Future<List<String>> lookup(String name) async =>
      (await localDanmakuCandidates(p.join(root.path, name)))
          .map(p.basename)
          .toList();

  test('format and keywords alone must never associate a different episode',
      () async {
    await add([
      'EP1.mkv',
      'EP10.mkv',
      'EP10.xml',
      'EP10-comment.json',
      'EP2弹幕.xml',
      'another.xml',
      'DANMAKU.XML',
      'comments.json'
    ]);
    expect(await lookup('EP1.mkv'), isEmpty);
    expect(await lookup('EP10.mkv'), ['EP10.xml', 'EP10-comment.json']);
  });

  test('download decorations require a numbered video and respect exact owners',
      () async {
    await add([
      'Show.mkv',
      'Show (1).xml',
      'Show 01.mkv',
      'Show 01 (1).xml',
      'Show 01_12345678.xml',
      'Show 01-02.xml',
      'Show 01_02.xml'
    ]);
    const expected = ['Show 01 (1).xml', 'Show 01_12345678.xml'];
    expect(await lookup('Show.mkv'), isEmpty);
    expect(await lookup('Show 01.mkv'), unorderedEquals(expected));
    final indexed =
        await LocalDanmakuIndex().forVideo(p.join(root.path, 'Show 01.mkv'));
    expect(indexed.map(p.basename), unorderedEquals(expected));
    await add(['Show 01 (1).mkv']);
    expect(await lookup('Show 01.mkv'), ['Show 01_12345678.xml']);
  });

  test('bare and bracketed numbered copies match', () async {
    for (final base in [
      '01',
      '[组] 番名 [01]',
      'Show - 01 [1080p]',
      'S01E01.1080p'
    ]) {
      await add(['$base.mkv', '$base (1).xml']);
      expect(await lookup('$base.mkv'), ['$base (1).xml']);
    }
  });

  test('short numbers and names cannot match inside another name', () async {
    await add([
      '1.mp4',
      '11.xml',
      '10.xml',
      '01.xml',
      'S01E12.xml',
      '1.json',
      'play.mkv',
      'replay.xml',
      'player.xml',
      'play-02.xml',
      'play.xml'
    ]);
    expect(await lookup('1.mp4'), ['1.json']);
    expect(await lookup('play.mkv'), ['play.xml']);
  });

  test('case, decorations, prefixes and Chinese qualifiers still match',
      () async {
    await add([
      '第 01 话.MKV',
      '第 01 话.XML',
      '第 01 话.弹幕.json',
      '第 01 话弹幕.xml',
      '[弹幕]第 01 话.json',
      '第 01 话.zh-cn.xml',
      '第 01 话.mkv.json',
      '第 01 话.SRT',
      '第 02 话.弹幕.xml',
    ]);
    expect(
        await lookup('第 01 话.MKV'),
        unorderedEquals([
          '第 01 话.XML',
          '第 01 话.弹幕.json',
          '第 01 话弹幕.xml',
          '[弹幕]第 01 话.json',
          '第 01 话.zh-cn.xml',
          '第 01 话.mkv.json',
        ]));
  });

  test('an unqualified sidecar requires a single video in the folder',
      () async {
    await add(['Movie.mkv', 'danmaku.xml', 'comments.json', 'unrelated.xml']);
    expect(await lookup('Movie.mkv'), ['danmaku.xml', 'comments.json']);
    await add(['Trailer.MP4']);
    expect(await lookup('Movie.mkv'), isEmpty);
    expect(await lookup('Trailer.MP4'), isEmpty);
  });

  test('prefer the matching title when one is a prefix of another', () async {
    await add([
      'Movie.mkv',
      'Movie Plus.mkv',
      'Movie Plus.xml',
      'Movie Plus.弹幕.json'
    ]);
    expect(await lookup('Movie.mkv'), isEmpty);
    expect(await lookup('Movie Plus.mkv'),
        ['Movie Plus.xml', 'Movie Plus.弹幕.json']);
  });

  test('a fresh lookup sees renamed files and keeps the eight-candidate cap',
      () async {
    await add([
      'A.mkv',
      for (var i = 0; i < 10; i++)
        'A-comment-${String.fromCharCode(97 + i)}.xml'
    ]);
    final initial = await lookup('A.mkv');
    expect(initial, hasLength(8));
    await File(p.join(root.path, initial.first))
        .rename(p.join(root.path, 'Other.xml'));
    final updated = await lookup('A.mkv');
    expect(updated, hasLength(8));
    expect(updated, isNot(contains(initial.first)));
  });
}
