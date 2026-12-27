import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipaplay/next/danmaku/local_read.dart' show LocalDanmakuReader;
import 'package:nipaplay/next/danmaku/local_source.dart';
import 'package:nipaplay/next/danmaku/sidecar.dart';
import 'package:nipaplay/next/danmaku/source.dart';

void main() {
  late Directory root;
  late File file;
  late DanmakuVideo video;
  late LocalDanmakuSource source;
  late List<String> authorized;
  const chunk = DanmakuChunk(0, 0, 10000);
  const row = '<d p="3.456,6,27,1122867,14000,0,abc,191">颜色</d>';
  const xml = '<i><chatserver>bilibili</chatserver><chatid>42</chatid>$row</i>';

  setUp(() async {
    root = await Directory.systemTemp.createTemp('next_danmaku_read_');
    file = await File('${root.path}/动画.xml').writeAsString(xml);
    video = DanmakuVideo(
      sourceId: 'local',
      videoId: file.path,
      title: '动画',
      durationMs: 10000,
      objectType: 'file',
    );
    authorized = [];
    source = LocalDanmakuSource((path) async {
      authorized.add(path);
      return path;
    });
  });
  tearDown(() => root.delete(recursive: true));

  Matcher failsWith(SourceStatus status) =>
      throwsA(isA<SourceFailure>().having((e) => e.status, 'status', status));

  test('manual acquisition and playback keep the same source metadata',
      () async {
    final result = await source.fetchChunk(video, chunk, DanmakuCancellation());
    final entry = result.entries.single;
    final sidecar = await readSidecarEntries(file.path);
    expect(entry.toJson(), sidecar.single.toJson());
    expect(entry.mode, 6);
    expect(entry.originVideoId, '42');
    expect(entry.platformId, '191');
    expect(entry.sourceTimeMs, 3456);
    expect(entry.fontSize, 27);
    expect(entry.sentAt, '14000');
    expect(entry.sender, 'abc');
    expect(entry.colorRgb, 0x112233);
    expect(authorized, [file.path]);
  });

  test('simultaneous readers share the decode but own their list', () async {
    final lists = await Future.wait([
      for (var i = 0; i < 12; i++) readSidecarEntries(file.path),
      for (var i = 0; i < 2; i++)
        source
            .fetchChunk(video, chunk, DanmakuCancellation())
            .then((r) => r.entries),
    ]);
    expect(authorized, [file.path, file.path]);
    expect(lists.map((list) => list.first).toSet(), hasLength(1));
    lists.first.clear();
    expect(lists.last.single.text, '颜色');
    expect((await readSidecarEntries(file.path)).single.text, '颜色');
  });

  test('discarded edits cannot change a future read', () async {
    final first = await readSidecarEntries(file.path);
    first.clear();
    expect((await readSidecarEntries(file.path)).single.text, '颜色');
  });

  test('a recent hit outlives the least recently used sidecar', () async {
    final files = <File>[file];
    for (var i = 0; i < 4; i++) {
      files.add(await file.copy('${root.path}/$i.xml'));
    }
    final entries = [
      for (final f in files.take(4)) (await readSidecarEntries(f.path)).single,
    ];
    expect((await readSidecarEntries(file.path)).single, same(entries[0]));
    await readSidecarEntries(files.last.path);
    expect((await readSidecarEntries(file.path)).single, same(entries[0]));
    expect((await readSidecarEntries(files[1].path)).single,
        isNot(same(entries[1])));
  });

  test('malformed or missing files cannot poison retries', () async {
    await file.writeAsString('<i></i>');
    await expectLater(source.fetchChunk(video, chunk, DanmakuCancellation()),
        failsWith(SourceStatus.schemaChanged));
    await file.writeAsString(xml);
    expect((await readSidecarEntries(file.path)).single.text, '颜色');
    await file.delete();
    await expectLater(
        readSidecarEntries(file.path), throwsA(isA<FileSystemException>()));
    await file.writeAsString(xml.replaceAll('颜色', '恢复后的文件'));
    expect((await readSidecarEntries(file.path)).single.text, '恢复后的文件');
  });

  test('cancel before or during authorization skips all file work', () async {
    final token = DanmakuCancellation()..cancel();
    await expectLater(source.fetchChunk(video, chunk, token),
        failsWith(SourceStatus.cancelled));
    expect(authorized, isEmpty);
    final cancelledDuringLookup = DanmakuCancellation();
    final permission = Completer<String>();
    final pending = LocalDanmakuSource((_) => permission.future)
        .resolve(file.path, cancelledDuringLookup);
    cancelledDuringLookup.cancel();
    permission.complete(file.path);
    await expectLater(pending, failsWith(SourceStatus.cancelled));
  });

  test('the explicit file limit applies even to previously cached files',
      () async {
    await file.writeAsString('$xml${' ' * (8 * 1024 * 1024)}');
    expect((await readSidecarEntries(file.path)).single.text, '颜色');
    await expectLater(source.fetchChunk(video, chunk, DanmakuCancellation()),
        failsWith(SourceStatus.schemaChanged));
    expect(authorized, [file.path]);
  });

  test('facts, direct reads and playback agree on invalid rows and time bins',
      () async {
    await file.writeAsString('<i>$row<d p="x,1,2,3">bad</d>$row</i>');
    final combined = await readSidecar(file.path);
    final facts = await readSidecarFacts(file.path);
    final direct = await readSidecarFactsHere(file.path);
    for (final value in [combined.facts, facts, direct]) {
      expect(value['timeCounts'], {'3456': 2});
      expect(value['count'], 2);
      expect(value['path'], file.path);
    }
    expect(combined.entries, hasLength(2));
  });

  test('entry and byte budgets are independent of the file count', () async {
    final second = await file.copy('${root.path}/second.xml');
    for (final reader in [
      LocalDanmakuReader(maxEntries: 1),
      LocalDanmakuReader(maxBytes: await file.length()),
    ]) {
      final a = (await reader.read(file.path)).single;
      expect((await reader.read(file.path)).single, same(a));
      await reader.read(second.path);
      expect((await reader.read(file.path)).single, isNot(same(a)));
    }
  });

  test('a large track is playable without evicting the small tracks', () async {
    final reader = LocalDanmakuReader(maxEntries: 1);
    final a = (await reader.read(file.path)).single;
    final large =
        await File('${root.path}/large.xml').writeAsString('<i>$row$row</i>');
    final entries = await reader.read(large.path);
    expect(entries, hasLength(2));
    expect((await reader.read(large.path)).first, isNot(same(entries.first)));
    expect((await reader.read(file.path)).single, same(a));
  });

  test('file change metadata invalidates equal-size restored timestamps',
      () async {
    final time = DateTime.utc(2018);
    await file.setLastModified(time);
    final a = await readSidecarEntries(file.path);
    final initial = await file.stat();
    await file.writeAsString(xml.replaceAll('颜色', '更新'));
    await file.setLastModified(time);
    final now = await file.stat();
    expect(initial.size, now.size);
    expect(initial.modified, now.modified);
    if (initial.changed == now.changed) {
      return; // Coarse or creation-only ctime.
    }
    expect((await readSidecarEntries(file.path)).single.text, '更新');
    expect(a.single.text, '颜色');
  });

  test('a cancelled lookup cannot prevent another reader from succeeding',
      () async {
    final token = DanmakuCancellation();
    final first = source.fetchChunk(video, chunk, token);
    final second = source.fetchChunk(video, chunk, DanmakuCancellation());
    scheduleMicrotask(token.cancel);
    await expectLater(first, failsWith(SourceStatus.cancelled));
    expect((await second).entries.single.text, '颜色');
  });
}
