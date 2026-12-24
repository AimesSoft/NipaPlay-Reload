import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipa_harness/nipa_harness.dart';
import 'package:nipaplay/next/media/scan_entries.dart';
import 'package:path/path.dart' as p;
import 'media_test_support.dart';

// #1181: every start submitted a scan that probed (head hash, probe child)
// and re-registered every file, and each re-registration moved the
// catalogue, so playback and episode lists waited for it to be rebuilt.
void main() {
  late MediaFixture f;
  late List<String> probes;
  late int fileChanges;
  setUp(() async {
    f = MediaFixture();
    await f.open();
    probes = [];
    fileChanges = 0;
    f.durationProbe = (path) async {
      probes.add(path);
      return 1000;
    };
    f.identities.fileChanges.listen((_) => fileChanges++);
  });
  tearDown(() => f.close());

  Future<List<File>> files() async => [
        for (final name in ['a.mkv', 'b.mp4', 'nested/c.mkv'])
          await (await File('${f.media.path}/$name').create(recursive: true))
              .writeAsString('video $name')
      ];

  Future<JsonMap> scan() async {
    final job = await f.service.submit('media.scan', {'root': f.media.path});
    return (await waitForJob(f.engine, job.jobId, JobState.succeeded))
        .receipt!
        .details;
  }

  Future<JsonMap> storedProbe(File file) async {
    final id =
        await f.identities.registeredFileId(await file.resolveSymbolicLinks());
    final entity = await f.identities.entity(id!);
    return (entity['attributes'] as JsonMap)['probe'] as JsonMap;
  }

  Future<int> catalogueEpoch() async => (await f.jobs.database.rawQuery(
          "SELECT COALESCE((SELECT n FROM change_epochs WHERE name='catalogue'),0) AS n"))
      .single['n'] as int;

  test('a stopped directory walk releases its worker after the current batch',
      () async {
    final root = await f.media.resolveSymbolicLinks();
    for (var i = 0; i < 150; i++) {
      await File(p.join(root, 'episode-$i.MKV')).create();
    }
    final stop = Completer<void>();
    final received = <ScanEntry>[];
    await for (final batch in scanEntries(root,
        stopRequested: stop.future, onListingError: (e) => fail('$e'))) {
      received.addAll(batch);
      stop.complete();
      await Future<void>.delayed(Duration.zero);
    }
    expect(received, isNotEmpty);
    expect(received.length, lessThan(150));
    expect(received.every((entry) => entry.locator == entry.path), isTrue);
  });

  test('a directory lost after authorisation is reported without hanging',
      () async {
    final missing = p.join(f.media.path, 'missing');
    final errors = <FileSystemException>[];
    final result = await scanEntries(missing,
            stopRequested: Completer<void>().future, onListingError: errors.add)
        .toList()
        .timeout(const Duration(seconds: 5));
    expect(result, isEmpty);
    expect(errors.single.path, contains('missing'));
  });

  test('cancelling a blocked probe keeps prior files and ignores late results',
      () async {
    await files();
    final blocked = Completer<void>();
    final release = Completer<int>();
    f.durationProbe = (path) async {
      probes.add(path);
      if (probes.length == 1) return 1000;
      blocked.complete();
      return release.future;
    };
    final job = await f.service.submit('media.scan', {'root': f.media.path});
    try {
      await blocked.future.timeout(const Duration(seconds: 5));
      await f.engine.cancel(job.jobId);
      final cancelled = await waitForJob(f.engine, job.jobId, JobState.cancelled);
      expect(cancelled.receipt!.details['indexed'], 1);
    } finally {
      release.complete(2000);
    }
    await Future<void>.delayed(Duration.zero);
    expect(probes, hasLength(2));
    expect(await f.identities.registeredFileId(probes.first), isNotNull);
    expect(await f.identities.registeredFileId(probes.last), isNull);
    expect(await f.jobs.database.query('media_scan_items'), hasLength(1));
  });

  test('a cancelled read does not start the native duration probe', () async {
    final file = (await files()).first;
    await expectLater(
        f.service.probe(file.path, stopRequested: Future<void>.value()),
        throwsA(isA<Failure>()));
    expect(probes, isEmpty);
  });

  test('a second scan keeps stored probes and leaves the catalogue alone',
      () async {
    await files();
    final first = await scan();
    expect(probes, hasLength(3));
    expect(first['indexed'], 3);
    final epoch = await catalogueEpoch();
    final changesBefore = fileChanges;
    final entities = await f.jobs.database.query('media_entities');

    final second = await scan();
    expect(probes, hasLength(3), reason: 'nothing probed again');
    expect(await catalogueEpoch(), epoch);
    expect(fileChanges, changesBefore);
    expect(await f.jobs.database.query('media_entities'), entities);
    expect(second['outcome'], 'success');
    expect(second['indexed'], 3);
    expect(second['fileIds'], unorderedEquals(first['fileIds'] as List));
    expect(first['reusedProbes'], 0);
    expect(second['reusedProbes'], 3);
  });

  test('a changed time or size, or an unavailable location, is probed again',
      () async {
    final [a, b, c] = await files();
    await scan();
    probes.clear();
    await a.setLastModified(DateTime.utc(2001, 2, 3, 4, 5, 6));
    await b.writeAsString('longer video bytes');
    await f.jobs.database.update('media_locations', {'available': 0},
        where: 'locator=?', whereArgs: [await c.resolveSymbolicLinks()]);

    final receipt = await scan();
    expect(
        probes.map(p.basename), unorderedEquals(['a.mkv', 'b.mp4', 'c.mkv']));
    expect(receipt['indexed'], 3);
    expect((await storedProbe(a))['modifiedAt'], '2001-02-03T04:05:06.000Z');
    expect((await storedProbe(b))['size'], 'longer video bytes'.length);
    expect(await f.jobs.database.query('media_locations', where: 'available=0'),
        isEmpty);

    probes.clear();
    await a.setLastModified(DateTime.utc(2002, 2, 3, 4, 5, 6));
    final once = await scan();
    expect(probes.map(p.basename), ['a.mkv']);
    expect(once['indexed'], 3);
    expect(receipt['reusedProbes'], 0);
    expect(once['reusedProbes'], 2);
  });

  test('reprobe all reads every file again', () async {
    await files();
    await scan();
    probes.clear();
    final result = await f.call('media.library.scan',
        {'root': f.media.path, 'requestId': 'reprobe', 'reprobe': 'all'});
    final job = await waitForJob(f.engine,
        (result['job'] as Map)['jobId'] as String, JobState.succeeded);
    expect(probes, hasLength(3));
    expect(job.receipt!.details['reusedProbes'], 0);
    expect(job.receipt!.details['indexed'], 3);
  });

  test('multiple batches count mixed reused, changed and new files once',
      () async {
    final root = await f.media.resolveSymbolicLinks();
    final entries = <File>[];
    for (var i = 0; i < 55; i++) {
      final file =
          await File(p.join(root, '第$i集.mkv')).writeAsString('file $i');
      entries.add(file);
      final stat = await file.stat();
      await f.identities.registerFile(file.path, {
        'size': stat.size,
        'modifiedAt': stat.modified.toUtc().toIso8601String(),
        'durationMs': 1000,
      });
    }
    await entries[23].writeAsString('changed file');
    await File(p.join(root, 'new.mp4')).writeAsString('new');
    await File(p.join(root, '第1集.srt')).writeAsString('sidecar');
    final job = await f.service.submit('media.scan', {'root': root});
    final done = await waitForJob(f.engine, job.jobId, JobState.succeeded);
    final details = done.receipt!.details;
    expect(probes.map(p.basename), unorderedEquals(['第23集.mkv', 'new.mp4']));
    expect(done.progress.completed, 56);
    expect(details['indexed'], 56);
    expect(details['reusedProbes'], 54);
    expect((details['fileIds'] as List).toSet(), hasLength(56));
    probes.clear();
    expect((await scan())['reusedProbes'], 56);
    expect(probes, isEmpty);
  });

  test('a link outside the authorised roots cannot reuse a stored probe',
      () async {
    await files();
    final outside =
        await File(p.join(f.root.path, 'outside.mkv')).writeAsString('outside');
    final stat = await outside.stat();
    final id =
        await f.identities.registerFile(await outside.resolveSymbolicLinks(), {
      'size': stat.size,
      'modifiedAt': stat.modified.toUtc().toIso8601String(),
      'durationMs': 1000,
    });
    await Link(p.join(f.media.path, 'outside.mkv')).create(outside.path);
    final receipt = await scan();
    expect(receipt['outcome'], 'partial');
    expect(receipt['failedProbes'], 1);
    expect(receipt['indexed'], 3);
    expect(receipt['fileIds'], isNot(contains(id)));
    expect(receipt['reusedProbes'], 0);
  }, skip: Platform.isWindows ? 'Links need privileges on Windows' : null);

  test('a link and the file it leads to are one reused file', () async {
    final [a, _, _] = await files();
    await Link('${f.media.path}/link.mkv').create(a.path);
    final first = await scan();
    expect(first['indexed'], 3);
    expect(probes, hasLength(3));
    probes.clear();
    final second = await scan();
    expect(probes, isEmpty);
    expect(second['indexed'], 3);
    expect(second['reusedProbes'], 3);
  }, skip: Platform.isWindows ? 'Links need privileges on Windows' : null);
}
