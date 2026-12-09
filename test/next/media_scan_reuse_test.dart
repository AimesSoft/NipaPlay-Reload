import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nipa_harness/nipa_harness.dart';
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
    final id = await f.identities
        .registeredFileId(await file.resolveSymbolicLinks());
    final entity = await f.identities.entity(id!);
    return (entity['attributes'] as JsonMap)['probe'] as JsonMap;
  }

  Future<int> catalogueEpoch() async => (await f.jobs.database.rawQuery(
          "SELECT COALESCE((SELECT n FROM change_epochs WHERE name='catalogue'),0) AS n"))
      .single['n'] as int;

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
    expect(probes.map(p.basename),
        unorderedEquals(['a.mkv', 'b.mp4', 'c.mkv']));
    expect(receipt['indexed'], 3);
    expect((await storedProbe(a))['modifiedAt'], '2001-02-03T04:05:06.000Z');
    expect((await storedProbe(b))['size'], 'longer video bytes'.length);
    expect(
        await f.jobs.database.query('media_locations',
            where: 'available=0'),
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
    final result = await f.call('media.library.scan', {
      'root': f.media.path,
      'requestId': 'reprobe',
      'reprobe': 'all'
    });
    final job = await waitForJob(
        f.engine, (result['job'] as Map)['jobId'] as String, JobState.succeeded);
    expect(probes, hasLength(3));
    expect(job.receipt!.details['reusedProbes'], 0);
    expect(job.receipt!.details['indexed'], 3);
  });

  test('a link and the file it leads to are one reused file', () async {
    final [a, _, _] = await files();
    await Link('${f.media.path}/link.mkv').create(a.path);
    final first = await scan();
    expect(first['indexed'], 3);
    probes.clear();
    final second = await scan();
    expect(probes, isEmpty);
    expect(second['indexed'], 3);
    expect(second['reusedProbes'], 3);
  }, skip: Platform.isWindows ? 'Links need privileges on Windows' : null);
}
